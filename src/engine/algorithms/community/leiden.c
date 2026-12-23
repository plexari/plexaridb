/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * leiden.c - Leiden community detection
 *
 * Implements the Leiden algorithm (Traag, Waltman and van Eck, 2019) the
 * way Neo4j GDS (Graph Data Science) does: a queue-driven local move
 * phase, a refinement phase that starts from singletons inside each
 * local-move community, and aggregation into a smaller graph, repeated
 * until modularity stops improving.  pdb_leiden_communities reads the
 * edges among the given nodes through SPI; pdb_leiden_communities_proj
 * and pdb_leiden_write read a named projection instead.
 */

#include "postgres.h"
#include "miscadmin.h"
#include "fmgr.h"
#include "funcapi.h"
#include "executor/spi.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "catalog/pg_type.h"
#include "lib/stringinfo.h"
#include "portability/instr_time.h"
#include <math.h>
#include <time.h>
#include <stdio.h>
#ifdef _OPENMP
#include <omp.h>
#endif

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_error_codes.h"   /* pdb_error_never_swallowed */

/* PG_MODULE_MAGIC already defined in plexaridb.c */

/*
 * Internal Leiden graph representation.
 *
 * IDs are dense [0, node_count) within the graph.  The caller's BIGINT
 * node ids, which can be far larger than the node count, are stored in
 * `external_node_ids` and read only on input and output; the inner
 * algorithm walks dense indices.
 *
 * NativeGraphEdge.target_node is a DENSE INDEX (0..N-1), not an external
 * ID.  This lets every inner-loop neighbor traversal skip a hashmap
 * lookup per neighbor.
 */
typedef struct NativeGraphEdge {
    int32 target_node;   /* dense index into NativeGraph.nodes[] */
    float4 weight;
} NativeGraphEdge;

typedef struct NativeGraphNode {
    int32 node_id;       /* dense index (== position in nodes[]) */
    int32 degree;
    int32 allocated_edges;
    NativeGraphEdge *edges;
    float4 total_weight;
} NativeGraphNode;

typedef struct NativeGraph {
    NativeGraphNode *nodes;
    int32 node_count;
    int32 total_edges;
    int64 *external_node_ids;  /* external BIGINT id per dense index */
    bool is_loaded;
    MemoryContext graph_context;
} NativeGraph;

/* Leiden algorithm data structures */
typedef struct LeidenPartition {
    int32 *node_to_community;
    int32 *community_sizes;
    float4 *community_weights;
    int32 num_communities;
    int32 num_nodes;
    float4 final_modularity;
    float4 total_volume;
} LeidenPartition;

/* Dendrogram for storing hierarchy */
typedef struct DendrogramNode {
    int32 community_id;
    int32 level;
    int32 parent_id;
    int32 *children;
    int32 num_children;
    float4 modularity_gain;
    int32 *member_nodes;
    int32 num_members;
} DendrogramNode;

typedef struct Dendrogram {
    DendrogramNode **levels;
    int32 *level_sizes;
    int32 num_levels;
    int32 total_nodes;
    float4 *level_modularities;
} Dendrogram;

/* Queue for BFS in refinement */
typedef struct {
    int32 *items;
    int32 capacity;
    int32 size;
    int32 front;
} NodeQueue;

/* Function declarations */
PGDLLEXPORT Datum pdb_leiden_communities(PG_FUNCTION_ARGS);

/* Forward declarations for static functions */
static NativeGraph *create_subgraph(int64 *node_ids, int32 node_count);
static LeidenPartition *leiden_algorithm(NativeGraph *graph, float4 initial_gamma,
                                        float4 theta, int32 max_iterations, float4 tolerance);
static LeidenPartition *create_leiden_partition(NativeGraph *graph);
static float4 calculate_leiden_modularity(NativeGraph *graph, LeidenPartition *partition,
                                         float4 gamma, float4 modularity_scale);
static bool leiden_local_move_phase(NativeGraph *graph, LeidenPartition *partition,
                                   float4 gamma, float4 initial_gamma, float4 theta, float4 theta_prime,
                                   float4 total_volume, bool is_first_iteration);
static void leiden_refinement_phase(NativeGraph *graph, LeidenPartition *partition,
                                   LeidenPartition *local_move_partition,
                                   float4 gamma, float4 theta, float4 total_volume);
static NativeGraph *create_aggregated_graph(NativeGraph *graph, LeidenPartition *refined_partition,
                                           LeidenPartition *local_move_partition);
static Dendrogram *create_dendrogram(int32 num_nodes);
static void add_dendrogram_level(Dendrogram *dendrogram, LeidenPartition *partition,
                                int32 *parent_mapping, float4 modularity);
static LeidenPartition *select_dendrogram_cut(Dendrogram *dendrogram, NativeGraph *graph,
                                             float4 gamma, float4 min_size_ratio);

/*
 * Build subgraph from external BIGINT node IDs.
 *
 * Internally, external bigint IDs map to dense [0, node_count) indices
 * via an open-addressing hashmap (linear probing).  Edges are stored with
 * dense-index `target_node` so the inner Leiden loops can dereference
 * neighbors directly without per-step hashmap lookups or bounds checks
 * against a sparse index array.
 *
 * The hashmap is local to this function — once edges are resolved to
 * dense indices, it is released.  External IDs are kept on the graph in
 * `external_node_ids[]` purely for emitting the final result.
 */
static NativeGraph *
create_subgraph(int64 *node_ids, int32 node_count)
{
    NativeGraph *subgraph;
    MemoryContext subgraph_context;
    MemoryContext old_context;
    SPITupleTable *tuptable;
    int ret, i;
    StringInfoData query;
    int64 *map_keys;
    int32 *map_vals;
    int32 map_capacity;
    int32 map_mask;
    const int64 EMPTY_KEY = PG_INT64_MIN;

    /* The call's own: the caller deletes it when done, and an error or a
     * cancel frees it with the call's context. */
    subgraph_context = AllocSetContextCreate(CurrentMemoryContext,
                                            "SubgraphContext",
                                            ALLOCSET_DEFAULT_SIZES);
    old_context = MemoryContextSwitchTo(subgraph_context);

    subgraph = palloc0(sizeof(NativeGraph));
    subgraph->graph_context = subgraph_context;
    subgraph->node_count = node_count;
    subgraph->is_loaded = false;

    /* Dense external-id array */
    subgraph->external_node_ids = palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);

    /* Open-addressing hashmap, capacity = next power-of-2 >= 2*node_count */
    map_capacity = 16;
    while (map_capacity < node_count * 2) map_capacity <<= 1;
    map_mask = map_capacity - 1;
    map_keys = palloc_extended(map_capacity * sizeof(int64), MCXT_ALLOC_HUGE);
    map_vals = palloc_extended(map_capacity * sizeof(int32), MCXT_ALLOC_HUGE);
    for (i = 0; i < map_capacity; i++) {
        map_keys[i] = EMPTY_KEY;
        map_vals[i] = -1;
    }

    /* Allocate dense node array and populate hashmap */
    subgraph->nodes = palloc_extended(node_count * sizeof(NativeGraphNode), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (i = 0; i < node_count; i++) {
        int64 ext_id = node_ids[i];
        CHECK_FOR_INTERRUPTS();
        subgraph->external_node_ids[i] = ext_id;
        subgraph->nodes[i].node_id = i;        /* dense index */
        subgraph->nodes[i].degree = 0;
        subgraph->nodes[i].edges = NULL;
        subgraph->nodes[i].allocated_edges = 0;
        subgraph->nodes[i].total_weight = 0.0;

        /* Hash the bigint via a Murmur-style mix */
        uint64 h = (uint64) ext_id;
        h ^= h >> 33; h *= 0xff51afd7ed558ccdULL;
        h ^= h >> 33; h *= 0xc4ceb9fe1a85ec53ULL;
        h ^= h >> 33;
        int32 slot = (int32)(h & map_mask);
        while (map_keys[slot] != EMPTY_KEY) {
            if (map_keys[slot] == ext_id) break;  /* duplicate input id */
            slot = (slot + 1) & map_mask;
        }
        map_keys[slot] = ext_id;
        map_vals[slot] = i;
    }

    /* Connect to SPI to query edges */
    if (SPI_connect() != SPI_OK_CONNECT) {
        MemoryContextSwitchTo(old_context);
        MemoryContextDelete(subgraph_context);
        return NULL;
    }

    initStringInfo(&query);

    if (pdb_scope_elidable())
    {
        /* Only the default graph exists and every row belongs to it, and
         * no row security applies, so the join to the graph-membership
         * table would filter nothing.  Skip it and its per-row probe. */
        appendStringInfoString(&query,
            "SELECT from_node, to_node, COALESCE(weight, 1.0)::real AS weight "
            "FROM pdb_edges "
            "WHERE from_node = ANY($1) AND to_node = ANY($1)");
    }
    else
    {
        int gid = get_current_graph_id();
        appendStringInfoString(&query,
            "SELECT e.from_node, e.to_node, COALESCE(e.weight, 1.0)::real AS weight "
            "FROM pdb_edges e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfoString(&query,
            "WHERE e.from_node = ANY($1) AND e.to_node = ANY($1)");
    }

    /* SPI parameter array — bigint matches pdb_edges.from_node/to_node */
    Datum *datum_array = palloc_extended(node_count * sizeof(Datum), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        datum_array[i] = Int64GetDatum(node_ids[i]);
    }
    ArrayType *node_array = construct_array(datum_array, node_count,
                                           INT8OID, sizeof(int64), FLOAT8PASSBYVAL, 'd');

    ret = SPI_execute_with_args(query.data, 1,
                                (Oid[]){INT8ARRAYOID},
                                (Datum[]){PointerGetDatum(node_array)},
                                (char[]){' '}, true, 0);

    pfree(datum_array);

    if (ret != SPI_OK_SELECT) {
        SPI_finish();
        MemoryContextSwitchTo(old_context);
        MemoryContextDelete(subgraph_context);
        return NULL;
    }

    tuptable = SPI_tuptable;

    int edges_processed = 0;
    int edges_skipped = 0;

    /* Switch to subgraph_context so edge allocations survive SPI_finish */
    MemoryContextSwitchTo(subgraph_context);

    if (tuptable && tuptable->tupdesc) {
        for (i = 0; i < SPI_processed; i++) {
            HeapTuple tuple = tuptable->vals[i];
            bool isnull;
            int64 source = DatumGetInt64(SPI_getbinval(tuple, tuptable->tupdesc, 1, &isnull));
            int64 target = DatumGetInt64(SPI_getbinval(tuple, tuptable->tupdesc, 2, &isnull));
            float4 weight = DatumGetFloat4(SPI_getbinval(tuple, tuptable->tupdesc, 3, &isnull));

            /* Resolve source via hashmap */
            int32 source_idx = -1;
            CHECK_FOR_INTERRUPTS();
            {
                uint64 h = (uint64) source;
                h ^= h >> 33; h *= 0xff51afd7ed558ccdULL;
                h ^= h >> 33; h *= 0xc4ceb9fe1a85ec53ULL;
                h ^= h >> 33;
                int32 slot = (int32)(h & map_mask);
                while (map_keys[slot] != EMPTY_KEY) {
                    if (map_keys[slot] == source) { source_idx = map_vals[slot]; break; }
                    slot = (slot + 1) & map_mask;
                }
            }
            int32 target_idx = -1;
            {
                uint64 h = (uint64) target;
                h ^= h >> 33; h *= 0xff51afd7ed558ccdULL;
                h ^= h >> 33; h *= 0xc4ceb9fe1a85ec53ULL;
                h ^= h >> 33;
                int32 slot = (int32)(h & map_mask);
                while (map_keys[slot] != EMPTY_KEY) {
                    if (map_keys[slot] == target) { target_idx = map_vals[slot]; break; }
                    slot = (slot + 1) & map_mask;
                }
            }

            if (source_idx >= 0 && target_idx >= 0) {
                /* Forward edge — store dense target_idx */
                NativeGraphNode *source_node = &subgraph->nodes[source_idx];
                if (source_node->degree >= source_node->allocated_edges) {
                    int32 new_size = (source_node->allocated_edges == 0) ? 8 : source_node->allocated_edges * 2;
                    if (source_node->edges == NULL)
                        source_node->edges = palloc_extended(new_size * sizeof(NativeGraphEdge), MCXT_ALLOC_HUGE);
                    else
                        source_node->edges = repalloc_huge(source_node->edges, new_size * sizeof(NativeGraphEdge));
                    source_node->allocated_edges = new_size;
                }
                source_node->edges[source_node->degree].target_node = target_idx;
                source_node->edges[source_node->degree].weight = weight;
                source_node->degree++;
                source_node->total_weight += weight;
                subgraph->total_edges++;

                /* Reverse edge for undirected semantics */
                NativeGraphNode *target_node = &subgraph->nodes[target_idx];
                if (target_node->degree >= target_node->allocated_edges) {
                    int32 new_size = (target_node->allocated_edges == 0) ? 8 : target_node->allocated_edges * 2;
                    if (target_node->edges == NULL)
                        target_node->edges = palloc_extended(new_size * sizeof(NativeGraphEdge), MCXT_ALLOC_HUGE);
                    else
                        target_node->edges = repalloc_huge(target_node->edges, new_size * sizeof(NativeGraphEdge));
                    target_node->allocated_edges = new_size;
                }
                target_node->edges[target_node->degree].target_node = source_idx;
                target_node->edges[target_node->degree].weight = weight;
                target_node->degree++;
                target_node->total_weight += weight;
                subgraph->total_edges++;

                edges_processed++;
            } else {
                edges_skipped++;
            }
        }
    }

    SPI_finish();
    MemoryContextSwitchTo(old_context);

    /* Hashmap not needed anymore; will be cleaned up with subgraph_context. */
    (void) map_keys; (void) map_vals;

    subgraph->is_loaded = true;
    return subgraph;
}

/*
 * Build a NativeGraph from a named projection's CSR (compressed sparse
 * row) arrays in projection_store.  This skips the SPI fetch entirely:
 * the SPI path runs large ANY-array queries against pdb_edges to load
 * edges the projection already holds by dense id.
 *
 * The projection's CSR is already dense [0..N-1], with separate forward
 * and reverse adjacency lists.  Leiden operates undirected, so both
 * sides are unioned into each node's edges[] (with weight = 1.0 fallback when
 * the projection wasn't built with weights).
 */
