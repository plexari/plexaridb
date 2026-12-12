/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Subgraph Extraction
 * ====================
 * Extract induced subgraphs, ego networks, and neighborhood subgraphs.
 *
 * An induced subgraph contains a given set of vertices and all edges
 * between them from the original graph.
 *
 * Use Cases:
 * - Ego network analysis (a node's local neighborhood)
 * - Community visualization
 * - Feature extraction for graph ML
 * - Focused analysis on subsets of large graphs
 *
 * Projected Graphs
 * - pdb_project_subgraph(name, algorithm, component_id): materialize a
 *   community/component as a projected subgraph for further analysis
 * - pdb_project_subgraph_from_nodes(name, node_ids): project from explicit node set
 * - pdb_drop_subgraph(name): drop projected subgraph tables
 * - pdb_subgraph_stats(name): return node/edge counts for a projected subgraph
 *
 * References:
 * - Bollobas (1998): "Modern Graph Theory"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "utils/array.h"
#include "utils/lsyscache.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"
#include <limits.h>

#include "plexaridb.h"   /* get_current_graph_id() for scoping reads */

PG_FUNCTION_INFO_V1(pdb_induced_subgraph);
PG_FUNCTION_INFO_V1(pdb_ego_graph);
PG_FUNCTION_INFO_V1(pdb_neighborhood_size);
PG_FUNCTION_INFO_V1(pdb_project_subgraph);
PG_FUNCTION_INFO_V1(pdb_project_subgraph_from_nodes);
PG_FUNCTION_INFO_V1(pdb_drop_subgraph);
PG_FUNCTION_INFO_V1(pdb_subgraph_stats);

typedef struct SGEdge {
    int64 from_id;
    int64 to_id;
} SGEdge;

typedef struct SGState {
    SGEdge *edges;
    int32 count;
} SGState;

/*
 * pdb_induced_subgraph
 *
 * Given an array of node IDs, return all edges where both endpoints
 * are in the specified set.
 *
 * Parameters:
 *   node_ids: BIGINT[] - set of nodes
 *
 * Returns:
 *   SET OF (from_node BIGINT, to_node BIGINT)
 */
Datum
pdb_induced_subgraph(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        ArrayType *arr = PG_GETARG_ARRAYTYPE_P(0);
        Datum *elems;
        int nelems;
        int16 elmlen;
        bool elmbyval;
        char elmalign;
        int64 *node_set;
        SGEdge *result_edges;
        int32 result_count = 0;
        int32 result_cap = 64;
        int i, j, ret;
        SGState *state;

        funcctx = SRF_FIRSTCALL_INIT();

        get_typlenbyvalalign(INT8OID, &elmlen, &elmbyval, &elmalign);
        deconstruct_array(arr, INT8OID, elmlen, elmbyval, elmalign,
                          &elems, NULL, &nelems);

        node_set = (int64 *) palloc_extended(nelems * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < nelems; i++)
            node_set[i] = DatumGetInt64(elems[i]);

        result_edges = (SGEdge *) palloc_extended(result_cap * sizeof(SGEdge), MCXT_ALLOC_HUGE);

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node "
                "FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            ret = SPI_execute(q.data, true, 0);
            pfree(q.data);
        }

        if (ret == SPI_OK_SELECT) {
            int32 edge_count = SPI_processed;

            for (i = 0; i < edge_count; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
                bool from_in = false, to_in = false;
                CHECK_FOR_INTERRUPTS();

                for (j = 0; j < nelems; j++) {
                    if (node_set[j] == from_id) from_in = true;
                    if (node_set[j] == to_id) to_in = true;
                }

                if (from_in && to_in) {
                    if (result_count >= result_cap) {
                        if (result_cap > INT_MAX / 2)
                            ereport(ERROR,
                                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                     errmsg("subgraph edge result set too large")));
                        result_cap *= 2;
                        result_edges = (SGEdge *) repalloc_huge(result_edges, result_cap * sizeof(SGEdge));
                    }
                    result_edges[result_count].from_id = from_id;
                    result_edges[result_count].to_id = to_id;
                    result_count++;
                }
            }
        }

        SPI_finish();

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (SGState *) palloc(sizeof(SGState));
        state->count = result_count;
        state->edges = (SGEdge *) palloc_extended(Max(result_count, 1) * sizeof(SGEdge), MCXT_ALLOC_HUGE);
        if (result_count > 0)
            memcpy(state->edges, result_edges, result_count * sizeof(SGEdge));

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "from_node", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "to_node", INT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = result_count;

        MemoryContextSwitchTo(oldcontext);

        pfree(result_edges);
        pfree(node_set);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls_out[2] = {false, false};
        HeapTuple tuple;
        SGState *state = (SGState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->edges[idx].from_id);
        values[1] = Int64GetDatum(state->edges[idx].to_id);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls_out);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_ego_graph
 *
 * Extract the ego network of a node: all nodes within a given hop distance
 * and their interconnecting edges.
 *
 * Parameters:
 *   center_id: BIGINT - center node
 *   radius: INTEGER - hop distance (default 1)
 *
 * Returns:
 *   SET OF (from_node BIGINT, to_node BIGINT)
 */
