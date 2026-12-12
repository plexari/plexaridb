/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Preferential Attachment Index - Link Prediction
 * ================================================
 * Measures link prediction potential based on the product of node degrees.
 *
 * Preferential Attachment (PA) is one of the simplest yet most effective
 * link prediction methods. It's based on the observation that in many real
 * networks, nodes with high degrees tend to attract more connections - the
 * "rich get richer" or "Matthew effect" phenomenon.
 *
 * Formula:
 *   PA(u, v) = degree(u) × degree(v)
 *
 * Intuition:
 * - High-degree nodes are "popular" and likely to form more connections
 * - The score is simply the product of the two nodes' degrees
 * - Node with degree 100 connecting to degree 50 → score = 5000
 * - Node with degree 10 connecting to degree 5 → score = 50
 * - Captures the scale-free network property (power-law degree distribution)
 *
 * Key Characteristics:
 * - Simplest link prediction method (just multiplication)
 * - No common neighbor analysis required
 * - Works well for scale-free networks (social networks, citation networks)
 * - Baseline method for comparison with more sophisticated approaches
 *
 * Comparison with Other Methods:
 * - Common Neighbors: CN(u,v) = count of shared neighbors
 * - Adamic-Adar: AA(u,v) = Σ(1/log(degree(z))) - weighted common neighbors
 * - Resource Allocation: RA(u,v) = Σ(1/degree(z)) - resource flow through common neighbors
 * - Preferential Attachment: PA(u,v) = degree(u) × degree(v) - independent degree product
 *
 * Advantages:
 * - Extremely fast: O(1) per pair (just lookup + multiply)
 * - No need to compute common neighbors
 * - Captures global network structure (degree distribution)
 * - Effective for networks with preferential attachment growth
 *
 * Disadvantages:
 * - Ignores local structure (common neighbors)
 * - May overpredict connections between hubs
 * - Less effective in networks without scale-free properties
 *
 * Use Cases:
 * - Social network friend recommendations (popular users attract more friends)
 * - Citation prediction (highly-cited papers get more citations)
 * - Collaboration networks (prolific researchers attract more collaborators)
 * - Web graphs (popular pages attract more links)
 * - Baseline for evaluating more complex link prediction methods
 *
 * Performance Characteristics:
 * - Best for: Scale-free networks with power-law degree distribution
 * - Worst for: Regular graphs or networks with homogeneous degree distribution
 * - Often combined with other methods (e.g., PA + CN hybrid scores)
 *
 * Historical Context:
 * The preferential attachment mechanism was popularized by Barabási & Albert (1999)
 * in their model of network growth. They showed that many real-world networks
 * evolve through preferential attachment, leading to scale-free degree distributions.
 *
 * References:
 * - Barabási & Albert (1999): "Emergence of scaling in random networks"
 * - Newman (2001): "Clustering and preferential attachment in growing networks"
 * - Liben-Nowell & Kleinberg (2007): "The link-prediction problem for social networks"
 * - Lü & Zhou (2011): "Link prediction in complex networks: A survey"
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

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_preferential_attachment);
PG_FUNCTION_INFO_V1(pdb_preferential_attachment_pairs);

/*
 * Get degree (number of neighbors) of a node
 */
static int32
get_degree(int64 node_id, bool outgoing, bool incoming)
{
    StringInfoData query;
    int ret;
    int gid = get_current_graph_id();

    /* With both directions asked for, the degree is the count of distinct
     * neighbors GraphView reads from the graph store, which answers
     * undirected.  One direction, or no graph store, takes the SQL below. */
    if (outgoing && incoming)
    {
        GraphView *gv = graphview_default();
        if (gv != NULL)
        {
            int32 nc = 0;
            (void) graphview_get_distinct_neighbors(gv, node_id, &nc);
            return nc;
        }
    }

    initStringInfo(&query);

    if (outgoing && incoming) {
        appendStringInfoString(&query,
            "SELECT COUNT(DISTINCT e.to_node) "
            "FROM pdb_edges_undirected e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfo(&query,
            "WHERE e.from_node = " INT64_FORMAT,
            node_id);
    } else if (outgoing) {
        appendStringInfoString(&query,
            "SELECT COUNT(DISTINCT e.to_node) FROM pdb_edges e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfo(&query,
            "WHERE e.from_node = " INT64_FORMAT,
            node_id);
    } else if (incoming) {
        appendStringInfoString(&query,
            "SELECT COUNT(DISTINCT e.from_node) FROM pdb_edges e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfo(&query,
            "WHERE e.to_node = " INT64_FORMAT,
            node_id);
    } else {
        elog(ERROR, "At least one direction must be true");
    }

    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret != SPI_OK_SELECT)
        elog(ERROR, "SPI_execute failed");

    if (SPI_processed > 0) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[0];
        return (int32) DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    return 0;
}

