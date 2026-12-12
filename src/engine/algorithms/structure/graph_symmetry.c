/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Symmetry
 * ==============
 * Analyze symmetry and automorphism properties of graphs.
 *
 * Provides:
 * - Orbit partition: group nodes by structural equivalence (automorphism orbits)
 * - Symmetry measure: quantify overall graph symmetry
 *
 * Symmetric graphs have nodes that are structurally interchangeable.
 * This is important for understanding redundancy and regularity.
 *
 * Use Cases:
 * - Identifying structurally equivalent nodes
 * - Measuring network regularity
 * - Graph classification
 *
 * References:
 * - McKay & Piperno (2014): "Practical graph isomorphism, II"
 * - Tinhofer (1991): "A note on compact graphs"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "lib/stringinfo.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */
#include <math.h>
#include <string.h>

PG_FUNCTION_INFO_V1(pdb_orbit_partition);
PG_FUNCTION_INFO_V1(pdb_symmetry_measure);

/*
 * pdb_orbit_partition
 *
 * Compute the orbit partition: group nodes that are in the same
 * automorphism orbit (structurally equivalent positions).
 *
 * Uses iterated degree refinement (similar to color refinement /
 * Weisfeiler-Leman) to approximate orbits.
 *
 * Returns (node_id, orbit_id, orbit_size).
 */
