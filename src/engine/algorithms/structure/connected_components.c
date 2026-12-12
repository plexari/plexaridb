/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Connected Components
 * =====================
 * Find all connected components and assign component IDs to nodes.
 *
 * Uses Union-Find (Disjoint Set Union) for efficient component detection.
 * Provides both undirected components and weakly connected components
 * for directed graphs.
 *
 * Complexity: O(V + E * alpha(V)) where alpha is inverse Ackermann
 *
 * Use Cases:
 * - Identifying disconnected subnetworks
 * - Finding isolated clusters
 * - Pre-processing for algorithms requiring connected graphs
 * - Network segmentation analysis
 *
 * References:
 * - Tarjan (1975): "Efficiency of a Good But Not Linear Set Union Algorithm"
 * - Hopcroft & Ullman (1973): "Set Merging Algorithms"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include <string.h>
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */

PG_FUNCTION_INFO_V1(pdb_connected_components);
PG_FUNCTION_INFO_V1(pdb_component_count);
PG_FUNCTION_INFO_V1(pdb_component_sizes);

/* Weakly connected components (WCC) kept current in a table */
PG_FUNCTION_INFO_V1(pdb_wcc_init);
PG_FUNCTION_INFO_V1(pdb_wcc_add_node);
PG_FUNCTION_INFO_V1(pdb_wcc_add_edge);
PG_FUNCTION_INFO_V1(pdb_wcc_lookup);

typedef struct CCState {
    int64 *node_ids;
    int64 *component_ids;
    int32 count;
} CCState;

typedef struct CSSEntry {
    int64 comp_id;
    int32 size;
} CSSEntry;

typedef struct CSSState {
    CSSEntry *entries;
    int32 count;
} CSSState;

/* Union-Find with path halving and union by rank */
static int32
uf_find(int32 *parent, int32 x)
{
    while (parent[x] != x) {
        parent[x] = parent[parent[x]]; /* path halving */
        x = parent[x];
    }
    return x;
}

static void
uf_union(int32 *parent, int32 *rank, int32 a, int32 b)
{
    int32 ra = uf_find(parent, a);
    int32 rb = uf_find(parent, b);

    if (ra == rb) return;

    if (rank[ra] < rank[rb]) {
        parent[ra] = rb;
    } else if (rank[ra] > rank[rb]) {
        parent[rb] = ra;
    } else {
        parent[rb] = ra;
        rank[ra]++;
    }
}

/* id's position in the ascending ids, or -1. */
static int32
cc_index_of(const int64 *ids, int32 n, int64 id)
{
    int32 lo = 0, hi = n - 1;

    while (lo <= hi) {
        int32 mid = lo + (hi - lo) / 2;

        if (ids[mid] == id)
            return mid;
        if (ids[mid] < id)
            lo = mid + 1;
        else
            hi = mid - 1;
    }
    return -1;
}

/*
 * The SQL path, for a caller row security restricts where the store cannot
 * answer it, and for a store that does not answer the caller's snapshot: the rows the caller may read, unioned
 * as they are read.  The node ids come back ascending, so the first node of a
 * component in that order is its smallest.
 */
