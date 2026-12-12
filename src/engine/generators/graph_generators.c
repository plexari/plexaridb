/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Generators
 * =================
 * Generate random graphs for testing and benchmarking.
 *
 * Provides several common random graph models:
 * - Erdos-Renyi (G(n,p)): each edge with independent probability p
 * - Complete graph (K_n): all possible edges
 * - Path graph (P_n): linear chain
 * - Star graph (S_n): central hub connected to all others
 * - Cycle graph (C_n): single cycle
 *
 * Use Cases:
 * - Testing graph algorithms
 * - Performance benchmarking
 * - Generating null models for statistical comparison
 * - Creating example graphs for demonstrations
 *
 * References:
 * - Erdos & Renyi (1959): "On random graphs"
 * - Gilbert (1959): "Random graphs"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "plexaridb.h"
#include <stdlib.h>

PG_FUNCTION_INFO_V1(pdb_generate_random_graph);
PG_FUNCTION_INFO_V1(pdb_generate_complete_graph);
PG_FUNCTION_INFO_V1(pdb_generate_path_graph);
PG_FUNCTION_INFO_V1(pdb_generate_star_graph);
PG_FUNCTION_INFO_V1(pdb_generate_cycle_graph);

/* A linear congruential generator returning 15 bits: the same seed always
 * produces the same graph. */
static uint32
gen_rand(uint32 *state)
{
    *state = *state * 1103515245 + 12345;
    return (*state >> 16) & 0x7FFF;
}

/*
 * Delete every node and relationship of the current graph through SPI, so a
 * generator starts from an empty graph.
 *
 * Multi-graph safety: both DELETEs carry a graph_id filter, so only the
 * current graph is cleared.  An unfiltered DELETE would wipe every graph
 * in the database.
 */
static void
clear_graph(void)
{
    StringInfoData q;
    int gid = get_current_graph_id();

    initStringInfo(&q);
    /* pdb-edge-delete-ok: clear_graph() resets the CURRENT graph before a
     * generator writes a synthetic one. Wiping it is the caller's explicit
     * intent; generators are not run against graphs holding real data. */
    appendStringInfo(&q,
        "DELETE FROM pdb_edges WHERE graph_id = %d", gid);
    SPI_execute(q.data, false, 0);
    pfree(q.data);

    initStringInfo(&q);
    appendStringInfo(&q,
        "DELETE FROM pdb_nodes WHERE graph_id = %d", gid);
    SPI_execute(q.data, false, 0);
    pfree(q.data);

    /* Do NOT restart the global edge sequence — it's shared across graphs. */
}

static void
insert_node(int32 id)
{
    char buf[256];
    snprintf(buf, sizeof(buf),
        "INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (%d, 'generated', ARRAY['generated']::text[])",
        id);
    SPI_execute(buf, false, 0);
}

static void
insert_edge(int32 from, int32 to)
{
    char buf[256];
    snprintf(buf, sizeof(buf),
        "INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) "
        "VALUES (pdb_next_edge_id(), %d, %d, 'generated')",
        from, to);
    SPI_execute(buf, false, 0);
}

/*
 * pdb_generate_random_graph
 *
 * Generate an Erdos-Renyi G(n,p) random graph.
 *
 * Parameters:
 *   n: number of nodes
 *   p: edge probability (0.0 to 1.0)
 *   seed: random seed (default 42)
 *
 * Returns:
 *   INTEGER - number of edges created
 */
Datum
pdb_generate_random_graph(PG_FUNCTION_ARGS)
{
    int32 n = PG_GETARG_INT32(0);
    float8 p = PG_GETARG_FLOAT8(1);
    uint32 seed = PG_NARGS() > 2 ? (uint32) PG_GETARG_INT32(2) : 42;
    int32 edge_count = 0;
    int i, j;

    if (n < 1 || n > 100000)
        elog(ERROR, "n must be between 1 and 100000");
    if (p < 0.0 || p > 1.0)
        elog(ERROR, "p must be between 0.0 and 1.0");

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Prevent nextval() errors in parallel workers */
    pdb_disable_parallel_for_nextval();

    clear_graph();

    for (i = 1; i <= n; i++) {
        insert_node(i);
        if (i % 1000 == 0) CHECK_FOR_INTERRUPTS();
    }

    for (i = 1; i <= n; i++) {
        for (j = i + 1; j <= n; j++) {
            float8 r = (float8) gen_rand(&seed) / 32767.0;
            if (r < p) {
                insert_edge(i, j);
                edge_count++;
            }
        }
        if (i % 100 == 0) CHECK_FOR_INTERRUPTS();
    }

    SPI_finish();

    PG_RETURN_INT32(edge_count);
}