Datum
pdb_orbit_partition(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  orbit_id;
        int32  orbit_size;
    } OrbitEntry;

    typedef struct {
        OrbitEntry *entries;
        int count;
        int call_idx;
    } OrbitState;

    OrbitState *ostate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j, iter;

        funcctx = SRF_FIRSTCALL_INIT();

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
                elog(ERROR, "orbit: failed to load nodes");
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        int32 *degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_orbit_partition");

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
                elog(ERROR, "orbit: failed to load edges");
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
                degrees[fi]++;
                degrees[ti]++;
            }
        }

        SPI_finish();

        /* Color refinement to approximate orbits */
        /* Initial color = degree */
        int32 *colors = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
        int32 *new_colors = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++)
            colors[i] = degrees[i];

        /* Iterate: refine colors based on multiset of neighbor colors */
        for (iter = 0; iter < 10; iter++) {
            bool changed = false;

            /* For each node, compute hash of sorted neighbor colors */
            for (i = 0; i < n; i++) {
                /* Collect neighbor colors */
                int32 *nbr_colors = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
                CHECK_FOR_INTERRUPTS();
                int nbr_count = 0;
                for (j = 0; j < n; j++) {
                    if (adj[i * n + j])
                        nbr_colors[nbr_count++] = colors[j];
                }
                /* Sort */
                {
                    int a, b;
                    for (a = 0; a < nbr_count - 1; a++) {
                        CHECK_FOR_INTERRUPTS();
                        for (b = a + 1; b < nbr_count; b++) {
                            if (nbr_colors[b] < nbr_colors[a]) {
                                int32 tmp = nbr_colors[a];
                                nbr_colors[a] = nbr_colors[b];
                                nbr_colors[b] = tmp;
                            }
                        }
                    }
                }
                /* Hash: combine own color with neighbor color multiset */
                int32 h = colors[i] * 31;
                for (j = 0; j < nbr_count; j++)
                    h = h * 37 + nbr_colors[j];
                new_colors[i] = h;
                pfree(nbr_colors);
            }

            /* Normalize colors to compact range */
            int32 *unique = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
            int num_unique = 0;
            for (i = 0; i < n; i++) {
                bool found = false;
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < num_unique; j++) {
                    if (unique[j] == new_colors[i]) {
                        found = true;
                        break;
                    }
                }
                if (!found)
                    unique[num_unique++] = new_colors[i];
            }
            /* Sort unique values */
            for (i = 0; i < num_unique - 1; i++) {
                CHECK_FOR_INTERRUPTS();
                for (j = i + 1; j < num_unique; j++) {
                    if (unique[j] < unique[i]) {
                        int32 tmp = unique[i];
                        unique[i] = unique[j];
                        unique[j] = tmp;
                    }
                }
            }
            /* Map to 1..num_unique */
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < num_unique; j++) {
                    if (unique[j] == new_colors[i]) {
                        new_colors[i] = j + 1;
                        break;
                    }
                }
            }

            for (i = 0; i < n; i++) {
                if (new_colors[i] != colors[i]) changed = true;
                colors[i] = new_colors[i];
            }
            pfree(unique);

            if (!changed) break;
        }

        /* Compute orbit sizes */
        int32 max_orbit = 0;
        for (i = 0; i < n; i++) {
            if (colors[i] > max_orbit) max_orbit = colors[i];
        }
        int *orbit_sizes = palloc_extended((max_orbit + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < n; i++)
            orbit_sizes[colors[i]]++;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        ostate = palloc(sizeof(OrbitState));
        ostate->entries = palloc_extended(n * sizeof(OrbitEntry), MCXT_ALLOC_HUGE);
        ostate->count = n;
        ostate->call_idx = 0;

        for (i = 0; i < n; i++) {
            ostate->entries[i].node_id = node_ids[i];
            ostate->entries[i].orbit_id = colors[i];
            ostate->entries[i].orbit_size = orbit_sizes[colors[i]];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = ostate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    ostate = (OrbitState *) funcctx->user_fctx;

    if (ostate->call_idx < ostate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = ostate->call_idx++;

        values[0] = Int64GetDatum(ostate->entries[idx].node_id);
        values[1] = Int32GetDatum(ostate->entries[idx].orbit_id);
        values[2] = Int32GetDatum(ostate->entries[idx].orbit_size);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_symmetry_measure
 *
 * Quantify the overall symmetry of the graph.
 *
 * Returns (num_orbits, max_orbit_size, symmetry_ratio, regularity).
 * The orbits are color refinement classes, which can be coarser than the
 * true automorphism orbits.
 * symmetry_ratio: n / num_orbits (higher = more symmetric)
 * regularity: 1 / num_orbits, so 1.0 when refinement leaves one class, as
 * it does for every regular graph (vertex-transitive or not)
 */
Datum
pdb_symmetry_measure(PG_FUNCTION_ARGS)
{
    TupleDesc tupdesc;
    Datum values[4];
    bool nulls[4] = {false, false, false, false};
    HeapTuple tuple;
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j, iter;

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
            elog(ERROR, "symmetry: failed to load nodes");
    }

    int n = SPI_processed;
    if (n == 0) {
        SPI_finish();
        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        tupdesc = BlessTupleDesc(tupdesc);
        values[0] = Int32GetDatum(0);
        values[1] = Int32GetDatum(0);
        values[2] = Float8GetDatum(0.0);
        values[3] = Float8GetDatum(0.0);
        tuple = heap_form_tuple(tupdesc, values, nulls);
        PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
    }

    int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
    int32 *degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_symmetry_measure");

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
            elog(ERROR, "symmetry: failed to load edges");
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
            degrees[fi]++;
            degrees[ti]++;
        }
    }

    SPI_finish();

    /* Color refinement */
    int32 *colors = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
    int32 *new_colors = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
        colors[i] = degrees[i];

    for (iter = 0; iter < 10; iter++) {
        bool changed = false;

        for (i = 0; i < n; i++) {
            int32 *nbr_colors = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
            int nbr_count = 0;
            int a, b;

            CHECK_FOR_INTERRUPTS();

            for (j = 0; j < n; j++) {
                if (adj[i * n + j])
                    nbr_colors[nbr_count++] = colors[j];
            }
            for (a = 0; a < nbr_count - 1; a++) {
                CHECK_FOR_INTERRUPTS();
                for (b = a + 1; b < nbr_count; b++) {
                    if (nbr_colors[b] < nbr_colors[a]) {
                        int32 tmp = nbr_colors[a];
                        nbr_colors[a] = nbr_colors[b];
                        nbr_colors[b] = tmp;
                    }
                }
            }
            {
                int32 h = colors[i] * 31;
                for (j = 0; j < nbr_count; j++)
                    h = h * 37 + nbr_colors[j];
                new_colors[i] = h;
            }
            pfree(nbr_colors);
        }

        /* Normalize */
        {
            int32 *unique = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
            int num_unique = 0;
            for (i = 0; i < n; i++) {
                bool found = false;
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < num_unique; j++) {
                    if (unique[j] == new_colors[i]) { found = true; break; }
                }
                if (!found) unique[num_unique++] = new_colors[i];
            }
            for (i = 0; i < num_unique - 1; i++) {
                CHECK_FOR_INTERRUPTS();
                for (j = i + 1; j < num_unique; j++) {
                    if (unique[j] < unique[i]) {
                        int32 tmp = unique[i]; unique[i] = unique[j]; unique[j] = tmp;
                    }
                }
            }
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < num_unique; j++) {
                    if (unique[j] == new_colors[i]) { new_colors[i] = j + 1; break; }
                }
            }
            pfree(unique);
        }

        for (i = 0; i < n; i++) {
            if (new_colors[i] != colors[i]) changed = true;
            colors[i] = new_colors[i];
        }
        if (!changed) break;
    }

    /* Count orbits */
    int32 max_orbit = 0;
    for (i = 0; i < n; i++) {
        if (colors[i] > max_orbit) max_orbit = colors[i];
    }
    int num_orbits = max_orbit;
    int max_orbit_size = 0;
    {
        int *sizes = palloc_extended((max_orbit + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < n; i++) sizes[colors[i]]++;
        for (i = 1; i <= max_orbit; i++) {
            if (sizes[i] > max_orbit_size) max_orbit_size = sizes[i];
        }
        pfree(sizes);
    }

    float8 symmetry_ratio = (num_orbits > 0) ? (float8)n / num_orbits : 0;
    float8 regularity = (num_orbits == 1) ? 1.0 : 1.0 / num_orbits;

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = Int32GetDatum(num_orbits);
    values[1] = Int32GetDatum(max_orbit_size);
    values[2] = Float8GetDatum(symmetry_ratio);
    values[3] = Float8GetDatum(regularity);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}
