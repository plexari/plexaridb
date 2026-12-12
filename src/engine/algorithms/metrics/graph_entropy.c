/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Entropy
 * =============
 * Information-theoretic measures of graph structure.
 *
 * Provides:
 * - Degree entropy: Shannon entropy of degree distribution
 * - Graph entropy: structural complexity measure
 * - Von Neumann entropy: quantum-inspired graph entropy
 *
 * These measures quantify the heterogeneity and complexity of networks.
 * Higher entropy = more diverse/complex structure.
 *
 * Use Cases:
 * - Network complexity comparison
 * - Anomaly detection (entropy changes indicate structural shifts)
 * - Information content of network topology
 *
 * References:
 * - Dehmer (2008): "Information processing in complex networks: Graph entropy and information functionals"
 * - Braunstein et al. (2006): "The Laplacian of a Graph as a Density Matrix"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>
#include <string.h>
#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_degree_entropy);
PG_FUNCTION_INFO_V1(pdb_graph_entropy);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} EntropyIdEntry;

/*
 * pdb_degree_entropy
 *
 * Compute Shannon entropy of the degree distribution.
 * H = -sum_k p(k) * log2(p(k))
 *
 * Returns DOUBLE PRECISION. Higher values = more diverse degree distribution.
 */
Datum
pdb_degree_entropy(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;
    int n = 0;
    int32 *degrees = NULL;
    bool used_csr = false;

    /* From the store, a degree is the length of a node's neighbor list. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("degree_entropy", reads, lengthof(reads));
    if (gv != NULL)
    {
        int64 *all_nodes;
        int32  all_n = 0;

        all_nodes = graphview_get_all_nodes(gv, &all_n);
        if (all_nodes && all_n > 0)
        {
            n = all_n;
            degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE);
            for (i = 0; i < n; i++)
            {
                int32 nc = 0;
                (void) graphview_get_neighbors(gv, all_nodes[i], &nc);
                degrees[i] = nc;
            }
            pfree(all_nodes);
            used_csr = true;
        }
        else if (all_nodes)
        {
            pfree(all_nodes);
        }
    }
    }  /* end GraphView gv scope */

    if (used_csr)
    {
        if (n == 0)
            PG_RETURN_FLOAT8(0.0);

        int32 max_deg = 0;
        for (i = 0; i < n; i++)
            if (degrees[i] > max_deg) max_deg = degrees[i];

        int *freq = palloc_extended((max_deg + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < n; i++)
            freq[degrees[i]]++;

        float8 entropy = 0;
        for (i = 0; i <= max_deg; i++)
        {
            if (freq[i] > 0)
            {
                float8 p = (float8) freq[i] / n;
                entropy -= p * log2(p);
            }
        }
        PG_RETURN_FLOAT8(entropy);
    }

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    if (({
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
    }) != SPI_OK_SELECT)
        elog(ERROR, "degree_entropy: failed to load nodes");

    n = SPI_processed;
    if (n == 0) {
        SPI_finish();
        PG_RETURN_FLOAT8(0.0);
    }

    int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
    degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_degree_entropy");

    if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
        elog(ERROR, "degree_entropy: failed to load edges");

    int num_edges = SPI_processed;
    for (i = 0; i < num_edges; i++) {
        CHECK_FOR_INTERRUPTS();
        bool isnull;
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
            degrees[fi]++;
            degrees[ti]++;
        }
    }

    SPI_finish();

    /* Find max degree */
    int32 max_deg = 0;
    for (i = 0; i < n; i++) {
        if (degrees[i] > max_deg) max_deg = degrees[i];
    }

    /* Count degree frequencies */
    int *freq = palloc_extended((max_deg + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (i = 0; i < n; i++) {
        freq[degrees[i]]++;
    }

    /* Compute Shannon entropy */
    float8 entropy = 0;
    for (i = 0; i <= max_deg; i++) {
        if (freq[i] > 0) {
            float8 p = (float8)freq[i] / n;
            entropy -= p * log2(p);
        }
    }

    PG_RETURN_FLOAT8(entropy);
}

/*
 * pdb_graph_entropy
 *
 * Compute Von Neumann graph entropy based on the normalized Laplacian.
 * S = -sum_i (lambda_i / sum_lambda) * log2(lambda_i / sum_lambda)
 * where lambda_i are the eigenvalues of the Laplacian.
 *
 * No eigenvalues are computed: at every size the von Neumann entropy is
 * the Braunstein et al. approximation from degrees,
 * S ~ 1 - 1/|E| - sum over edges (i,j) of 1/(d_i * d_j) / (2|E|),
 * clamped at 0.
 *
 * Returns (degree_entropy, von_neumann_entropy, edge_entropy).
 */
Datum
pdb_graph_entropy(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    TupleDesc tupdesc;
    Datum values[3];
    bool nulls[3] = {false, false, false};
    HeapTuple tuple;
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;
    int n = 0;
    int64 *node_ids = NULL;
    int32 *degrees = NULL;
    bool *adj = NULL;
    int undirected_edges = 0;
    bool used_csr = false;

    /* Read the graph from the store when graphview_default() answers. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("graph_entropy", reads, lengthof(reads));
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
            degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_graph_entropy");

            memset(&hash_ctl, 0, sizeof(hash_ctl));
            hash_ctl.keysize = sizeof(int64);
            hash_ctl.entrysize = sizeof(EntropyIdEntry);
            hash_ctl.hcxt = CurrentMemoryContext;
            id_to_index = hash_create("graph_entropy_id_to_index", n, &hash_ctl,
                                      HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            for (i = 0; i < n; i++)
            {
                EntropyIdEntry *ent = (EntropyIdEntry *) hash_search(id_to_index, &node_ids[i],
                                                                     HASH_ENTER, &found);
                if (!found) ent->idx = i;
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
                    EntropyIdEntry *ent = (EntropyIdEntry *) hash_search(id_to_index, &nb[kk],
                                                                         HASH_FIND, NULL);
                    if (ent)
                    {
                        int idx = ent->idx;
                        if (!adj[i * n + idx])
                        {
                            adj[i * n + idx] = true;
                            adj[idx * n + i] = true;
                            degrees[i]++;
                            degrees[idx]++;
                            undirected_edges++;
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

    if (({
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
    }) != SPI_OK_SELECT)
        elog(ERROR, "graph_entropy: failed to load nodes");

    n = SPI_processed;
    if (n == 0) {
        SPI_finish();
        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        tupdesc = BlessTupleDesc(tupdesc);
        values[0] = Float8GetDatum(0.0);
        values[1] = Float8GetDatum(0.0);
        values[2] = Float8GetDatum(0.0);
        tuple = heap_form_tuple(tupdesc, values, nulls);
        PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
    }

    node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
    degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_graph_entropy");

    if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
        elog(ERROR, "graph_entropy: failed to load edges");

    int num_edges = SPI_processed;
    for (i = 0; i < num_edges; i++) {
        CHECK_FOR_INTERRUPTS();
        bool isnull;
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
            degrees[fi]++;
            degrees[ti]++;
            undirected_edges++;
        }
    }

    SPI_finish();
    } /* end !used_csr */

    /* An empty graph has zero entropy of every kind. */
    if (n == 0) {
        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        tupdesc = BlessTupleDesc(tupdesc);
        values[0] = Float8GetDatum(0.0);
        values[1] = Float8GetDatum(0.0);
        values[2] = Float8GetDatum(0.0);
        tuple = heap_form_tuple(tupdesc, values, nulls);
        PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
    }

    /* 1. Degree entropy */
    int32 max_deg = 0;
    for (i = 0; i < n; i++) {
        if (degrees[i] > max_deg) max_deg = degrees[i];
    }

    int *freq = palloc_extended((max_deg + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (i = 0; i < n; i++) {
        freq[degrees[i]]++;
    }

    float8 deg_entropy = 0;
    for (i = 0; i <= max_deg; i++) {
        if (freq[i] > 0) {
            float8 p = (float8)freq[i] / n;
            deg_entropy -= p * log2(p);
        }
    }

    /* 2. Von Neumann entropy, by the degree approximation in the
     * function's header comment at every size. */
    float8 vn_entropy = 0;

    if (n <= 50) {
        /* The Laplacian L built here is not read: the entropy below
         * comes from degrees alone, as it does for larger graphs. */
        float8 *L = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(float8), false, "pdb_graph_entropy");
        int total_edges_2 = 0;

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (i == j)
                    L[i * n + j] = degrees[i];
                else if (adj[i * n + j])
                    L[i * n + j] = -1.0;
                else
                    L[i * n + j] = 0.0;
            }
            total_edges_2 += degrees[i];
        }

        if (total_edges_2 > 0) {
            /* Von Neumann entropy is -Tr(rho * log2(rho)); the Braunstein
             * et al. approximation is
             * S ~ 1 - 1/|E| - sum_{(i,j)} 1/(d_i * d_j) / (2|E|). */
            float8 sum_inv_deg = 0;
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                for (j = i + 1; j < n; j++) {
                    if (adj[i * n + j] && degrees[i] > 0 && degrees[j] > 0) {
                        sum_inv_deg += 1.0 / ((float8)degrees[i] * degrees[j]);
                    }
                }
            }

            vn_entropy = 1.0 - (1.0 / undirected_edges) - sum_inv_deg / (2.0 * undirected_edges);
            if (vn_entropy < 0) vn_entropy = 0;
        }

        pfree(L);
    } else {
        /* For larger graphs, use the same approximation */
        if (undirected_edges > 0) {
            float8 sum_inv_deg = 0;
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                for (j = i + 1; j < n; j++) {
                    if (adj[i * n + j] && degrees[i] > 0 && degrees[j] > 0) {
                        sum_inv_deg += 1.0 / ((float8)degrees[i] * degrees[j]);
                    }
                }
            }
            vn_entropy = 1.0 - (1.0 / undirected_edges) - sum_inv_deg / (2.0 * undirected_edges);
            if (vn_entropy < 0) vn_entropy = 0;
        }
    }

    /* 3. Edge entropy: the Shannon entropy of the edge-endpoint
     * distribution, p_i = d_i / (2|E|).  Edge weights are not read. */
    float8 edge_entropy = 0;
    if (undirected_edges > 0) {
        for (i = 0; i < n; i++) {
            if (degrees[i] > 0) {
                float8 p = (float8)degrees[i] / (2.0 * undirected_edges);
                edge_entropy -= p * log2(p);
            }
        }
    }

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = Float8GetDatum(deg_entropy);
    values[1] = Float8GetDatum(vn_entropy);
    values[2] = Float8GetDatum(edge_entropy);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}
