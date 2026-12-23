/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Modularity Score
 * =================
 * Evaluate the quality of a community partition using the modularity metric.
 *
 * Modularity Q = (1/2m) * sum_{ij} [A_ij - k_i*k_j/(2m)] * delta(c_i, c_j)
 *
 * where:
 * - A is the adjacency matrix
 * - k_i is the degree of node i
 * - m is the total number of edges
 * - c_i is the community of node i
 * - delta is the Kronecker delta (1 if same community, 0 otherwise)
 *
 * Q ranges from -0.5 to ~1.0. Values > 0.3 indicate good community structure.
 *
 * Also provides a function to compute modularity for the Louvain/Leiden
 * community assignments already stored in the graph.
 *
 * Use Cases:
 * - Evaluating community detection quality
 * - Comparing different partition algorithms
 * - Selecting optimal resolution parameter
 * - Validating ground truth communities
 *
 * References:
 * - Newman & Girvan (2004): "Finding and evaluating community structure"
 * - Clauset, Newman & Moore (2004): "Finding community structure in very
 *   large networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "utils/memutils.h"
#include "utils/array.h"
#include "utils/lsyscache.h"
#include "executor/spi.h"
#include <string.h>
#include "catalog/pg_type.h"
#include "miscadmin.h"

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"   /* pdb_dense_ranks: tallies indexed by a caller's community ids */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */

PG_FUNCTION_INFO_V1(pdb_modularity);
PG_FUNCTION_INFO_V1(pdb_modularity_components);

typedef struct MEdge {
    int32 from_idx;
    int32 to_idx;
} MEdge;

/*
 * Compute modularity given community assignments.
 * communities[i] = community ID for node at index i.
 */