Datum
pdb_ego_graph(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int64 center_id = PG_GETARG_INT64(0);
        int32 radius = PG_NARGS() > 1 ? PG_GETARG_INT32(1) : 1;
        int64 *node_ids;
        int32 node_count;
        int64 *edge_from, *edge_to;
        int32 edge_count;
        int32 center_idx = -1;
        bool *in_ego;
        int32 *queue;
        int32 *dist;
        int32 q_front, q_back;
        SGEdge *result_edges;
        int32 result_count = 0;
        int32 result_cap = 64;
        int i, j, ret;
        SGState *state;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (radius < 1) radius = 1;
        if (radius > 100) radius = 100;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            StringInfoData q;
            int gid = get_current_graph_id();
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
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < node_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            if (node_ids[i] == center_id) center_idx = i;
        }

        if (center_idx < 0) {
            SPI_finish();
            funcctx->max_calls = 0;
            pfree(node_ids);
            SRF_RETURN_DONE(funcctx);
        }

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node "
                "FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            ret = SPI_execute(q.data, true, 0);
            pfree(q.data);
        }

        edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
        edge_from = (int64 *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
        edge_to = (int64 *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < edge_count; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                edge_from[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                edge_to[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            }
        }

        SPI_finish();

        /* BFS from center to find all nodes within radius */
        in_ego = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        dist = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        queue = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

        for (i = 0; i < node_count; i++)
            dist[i] = -1;

        dist[center_idx] = 0;
        in_ego[center_idx] = true;
        queue[0] = center_idx;
        q_front = 0;
        q_back = 1;

        while (q_front < q_back) {
            int32 u_idx = queue[q_front++];
            int64 u_id = node_ids[u_idx];

            if (dist[u_idx] >= radius)
                continue;

            for (i = 0; i < edge_count; i++) {
                int64 neighbor_id = -1;
                CHECK_FOR_INTERRUPTS();

                if (edge_from[i] == u_id)
                    neighbor_id = edge_to[i];
                else if (edge_to[i] == u_id)
                    neighbor_id = edge_from[i];
                else
                    continue;

                /* Find neighbor index */
                for (j = 0; j < node_count; j++) {
                    if (node_ids[j] == neighbor_id) {
                        if (dist[j] < 0) {
                            dist[j] = dist[u_idx] + 1;
                            in_ego[j] = true;
                            queue[q_back++] = j;
                        }
                        break;
                    }
                }
            }
        }

        /* Collect edges where both endpoints are in the ego graph */
        result_edges = (SGEdge *) palloc_extended(result_cap * sizeof(SGEdge), MCXT_ALLOC_HUGE);

        for (i = 0; i < edge_count; i++) {
            bool from_in = false, to_in = false;
            CHECK_FOR_INTERRUPTS();

            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == edge_from[i] && in_ego[j]) from_in = true;
                if (node_ids[j] == edge_to[i] && in_ego[j]) to_in = true;
            }

            if (from_in && to_in) {
                if (result_count >= result_cap) {
                    if (result_cap > INT_MAX / 2)
                        ereport(ERROR,
                                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                 errmsg("subgraph edge result set too large")));
                    result_cap *= 2;
                    result_edges = (SGEdge *) repalloc_huge(result_edges, result_cap * sizeof(SGEdge));
                }
                result_edges[result_count].from_id = edge_from[i];
                result_edges[result_count].to_id = edge_to[i];
                result_count++;
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (SGState *) palloc(sizeof(SGState));
        state->count = result_count;
        state->edges = (SGEdge *) palloc_extended(Max(result_count, 1) * sizeof(SGEdge), MCXT_ALLOC_HUGE);
        if (result_count > 0)
            memcpy(state->edges, result_edges, result_count * sizeof(SGEdge));

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "from_node", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "to_node", INT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = result_count;

        MemoryContextSwitchTo(oldcontext);

        pfree(result_edges);
        pfree(queue);
        pfree(dist);
        pfree(in_ego);
        pfree(edge_from);
        pfree(edge_to);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls_out[2] = {false, false};
        HeapTuple tuple;
        SGState *state = (SGState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->edges[idx].from_id);
        values[1] = Int64GetDatum(state->edges[idx].to_id);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls_out);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_neighborhood_size
 *
 * Count the number of nodes within a given hop distance from a node.
 *
 * Parameters:
 *   center_id: BIGINT - center node
 *   radius: INTEGER - hop distance (default 1)
 *
 * Returns:
 *   INTEGER - number of nodes in the neighborhood (including center)
 */