static void
cc_compute_sql(MemoryContext result_ctx, int64 **node_ids_out, int64 **comp_ids_out,
               int32 *node_count_out, int32 *comp_count_out)
{
    int64 *node_ids, *comp_ids, *root_min;
    int32 *parent, *rank_arr;
    int32 node_count, i, comp_count = 0;
    uint64 e, edge_count;
    int ret;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
        int _gid = get_current_graph_id();
        StringInfoData _nq;

        initStringInfo(&_nq);
        appendStringInfoString(&_nq, "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&_nq, "n", PDB_SCOPE_NODE, _gid);
        appendStringInfoString(&_nq, "ORDER BY n.node_id");
        ret = SPI_execute(_nq.data, true, 0);
        pfree(_nq.data);
    }
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = (int32) SPI_processed;
    if (node_count == 0) {
        SPI_finish();
        return;
    }

    node_ids = (int64 *) MemoryContextAllocExtended(result_ctx, node_count * sizeof(int64),
                                                    MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;

        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                  SPI_tuptable->tupdesc, 1, &isnull));
    }
    SPI_freetuptable(SPI_tuptable);

    parent = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    rank_arr = (int32 *) palloc_extended(node_count * sizeof(int32),
                                         MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (i = 0; i < node_count; i++)
        parent[i] = i;

    {
        int _gid = get_current_graph_id();
        StringInfoData _eq;

        initStringInfo(&_eq);
        appendStringInfoString(&_eq, "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&_eq, "e", PDB_SCOPE_EDGE, _gid);
        ret = SPI_execute(_eq.data, true, 0);
        pfree(_eq.data);
    }
    edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
    for (e = 0; e < edge_count; e++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[e];
        int32 from_idx = cc_index_of(node_ids, node_count,
                                     DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc,
                                                                 1, &isnull)));
        int32 to_idx = cc_index_of(node_ids, node_count,
                                   DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc,
                                                               2, &isnull)));

        CHECK_FOR_INTERRUPTS();
        if (from_idx >= 0 && to_idx >= 0)
            uf_union(parent, rank_arr, from_idx, to_idx);
    }

    comp_ids = (int64 *) MemoryContextAllocExtended(result_ctx, node_count * sizeof(int64),
                                                    MCXT_ALLOC_HUGE);
    root_min = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++)
        root_min[i] = PG_INT64_MAX;
    for (i = 0; i < node_count; i++) {
        int32 root = uf_find(parent, i);

        CHECK_FOR_INTERRUPTS();
        if (root_min[root] == PG_INT64_MAX) {
            root_min[root] = node_ids[i];
            comp_count++;
        }
        comp_ids[i] = root_min[root];
    }

    pfree(root_min);
    pfree(parent);
    pfree(rank_arr);
    SPI_finish();

    *node_ids_out = node_ids;
    *comp_ids_out = comp_ids;
    *node_count_out = node_count;
    *comp_count_out = comp_count;
}

/* One restricted call's components, computed under the masks in the gate's
 * memory context and copied out to the caller's. */
typedef struct CCMasked
{
    MemoryContext result_ctx;
    int64      *node_ids;
    int64      *comp_ids;
    int32       node_count;
    int32       comp_count;
} CCMasked;

static bool
cc_masked_run(GsMasks *m, void *arg)
{
    CCMasked   *cm = arg;

    return graph_store_components_compute(NULL, m, &cm->node_ids, &cm->comp_ids,
                                          &cm->node_count, &cm->comp_count);
}

static void
cc_masked_emit(void *arg)
{
    CCMasked   *cm = arg;
    size_t      len = (size_t) Max(cm->node_count, 1) * sizeof(int64);
    int64      *ids = MemoryContextAllocExtended(cm->result_ctx, len, MCXT_ALLOC_HUGE);
    int64      *comps = MemoryContextAllocExtended(cm->result_ctx, len, MCXT_ALLOC_HUGE);

    if (cm->node_count > 0)
    {
        memcpy(ids, cm->node_ids, (size_t) cm->node_count * sizeof(int64));
        memcpy(comps, cm->comp_ids, (size_t) cm->node_count * sizeof(int64));
    }
    cm->node_ids = ids;
    cm->comp_ids = comps;
}

/*
 * Every node with its component's id, the smallest node id in the component.
 * The store answers when it holds the caller's snapshot, in a fresh session
 * too.  For a caller row security restricts it answers over the nodes and
 * relationships the caller's policies admit (algo_under_row_security), the
 * nodes its SQL form lists (pdb_nodes) and the relationships it joins
 * (pdb_edges); where it cannot, the SQL path answers.  Allocated in the
 * caller's context.
 */
