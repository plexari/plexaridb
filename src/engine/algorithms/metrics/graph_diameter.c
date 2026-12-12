/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Per-Node Eccentricity
 * =====================
 * Compute the eccentricity of a specific vertex in the graph.
 *
 * Eccentricity of vertex v = max distance from v to any other vertex.
 * This complements the existing pdb_graph_diameter (max eccentricity)
 * and pdb_graph_radius (min eccentricity) functions.
 *
 * Complexity: O(V + E) per node, by breadth-first search (BFS)
 *
 * References:
 * - Cormen et al. (2009): Introduction to Algorithms
 * - West (2001): Introduction to Graph Theory
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "executor/spi.h"
#include <string.h>
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_neighbours.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_eccentricity);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} EccIdEntry;

/*
 * pdb_eccentricity
 *
 * Compute the eccentricity of a specific vertex.
 * Eccentricity is the largest distance from the vertex to any other
 * vertex, counted in hops with edge direction ignored.
 *
 * Parameters:
 *   node_id: The vertex to compute eccentricity for (BIGINT)
 *
 * Returns:
 *   INTEGER - The eccentricity, or NULL when some vertex of the graph
 *   cannot be reached from this one.
 */
Datum
pdb_eccentricity(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    int64 target_id = PG_GETARG_INT64(0);
    int64 *node_ids = NULL;
    int32 node_count = 0;
    int32 target_idx = -1;
    int32 *dist;
    int32 *queue;
    int32 queue_start = 0, queue_end = 0;
    int32 ecc = 0;
    bool all_reachable = true;
    int i, ret;
    bool used_csr = false;
    HTAB *id_to_index = NULL;  /* node id -> index, store path */
    GraphView *gv = graphview_default();  /* NULL: the store can't answer */
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("eccentricity", reads, lengthof(reads));
    PdbNbrSource *src = NULL;   /* SQL path: the scope's edges, read once */
    PdbIdIndex *by_id = NULL;   /* node id -> index, SQL path */

    /* Read the graph from the store when graphview_default() answers;
     * otherwise the SQL path below reads the scope's edges once. */
    if (gv != NULL)
    {
        int64 *all_nodes;
        int32  all_n = 0;

        all_nodes = graphview_get_all_nodes(gv, &all_n);
        if (all_nodes && all_n > 0)
        {
            HASHCTL hash_ctl;
            bool found;

            node_count = all_n;
            node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
            memcpy(node_ids, all_nodes, node_count * sizeof(int64));
            pfree(all_nodes);

            memset(&hash_ctl, 0, sizeof(hash_ctl));
            hash_ctl.keysize = sizeof(int64);
            hash_ctl.entrysize = sizeof(EccIdEntry);
            hash_ctl.hcxt = CurrentMemoryContext;
            id_to_index = hash_create("eccentricity_id_to_index", node_count,
                                      &hash_ctl, HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            for (i = 0; i < node_count; i++)
            {
                EccIdEntry *ent = (EccIdEntry *) hash_search(id_to_index, &node_ids[i],
                                                             HASH_ENTER, &found);
                if (!found) ent->idx = i;
                if (node_ids[i] == target_id)
                    target_idx = i;
            }

            if (target_idx < 0) {
                hash_destroy(id_to_index);
                ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                                errmsg("node " INT64_FORMAT " not found", target_id)));
            }

            used_csr = true;
        }
        else if (all_nodes)
        {
            pfree(all_nodes);
        }
    }

    if (!used_csr) {
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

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
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    if (node_count == 0) {
        SPI_finish();
        PG_RETURN_NULL();
    }

    node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        if (node_ids[i] == target_id)
            target_idx = i;
    }

    if (target_idx < 0) {
        SPI_finish();
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("node " INT64_FORMAT " not found", target_id)));
    }

    /* the BFS covers the whole component: read the graph once, undirected */
    src = pdb_nbr_open(PDB_ADJ_BOTH, false, PDB_NBR_WHOLE);
    by_id = pdb_id_index_build(node_ids, node_count);
    } /* end !used_csr load block */

    /* Breadth-first search from the target node; each neighbor lookup
     * reads the store or the SQL path's edges, by used_csr. */
    dist = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    queue = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    for (i = 0; i < node_count; i++)
        dist[i] = -1;

    dist[target_idx] = 0;
    queue[queue_end++] = target_idx;

    while (queue_start < queue_end) {
        int32 u = queue[queue_start++];

        CHECK_FOR_INTERRUPTS();

        if (used_csr)
        {
            int32 nc = 0;
            int64 *nb = graphview_get_distinct_neighbors(gv, node_ids[u], &nc);
            int kk;
            if (!nb) continue;
            for (kk = 0; kk < nc; kk++)
            {
                EccIdEntry *ent = (EccIdEntry *) hash_search(id_to_index, &nb[kk],
                                                             HASH_FIND, NULL);
                if (ent)
                {
                    int idx = ent->idx;
                    if (dist[idx] == -1)
                    {
                        dist[idx] = dist[u] + 1;
                        queue[queue_end++] = idx;
                    }
                }
            }
        }
        else
        {
        int64 *nb = NULL;
        int32 nc = pdb_nbr_get(src, node_ids[u], &nb, NULL);
        int j;

        for (j = 0; j < nc; j++) {
            int32 k = pdb_id_index_find(by_id, nb[j]);
            CHECK_FOR_INTERRUPTS();

            if (k >= 0 && dist[k] == -1) {
                dist[k] = dist[u] + 1;
                queue[queue_end++] = k;
            }
        }
        if (nb)
            pfree(nb);
        }
    }

    /* Compute eccentricity = max distance */
    for (i = 0; i < node_count; i++) {
        if (dist[i] == -1) {
            all_reachable = false;
            break;
        }
        if (dist[i] > ecc)
            ecc = dist[i];
    }

    if (used_csr)
        hash_destroy(id_to_index);
    else
    {
        pdb_nbr_close(src);
        pdb_id_index_free(by_id);
        SPI_finish();
    }

    if (!all_reachable)
        PG_RETURN_NULL();

    PG_RETURN_INT32(ecc);
}