Datum
pdb_neighborhood_size(PG_FUNCTION_ARGS)
{
    int64 center_id = PG_GETARG_INT64(0);
    int32 radius = PG_NARGS() > 1 ? PG_GETARG_INT32(1) : 1;
    MemoryContext caller_ctx;
    int64 *node_ids;
    int32 node_count;
    int64 *edge_from, *edge_to;
    int32 edge_count;
    int32 center_idx = -1;
    int32 *dist;
    int32 *queue;
    int32 q_front, q_back;
    int32 neighborhood_count = 0;
    int i, j, ret;

    caller_ctx = CurrentMemoryContext;

    if (radius < 0) radius = 0;
    if (radius > 100) radius = 100;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
        StringInfoData q;
        int gid = get_current_graph_id();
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

    node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        if (node_ids[i] == center_id) center_idx = i;
    }

    if (center_idx < 0) {
        SPI_finish();
        pfree(node_ids);
        PG_RETURN_INT32(0);
    }

    {
        StringInfoData q;
        int gid = get_current_graph_id();
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node "
            "FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);
    }

    edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
    edge_from = (int64 *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    edge_to = (int64 *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);

    if (ret == SPI_OK_SELECT) {
        for (i = 0; i < edge_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            edge_from[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            edge_to[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
        }
    }

    SPI_finish();

    /* BFS from center */
    dist = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    queue = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    for (i = 0; i < node_count; i++)
        dist[i] = -1;

    dist[center_idx] = 0;
    queue[0] = center_idx;
    q_front = 0;
    q_back = 1;
    neighborhood_count = 1;

    while (q_front < q_back) {
        int32 u_idx = queue[q_front++];
        int64 u_id = node_ids[u_idx];

        if (dist[u_idx] >= radius)
            continue;

        for (i = 0; i < edge_count; i++) {
            int64 neighbor_id = -1;
            CHECK_FOR_INTERRUPTS();

            if (edge_from[i] == u_id)
                neighbor_id = edge_to[i];
            else if (edge_to[i] == u_id)
                neighbor_id = edge_from[i];
            else
                continue;

            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == neighbor_id) {
                    if (dist[j] < 0) {
                        dist[j] = dist[u_idx] + 1;
                        queue[q_back++] = j;
                        neighborhood_count++;
                    }
                    break;
                }
            }
        }
    }

    pfree(queue);
    pfree(dist);
    pfree(edge_from);
    pfree(edge_to);
    pfree(node_ids);

    PG_RETURN_INT32(neighborhood_count);
}

/* ============================================================================
 * Projected Graphs
 * ============================================================================
 *
 * Project a subgraph from community detection results into materialized
 * tables for further analysis (within-component degree, cross-community
 * edges, etc.).
 *
 * Tables created:
 *   pdb_projected_<name>_nodes (node_id, node_type, node_labels, properties)
 *   pdb_projected_<name>_edges (edge_id, from_node, to_node, edge_type, properties)
 * ============================================================================ */

/*
 * Check a subgraph name and lower it in place to the form its tables are
 * named by.
 *
 * The name goes into the unquoted table names pdb_projected_<name>_nodes and
 * pdb_projected_<name>_edges, which PostgreSQL folds to lower case, while the
 * existence checks compare it with pg_tables.tablename as text.  So the name
 * is lowered here once, and every later use sees the folded form: 'MyGraph'
 * and 'mygraph' name the same subgraph, as they name the same tables.  A name
 * is at most 43 characters, so that the longer table name stays within the
 * 63-byte identifier limit: past it PostgreSQL truncates both names to the
 * same identifier.  Letters, digits and underscores only.
 */
#define SUBGRAPH_NAME_MAX (NAMEDATALEN - 1 - (int) strlen("pdb_projected__nodes"))