static void
cc_compute(int64 **node_ids, int64 **comp_ids, int32 *node_count, int32 *comp_count)
{
    /* every relation the SQL path reads (cc_compute_sql) */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    const GsSnapshotGraph *sg = NULL;
    CCMasked    cm;

    *node_ids = NULL;
    *comp_ids = NULL;
    *node_count = 0;
    *comp_count = 0;
    if (!pdb_row_security_restricts() && graph_store_ensure_loaded() &&
        (graph_store_answers_snapshot() || (sg = graph_store_snapshot_graph()) != NULL) &&
        graph_store_components_compute(sg, GS_MASKS_NONE, node_ids, comp_ids,
                                       node_count, comp_count))
        return;
    memset(&cm, 0, sizeof(cm));
    cm.result_ctx = CurrentMemoryContext;
    if (algo_under_row_security("connected_components", reads, lengthof(reads),
                                cc_masked_run, cc_masked_emit, &cm))
    {
        if (cm.node_count > 0)
        {
            *node_ids = cm.node_ids;
            *comp_ids = cm.comp_ids;
        }
        *node_count = cm.node_count;
        *comp_count = cm.comp_count;
        return;
    }
    cc_compute_sql(CurrentMemoryContext, node_ids, comp_ids, node_count, comp_count);
}

/*
 * pdb_connected_components
 *
 * Assign a component ID to each node. Component IDs are the smallest
 * node_id in each component.
 *
 * Returns:
 *   SET OF (node_id BIGINT, component_id BIGINT)
 */