static float8
compute_modularity(int32 node_count, MEdge *edges, int32 edge_count,
                   int32 *communities, int32 *degrees)
{
    float8 Q = 0.0;
    float8 m2 = 2.0 * edge_count; /* 2m for undirected */
    int i;

    if (edge_count == 0) return 0.0;

    /* Q = (1/2m) * sum_edges [delta(c_i, c_j)] - (1/2m)^2 * sum_{same_comm} k_i * k_j */
    /* Equivalent: for each edge in same community: +1/2m
     * For each pair in same community: -k_i*k_j/(2m)^2
     * But simpler to compute per community: */

    /* Per-community aggregation.  The community ids are the caller's, so
     * the two tallies are indexed by each id's rank among the distinct ids
     * (pdb_dense_ranks), never by the id itself. */
    {
        int32 *rank = (int32 *)palloc_extended((Size)node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        int32 num_comm = pdb_dense_ranks(communities, node_count, rank);
        int32 *comm_degree_sum;   /* sum of degrees in each community */
        int32 *comm_internal;     /* internal edges (both endpoints in community) */

        comm_degree_sum = (int32 *)palloc_extended(Max(num_comm, 1) * sizeof(int32),
                                                   MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        comm_internal = (int32 *)palloc_extended(Max(num_comm, 1) * sizeof(int32),
                                                 MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < node_count; i++)
            comm_degree_sum[rank[i]] += degrees[i];

        for (i = 0; i < edge_count; i++) {
            int32 u = edges[i].from_idx;
            int32 v = edges[i].to_idx;
            if (u >= 0 && v >= 0 && rank[u] == rank[v])
                comm_internal[rank[u]]++;
        }

        /* Q = sum_c [ e_c/m - (a_c/2m)^2 ]
         * where e_c = internal edges in community c
         *       a_c = sum of degrees in community c */
        for (i = 0; i < num_comm; i++)
        {
            float8 e_c = (float8) comm_internal[i] / edge_count;
            float8 a_c = (float8) comm_degree_sum[i] / m2;
            Q += e_c - a_c * a_c;
        }

        pfree(comm_degree_sum);
        pfree(comm_internal);
        pfree(rank);
    }

    return Q;
}

/*
 * pdb_modularity
 *
 * Compute modularity score for a given community partition.
 * The partition is provided as two parallel arrays:
 *   node_ids[i] belongs to community community_ids[i].
 *
 * Parameters:
 *   node_ids: BIGINT[] - node IDs
 *   community_ids: INTEGER[] - corresponding community IDs
 *
 * Returns:
 *   DOUBLE PRECISION - modularity score (-0.5 to ~1.0).
 */
Datum
pdb_modularity(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    ArrayType *node_arr = PG_GETARG_ARRAYTYPE_P(0);
    ArrayType *comm_arr = PG_GETARG_ARRAYTYPE_P(1);
    MemoryContext caller_ctx;
    Datum *node_elems, *comm_elems;
    int node_nelems, comm_nelems;
    int16 elmlen;
    bool elmbyval;
    char elmalign;
    int64 *input_node_ids;
    int32 *input_comm_ids;
    int64 *all_node_ids;
    int32 all_node_count;
    MEdge *edges;
    int32 edge_count;
    int32 *degrees;
    int32 *communities;
    float8 Q;
    int i, j, ret;

    caller_ctx = CurrentMemoryContext;

    get_typlenbyvalalign(INT8OID, &elmlen, &elmbyval, &elmalign);
    deconstruct_array(node_arr, INT8OID, elmlen, elmbyval, elmalign,
                      &node_elems, NULL, &node_nelems);
    get_typlenbyvalalign(INT4OID, &elmlen, &elmbyval, &elmalign);
    deconstruct_array(comm_arr, INT4OID, elmlen, elmbyval, elmalign,
                      &comm_elems, NULL, &comm_nelems);

    if (node_nelems != comm_nelems)
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("node_ids and community_ids arrays must have same length")));

    input_node_ids = (int64 *) palloc_extended(node_nelems * sizeof(int64), MCXT_ALLOC_HUGE);
    input_comm_ids = (int32 *) palloc_extended(comm_nelems * sizeof(int32), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_nelems; i++) {
        input_node_ids[i] = DatumGetInt64(node_elems[i]);
        input_comm_ids[i] = DatumGetInt32(comm_elems[i]);
    }

    bool used_csr = false;

    /* Read the graph from the store when graphview_default() offers a
     * view; otherwise the SQL path below reads it through SPI. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("modularity", reads, lengthof(reads));
    if (gv != NULL)
    {
        int64 *all_nodes;
        int32  all_n = 0;

        all_nodes = graphview_get_all_nodes(gv, &all_n);
        if (all_nodes && all_n > 0)
        {
            HASHCTL hash_ctl;
            HTAB *id_to_index;
            bool found;
            int total_dir = 0;
            int e_idx = 0;

            all_node_count = all_n;
            all_node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, all_node_count * sizeof(int64), MCXT_ALLOC_HUGE);
            memcpy(all_node_ids, all_nodes, all_node_count * sizeof(int64));
            pfree(all_nodes);
            degrees = (int32 *) MemoryContextAllocExtended(caller_ctx, all_node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            communities = (int32 *) MemoryContextAllocExtended(caller_ctx, all_node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

            memset(&hash_ctl, 0, sizeof(hash_ctl));
            hash_ctl.keysize = sizeof(int64);
            hash_ctl.entrysize = 2 * sizeof(int64);
            hash_ctl.hcxt = CurrentMemoryContext;
            id_to_index = hash_create("mod_id_to_index", all_node_count, &hash_ctl,
                                      HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            for (i = 0; i < all_node_count; i++)
            {
                int64 *ent = (int64 *) hash_search(id_to_index, &all_node_ids[i],
                                                   HASH_ENTER, &found);
                if (!found) ent[1] = i;
            }

            /* Map input community assignments to indices */
            for (j = 0; j < node_nelems; j++)
            {
                int64 *ent = (int64 *) hash_search(id_to_index, &input_node_ids[j],
                                                   HASH_FIND, NULL);
                if (ent)
                    communities[ent[1]] = input_comm_ids[j];
            }

            for (i = 0; i < all_node_count; i++)
            {
                int32 nc = 0;
                (void) graphview_get_neighbors(gv, all_node_ids[i], &nc);
                total_dir += nc;
            }
            edges = (MEdge *) MemoryContextAllocExtended(caller_ctx, Max(total_dir, 1) * sizeof(MEdge), MCXT_ALLOC_HUGE);

            for (i = 0; i < all_node_count; i++)
            {
                int32 nc = 0;
                int64 *nb = graphview_get_neighbors(gv, all_node_ids[i], &nc);
                int kk;
                CHECK_FOR_INTERRUPTS();
                if (!nb) continue;
                for (kk = 0; kk < nc; kk++)
                {
                    int64 *ent = (int64 *) hash_search(id_to_index, &nb[kk],
                                                       HASH_FIND, NULL);
                    if (ent)
                    {
                        edges[e_idx].from_idx = i;
                        edges[e_idx].to_idx   = ent[1];
                        degrees[i]++;
                        degrees[ent[1]]++;
                        e_idx++;
                    }
                }
            }
            edge_count = e_idx;
            hash_destroy(id_to_index);
            used_csr = true;
        }
        else if (all_nodes)
        {
            pfree(all_nodes);
        }
    }
    }  /* end GraphView gv scope */

    if (used_csr && all_node_count == 0)
        PG_RETURN_FLOAT8(0.0);

    if (!used_csr) {
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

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
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    all_node_count = SPI_processed;
    if (all_node_count == 0) {
        SPI_finish();
        PG_RETURN_FLOAT8(0.0);
    }

    all_node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, all_node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    degrees = (int32 *) MemoryContextAllocExtended(caller_ctx, all_node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    communities = (int32 *) MemoryContextAllocExtended(caller_ctx, all_node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < all_node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        all_node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    /* Map input community assignments to indices */
    for (i = 0; i < all_node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < node_nelems; j++) {
            if (all_node_ids[i] == input_node_ids[j]) {
                communities[i] = input_comm_ids[j];
                break;
            }
        }
    }

    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT e.from_node, e.to_node "
        "FROM pdb_edges e ");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);

    edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
    edges = (MEdge *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(MEdge), MCXT_ALLOC_HUGE);

    if (ret == SPI_OK_SELECT) {
        for (i = 0; i < edge_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));

            CHECK_FOR_INTERRUPTS();

            edges[i].from_idx = -1;
            edges[i].to_idx = -1;

            for (j = 0; j < all_node_count; j++) {
                if (all_node_ids[j] == from_id) { edges[i].from_idx = j; degrees[j]++; }
                if (all_node_ids[j] == to_id) { edges[i].to_idx = j; degrees[j]++; }
            }
        }
    }

    SPI_finish();
    } /* end !used_csr */

    Q = compute_modularity(all_node_count, edges, edge_count, communities, degrees);

    pfree(edges);
    pfree(communities);
    pfree(degrees);
    pfree(all_node_ids);
    pfree(input_node_ids);
    pfree(input_comm_ids);

    PG_RETURN_FLOAT8(Q);
}

