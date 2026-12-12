/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Tree Recognition and Analysis
 * ==============================
 * Recognize and analyze tree structures in graphs.
 *
 * A tree is a connected acyclic graph. Trees have exactly V-1 edges
 * and a unique path between every pair of vertices.
 *
 * Provides:
 * - Tree test: determine if graph is a tree or forest
 * - Tree properties: center, diameter, height from root
 *
 * Use Cases:
 * - Hierarchical data validation
 * - Phylogenetic tree analysis
 * - Decision tree structure verification
 * - Network topology classification
 *
 * References:
 * - Jordan (1869): "Sur les assemblages de lignes" (tree centers)
 * - Cayley (1889): Cayley's formula for labeled trees
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "lib/stringinfo.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */
#include <string.h>

PG_FUNCTION_INFO_V1(pdb_is_tree);
PG_FUNCTION_INFO_V1(pdb_tree_properties);

/*
 * pdb_is_tree
 *
 * Test whether the graph is a tree (connected + acyclic)
 * or a forest (acyclic but possibly disconnected).
 *
 * A graph with V vertices is a tree iff:
 * - It has exactly V-1 edges
 * - It is connected
 *
 * Returns (is_tree, is_forest, num_nodes, num_edges, num_components, num_trees_in_forest).
 */
