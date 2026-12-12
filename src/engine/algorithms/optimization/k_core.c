/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * k-Core Decomposition
 * ====================
 * Finds maximal subgraphs where every node has degree at least k.
 *
 * A k-core is the maximal subgraph, not necessarily connected, in which
 * every vertex has degree at least k within that subgraph.  The core number
 * (or coreness) of a vertex is the highest value of k for which that vertex
 * belongs to a k-core.
 *
 * Algorithm:
 *   1. Start with the full graph
 *   2. Iteratively remove vertices with degree < k
 *   3. Update degrees of remaining vertices
 *   4. Repeat until no vertices with degree < k remain
 *   5. The remaining vertices form the k-core
 *
 * Core Number Algorithm:
 *   - Compute the maximum core number for each vertex
 *   - Use a bucket-based approach for O(V + E) complexity
 *   - Vertices are processed in order of increasing degree
 *
 * Properties:
 *   - A k-core is a subset of a (k-1)-core
 *   - Core decomposition creates a nested hierarchy
 *   - Maximum core number indicates graph cohesiveness
 *   - k-core is unique for a given k
 *
 * Applications:
 *   - Social Networks: Find tightly-knit communities
 *   - Biological Networks: Identify protein complexes
 *   - Internet Topology: Discover dense regions
 *   - Collaboration Networks: Find cohesive research groups
 *   - Graph Visualization: Hierarchical network structure
 *   - Spam Detection: Identify fake account clusters
 *
 * Use Cases:
 *   1. Community Detection: k-cores often correspond to communities
 *   2. Network Pruning: Remove peripheral nodes (low core number)
 *   3. Influential Group Discovery: High core number = central position
 *   4. Graph Compression: Focus on dense regions
 *   5. Anomaly Detection: Unusual core structure indicates issues
 *
 * Comparison with Other Algorithms:
 *   - Degree Centrality: Only considers immediate neighbors
 *   - Clustering Coefficient: Measures local transitivity
 *   - Community Detection: k-cores provide hierarchical structure
 *   - Dense Subgraph: k-cores are parameter-free, cliques require size
 *
 * Examples:
 *   - 1-core: All connected vertices (degree >= 1)
 *   - 2-core: Vertices on cycles or on paths between cycles
 *   - 3-core: Vertices in dense triangulated regions
 *   - k-core with k = max coreness: Most cohesive subgraph
 *
 * Complexity:
 *   - Time: O(V + E) with bucket-based algorithm
 *   - Space: O(V) for storing core numbers
 *
 * References:
 *   - Seidman (1983): "Network structure and minimum degree"
 *   - Batagelj & Zaversnik (2003): "An O(m) Algorithm for Cores Decomposition"
 *   - Malliaros & Vazirgiannis (2013): "To Stay or Not to Stay: Mining Social Networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_args.h"
#include "pdb_neighbours.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_k_core);
PG_FUNCTION_INFO_V1(pdb_core_numbers);

/* Node structure for k-core computation */
typedef struct {
    int64 node_id;
    int32 degree;
    int32 core_number;
    bool removed;
} KCoreNode;

/* Adjacency list entry */
typedef struct {
    int64 neighbor_id;
} NeighborEntry;

/*
 * Return a node's neighbors in the directions asked for, palloc'd, with
 * the count in *neighbor_count; NULL when there are none.
 */
static int64 *
get_neighbors(GraphView *gv, PdbNbrSource *src, int64 node_id, int32 *neighbor_count,
              bool outgoing, bool incoming)
{
    int64 *neighbors = NULL;

    /* With both directions wanted, read the store when the caller has a
     * view of it (the default view, or a restricted caller's masked view);
     * its neighbor lists are undirected. */
    if (outgoing && incoming)
    {
        if (gv != NULL)
        {
            int32 nc = 0;
            int64 *nb = graphview_get_distinct_neighbors(gv, node_id, &nc);
            if (nb && nc > 0)
            {
                neighbors = (int64 *) palloc_extended(nc * sizeof(int64), MCXT_ALLOC_HUGE);
                memcpy(neighbors, nb, nc * sizeof(int64));
                *neighbor_count = nc;
                return neighbors;
            }
            *neighbor_count = 0;
            return NULL;
        }
    }

    /* the SQL path: the graph read once, every list from memory */
    *neighbor_count = pdb_nbr_get(src, node_id, &neighbors, NULL);
    return neighbors;
}