/*
 * pdb_generate_complete_graph
 *
 * Generate a complete graph K_n.
 *
 * Parameters:
 *   n: number of nodes
 *
 * Returns:
 *   INTEGER - number of edges created (n*(n-1)/2)
 */
Datum
pdb_generate_complete_graph(PG_FUNCTION_ARGS)
{
    int32 n = PG_GETARG_INT32(0);
    int32 edge_count = 0;
    int i, j;

    if (n < 1 || n > 1000)
        elog(ERROR, "n must be between 1 and 1000 for complete graphs");

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Prevent nextval() errors in parallel workers */
    pdb_disable_parallel_for_nextval();

    clear_graph();

    for (i = 1; i <= n; i++)
        insert_node(i);

    for (i = 1; i <= n; i++) {
        for (j = i + 1; j <= n; j++) {
            insert_edge(i, j);
            edge_count++;
        }
        if (i % 100 == 0) CHECK_FOR_INTERRUPTS();
    }

    SPI_finish();

    PG_RETURN_INT32(edge_count);
}

/*
 * pdb_generate_path_graph
 *
 * Generate a path graph P_n (linear chain).
 *
 * Parameters:
 *   n: number of nodes
 *
 * Returns:
 *   INTEGER - number of edges created (n-1)
 */
Datum
pdb_generate_path_graph(PG_FUNCTION_ARGS)
{
    int32 n = PG_GETARG_INT32(0);
    int32 edge_count = 0;
    int i;

    if (n < 1 || n > 1000000)
        elog(ERROR, "n must be between 1 and 1000000");

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Prevent nextval() errors in parallel workers */
    pdb_disable_parallel_for_nextval();

    clear_graph();

    for (i = 1; i <= n; i++) {
        insert_node(i);
        if (i % 1000 == 0) CHECK_FOR_INTERRUPTS();
    }

    for (i = 1; i < n; i++) {
        insert_edge(i, i + 1);
        edge_count++;
        if (i % 1000 == 0) CHECK_FOR_INTERRUPTS();
    }

    SPI_finish();

    PG_RETURN_INT32(edge_count);
}

/*
 * pdb_generate_star_graph
 *
 * Generate a star graph S_n (node 1 connected to all others).
 *
 * Parameters:
 *   n: total number of nodes (center + leaves)
 *
 * Returns:
 *   INTEGER - number of edges created (n-1)
 */
Datum
pdb_generate_star_graph(PG_FUNCTION_ARGS)
{
    int32 n = PG_GETARG_INT32(0);
    int32 edge_count = 0;
    int i;

    if (n < 1 || n > 1000000)
        elog(ERROR, "n must be between 1 and 1000000");

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Prevent nextval() errors in parallel workers */
    pdb_disable_parallel_for_nextval();

    clear_graph();

    for (i = 1; i <= n; i++) {
        insert_node(i);
        if (i % 1000 == 0) CHECK_FOR_INTERRUPTS();
    }

    for (i = 2; i <= n; i++) {
        insert_edge(1, i);
        edge_count++;
        if (i % 1000 == 0) CHECK_FOR_INTERRUPTS();
    }

    SPI_finish();

    PG_RETURN_INT32(edge_count);
}

/*
 * pdb_generate_cycle_graph
 *
 * Generate a cycle graph C_n.
 *
 * Parameters:
 *   n: number of nodes (must be >= 3)
 *
 * Returns:
 *   INTEGER - number of edges created (n)
 */
Datum
pdb_generate_cycle_graph(PG_FUNCTION_ARGS)
{
    int32 n = PG_GETARG_INT32(0);
    int32 edge_count = 0;
    int i;

    if (n < 3 || n > 1000000)
        elog(ERROR, "n must be between 3 and 1000000");

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Prevent nextval() errors in parallel workers */
    pdb_disable_parallel_for_nextval();

    clear_graph();

    for (i = 1; i <= n; i++) {
        insert_node(i);
        if (i % 1000 == 0) CHECK_FOR_INTERRUPTS();
    }

    for (i = 1; i < n; i++) {
        insert_edge(i, i + 1);
        edge_count++;
    }
    /* Close the cycle */
    insert_edge(n, 1);
    edge_count++;

    SPI_finish();

    PG_RETURN_INT32(edge_count);
}