/*
 * pdb_preferential_attachment
 *
 * Compute Preferential Attachment score between two nodes.
 * Higher score = nodes with higher degrees = higher likelihood of connection.
 *
 * Parameters:
 *   node1_id: First node ID
 *   node2_id: Second node ID
 *   direction: 'both' (default), 'outgoing', or 'incoming'
 *
 * Returns:
 *   Preferential Attachment score (BIGINT, degree product)
 *
 * Examples:
 *   -- Basic preferential attachment
 *   SELECT pdb_preferential_attachment(1, 34);
 *   -- Returns: degree(1) × degree(34)
 *
 *   -- Outgoing edges only
 *   SELECT pdb_preferential_attachment(1, 34, 'outgoing');
 *
 *   -- Compare with other link prediction methods
 *   SELECT
 *     pdb_common_neighbors(1, 34) AS cn,
 *     pdb_adamic_adar(1, 34) AS aa,
 *     pdb_resource_allocation(1, 34) AS ra,
 *     pdb_preferential_attachment(1, 34) AS pa;
 *
 * Use Cases:
 *   - Social network friend recommendations
 *   - Citation prediction in academic networks
 *   - Collaboration network link prediction
 *   - Baseline for evaluating complex link prediction methods
 */
Datum
pdb_preferential_attachment(PG_FUNCTION_ARGS)
{
    int64 node1_id;
    int64 node2_id;
    text *direction_text;
    char *direction;
    bool outgoing = true;
    bool incoming = true;

    int32 degree1;
    int32 degree2;
    int64 score;

    /* Get parameters */
    node1_id = PG_GETARG_INT64(0);
    node2_id = PG_GETARG_INT64(1);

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

    /* Same node */
    if (node1_id == node2_id) {
        PG_RETURN_INT64(0);
    }

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get degrees */
    degree1 = get_degree(node1_id, outgoing, incoming);
    degree2 = get_degree(node2_id, outgoing, incoming);

    /* Compute Preferential Attachment score: degree(u) × degree(v) */
    score = (int64)degree1 * (int64)degree2;

    SPI_finish();

    PG_RETURN_INT64(score);
}

/*
 * pdb_preferential_attachment_pairs
 *
 * Compute Preferential Attachment scores for all pairs (bulk link prediction).
 *
 * Parameters:
 *   node_ids: Array of node IDs
 *   direction: 'both' (default), 'outgoing', or 'incoming'
 *   min_score: Minimum score to return (default 0)
 *
 * Returns:
 *   TABLE (node1_id BIGINT, node2_id BIGINT, score BIGINT)
 *
 * Examples:
 *   -- Find all high-degree pair candidates
 *   SELECT * FROM pdb_preferential_attachment_pairs(
 *     ARRAY[1,2,3,4,5,6,7,8,9,10]
 *   ) WHERE score > 100
 *   ORDER BY score DESC
 *   LIMIT 20;
 *
 *   -- Compare link prediction methods for same node set
 *   WITH nodes AS (SELECT ARRAY[1,2,3,4,5] AS arr)
 *   SELECT
 *     'Common Neighbors' AS method,
 *     node1_id, node2_id, score::real
 *   FROM nodes, pdb_common_neighbors_pairs(arr)
 *   UNION ALL
 *   SELECT
 *     'Preferential Attachment' AS method,
 *     node1_id, node2_id, score::real
 *   FROM nodes, pdb_preferential_attachment_pairs(arr)
 *   ORDER BY method, score DESC;
 */
Datum
pdb_preferential_attachment_pairs(PG_FUNCTION_ARGS)
{
    ArrayType *node_array;
    int64 *node_ids;
    int32 node_count;
    text *direction_text;
    char *direction = "both";
    int64 min_score;
    bool outgoing = true;
    bool incoming = true;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    int32 *degrees;
    int i, j;

    /* Get parameters */
    if (PG_ARGISNULL(0))
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("node_ids array cannot be NULL")));

    node_array = PG_GETARG_ARRAYTYPE_P(0);
    node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);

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

    /* Get min_score */
    min_score = PG_ARGISNULL(2) ? 0 : PG_GETARG_INT64(2);

    if (node_count < 2)
        PDB_SRF_RETURN_EMPTY();

    /* Set up return tuple */
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(3);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node1_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "node2_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "score", INT8OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Fetch degrees for all nodes (cache for efficiency) */
    degrees = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    for (i = 0; i < node_count; i++) {
        degrees[i] = get_degree(node_ids[i], outgoing, incoming);
    }

    /* Compute Preferential Attachment for all pairs */
    for (i = 0; i < node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = i + 1; j < node_count; j++) {
            int64 score;
            Datum values[3];
            bool nulls[3] = {false, false, false};

            /* Compute score: degree(i) × degree(j) */
            score = (int64)degrees[i] * (int64)degrees[j];

            /* Only return pairs above threshold */
            if (score >= min_score) {
                values[0] = Int64GetDatum(node_ids[i]);
                values[1] = Int64GetDatum(node_ids[j]);
                values[2] = Int64GetDatum(score);

                tuplestore_putvalues(tupstore, tupdesc, values, nulls);
            }
        }
    }

    /* Cleanup */
    pfree(degrees);

    SPI_finish();

    PG_RETURN_VOID();
}
