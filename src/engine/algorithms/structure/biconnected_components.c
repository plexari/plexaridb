/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Biconnected Components
 * ======================
 * Find biconnected components (2-connected subgraphs) and block-cut tree.
 *
 * A biconnected component is a maximal biconnected subgraph — removing
 * any single vertex keeps it connected. These are separated by
 * articulation points.
 *
 * Provides:
 * - Biconnected components: label each edge with its component ID
 * - Block-cut tree: tree structure relating blocks and cut vertices
 *
 * Use Cases:
 * - Network reliability analysis (single points of failure)
 * - Structural decomposition of networks
 * - Identifying redundant connectivity
 *
 * References:
 * - Hopcroft & Tarjan (1973): "Dividing a Graph into Triconnected Components"
 * - Tarjan (1972): "Depth-First Search and Linear Graph Algorithms"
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

PG_FUNCTION_INFO_V1(pdb_biconnected_components);
PG_FUNCTION_INFO_V1(pdb_block_cut_tree);

/*
 * pdb_biconnected_components
 *
 * Find all biconnected components using Tarjan's algorithm.
 * Each edge is assigned to exactly one biconnected component.
 *
 * Returns (component_id, from_node, to_node, component_size).
 */
Datum
pdb_biconnected_components(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int32  component_id;
        int64  from_node;
        int64  to_node;
        int32  component_size;
    } BCEntry;

    typedef struct {
        BCEntry *entries;
        int count;
        int call_idx;
    } BCState;

    BCState *bcstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i;
        int n = 0;
        int64 *node_ids = NULL;
        int *adj_list = NULL;
        int *adj_count = NULL;
        int *edge_from = NULL;
        int *edge_to = NULL;
        int unique_edges = 0;

        funcctx = SRF_FIRSTCALL_INIT();

        /* The graph read alike from the store and through SQL: nodes in
         * ascending id order and each pair of neighbours once, lower id
         * first, in ascending order (a relationship repeated or reciprocated
         * is one pair, a self-loop its own pair, listed once in its node's
         * neighbours, so no list outgrows its row of n).  Walking the pairs in that order leaves every node's
         * neighbours ascending, so the depth-first walk, and with it each
         * component's number, does not depend on how the relationships are
         * stored.  For a caller row security restricts, the masked view of
         * what its policies admit. */
        {
            static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
            MemoryContext old = MemoryContextSwitchTo(caller_ctx);
            GraphView  *gv = graphview_default();
            GraphPair  *pairs;
            int32       nn = 0;
            int32       npairs = 0;

            if (gv == NULL)
                gv = algo_view_under_row_security("biconnected_components", reads, lengthof(reads));
            node_ids = graphview_sorted_nodes(gv, &nn);
            n = nn;
            pairs = graphview_undirected_pairs(gv, node_ids, nn, true, &npairs);
            adj_list = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_biconnected_components");
            adj_count = palloc_extended((Size) Max(n, 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            edge_from = palloc_extended((Size) Max(npairs, 1) * sizeof(int), MCXT_ALLOC_HUGE);
            edge_to = palloc_extended((Size) Max(npairs, 1) * sizeof(int), MCXT_ALLOC_HUGE);
            for (i = 0; i < npairs; i++)
            {
                int a = pairs[i].a;
                int b = pairs[i].b;

                adj_list[(Size) a * n + adj_count[a]++] = b;
                if (b != a)
                    adj_list[(Size) b * n + adj_count[b]++] = a;
                edge_from[i] = a;
                edge_to[i] = b;
            }
            unique_edges = npairs;
            pfree(pairs);
            MemoryContextSwitchTo(old);
        }

        /* Tarjan's biconnected component algorithm */
        int *disc = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *low = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *parent = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int timer = 0;

        /* Edge stack for component extraction */
        int *stack_u = palloc_extended(unique_edges * sizeof(int), MCXT_ALLOC_HUGE);
        int *stack_v = palloc_extended(unique_edges * sizeof(int), MCXT_ALLOC_HUGE);
        int stack_top = 0;

        /* Component assignment per edge */
        int *edge_comp = MemoryContextAllocExtended(caller_ctx, unique_edges * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *comp_sizes = MemoryContextAllocExtended(caller_ctx, (unique_edges + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int num_components = 0;

        for (i = 0; i < n; i++) {
            disc[i] = -1;
            low[i] = -1;
            parent[i] = -1;
        }

        /* One iterative depth-first walk with an edge stack: when a
         * child's subtree closes at an articulation point (or the root),
         * the edges above it on the stack are one component. */
        typedef struct {
            int node;
            int adj_idx;
        } DFSFrame;

        DFSFrame *dfs_stack = palloc_extended(n * sizeof(DFSFrame), MCXT_ALLOC_HUGE);

        for (int start = 0; start < n; start++) {
            if (disc[start] >= 0) continue;

            int dfs_top = 0;
            disc[start] = low[start] = timer++;
            dfs_stack[dfs_top].node = start;
            dfs_stack[dfs_top].adj_idx = 0;

            while (dfs_top >= 0) {
                int u = dfs_stack[dfs_top].node;
                CHECK_FOR_INTERRUPTS();
                int *ai = &dfs_stack[dfs_top].adj_idx;

                if (*ai < adj_count[u]) {
                    int v = adj_list[u * n + (*ai)++];

                    if (disc[v] < 0) {
                        parent[v] = u;
                        disc[v] = low[v] = timer++;

                        /* Push edge to stack */
                        stack_u[stack_top] = u;
                        stack_v[stack_top] = v;
                        stack_top++;

                        dfs_top++;
                        dfs_stack[dfs_top].node = v;
                        dfs_stack[dfs_top].adj_idx = 0;
                    } else if (v != parent[u] && disc[v] < disc[u]) {
                        /* Back edge */
                        if (low[u] > disc[v])
                            low[u] = disc[v];

                        stack_u[stack_top] = u;
                        stack_v[stack_top] = v;
                        stack_top++;
                    }
                } else {
                    /* Backtrack */
                    if (dfs_top > 0) {
                        int p = dfs_stack[dfs_top - 1].node;
                        if (low[u] < low[p])
                            low[p] = low[u];

                        /* Check if p is articulation point for this subtree */
                        if ((parent[p] < 0 && adj_count[p] > 1) ||
                            (parent[p] >= 0 && low[u] >= disc[p])) {
                            /* Extract component: pop edges until (p, u) */
                            num_components++;
                            int count = 0;
                            while (stack_top > 0) {
                                CHECK_FOR_INTERRUPTS();
                                stack_top--;
                                int su = stack_u[stack_top];
                                int sv = stack_v[stack_top];

                                /* Find this edge in edge list */
                                for (int e = 0; e < unique_edges; e++) {
                                    if ((edge_from[e] == su && edge_to[e] == sv) ||
                                        (edge_from[e] == sv && edge_to[e] == su)) {
                                        edge_comp[e] = num_components;
                                        break;
                                    }
                                }
                                count++;

                                if (su == p && sv == u)
                                    break;
                            }
                            comp_sizes[num_components] = count;
                        }
                    } else {
                        /* Root: remaining edges form a component if any */
                        if (stack_top > 0) {
                            num_components++;
                            int count = 0;
                            while (stack_top > 0) {
                                CHECK_FOR_INTERRUPTS();
                                stack_top--;
                                int su = stack_u[stack_top];
                                int sv = stack_v[stack_top];
                                for (int e = 0; e < unique_edges; e++) {
                                    if ((edge_from[e] == su && edge_to[e] == sv) ||
                                        (edge_from[e] == sv && edge_to[e] == su)) {
                                        edge_comp[e] = num_components;
                                        break;
                                    }
                                }
                                count++;
                            }
                            comp_sizes[num_components] = count;
                        }
                    }
                    dfs_top--;
                }
            }
        }

        /* An edge the walk left unassigned becomes a component of its own. */
        for (i = 0; i < unique_edges; i++) {
            if (edge_comp[i] == 0) {
                num_components++;
                edge_comp[i] = num_components;
                comp_sizes[num_components] = 1;
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        bcstate = palloc(sizeof(BCState));
        bcstate->entries = palloc_extended(unique_edges * sizeof(BCEntry), MCXT_ALLOC_HUGE);
        bcstate->count = unique_edges;
        bcstate->call_idx = 0;

        for (i = 0; i < unique_edges; i++) {
            bcstate->entries[i].component_id = edge_comp[i];
            bcstate->entries[i].from_node = node_ids[edge_from[i]];
            bcstate->entries[i].to_node = node_ids[edge_to[i]];
            bcstate->entries[i].component_size = comp_sizes[edge_comp[i]];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = bcstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    bcstate = (BCState *) funcctx->user_fctx;

    if (bcstate->call_idx < bcstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = bcstate->call_idx++;

        values[0] = Int32GetDatum(bcstate->entries[idx].component_id);
        values[1] = Int64GetDatum(bcstate->entries[idx].from_node);
        values[2] = Int64GetDatum(bcstate->entries[idx].to_node);
        values[3] = Int32GetDatum(bcstate->entries[idx].component_size);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_block_cut_tree
 *
 * An approximation of the graph's block-cut tree, with two kinds of rows:
 * - Block rows ('B'): a connected component of the graph once its
 *   articulation points are removed.  Blocks are numbered from 1 and come
 *   first, so a block's tree_node_id equals its number.  Their parent is -1.
 * - Cut rows ('C'): one per articulation point, whose parent is the first
 *   adjacent block found, or -1 when it has none.
 * A cut vertex is linked to one block, not to every block it joins, so the
 * rows are a forest rather than the full block-cut tree.
 *
 * Returns (tree_node_id, node_type, original_node_or_block, parent_tree_node).
 */
Datum
pdb_block_cut_tree(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int32  tree_node_id;
        char   node_type;    /* 'B' or 'C' */
        int64  original_id;  /* original node_id for cuts, component_id for blocks */
        int32  parent_id;    /* the parent block's number, or -1 */
    } BCTEntry;

    typedef struct {
        BCTEntry *entries;
        int count;
        int call_idx;
    } BCTState;

    BCTState *bctstate;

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

        /* Read the graph from the store when graphview_default() says it
         * answers the caller's snapshot; otherwise read it through SQL. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("block_cut_tree", reads, lengthof(reads));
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

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("blockcut_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    int64 *ent = (int64 *) hash_search(id_to_index, &node_ids[i],
                                                       HASH_ENTER, &found);
                    if (!found) ent[1] = i;
                }

                adj_list = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_block_cut_tree");
                adj_count = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                seen = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_block_cut_tree");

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
                elog(ERROR, "block_cut: failed to load nodes");
        }

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj_list = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_block_cut_tree");
        adj_count = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        bool *adj_matrix = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_block_cut_tree");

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
                elog(ERROR, "block_cut: failed to load edges");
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

        /* Find articulation points with an iterative depth-first walk. */
        int *disc = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *low = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *par = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        bool *is_artic = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int timer = 0;

        for (i = 0; i < n; i++) {
            disc[i] = -1;
            low[i] = -1;
            par[i] = -1;
        }

        /* Find articulation points */
        for (int start = 0; start < n; start++) {
            if (disc[start] >= 0) continue;

            typedef struct { int node; int idx; } Frame;
            Frame *stk = palloc_extended(n * sizeof(Frame), MCXT_ALLOC_HUGE);
            int top = 0;
            int root_children = 0;

            disc[start] = low[start] = timer++;
            stk[0].node = start;
            stk[0].idx = 0;

            while (top >= 0) {
                int u = stk[top].node;
                CHECK_FOR_INTERRUPTS();
                int *ai = &stk[top].idx;

                if (*ai < adj_count[u]) {
                    int v = adj_list[u * n + (*ai)++];
                    if (disc[v] < 0) {
                        par[v] = u;
                        if (u == start) root_children++;
                        disc[v] = low[v] = timer++;
                        top++;
                        stk[top].node = v;
                        stk[top].idx = 0;
                    } else if (v != par[u]) {
                        if (disc[v] < low[u])
                            low[u] = disc[v];
                    }
                } else {
                    if (top > 0) {
                        int p = stk[top - 1].node;
                        if (low[u] < low[p])
                            low[p] = low[u];
                        if (par[p] >= 0 && low[u] >= disc[p])
                            is_artic[p] = true;
                    }
                    top--;
                }
            }

            if (root_children > 1)
                is_artic[start] = true;
        }

        /* Count the articulation points. */
        int num_artic = 0;
        for (i = 0; i < n; i++) {
            if (is_artic[i]) num_artic++;
        }

        /*
         * A block here is a connected component of the graph with its
         * articulation points removed, not a biconnected component: a
         * biconnected component made only of articulation points (an edge
         * between two of them) gets no block.  The tree has one 'B' row per
         * such block and one 'C' row per articulation point.
         */
        int *comp_id = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int num_blocks = 0;

        bool *visited = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        /* Number the blocks: a BFS from each unvisited node that is not an
         * articulation point, never entering one. */
        for (i = 0; i < n; i++) {
            if (visited[i] || is_artic[i]) continue;

            num_blocks++;
            int qh = 0, qt = 0;
            queue[qt++] = i;
            visited[i] = true;
            comp_id[i] = num_blocks;

            while (qh < qt) {
                int u = queue[qh++];
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < adj_count[u]; j++) {
                    int v = adj_list[u * n + j];
                    if (!visited[v] && !is_artic[v]) {
                        visited[v] = true;
                        comp_id[v] = num_blocks;
                        queue[qt++] = v;
                    }
                }
            }
        }

        /* One row per block and one per articulation point. */
        int max_entries = num_blocks + num_artic;
        if (max_entries == 0) max_entries = 1;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        bctstate = palloc(sizeof(BCTState));
        bctstate->entries = palloc_extended(max_entries * sizeof(BCTEntry), MCXT_ALLOC_HUGE);
        bctstate->call_idx = 0;

        int entry_idx = 0;

        /* Add block nodes */
        for (i = 1; i <= num_blocks; i++) {
            bctstate->entries[entry_idx].tree_node_id = entry_idx + 1;
            bctstate->entries[entry_idx].node_type = 'B';
            bctstate->entries[entry_idx].original_id = i;
            bctstate->entries[entry_idx].parent_id = -1;
            entry_idx++;
        }

        /* Add cut vertex nodes, connected to their adjacent blocks */
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            if (!is_artic[i]) continue;

            int cut_tree_id = entry_idx + 1;
            /* The parent is the first adjacent block in neighbour order; a
             * cut vertex is linked to that one block only, and to none
             * (-1) when all its neighbours are articulation points. */
            int parent_block = -1;
            for (j = 0; j < adj_count[i]; j++) {
                int v = adj_list[i * n + j];
                if (!is_artic[v] && comp_id[v] > 0) {
                    parent_block = comp_id[v];
                    break;
                }
            }

            bctstate->entries[entry_idx].tree_node_id = cut_tree_id;
            bctstate->entries[entry_idx].node_type = 'C';
            bctstate->entries[entry_idx].original_id = node_ids[i];
            bctstate->entries[entry_idx].parent_id = parent_block;
            entry_idx++;
        }

        bctstate->count = entry_idx;

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = bctstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    bctstate = (BCTState *) funcctx->user_fctx;

    if (bctstate->call_idx < bctstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = bctstate->call_idx++;

        values[0] = Int32GetDatum(bctstate->entries[idx].tree_node_id);
        values[1] = CStringGetTextDatum(bctstate->entries[idx].node_type == 'B' ? "block" : "cut_vertex");
        values[2] = Int64GetDatum(bctstate->entries[idx].original_id);
        values[3] = Int32GetDatum(bctstate->entries[idx].parent_id);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