Datum
pdb_is_tree(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    TupleDesc tupdesc;
    Datum values[6];
    bool nulls[6] = {false, false, false, false, false, false};
    HeapTuple tuple;
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;
    int n = 0;
    int64 *node_ids = NULL;
    bool *adj = NULL;
    int edge_count = 0;
    bool used_csr = false;

    /* Read from the store when graphview_default() says it answers
     * the caller's snapshot; otherwise read through SQL. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("is_tree", reads, lengthof(reads));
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

            n = all_n;
            node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
            memcpy(node_ids, all_nodes, n * sizeof(int64));
            pfree(all_nodes);
            adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_is_tree");

            memset(&hash_ctl, 0, sizeof(hash_ctl));
            hash_ctl.keysize = sizeof(int64);
            hash_ctl.entrysize = 2 * sizeof(int64);
            hash_ctl.hcxt = CurrentMemoryContext;
            id_to_index = hash_create("tree_id_to_index", n, &hash_ctl,
                                      HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            for (i = 0; i < n; i++)
            {
                int64 *ent = (int64 *) hash_search(id_to_index, &node_ids[i],
                                                   HASH_ENTER, &found);
                if (!found) ent[1] = i;
            }

            for (i = 0; i < n; i++)
            {
                int32 nc = 0;
                int64 *nb = graphview_get_neighbors(gv, node_ids[i], &nc);
                int kk;
                CHECK_FOR_INTERRUPTS();
                if (!nb) continue;
                for (kk = 0; kk < nc; kk++)
                {
                    int64 *ent = (int64 *) hash_search(id_to_index, &nb[kk],
                                                       HASH_FIND, NULL);
                    if (ent)
                    {
                        int idx = ent[1];
                        if (!adj[i * n + idx])
                        {
                            adj[i * n + idx] = true;
                            adj[idx * n + i] = true;
                            edge_count++;
                        }
                    }
                }
            }

            hash_destroy(id_to_index);
            used_csr = true;
        }
        else if (all_nodes)
        {
            pfree(all_nodes);
        }
    }
    }  /* end GraphView gv scope */

    if (!used_csr) {
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
        int _gid = get_current_graph_id();
        StringInfoData _nq;
        initStringInfo(&_nq);
        appendStringInfoString(&_nq,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&_nq, "n", PDB_SCOPE_NODE, _gid);
        appendStringInfoString(&_nq,
            "ORDER BY n.node_id");
        int _ret = SPI_execute(_nq.data, true, 0);
        pfree(_nq.data);
        if (_ret != SPI_OK_SELECT)
            elog(ERROR, "is_tree: failed to load nodes");
    }

    n = SPI_processed;
    node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_is_tree");

    {
        int _gid = get_current_graph_id();
        StringInfoData _eq;
        initStringInfo(&_eq);
        appendStringInfoString(&_eq,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&_eq, "e", PDB_SCOPE_EDGE, _gid);
        int _ret = SPI_execute(_eq.data, true, 0);
        pfree(_eq.data);
        if (_ret != SPI_OK_SELECT)
            elog(ERROR, "is_tree: failed to load edges");
    }

    int num_edges = SPI_processed;
    for (i = 0; i < num_edges; i++) {
        bool isnull;
        CHECK_FOR_INTERRUPTS();
        int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                SPI_tuptable->tupdesc, 1, &isnull));
        int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                SPI_tuptable->tupdesc, 2, &isnull));
        int fi = -1, ti = -1;
        for (j = 0; j < n; j++) {
            if (node_ids[j] == fn) fi = j;
            if (node_ids[j] == tn) ti = j;
            if (fi >= 0 && ti >= 0) break;
        }
        if (fi >= 0 && ti >= 0 && !adj[fi * n + ti]) {
            adj[fi * n + ti] = true;
            adj[ti * n + fi] = true;
            edge_count++;
        }
    }

    SPI_finish();
    } /* end !used_csr */

    (void)node_ids;

    /* Count connected components and sizes */
    bool *visited = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    int num_components = 0;
    int *comp_sizes = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    int *comp_edges = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

    for (i = 0; i < n; i++) {
        if (visited[i]) continue;
        int qh = 0, qt = 0;
        int comp_size = 0;
        int comp_edge_count = 0;

        queue[qt++] = i;
        visited[i] = true;

        while (qh < qt) {
            int v = queue[qh++];
            comp_size++;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (adj[v * n + j]) {
                    if (v < j) comp_edge_count++; /* count each edge once */
                    if (!visited[j]) {
                        visited[j] = true;
                        queue[qt++] = j;
                    }
                }
            }
        }

        comp_sizes[num_components] = comp_size;
        comp_edges[num_components] = comp_edge_count;
        num_components++;
    }

    /* A tree: connected + V-1 edges */
    bool is_tree = (num_components == 1 && edge_count == n - 1);

    /* A forest: each component is a tree (component_edges = component_size - 1) */
    bool is_forest = true;
    int num_trees = 0;
    for (i = 0; i < num_components; i++) {
        if (comp_edges[i] == comp_sizes[i] - 1) {
            num_trees++;
        } else {
            is_forest = false;
        }
    }

    if (n == 0) {
        is_tree = false;
        is_forest = true;
        num_trees = 0;
    }

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = BoolGetDatum(is_tree);
    values[1] = BoolGetDatum(is_forest);
    values[2] = Int32GetDatum(n);
    values[3] = Int32GetDatum(edge_count);
    values[4] = Int32GetDatum(num_components);
    values[5] = Int32GetDatum(num_trees);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}

/*
 * pdb_tree_properties
 *
 * For each node, compute tree-specific properties assuming the graph
 * is a tree (or forest). If not a tree, results may be approximate.
 *
 * Properties per node:
 * - depth: distance from the component's center (the first one, when a
 *   component has two), which serves as its root
 * - subtree_size: number of descendants (including self)
 * - is_leaf: true if degree 1 (or 0 for isolated)
 * - is_center: true if node is a center of its tree component
 *
 * Returns (node_id, depth, subtree_size, is_leaf, is_center).
 */