/*
 * pdb_modularity_components
 *
 * Compute modularity using connected components as communities.
 * Useful as a baseline comparison for community detection algorithms.
 *
 * Returns:
 *   DOUBLE PRECISION - modularity of the component partition.
 */
Datum
pdb_modularity_components(PG_FUNCTION_ARGS)
{
    MemoryContext caller_ctx;
    int64 *node_ids;
    int32 node_count;
    MEdge *edges;
    int32 edge_count;
    int32 *degrees;
    int32 *parent, *rank_arr, *communities;
    float8 Q;
    int i, j, ret;

    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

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
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    if (node_count == 0) {
        SPI_finish();
        PG_RETURN_FLOAT8(0.0);
    }

    node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    degrees = (int32 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT e.from_node, e.to_node "
        "FROM pdb_edges e ");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);

    edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
    edges = (MEdge *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(MEdge), MCXT_ALLOC_HUGE);

    if (ret == SPI_OK_SELECT) {
        for (i = 0; i < edge_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));

            CHECK_FOR_INTERRUPTS();

            edges[i].from_idx = -1;
            edges[i].to_idx = -1;

            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == from_id) { edges[i].from_idx = j; degrees[j]++; }
                if (node_ids[j] == to_id) { edges[i].to_idx = j; degrees[j]++; }
            }
        }
    }

    SPI_finish();

    /* Union-Find for components */
    parent = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    rank_arr = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    communities = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    for (i = 0; i < node_count; i++)
        parent[i] = i;

    for (i = 0; i < edge_count; i++) {
        CHECK_FOR_INTERRUPTS();
        if (edges[i].from_idx >= 0 && edges[i].to_idx >= 0) {
            int32 ra = edges[i].from_idx;
            int32 rb = edges[i].to_idx;
            while (parent[ra] != ra) { parent[ra] = parent[parent[ra]]; ra = parent[ra]; }
            while (parent[rb] != rb) { parent[rb] = parent[parent[rb]]; rb = parent[rb]; }
            if (ra != rb) {
                if (rank_arr[ra] < rank_arr[rb]) parent[ra] = rb;
                else if (rank_arr[ra] > rank_arr[rb]) parent[rb] = ra;
                else { parent[rb] = ra; rank_arr[ra]++; }
            }
        }
    }

    for (i = 0; i < node_count; i++) {
        int32 r = i;
        CHECK_FOR_INTERRUPTS();
        while (parent[r] != r) { parent[r] = parent[parent[r]]; r = parent[r]; }
        communities[i] = r;
    }

    Q = compute_modularity(node_count, edges, edge_count, communities, degrees);

    pfree(communities);
    pfree(parent);
    pfree(rank_arr);
    pfree(edges);
    pfree(degrees);
    pfree(node_ids);

    PG_RETURN_FLOAT8(Q);
}
