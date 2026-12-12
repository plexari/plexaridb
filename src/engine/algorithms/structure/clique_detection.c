/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Clique Detection (Bron-Kerbosch Algorithm)
 * ===========================================
 * Find maximal cliques in undirected graphs.
 *
 * A clique is a subset of vertices where every pair is connected by an edge.
 * A maximal clique is a clique that cannot be extended by adding more vertices.
 * The maximum clique is the largest clique in the graph.
 *
 * Clique Number ω(G):
 *   The size of the maximum clique in graph G.
 *   Important bound: χ(G) ≥ ω(G) (chromatic number ≥ clique number)
 *
 * Bron-Kerbosch Algorithm:
 *   Classic algorithm for enumerating all maximal cliques.
 *   Uses recursive backtracking with three sets:
 *   - R: Current clique being constructed
 *   - P: Candidate vertices that can extend R
 *   - X: Already processed vertices (excluded)
 *
 * Pivot Optimization:
 *   Choose pivot vertex u from P ∪ X to minimize branching.
 *   Only recurse on vertices not adjacent to pivot.
 *   Significantly improves performance in practice.
 *
 * Applications:
 *   1. Social Networks: Find tightly-knit communities/friend groups
 *   2. Bioinformatics: Protein interaction networks, gene clustering
 *   3. Recommendation Systems: Product bundles, content clusters
 *   4. Network Analysis: Dense subgraph detection
 *   5. Code Analysis: Function call cliques, dependency clusters
 *   6. Scheduling: Resource allocation, task grouping
 *   7. Market Basket Analysis: Frequently co-purchased items
 *   8. Telecommunications: Frequency assignment
 *
 * Real-World Examples:
 *   - Facebook: Friend groups where everyone knows everyone
 *   - LinkedIn: Professional cliques, skill clusters
 *   - Scientific collaboration: Research teams
 *   - E-commerce: Product bundles (often bought together)
 *   - Biology: Protein complexes, metabolic pathways
 *
 * Relationship to Graph Coloring:
 *   - Chromatic number χ(G) ≥ ω(G) (clique number)
 *   - Perfect graphs: χ(G) = ω(G) for all induced subgraphs
 *   - Clique cover number = chromatic number of complement graph
 *
 * Computational Complexity:
 *   - Finding maximum clique: NP-complete
 *   - Bron-Kerbosch: O(3^(n/3)) worst case
 *   - Degeneracy ordering: O(d * n * 3^(d/3)) where d = degeneracy
 *   - In practice: Fast for sparse graphs with small degeneracy
 *
 * Special Cases:
 *   - Complete graph K(n): Single clique of size n
 *   - Tree: Maximum clique size = 2 (edges)
 *   - Bipartite graph: Maximum clique size = 2
 *   - Planar graph: Maximum clique size ≤ 4
 *
 * References:
 *   - Bron & Kerbosch (1973): "Algorithm 457: finding all cliques"
 *   - Tomita et al. (2006): "The worst-case time complexity"
 *   - Eppstein et al. (2010): "Listing all maximal cliques"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "utils/hsearch.h"
#include "executor/spi.h"
#include <string.h>
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include <string.h>
#include "pdb_args.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_find_cliques);
PG_FUNCTION_INFO_V1(pdb_maximum_clique_size);

/* pdb_find_cliques' default for its max_cliques parameter: the most
 * cliques it lists, with a NOTICE when there were more. */
#define FIND_CLIQUES_DEFAULT_CAP 10000

/* Clique structure for storing results */
typedef struct {
    int64 *vertices;
    int32 size;
} Clique;

/*
 * State for clique enumeration.  Listing (cliques != NULL): each maximal
 * clique is stored, up to max_cliques, and `truncated` says more were left.
 * Sizing (cliques == NULL): nothing is stored and there is no cap -- the
 * largest clique seen is kept in `best`, and a branch that cannot beat it
 * (|R| + |P| <= best) is not searched.
 */
typedef struct {
    int64 *node_ids;
    int32 node_count;
    bool **adjacency;  /* Adjacency matrix */
    Clique *cliques;
    int32 clique_count;
    int32 max_cliques;
    bool truncated;    /* listing: a maximal clique past the cap was found */
    int32 best;        /* sizing: the largest maximal clique so far */
} CliqueState;

/*
 * The undirected adjacency matrix over node_ids, for constant-time
 * neighbour tests.  A self-loop is left out.
 */