static void
validate_subgraph_name(char *name)
{
    int   i;
    int   len = strlen(name);

    if (len == 0 || len > SUBGRAPH_NAME_MAX)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("subgraph name must be 1-%d characters", SUBGRAPH_NAME_MAX)));

    for (i = 0; i < len; i++)
    {
        char c = name[i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '_'))
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("subgraph name must contain only alphanumeric characters and underscores")));
        if (c >= 'A' && c <= 'Z')
            name[i] = c - 'A' + 'a';
    }
}

/*
 * Create the projected tables from a node-selection SQL query: the nodes
 * node_sql returns that are in the current graph's scope, and the scoped
 * relationships between them, each table indexed on its node ids.
 * node_sql must return a single BIGINT column of node ids.  Returns the
 * number of nodes projected.
 */
static int32
project_subgraph_tables(const char *name, const char *node_sql)
{
    StringInfoData sql;
    int ret;
    int32 node_count;

    /* Create nodes table structure */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "CREATE TABLE pdb_projected_%s_nodes ("
        "node_id bigint, node_type text, node_labels text[], properties jsonb)",
        name);
    ret = SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    if (ret != SPI_OK_UTILITY)
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("failed to create projected nodes table")));

    /* Insert matching nodes (scoped to current graph) */
    {
        int gid = get_current_graph_id();
        initStringInfo(&sql);
        appendStringInfo(&sql,
            "INSERT INTO pdb_projected_%s_nodes "
            "SELECT n.node_id, n.node_type, n.node_labels, n.properties "
            "FROM pdb_nodes n ",
            name);
        pdb_scope_join(&sql, "n", PDB_SCOPE_NODE, gid);
        appendStringInfo(&sql,
            "WHERE n.node_id IN (%s)",
            node_sql);
    }
    ret = SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    node_count = (ret == SPI_OK_INSERT) ? (int32) SPI_processed : 0;

    /* Create edges table structure */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "CREATE TABLE pdb_projected_%s_edges ("
        "edge_id bigint, from_node bigint, to_node bigint, "
        "edge_type text, properties jsonb)",
        name);
    ret = SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    if (ret != SPI_OK_UTILITY)
    {
        /* Clean up nodes table on failure */
        initStringInfo(&sql);
        appendStringInfo(&sql, "DROP TABLE IF EXISTS pdb_projected_%s_nodes", name);
        SPI_execute(sql.data, false, 0);
        pfree(sql.data);
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("failed to create projected edges table")));
    }

    /* Insert matching edges: both endpoints must be in the projected nodes */
    {
        int gid = get_current_graph_id();
        initStringInfo(&sql);
        appendStringInfo(&sql,
            "INSERT INTO pdb_projected_%s_edges "
            "SELECT e.edge_id, e.from_node, e.to_node, e.edge_type, e.properties "
            "FROM pdb_edges e ",
            name);
        pdb_scope_join(&sql, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfo(&sql,
            "WHERE e.from_node IN (SELECT node_id FROM pdb_projected_%s_nodes) "
            "AND e.to_node IN (SELECT node_id FROM pdb_projected_%s_nodes)",
            name,
            name);
    }
    SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    /* Create indexes on the projected tables */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "CREATE INDEX ON pdb_projected_%s_nodes (node_id)", name);
    SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    initStringInfo(&sql);
    appendStringInfo(&sql,
        "CREATE INDEX ON pdb_projected_%s_edges (from_node)", name);
    SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    initStringInfo(&sql);
    appendStringInfo(&sql,
        "CREATE INDEX ON pdb_projected_%s_edges (to_node)", name);
    SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    return node_count;
}

/*
 * pdb_project_subgraph
 *
 * Project a subgraph from community detection algorithm results.
 *
 * Parameters:
 *   name: TEXT - name for the projected subgraph (used in table names)
 *   algorithm: TEXT - algorithm to use: 'wcc', 'scc', 'louvain', 'leiden',
 *                     'label_propagation'
 *   component_id: BIGINT - which component/community to project
 *
 * Returns:
 *   INTEGER - number of nodes in the projected subgraph
 */
