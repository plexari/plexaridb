/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Vertex Connectivity
 * ===================
 * Compute vertex connectivity and minimum vertex separators.
 *
 * Vertex connectivity kappa(G) is the minimum number of vertices
 * whose removal disconnects the graph. By Menger's theorem,
 * this equals the maximum number of internally vertex-disjoint paths.
 *
 * Provides:
 * - Vertex connectivity: kappa(G) exactly, by Even's algorithm (a maximum
 *   flow per non-adjacent pair on the vertex-split graph, see below)
 * - Vertex separators: the articulation points (single-vertex separators)
 *
 * Use Cases:
 * - Network reliability analysis
 * - Critical node identification
 * - Redundancy assessment
 *
 * References:
 * - Menger (1927): "Zur allgemeinen Kurventheorie"
 * - Even & Tarjan (1975): "Network Flow and Testing Graph Connectivity"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "lib/stringinfo.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_vertex_connectivity);
PG_FUNCTION_INFO_V1(pdb_min_vertex_separator);

/*
 * The vertex-split flow network for local connectivity.  Each vertex v
 * becomes v_in (2v) and v_out (2v + 1) joined by an arc of capacity 1, so
 * a unit of flow passes through v at most once; each undirected edge u-v
 * becomes the arcs u_out -> v_in and v_out -> u_in of unbounded capacity.
 * Arcs are stored in pairs, an arc at index a and its residual reverse at
 * a ^ 1, and listed per network node in arc_start/arc_list.
 */
typedef struct SplitNetwork {
    int     node_count;     /* 2 * graph nodes */
    int     arc_count;
    int    *arc_to;
    int    *arc_base;       /* capacity before any flow */
    int    *arc_cap;        /* residual capacity */
    int    *arc_start;      /* node_count + 1 offsets into arc_list */
    int    *arc_list;
    int    *parent_arc;     /* breadth-first search scratch */
    int    *queue;
} SplitNetwork;

#define SPLIT_UNBOUNDED (1 << 29)

static void
split_add_arc(SplitNetwork *net, int from, int to, int cap, int *tail)
{
    int a = net->arc_count;

    net->arc_to[a] = to;
    net->arc_base[a] = cap;
    net->arc_to[a + 1] = from;
    net->arc_base[a + 1] = 0;
    tail[a] = from;
    tail[a + 1] = to;
    net->arc_count += 2;
}

