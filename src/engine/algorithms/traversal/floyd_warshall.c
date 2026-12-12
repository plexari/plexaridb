/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Floyd-Warshall All Pairs Shortest Path
 * =======================================
 * Computes shortest paths between all pairs of vertices in a weighted graph.
 *
 * The Floyd-Warshall algorithm is a dynamic programming approach that finds
 * shortest paths between all pairs of vertices. Unlike Dijkstra's algorithm
 * (single-source), Floyd-Warshall computes the complete distance matrix.
 *
 * Algorithm:
 *   For each vertex k (intermediate vertex):
 *     For each pair (i,j):
 *       dist[i][j] = min(dist[i][j], dist[i][k] + dist[k][j])
 *
 * The algorithm considers paths that go through increasingly larger sets of
 * intermediate vertices, eventually finding the shortest path for each pair.
 *
 * Properties:
 *   - Works with weighted graphs (positive or negative edge weights)
 *   - Cannot handle negative cycles (pdb_floyd_warshall raises an error
 *     when it finds one)
 *   - Computes complete distance matrix in O(V³) time
 *   - Space complexity: O(V²) for distance matrix
 *   - Simple implementation, no priority queue needed
 *
 * Applications:
 *   1. Network Analysis: Compute graph diameter, radius, center
 *   2. Transportation: All-to-all travel times in road networks
 *   3. Social Networks: Average path length, six degrees of separation
 *   4. Network Design: Optimize placement of hubs/centers
 *   5. Routing Tables: Precompute all routes in small networks
 *   6. Game Theory: Compute payoff matrices
 *   7. Clustering: Distance-based clustering algorithms
 *
 * Comparison with Other Algorithms:
 *   - BFS: Unweighted graphs only, O(V(V+E))
 *   - Dijkstra: Single-source, positive weights, O(V (V + E) log V) for all
 *     sources
 *   - Bellman-Ford: Single-source, handles negative weights, O(V²E) for all sources
 *   - Floyd-Warshall: All-pairs, handles negative weights, O(V³)
 *
 * When to Use:
 *   - Dense graphs (many edges)
 *   - Need all-pairs distances
 *   - Small to moderate number of vertices (< 1000)
 *   - Simple implementation preferred over complexity
 *
 * Graph Metrics Enabled:
 *   - Diameter: Maximum shortest path distance
 *   - Radius: Minimum eccentricity
 *   - Center: Nodes with eccentricity = radius
 *   - Average Path Length: Mean of all shortest paths
 *   - Eccentricity: Maximum distance from a node to any other
 *
 * Complexity:
 *   - Time: O(V³) - three nested loops over vertices
 *   - Space: O(V²) - distance matrix storage
 *
 * References:
 *   - Floyd (1962): "Algorithm 97: Shortest Path"
 *   - Warshall (1962): "A theorem on boolean matrices"
 *   - Cormen et al. (2009): "Introduction to Algorithms" (CLRS)
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include <math.h>
#include <float.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_args.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_floyd_warshall);
PG_FUNCTION_INFO_V1(pdb_graph_eccentricity);

/* Maximum value for distances */
#define INF DBL_MAX

/*
 * pdb_floyd_warshall
 *
 * Compute shortest paths between all pairs of vertices.
 *
 * Parameters:
 *   node_ids: Array of node IDs to analyze (NULL = all nodes) (BIGINT[])
 *   use_weights: Whether to use edge weights (default true) (BOOLEAN)
 *   direction: 'both' (default), 'outgoing', or 'incoming' (TEXT)
 *
 * Returns:
 *   TABLE (from_node BIGINT, to_node BIGINT, distance REAL)
 */