Datum
pdb_project_subgraph(PG_FUNCTION_ARGS)
{
    text *name_text = PG_GETARG_TEXT_PP(0);
    text *algo_text = PG_GETARG_TEXT_PP(1);
    int64 component_id = PG_GETARG_INT64(2);
    char *name = text_to_cstring(name_text);
    char *algorithm = text_to_cstring(algo_text);
    StringInfoData node_sql;
    int32 node_count;
    bool need_to_finish = false;
    int spi_result;

    validate_subgraph_name(name);

    spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed: %d", spi_result);

    /* Check if tables already exist */
    {
        StringInfoData check_sql;
        int ret;

        initStringInfo(&check_sql);
        appendStringInfo(&check_sql,
            "SELECT 1 FROM pg_tables WHERE tablename = 'pdb_projected_%s_nodes' "
            "AND schemaname = 'plexaridb'",
            name);
        ret = SPI_execute(check_sql.data, true, 1);
        pfree(check_sql.data);

        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            /* name is the message's argument: the error frees it. */
            if (need_to_finish) SPI_finish();
            ereport(ERROR,
                    (errcode(ERRCODE_DUPLICATE_TABLE),
                     errmsg("projected subgraph '%s' already exists, "
                            "use pdb_drop_subgraph() first", name)));
        }
    }

    /* Build node selection SQL based on algorithm */
    initStringInfo(&node_sql);

    if (strcmp(algorithm, "wcc") == 0)
    {
        appendStringInfo(&node_sql,
            "SELECT node_id FROM pdb_connected_components() "
            "WHERE component_id = " INT64_FORMAT, component_id);
    }
    else if (strcmp(algorithm, "scc") == 0)
    {
        appendStringInfo(&node_sql,
            "SELECT node_id FROM pdb_strongly_connected_components() "
            "WHERE component_id = " INT64_FORMAT, component_id);
    }
    else if (strcmp(algorithm, "louvain") == 0)
    {
        appendStringInfo(&node_sql,
            "SELECT node_id FROM pdb_louvain_communities() "
            "WHERE community_id = " INT64_FORMAT, component_id);
    }
    else if (strcmp(algorithm, "leiden") == 0)
    {
        appendStringInfo(&node_sql,
            "SELECT node_id FROM pdb_leiden_communities() "
            "WHERE community_id = " INT64_FORMAT, component_id);
    }
    else if (strcmp(algorithm, "label_propagation") == 0)
    {
        appendStringInfo(&node_sql,
            "SELECT node_id FROM pdb_label_propagation_communities() "
            "WHERE community_id = " INT64_FORMAT, component_id);
    }
    else
    {
        /* algorithm is the message's argument: the error frees it. */
        pfree(node_sql.data);
        if (need_to_finish) SPI_finish();
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("unsupported algorithm '%s'; "
                        "use 'wcc', 'scc', 'louvain', 'leiden', or 'label_propagation'",
                        algorithm)));
    }

    node_count = project_subgraph_tables(name, node_sql.data);

    pfree(node_sql.data);
    if (need_to_finish) SPI_finish();
    pfree(name);
    pfree(algorithm);

    PG_RETURN_INT32(node_count);
}

/*
 * pdb_project_subgraph_from_nodes
 *
 * Project a subgraph from an explicit array of node IDs.
 *
 * Parameters:
 *   name: TEXT - name for the projected subgraph
 *   node_ids: BIGINT[] - array of node IDs to include
 *
 * Returns:
 *   INTEGER - number of nodes in the projected subgraph
 */
Datum
pdb_project_subgraph_from_nodes(PG_FUNCTION_ARGS)
{
    text *name_text = PG_GETARG_TEXT_PP(0);
    ArrayType *arr = PG_GETARG_ARRAYTYPE_P(1);
    char *name = text_to_cstring(name_text);
    Datum *elems;
    int nelems;
    int16 elmlen;
    bool elmbyval;
    char elmalign;
    StringInfoData node_sql;
    int32 node_count;
    bool need_to_finish = false;
    int spi_result;
    int i;

    validate_subgraph_name(name);

    get_typlenbyvalalign(INT8OID, &elmlen, &elmbyval, &elmalign);
    deconstruct_array(arr, INT8OID, elmlen, elmbyval, elmalign,
                      &elems, NULL, &nelems);

    if (nelems == 0)
    {
        pfree(name);
        PG_RETURN_INT32(0);
    }

    spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed: %d", spi_result);

    /* Check if tables already exist */
    {
        StringInfoData check_sql;
        int ret;

        initStringInfo(&check_sql);
        appendStringInfo(&check_sql,
            "SELECT 1 FROM pg_tables WHERE tablename = 'pdb_projected_%s_nodes' "
            "AND schemaname = 'plexaridb'",
            name);
        ret = SPI_execute(check_sql.data, true, 1);
        pfree(check_sql.data);

        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            /* name is the message's argument: the error frees it. */
            if (need_to_finish) SPI_finish();
            ereport(ERROR,
                    (errcode(ERRCODE_DUPLICATE_TABLE),
                     errmsg("projected subgraph '%s' already exists, "
                            "use pdb_drop_subgraph() first", name)));
        }
    }

    /* Build VALUES list from array */
    initStringInfo(&node_sql);
    appendStringInfo(&node_sql, "SELECT unnest(ARRAY[");
    for (i = 0; i < nelems; i++)
    {
        if (i > 0) appendStringInfoChar(&node_sql, ',');
        appendStringInfo(&node_sql, INT64_FORMAT, DatumGetInt64(elems[i]));
    }
    appendStringInfo(&node_sql, "]::bigint[])");

    node_count = project_subgraph_tables(name, node_sql.data);

    pfree(node_sql.data);
    if (need_to_finish) SPI_finish();
    pfree(name);

    PG_RETURN_INT32(node_count);
}