static SplitNetwork *
split_network_build(const bool *adj, int n, int edge_count)
{
    SplitNetwork *net = palloc0(sizeof(SplitNetwork));
    Size max_arcs = 2 * ((Size) n + 2 * (Size) edge_count);
    int *tail = palloc_extended(max_arcs * sizeof(int), MCXT_ALLOC_HUGE);
    int *fill;
    int u, v, a;

    net->node_count = 2 * n;
    net->arc_to = palloc_extended(max_arcs * sizeof(int), MCXT_ALLOC_HUGE);
    net->arc_base = palloc_extended(max_arcs * sizeof(int), MCXT_ALLOC_HUGE);
    net->arc_cap = palloc_extended(max_arcs * sizeof(int), MCXT_ALLOC_HUGE);
    net->arc_list = palloc_extended(max_arcs * sizeof(int), MCXT_ALLOC_HUGE);
    net->arc_start = palloc_extended((2 * (Size) n + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    net->parent_arc = palloc_extended(2 * (Size) n * sizeof(int), MCXT_ALLOC_HUGE);
    net->queue = palloc_extended(2 * (Size) n * sizeof(int), MCXT_ALLOC_HUGE);

    for (v = 0; v < n; v++)
        split_add_arc(net, 2 * v, 2 * v + 1, 1, tail);
    for (u = 0; u < n; u++) {
        CHECK_FOR_INTERRUPTS();
        for (v = u + 1; v < n; v++) {
            if (!adj[(Size) u * n + v])
                continue;
            split_add_arc(net, 2 * u + 1, 2 * v, SPLIT_UNBOUNDED, tail);
            split_add_arc(net, 2 * v + 1, 2 * u, SPLIT_UNBOUNDED, tail);
        }
    }

    /* Group the arcs by tail node. */
    for (a = 0; a < net->arc_count; a++)
        net->arc_start[tail[a] + 1]++;
    for (v = 0; v < 2 * n; v++)
        net->arc_start[v + 1] += net->arc_start[v];
    fill = palloc_extended(2 * (Size) n * sizeof(int), MCXT_ALLOC_HUGE);
    memcpy(fill, net->arc_start, 2 * (Size) n * sizeof(int));
    for (a = 0; a < net->arc_count; a++)
        net->arc_list[fill[tail[a]]++] = a;
    pfree(fill);
    pfree(tail);
    return net;
}

/*
 * The number of internally vertex-disjoint paths between the
 * non-adjacent vertices s and t, counted up to limit: the search stops
 * once it reaches limit, since the caller only needs to know whether the
 * pair beats its current minimum.
 */
static int
split_local_connectivity(SplitNetwork *net, int s, int t, int limit)
{
    int source = 2 * s + 1;
    int sink = 2 * t;
    int flow = 0;

    memcpy(net->arc_cap, net->arc_base, net->arc_count * sizeof(int));

    while (flow < limit) {
        int qh = 0, qt = 0, v, push;

        CHECK_FOR_INTERRUPTS();
        for (v = 0; v < net->node_count; v++)
            net->parent_arc[v] = -1;
        net->queue[qt++] = source;
        net->parent_arc[source] = -2;
        while (qh < qt && net->parent_arc[sink] == -1) {
            int u = net->queue[qh++];
            int i;

            CHECK_FOR_INTERRUPTS();
            for (i = net->arc_start[u]; i < net->arc_start[u + 1]; i++) {
                int a = net->arc_list[i];
                int w = net->arc_to[a];

                if (net->arc_cap[a] > 0 && net->parent_arc[w] == -1) {
                    net->parent_arc[w] = a;
                    net->queue[qt++] = w;
                }
            }
        }
        if (net->parent_arc[sink] == -1)
            break;

        /* Push the smallest residual capacity along the path found. */
        push = SPLIT_UNBOUNDED;
        for (v = sink; v != source; v = net->arc_to[net->parent_arc[v] ^ 1])
            push = Min(push, net->arc_cap[net->parent_arc[v]]);
        for (v = sink; v != source; v = net->arc_to[net->parent_arc[v] ^ 1]) {
            net->arc_cap[net->parent_arc[v]] -= push;
            net->arc_cap[net->parent_arc[v] ^ 1] += push;
        }
        flow += push;
    }
    return Min(flow, limit);
}

/*
 * pdb_vertex_connectivity
 *
 * Compute the vertex connectivity of the graph exactly.  A complete graph
 * on n nodes has kappa n - 1 and a disconnected one 0.  Otherwise kappa is
 * the least local connectivity over non-adjacent pairs, and Even's
 * algorithm needs only the pairs whose first vertex is among the first
 * kappa + 1: some vertex among any kappa + 1 lies outside a minimum
 * separator and is cut off from a vertex on the separator's other side.
 * The minimum degree bounds kappa from above and starts the search.
 *
 * Returns (vertex_connectivity, min_degree, num_nodes, is_complete).
 */
Datum
pdb_vertex_connectivity(PG_FUNCTION_ARGS)
{
    TupleDesc tupdesc;
    Datum values[4];
    bool nulls[4] = {false, false, false, false};
    HeapTuple tuple;
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;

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
    if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "vertex_conn: failed to load nodes");
    pfree(q.data);

    int n = SPI_processed;
    int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_vertex_connectivity");
    int *deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT e.from_node, e.to_node FROM pdb_edges e ");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
    if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "vertex_conn: failed to load edges");
    pfree(q.data);

    int num_edges = SPI_processed;
    for (i = 0; i < num_edges; i++) {
        bool isnull;
        int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                SPI_tuptable->tupdesc, 1, &isnull));
        int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                SPI_tuptable->tupdesc, 2, &isnull));
        int fi = -1, ti = -1;
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < n; j++) {
            if (node_ids[j] == fn) fi = j;
            if (node_ids[j] == tn) ti = j;
            if (fi >= 0 && ti >= 0) break;
        }
        /* A self-loop joins a node to itself and adds no connectivity. */
        if (fi >= 0 && ti >= 0 && fi != ti && !adj[fi * n + ti]) {
            adj[fi * n + ti] = true;
            adj[ti * n + fi] = true;
            deg[fi]++;
            deg[ti]++;
        }
    }

    SPI_finish();

    (void)node_ids;

    int min_deg = n;
    for (i = 0; i < n; i++) {
        if (deg[i] < min_deg) min_deg = deg[i];
    }

    /* Check if complete graph */
    bool is_complete = true;
    for (i = 0; i < n && is_complete; i++) {
        if (deg[i] != n - 1) is_complete = false;
    }

    int kappa;

    if (n <= 1) {
        kappa = 0;
    } else if (is_complete) {
        kappa = n - 1;
    } else {
        /* Check if already disconnected */
        bool *visited = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int qh = 0, qt = 0;
        visited[0] = true;
        queue[qt++] = 0;
        while (qh < qt) {
            int v = queue[qh++];
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (!visited[j] && adj[v * n + j]) {
                    visited[j] = true;
                    queue[qt++] = j;
                }
            }
        }

        bool connected = true;
        for (i = 0; i < n; i++) {
            if (!visited[i]) { connected = false; break; }
        }

        if (!connected) {
            kappa = 0;
        } else {
            /* Even's algorithm; see the function header. */
            int edge_count = 0;
            SplitNetwork *net;

            for (i = 0; i < n; i++)
                edge_count += deg[i];
            edge_count /= 2;
            net = split_network_build(adj, n, edge_count);

            kappa = min_deg;
            for (i = 0; i <= kappa && i < n; i++) {
                for (j = i + 1; j < n; j++) {
                    if (adj[i * n + j])
                        continue;
                    kappa = Min(kappa, split_local_connectivity(net, i, j, kappa));
                }
            }
        }
    }

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = Int32GetDatum(kappa);
    values[1] = Int32GetDatum(min_deg);
    values[2] = Int32GetDatum(n);
    values[3] = BoolGetDatum(is_complete);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}