Datum
pdb_floyd_warshall(PG_FUNCTION_ARGS)
{
    ArrayType *node_array = NULL;
    int64 *node_ids = NULL;
    int32 node_count;
    bool use_weights = true;
    text *direction_text;
    char *direction = "both";
    bool outgoing = true;
    bool incoming = true;

    float8 **dist;
    int i, j, k;
    StringInfoData query;
    int ret;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    /* Connect to SPI early */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get node list */
    if (!PG_ARGISNULL(0)) {
        node_array = PG_GETARG_ARRAYTYPE_P(0);
        node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);
    } else {
        /* Get all nodes from pdb_nodes */
        {
            StringInfoData nq;
            int gid = get_current_graph_id();
            initStringInfo(&nq);
            appendStringInfoString(&nq,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&nq, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&nq,
                "ORDER BY n.node_id");
            ret = SPI_execute(nq.data, true, 0);
            pfree(nq.data);
        }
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

    /* Get use_weights parameter */
    if (!PG_ARGISNULL(1))
        use_weights = PG_GETARG_BOOL(1);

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

    /* Allocate distance matrix */
    dist = (float8 **) palloc_extended(node_count * sizeof(float8 *), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        dist[i] = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
        for (j = 0; j < node_count; j++) {
            dist[i][j] = (i == j) ? 0.0 : INF;
        }
    }

    /* Build query to get edges */
    initStringInfo(&query);
    {
        int gid = get_current_graph_id();
        if (outgoing && incoming) {
            if (use_weights) {
                appendStringInfoString(&query,
                    "SELECT e.from_node, e.to_node, e.weight FROM pdb_edges e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
                appendStringInfoString(&query,
                    "UNION ALL "
                    "SELECT e.to_node AS from_node, e.from_node AS to_node, e.weight FROM pdb_edges e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
            } else {
                appendStringInfoString(&query,
                    "SELECT e.from_node, e.to_node, 1.0::real AS weight FROM pdb_edges e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
                appendStringInfoString(&query,
                    "UNION ALL "
                    "SELECT e.to_node AS from_node, e.from_node AS to_node, 1.0::real AS weight FROM pdb_edges e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
            }
        } else if (outgoing) {
            if (use_weights) {
                appendStringInfoString(&query,
                    "SELECT e.from_node, e.to_node, e.weight FROM pdb_edges e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
            } else {
                appendStringInfoString(&query,
                    "SELECT e.from_node, e.to_node, 1.0::real AS weight FROM pdb_edges e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
            }
        } else if (incoming) {
            if (use_weights) {
                appendStringInfoString(&query,
                    "SELECT e.to_node AS from_node, e.from_node AS to_node, e.weight FROM pdb_edges e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
            } else {
                appendStringInfoString(&query,
                    "SELECT e.to_node AS from_node, e.from_node AS to_node, 1.0::real AS weight FROM pdb_edges e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
            }
        }
    }

    /* Execute edge query */
    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch edges");

    /* Initialize distance matrix with direct edges */
    for (i = 0; i < SPI_processed; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
        float8 weight = DatumGetFloat4(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 3, &isnull));

        /* Find indices */
        int32 from_idx = -1, to_idx = -1;
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < node_count; j++) {
            if (node_ids[j] == from_id) from_idx = j;
            if (node_ids[j] == to_id) to_idx = j;
        }

        if (from_idx >= 0 && to_idx >= 0) {
            if (weight < dist[from_idx][to_idx])
                dist[from_idx][to_idx] = weight;
        }
    }

    /* Floyd-Warshall algorithm */
    for (k = 0; k < node_count; k++) {
        for (i = 0; i < node_count; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < node_count; j++) {
                if (dist[i][k] != INF && dist[k][j] != INF) {
                    float8 new_dist = dist[i][k] + dist[k][j];
                    if (new_dist < dist[i][j]) {
                        dist[i][j] = new_dist;
                    }
                }
            }
        }

        /* Check for progress every 100 iterations to allow cancellation */
        if (k % 100 == 0)
            CHECK_FOR_INTERRUPTS();
    }

    /* Check for negative cycles */
    for (i = 0; i < node_count; i++) {
        if (dist[i][i] < 0) {
            ereport(ERROR,
                    (errcode(ERRCODE_DATA_EXCEPTION),
                     errmsg("negative cycle detected in graph")));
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
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "from_node", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "to_node", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "distance", FLOAT4OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Output results */
    for (i = 0; i < node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < node_count; j++) {
            if (dist[i][j] != INF) {
                Datum values[3];
                bool nulls[3] = {false, false, false};

                values[0] = Int64GetDatum(node_ids[i]);
                values[1] = Int64GetDatum(node_ids[j]);
                values[2] = Float4GetDatum((float4)dist[i][j]);

                tuplestore_putvalues(tupstore, tupdesc, values, nulls);
            }
        }
    }

    /* Cleanup */
    for (i = 0; i < node_count; i++)
        pfree(dist[i]);
    pfree(dist);

    SPI_finish();

    PG_RETURN_VOID();
}

/*
 * pdb_graph_eccentricity
 *
 * Compute eccentricity for each node: the largest distance to any node it
 * reaches.  Unreachable nodes are ignored, so a node that reaches nothing
 * has eccentricity 0.  Negative cycles are not checked for.
 *
 * Eccentricity is used to compute graph diameter (max eccentricity) and
 * radius (min eccentricity).
 *
 * Parameters:
 *   node_ids: Array of node IDs to analyze (NULL = all nodes) (BIGINT[])
 *   use_weights: Whether to use edge weights (default true) (BOOLEAN)
 *   direction: 'both' (default), 'outgoing', or 'incoming' (TEXT)
 *
 * Returns:
 *   TABLE (node_id BIGINT, eccentricity REAL)
 */
Datum
pdb_graph_eccentricity(PG_FUNCTION_ARGS)
{
    ArrayType *node_array = NULL;
    int64 *node_ids = NULL;
    int32 node_count;
    bool use_weights = true;
    text *direction_text;
    char *direction = "both";
    bool outgoing = true;
    bool incoming = true;

    float8 **dist;
    float8 *eccentricity;
    int i, j, k;
    StringInfoData query;
    int ret;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    /* Connect to SPI early */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get node list */
    if (!PG_ARGISNULL(0)) {
        node_array = PG_GETARG_ARRAYTYPE_P(0);
        node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);
    } else {
        /* Get all nodes from pdb_nodes */
        {
            StringInfoData nq;
            int gid = get_current_graph_id();
            initStringInfo(&nq);
            appendStringInfoString(&nq,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&nq, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&nq,
                "ORDER BY n.node_id");
            ret = SPI_execute(nq.data, true, 0);
            pfree(nq.data);
        }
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

    /* Get use_weights parameter */
    if (!PG_ARGISNULL(1))
        use_weights = PG_GETARG_BOOL(1);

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

    /* Allocate distance matrix */
    dist = (float8 **) palloc_extended(node_count * sizeof(float8 *), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        dist[i] = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
        for (j = 0; j < node_count; j++) {
            dist[i][j] = (i == j) ? 0.0 : INF;
        }
    }

    /* Build query to get edges */
    initStringInfo(&query);
    {
        int gid = get_current_graph_id();
        if (outgoing && incoming) {
            if (use_weights) {
                appendStringInfoString(&query,
                    "SELECT e.from_node, e.to_node, e.weight FROM pdb_edges e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
                appendStringInfoString(&query,
                    "UNION ALL "
                    "SELECT e.to_node AS from_node, e.from_node AS to_node, e.weight FROM pdb_edges e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
            } else {
                appendStringInfoString(&query,
                    "SELECT e.from_node, e.to_node, 1.0::real AS weight FROM pdb_edges e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
                appendStringInfoString(&query,
                    "UNION ALL "
                    "SELECT e.to_node AS from_node, e.from_node AS to_node, 1.0::real AS weight FROM pdb_edges e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
            }
        } else if (outgoing) {
            if (use_weights) {
                appendStringInfoString(&query,
                    "SELECT e.from_node, e.to_node, e.weight FROM pdb_edges e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
            } else {
                appendStringInfoString(&query,
                    "SELECT e.from_node, e.to_node, 1.0::real AS weight FROM pdb_edges e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
            }
        } else if (incoming) {
            if (use_weights) {
                appendStringInfoString(&query,
                    "SELECT e.to_node AS from_node, e.from_node AS to_node, e.weight FROM pdb_edges e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
            } else {
                appendStringInfoString(&query,
                    "SELECT e.to_node AS from_node, e.from_node AS to_node, 1.0::real AS weight FROM pdb_edges e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
            }
        }
    }

    /* Execute edge query */
    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch edges");

    /* Initialize distance matrix with direct edges */
    for (i = 0; i < SPI_processed; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
        float8 weight = DatumGetFloat4(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 3, &isnull));

        /* Find indices */
        int32 from_idx = -1, to_idx = -1;
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < node_count; j++) {
            if (node_ids[j] == from_id) from_idx = j;
            if (node_ids[j] == to_id) to_idx = j;
        }

        if (from_idx >= 0 && to_idx >= 0) {
            if (weight < dist[from_idx][to_idx])
                dist[from_idx][to_idx] = weight;
        }
    }

    /* Floyd-Warshall algorithm */
    for (k = 0; k < node_count; k++) {
        for (i = 0; i < node_count; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < node_count; j++) {
                if (dist[i][k] != INF && dist[k][j] != INF) {
                    float8 new_dist = dist[i][k] + dist[k][j];
                    if (new_dist < dist[i][j]) {
                        dist[i][j] = new_dist;
                    }
                }
            }
        }

        if (k % 100 == 0)
            CHECK_FOR_INTERRUPTS();
    }

    /* Compute eccentricity for each node */
    eccentricity = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        float8 max_dist = 0.0;
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < node_count; j++) {
            if (i != j && dist[i][j] != INF && dist[i][j] > max_dist) {
                max_dist = dist[i][j];
            }
        }
        eccentricity[i] = max_dist;
    }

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
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "eccentricity", FLOAT4OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Output results */
    for (i = 0; i < node_count; i++) {
        Datum values[2];
        bool nulls[2] = {false, false};

        values[0] = Int64GetDatum(node_ids[i]);
        values[1] = Float4GetDatum((float4)eccentricity[i]);

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    /* Cleanup */
    for (i = 0; i < node_count; i++)
        pfree(dist[i]);
    pfree(dist);
    pfree(eccentricity);

    SPI_finish();

    PG_RETURN_VOID();
}
