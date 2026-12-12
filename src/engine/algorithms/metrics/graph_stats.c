/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Summary Statistics
 * ========================
 * Compute comprehensive graph metrics in a single function call.
 *
 * Returns a summary of key graph properties:
 * - Node count, edge count
 * - Average degree, max degree, min degree
 * - Density
 * - Number of connected components
 * - Number of self-loops
 * - Number of isolated nodes
 *
 * Also provides degree distribution as a set-returning function.
 *
 * Complexity: O(V + E)
 *
 * Use Cases:
 * - Quick graph profiling and exploration
 * - Data quality checks
 * - Feature extraction for graph classification
 * - Monitoring graph evolution over time
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_graph_summary);
PG_FUNCTION_INFO_V1(pdb_degree_distribution);
PG_FUNCTION_INFO_V1(pdb_degree_histogram);

/* State for the degree distribution set-returning function (SRF) */
typedef struct DegreeDistState {
    int32 *degrees;
    int32 *counts;
    int32 num_distinct;
} DegreeDistState;

/* State for degree histogram SRF */
typedef struct DegreeHistState {
    int64 *node_ids;
    int32 *in_degrees;
    int32 *out_degrees;
    int32 *total_degrees;
    int32 node_count;
} DegreeHistState;

/*
 * Union-Find for counting connected components
 */
static int32
uf_find_stats(int32 *parent, int32 x)
{
    while (parent[x] != x) {
        parent[x] = parent[parent[x]];
        x = parent[x];
    }
    return x;
}

static void
uf_union_stats(int32 *parent, int32 *rank_arr, int32 x, int32 y)
{
    int32 rx = uf_find_stats(parent, x);
    int32 ry = uf_find_stats(parent, y);

    if (rx == ry) return;

    if (rank_arr[rx] < rank_arr[ry]) {
        parent[rx] = ry;
    } else if (rank_arr[rx] > rank_arr[ry]) {
        parent[ry] = rx;
    } else {
        parent[ry] = rx;
        rank_arr[rx]++;
    }
}

/*
 * pdb_graph_summary
 *
 * Return graph statistics as (metric, value) rows.  Counts and degree
 * statistics come from SQL aggregates, which hold nothing in memory.
 *
 * connected_components is exact, by union-find over every edge in
 * memory, for a graph of at most GRAPH_SUMMARY_COMPONENT_THRESHOLD
 * nodes.  Past it the count is an upper bound with a NOTICE: the
 * isolated nodes plus the number of distinct smaller endpoints of an
 * edge, so no edge is held in memory.
 *
 * Returns:
 *   TABLE(metric TEXT, value DOUBLE PRECISION)
 */

/* Above this many nodes the component count is estimated in SQL, not
 * counted in memory, so a large graph cannot exhaust memory here. */
#define GRAPH_SUMMARY_COMPONENT_THRESHOLD 500000