Datum
pdb_tree_properties(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  depth;
        int32  subtree_size;
        bool   is_leaf;
        bool   is_center;
    } TPEntry;

    typedef struct {
        TPEntry *entries;
        int count;
        int call_idx;
    } TPState;

    TPState *tpstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int n = 0;
        int64 *node_ids = NULL;
        int *adj_list = NULL;
        int *adj_count = NULL;
        bool used_csr = false;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Read from the store when graphview_default() says it answers
         * the caller's snapshot; otherwise read through SQL. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("tree_properties", reads, lengthof(reads));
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
                bool *seen;

                n = all_n;
                node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
                memcpy(node_ids, all_nodes, n * sizeof(int64));
                pfree(all_nodes);
                adj_list = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_tree_properties");
                adj_count = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                seen = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_tree_properties");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("treeprops_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    int64 *ent = (int64 *) hash_search(id_to_index, &node_ids[i],
                                                       HASH_ENTER, &found);
                    if (!found) ent[1] = i;
                }

                for (i = 0; i < n; i++)
                {
                    int32 nc = 0;
                    int64 *nb = graphview_get_neighbors(gv, node_ids[i], &nc);
                    int kk;
                    CHECK_FOR_INTERRUPTS();
                    if (!nb) continue;
                    for (kk = 0; kk < nc; kk++)
                    {
                        int64 *ent = (int64 *) hash_search(id_to_index, &nb[kk],
                                                           HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent[1];
                            if (!seen[i * n + idx])
                            {
                                seen[i * n + idx] = true;
                                seen[idx * n + i] = true;
                                adj_list[i * n + adj_count[i]++] = idx;
                                /* a self-loop is listed once: a row holds n entries */
                                if (idx != i)
                                    adj_list[idx * n + adj_count[idx]++] = i;
                            }
                        }
                    }
                }

                pfree(seen);
                hash_destroy(id_to_index);
                used_csr = true;
            }
            else if (all_nodes)
            {
                pfree(all_nodes);
            }
        }
        }  /* end GraphView gv scope */

        if (!used_csr) {
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            int _gid = get_current_graph_id();
            StringInfoData _nq;
            initStringInfo(&_nq);
            appendStringInfoString(&_nq,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&_nq, "n", PDB_SCOPE_NODE, _gid);
            appendStringInfoString(&_nq,
                "ORDER BY n.node_id");
            int _ret = SPI_execute(_nq.data, true, 0);
            pfree(_nq.data);
            if (_ret != SPI_OK_SELECT)
                elog(ERROR, "tree_props: failed to load nodes");
        }

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj_list = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_tree_properties");
        adj_count = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        bool *adj_matrix = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_tree_properties");

        {
            int _gid = get_current_graph_id();
            StringInfoData _eq;
            initStringInfo(&_eq);
            appendStringInfoString(&_eq,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&_eq, "e", PDB_SCOPE_EDGE, _gid);
            int _ret = SPI_execute(_eq.data, true, 0);
            pfree(_eq.data);
            if (_ret != SPI_OK_SELECT)
                elog(ERROR, "tree_props: failed to load edges");
        }

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            bool isnull;
            CHECK_FOR_INTERRUPTS();
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            int fi = -1, ti = -1;
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            if (fi >= 0 && ti >= 0 && !adj_matrix[fi * n + ti]) {
                adj_matrix[fi * n + ti] = true;
                adj_matrix[ti * n + fi] = true;
                adj_list[fi * n + adj_count[fi]++] = ti;
                /* a self-loop is listed once: a row holds n entries */
                if (ti != fi)
                    adj_list[ti * n + adj_count[ti]++] = fi;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Each component's center is the middle of a longest path, found
         * by two BFS passes: one to the node farthest from any start, one
         * from there to the far end of the diameter. */
        int32 *depth = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int32 *subtree = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
        bool *is_leaf = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
        bool *is_center = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < n; i++) {
            is_leaf[i] = (adj_count[i] <= 1);
            subtree[i] = 1;
        }

        bool *visited = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *dist = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *parent = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        for (int start = 0; start < n; start++) {
            CHECK_FOR_INTERRUPTS();
            if (visited[start]) continue;

            /* BFS to find farthest node from start */
            int qh = 0, qt = 0;
            for (i = 0; i < n; i++) { dist[i] = -1; parent[i] = -1; }
            dist[start] = 0;
            queue[qt++] = start;
            visited[start] = true;
            int farthest = start;

            while (qh < qt) {
                int v = queue[qh++];
                CHECK_FOR_INTERRUPTS();
                if (dist[v] > dist[farthest]) farthest = v;
                for (j = 0; j < adj_count[v]; j++) {
                    int u = adj_list[v * n + j];
                    if (dist[u] < 0) {
                        dist[u] = dist[v] + 1;
                        parent[u] = v;
                        queue[qt++] = u;
                        if (!visited[u]) visited[u] = true;
                    }
                }
            }

            /* BFS from farthest to find diameter path */
            for (i = 0; i < n; i++) { dist[i] = -1; parent[i] = -1; }
            dist[farthest] = 0;
            qh = 0; qt = 0;
            queue[qt++] = farthest;
            int farthest2 = farthest;

            while (qh < qt) {
                int v = queue[qh++];
                CHECK_FOR_INTERRUPTS();
                if (dist[v] > dist[farthest2]) farthest2 = v;
                for (j = 0; j < adj_count[v]; j++) {
                    int u = adj_list[v * n + j];
                    if (dist[u] < 0) {
                        dist[u] = dist[v] + 1;
                        parent[u] = v;
                        queue[qt++] = u;
                    }
                }
            }

            /* The center is at the middle of the diameter path */
            int diameter = dist[farthest2];
            int center_dist = diameter / 2;

            /* Walk back from farthest2 to find center */
            int node = farthest2;
            for (i = 0; i < diameter - center_dist; i++) {
                node = parent[node];
            }
            is_center[node] = true;

            /* An even diameter has one center; an odd one has two, the
             * second one step nearer farthest2. */
            if (diameter % 2 == 0 && parent[node] >= 0) {
            } else if (diameter > 0) {
                int node2 = farthest2;
                for (i = 0; i < diameter - center_dist - 1; i++) {
                    node2 = parent[node2];
                }
                if (node2 != node)
                    is_center[node2] = true;
            }

            /* Depths are distances from the first center, the root. */
            int root = node;
            for (i = 0; i < n; i++) dist[i] = -1;
            dist[root] = 0;
            qh = 0; qt = 0;
            queue[qt++] = root;

            while (qh < qt) {
                int v = queue[qh++];
                CHECK_FOR_INTERRUPTS();
                depth[v] = dist[v];
                for (j = 0; j < adj_count[v]; j++) {
                    int u = adj_list[v * n + j];
                    if (dist[u] < 0) {
                        dist[u] = dist[v] + 1;
                        queue[qt++] = u;
                    }
                }
            }

            /* Compute subtree sizes (reverse BFS order) */
            for (i = qt - 1; i >= 0; i--) {
                int v = queue[i];
                CHECK_FOR_INTERRUPTS();
                subtree[v] = 1;
                for (j = 0; j < adj_count[v]; j++) {
                    int u = adj_list[v * n + j];
                    if (dist[u] > dist[v]) /* child */
                        subtree[v] += subtree[u];
                }
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        tpstate = palloc(sizeof(TPState));
        tpstate->entries = palloc_extended(n * sizeof(TPEntry), MCXT_ALLOC_HUGE);
        tpstate->count = n;
        tpstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            tpstate->entries[i].node_id = node_ids[i];
            tpstate->entries[i].depth = depth[i];
            tpstate->entries[i].subtree_size = subtree[i];
            tpstate->entries[i].is_leaf = is_leaf[i];
            tpstate->entries[i].is_center = is_center[i];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = tpstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    tpstate = (TPState *) funcctx->user_fctx;

    if (tpstate->call_idx < tpstate->count) {
        Datum values[5];
        bool nulls[5] = {false, false, false, false, false};
        HeapTuple tuple;
        int idx = tpstate->call_idx++;

        values[0] = Int64GetDatum(tpstate->entries[idx].node_id);
        values[1] = Int32GetDatum(tpstate->entries[idx].depth);
        values[2] = Int32GetDatum(tpstate->entries[idx].subtree_size);
        values[3] = BoolGetDatum(tpstate->entries[idx].is_leaf);
        values[4] = BoolGetDatum(tpstate->entries[idx].is_center);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