/*
 * pdb_k_core
 *
 * Find all nodes in the k-core (maximal subgraph where all nodes have degree >= k).
 *
 * Parameters:
 *   k: Minimum degree threshold (INTEGER)
 *   node_ids: Array of node IDs to analyze (NULL = all nodes) (BIGINT[])
 *   direction: 'both' (default), 'outgoing', or 'incoming' (TEXT)
 *
 * Returns:
 *   TABLE (node_id BIGINT, degree INTEGER)
 *   - Only returns nodes in the k-core
 *   - degree is the degree within the k-core subgraph
 */
Datum
pdb_k_core(PG_FUNCTION_ARGS)
{
    /* every relation the SQL path reads (the node list, pdb_adjacency_load) */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    GraphView *gv = NULL;
    PDB_REQUIRE_ARGS(0, "k");
    int32 k;
    ArrayType *node_array = NULL;
    int64 *node_ids = NULL;
    int32 node_count;
    text *direction_text;
    char *direction = "both";
    bool outgoing = true;
    bool incoming = true;

    KCoreNode *nodes;
    PdbNbrSource *src;
    PdbIdIndex *by_id;
    int64 **adjacency;
    int32 *adj_counts;
    int i, j;
    bool changed;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    /* Get parameters */
    k = PG_GETARG_INT32(0);

    if (k < 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("k must be non-negative")));

    /* Connect to SPI early */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get node list */
    if (!PG_ARGISNULL(1)) {
        node_array = PG_GETARG_ARRAYTYPE_P(1);
        node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);
    } else {
        /* Get all nodes from pdb_nodes */
        int ret;

        {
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

    /* Initialize node structures */
    nodes = (KCoreNode *) palloc_extended(node_count * sizeof(KCoreNode), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    adjacency = (int64 **) palloc_extended(node_count * sizeof(int64 *), MCXT_ALLOC_HUGE);
    adj_counts = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    /* the view both-direction reads go through: the default view, or for
     * a caller row security restricts the masked view of what its
     * policies admit */
    if (outgoing && incoming)
    {
        gv = graphview_default();
        if (gv == NULL)
            gv = algo_view_under_row_security("k_core", reads, lengthof(reads));
    }
    src = pdb_nbr_open(pdb_adj_mode(outgoing, incoming), false, PDB_NBR_WHOLE);
    by_id = pdb_id_index_build(node_ids, node_count);

    for (i = 0; i < node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        nodes[i].node_id = node_ids[i];
        nodes[i].removed = false;
        nodes[i].core_number = 0;

        /* Get neighbors */
        adjacency[i] = get_neighbors(gv, src, node_ids[i], &adj_counts[i], outgoing, incoming);
        nodes[i].degree = adj_counts[i];
    }

    /* k-core algorithm: iteratively remove nodes with degree < k */
    do {
        changed = false;

        for (i = 0; i < node_count; i++) {
            CHECK_FOR_INTERRUPTS();

            if (nodes[i].removed)
                continue;

            /* Count remaining neighbors */
            int32 active_degree = 0;
            for (j = 0; j < adj_counts[i]; j++) {
                int64 neighbor_id = adjacency[i][j];
                int32 neighbor_idx = -1;

                /* Find neighbor index */
                neighbor_idx = pdb_id_index_find(by_id, neighbor_id);

                if (neighbor_idx >= 0 && !nodes[neighbor_idx].removed) {
                    active_degree++;
                }
            }

            /* Remove if degree < k */
            if (active_degree < k) {
                nodes[i].removed = true;
                changed = true;
            } else {
                nodes[i].degree = active_degree;
            }
        }
    } while (changed);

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
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "degree", INT4OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Output results (only nodes in k-core) */
    for (i = 0; i < node_count; i++) {
        if (!nodes[i].removed) {
            Datum values[2];
            bool nulls[2] = {false, false};

            values[0] = Int64GetDatum(nodes[i].node_id);
            values[1] = Int32GetDatum(nodes[i].degree);

            tuplestore_putvalues(tupstore, tupdesc, values, nulls);
        }
    }

    /* Cleanup */
    pdb_nbr_close(src);
    pdb_id_index_free(by_id);
    for (i = 0; i < node_count; i++) {
        if (adjacency[i])
            pfree(adjacency[i]);
    }
    pfree(nodes);
    pfree(adjacency);
    pfree(adj_counts);

    SPI_finish();

    PG_RETURN_VOID();
}

/*
 * pdb_core_numbers
 *
 * Compute the core number (maximum k-core membership) for all nodes.
 *
 * The core number of a node is the highest value of k for which that node
 * is in the k-core. This provides a hierarchical decomposition of the graph.
 *
 * Parameters:
 *   node_ids: Array of node IDs to analyze (NULL = all nodes) (BIGINT[])
 *   direction: 'both' (default), 'outgoing', or 'incoming' (TEXT)
 *
 * Returns:
 *   TABLE (node_id BIGINT, core_number INTEGER)
 */
Datum
pdb_core_numbers(PG_FUNCTION_ARGS)
{
    /* every relation the SQL path reads (the node list, pdb_adjacency_load) */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    GraphView *gv = NULL;
    ArrayType *node_array = NULL;
    int64 *node_ids = NULL;
    int32 node_count;
    text *direction_text;
    char *direction = "both";
    bool outgoing = true;
    bool incoming = true;

    KCoreNode *nodes;
    PdbNbrSource *src;
    PdbIdIndex *by_id;
    int64 **adjacency;
    int32 *adj_counts;
    int i, j;
    int32 max_degree = 0;
    int32 *bin;
    int32 *pos;
    int32 *vert;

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
        int ret;

        {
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

    /* Get direction */
    if (!PG_ARGISNULL(1)) {
        direction_text = PG_GETARG_TEXT_PP(1);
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

    /* Initialize node structures and adjacency lists */
    nodes = (KCoreNode *) palloc_extended(node_count * sizeof(KCoreNode), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    adjacency = (int64 **) palloc_extended(node_count * sizeof(int64 *), MCXT_ALLOC_HUGE);
    adj_counts = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    /* the view both-direction reads go through: the default view, or for
     * a caller row security restricts the masked view of what its
     * policies admit */
    if (outgoing && incoming)
    {
        gv = graphview_default();
        if (gv == NULL)
            gv = algo_view_under_row_security("core_numbers", reads, lengthof(reads));
    }
    src = pdb_nbr_open(pdb_adj_mode(outgoing, incoming), false, PDB_NBR_WHOLE);
    by_id = pdb_id_index_build(node_ids, node_count);

    for (i = 0; i < node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        nodes[i].node_id = node_ids[i];
        nodes[i].removed = false;

        /* Get neighbors */
        adjacency[i] = get_neighbors(gv, src, node_ids[i], &adj_counts[i], outgoing, incoming);
        nodes[i].degree = adj_counts[i];

        if (nodes[i].degree > max_degree)
            max_degree = nodes[i].degree;
    }

    /* Bucket-based core decomposition (Batagelj-Zaversnik algorithm) */
    bin = (int32 *) palloc_extended((max_degree + 1) * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    pos = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    vert = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    /* Count vertices per degree (bin sort) */
    for (i = 0; i < node_count; i++)
        bin[nodes[i].degree]++;

    /* Compute starting positions */
    int32 start = 0;
    for (i = 0; i <= max_degree; i++) {
        int32 num = bin[i];
        bin[i] = start;
        start += num;
    }

    /* Sort vertices by degree */
    for (i = 0; i < node_count; i++) {
        pos[i] = bin[nodes[i].degree];
        vert[pos[i]] = i;
        bin[nodes[i].degree]++;
    }

    /* Restore bin values */
    for (i = max_degree; i > 0; i--)
        bin[i] = bin[i-1];
    bin[0] = 0;

    /* Compute core numbers */
    for (i = 0; i < node_count; i++) {
        int32 v = vert[i];
        CHECK_FOR_INTERRUPTS();
        nodes[v].core_number = nodes[v].degree;

        /* Update neighbors */
        for (j = 0; j < adj_counts[v]; j++) {
            int64 neighbor_id = adjacency[v][j];
            int32 u = -1;

            /* Find neighbor index */
            u = pdb_id_index_find(by_id, neighbor_id);

            if (u >= 0 && nodes[u].degree > nodes[v].degree) {
                /* Move u to earlier bin */
                int32 du = nodes[u].degree;
                int32 pu = pos[u];
                int32 pw = bin[du];
                int32 w = vert[pw];

                if (u != w) {
                    pos[u] = pw;
                    pos[w] = pu;
                    vert[pu] = w;
                    vert[pw] = u;
                }

                bin[du]++;
                nodes[u].degree--;
            }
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

    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "core_number", INT4OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Output results */
    for (i = 0; i < node_count; i++) {
        Datum values[2];
        bool nulls[2] = {false, false};

        values[0] = Int64GetDatum(nodes[i].node_id);
        values[1] = Int32GetDatum(nodes[i].core_number);

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    /* Cleanup */
    pdb_nbr_close(src);
    pdb_id_index_free(by_id);
    for (i = 0; i < node_count; i++) {
        if (adjacency[i])
            pfree(adjacency[i]);
    }
    pfree(nodes);
    pfree(adjacency);
    pfree(adj_counts);
    pfree(bin);
    pfree(pos);
    pfree(vert);

    SPI_finish();

    PG_RETURN_VOID();
}