static bool **
build_adjacency_matrix(int64 *node_ids, int32 node_count)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    bool **adj;
    int i, j;
    StringInfoData query;
    int ret;

    /* Allocate matrix */
    adj = (bool **) palloc_extended(node_count * sizeof(bool *), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        adj[i] = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE);
        for (j = 0; j < node_count; j++)
            adj[i][j] = false;
    }

    /* When graphview_default() says the store answers the caller's
     * snapshot, fill the matrix from its neighbour lists and a hash of the
     * node ids, without the SQL edge read and its linear id search. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("clique_detection", reads, lengthof(reads));
    if (gv != NULL)
    {
        HASHCTL hash_ctl;
        HTAB *id_to_index;
        bool found;

        memset(&hash_ctl, 0, sizeof(hash_ctl));
        hash_ctl.keysize = sizeof(int64);
        hash_ctl.entrysize = 2 * sizeof(int64);
        hash_ctl.hcxt = CurrentMemoryContext;
        id_to_index = hash_create("clique_id_to_index", node_count, &hash_ctl,
                                  HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        for (i = 0; i < node_count; i++)
        {
            int64 *ent = (int64 *) hash_search(id_to_index, &node_ids[i],
                                               HASH_ENTER, &found);
            if (!found) ent[1] = i;
        }

        for (i = 0; i < node_count; i++)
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
                    adj[i][idx] = true;
                    adj[idx][i] = true;
                }
            }
        }

        hash_destroy(id_to_index);
        /* A vertex is not its own neighbour: a self-loop would put it in
         * its own candidate set. */
        for (i = 0; i < node_count; i++)
            adj[i][i] = false;
        return adj;
    }
    }  /* end GraphView gv scope */

    /* Query all edges */
    int _gid = get_current_graph_id();
    initStringInfo(&query);
    appendStringInfoString(&query,
        "SELECT e.from_node, e.to_node FROM pdb_edges e ");
    pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, _gid);

    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch edges");

    /* Fill adjacency matrix (undirected) */
    for (i = 0; i < SPI_processed; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        int64 from_node = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        int64 to_node = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));

        /* Find indices */
        int from_idx = -1, to_idx = -1;
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < node_count; j++) {
            if (node_ids[j] == from_node) from_idx = j;
            if (node_ids[j] == to_node) to_idx = j;
        }

        if (from_idx >= 0 && to_idx >= 0 && from_idx != to_idx) {
            adj[from_idx][to_idx] = true;
            adj[to_idx][from_idx] = true;  /* Undirected */
        }
    }

    return adj;
}

/*
 * Check if all vertices in set are pairwise adjacent
 */
static __attribute__((unused)) bool
is_clique(CliqueState *state, int32 *vertices, int32 size)
{
    int i, j;

    for (i = 0; i < size; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = i + 1; j < size; j++) {
            if (!state->adjacency[vertices[i]][vertices[j]])
                return false;
        }
    }
    return true;
}

/*
 * Bron-Kerbosch algorithm for finding all maximal cliques
 */