/*
 * pdb_min_vertex_separator
 *
 * List the single-vertex separators: every articulation point, found by
 * removing each vertex in turn and counting the components left.  A graph
 * with no articulation point returns no rows, even when a separator of two
 * or more vertices exists.
 *
 * Returns (node_id, separator_order, component_after_removal).
 */
Datum
pdb_min_vertex_separator(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  sep_order;
        int32  components_after;
    } MVSEntry;

    typedef struct {
        MVSEntry *entries;
        int count;
        int call_idx;
    } MVSState;

    MVSState *mvsstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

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
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "min_sep: failed to load nodes");
        pfree(q.data);

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_min_vertex_separator");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "min_sep: failed to load edges");
        pfree(q.data);

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            bool isnull;
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            int fi = -1, ti = -1;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            if (fi >= 0 && ti >= 0 && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
            }
        }

        SPI_finish();

        /* The articulation points are the separators listed. */
        bool *visited = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        MVSEntry *results = palloc_extended(n * sizeof(MVSEntry), MCXT_ALLOC_HUGE);
        int result_count = 0;

        /* Try single vertex removals */
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            memset(visited, 0, n * sizeof(bool));
            visited[i] = true; /* remove vertex i */

            int components = 0;
            for (j = 0; j < n; j++) {
                if (visited[j]) continue;
                components++;
                int qh = 0, qt = 0;
                visited[j] = true;
                queue[qt++] = j;
                while (qh < qt) {
                    int v = queue[qh++];
                    CHECK_FOR_INTERRUPTS();
                    for (int k = 0; k < n; k++) {
                        if (!visited[k] && adj[v * n + k]) {
                            visited[k] = true;
                            queue[qt++] = k;
                        }
                    }
                }
            }

            if (components > 1) {
                results[result_count].node_id = node_ids[i];
                results[result_count].sep_order = result_count + 1;
                results[result_count].components_after = components;
                result_count++;
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        mvsstate = palloc(sizeof(MVSState));
        mvsstate->entries = palloc_extended(result_count * sizeof(MVSEntry), MCXT_ALLOC_HUGE);
        mvsstate->count = result_count;
        mvsstate->call_idx = 0;
        if (result_count > 0)
            memcpy(mvsstate->entries, results, result_count * sizeof(MVSEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = mvsstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    mvsstate = (MVSState *) funcctx->user_fctx;

    if (mvsstate->call_idx < mvsstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = mvsstate->call_idx++;

        values[0] = Int64GetDatum(mvsstate->entries[idx].node_id);
        values[1] = Int32GetDatum(mvsstate->entries[idx].sep_order);
        values[2] = Int32GetDatum(mvsstate->entries[idx].components_after);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