Datum
pdb_graph_summary(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        int ret;
        int64 node_count = 0, edge_count = 0;
        int64 self_loops = 0, isolated_nodes = 0;
        int64 num_components = 0;
        int64 max_degree = 0;
        float8 avg_degree = 0.0, density = 0.0;
        float8 min_degree_f = 0.0;

        text **metric_names;
        float8 *metric_values;
        int32 num_metrics;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        CHECK_FOR_INTERRUPTS();

        /* --- Node and edge counts via fast COUNT(*) --- */
        ret = ({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT count(*) FROM pdb_nodes n ");
        pdb_scope_join(&__q, "n", PDB_SCOPE_NODE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    });
        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            bool isnull;
            node_count = DatumGetInt64(SPI_getbinval(
                SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
        }

        ret = ({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT count(*) FROM pdb_edges e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    });
        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            bool isnull;
            edge_count = DatumGetInt64(SPI_getbinval(
                SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
        }

        CHECK_FOR_INTERRUPTS();

        /* --- Degree statistics via SQL aggregation (no memory allocation) --- */
        {
            StringInfoData __q;
            int __gid = get_current_graph_id();
            initStringInfo(&__q);
            appendStringInfoString(&__q,
                "SELECT COALESCE(avg(deg), 0)::float8, COALESCE(max(deg), 0), "
                "       COALESCE(min(deg), 0)::float8, count(*) FILTER (WHERE deg = 0) "
                "FROM ("
                "  SELECT n.node_id, COALESCE(d.deg, 0) AS deg "
                "  FROM pdb_nodes n ");
            pdb_scope_join(&__q, "n", PDB_SCOPE_NODE, __gid);
            appendStringInfoString(&__q,
                "  LEFT JOIN ("
                "    SELECT node_id, count(*) AS deg FROM ("
                "      SELECT e.from_node AS node_id FROM pdb_edges e ");
            pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, __gid);
            appendStringInfoString(&__q,
                "      UNION ALL "
                "      SELECT e.to_node AS node_id FROM pdb_edges e ");
            pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, __gid);
            appendStringInfoString(&__q,
                "    ) x GROUP BY node_id"
                "  ) d ON n.node_id = d.node_id"
                ") sub");
            ret = SPI_execute(__q.data, true, 0);
            pfree(__q.data);
        }

        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            bool isnull;
            avg_degree = DatumGetFloat8(SPI_getbinval(
                SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
            max_degree = DatumGetInt64(SPI_getbinval(
                SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2, &isnull));
            min_degree_f = DatumGetFloat8(SPI_getbinval(
                SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 3, &isnull));
            isolated_nodes = DatumGetInt64(SPI_getbinval(
                SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 4, &isnull));
        }

        CHECK_FOR_INTERRUPTS();

        /* --- Self-loops count --- */
        {
            StringInfoData __q;
            int __gid = get_current_graph_id();
            initStringInfo(&__q);
            appendStringInfoString(&__q,
                "SELECT count(*) FROM pdb_edges e ");
            pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, __gid);
            appendStringInfoString(&__q,
                "WHERE e.from_node = e.to_node");
            ret = SPI_execute(__q.data, true, 0);
            pfree(__q.data);
        }
        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            bool isnull;
            self_loops = DatumGetInt64(SPI_getbinval(
                SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* --- Density ---
         * The undirected density: each relationship joins two of the
         * n * (n - 1) / 2 unordered pairs, so the edge count is doubled
         * over n * (n - 1). */
        if (node_count > 1)
            density = 2.0 * (float8) edge_count /
                      ((float8) node_count * ((float8) node_count - 1));

        CHECK_FOR_INTERRUPTS();

        /* --- Connected components ---
         * Up to the threshold: exact, by union-find in memory.  Past it:
         * an upper bound from one SQL count, described below. */
        if (node_count <= GRAPH_SUMMARY_COMPONENT_THRESHOLD && node_count > 0)
        {
            /* Small/medium graph: exact Union-Find in memory */
            int i;
            int32 nc = (int32) node_count;
            int64 *node_ids = (int64 *) palloc_extended(nc * sizeof(int64), MCXT_ALLOC_HUGE);
            int32 *parent_arr = (int32 *) palloc_extended(nc * sizeof(int32), MCXT_ALLOC_HUGE);
            int32 *rank_arr = (int32 *) palloc_extended(nc * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

            ret = ({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&__q, "n", PDB_SCOPE_NODE, get_current_graph_id());
        appendStringInfoString(&__q,
            "ORDER BY n.node_id");
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    });

            if (ret == SPI_OK_SELECT)
            {
                /* The scoped read can return fewer rows than the count. */
                if ((uint64) nc > SPI_processed)
                    nc = (int32) SPI_processed;
                for (i = 0; i < nc; i++)
                {
                    bool isnull;
                    node_ids[i] = DatumGetInt64(SPI_getbinval(
                        SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 1, &isnull));
                    parent_arr[i] = i;
                }

                CHECK_FOR_INTERRUPTS();

                {
                    StringInfoData __q;
                    int __gid = get_current_graph_id();
                    initStringInfo(&__q);
                    appendStringInfoString(&__q,
                        "SELECT e.from_node, e.to_node "
                        "FROM pdb_edges_undirected e ");
                    pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, __gid);
                    ret = SPI_execute(__q.data, true, 0);
                    pfree(__q.data);
                }

                if (ret == SPI_OK_SELECT)
                {
                    HTAB *id_map;
                    HASHCTL hctl;
                    typedef struct { int64 key; int32 idx; } IdMapEntry;

                    memset(&hctl, 0, sizeof(hctl));
                    hctl.keysize = sizeof(int64);
                    hctl.entrysize = sizeof(IdMapEntry);
                    hctl.hcxt = CurrentMemoryContext;
                    id_map = hash_create("id_map", nc, &hctl,
                                         HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

                    for (i = 0; i < nc; i++)
                    {
                        bool found;
                        IdMapEntry *e = hash_search(id_map, &node_ids[i],
                                                    HASH_ENTER, &found);
                        e->idx = i;
                    }

                    for (i = 0; i < (int) SPI_processed; i++)
                    {
                        bool isnull;
                        int64 from_id = DatumGetInt64(SPI_getbinval(
                            SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 1, &isnull));
                        int64 to_id = DatumGetInt64(SPI_getbinval(
                            SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 2, &isnull));
                        IdMapEntry *fe, *te;

                        fe = hash_search(id_map, &from_id, HASH_FIND, NULL);
                        te = hash_search(id_map, &to_id, HASH_FIND, NULL);

                        if (fe && te)
                            uf_union_stats(parent_arr, rank_arr, fe->idx, te->idx);

                        if (i % 100000 == 0)
                            CHECK_FOR_INTERRUPTS();
                    }

                    hash_destroy(id_map);
                }

                /* Count distinct roots */
                {
                    bool *seen = (bool *) palloc_extended(nc * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                    for (i = 0; i < nc; i++)
                    {
                        int32 root = uf_find_stats(parent_arr, i);
                        CHECK_FOR_INTERRUPTS();
                        if (!seen[root])
                        {
                            seen[root] = true;
                            num_components++;
                        }
                    }
                    pfree(seen);
                }
            }

            pfree(node_ids);
            pfree(parent_arr);
            pfree(rank_arr);
        }
        else if (node_count > GRAPH_SUMMARY_COMPONENT_THRESHOLD)
        {
            /* Large graph: each isolated node is a component, and every
             * other component holds at least one distinct smaller endpoint
             * of an edge, so their sum bounds the count from above. */
            num_components = isolated_nodes;  /* Each isolate is its own component */

            /* Count the distinct smaller endpoints, an upper bound on the
             * components that have an edge. */
            {
                StringInfoData __q;
                int __gid = get_current_graph_id();
                initStringInfo(&__q);
                appendStringInfoString(&__q,
                    "SELECT count(DISTINCT component) FROM ("
                    "  SELECT LEAST(e.from_node, e.to_node) AS component "
                    "  FROM pdb_edges_undirected e ");
                pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, __gid);
                appendStringInfoString(&__q,
                    ") sub");
                ret = SPI_execute(__q.data, true, 0);
                pfree(__q.data);
            }

            if (ret == SPI_OK_SELECT && SPI_processed > 0)
            {
                bool isnull;
                int64 edge_components = DatumGetInt64(SPI_getbinval(
                    SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
                /* An upper bound: the true count is at most
                 * edge_components. */
                num_components += edge_components;
            }

            elog(NOTICE, "graph_summary: large graph (%ld nodes), "
                 "connected_components is approximate", (long) node_count);
        }

        SPI_finish();

        /* Build results in multi_call context */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        num_metrics = 9;
        metric_names = (text **) palloc_extended(num_metrics * sizeof(text *), MCXT_ALLOC_HUGE);
        metric_values = (float8 *) palloc_extended(num_metrics * sizeof(float8), MCXT_ALLOC_HUGE);

        metric_names[0] = cstring_to_text("node_count");
        metric_values[0] = (float8) node_count;
        metric_names[1] = cstring_to_text("edge_count");
        metric_values[1] = (float8) edge_count;
        metric_names[2] = cstring_to_text("avg_degree");
        metric_values[2] = avg_degree;
        metric_names[3] = cstring_to_text("max_degree");
        metric_values[3] = (float8) max_degree;
        metric_names[4] = cstring_to_text("min_degree");
        metric_values[4] = min_degree_f;
        metric_names[5] = cstring_to_text("density");
        metric_values[5] = density;
        metric_names[6] = cstring_to_text("connected_components");
        metric_values[6] = (float8) num_components;
        metric_names[7] = cstring_to_text("self_loops");
        metric_values[7] = (float8) self_loops;
        metric_names[8] = cstring_to_text("isolated_nodes");
        metric_values[8] = (float8) isolated_nodes;

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "metric", TEXTOID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "value", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->max_calls = num_metrics;

        {
            void **ptrs = (void **) palloc(2 * sizeof(void *));
            ptrs[0] = metric_names;
            ptrs[1] = metric_values;
            funcctx->user_fctx = ptrs;
        }

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        void **ptrs = (void **) funcctx->user_fctx;
        text **metric_names = (text **) ptrs[0];
        float8 *metric_values = (float8 *) ptrs[1];
        int32 idx = funcctx->call_cntr;

        values[0] = PointerGetDatum(metric_names[idx]);
        values[1] = Float8GetDatum(metric_values[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_degree_distribution
 *
 * Return the degree distribution of the graph.
 * Uses SQL aggregation, O(V+E).
 *
 * Returns:
 *   SET OF (degree INTEGER, node_count INTEGER)
 */
Datum
pdb_degree_distribution(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        int ret, i;
        int32 num_distinct = 0;
        DegreeDistState *state;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        CHECK_FOR_INTERRUPTS();

        /* Compute degree distribution via SQL aggregation — O(V+E), no memory */
        {
            StringInfoData __q;
            int __gid = get_current_graph_id();
            initStringInfo(&__q);
            appendStringInfoString(&__q,
                "SELECT CAST(deg AS INTEGER), CAST(count(*) AS INTEGER) "
                "FROM ("
                "  SELECT COALESCE(d.deg, 0) AS deg "
                "  FROM pdb_nodes n ");
            pdb_scope_join(&__q, "n", PDB_SCOPE_NODE, __gid);
            appendStringInfoString(&__q,
                "  LEFT JOIN ("
                "    SELECT node_id, count(*) AS deg FROM ("
                "      SELECT e.from_node AS node_id FROM pdb_edges e ");
            pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, __gid);
            appendStringInfoString(&__q,
                "      UNION ALL "
                "      SELECT e.to_node AS node_id FROM pdb_edges e ");
            pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, __gid);
            appendStringInfoString(&__q,
                "    ) x GROUP BY node_id"
                "  ) d ON n.node_id = d.node_id"
                ") sub "
                "GROUP BY deg ORDER BY deg");
            ret = SPI_execute(__q.data, true, 0);
            pfree(__q.data);
        }

        if (ret != SPI_OK_SELECT || SPI_processed == 0)
        {
            SPI_finish();
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        num_distinct = (int32) SPI_processed;

        /* Store in multi_call context */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (DegreeDistState *) palloc(sizeof(DegreeDistState));
        state->degrees = (int32 *) palloc_extended(num_distinct * sizeof(int32), MCXT_ALLOC_HUGE);
        state->counts = (int32 *) palloc_extended(num_distinct * sizeof(int32), MCXT_ALLOC_HUGE);
        state->num_distinct = num_distinct;

        for (i = 0; i < num_distinct; i++)
        {
            bool isnull;
            state->degrees[i] = DatumGetInt32(SPI_getbinval(
                SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 1, &isnull));
            state->counts[i] = DatumGetInt32(SPI_getbinval(
                SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 2, &isnull));
        }

        SPI_finish();

        /* SPI_finish() puts back the memory context that was current at
         * SPI_connect(), which lasts one call.  The row descriptor has to
         * outlive it, and the context saved above was SPI's own, now
         * deleted, so the switch back at the end must not return to it. */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "degree", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "node_count", INT4OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = num_distinct;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        DegreeDistState *state = (DegreeDistState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int32GetDatum(state->degrees[idx]);
        values[1] = Int32GetDatum(state->counts[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_degree_histogram
 *
 * Return the degree of every node (in-degree, out-degree, total).
 * Uses SQL aggregation, O(V+E).
 *
 * Returns:
 *   SET OF (node_id BIGINT, in_degree INTEGER, out_degree INTEGER, total_degree INTEGER)
 */
Datum
pdb_degree_histogram(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        int ret, i;
        int32 node_count;
        DegreeHistState *state;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        CHECK_FOR_INTERRUPTS();

        /* Compute in-degree, out-degree via SQL aggregation — O(V+E) */
        {
            StringInfoData __q;
            int __gid = get_current_graph_id();
            initStringInfo(&__q);
            appendStringInfoString(&__q,
                "SELECT n.node_id, "
                "       COALESCE(ind.cnt, 0)::integer AS in_degree, "
                "       COALESCE(outd.cnt, 0)::integer AS out_degree, "
                "       (COALESCE(ind.cnt, 0) + COALESCE(outd.cnt, 0))::integer AS total_degree "
                "FROM pdb_nodes n ");
            pdb_scope_join(&__q, "n", PDB_SCOPE_NODE, __gid);
            appendStringInfoString(&__q,
                "LEFT JOIN ("
                "  SELECT e.to_node AS node_id, count(*) AS cnt "
                "  FROM pdb_edges e ");
            pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, __gid);
            appendStringInfoString(&__q,
                "  GROUP BY e.to_node"
                ") ind ON n.node_id = ind.node_id "
                "LEFT JOIN ("
                "  SELECT e.from_node AS node_id, count(*) AS cnt "
                "  FROM pdb_edges e ");
            pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, __gid);
            appendStringInfoString(&__q,
                "  GROUP BY e.from_node"
                ") outd ON n.node_id = outd.node_id "
                "ORDER BY n.node_id");
            ret = SPI_execute(__q.data, true, 0);
            pfree(__q.data);
        }

        if (ret != SPI_OK_SELECT || SPI_processed == 0)
        {
            SPI_finish();
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        node_count = (int32) SPI_processed;

        /* Store in multi_call context */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (DegreeHistState *) palloc(sizeof(DegreeHistState));
        state->node_count = node_count;
        state->node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        state->in_degrees = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        state->out_degrees = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        state->total_degrees = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

        for (i = 0; i < node_count; i++)
        {
            bool isnull;
            state->node_ids[i] = DatumGetInt64(SPI_getbinval(
                SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 1, &isnull));
            state->in_degrees[i] = DatumGetInt32(SPI_getbinval(
                SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 2, &isnull));
            state->out_degrees[i] = DatumGetInt32(SPI_getbinval(
                SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 3, &isnull));
            state->total_degrees[i] = DatumGetInt32(SPI_getbinval(
                SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 4, &isnull));
        }

        SPI_finish();

        /* SPI_finish() puts back the memory context that was current at
         * SPI_connect(), which lasts one call.  The row descriptor has to
         * outlive it, and the context saved above was SPI's own, now
         * deleted, so the switch back at the end must not return to it. */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        tupdesc = CreateTemplateTupleDesc(4);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "in_degree", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 3, "out_degree", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 4, "total_degree", INT4OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = node_count;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        DegreeHistState *state = (DegreeHistState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->node_ids[idx]);
        values[1] = Int32GetDatum(state->in_degrees[idx]);
        values[2] = Int32GetDatum(state->out_degrees[idx]);
        values[3] = Int32GetDatum(state->total_degrees[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