static void
bron_kerbosch(CliqueState *state,
              int32 *R, int32 R_size,
              int32 *P, int32 P_size,
              int32 *X, int32 X_size)
{
    int i, j;

    /* Check for interruption */
    CHECK_FOR_INTERRUPTS();

    /* one frame per clique member: an ordinary error past the stack's limit */
    check_stack_depth();
    /* Sizing: a branch whose clique cannot grow past the best one found
     * is not searched. */
    if (state->cliques == NULL && R_size + P_size <= state->best)
        return;

    /* Listing: stop once the cap is reached (truncated says so). */
    if (state->cliques != NULL && state->truncated)
        return;

    /* Base case: P and X are empty */
    if (P_size == 0 && X_size == 0) {
        /* R is a maximal clique */
        if (R_size > 0 && state->cliques == NULL) {
            if (R_size > state->best)
                state->best = R_size;
        }
        else if (R_size > 0 && state->clique_count >= state->max_cliques) {
            state->truncated = true;
        }
        else if (R_size > 0) {
            Clique *clique = &state->cliques[state->clique_count];
            clique->vertices = (int64 *) palloc_extended(R_size * sizeof(int64), MCXT_ALLOC_HUGE);
            clique->size = R_size;
            for (i = 0; i < R_size; i++)
                clique->vertices[i] = state->node_ids[R[i]];
            state->clique_count++;
        }
        return;
    }

    /* Choose pivot vertex u from P ∪ X with most neighbors in P */
    int32 pivot = -1;
    int32 max_neighbors = -1;

    for (i = 0; i < P_size; i++) {
        int neighbors = 0;
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < P_size; j++) {
            if (state->adjacency[P[i]][P[j]])
                neighbors++;
        }
        if (neighbors > max_neighbors) {
            max_neighbors = neighbors;
            pivot = P[i];
        }
    }

    for (i = 0; i < X_size; i++) {
        int neighbors = 0;
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < P_size; j++) {
            if (state->adjacency[X[i]][P[j]])
                neighbors++;
        }
        if (neighbors > max_neighbors) {
            max_neighbors = neighbors;
            pivot = X[i];
        }
    }

    /* Allocate temporary sets.  The child moves each candidate it takes
     * from its P to its X, so its X needs room for both. */
    int32 *new_R = (int32 *) palloc_extended((R_size + 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    int32 *new_P = (int32 *) palloc_extended(P_size * sizeof(int32), MCXT_ALLOC_HUGE);
    int32 *new_X = (int32 *) palloc_extended((X_size + P_size + 1) * sizeof(int32), MCXT_ALLOC_HUGE);

    /* Copy R */
    for (i = 0; i < R_size; i++)
        new_R[i] = R[i];

    /* Process vertices in P \ N(pivot), from a copy: each one processed
     * leaves P, so P shrinks under the loop. */
    int32 *P_copy = (int32 *) palloc_extended(P_size * sizeof(int32), MCXT_ALLOC_HUGE);
    int32 candidates = P_size;
    for (i = 0; i < P_size; i++)
        P_copy[i] = P[i];

    for (i = 0; i < candidates; i++) {
        int32 v = P_copy[i];

        /* Skip if v is neighbor of pivot */
        if (pivot >= 0 && state->adjacency[v][pivot])
            continue;

        /* new_R = R ∪ {v} */
        new_R[R_size] = v;

        /* new_P = P ∩ N(v) */
        int new_P_size = 0;
        for (j = 0; j < P_size; j++) {
            if (state->adjacency[v][P[j]])
                new_P[new_P_size++] = P[j];
        }

        /* new_X = X ∩ N(v) */
        int new_X_size = 0;
        for (j = 0; j < X_size; j++) {
            if (state->adjacency[v][X[j]])
                new_X[new_X_size++] = X[j];
        }

        /* Recurse */
        bron_kerbosch(state, new_R, R_size + 1, new_P, new_P_size, new_X, new_X_size);

        /* Move v from P to X.  P has shrunk since P_copy was taken, so v
         * is found by value, not at position i. */
        for (j = 0; j < P_size && P[j] != v; j++)
            ;
        for (; j < P_size - 1; j++)
            P[j] = P[j + 1];
        P_size--;

        /* Add v to X */
        X[X_size++] = v;
    }

    /* Cleanup */
    pfree(new_R);
    pfree(new_P);
    pfree(new_X);
    pfree(P_copy);
}

/*
 * pdb_find_cliques
 *
 * Find all maximal cliques using Bron-Kerbosch algorithm.
 *
 * Parameters:
 *   node_ids: Nodes to consider (NULL = all nodes) (BIGINT[])
 *   max_cliques: Maximum cliques to return (default 10000; a NOTICE says
 *                when the graph has more and the list is partial) (INTEGER)
 *
 * Returns:
 *   TABLE (clique_id INTEGER, vertices BIGINT[])
 *   - clique_id: Unique identifier for each clique (1-indexed)
 *   - vertices: Array of node IDs in the clique
 */
Datum
pdb_find_cliques(PG_FUNCTION_ARGS)
{
    ArrayType *node_array = NULL;
    int64 *node_ids = NULL;
    int32 node_count;
    int32 max_cliques = PG_ARGISNULL(1) ? FIND_CLIQUES_DEFAULT_CAP : PG_GETARG_INT32(1);
    int i;
    int ret;

    CliqueState state;
    int32 *R, *P, *X;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get node list */
    if (!PG_ARGISNULL(0)) {
        node_array = PG_GETARG_ARRAYTYPE_P(0);
        node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);
    } else {
        /* Get all nodes from pdb_nodes */
        {
            int _gid2 = get_current_graph_id();
            StringInfoData _nq;
            initStringInfo(&_nq);
            appendStringInfoString(&_nq,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&_nq, "n", PDB_SCOPE_NODE, _gid2);
            appendStringInfoString(&_nq,
                "ORDER BY n.node_id");
            ret = SPI_execute(_nq.data, true, 0);
            pfree(_nq.data);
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

    /* Initialize state */
    state.node_ids = node_ids;
    state.node_count = node_count;
    state.adjacency = build_adjacency_matrix(node_ids, node_count);
    if (max_cliques < 1)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("pdb_find_cliques: max_cliques must be at least 1")));
    state.cliques = (Clique *) palloc_extended(max_cliques * sizeof(Clique), MCXT_ALLOC_HUGE);
    state.clique_count = 0;
    state.max_cliques = max_cliques;
    state.truncated = false;
    state.best = 0;

    /* Initialize sets for Bron-Kerbosch */
    R = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    P = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    X = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    /* P = all vertices, R = X = empty */
    for (i = 0; i < node_count; i++)
        P[i] = i;

    /* Run Bron-Kerbosch */
    bron_kerbosch(&state, R, 0, P, node_count, X, 0);
    if (state.truncated)
        ereport(NOTICE,
                (errmsg("pdb_find_cliques: stopped at max_cliques (%d); the graph has more maximal cliques, and the list is partial",
                        max_cliques),
                 errhint("Pass a larger max_cliques to list them all.")));

    /* Set up return tuple */
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "clique_id", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "vertices", INT8ARRAYOID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Output results */
    for (i = 0; i < state.clique_count; i++) {
        Datum values[2];
        bool nulls[2] = {false, false};
        ArrayType *arr;
        Datum *vertex_datums;
        int j;
        CHECK_FOR_INTERRUPTS();

        values[0] = Int32GetDatum(i + 1);  /* clique_id (1-indexed) */

        /* Convert vertices to Datum array */
        vertex_datums = (Datum *) palloc_extended(state.cliques[i].size * sizeof(Datum), MCXT_ALLOC_HUGE);
        for (j = 0; j < state.cliques[i].size; j++)
            vertex_datums[j] = Int64GetDatum(state.cliques[i].vertices[j]);

        /* Build array of vertices */
        arr = construct_array(vertex_datums,
                              state.cliques[i].size,
                              INT8OID,
                              sizeof(int64), FLOAT8PASSBYVAL, TYPALIGN_DOUBLE);
        values[1] = PointerGetDatum(arr);

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);

        pfree(vertex_datums);
    }

    /* Cleanup */
    for (i = 0; i < node_count; i++)
        pfree(state.adjacency[i]);
    pfree(state.adjacency);
    pfree(state.cliques);
    pfree(R);
    pfree(P);
    pfree(X);

    SPI_finish();

    PG_RETURN_VOID();
}