/*
 * pdb_drop_subgraph
 *
 * Drop a projected subgraph (both nodes and edges tables).
 *
 * Parameters:
 *   name: TEXT - name of the projected subgraph to drop
 */
Datum
pdb_drop_subgraph(PG_FUNCTION_ARGS)
{
    text *name_text = PG_GETARG_TEXT_PP(0);
    char *name = text_to_cstring(name_text);
    StringInfoData sql;
    bool need_to_finish = false;
    int spi_result;

    validate_subgraph_name(name);

    spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed: %d", spi_result);

    initStringInfo(&sql);
    appendStringInfo(&sql, "DROP TABLE IF EXISTS pdb_projected_%s_edges", name);
    SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    initStringInfo(&sql);
    appendStringInfo(&sql, "DROP TABLE IF EXISTS pdb_projected_%s_nodes", name);
    SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    if (need_to_finish) SPI_finish();
    pfree(name);
    PG_RETURN_VOID();
}

/*
 * pdb_subgraph_stats
 *
 * Return statistics for a projected subgraph.
 *
 * Parameters:
 *   name: TEXT - name of the projected subgraph
 *
 * Returns:
 *   TABLE(node_count INTEGER, edge_count INTEGER, density DOUBLE PRECISION)
 */
Datum
pdb_subgraph_stats(PG_FUNCTION_ARGS)
{
    text *name_text = PG_GETARG_TEXT_PP(0);
    char *name = text_to_cstring(name_text);
    StringInfoData sql;
    int ret;
    int32 node_count = 0, edge_count = 0;
    float8 density = 0.0;
    TupleDesc tupdesc;
    Datum values[3];
    bool nulls[3] = {false, false, false};
    HeapTuple tuple;
    bool need_to_finish = false;
    int spi_result;

    validate_subgraph_name(name);

    spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed: %d", spi_result);

    /* Check table exists */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT 1 FROM pg_tables WHERE tablename = 'pdb_projected_%s_nodes' "
        "AND schemaname = 'plexaridb'",
        name);
    ret = SPI_execute(sql.data, true, 1);
    pfree(sql.data);

    if (ret != SPI_OK_SELECT || SPI_processed == 0)
    {
        /* name is the message's argument, so it is not freed before the
         * error: the error's memory context reset releases it. */
        if (need_to_finish) SPI_finish();
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_TABLE),
                 errmsg("projected subgraph '%s' does not exist", name)));
    }

    /* Count nodes */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT count(*)::integer FROM pdb_projected_%s_nodes", name);
    ret = SPI_execute(sql.data, true, 1);
    pfree(sql.data);

    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        bool isnull;
        node_count = DatumGetInt32(
            SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
    }

    /* Count edges */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT count(*)::integer FROM pdb_projected_%s_edges", name);
    ret = SPI_execute(sql.data, true, 1);
    pfree(sql.data);

    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        bool isnull;
        edge_count = DatumGetInt32(
            SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
    }

    if (need_to_finish) SPI_finish();

    /* Calculate density: |E| / (|V| * (|V| - 1)) for directed graphs */
    if (node_count > 1)
        density = (float8) edge_count / ((float8) node_count * (node_count - 1));

    /* Build result tuple */
    tupdesc = CreateTemplateTupleDesc(3);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_count", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "edge_count", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "density", FLOAT8OID, -1, 0);
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = Int32GetDatum(node_count);
    values[1] = Int32GetDatum(edge_count);
    values[2] = Float8GetDatum(density);

    tuple = heap_form_tuple(tupdesc, values, nulls);

    pfree(name);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}