Datum
pdb_connected_components(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        CCState *state;
        int32 comp_count;

        funcctx = SRF_FIRSTCALL_INIT();
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (CCState *) palloc(sizeof(CCState));
        cc_compute(&state->node_ids, &state->component_ids, &state->count, &comp_count);

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "component_id", INT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = state;
        funcctx->max_calls = state->count;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        CCState *state = (CCState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->node_ids[idx]);
        values[1] = Int64GetDatum(state->component_ids[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_component_count
 *
 * Return the number of connected components.
 *
 * Returns:
 *   INTEGER - number of connected components.
 */
Datum
pdb_component_count(PG_FUNCTION_ARGS)
{
    int64 *node_ids, *comp_ids;
    int32 node_count, comp_count;

    cc_compute(&node_ids, &comp_ids, &node_count, &comp_count);
    if (node_ids != NULL)
        pfree(node_ids);
    if (comp_ids != NULL)
        pfree(comp_ids);
    PG_RETURN_INT32(comp_count);
}

static int
cc_cmp_int64(const void *a, const void *b)
{
    int64 x = *(const int64 *) a, y = *(const int64 *) b;

    return (x > y) - (x < y);
}

/* Largest first; equal sizes by component id. */
static int
cc_cmp_size(const void *a, const void *b)
{
    const CSSEntry *x = (const CSSEntry *) a, *y = (const CSSEntry *) b;

    if (x->size != y->size)
        return x->size < y->size ? 1 : -1;
    return (x->comp_id > y->comp_id) - (x->comp_id < y->comp_id);
}

/*
 * pdb_component_sizes
 *
 * Return the size of each connected component.
 *
 * Returns:
 *   SET OF (component_id BIGINT, size INTEGER)
 *   Ordered by size descending.
 */
Datum
pdb_component_sizes(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        CSSState *state;
        int64 *node_ids, *comp_ids;
        int32 node_count, comp_count, i, w = 0;

        funcctx = SRF_FIRSTCALL_INIT();
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        cc_compute(&node_ids, &comp_ids, &node_count, &comp_count);

        state = (CSSState *) palloc(sizeof(CSSState));
        state->entries = (CSSEntry *) palloc_extended(Max(comp_count, 1) * sizeof(CSSEntry),
                                                      MCXT_ALLOC_HUGE);
        /* A component's nodes sit together once the ids are sorted. */
        if (comp_ids != NULL)
            qsort(comp_ids, node_count, sizeof(int64), cc_cmp_int64);
        for (i = 0; i < node_count; i++) {
            if (i == 0 || comp_ids[i] != comp_ids[i - 1]) {
                state->entries[w].comp_id = comp_ids[i];
                state->entries[w].size = 0;
                w++;
            }
            state->entries[w - 1].size++;
        }
        state->count = w;
        qsort(state->entries, w, sizeof(CSSEntry), cc_cmp_size);
        if (node_ids != NULL)
            pfree(node_ids);
        if (comp_ids != NULL)
            pfree(comp_ids);

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "component_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "size", INT4OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = state;
        funcctx->max_calls = state->count;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        CSSState *state = (CSSState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->entries[idx].comp_id);
        values[1] = Int32GetDatum(state->entries[idx].size);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/* ============================================================================
 * Incremental WCC
 *
 * Maintains a persistent pdb_wcc_state table so that new vertices/edges
 * can be added without recomputing the full algorithm.
 *
 * pdb_wcc_init()             — Full recompute, populates pdb_wcc_state
 * pdb_wcc_add_node(node_id)  — Add node as its own component
 * pdb_wcc_add_edge(from, to) — Merge the two ends' components if they differ
 * pdb_wcc_lookup(node_id)    — Return component_id for a node
 * pdb_wcc_state()            — the whole table; a SQL function over it
 *                              (sql/extension/003_graph_algorithms.sql)
 * ============================================================================ */

/*
 * pdb_wcc_init
 *
 * (Re)initialize the WCC state table from scratch by running the full
 * Union-Find algorithm. Creates pdb_wcc_state if it doesn't exist.
 *
 * Returns: number of nodes processed
 */
Datum
pdb_wcc_init(PG_FUNCTION_ARGS)
{
    int ret;
    int32 node_count = 0;
    bool need_to_finish = false;
    int spi_result;

    spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed: %d", spi_result);

    /* Create or truncate state table */
    ret = SPI_execute(
        "CREATE TABLE IF NOT EXISTS pdb_wcc_state ("
        "  node_id bigint PRIMARY KEY,"
        "  component_id bigint NOT NULL"
        ")", false, 0);
    if (ret < 0)
        elog(ERROR, "Failed to create pdb_wcc_state table");

    SPI_execute("TRUNCATE pdb_wcc_state", false, 0);

    /* Populate from full WCC computation */
    ret = SPI_execute(
        "INSERT INTO pdb_wcc_state (node_id, component_id) "
        "SELECT node_id, component_id FROM pdb_connected_components()",
        false, 0);

    node_count = (ret == SPI_OK_INSERT) ? (int32) SPI_processed : 0;

    /* Create index on component_id for fast merge operations */
    SPI_execute(
        "CREATE INDEX IF NOT EXISTS idx_pdb_wcc_state_comp "
        "ON pdb_wcc_state (component_id)", false, 0);

    if (need_to_finish) SPI_finish();
    PG_RETURN_INT32(node_count);
}

/*
 * pdb_wcc_add_node
 *
 * Add a new node to the WCC state. The node starts in its own component
 * (component_id = node_id). If the node already exists, this is a no-op.
 *
 * Parameters:
 *   node_id: BIGINT
 *
 * Returns: component_id assigned
 */
Datum
pdb_wcc_add_node(PG_FUNCTION_ARGS)
{
    int64 node_id = PG_GETARG_INT64(0);
    StringInfoData sql;
    int ret;
    bool need_to_finish = false;
    int spi_result;

    spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed: %d", spi_result);

    /* Insert if not exists */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "INSERT INTO pdb_wcc_state (node_id, component_id) "
        "VALUES (" INT64_FORMAT ", " INT64_FORMAT ") "
        "ON CONFLICT (node_id) DO NOTHING",
        node_id, node_id);
    SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    /* Return current component_id (read_only=false to see prior INSERT) */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT component_id FROM pdb_wcc_state WHERE node_id = " INT64_FORMAT,
        node_id);
    ret = SPI_execute(sql.data, false, 1);
    pfree(sql.data);

    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        bool isnull;
        int64 comp_id = DatumGetInt64(
            SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
        if (need_to_finish) SPI_finish();
        PG_RETURN_INT64(comp_id);
    }

    if (need_to_finish) SPI_finish();
    PG_RETURN_INT64(node_id);
}

/*
 * pdb_wcc_add_edge
 *
 * Register a new edge and merge components if the two endpoints are in
 * different components. Uses the "smaller merges into larger" heuristic:
 * the smaller component's nodes are updated to the larger component's ID.
 *
 * Parameters:
 *   from_node: BIGINT
 *   to_node: BIGINT
 *
 * Returns: the resulting component_id (the larger component)
 */
Datum
pdb_wcc_add_edge(PG_FUNCTION_ARGS)
{
    int64 from_node = PG_GETARG_INT64(0);
    int64 to_node = PG_GETARG_INT64(1);
    StringInfoData sql;
    int ret;
    int64 from_comp = -1, to_comp = -1;
    int32 from_size = 0, to_size = 0;
    int64 keep_comp, merge_comp;
    bool need_to_finish = false;
    int spi_result;

    spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed: %d", spi_result);

    /* Ensure both nodes exist in state table */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "INSERT INTO pdb_wcc_state (node_id, component_id) "
        "VALUES (" INT64_FORMAT ", " INT64_FORMAT ") ON CONFLICT (node_id) DO NOTHING",
        from_node, from_node);
    SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    initStringInfo(&sql);
    appendStringInfo(&sql,
        "INSERT INTO pdb_wcc_state (node_id, component_id) "
        "VALUES (" INT64_FORMAT ", " INT64_FORMAT ") ON CONFLICT (node_id) DO NOTHING",
        to_node, to_node);
    SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    /* Get component IDs (read_only=false to see prior INSERTs) */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT component_id FROM pdb_wcc_state WHERE node_id = " INT64_FORMAT,
        from_node);
    ret = SPI_execute(sql.data, false, 1);
    pfree(sql.data);
    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        bool isnull;
        from_comp = DatumGetInt64(
            SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
    }

    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT component_id FROM pdb_wcc_state WHERE node_id = " INT64_FORMAT,
        to_node);
    ret = SPI_execute(sql.data, false, 1);
    pfree(sql.data);
    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        bool isnull;
        to_comp = DatumGetInt64(
            SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
    }

    /* Already in same component? */
    if (from_comp == to_comp)
    {
        if (need_to_finish) SPI_finish();
        PG_RETURN_INT64(from_comp);
    }

    /* Get component sizes to decide which merges into which */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT count(*)::integer FROM pdb_wcc_state WHERE component_id = " INT64_FORMAT,
        from_comp);
    ret = SPI_execute(sql.data, false, 1);
    pfree(sql.data);
    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        bool isnull;
        from_size = DatumGetInt32(
            SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
    }

    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT count(*)::integer FROM pdb_wcc_state WHERE component_id = " INT64_FORMAT,
        to_comp);
    ret = SPI_execute(sql.data, false, 1);
    pfree(sql.data);
    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        bool isnull;
        to_size = DatumGetInt32(
            SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
    }

    /* Merge smaller into larger (use smaller component_id on tie) */
    if (from_size > to_size || (from_size == to_size && from_comp < to_comp))
    {
        keep_comp = from_comp;
        merge_comp = to_comp;
    }
    else
    {
        keep_comp = to_comp;
        merge_comp = from_comp;
    }

    /* Update all nodes in the smaller component */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "UPDATE pdb_wcc_state SET component_id = " INT64_FORMAT " WHERE component_id = " INT64_FORMAT,
        keep_comp, merge_comp);
    SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    if (need_to_finish) SPI_finish();
    PG_RETURN_INT64(keep_comp);
}

/*
 * pdb_wcc_lookup
 *
 * Look up the current component_id for a node.
 *
 * Parameters:
 *   node_id: BIGINT
 *
 * Returns: component_id (or NULL if node not in state table)
 */
Datum
pdb_wcc_lookup(PG_FUNCTION_ARGS)
{
    int64 node_id = PG_GETARG_INT64(0);
    StringInfoData sql;
    int ret;
    bool need_to_finish = false;
    int spi_result;

    spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed: %d", spi_result);

    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT component_id FROM pdb_wcc_state WHERE node_id = " INT64_FORMAT,
        node_id);
    ret = SPI_execute(sql.data, true, 1);
    pfree(sql.data);

    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        bool isnull;
        int64 comp_id = DatumGetInt64(
            SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
        if (need_to_finish) SPI_finish();
        PG_RETURN_INT64(comp_id);
    }

    if (need_to_finish) SPI_finish();
    PG_RETURN_NULL();
}