/*
 * pdb_maximum_clique_size
 *
 * Find the clique number ω(G) - size of largest clique.
 *
 * Parameters:
 *   node_ids: Nodes to consider (NULL = all nodes) (BIGINT[])
 *
 * Returns:
 *   INTEGER - Size of maximum clique (clique number ω(G))
 *
 * Note: Lower bound for chromatic number: χ(G) ≥ ω(G)
 */
Datum
pdb_maximum_clique_size(PG_FUNCTION_ARGS)
{
    ArrayType *node_array = NULL;
    int64 *node_ids = NULL;
    int32 node_count;
    int i;
    int ret;

    CliqueState state;
    int32 *R, *P, *X;
    int32 max_size = 0;

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get node list */
    if (!PG_ARGISNULL(0)) {
        node_array = PG_GETARG_ARRAYTYPE_P(0);
        node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);
    } else {
        /* Get all nodes from pdb_nodes */
        {
            int _gid2 = get_current_graph_id();
            StringInfoData _nq;
            initStringInfo(&_nq);
            appendStringInfoString(&_nq,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&_nq, "n", PDB_SCOPE_NODE, _gid2);
            appendStringInfoString(&_nq,
                "ORDER BY n.node_id");
            ret = SPI_execute(_nq.data, true, 0);
            pfree(_nq.data);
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
        PG_RETURN_INT32(0);
    }

    /* Initialize state: sizing -- no clique is stored and nothing caps
     * the search, so the answer is the maximum, never the maximum of a
     * truncated list. */
    memset(&state, 0, sizeof(state));
    state.node_ids = node_ids;
    state.node_count = node_count;
    state.adjacency = build_adjacency_matrix(node_ids, node_count);
    state.cliques = NULL;
    state.best = 0;

    /* Initialize sets for Bron-Kerbosch */
    R = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    P = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    X = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    for (i = 0; i < node_count; i++)
        P[i] = i;

    /* Run Bron-Kerbosch */
    bron_kerbosch(&state, R, 0, P, node_count, X, 0);

    max_size = state.best;

    /* Cleanup */
    for (i = 0; i < node_count; i++)
        pfree(state.adjacency[i]);
    pfree(state.adjacency);
    pfree(R);
    pfree(P);
    pfree(X);

    SPI_finish();

    PG_RETURN_INT32(max_size);
}