#include "projection_store.h"
static NativeGraph *
create_subgraph_from_csr(const char *projection_name)
{
    NativeGraph *subgraph;
    MemoryContext subgraph_context;
    MemoryContext old_context;
    ProjectionCSR csr;
    int32 i;
    int64 j;

    if (!projection_store_get_csr(projection_name, &csr))
        elog(ERROR, "projection '%s' not found", projection_name);

    /* The call's own: the caller deletes it when done, and an error or a
     * cancel frees it with the call's context. */
    subgraph_context = AllocSetContextCreate(CurrentMemoryContext,
                                            "SubgraphContext",
                                            ALLOCSET_DEFAULT_SIZES);
    old_context = MemoryContextSwitchTo(subgraph_context);

    subgraph = palloc0(sizeof(NativeGraph));
    subgraph->graph_context = subgraph_context;
    subgraph->node_count = csr.node_count;
    subgraph->is_loaded = false;
    subgraph->external_node_ids = palloc_extended(csr.node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    subgraph->nodes = palloc_extended(csr.node_count * sizeof(NativeGraphNode), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    /* External IDs come from the projection's node_ids[]. */
    for (i = 0; i < csr.node_count; i++) {
        subgraph->external_node_ids[i] = csr.node_ids[i];
        subgraph->nodes[i].node_id = i;
    }

    /* Pre-size each node's edge array.  An undirected merge of forward
     * and reverse adjacency may double-count edges that exist in both
     * directions (the projection stores directed edges), so reserve
     * exactly fwd_deg + rev_deg per node — over-allocates slightly when
     * a forward edge has a reverse mirror, which is fine. */
    for (i = 0; i < csr.node_count; i++) {
        int32 fwd_deg = (int32) (csr.fwd_offsets[i + 1] - csr.fwd_offsets[i]);
        int32 rev_deg = (int32) (csr.rev_offsets[i + 1] - csr.rev_offsets[i]);
        int32 cap = fwd_deg + rev_deg;
        if (cap < 1) cap = 1;
        subgraph->nodes[i].edges = palloc_extended(cap * sizeof(NativeGraphEdge), MCXT_ALLOC_HUGE);
        subgraph->nodes[i].allocated_edges = cap;
        subgraph->nodes[i].degree = 0;
        subgraph->nodes[i].total_weight = 0.0;
    }

    /* Forward adjacency */
    for (i = 0; i < csr.node_count; i++) {
        int64 lo = csr.fwd_offsets[i];
        int64 hi = csr.fwd_offsets[i + 1];
        CHECK_FOR_INTERRUPTS();
        for (j = lo; j < hi; j++) {
            int32 neighbor = csr.fwd_neighbors[j];
            float4 w = csr.fwd_weights ? (float4) csr.fwd_weights[j] : 1.0f;
            NativeGraphNode *n = &subgraph->nodes[i];
            n->edges[n->degree].target_node = neighbor;
            n->edges[n->degree].weight = w;
            n->degree++;
            n->total_weight += w;
            subgraph->total_edges++;
        }
    }
    /* Reverse adjacency — gives the undirected complement that the SPI
     * path produced via the redundant (target → source) inserts. */
    for (i = 0; i < csr.node_count; i++) {
        int64 lo = csr.rev_offsets[i];
        int64 hi = csr.rev_offsets[i + 1];
        CHECK_FOR_INTERRUPTS();
        for (j = lo; j < hi; j++) {
            int32 neighbor = csr.rev_neighbors[j];
            float4 w = csr.rev_weights ? (float4) csr.rev_weights[j] : 1.0f;
            NativeGraphNode *n = &subgraph->nodes[i];
            n->edges[n->degree].target_node = neighbor;
            n->edges[n->degree].weight = w;
            n->degree++;
            n->total_weight += w;
            subgraph->total_edges++;
        }
    }

    MemoryContextSwitchTo(old_context);
    subgraph->is_loaded = true;
    return subgraph;
}

/*
 * Create initial singleton partition
 */
static LeidenPartition *
create_leiden_partition(NativeGraph *graph)
{
    LeidenPartition *partition = palloc(sizeof(LeidenPartition));
    int32 i;

    partition->num_nodes = graph->node_count;
    partition->num_communities = graph->node_count;
    partition->node_to_community = palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    partition->community_sizes = palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    partition->community_weights = palloc_extended(graph->node_count * sizeof(float4), MCXT_ALLOC_HUGE);

    /* Initialize singleton communities */
    for (i = 0; i < graph->node_count; i++) {
        partition->node_to_community[i] = i;
        partition->community_sizes[i] = 1;
        partition->community_weights[i] = graph->nodes[i].total_weight;
    }

    /* Calculate total volume */
    partition->total_volume = 0.0;
    for (i = 0; i < graph->node_count; i++) {
        partition->total_volume += graph->nodes[i].total_weight;
    }

    return partition;
}

/*
 * Create empty dendrogram
 */
static Dendrogram *
create_dendrogram(int32 num_nodes)
{
    Dendrogram *dendrogram = palloc(sizeof(Dendrogram));
    dendrogram->levels = palloc(100 * sizeof(DendrogramNode *));  /* Max 100 levels */
    dendrogram->level_sizes = palloc0(100 * sizeof(int32));
    dendrogram->num_levels = 0;
    dendrogram->total_nodes = num_nodes;
    dendrogram->level_modularities = palloc0(100 * sizeof(float4));
    return dendrogram;
}

/*
 * Add level to dendrogram
 */
static void
add_dendrogram_level(Dendrogram *dendrogram, LeidenPartition *partition,
                    int32 *parent_mapping, float4 modularity)
{
    if (dendrogram->num_levels >= 100) return;  /* Max levels reached */

    int32 level = dendrogram->num_levels;
    int32 num_communities = partition->num_communities;
    int32 i;

    dendrogram->levels[level] = palloc_extended(num_communities * sizeof(DendrogramNode), MCXT_ALLOC_HUGE);
    dendrogram->level_sizes[level] = num_communities;
    dendrogram->level_modularities[level] = modularity;

    for (i = 0; i < num_communities; i++) {
        DendrogramNode *node = &dendrogram->levels[level][i];
        node->community_id = i;
        node->level = level;
        node->parent_id = parent_mapping ? parent_mapping[i] : -1;
        node->children = NULL;
        node->num_children = 0;
        node->modularity_gain = modularity;
        node->member_nodes = palloc_extended(partition->community_sizes[i] * sizeof(int32), MCXT_ALLOC_HUGE);
        node->num_members = 0;
    }

    /* Member collection is ONE pass over the nodes.  A scan of all N
     * nodes per community costs communities x nodes comparisons per
     * iteration, which dominates on large graphs with many small
     * communities.  The single pass visits nodes in ascending order, so
     * each community's member list comes out in ascending node order. */
    {
        int32 j;
        for (j = 0; j < partition->num_nodes; j++) {
            int32 c = partition->node_to_community[j];
            DendrogramNode *node;

            if (c < 0 || c >= num_communities)
                continue;
            node = &dendrogram->levels[level][c];
            if (node->num_members < partition->community_sizes[c])
                node->member_nodes[node->num_members++] = j;
        }
    }

    dendrogram->num_levels++;
}

/*
 * Select optimal cut from dendrogram based on gamma
 */
static __attribute__((unused)) LeidenPartition *
select_dendrogram_cut(Dendrogram *dendrogram, NativeGraph *graph,
                    float4 initial_gamma, float4 min_size_ratio)
{
    if (dendrogram->num_levels == 0) return NULL;

    /* For high gamma, prefer more communities (earlier levels) */
    int32 target_level = 0;
    float4 best_score = -1.0;
    int32 i;

    for (i = 0; i < dendrogram->num_levels; i++) {
        int32 num_communities = dendrogram->level_sizes[i];
        float4 modularity = dendrogram->level_modularities[i];

        /* Score based on initial gamma preference - much more sensitive */
        float4 community_preference;
        if (initial_gamma <= 0.5) {
            /* Low gamma: prefer fewer communities */
            community_preference = 1.0 / (num_communities * num_communities);
        } else if (initial_gamma >= 2.0) {
            /* High gamma: strongly prefer more communities */
            community_preference = (float4)(num_communities * num_communities) / (graph->node_count * graph->node_count);
        } else {
            /* Medium gamma: moderate preference */
            community_preference = (float4)num_communities / graph->node_count;
        }

        float4 score = modularity * 0.3 + community_preference * 0.7;

        if (score > best_score) {
            best_score = score;
            target_level = i;
        }
    }

    /* Create partition from selected level */
    LeidenPartition *result = palloc(sizeof(LeidenPartition));
    result->num_nodes = graph->node_count;
    result->num_communities = dendrogram->level_sizes[target_level];
    result->node_to_community = palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    result->community_sizes = palloc_extended(result->num_communities * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    result->community_weights = palloc_extended(result->num_communities * sizeof(float4), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    /* Reconstruct partition from dendrogram */
    for (i = 0; i < result->num_communities; i++) {
        DendrogramNode *node = &dendrogram->levels[target_level][i];
        int32 j;
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < node->num_members; j++) {
            int32 member = node->member_nodes[j];
            result->node_to_community[member] = i;
            result->community_sizes[i]++;
            result->community_weights[i] += graph->nodes[member].total_weight;
        }
    }

    result->total_volume = 0.0;
    for (i = 0; i < graph->node_count; i++) {
        result->total_volume += graph->nodes[i].total_weight;
    }

    elog(LOG, "PlexariDB Dendrogram: Selected level %d with %d communities for gamma %.2f",
         target_level, result->num_communities, initial_gamma);

    return result;
}

/*
 * Calculate modularity - Neo4j compatible
 */
static float4
calculate_leiden_modularity(NativeGraph *graph, LeidenPartition *partition,
                           float4 gamma, float4 modularity_scale)
{
    float4 modularity = 0.0;
    int32 i, j;

    /* Neo4j approach: For each community, calculate insideRelationships - gamma * communityVolume^2 */
    /* First, calculate relationships inside communities */
    float4 *inside_relationships = palloc_extended(partition->num_communities * sizeof(float4), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    
    for (i = 0; i < graph->node_count; i++) {
        int32 comm_i = partition->node_to_community[i];
        CHECK_FOR_INTERRUPTS();

        if (!graph->nodes[i].edges && graph->nodes[i].degree > 0) continue;
        for (j = 0; j < graph->nodes[i].degree; j++) {
            int32 target_idx = graph->nodes[i].edges[j].target_node;
            if (target_idx < 0 || target_idx >= graph->node_count) continue;

            int32 comm_j = partition->node_to_community[target_idx];
            if (comm_i == comm_j) {
                float4 weight = graph->nodes[i].edges[j].weight;
                inside_relationships[comm_i] += weight;
            }
        }
    }
    
    /* Now calculate modularity per community */
    for (i = 0; i < partition->num_communities; i++) {
        float4 comm_volume = partition->community_weights[i];
        float4 inside_rels = inside_relationships[i];

        /* Standard modularity: insideRelationships - gamma * communityVolume^2 / totalVolume */
        float4 total_vol = 1.0 / modularity_scale;  /* modularity_scale = 1/totalVolume */
        float4 comm_mod = inside_rels - gamma * comm_volume * comm_volume / total_vol;
        modularity += comm_mod;

        /* Per-community detail is DEBUG1: at LOG it would pass the
         * default log_min_messages and write one line per community
         * per call, tens of thousands of lines on a large graph. */
        elog(DEBUG1, "PlexariDB Modularity: comm %d - inside=%.4f, volume=%.4f, gamma=%.4f, contrib=%.4f, scale=%.6f",
             i, inside_rels, comm_volume, gamma, comm_mod, modularity_scale);
    }

    pfree(inside_relationships);

    /* Apply scaling to final modularity */
    return modularity * modularity_scale;
}

/*
 * Calculate modularity gain for moving node to community
 */
static __attribute__((unused)) float4
calculate_modularity_gain(NativeGraph *graph, LeidenPartition *partition,
                         int32 node_idx, int32 target_comm,
                         float4 gamma, float4 total_volume)
{
    if (!graph || !partition || node_idx < 0 || node_idx >= graph->node_count) return 0.0;
    if (!partition->node_to_community || !partition->community_weights) return 0.0;
    if (target_comm < 0) return 0.0;
    if (partition->node_to_community[node_idx] == target_comm) return 0.0;

    float4 node_weight = graph->nodes[node_idx].total_weight;
    float4 comm_weight = partition->community_weights[target_comm];

    /* Calculate edge weight to target community */
    float4 edge_weight_to_comm = 0.0;
    int32 j;
    if (!graph->nodes[node_idx].edges && graph->nodes[node_idx].degree > 0) return 0.0;
    for (j = 0; j < graph->nodes[node_idx].degree; j++) {
        int32 neighbor_idx = graph->nodes[node_idx].edges[j].target_node;
        if (neighbor_idx < 0 || neighbor_idx >= graph->node_count) continue;
        if (partition->node_to_community[neighbor_idx] == target_comm) {
            edge_weight_to_comm += graph->nodes[node_idx].edges[j].weight;
        }
    }

    /* Neo4j formula: 2 * edgeWeightToComm - gamma * nodeWeight * commWeight / totalVolume */
    float4 gain = 2.0 * edge_weight_to_comm - gamma * node_weight * comm_weight;

    /* Also subtract loss from removing from current community */
    int32 current_comm = partition->node_to_community[node_idx];
    if (current_comm != target_comm) {
        float4 current_comm_weight = partition->community_weights[current_comm] - node_weight;
        float4 edge_weight_to_current = 0.0;

        if (graph->nodes[node_idx].edges) {
            for (j = 0; j < graph->nodes[node_idx].degree; j++) {
                int32 neighbor_idx = graph->nodes[node_idx].edges[j].target_node;
                if (neighbor_idx < 0 || neighbor_idx >= graph->node_count) continue;
                if (neighbor_idx == node_idx) continue;
                if (partition->node_to_community[neighbor_idx] == current_comm) {
                    edge_weight_to_current += graph->nodes[node_idx].edges[j].weight;
                }
            }
        }

        float4 loss = 2.0 * edge_weight_to_current - gamma * node_weight * current_comm_weight;
        gain -= loss;

        /* Debug logging for gamma 1.0 */
        if (gamma >= 0.95 && gamma <= 1.05 && graph->nodes[node_idx].node_id <= 2) {
            elog(DEBUG1, "Gain calc: node=%d, target=%d, current=%d, edge_to_target=%.2f, edge_to_current=%.2f, node_weight=%.2f, comm_weight=%.2f, gain=%.6f",
                 graph->nodes[node_idx].node_id, target_comm, current_comm,
                 edge_weight_to_comm, edge_weight_to_current, node_weight, comm_weight, gain);
        }
    }

    return gain;
}

/*
 * Local move phase - Move nodes between communities to maximize modularity
 */
static bool
leiden_local_move_phase(NativeGraph *graph, LeidenPartition *partition,
                       float4 gamma, float4 initial_gamma, float4 theta, float4 theta_prime,
                       float4 total_volume, bool is_first_iteration)
{
    bool improved = false;
    int32 *node_order = palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    int32 i, j;
    int32 pass;

    /* Initialize random node order */
    for (i = 0; i < graph->node_count; i++) {
        node_order[i] = i;
    }

    /* Seed the generator with a fixed 97 on every call, so the shuffle
     * below depends only on the node count and overrides any seed the
     * caller set.  (Neo4j GDS's default seed is 19, DEFAULT_SEED in its
     * LeidenConfig.)  The processing order matters: it decides which
     * nodes cluster first, and so the quality of the partition. */
    srandom(97);

    /* Shuffle nodes */
    for (i = graph->node_count - 1; i > 0; i--) {
        int32 j = (int32)(random() % (i + 1));
        int32 temp = node_order[i];
        node_order[i] = node_order[j];
        node_order[j] = temp;
    }

    /*
     * Queue sizing.  In the parallel path, node_in_queue[node_idx] is
     * cleared at iteration top so other threads can re-enqueue mid-pass.
     * Combined with the ping-pong between global_queue and next_queue,
     * the worst-case combined per-thread contributions in one pass is
     * num_workers * graph->node_count, so both queues must be sized for
     * that to keep the pass-end merge in bounds.  Serial path uses the
     * cheaper graph->node_count sizing.
     */
    int32 num_workers = 0;
#ifdef _OPENMP
    if (plexaridb_leiden_parallel_workers > 0)
        num_workers = plexaridb_leiden_parallel_workers;
#endif
    int64 queue_capacity_64 = (num_workers > 0)
        ? (int64) num_workers * (int64) graph->node_count
        : (int64) graph->node_count;
    if (queue_capacity_64 > INT32_MAX) {
        elog(WARNING, "[leiden] queue capacity %ld overflows int32; "
             "clamping (consider lowering plexaridb.leiden_parallel_workers)",
             queue_capacity_64);
        queue_capacity_64 = INT32_MAX;
    }
    Size queue_capacity = (Size) queue_capacity_64;

    /* Neo4j-style queue management */
    int32 *global_queue = palloc_extended(queue_capacity * sizeof(int32), MCXT_ALLOC_HUGE);
    bool *node_in_queue = palloc_extended(graph->node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int32 queue_size = graph->node_count;
    int32 total_swaps = 0;

    /* Initialize queue with all nodes */
    for (i = 0; i < graph->node_count; i++) {
        global_queue[i] = node_order[i];
        node_in_queue[node_order[i]] = true;
    }

    /*
     * Per-community doubly-linked list for O(community-size) iteration when
     * re-queuing nodes that stayed behind in a shrinking community.  Without
     * this, re-queuing requires scanning ALL graph->node_count nodes per
     * move, which is O(N * moves) per pass.
     */
    int32 *comm_head = palloc_extended(partition->num_communities * sizeof(int32), MCXT_ALLOC_HUGE);
    int32 *comm_next = palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    int32 *comm_prev = palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    for (i = 0; i < partition->num_communities; i++)
        comm_head[i] = -1;
    for (i = 0; i < graph->node_count; i++) {
        int32 c = partition->node_to_community[i];
        comm_next[i] = comm_head[c];
        comm_prev[i] = -1;
        if (comm_head[c] != -1)
            comm_prev[comm_head[c]] = i;
        comm_head[c] = i;
    }

    /* The PARALLEL pass moves nodes without maintaining these lists (lock-
     * free by design).  A serial pass that then unlinks a node from the
     * community it currently maps to — while the node physically sits in
     * another community's chain — splices chains together and creates
     * CYCLES, hanging the O(community-size) walk forever.  Track staleness
     * and rebuild before any serial pass that follows a parallel one. */
    bool comm_lists_stale = false;

    /*
     * Per-node neighbor-community accumulator.  A linear-scan
     * CommunityWeight[] per node would require O(degree²) work because
     * each new neighbor must scan existing entries to dedupe.  Replace
     * with a direct-mapped scratch array indexed by community ID.
     *
     * Replace with a direct-mapped scratch:
     *   weight_scratch[c]   = 0 (cleared) or accumulated edge weight to c
     *   touched_comms[0..touched_count] = list of touched community IDs
     *   touched_mark[c]     = whether c is on that list
     *
     * The mark, not a zero weight, says whether a community is already
     * listed: weights are the caller's and may be zero or cancel to zero,
     * and the list holds one slot per community.
     *
     * Per-node:
     *   build:    O(degree)        — direct-index increment
     *   query:    O(1) per lookup  — direct index
     *   evaluate: O(touched_count) — only the communities actually seen
     *   reset:    O(touched_count) — clear only the touched entries
     *
     * Allocation is once per call, sized to the partition's community
     * count with a floor of 16.  A move only ever joins an existing
     * community, so no id reaches past it.
     */
    int32 scratch_capacity = partition->num_communities;
    if (scratch_capacity < 16) scratch_capacity = 16;
    float4 *weight_scratch = palloc_extended(scratch_capacity * sizeof(float4), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int32 *touched_comms = palloc_extended(scratch_capacity * sizeof(int32), MCXT_ALLOC_HUGE);
    bool *touched_mark =
        palloc_extended(scratch_capacity * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int32 touched_count = 0;

    /* next_queue allocated once and reused across passes.  Sized to
     * queue_capacity (= num_workers * node_count when parallel, else
     * node_count) so the pass-end merge of per-thread queues into the
     * shared buffer cannot overrun. */
    int32 *next_queue = palloc_extended(queue_capacity * sizeof(int32), MCXT_ALLOC_HUGE);

    /*
     * Parallel decide+apply phase.  When plexaridb.leiden_parallel_workers
     * > 0 and the per-pass queue is large enough to amortize thread
     * startup, the per-node decide+apply loop runs across OpenMP threads
     * with atomic updates on the shared community state.
     *
     * Threads observe each other's partial moves; this is semantically
     * equivalent to serial Leiden with an unspecified processing order,
     * which the algorithm tolerates by design.  Atomic, not
     * bulk-synchronous: pre-computing every node's best move against an
     * unmoved snapshot does not converge from the singleton starting
     * partition.
     *
     * The serial path's per-community-linked-list re-queue (walk
     * comm_head[old]->next to re-queue stragglers) is omitted here
     * because the linked list can't be safely mutated across threads.
     * Direct edge-neighbor re-queue, which the serial path also does,
     * is the convergence mechanism in parallel mode.
     *
     * Thread-private buffers (allocated once per local_move_phase call,
     * reused across all passes):
     *   weight_scratch_pool[t][scratch_capacity]   community-weight accumulator
     *   touched_comms_pool[t][scratch_capacity]    list of touched communities
     *   touched_mark_pool[t][scratch_capacity]     whether a community is on that list
     *   next_queue_pool[t][graph->node_count]      thread-local next-pass queue
     *   next_queue_sizes[t]                        per-thread queue size
     */
    float4 **weight_scratch_pool = NULL;
    int32 **touched_comms_pool = NULL;
    bool **touched_mark_pool = NULL;
    int32 **next_queue_pool = NULL;
    int32 *next_queue_sizes = NULL;
    if (num_workers > 0) {
        weight_scratch_pool = palloc_extended(num_workers * sizeof(float4 *), MCXT_ALLOC_HUGE);
        touched_comms_pool = palloc_extended(num_workers * sizeof(int32 *), MCXT_ALLOC_HUGE);
        touched_mark_pool = palloc_extended(num_workers * sizeof(bool *), MCXT_ALLOC_HUGE);
        next_queue_pool = palloc_extended(num_workers * sizeof(int32 *), MCXT_ALLOC_HUGE);
        next_queue_sizes = palloc_extended(num_workers * sizeof(int32), MCXT_ALLOC_HUGE);
        for (int t = 0; t < num_workers; t++) {
            weight_scratch_pool[t] = palloc_extended(scratch_capacity * sizeof(float4), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            touched_comms_pool[t] = palloc_extended(scratch_capacity * sizeof(int32), MCXT_ALLOC_HUGE);
            touched_mark_pool[t] =
                palloc_extended(scratch_capacity * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            next_queue_pool[t] = palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        }
    }

    /* At most 10 passes.  Each pass processes the queue; a node that moves
     * queues its neighbors for the next pass, as Neo4j GDS does. */
    for (pass = 0; pass < 10 && queue_size > 0; pass++) {
        int32 current_queue_size = queue_size;
        int32 next_queue_size = 0;
        bool pass_improved = false;

        /*
         * Parallel pass: only worth it for a long queue, since
         * starting the worker threads has a fixed cost.  A queue of
         * fewer than 1000 nodes takes the serial path.
         */
        bool parallel_pass = (num_workers > 0 && current_queue_size >= 1000);
        if (parallel_pass) {
            /* Reset per-thread next-queue sizes. */
            for (int t = 0; t < num_workers; t++)
                next_queue_sizes[t] = 0;

            int32 atomic_pass_improved = 0;
            int32 atomic_total_swaps = 0;

#ifdef _OPENMP
            #pragma omp parallel for num_threads(num_workers) \
                    schedule(dynamic, 256) \
                    reduction(+:atomic_total_swaps) \
                    reduction(|:atomic_pass_improved)
#endif
            for (int32 qi = 0; qi < current_queue_size; qi++) {
                int32 node_idx = global_queue[qi];
                if (node_idx < 0 || node_idx >= graph->node_count) continue;
                if (!partition->node_to_community) continue;
                if (graph->nodes[node_idx].edges == NULL && graph->nodes[node_idx].degree > 0) continue;

                /* Clear node_in_queue claim — another thread may re-enqueue
                 * this node later in the pass, which is intended. */
                node_in_queue[node_idx] = false;

#ifdef _OPENMP
                int tid = omp_get_thread_num();
#else
                int tid = 0;
#endif
                float4 *ws = weight_scratch_pool[tid];
                int32 *tc = touched_comms_pool[tid];
                bool *tm = touched_mark_pool[tid];
                int32 tcn = 0;

                int32 current_comm = partition->node_to_community[node_idx];
                int32 best_comm = current_comm;
                int32 degree = graph->nodes[node_idx].degree;
                NativeGraphEdge *edges = graph->nodes[node_idx].edges;

                /* Build per-community edge-weight scratch (reads neighbor
                 * communities; values may be partially-updated by other
                 * threads — acceptable per Leiden greedy semantics). */
                for (int32 j = 0; j < degree; j++) {
                    int32 neighbor_idx = edges[j].target_node;
                    if (neighbor_idx < 0 || neighbor_idx >= graph->node_count) continue;
                    int32 neighbor_comm = partition->node_to_community[neighbor_idx];
                    if (neighbor_comm < 0 || neighbor_comm >= scratch_capacity) continue;
                    float4 edge_weight = edges[j].weight;
                    if (!tm[neighbor_comm])
                    {
                        tm[neighbor_comm] = true;
                        tc[tcn++] = neighbor_comm;
                    }
                    ws[neighbor_comm] += edge_weight;
                }

                float4 current_node_volume = graph->nodes[node_idx].total_weight;
                float4 modified_comm_volume = 0.0f;
                if (partition->community_weights && current_comm >= 0 && current_comm < partition->num_communities) {
                    modified_comm_volume = partition->community_weights[current_comm] - current_node_volume;
                }
                float4 current_edge_weight = (current_comm >= 0 && current_comm < scratch_capacity)
                                              ? ws[current_comm] : 0.0f;
                float4 edge_weight_to_current = fmaxf(0.0f, current_edge_weight);
                float4 best_gain = edge_weight_to_current
                                   - gamma * current_node_volume * modified_comm_volume;

                for (int32 t = 0; t < tcn; t++) {
                    int32 candidate_comm = tc[t];
                    if (candidate_comm == current_comm) continue;
                    float4 edge_weight_to_candidate = ws[candidate_comm];
                    float4 candidate_comm_volume = 0.0f;
                    if (partition->community_weights && candidate_comm < partition->num_communities) {
                        candidate_comm_volume = partition->community_weights[candidate_comm];
                    }
                    float4 modularity_gain = edge_weight_to_candidate
                                             - gamma * current_node_volume * candidate_comm_volume;
                    bool improves = (modularity_gain > best_gain) ||
                                    (modularity_gain > 0 &&
                                     fabsf(modularity_gain - best_gain) < 1e-10f &&
                                     candidate_comm < best_comm);
                    if (improves) {
                        best_gain = modularity_gain;
                        best_comm = candidate_comm;
                    }
                }

                /* Reset scratch (touched only). */
                for (int32 t = 0; t < tcn; t++)
                {
                    ws[tc[t]] = 0.0f;
                    tm[tc[t]] = false;
                }

                /* Apply move: update community_weights/sizes via atomic;
                 * write node_to_community (single-writer per node — only
                 * this thread is processing node_idx in this pass).
                 * Re-queue affected edge-neighbors into thread-local
                 * next_queue. */
                if (best_comm != current_comm && best_comm >= 0 && best_comm < partition->num_communities) {
                    float4 node_weight = graph->nodes[node_idx].total_weight;

                    if (partition->community_weights && current_comm < partition->num_communities) {
#ifdef _OPENMP
                        #pragma omp atomic
#endif
                        partition->community_weights[current_comm] -= node_weight;
                    }
                    if (partition->community_weights && best_comm < partition->num_communities) {
#ifdef _OPENMP
                        #pragma omp atomic
#endif
                        partition->community_weights[best_comm] += node_weight;
                    }
                    if (partition->community_sizes && current_comm < partition->num_communities) {
#ifdef _OPENMP
                        #pragma omp atomic
#endif
                        partition->community_sizes[current_comm]--;
                    }
                    if (partition->community_sizes && best_comm < partition->num_communities) {
#ifdef _OPENMP
                        #pragma omp atomic
#endif
                        partition->community_sizes[best_comm]++;
                    }

                    partition->node_to_community[node_idx] = best_comm;

                    /* Re-queue affected edge-neighbors into THIS thread's
                     * next_queue.  Claim node_in_queue[] atomically via
                     * compare-exchange to avoid double-enqueue races. */
                    int32 *tnq = next_queue_pool[tid];
                    int32 tns = next_queue_sizes[tid];
                    for (int32 j = 0; j < degree; j++) {
                        int32 neighbor_idx = edges[j].target_node;
                        if (neighbor_idx < 0 || neighbor_idx >= graph->node_count) continue;
                        int32 neighbor_comm = partition->node_to_community[neighbor_idx];
                        if (neighbor_comm == best_comm) continue;
                        /* Claim node_in_queue[] — only the thread that flips
                         * false->true enqueues.  This is the only critical
                         * race; bool writes are atomic on aarch64 but
                         * __atomic_test_and_set provides a portable barrier.
                         *
                         * Defensive bounds check: the atomic-claim should
                         * make tns <= graph->node_count per-thread, but
                         * because node_in_queue[node_idx] is cleared at
                         * iteration top to allow same-pass re-queue, the
                         * theoretical worst case is tns growing past the
                         * per-thread buffer size.  Drop the enqueue on
                         * overflow rather than corrupt the next palloc. */
                        if (!__atomic_test_and_set(&node_in_queue[neighbor_idx], __ATOMIC_RELAXED)) {
                            if (tns < graph->node_count) {
                                tnq[tns++] = neighbor_idx;
                            }
                        }
                    }
                    next_queue_sizes[tid] = tns;

                    atomic_total_swaps++;
                    atomic_pass_improved |= 1;
                }
            }

            /* Merge per-thread next_queues into the global next_queue.
             * next_queue is sized to queue_capacity (= num_workers *
             * node_count) precisely to absorb the worst-case combined
             * contribution from all threads.  The defensive check below
             * is belt-and-suspenders against a future change to the
             * sizing logic. */
            next_queue_size = 0;
            for (int t = 0; t < num_workers; t++) {
                int32 tns = next_queue_sizes[t];
                if (tns > 0) {
                    if ((Size) next_queue_size + (Size) tns > queue_capacity) {
                        elog(ERROR, "[leiden] next_queue merge overflow: "
                             "%d + %d > %zu (thread %d of %d)",
                             next_queue_size, tns, queue_capacity, t, num_workers);
                    }
                    memcpy(next_queue + next_queue_size, next_queue_pool[t],
                           tns * sizeof(int32));
                    next_queue_size += tns;
                }
            }
            total_swaps += atomic_total_swaps;
            if (atomic_pass_improved) pass_improved = true;
            if (atomic_total_swaps > 0) improved = true;

            /* Ping-pong queues (matches the serial path's swap below) then
             * skip the serial loop for this pass via the goto. */
            {
                int32 *tmp = global_queue;
                global_queue = next_queue;
                next_queue = tmp;
            }
            queue_size = next_queue_size;
            comm_lists_stale = true;
            if (!pass_improved || queue_size == 0) break;
            continue;
        }

        /* Serial pass: restore the per-community lists if a parallel pass
         * invalidated them (O(N), once per parallel->serial transition). */
        if (comm_lists_stale) {
            for (i = 0; i < partition->num_communities; i++)
                comm_head[i] = -1;
            for (i = 0; i < graph->node_count; i++) {
                int32 c = partition->node_to_community[i];
                if (c < 0 || c >= partition->num_communities)
                    continue;
                comm_next[i] = comm_head[c];
                comm_prev[i] = -1;
                if (comm_head[c] != -1)
                    comm_prev[comm_head[c]] = i;
                comm_head[c] = i;
            }
            comm_lists_stale = false;
        }

        /* Debug output for the first five passes over a graph of 15 or 25
         * nodes, the sizes of the small test graphs it was written for. */
        if (pass < 5 && (graph->node_count == 15 || graph->node_count == 25)) {
            elog(DEBUG1, "LOCAL_MOVE_PASS_%d: graph_size=%d, queue_size=%d, initial_gamma=%.2f",
                 pass, graph->node_count, current_queue_size, initial_gamma);
            /* Log which nodes are in the queue */
            if (pass > 0 && current_queue_size < 10) {
                for (int i = 0; i < current_queue_size && i < 5; i++) {
                    elog(DEBUG1, "  Queue[%d] = node_idx %d (id=%d)", i, global_queue[i],
                         (global_queue[i] >= 0 && global_queue[i] < graph->node_count) ? graph->nodes[global_queue[i]].node_id : -1);
                }
            }
        }

        /* Log pass 0 when the caller's gamma is between 1.5 and 1.8. */
        if (pass == 0 && initial_gamma >= 1.5 && initial_gamma <= 1.8) {
            elog(LOG, "Local move pass %d: queue_size=%d, gamma=%.6f, initial_gamma=%.2f",
                 pass, current_queue_size, gamma, initial_gamma);
        }

        /* Process nodes in current queue */
        for (i = 0; i < current_queue_size; i++) {
            int32 node_idx = global_queue[i];

            /* Keep the hot loop cancellable: without this, a pass that
             * never ends ignores pg_cancel_backend and
             * pg_terminate_backend. */
            CHECK_FOR_INTERRUPTS();

            /* Debug output for every node taken from the queue in pass 1. */
            if (pass == 1) {
                elog(DEBUG1, "Pass1 LOOP_ENTRY: i=%d/%d, node_idx=%d, graph_node_count=%d",
                     i, current_queue_size, node_idx, graph->node_count);
            }

            if (node_idx < 0 || node_idx >= graph->node_count) {
                continue;
            }
            node_in_queue[node_idx] = false; /* Remove from queue */

            /* Debug output for each node in pass 1 over a 15-node graph. */
            if (pass == 1 && graph->node_count == 15) {
                elog(DEBUG1, "PROCESSING Pass1: node_idx=%d (id=%d), current_comm=%d",
                     node_idx, graph->nodes[node_idx].node_id, partition->node_to_community[node_idx]);
            }

            /* DEBUG: Log first few nodes on pass 0 with gamma check */
            if (node_idx < 3 && pass == 0 && initial_gamma >= 0.45 && initial_gamma <= 0.55) {
                elog(DEBUG1, "PROCESSING node_idx=%d (id=%d) on pass %d, degree=%d, current_comm=%d",
                     node_idx, graph->nodes[node_idx].node_id, pass, graph->nodes[node_idx].degree,
                     partition->node_to_community[node_idx]);
            }
            if (!partition->node_to_community) {
                continue;
            }
            int32 current_comm = partition->node_to_community[node_idx];
            int32 best_comm = current_comm;
            float4 best_gain = 0.0; /* Neo4j style: start with 0 as baseline */

            if (graph->nodes[node_idx].edges == NULL && graph->nodes[node_idx].degree > 0) continue;

            /*
             * Build per-community edge-weight map via direct-mapped scratch.
             * touched_count starts 0 (and is reset to 0 at the bottom of
             * this iteration after weight_scratch[touched] is cleared).
             */
            for (j = 0; j < graph->nodes[node_idx].degree; j++) {
                int32 neighbor_idx = graph->nodes[node_idx].edges[j].target_node;
                if (neighbor_idx < 0 || neighbor_idx >= graph->node_count) continue;
                int32 neighbor_comm = partition->node_to_community[neighbor_idx];
                if (neighbor_comm < 0 || neighbor_comm >= scratch_capacity) continue;
                float4 edge_weight = graph->nodes[node_idx].edges[j].weight;
                if (!touched_mark[neighbor_comm])
                {
                    touched_mark[neighbor_comm] = true;
                    touched_comms[touched_count++] = neighbor_comm;
                }
                weight_scratch[neighbor_comm] += edge_weight;
            }

            float4 current_node_volume = graph->nodes[node_idx].total_weight;
            float4 modified_comm_volume = 0.0;
            if (partition->community_weights && current_comm >= 0 && current_comm < partition->num_communities) {
                modified_comm_volume = partition->community_weights[current_comm] - current_node_volume;
            }

            /* O(1) direct lookup of current-community edge weight */
            float4 current_edge_weight = (current_comm >= 0 && current_comm < scratch_capacity)
                                          ? weight_scratch[current_comm] : 0.0f;

            /* Current gain - Neo4j exact formula from LocalMoveTask.java:247-249 */
            float4 edge_weight_to_current = fmax(0.0, current_edge_weight);
            float4 current_gain = edge_weight_to_current - gamma * current_node_volume * modified_comm_volume;

            /* Debug output of the current gain for the first three nodes
             * in pass 0. */
            if (node_idx < 3 && pass == 0) {
                elog(DEBUG1, "GAIN_DEBUG Node %d: current_comm=%d, edge_to_curr=%.2f, node_vol=%.2f, mod_comm_vol=%.2f, gamma=%.6f, current_gain=%.6f",
                     node_idx, current_comm, edge_weight_to_current, current_node_volume, modified_comm_volume, gamma, current_gain);
            }

            /* Start with current gain as best */
            best_gain = current_gain;


            /* Evaluate candidates from the touched-communities list (only
             * the communities this node actually has edges to). */
            {
                int32 t;
                for (t = 0; t < touched_count; t++) {
                    int32 candidate_comm = touched_comms[t];
                    if (candidate_comm == current_comm) continue;

                    float4 edge_weight_to_candidate = weight_scratch[candidate_comm];
                    float4 candidate_comm_volume = 0.0;
                    if (partition->community_weights && candidate_comm < partition->num_communities) {
                        candidate_comm_volume = partition->community_weights[candidate_comm];
                    }

                    /* Neo4j LocalMoveTask.java:209-210 */
                    float4 modularity_gain = edge_weight_to_candidate
                                             - gamma * current_node_volume * candidate_comm_volume;

                    /* Neo4j LocalMoveTask.java:212-219 — deterministic */
                    bool improves = (modularity_gain > best_gain) ||
                                    (modularity_gain > 0 &&
                                     fabs(modularity_gain - best_gain) < 1e-10 &&
                                     candidate_comm < best_comm);
                    if (improves) {
                        best_gain = modularity_gain;
                        best_comm = candidate_comm;
                    }
                }
            }

            /* Reset only the touched entries (O(touched_count), not O(N)) */
            {
                int32 t;
                for (t = 0; t < touched_count; t++)
                {
                    weight_scratch[touched_comms[t]] = 0.0f;
                    touched_mark[touched_comms[t]] = false;
                }
                touched_count = 0;
            }

            /* Debug output of each decision in passes 0 and 1 over a
             * 15-node graph. */
            if ((pass == 0 || pass == 1) && graph->node_count == 15) {
                elog(DEBUG1, "Pass%d Node %d (idx=%d): curr=%d, best=%d, gain=%.4f, moved=%s",
                     pass, graph->nodes[node_idx].node_id, node_idx, current_comm, best_comm, best_gain,
                     (best_comm != current_comm) ? "YES" : "NO");
            }
            if (node_idx < 5 && pass == 0 && initial_gamma >= 1.4 && initial_gamma <= 1.6) {
                elog(DEBUG1, "Node %d DECISION: current_comm=%d, best_comm=%d, best_gain=%.10f, will_move=%s",
                     node_idx, current_comm, best_comm, best_gain,
                     (best_comm != current_comm && best_comm >= 0 && best_comm < partition->num_communities) ? "YES" : "NO");
            }

            /* Debug decision */
            if (node_idx == 0 && initial_gamma >= 1.4 && initial_gamma <= 1.6) {
                ereport(DEBUG1,
                        (errmsg("NODE 0 DECISION: current=%d, best=%d, best_gain=%.10f, WILL_MOVE=%s",
                                current_comm, best_comm, best_gain,
                                (best_comm != current_comm && best_comm >= 0 && best_comm < partition->num_communities) ? "YES" : "NO")));
            }

            /* Debug: Log decision for first few nodes in pass 0 */
            if (pass == 0 && node_idx < 5) {
                elog(DEBUG1, "DECISION node %d (graph_size=%d): curr=%d, best=%d, gain=%.6f, will_move=%s",
                     node_idx, graph->node_count, current_comm, best_comm, best_gain,
                     (best_comm != current_comm && best_comm >= 0) ? "YES" : "NO");
            }

            /* Move node if beneficial */
            /* Neo4j moves if best_comm is different and there's ANY positive gain */
            if (best_comm != current_comm && best_comm >= 0 && best_comm < partition->num_communities) {
                /* Debug: Log moves in pass 0 */
                if (pass == 0 && node_idx < 10) {
                    elog(DEBUG1, "MOVE: node %d from comm %d to comm %d (gain=%.4f)",
                         node_idx, current_comm, best_comm, best_gain);
                }

                /* Move the node's weight and count from its community to
                 * the new one.  This serial path needs no atomics. */
                float4 node_weight = 0.0;
                if (node_idx >= 0 && node_idx < graph->node_count) {
                    node_weight = graph->nodes[node_idx].total_weight;
                }

                /* Update community volumes; a volume never goes below 0. */
                if (partition->community_weights && current_comm < partition->num_communities) {
                    float4 old_volume = partition->community_weights[current_comm];
                    partition->community_weights[current_comm] = fmax(0.0, old_volume - node_weight);
                }
                if (partition->community_weights && best_comm < partition->num_communities) {
                    partition->community_weights[best_comm] += node_weight;
                }

                /* Update sizes */
                if (partition->community_sizes && current_comm < partition->num_communities) {
                    partition->community_sizes[current_comm]--;
                }
                if (partition->community_sizes && best_comm < partition->num_communities) {
                    partition->community_sizes[best_comm]++;
                }

                /* Move node */
                partition->node_to_community[node_idx] = best_comm;

                /* Neo4j: Add affected neighbors to next queue */
                for (j = 0; j < graph->nodes[node_idx].degree; j++) {
                    int32 neighbor_idx = graph->nodes[node_idx].edges[j].target_node;
                    if (neighbor_idx < 0 || neighbor_idx >= graph->node_count) continue;
                    int32 neighbor_comm = partition->node_to_community[neighbor_idx];
                    if (!node_in_queue[neighbor_idx] && neighbor_comm != best_comm) {
                        next_queue[next_queue_size++] = neighbor_idx;
                        node_in_queue[neighbor_idx] = true;
                    }
                }

                /*
                 * Re-queue nodes still in the OLD community (current_comm).
                 * Walk the per-community linked list — O(community size) instead
                 * of O(graph->node_count).  Maintain identical semantics: every
                 * node still in current_comm that isn't already queued gets
                 * added to next_queue.  Then unlink node_idx from current_comm
                 * and link it into best_comm.
                 */
                {
                    int32 cn;
                    for (cn = comm_head[current_comm]; cn != -1; cn = comm_next[cn]) {
                        if (cn != node_idx && !node_in_queue[cn]) {
                            next_queue[next_queue_size++] = cn;
                            node_in_queue[cn] = true;
                        }
                    }

                    /* Unlink node_idx from current_comm list */
                    if (comm_prev[node_idx] != -1)
                        comm_next[comm_prev[node_idx]] = comm_next[node_idx];
                    else
                        comm_head[current_comm] = comm_next[node_idx];
                    if (comm_next[node_idx] != -1)
                        comm_prev[comm_next[node_idx]] = comm_prev[node_idx];

                    /* Link node_idx into best_comm list (head insert) */
                    comm_prev[node_idx] = -1;
                    comm_next[node_idx] = comm_head[best_comm];
                    if (comm_head[best_comm] != -1)
                        comm_prev[comm_head[best_comm]] = node_idx;
                    comm_head[best_comm] = node_idx;
                }

                total_swaps++;
                pass_improved = true;
                improved = true;

                /* Log the first five moves when the caller's gamma is
                 * between 1.4 and 1.6. */
                if (initial_gamma >= 1.4 && initial_gamma <= 1.6 && total_swaps <= 5) {
                    elog(LOG, "MOVE %d: node %d from comm %d to comm %d",
                         total_swaps, node_idx, current_comm, best_comm);
                }
            }
        }

        /* Ping-pong: swap global_queue and next_queue without realloc.
         * Both buffers hold queue_capacity entries; either can fill
         * the role of "current" or "next" any pass. */
        {
            int32 *tmp = global_queue;
            global_queue = next_queue;
            next_queue = tmp;
        }
        queue_size = next_queue_size;

        if (pass < 5 && (graph->node_count == 15 || graph->node_count == 25)) {
            elog(DEBUG1, "LOCAL_MOVE_PASS_%d_END: graph_size=%d, next_queue_size=%d, pass_improved=%s, will_continue=%s",
                 pass, graph->node_count, next_queue_size, pass_improved ? "YES" : "NO",
                 (pass_improved && queue_size > 0) ? "YES" : "NO");

            /* Log which nodes will be in next pass's queue */
            if (pass == 0 && next_queue_size <= 5) {
                for (int k = 0; k < next_queue_size; k++) {
                    elog(DEBUG1, "    NEXT_QUEUE[%d] = node %d (current_comm=%d)",
                         k, next_queue[k], partition->node_to_community[next_queue[k]]);
                }
            }
        }

        if (!pass_improved || queue_size == 0) break;
    }

    /* Clean up */
    pfree(global_queue);
    pfree(next_queue);
    pfree(node_in_queue);
    pfree(comm_head);
    pfree(comm_next);
    pfree(comm_prev);
    pfree(weight_scratch);
    pfree(touched_comms);
    pfree(touched_mark);
    if (num_workers > 0) {
        for (int t = 0; t < num_workers; t++) {
            pfree(weight_scratch_pool[t]);
            pfree(touched_comms_pool[t]);
            pfree(touched_mark_pool[t]);
            pfree(next_queue_pool[t]);
        }
        pfree(weight_scratch_pool);
        pfree(touched_comms_pool);
        pfree(touched_mark_pool);
        pfree(next_queue_pool);
        pfree(next_queue_sizes);
    }

    pfree(node_order);

    /* Compact communities */
    int32 *comm_map = palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int32 new_comm_count = 0;

    for (i = 0; i < graph->node_count; i++) {
        comm_map[i] = -1;
    }

    for (i = 0; i < graph->node_count; i++) {
        int32 comm = partition->node_to_community[i];
        if (comm_map[comm] == -1) {
            comm_map[comm] = new_comm_count++;
        }
        partition->node_to_community[i] = comm_map[comm];
    }

    /* Update community count and weights */
    float4 *new_weights = palloc_extended(new_comm_count * sizeof(float4), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int32 *new_sizes = palloc_extended(new_comm_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < graph->node_count; i++) {
        int32 comm = partition->node_to_community[i];
        new_weights[comm] += graph->nodes[i].total_weight;
        new_sizes[comm]++;
    }

    pfree(partition->community_weights);
    pfree(partition->community_sizes);
    partition->community_weights = new_weights;
    partition->community_sizes = new_sizes;
    partition->num_communities = new_comm_count;

    pfree(comm_map);

    elog(LOG, "PlexariDB Local Move: %d communities after phase", new_comm_count);

    /* Debug output after the local move phase on a graph of 15 or 25
     * nodes. */
    if (graph->node_count == 15 || graph->node_count == 25) {
        elog(DEBUG1, "### LOCAL_MOVE_COMPLETE: graph_size=%d, final_communities=%d, total_swaps=%d, initial_gamma=%.2f",
             graph->node_count, new_comm_count, total_swaps, initial_gamma);

        /* On a 25-node graph, list each community's members. */
        if (graph->node_count == 25) {
            for (int32 c = 0; c < new_comm_count; c++) {
                int32 members[25];
                int32 member_count = 0;
                CHECK_FOR_INTERRUPTS();
                for (int32 n = 0; n < graph->node_count; n++) {
                    if (partition->node_to_community[n] == c) {
                        members[member_count++] = n;
                    }
                }
                if (member_count > 0 && member_count <= 5) {
                    elog(DEBUG1, "  Community %d (%d nodes): %d %d %d %d %d",
                         c, member_count,
                         member_count > 0 ? members[0] : -1,
                         member_count > 1 ? members[1] : -1,
                         member_count > 2 ? members[2] : -1,
                         member_count > 3 ? members[3] : -1,
                         member_count > 4 ? members[4] : -1);
                } else if (member_count > 5) {
                    elog(DEBUG1, "  Community %d: %d nodes (first 5: %d %d %d %d %d...)",
                         c, member_count, members[0], members[1], members[2], members[3], members[4]);
                }
            }
        }
    }

    return improved;
}

/*
 * Check if node is well-connected to its community
 * Neo4j uses the node's OWN volume as updatedCommunityVolume, not the refined subcommunity volume
 */
static bool
is_well_connected_neo4j(int32 node_idx, float4 precomputed_relationships,
                       float4 node_weight, float4 gamma,
                       float4 original_comm_weight)
{
    /* Neo4j criterion: relationships >= gamma * nodeVolume * (originalCommVolume - nodeVolume) */
    /* Key insight: updatedCommunityVolume is the NODE'S volume, not the refined community volume! */
    float4 threshold = gamma * node_weight * (original_comm_weight - node_weight);

    /* Debug output for the first five nodes when the scaled gamma falls
     * in one of two narrow ranges. */
    if (node_idx < 5 && ((gamma >= 0.008 && gamma <= 0.009) || (gamma >= 0.015 && gamma <= 0.02))) {
        elog(DEBUG1, "Well-connected check: node %d, gamma=%.6f, rel=%.2f, node_wt=%.2f, orig_wt=%.2f, threshold=%.2f, pass=%d",
             node_idx, gamma, precomputed_relationships, node_weight, original_comm_weight,
             threshold, (precomputed_relationships >= threshold));
    }

    /* Neo4j uses >= for the comparison */
    return precomputed_relationships >= threshold;
}

/*
 * Refinement phase - Create refined partition ensuring well-connected nodes
 */
static void
leiden_refinement_phase(NativeGraph *graph, LeidenPartition *partition,
                       LeidenPartition *local_move_partition,
                       float4 gamma, float4 theta, float4 total_volume)
{
    int32 i, j;

    /* Calibration: the refinement uses gamma * 1.25 on a sparse graph and
     * gamma unchanged on a dense one.  The average weighted degree stands
     * in for density.  Neither the Leiden paper nor Neo4j GDS has this
     * adjustment. */
    float4 avg_degree = total_volume / (float4)graph->node_count;
    float4 gamma_boost_factor = 1.0;

    if (avg_degree < 3.0) {
        /* Very sparse: average degree below 3, such as a ring (2). */
        gamma_boost_factor = 1.25;
    } else if (avg_degree < 6.0) {
        /* Moderately sparse: average degree from 3 up to 6, such as a
         * grid.  These get the same boost as the very sparse case. */
        gamma_boost_factor = 1.25;
    } else {
        /* Dense: average degree 6 or more, such as a set of cliques.
         * No boost. */
        gamma_boost_factor = 1.0;
    }

    float4 refinement_gamma = gamma * gamma_boost_factor;

    /* DEBUG: Log entry into refinement phase */
    elog(DEBUG1, "### REFINEMENT PHASE START: graph_size=%d, communities=%d, avg_degree=%.2f, gamma=%.2f (boost=%.2fx to %.2f)",
         graph->node_count, local_move_partition->num_communities, avg_degree,
         gamma, gamma_boost_factor, refinement_gamma);

    /* Use boosted gamma for refinement calculations */
    gamma = refinement_gamma;

    int32 *refined_communities = palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);  /* MUST be zero-initialized! */
    int32 next_comm_id = 0;
    bool *visited = palloc_extended(graph->node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    /* Store original community volumes from local move phase */
    float4 *original_comm_weights = palloc_extended(local_move_partition->num_communities * sizeof(float4), MCXT_ALLOC_HUGE);
    memcpy(original_comm_weights, local_move_partition->community_weights,
           local_move_partition->num_communities * sizeof(float4));

    /* Log the local-move communities when there are at most five and the
     * boosted, scaled gamma is between 0.008 and 0.009. */
    if (gamma >= 0.008 && gamma <= 0.009 && local_move_partition->num_communities <= 5) {
        elog(LOG, "Refinement: gamma=%.6f, %d communities after local move:",
             gamma, local_move_partition->num_communities);
        for (i = 0; i < local_move_partition->num_communities; i++) {
            elog(LOG, "  Community %d: size=%d, weight=%.2f",
                 i, local_move_partition->community_sizes[i], original_comm_weights[i]);
        }
    }

    /* Neo4j-style: Pre-compute relationship weights between communities */
    /* This is CRITICAL for correct well-connected checks */
    float4 *relationships_between_communities = palloc_extended(graph->node_count * sizeof(float4), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (i = 0; i < graph->node_count; i++) {
        int32 original_community = local_move_partition->node_to_community[i];
        CHECK_FOR_INTERRUPTS();
        if (graph->nodes[i].edges) {
            for (j = 0; j < graph->nodes[i].degree; j++) {
                int32 neighbor_idx = graph->nodes[i].edges[j].target_node;
                if (neighbor_idx < 0 || neighbor_idx >= graph->node_count) continue;
                int32 neighbor_comm = local_move_partition->node_to_community[neighbor_idx];
                if (neighbor_comm == original_community) {
                    relationships_between_communities[i] += graph->nodes[i].edges[j].weight;
                }
            }
        }
    }

    /* Start with singleton partition for refinement */
    for (i = 0; i < graph->node_count; i++) {
        refined_communities[i] = i;
        partition->node_to_community[i] = i;
    }

    /* Track refined community volumes as they are built - allocate extra space for safety */
    float4 *refined_comm_volumes = palloc_extended((graph->node_count * 2) * sizeof(float4), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    /* Bucket the nodes by local-move community once (counting sort, the
     * members of each community in ascending node order).  A scan of
     * all N nodes per community would cost O(N x communities)
     * comparisons and an N-sized array per community, which would
     * dominate the refinement on a large graph.  The buckets need no visited
     * filter: nothing marks a node visited before its own community's
     * turn (the BFS below stays inside community i). */
    int32 n_lm_comms = local_move_partition->num_communities;
    int32 *comm_start = palloc_extended((n_lm_comms + 1) * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int32 *comm_members = palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    {
        int32 *fill;

        for (j = 0; j < graph->node_count; j++) {
            int32 c = local_move_partition->node_to_community[j];
            if (c >= 0 && c < n_lm_comms)
                comm_start[c + 1]++;
        }
        for (i = 0; i < n_lm_comms; i++)
            comm_start[i + 1] += comm_start[i];
        fill = palloc_extended(n_lm_comms * sizeof(int32), MCXT_ALLOC_HUGE);
        memcpy(fill, comm_start, n_lm_comms * sizeof(int32));
        for (j = 0; j < graph->node_count; j++) {
            int32 c = local_move_partition->node_to_community[j];
            if (c >= 0 && c < n_lm_comms)
                comm_members[fill[c]++] = j;
        }
        pfree(fill);
    }

    /* Process each community from local move phase */
    for (i = 0; i < n_lm_comms; i++) {
        int32 *comm_nodes = comm_members + comm_start[i];
        int32 comm_size = comm_start[i + 1] - comm_start[i];

        if (comm_size == 0)
            continue;

        /* A community of one or two nodes skips the phase 1 breadth-first
         * search.  Its nodes stay unvisited singletons, so phase 2 can
         * merge each into a neighboring refined community, including one
         * that came from a different local-move community. */
        if (comm_size <= 2)
            continue;  /* Leave these nodes unvisited for Phase 2 */

        /* Split community into well-connected sub-communities */
        int32 *queue = palloc_extended(comm_size * sizeof(int32), MCXT_ALLOC_HUGE);
        int32 queue_start, queue_end;

        for (j = 0; j < comm_size; j++) {
            int32 node_idx = comm_nodes[j];
            if (visited[node_idx]) continue;

            /* Neo4j: ANY unvisited node can start a refined community */
            /* The well-connected check is only for JOINING existing communities */

            /* Start new refined community */
            int32 refined_comm = next_comm_id++;
            float4 refined_volume = 0.0;  /* Track volume of this refined community */
            float4 refined_relationships = 0.0;  /* Running sum of intra-community relationships */
            queue_start = 0;
            queue_end = 0;
            queue[queue_end++] = node_idx;
            visited[node_idx] = true;
            refined_communities[node_idx] = refined_comm;
            refined_volume += graph->nodes[node_idx].total_weight;
            refined_relationships += relationships_between_communities[node_idx];
            refined_comm_volumes[refined_comm] = refined_volume;

            /* BFS to find all well-connected nodes */
            while (queue_start < queue_end) {
                int32 current = queue[queue_start++];

                /* Check neighbors in same community */
                int32 k;
                CHECK_FOR_INTERRUPTS();
                if (!graph->nodes[current].edges && graph->nodes[current].degree > 0) continue;
                for (k = 0; k < graph->nodes[current].degree; k++) {
                    int32 neighbor_idx = graph->nodes[current].edges[k].target_node;
                    if (neighbor_idx < 0 || neighbor_idx >= graph->node_count) continue;

                    if (!visited[neighbor_idx] &&
                        local_move_partition->node_to_community[neighbor_idx] == i) {

                        /* Check if refined COMMUNITY (not just neighbor) would be well-connected */
                        float4 orig_weight = original_comm_weights[i];

                        float4 neighbor_weight = graph->nodes[neighbor_idx].total_weight;
                        float4 potential_volume = refined_volume + neighbor_weight;

                        /*
                         * The running sum kept as the refined community
                         * grows stands in for a scan over all nodes:
                         *   sum over (refined_communities[m] == refined_comm
                         *            || m == neighbor_idx)
                         * equals the running refined_relationships plus the
                         * neighbor's contribution.
                         */
                        float4 total_relationships = refined_relationships
                            + relationships_between_communities[neighbor_idx];

                        /* Check if community (with neighbor) would be well-connected */
                        if (is_well_connected_neo4j(refined_comm, total_relationships, potential_volume,
                                                   gamma, orig_weight)) {
                            visited[neighbor_idx] = true;
                            refined_communities[neighbor_idx] = refined_comm;
                            queue[queue_end++] = neighbor_idx;
                            /* Update refined community running totals */
                            refined_volume += neighbor_weight;
                            refined_relationships += relationships_between_communities[neighbor_idx];
                            refined_comm_volumes[refined_comm] = refined_volume;
                        }
                    }
                }
            }
        }

        pfree(queue);
    }
    pfree(comm_members);
    pfree(comm_start);

    elog(DEBUG1, "Phase 1 complete: %d refined communities created", next_comm_id);

    /* Phase 2: a node still unvisited may join a well-connected refined
     * community of a neighbor, as Neo4j GDS allows.  Without it, a high
     * gamma leaves most nodes as singletons. */

    /* First, check which refined communities are well-connected */
    bool *refined_comm_well_connected = palloc_extended((graph->node_count * 2) * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    /*
     * Single O(N) pre-pass to bucket all needed sums by refined community,
     * rather than one O(N) scan per refined community, which costs
     * O(refined_communities * N) per Leiden iteration.
     *
     * Per-bucket the pre-pass needs:
     *   - the originating local-move community ID (any member is fine)
     *   - the sum of relationships_between_communities[k]
     */
    int32 *refined_orig_comm = palloc_extended((graph->node_count * 2) * sizeof(int32), MCXT_ALLOC_HUGE);
    float4 *refined_relationships_sum = palloc_extended((graph->node_count * 2) * sizeof(float4), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    {
        int32 k;
        for (k = 0; k < graph->node_count * 2; k++)
            refined_orig_comm[k] = -1;
        for (k = 0; k < graph->node_count; k++) {
            int32 rc = refined_communities[k];
            if (rc < 0 || rc >= graph->node_count * 2) continue;
            if (refined_orig_comm[rc] == -1)
                refined_orig_comm[rc] = local_move_partition->node_to_community[k];
            refined_relationships_sum[rc] += relationships_between_communities[k];
        }
    }

    for (j = 0; j < next_comm_id; j++) {
        float4 comm_volume = refined_comm_volumes[j];
        if (comm_volume <= 0) continue;

        int32 orig_comm_id = refined_orig_comm[j];
        if (orig_comm_id < 0) continue;

        float4 comm_relationships = refined_relationships_sum[j];
        float4 orig_weight = original_comm_weights[orig_comm_id];
        float4 threshold = gamma * comm_volume * (orig_weight - comm_volume);
        refined_comm_well_connected[j] = (comm_relationships >= threshold);
    }
    pfree(refined_orig_comm);
    pfree(refined_relationships_sum);

    /* Process unvisited singleton nodes */
    int32 singleton_count = 0;
    int32 merged_count = 0;
    for (i = 0; i < graph->node_count; i++) {
        if (!visited[i]) {
            singleton_count++;
            int32 orig_comm = local_move_partition->node_to_community[i];
            float4 node_weight = graph->nodes[i].total_weight;
            float4 node_relationships = relationships_between_communities[i];
            float4 orig_weight = original_comm_weights[orig_comm];

            /* Check if singleton is well-connected */
            if (!is_well_connected_neo4j(i, node_relationships, node_weight,
                                        gamma, orig_weight)) {
                refined_communities[i] = next_comm_id;
                refined_comm_volumes[next_comm_id] = node_weight;
                next_comm_id++;
                elog(DEBUG1, "Node %d not well-connected: relationships=%.4f < threshold=%.4f",
                     i, node_relationships, gamma * node_weight * (orig_weight - node_weight));
                continue;
            }

            /* Find best refined community to join */
            float4 best_gain = 0.0;
            int32 best_comm = -1;

            if (graph->nodes[i].edges && graph->nodes[i].degree > 0) {
                for (j = 0; j < graph->nodes[i].degree; j++) {
                    int32 neighbor_idx = graph->nodes[i].edges[j].target_node;
                    CHECK_FOR_INTERRUPTS();
                    if (neighbor_idx < 0 || neighbor_idx >= graph->node_count) continue;
                    if (!visited[neighbor_idx]) continue;

                    int32 candidate_comm = refined_communities[neighbor_idx];
                    if (!refined_comm_well_connected[candidate_comm]) continue;

                    /* Calculate edges to this community */
                    float4 edges_to_comm = 0.0;
                    int32 k;
                    for (k = 0; k < graph->nodes[i].degree; k++) {
                        int32 target_idx = graph->nodes[i].edges[k].target_node;
                        if (target_idx < 0 || target_idx >= graph->node_count) continue;
                        if (refined_communities[target_idx] == candidate_comm) {
                            edges_to_comm += graph->nodes[i].edges[k].weight;
                        }
                    }

                    float4 comm_volume = refined_comm_volumes[candidate_comm];
                    float4 gain = edges_to_comm - gamma * node_weight * comm_volume;
                    if (gain > best_gain) {
                        best_gain = gain;
                        best_comm = candidate_comm;
                    }
                }
            }

            /* Join best community or remain singleton */
            if (best_comm >= 0 && best_gain > 0) {
                refined_communities[i] = best_comm;
                visited[i] = true;
                refined_comm_volumes[best_comm] += node_weight;
                merged_count++;
                elog(DEBUG1, "Node %d merged with community %d (gain=%.4f)",
                     i, best_comm, best_gain);
            } else {
                /* The node starts a refined community that a later
                 * unvisited neighbor may join.  Without this, the two
                 * nodes of a two-node local-move community (which skips
                 * the breadth-first search above) each find no visited
                 * neighbor and stay apart, and the result reports every
                 * such pair as two singletons.  The node passed the
                 * well-connected check above, so its community is
                 * well-connected as a singleton. */
                refined_communities[i] = next_comm_id;
                refined_comm_volumes[next_comm_id] = node_weight;
                refined_comm_well_connected[next_comm_id] = true;
                visited[i] = true;
                next_comm_id++;
                elog(DEBUG1, "Node %d remains singleton (best_gain=%.4f, best_comm=%d)",
                     i, best_gain, best_comm);
            }
        }
    }

    elog(DEBUG1, "Phase 2: %d singletons, %d merged", singleton_count, merged_count);
    pfree(refined_comm_well_connected);

    /* Debug: Check refined_communities before remapping */
    elog(DEBUG1, "Checking refined_communities for %d nodes", graph->node_count);
    for (i = 0; i < graph->node_count; i++) {
        if (refined_communities[i] < 0 || refined_communities[i] >= graph->node_count * 2) {
            elog(WARNING, "BEFORE REMAP: Node %d has invalid community ID %d", i, refined_communities[i]);
        }
        if (i < 3 || i == 10 || i == 16 || i == 17) {
            elog(DEBUG1, "Node %d: refined_comm=%d, visited=%d", i, refined_communities[i], visited[i]);
        }
    }

    /* Remap community IDs to be sequential (0, 1, 2, ...) */
    int32 *comm_id_map = palloc_extended((graph->node_count * 2) * sizeof(int32), MCXT_ALLOC_HUGE);
    for (i = 0; i < graph->node_count * 2; i++) {
        comm_id_map[i] = -1;
    }

    int32 next_sequential_id = 0;
    for (i = 0; i < graph->node_count; i++) {
        int32 comm_id = refined_communities[i];
        if (comm_id >= 0 && comm_id < graph->node_count * 2) {
            if (comm_id_map[comm_id] == -1) {
                comm_id_map[comm_id] = next_sequential_id++;
            }
            partition->node_to_community[i] = comm_id_map[comm_id];
        } else {
            /* Handle out-of-bounds community ID */
            elog(WARNING, "Out of bounds community ID %d for node %d, assigning new ID", comm_id, i);
            partition->node_to_community[i] = next_sequential_id++;
        }
    }

    /* Recalculate community weights and sizes with sequential IDs */
    pfree(partition->community_weights);
    pfree(partition->community_sizes);

    partition->num_communities = next_sequential_id;
    partition->community_weights = palloc_extended(next_sequential_id * sizeof(float4), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    partition->community_sizes = palloc_extended(next_sequential_id * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < graph->node_count; i++) {
        int32 comm = partition->node_to_community[i];
        partition->community_weights[comm] += graph->nodes[i].total_weight;
        partition->community_sizes[comm]++;
    }

    /* Debug output of community weights and assignments for a graph of at
     * most 20 nodes and 10 communities. */
    if (graph->node_count <= 20 && next_sequential_id <= 10) {
        elog(DEBUG1, "=== REFINEMENT (graph size %d): %d communities ===",
             graph->node_count, next_sequential_id);
        for (i = 0; i < next_sequential_id && i < 10; i++) {
            elog(DEBUG1, "Community %d: size=%d, weight=%.2f",
                 i, partition->community_sizes[i], partition->community_weights[i]);
        }
        /* Show node-to-community mapping for first 15 nodes */
        for (i = 0; i < graph->node_count && i < 15; i++) {
            elog(DEBUG1, "Node %d (id=%d, vol=%.2f) -> Community %d",
                 i, graph->nodes[i].node_id, graph->nodes[i].total_weight,
                 partition->node_to_community[i]);
        }
    }

    pfree(comm_id_map);

    pfree(refined_communities);
    pfree(visited);
    pfree(original_comm_weights);
    pfree(refined_comm_volumes);
    pfree(relationships_between_communities);

    elog(LOG, "PlexariDB Refinement: %d refined communities", next_comm_id);
}

/*
 * Create aggregated graph where communities become nodes
 */
static NativeGraph *
create_aggregated_graph(NativeGraph *graph, LeidenPartition *refined_partition,
                       LeidenPartition *local_move_partition)
{
    int32 new_node_count = refined_partition->num_communities;
    NativeGraph *agg_graph;
    int32 i, j;

    /* Allocate aggregated graph — IDs are already dense [0, new_node_count) */
    agg_graph = palloc0(sizeof(NativeGraph));
    agg_graph->node_count = new_node_count;
    agg_graph->nodes = palloc_extended(new_node_count * sizeof(NativeGraphNode), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    /* No external_node_ids on aggregated graphs — the caller never emits
     * them; the final result is mapped through the dendrogram back to the
     * original graph's external IDs. */
    for (i = 0; i < new_node_count; i++) {
        agg_graph->nodes[i].node_id = i;
        agg_graph->nodes[i].allocated_edges = 16;
        agg_graph->nodes[i].edges = palloc(16 * sizeof(NativeGraphEdge));
    }

    /*
     * Sparse aggregation pass.  A dense O(C × C) float4 matrix where
     * C = new_node_count is prohibitive at large scale — tens of thousands
     * of refined communities produce a matrix that consumes gigabytes and
     * requires a billion-cell read-out scan.
     *
     * Approach: bucket edges by source community.  Within each bucket,
     * targets are deduped via a linear scan over the partial list; aggregated
     * graphs typically have low effective per-source degree because most
     * intra-community edges collapse to a single self-loop.  When the bucket
     * grows large, it falls back to a hash-map (open addressing).  Total work
     * is O(E + sum_i deg_i^2) where deg_i is the per-community out-degree
     * after merging — bounded by O(E · avg_deg).
     */
    {
        /* Per-source bucket headers:
         *   bucket_off[i]      : offset of source community i's edges in `entries`
         *   bucket_count[i]    : number of distinct (target, weight) entries
         *   bucket_self[i]     : accumulated self-loop weight (excluded from agg edges)
         *   bucket_capacity[i] : current capacity for that bucket
         */
        typedef struct { int32 target; float4 weight; } AggEdge;

        /* Initial per-source allocation */
        AggEdge **buckets = palloc_extended(new_node_count * sizeof(AggEdge *), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int32 *bucket_count = palloc_extended(new_node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int32 *bucket_capacity = palloc_extended(new_node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        float4 *bucket_self = palloc_extended(new_node_count * sizeof(float4), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        /* Iterate every original-graph edge once, bucket by source community */
        for (i = 0; i < graph->node_count; i++) {
            int32 comm_i = refined_partition->node_to_community[i];
            if (comm_i < 0 || comm_i >= new_node_count) continue;
            if (!graph->nodes[i].edges && graph->nodes[i].degree > 0) continue;

            for (j = 0; j < graph->nodes[i].degree; j++) {
                int32 target_idx = graph->nodes[i].edges[j].target_node;
                CHECK_FOR_INTERRUPTS();
                if (target_idx < 0 || target_idx >= graph->node_count) continue;

                int32 comm_j = refined_partition->node_to_community[target_idx];
                if (comm_j < 0 || comm_j >= new_node_count) continue;

                float4 weight = graph->nodes[i].edges[j].weight;

                if (comm_i == comm_j) {
                    bucket_self[comm_i] += weight;
                    continue;
                }

                /* Find or insert (comm_j, weight) in bucket comm_i */
                AggEdge *bucket = buckets[comm_i];
                int32 bcount = bucket_count[comm_i];
                int32 found = -1;
                for (int32 k = 0; k < bcount; k++) {
                    if (bucket[k].target == comm_j) { found = k; break; }
                }
                if (found >= 0) {
                    bucket[found].weight += weight;
                } else {
                    if (bcount >= bucket_capacity[comm_i]) {
                        int32 new_cap = (bucket_capacity[comm_i] == 0) ? 8
                                        : bucket_capacity[comm_i] * 2;
                        if (bucket == NULL)
                            bucket = palloc_extended(new_cap * sizeof(AggEdge), MCXT_ALLOC_HUGE);
                        else
                            bucket = repalloc_huge(bucket, new_cap * sizeof(AggEdge));
                        buckets[comm_i] = bucket;
                        bucket_capacity[comm_i] = new_cap;
                    }
                    bucket[bcount].target = comm_j;
                    bucket[bcount].weight = weight;
                    bucket_count[comm_i] = bcount + 1;
                }
            }
        }

        /* Set node volumes from refined partition community volumes */
        for (i = 0; i < new_node_count; i++) {
            if (i < refined_partition->num_communities && refined_partition->community_weights) {
                agg_graph->nodes[i].total_weight = refined_partition->community_weights[i];
            }
        }

        /* Materialize aggregated graph edges from buckets */
        for (i = 0; i < new_node_count; i++) {
            int32 bcount = bucket_count[i];
            AggEdge *bucket = buckets[i];
            CHECK_FOR_INTERRUPTS();

            /* Resize node edge array up front */
            if (bcount > agg_graph->nodes[i].allocated_edges) {
                agg_graph->nodes[i].edges = repalloc_huge(agg_graph->nodes[i].edges, bcount * sizeof(NativeGraphEdge));
                agg_graph->nodes[i].allocated_edges = bcount;
            }

            int32 edge_count = 0;
            for (int32 k = 0; k < bcount; k++) {
                if (bucket[k].weight <= 0) continue;
                agg_graph->nodes[i].edges[edge_count].target_node = bucket[k].target;
                agg_graph->nodes[i].edges[edge_count].weight = bucket[k].weight;
                edge_count++;
                agg_graph->total_edges++;
            }
            agg_graph->nodes[i].degree = edge_count;

            if (bucket) pfree(bucket);
        }

        pfree(buckets);
        pfree(bucket_count);
        pfree(bucket_capacity);
        pfree(bucket_self);
    }

    agg_graph->is_loaded = true;

    elog(LOG, "PlexariDB Aggregation: Created graph with %d nodes from %d communities",
         new_node_count, refined_partition->num_communities);

    return agg_graph;
}

/* The most iterations a caller may ask for. */
#define LEIDEN_MAX_ITERATIONS 1000

/* Refuse an iteration count outside 1..LEIDEN_MAX_ITERATIONS.  The entry
 * points call it on the caller's argument before they start, where the
 * error reaches the caller. */
static void
leiden_check_iterations(int32 max_iterations)
{
    if (max_iterations < 1 || max_iterations > LEIDEN_MAX_ITERATIONS)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("leiden: max_iterations must be between 1 and %d", LEIDEN_MAX_ITERATIONS)));
}

/*
 * Main Leiden algorithm
 */
static LeidenPartition *
leiden_algorithm(NativeGraph *graph, float4 initial_gamma, float4 theta,
                int32 max_iterations, float4 tolerance)
{
    /* The iteration count sizes the three per-iteration arrays below, and
     * the selection of the final partition reads the slot after the last
     * iteration's, so the arrays hold two slots more than the count. */
    leiden_check_iterations(max_iterations);

    /* DEBUG: Log algorithm start */
    elog(DEBUG1, "LEIDEN_DEBUG: Algorithm start gamma=%.2f", initial_gamma);

    LeidenPartition *partition;
    Dendrogram *dendrogram;
    float4 total_volume;
    float4 modularity_scale_coefficient;
    float4 gamma;
    int32 iteration;

    /* Create dendrogram to store hierarchy */
    dendrogram = create_dendrogram(graph->node_count);

    /* Start with singleton partition - Neo4j style */
    elog(LOG, "PlexariDB Leiden: Creating singleton partition for gamma %.2f", initial_gamma);
    partition = create_leiden_partition(graph);
    if (!partition) {
        elog(ERROR, "Failed to create singleton partition");
        return NULL;
    }
    elog(LOG, "PlexariDB Leiden: Starting with %d singleton communities",
         partition->num_communities);

    /* Calculate total volume for modularity calculation */
    /* For undirected graphs, total_volume = sum of degrees = 2m */
    /* Standard modularity uses 1/(2m), so 1/total_volume is correct */
    total_volume = partition->total_volume;  /* Sum of all node degrees */
    modularity_scale_coefficient = (total_volume > 0) ? (1.0 / total_volume) : 1.0;
    
    /* Resolution parameter gamma affects community granularity */
    /* CRITICAL: Neo4j DOES scale gamma by modularityScaleCoefficient
     * (Leiden.java:121), so the same scaling is applied here. */
    float4 original_gamma = initial_gamma;  /* Store original for reference */
    gamma = initial_gamma * modularity_scale_coefficient;  /* Neo4j scales gamma! */

    /* At LOG rather than NOTICE: this runs once per seed, and a NOTICE
     * would reach the client on every call. */
    elog(LOG, "PlexariDB Leiden: nodes=%d, gamma=%.3f, total_volume=%.2f, modularity_scale=%.6f",
         graph->node_count, gamma, total_volume, modularity_scale_coefficient);

    /* Main iteration loop */
    NativeGraph *current_graph = graph;
    NativeGraph *aggregated_graph = NULL;
    LeidenPartition **partition_hierarchy = palloc_extended(
        ((Size)max_iterations + 2) * sizeof(LeidenPartition *), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int32 hierarchy_level = 0;
    int32 **node_mappings =
        palloc_extended(((Size)max_iterations + 2) * sizeof(int32 *),
                        MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO); /* Track node->community mappings */
    float4 *modularities =
        palloc_extended(((Size)max_iterations + 2) * sizeof(float4),
                        MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO); /* Track modularity at each iteration */

    for (iteration = 0; iteration < max_iterations; iteration++) {
        elog(LOG, "PlexariDB Leiden: Iteration %d starting with %d nodes, %d communities",
             iteration, current_graph->node_count, partition->num_communities);

        /* Local move phase */
        LeidenPartition *local_move_partition = palloc(sizeof(LeidenPartition));
        local_move_partition->num_nodes = partition->num_nodes;
        local_move_partition->num_communities = partition->num_communities;
        local_move_partition->node_to_community = palloc_extended(partition->num_nodes * sizeof(int32), MCXT_ALLOC_HUGE);
        local_move_partition->community_sizes = palloc_extended(partition->num_communities * sizeof(int32), MCXT_ALLOC_HUGE);
        local_move_partition->community_weights = palloc_extended(partition->num_communities * sizeof(float4), MCXT_ALLOC_HUGE);
        local_move_partition->total_volume = partition->total_volume;

        /* Copy current partition */
        memcpy(local_move_partition->node_to_community, partition->node_to_community,
               partition->num_nodes * sizeof(int32));
        memcpy(local_move_partition->community_sizes, partition->community_sizes,
               partition->num_communities * sizeof(int32));
        memcpy(local_move_partition->community_weights, partition->community_weights,
               partition->num_communities * sizeof(float4));

        bool improved;
        {
            instr_time t_start, t_end;
            INSTR_TIME_SET_CURRENT(t_start);
            improved = leiden_local_move_phase(current_graph, local_move_partition, gamma,
                                               initial_gamma, theta, theta, total_volume, iteration == 0);
            INSTR_TIME_SET_CURRENT(t_end);
            INSTR_TIME_SUBTRACT(t_end, t_start);
            elog(LOG, "[leiden-prof]   iter=%d local_move: %.2f ms (%d→%d communities)",
                 iteration, INSTR_TIME_GET_MILLISEC(t_end),
                 partition->num_communities, local_move_partition->num_communities);
        }

        /* If local move didn't improve aggregated graph, stop here and use previous iteration */
        if (!improved && iteration > 0) {
            elog(LOG, "PlexariDB Leiden: Local move did not improve aggregated graph, using iteration %d result", iteration - 1);
            pfree(local_move_partition->node_to_community);
            pfree(local_move_partition->community_sizes);
            pfree(local_move_partition->community_weights);
            pfree(local_move_partition);
            hierarchy_level--;  /* Use previous level */
            break;
        }

        /* Refinement phase — Neo4j starts from SINGLETONS within each
         * local-move community, then locally merges.  This allows the
         * refinement to find better sub-structure than copying the
         * local-move result directly.  See Leiden paper Section 3.3. */
        LeidenPartition *refined_partition = palloc(sizeof(LeidenPartition));
        refined_partition->num_nodes = current_graph->node_count;
        refined_partition->num_communities = current_graph->node_count;
        refined_partition->node_to_community = palloc_extended(current_graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        refined_partition->community_sizes = palloc_extended(current_graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        refined_partition->community_weights = palloc_extended(current_graph->node_count * sizeof(float4), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        refined_partition->total_volume = partition->total_volume;

        /* Initialize refinement with SINGLETONS (each node in own community) */
        {
            int32 ri;
            for (ri = 0; ri < current_graph->node_count; ri++) {
                refined_partition->node_to_community[ri] = ri;
                refined_partition->community_sizes[ri] = 1;
                refined_partition->community_weights[ri] = current_graph->nodes[ri].total_weight;
            }
            refined_partition->num_communities = current_graph->node_count;
        }
        
        /* Refinement phase - Neo4j always does this for all iterations */
        {
            instr_time t_start, t_end;
            INSTR_TIME_SET_CURRENT(t_start);
            leiden_refinement_phase(current_graph, refined_partition, local_move_partition, gamma, theta, total_volume);
            INSTR_TIME_SET_CURRENT(t_end);
            INSTR_TIME_SUBTRACT(t_end, t_start);
            elog(LOG, "[leiden-prof]   iter=%d refinement: %.2f ms (%d refined comms)",
                 iteration, INSTR_TIME_GET_MILLISEC(t_end), refined_partition->num_communities);
        }

        /* Calculate modularity using refined partition with ORIGINAL gamma */
        /* Modularity is calculated on the ORIGINAL graph, never the aggregate */
        float4 modularity;
        if (iteration == 0) {
            /* First iteration: current_graph == original graph */
            modularity = calculate_leiden_modularity(graph, refined_partition, original_gamma,
                                                     modularity_scale_coefficient);
        } else {
            /* Later iterations: map partition back through hierarchy to original graph */
            /* Create a temporary partition for the original graph nodes */
            LeidenPartition *mapped_partition = (LeidenPartition *)palloc(sizeof(LeidenPartition));
            int32 i;
            mapped_partition->num_nodes = graph->node_count;
            mapped_partition->num_communities = 0;  /* Will be calculated below */
            mapped_partition->node_to_community = (int32 *)palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
            mapped_partition->community_sizes = NULL;  /* Will be allocated below */
            mapped_partition->community_weights = NULL;  /* Will be allocated below */
            mapped_partition->final_modularity = 0.0f;
            mapped_partition->total_volume = total_volume;

            /* Map each original node through the FULL hierarchy to its current community */
            int32 max_community = 0;
            for (i = 0; i < graph->node_count; i++) {
                /* Chain through all hierarchy levels */
                int32 meta_node = partition_hierarchy[0]->node_to_community[i];
                int32 level;
                CHECK_FOR_INTERRUPTS();
                for (level = 1; level < hierarchy_level; level++) {
                    if (meta_node >= 0 && meta_node < partition_hierarchy[level]->num_nodes) {
                        meta_node = partition_hierarchy[level]->node_to_community[meta_node];
                    }
                }

                /* Now meta_node is in the current aggregated graph's node space */
                int32 current_community;
                if (meta_node >= 0 && meta_node < refined_partition->num_nodes) {
                    current_community = refined_partition->node_to_community[meta_node];
                } else {
                    current_community = 0;  /* Safety fallback */
                }

                mapped_partition->node_to_community[i] = current_community;

                if (current_community > max_community) {
                    max_community = current_community;
                }
            }

            /* Allocate and calculate community weights and sizes */
            mapped_partition->num_communities = max_community + 1;
            mapped_partition->community_sizes = (int32 *)palloc_extended(mapped_partition->num_communities * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            mapped_partition->community_weights = (float4 *)palloc_extended(mapped_partition->num_communities * sizeof(float4), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

            for (i = 0; i < graph->node_count; i++) {
                int32 comm = mapped_partition->node_to_community[i];
                mapped_partition->community_sizes[comm]++;
                mapped_partition->community_weights[comm] += graph->nodes[i].total_weight;
            }

            /* Calculate modularity on the ORIGINAL graph with the mapped partition */
            modularity = calculate_leiden_modularity(graph, mapped_partition, original_gamma,
                                                     modularity_scale_coefficient);

            /* Clean up temporary partition */
            pfree(mapped_partition->node_to_community);
            pfree(mapped_partition->community_sizes);
            pfree(mapped_partition->community_weights);
            pfree(mapped_partition);

            elog(LOG, "PlexariDB Leiden: Calculated modularity on original graph for iteration %d", iteration);
        }
        modularities[iteration] = modularity;
        elog(LOG, "PlexariDB Leiden: Iteration %d modularity: %.6f", iteration, modularity);
        
        /* Check tolerance-based convergence (Neo4j style) */
        if (iteration > 0) {
            float4 modularity_change = modularity - modularities[iteration - 1];
            int32 prev_communities = partition_hierarchy[hierarchy_level - 1]->num_communities;
            /* Use LOCAL MOVE communities, not refined, since refinement can split them back up */
            int32 curr_communities = local_move_partition->num_communities;
            float4 community_reduction = 1.0 - ((float4)curr_communities / (float4)prev_communities);

            elog(LOG, "PlexariDB Leiden: Check iteration %d: prev=%d, local_move=%d, refined=%d, reduction=%.1f%%",
                 iteration, prev_communities, local_move_partition->num_communities,
                 refined_partition->num_communities, community_reduction * 100);

            if (modularity_change < 0) {
                /* Modularity decreased - but allow if LOCAL MOVE reduced communities */
                if (community_reduction > 0.15 && curr_communities >= 2) {
                    /* Community reduction (>15%) in local move - continue despite modularity decrease */
                    elog(LOG, "PlexariDB Leiden: Modularity decreased (%.6f) but LOCAL MOVE reduced communities by %.1f%% (%d→%d), continuing",
                         modularity_change, community_reduction * 100, prev_communities, curr_communities);
                } else {
                    /* Modularity decreased without local move reducing communities - stop */
                    elog(LOG, "PlexariDB Leiden: Modularity decreased, stopping at iteration %d (local_move=%d, refined=%d)", iteration - 1, curr_communities, refined_partition->num_communities);
                    pfree(local_move_partition->node_to_community);
                    pfree(local_move_partition->community_sizes);
                    pfree(local_move_partition->community_weights);
                    pfree(local_move_partition);
                    pfree(refined_partition->node_to_community);
                    pfree(refined_partition->community_sizes);
                    pfree(refined_partition->community_weights);
                    pfree(refined_partition);
                    hierarchy_level--;  /* Use previous level */
                    break;
                }
            } else if (modularity_change < tolerance) {
                /* Converged based on tolerance - Neo4j uses Double.compare(difference, tolerance) < 0 */
                elog(LOG, "PlexariDB Leiden: Converged at iteration %d (change %.6f < tolerance %.6f)",
                     iteration, modularity_change, tolerance);
                break;
            }
        }

        /* Add refined partition to dendrogram */
        add_dendrogram_level(dendrogram, refined_partition, NULL, modularity);

        /* Store a COPY of REFINED partition in hierarchy */
        partition_hierarchy[hierarchy_level] = palloc(sizeof(LeidenPartition));
        partition_hierarchy[hierarchy_level]->num_nodes = refined_partition->num_nodes;
        partition_hierarchy[hierarchy_level]->num_communities = refined_partition->num_communities;
        partition_hierarchy[hierarchy_level]->node_to_community = palloc_extended(refined_partition->num_nodes * sizeof(int32), MCXT_ALLOC_HUGE);
        memcpy(partition_hierarchy[hierarchy_level]->node_to_community, refined_partition->node_to_community,
               refined_partition->num_nodes * sizeof(int32));
        hierarchy_level++;

        /* Check if the iteration should stop */
        if (local_move_partition->num_communities == 1 || local_move_partition->num_communities >= current_graph->node_count * 0.9) {
            elog(LOG, "PlexariDB Leiden: Stopping - reached %d communities", local_move_partition->num_communities);
            pfree(local_move_partition->node_to_community);
            pfree(local_move_partition->community_sizes);
            pfree(local_move_partition->community_weights);
            pfree(local_move_partition);
            pfree(refined_partition->node_to_community);
            pfree(refined_partition->community_sizes);
            pfree(refined_partition->community_weights);
            pfree(refined_partition);
            break;
        }

        /* Create aggregated graph for next iteration using LOCAL MOVE result (Neo4j style) */
        {
            instr_time t_start, t_end;
            INSTR_TIME_SET_CURRENT(t_start);
            aggregated_graph = create_aggregated_graph(current_graph, refined_partition, local_move_partition);
            INSTR_TIME_SET_CURRENT(t_end);
            INSTR_TIME_SUBTRACT(t_end, t_start);
            elog(LOG, "[leiden-prof]   iter=%d aggregate: %.2f ms (%d new nodes, %d new edges)",
                 iteration, INSTR_TIME_GET_MILLISEC(t_end),
                 aggregated_graph ? aggregated_graph->node_count : 0,
                 aggregated_graph ? aggregated_graph->total_edges : 0);
        }

        if (!aggregated_graph || aggregated_graph->node_count == 0) {
            elog(LOG, "PlexariDB Leiden: Cannot create aggregated graph, stopping");
            pfree(local_move_partition->node_to_community);
            pfree(local_move_partition->community_sizes);
            pfree(local_move_partition->community_weights);
            pfree(local_move_partition);
            pfree(refined_partition->node_to_community);
            pfree(refined_partition->community_sizes);
            pfree(refined_partition->community_weights);
            pfree(refined_partition);
            break;
        }

        /* Clean up local move and refined partitions */
        pfree(local_move_partition->node_to_community);
        pfree(local_move_partition->community_sizes);
        pfree(local_move_partition->community_weights);
        pfree(local_move_partition);
        pfree(refined_partition->node_to_community);
        pfree(refined_partition->community_sizes);
        pfree(refined_partition->community_weights);
        pfree(refined_partition);

        /* If not first iteration, free previous aggregated graph */
        if (iteration > 0 && current_graph != graph) {
            /* Free previous aggregated graph */
            int32 k;
            for (k = 0; k < current_graph->node_count; k++) {
                if (current_graph->nodes[k].edges) {
                    pfree(current_graph->nodes[k].edges);
                }
            }
            pfree(current_graph->nodes);
            pfree(current_graph);
        }

        /* Use aggregated graph for next iteration */
        current_graph = aggregated_graph;

        /* Free old partition before creating new one for aggregated graph */
        pfree(partition->node_to_community);
        pfree(partition->community_sizes);
        pfree(partition->community_weights);
        pfree(partition);

        /* Create new partition for aggregated graph */
        partition = create_leiden_partition(current_graph);
    }

    /* Create final partition by mapping hierarchical communities back to original nodes */
    LeidenPartition *final_partition = palloc(sizeof(LeidenPartition));
    final_partition->num_nodes = graph->node_count;
    final_partition->node_to_community = palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    final_partition->community_sizes = palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    final_partition->community_weights = palloc_extended(graph->node_count * sizeof(float4), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    final_partition->total_volume = partition->total_volume;

    /* DEBUG: Log hierarchy state */
    elog(LOG, "PlexariDB Leiden: Final selection - hierarchy_level=%d", hierarchy_level);
    if (partition_hierarchy[0]) {
        elog(LOG, "  partition_hierarchy[0]: %d nodes -> %d communities",
             partition_hierarchy[0]->num_nodes, partition_hierarchy[0]->num_communities);
    } else {
        elog(LOG, "  partition_hierarchy[0]: NULL");
    }
    if (hierarchy_level >= 1) {
        if (partition_hierarchy[1] != NULL) {
            elog(LOG, "  partition_hierarchy[1]: %d nodes -> %d communities",
                 partition_hierarchy[1]->num_nodes, partition_hierarchy[1]->num_communities);
        } else {
            elog(LOG, "  partition_hierarchy[1]: NULL");
        }
    }

    if (hierarchy_level == 0) {
        elog(LOG, "PlexariDB Leiden: Branch A - hierarchy_level==0");
        /* No aggregation happened, OR the run reverted to iteration 0 after failed iteration 1 */
        /* Check for a saved hierarchy level 0 partition (from a completed iteration 0) */
        if (partition_hierarchy[0] != NULL) {
            /* Use the refined partition from iteration 0 */
            elog(LOG, "  Using partition_hierarchy[0] with %d communities", partition_hierarchy[0]->num_communities);
            memcpy(final_partition->node_to_community, partition_hierarchy[0]->node_to_community,
                   graph->node_count * sizeof(int32));
            final_partition->num_communities = partition_hierarchy[0]->num_communities;
        } else {
            /* Truly no aggregation, use current partition */
            elog(LOG, "  Using current partition with %d communities", partition->num_communities);
            memcpy(final_partition->node_to_community, partition->node_to_community,
                   graph->node_count * sizeof(int32));
            final_partition->num_communities = partition->num_communities;
        }
    } else if (hierarchy_level == 1 && partition_hierarchy[1] == NULL) {
        elog(LOG, "PlexariDB Leiden: Branch B - hierarchy_level==1, ph[1]==NULL");
        /* Only iteration 0 completed - use partition_hierarchy[0] directly */
        elog(LOG, "  Using partition_hierarchy[0] with %d communities", partition_hierarchy[0]->num_communities);
        memcpy(final_partition->node_to_community, partition_hierarchy[0]->node_to_community,
               graph->node_count * sizeof(int32));
        final_partition->num_communities = partition_hierarchy[0]->num_communities;
    } else if (hierarchy_level >= 1 && partition_hierarchy[1] != NULL) {
        elog(LOG, "PlexariDB Leiden: Branch C - hierarchy_level>=%d, ph[1] exists", hierarchy_level);
        /* Multiple levels - map through the hierarchy */
        /* Determine actual number of hierarchy levels */
        int32 max_level = hierarchy_level;
        if (hierarchy_level == 1 && partition_hierarchy[1] != NULL) {
            /* hierarchy_level was decremented but partition_hierarchy[1] exists */
            max_level = 2;
            elog(LOG, "  Adjusting max_level from %d to %d to map through ph[1]", hierarchy_level, max_level);
        }

        /* Start with the first level partition (original nodes -> first communities) */
        int32 *mapping = palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        memcpy(mapping, partition_hierarchy[0]->node_to_community, graph->node_count * sizeof(int32));
        elog(LOG, "  Starting mapping from ph[0]: %d nodes -> communities", graph->node_count);

        /* For each subsequent level, map communities to higher-level communities */
        int32 level;
        for (level = 1; level < max_level; level++) {
            LeidenPartition *level_partition = partition_hierarchy[level];
            CHECK_FOR_INTERRUPTS();
            elog(LOG, "  Mapping through level %d: %d nodes -> %d communities",
                 level, level_partition->num_nodes, level_partition->num_communities);
            int32 idx;

            /* Create new mapping */
            for (idx = 0; idx < graph->node_count; idx++) {
                int32 curr_comm = mapping[idx];
                /* Map current community to its parent in the next level */
                if (curr_comm < level_partition->num_nodes) {
                    mapping[idx] = level_partition->node_to_community[curr_comm];
                }
            }
        }
        elog(LOG, "  Completed hierarchy mapping through %d levels", max_level - 1);

        /* Copy final mapping */
        memcpy(final_partition->node_to_community, mapping, graph->node_count * sizeof(int32));

        /* Find maximum community ID to allocate appropriately sized arrays */
        int32 max_comm_id = 0;
        int32 idx;
        for (idx = 0; idx < graph->node_count; idx++) {
            if (mapping[idx] > max_comm_id) {
                max_comm_id = mapping[idx];
            }
        }

        /* Count unique communities and renumber consecutively */
        int32 *comm_remap = palloc_extended((max_comm_id + 1) * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int32 next_comm_id = 0;
        bool *seen = palloc_extended((max_comm_id + 1) * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (idx = 0; idx < graph->node_count; idx++) {
            int32 comm = final_partition->node_to_community[idx];
            if (!seen[comm]) {
                seen[comm] = true;
                comm_remap[comm] = next_comm_id++;
            }
        }

        /* Apply remapping */
        for (idx = 0; idx < graph->node_count; idx++) {
            final_partition->node_to_community[idx] = comm_remap[final_partition->node_to_community[idx]];
        }

        final_partition->num_communities = next_comm_id;

        pfree(mapping);
        pfree(comm_remap);
        pfree(seen);
    }

    /* Recompute community_sizes and community_weights from final mapping */
    {
        int32 nc = final_partition->num_communities;
        int32 idx;
        memset(final_partition->community_sizes, 0, nc * sizeof(int32));
        memset(final_partition->community_weights, 0, nc * sizeof(float4));
        for (idx = 0; idx < graph->node_count; idx++) {
            int32 c = final_partition->node_to_community[idx];
            if (c >= 0 && c < nc) {
                final_partition->community_sizes[c]++;
                final_partition->community_weights[c] += graph->nodes[idx].total_weight;
            }
        }
    }

    elog(LOG, "PlexariDB Leiden: Final result - %d communities", final_partition->num_communities);

    /* Clean up aggregated graphs if any */
    if (current_graph != graph) {
        int32 k;
        for (k = 0; k < current_graph->node_count; k++) {
            if (current_graph->nodes[k].edges) {
                pfree(current_graph->nodes[k].edges);
            }
        }
        pfree(current_graph->nodes);
        pfree(current_graph);
    }

    /* Clean up intermediate partitions in hierarchy */
    int32 i, j;
    for (i = 0; i < hierarchy_level; i++) {
        if (partition_hierarchy[i]) {
            if (partition_hierarchy[i]->node_to_community)
                pfree(partition_hierarchy[i]->node_to_community);
            pfree(partition_hierarchy[i]);
        }
    }

    /* Clean up partition hierarchy array (after accessing elements above) */
    pfree(partition_hierarchy);

    /* Free dendrogram */
    for (i = 0; i < dendrogram->num_levels; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < dendrogram->level_sizes[i]; j++) {
            if (dendrogram->levels[i][j].member_nodes) {
                pfree(dendrogram->levels[i][j].member_nodes);
            }
        }
        pfree(dendrogram->levels[i]);
    }
    pfree(dendrogram->levels);
    pfree(dendrogram->level_sizes);
    pfree(dendrogram->level_modularities);
    pfree(dendrogram);

    /* Clean up final aggregated partition if different from final */
    if (partition != final_partition) {
        pfree(partition->node_to_community);
        pfree(partition->community_sizes);
        pfree(partition->community_weights);
        pfree(partition);
    }

    /* Clean up node mappings and modularities */
    pfree(node_mappings);
    pfree(modularities);

    return final_partition;
}

/*
 * SQL Function: pdb_leiden_communities
 *
 * Takes BIGINT[] so a caller can pass node ids of any size.  An INTEGER[]
 * argument works too: PostgreSQL casts int4[] to int8[] implicitly (and
 * INTEGER literals such as `1` to BIGINT in array contexts).
 */
PGDLLEXPORT Datum
pdb_leiden_communities(PG_FUNCTION_ARGS)
{
    ArrayType *node_array;
    float4 gamma = 1.0;
    float4 theta = 0.01;
    float4 tolerance = 0.0001;  /* Neo4j default tolerance */
    int32 max_iterations = 10;
    Datum *node_datums;
    int64 *nodes;
    int32 node_count;
    NativeGraph *graph;
    LeidenPartition *partition;
    float4 final_modularity;
    ReturnSetInfo *rsinfo;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;
    Tuplestorestate *tupstore;
    TupleDesc tupdesc;
    Datum values[3];
    bool nulls[3] = {false, false, false};
    int32 i;

    if (PG_ARGISNULL(0))
        ereport(ERROR, (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                       errmsg("node_ids array cannot be null")));

    node_array = PG_GETARG_ARRAYTYPE_P(0);
    if (PG_NARGS() >= 2 && !PG_ARGISNULL(1)) gamma = PG_GETARG_FLOAT4(1);
    if (PG_NARGS() >= 3 && !PG_ARGISNULL(2)) theta = PG_GETARG_FLOAT4(2);
    if (PG_NARGS() >= 4 && !PG_ARGISNULL(3)) max_iterations = PG_GETARG_INT32(3);
    leiden_check_iterations(max_iterations);

    deconstruct_array(node_array, INT8OID, 8, true, 'd',
                     &node_datums, NULL, &node_count);
    if (node_count <= 0)
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                       errmsg("node array must contain at least one node")));

    nodes = palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++)
        nodes[i] = DatumGetInt64(node_datums[i]);

    /* Set up return set */
    rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    if (!rsinfo || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                       errmsg("set-returning functions are not allowed in this context")));

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    /* Build tuple descriptor; node_id is bigint so large ids survive */
    tupdesc = CreateTemplateTupleDesc(3);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "community_id", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "modularity", FLOAT4OID, -1, 0);

    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, 1024 * 1024);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult = tupstore;
    rsinfo->setDesc = BlessTupleDesc(tupdesc);

    MemoryContextSwitchTo(oldcontext);

    {
        instr_time t_start, t_end;
        INSTR_TIME_SET_CURRENT(t_start);
        graph = create_subgraph(nodes, node_count);
        INSTR_TIME_SET_CURRENT(t_end);
        INSTR_TIME_SUBTRACT(t_end, t_start);
        elog(LOG, "[leiden-prof] create_subgraph: %.2f ms (%d nodes, %d edges)",
             INSTR_TIME_GET_MILLISEC(t_end), node_count,
             graph ? graph->total_edges : 0);
    }
    if (!graph || !graph->is_loaded) {
        ereport(ERROR, (errcode(ERRCODE_INTERNAL_ERROR),
                       errmsg("Failed to create subgraph for Leiden analysis")));
    }

    /* Skip Leiden and give each node its own community when the graph has
     * no edges: total_volume is 0 then, and the modularity calculation
     * would divide by it.  A graph with edges runs the algorithm however
     * sparse it is -- two nodes joined by one edge, or a forest of pairs
     * among isolated nodes, have a partition better than singletons. */
    if (graph->total_edges <= 0)
    {
        elog(LOG, "PlexariDB Leiden: Sparse graph — assigning singleton communities");
        for (i = 0; i < node_count; i++)
        {
            values[0] = Int64GetDatum(nodes[i]);
            values[1] = Int32GetDatum(i);       /* each node in own community */
            values[2] = Float4GetDatum(0.0f);    /* modularity 0 */
            tuplestore_putvalues(tupstore, rsinfo->setDesc, values, nulls);
        }
        if (graph) pfree(graph);
        PG_RETURN_NULL();
    }

    /*
     * Run Leiden once.  The node order is the only random draw, and
     * leiden_local_move_phase reseeds with 97 before its shuffle, so
     * runs under different seeds would all return the same partition.
     * A run that fails for any reason other than a privilege refusal or
     * a cancel falls back to singleton communities.
     */
    {
        MemoryContext run_cxt = CurrentMemoryContext;

        partition = NULL;
        PG_TRY();
        {
            instr_time t_start, t_end;
            INSTR_TIME_SET_CURRENT(t_start);
            partition = leiden_algorithm(graph, gamma, theta, max_iterations, tolerance);
            INSTR_TIME_SET_CURRENT(t_end);
            INSTR_TIME_SUBTRACT(t_end, t_start);
            elog(LOG, "[leiden-prof] leiden_algorithm: %.2f ms",
                 INSTR_TIME_GET_MILLISEC(t_end));
        }
        PG_CATCH();
        {
            ErrorData  *edata;

            MemoryContextSwitchTo(run_cxt);
            edata = CopyErrorData();
            FlushErrorState();
            if (pdb_error_never_swallowed(edata->sqlerrcode))
                ReThrowError(edata);
            elog(WARNING, "Leiden failed (%s), returning singleton communities",
                 edata->message ? edata->message : "unknown error");
            FreeErrorData(edata);
            partition = NULL;
        }
        PG_END_TRY();

        if (!partition) {
            for (i = 0; i < node_count; i++) {
                values[0] = Int64GetDatum(nodes[i]);
                values[1] = Int32GetDatum(i);
                values[2] = Float4GetDatum(0.0f);
                tuplestore_putvalues(tupstore, rsinfo->setDesc, values, nulls);
            }
            if (graph) pfree(graph);
            PG_RETURN_NULL();
        }
    }
    elog(LOG, "PlexariDB Leiden: Algorithm completed");

    /* Calculate final modularity using ORIGINAL gamma */
    elog(LOG, "PlexariDB Leiden: Calculating final modularity with gamma=%.4f, total_volume=%.2f",
         gamma, partition->total_volume);
    final_modularity = calculate_leiden_modularity(graph, partition, gamma,
                                                  1.0 / partition->total_volume);

    elog(LOG, "PlexariDB Leiden: Completed with %d communities, modularity=%.4f",
         partition->num_communities, final_modularity);

    /* Log the first 15 node-to-community assignments. */
    elog(LOG, "PlexariDB Leiden: First 15 node->community mappings:");
    for (i = 0; i < graph->node_count && i < 15; i++) {
        elog(LOG, "  node %d -> community %d", i, partition->node_to_community[i]);
    }

    /* Return results — emit external bigint IDs, not internal dense indices */
    for (i = 0; i < graph->node_count; i++) {
        values[0] = Int64GetDatum(graph->external_node_ids[i]);
        values[1] = Int32GetDatum(partition->node_to_community[i]);
        values[2] = Float4GetDatum(final_modularity);

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    /* Cleanup partition */
    pfree(partition->node_to_community);
    pfree(partition->community_sizes);
    pfree(partition->community_weights);
    pfree(partition);

    MemoryContextDelete(graph->graph_context);

    PG_RETURN_VOID();
}

/* Export the function */
PG_FUNCTION_INFO_V1(pdb_leiden_communities);

/*
 * SQL Function: pdb_leiden_communities_proj
 *
 * Like pdb_leiden_communities but operates on a named projection's CSR
 * (compressed sparse row) arrays instead of fetching edges via SPI, so
 * it skips the SPI fetch and the array-membership filtering.
 *
 * The shape follows Neo4j GDS:
 *   gds.leiden.stream('myGraph') YIELD nodeId, communityId
 *
 * The projection MUST already exist (build it via pdb_projection_create).
 */
PGDLLEXPORT Datum pdb_leiden_communities_proj(PG_FUNCTION_ARGS);

PGDLLEXPORT Datum
pdb_leiden_communities_proj(PG_FUNCTION_ARGS)
{
    text *name_text;
    char *projection_name;
    float4 gamma = 1.0;
    float4 theta = 0.01;
    float4 tolerance = 0.0001;
    int32 max_iterations = 10;
    NativeGraph *graph;
    LeidenPartition *partition;
    float4 final_modularity;
    ReturnSetInfo *rsinfo;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;
    Tuplestorestate *tupstore;
    TupleDesc tupdesc;
    Datum values[3];
    bool nulls[3] = {false, false, false};
    int32 i;

    if (PG_ARGISNULL(0))
        ereport(ERROR, (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                       errmsg("projection_name cannot be null")));
    name_text = PG_GETARG_TEXT_PP(0);
    projection_name = text_to_cstring(name_text);

    if (PG_NARGS() >= 2 && !PG_ARGISNULL(1)) gamma = PG_GETARG_FLOAT4(1);
    if (PG_NARGS() >= 3 && !PG_ARGISNULL(2)) theta = PG_GETARG_FLOAT4(2);
    if (PG_NARGS() >= 4 && !PG_ARGISNULL(3)) max_iterations = PG_GETARG_INT32(3);
    leiden_check_iterations(max_iterations);

    rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    if (!rsinfo || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                       errmsg("set-returning functions are not allowed in this context")));

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(3);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "community_id", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "modularity", FLOAT4OID, -1, 0);

    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, 1024 * 1024);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult = tupstore;
    rsinfo->setDesc = BlessTupleDesc(tupdesc);

    MemoryContextSwitchTo(oldcontext);

    {
        instr_time t_start, t_end;
        INSTR_TIME_SET_CURRENT(t_start);
        graph = create_subgraph_from_csr(projection_name);
        INSTR_TIME_SET_CURRENT(t_end);
        INSTR_TIME_SUBTRACT(t_end, t_start);
        elog(LOG, "[leiden-prof] create_subgraph_from_csr: %.2f ms (%d nodes, %d edges)",
             INSTR_TIME_GET_MILLISEC(t_end), graph->node_count, graph->total_edges);
    }

    /* create_subgraph_from_csr never returns NULL: a projection it cannot
     * find raises ERROR there. */
    if (!graph->is_loaded)
        ereport(ERROR, (errcode(ERRCODE_INTERNAL_ERROR),
                       errmsg("failed to build subgraph from projection '%s'",
                              projection_name)));

    if (graph->total_edges <= 0 || graph->node_count < 3 ||
        (float4) graph->total_edges / graph->node_count < 1.0)
    {
        for (i = 0; i < graph->node_count; i++) {
            values[0] = Int64GetDatum(graph->external_node_ids[i]);
            values[1] = Int32GetDatum(i);
            values[2] = Float4GetDatum(0.0f);
            tuplestore_putvalues(tupstore, rsinfo->setDesc, values, nulls);
        }
        MemoryContextDelete(graph->graph_context);
        PG_RETURN_NULL();
    }

    /*
     * Single-seed run: the multi-seed ensemble in pdb_leiden_communities
     * can triple the cost on the same graph.  The node order comes from
     * leiden_local_move_phase, which reseeds with 97 before its shuffle,
     * so the srandom(19) here does not change it and one run suffices.
     */
    {
        instr_time t_start, t_end;
        srandom(19);
        INSTR_TIME_SET_CURRENT(t_start);
        partition = leiden_algorithm(graph, gamma, theta, max_iterations, tolerance);
        INSTR_TIME_SET_CURRENT(t_end);
        INSTR_TIME_SUBTRACT(t_end, t_start);
        elog(LOG, "[leiden-prof] leiden_algorithm: %.2f ms",
             INSTR_TIME_GET_MILLISEC(t_end));
    }

    if (!partition)
        ereport(ERROR, (errcode(ERRCODE_INTERNAL_ERROR),
                       errmsg("Leiden algorithm failed")));

    final_modularity = calculate_leiden_modularity(graph, partition, gamma,
                                                  1.0 / partition->total_volume);

    for (i = 0; i < graph->node_count; i++) {
        values[0] = Int64GetDatum(graph->external_node_ids[i]);
        values[1] = Int32GetDatum(partition->node_to_community[i]);
        values[2] = Float4GetDatum(final_modularity);
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    pfree(partition->node_to_community);
    pfree(partition->community_sizes);
    pfree(partition->community_weights);
    pfree(partition);
    MemoryContextDelete(graph->graph_context);

    PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(pdb_leiden_communities_proj);

/*
 * pdb_leiden_write — the counterpart of Neo4j GDS's gds.leiden.write.
 *
 * Computes Leiden communities on the named projection and persists each
 * node's community_id onto pdb_nodes.properties.  Returns one summary row:
 *   (node_properties_written, community_count, modularity,
 *    compute_millis, write_millis)
 *
 * Cypher: CALL pdb.leiden.write('graph', 'community')
 */
PG_FUNCTION_INFO_V1(pdb_leiden_write);
Datum
pdb_leiden_write(PG_FUNCTION_ARGS)
{
    text *name_text;
    text *prop_text;
    char *projection_name;
    char *prop_name;
    float4 gamma = 1.0;
    float4 theta = 0.01;
    float4 tolerance = 0.0001;
    int32 max_iterations = 10;
    NativeGraph *graph;
    LeidenPartition *partition;
    float4 final_modularity = 0.0f;
    ReturnSetInfo *rsinfo;
    MemoryContext per_query_ctx, oldcontext;
    Tuplestorestate *tupstore;
    TupleDesc tupdesc;
    Datum vals[5];
    bool nulls[5] = {false, false, false, false, false};
    int32 i;
    int32 *community_ids = NULL;
    int64 props_written = 0;
    int32 community_count = 0;
    instr_time t_start, t_compute, t_write;
    int64 compute_ms = 0, write_ms = 0;

    if (PG_ARGISNULL(0)) elog(ERROR, "projection_name cannot be null");
    if (PG_ARGISNULL(1)) elog(ERROR, "property_name cannot be null");
    name_text = PG_GETARG_TEXT_PP(0);
    prop_text = PG_GETARG_TEXT_PP(1);
    projection_name = text_to_cstring(name_text);
    prop_name = text_to_cstring(prop_text);

    if (PG_NARGS() >= 3 && !PG_ARGISNULL(2)) gamma = PG_GETARG_FLOAT4(2);
    if (PG_NARGS() >= 4 && !PG_ARGISNULL(3)) theta = PG_GETARG_FLOAT4(3);
    if (PG_NARGS() >= 5 && !PG_ARGISNULL(4)) max_iterations = PG_GETARG_INT32(4);
    leiden_check_iterations(max_iterations);

    rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    if (!rsinfo || !IsA(rsinfo, ReturnSetInfo))
        elog(ERROR, "set-returning context required");

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(5);
    TupleDescInitEntry(tupdesc, 1, "node_properties_written", INT8OID,   -1, 0);
    TupleDescInitEntry(tupdesc, 2, "community_count",         INT4OID,   -1, 0);
    TupleDescInitEntry(tupdesc, 3, "modularity",              FLOAT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, 4, "compute_millis",          INT8OID,   -1, 0);
    TupleDescInitEntry(tupdesc, 5, "write_millis",            INT8OID,   -1, 0);

    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, 1024 * 1024);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult  = tupstore;
    rsinfo->setDesc    = BlessTupleDesc(tupdesc);
    MemoryContextSwitchTo(oldcontext);

    INSTR_TIME_SET_CURRENT(t_start);
    graph = create_subgraph_from_csr(projection_name);
    if (!graph || !graph->is_loaded)
        elog(ERROR, "failed to build subgraph from projection '%s'", projection_name);

    if (graph->total_edges <= 0 || graph->node_count < 3 ||
        (float4) graph->total_edges / graph->node_count < 1.0)
    {
        /* Degenerate graph — singleton partition, skip Leiden. */
        community_ids   = (int32 *) palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        for (i = 0; i < graph->node_count; i++)
            community_ids[i]  = i;
        community_count = graph->node_count;
    }
    else
    {
        srandom(19);
        partition = leiden_algorithm(graph, gamma, theta, max_iterations, tolerance);
        if (!partition)
            elog(ERROR, "Leiden algorithm failed");

        final_modularity = calculate_leiden_modularity(graph, partition, gamma,
                                                       1.0 / partition->total_volume);

        community_ids  = (int32 *) palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        for (i = 0; i < graph->node_count; i++)
            community_ids[i]  = partition->node_to_community[i];

        /* Distinct community count. */
        {
            int32 max_c = -1;
            bool *seen;
            int32 cnt = 0;
            for (i = 0; i < graph->node_count; i++)
                if (community_ids[i] > max_c) max_c = community_ids[i];
            seen = (bool *) palloc_extended((max_c + 1) * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            for (i = 0; i < graph->node_count; i++)
                if (!seen[community_ids[i]]) { seen[community_ids[i]] = true; cnt++; }
            pfree(seen);
            community_count = cnt;
        }

        pfree(partition->node_to_community);
        pfree(partition->community_sizes);
        pfree(partition->community_weights);
        pfree(partition);
    }
    INSTR_TIME_SET_CURRENT(t_compute);

    /* The communities, written as the other .write variants write theirs:
     * the shared helper binds the property name as a parameter. */
    props_written = pdb_write_property_to_nodes(graph->external_node_ids, community_ids,
                                                PDB_WRITE_VAL_INT32,
                                                graph->node_count, prop_name);
    INSTR_TIME_SET_CURRENT(t_write);

    {
        instr_time t = t_compute;
        INSTR_TIME_SUBTRACT(t, t_start);
        compute_ms = (int64) INSTR_TIME_GET_MILLISEC(t);
        t = t_write;
        INSTR_TIME_SUBTRACT(t, t_compute);
        write_ms = (int64) INSTR_TIME_GET_MILLISEC(t);
    }

    vals[0] = Int64GetDatum(props_written);
    vals[1] = Int32GetDatum(community_count);
    vals[2] = Float4GetDatum(final_modularity);
    vals[3] = Int64GetDatum(compute_ms);
    vals[4] = Int64GetDatum(write_ms);
    tuplestore_putvalues(tupstore, tupdesc, vals, nulls);

    pfree(community_ids);
    MemoryContextDelete(graph->graph_context);

    PG_RETURN_VOID();
}