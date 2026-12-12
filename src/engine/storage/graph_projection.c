/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * graph_projection.c — SQL functions over named graph projections
 * ==========================================
 *
 * A projection is a named subgraph (chosen node and edge types) that
 * src/engine/csr/projection_store.c builds into its own CSR (compressed
 * sparse row) file on disk.  The functions here build, list and drop
 * projections and run algorithms over them, with `.write` variants that
 * store each node's result as a property, the way Neo4j GDS does.  Every
 * function reads the file through projection_store_*; nothing here keeps
 * per-backend state between calls.
 *
 * Functions:
 *   pdb_mem_project(name, config)           — Build a projection
 *   pdb_mem_project_drop(name)              — Drop a projection
 *   pdb_mem_project_list()                  — List active projections
 *   pdb_mem_project_stats(name)             — JSONB statistics
 *   pdb_mem_project_pagerank(name, ...)     — PageRank
 *   pdb_mem_project_dijkstra(name, ...)     — Shortest path
 *   pdb_mem_project_wcc(name)               — Weakly connected components
 *   pdb_mem_project_degree(name, mode)      — Degree centrality
 *
 * The five `pdb_projection_*` accessors are one-line wrappers around
 * `projection_store_*`, declared in plexaridb.h.
 */
#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "utils/array.h"
#include "utils/jsonb.h"
#include "utils/timestamp.h"
#include "catalog/pg_type.h"
#include "executor/spi.h"
#include "portability/instr_time.h"
#include "miscadmin.h"
#include <string.h>
#include <float.h>
#include <math.h>

#include "plexaridb.h"
#ifdef _OPENMP
#include <omp.h>
#endif
#include "projection_store.h"
#include "pdb_args.h"

/* PDB_TUPLESTORE_DONESTORING is provided by plexaridb.h. */

PG_FUNCTION_INFO_V1(pdb_mem_project);
PG_FUNCTION_INFO_V1(pdb_mem_project_drop);
PG_FUNCTION_INFO_V1(pdb_mem_project_list);
PG_FUNCTION_INFO_V1(pdb_mem_project_stats);
PG_FUNCTION_INFO_V1(pdb_mem_project_pagerank);
PG_FUNCTION_INFO_V1(pdb_mem_project_dijkstra);
PG_FUNCTION_INFO_V1(pdb_mem_project_wcc);
PG_FUNCTION_INFO_V1(pdb_mem_project_degree);

static int
pdb_int32_cmp(const void *a, const void *b)
{
    int32 va = *(const int32 *)a;
    int32 vb = *(const int32 *)b;
    if (va < vb) return -1;
    if (va > vb) return 1;
    return 0;
}

/* ============================================================================
 * Public accessors, thin wrappers over projection_store.  Nothing in the
 * tree calls them at present; graphview.c's projection view calls
 * projection_store directly.
 * ============================================================================ */

bool
pdb_projection_exists(const char *name)
{
    return projection_store_exists(name);
}

int32
pdb_projection_node_count(const char *name)
{
    return projection_store_node_count(name);
}

int32
pdb_projection_edge_count(const char *name)
{
    return (int32) projection_store_edge_count(name);
}

int64 *
pdb_projection_get_all_nodes(const char *name, int32 *count)
{
    return projection_store_get_all_nodes(name, count);
}

int64 *
pdb_projection_get_neighbors(const char *name, int64 node_id, int32 *count)
{
    return projection_store_get_neighbors(name, node_id, count);
}

/* ============================================================================
 * Lifecycle: pdb_mem_project, _drop, _list and _stats, each a call into
 * projection_store_*.
 * ============================================================================ */

Datum
pdb_mem_project(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "projection_name");
    text   *name_text = PG_GETARG_TEXT_PP(0);
    Jsonb  *config    = PG_ARGISNULL(1) ? NULL : PG_GETARG_JSONB_P(1);
    char   *name      = text_to_cstring(name_text);
    StringInfoData buf;
    int32  nc;
    int64  ec;

    if (!projection_store_build(name, (void *) config))
        elog(ERROR, "projection '%s' matched zero nodes", name);

    nc = projection_store_node_count(name);
    ec = projection_store_edge_count(name);

    /* The result's memory_bytes field reports the projection file's size:
     * the projection lives on disk, and the field stays in the result so
     * callers that read it keep a value. */
    {
        ProjectionStoreStats st;
        Size mem = 0;
        if (projection_store_stats(name, &st))
            mem = (Size) st.file_size;
        initStringInfo(&buf);
        appendStringInfo(&buf,
            "{\"projection\": \"%s\", \"node_count\": %d, \"edge_count\": %lld, "
            "\"memory_bytes\": %zu, \"memory_mb\": %.2f, \"format\": \"CSR\"}",
            name, nc, (long long) ec,
            mem, (double) mem / (1024.0 * 1024.0));
    }

    PG_RETURN_JSONB_P(
        DatumGetJsonbP(
            DirectFunctionCall1(jsonb_in,
                CStringGetDatum(buf.data))));
}

Datum
pdb_mem_project_drop(PG_FUNCTION_ARGS)
{
    text *name_text = PG_GETARG_TEXT_PP(0);
    char *name      = text_to_cstring(name_text);

    if (!projection_store_drop(name))
        elog(ERROR, "projection '%s' not found", name);

    PG_RETURN_BOOL(true);
}

Datum
pdb_mem_project_list(PG_FUNCTION_ARGS)
{
    ReturnSetInfo      *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    Tuplestorestate    *tupstore;
    TupleDesc           tupdesc;
    MemoryContext       per_query_ctx, oldcontext;
    ProjectionStoreStats *list;
    int                 i, n;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(5);
    TupleDescInitEntry(tupdesc, 1, "projection_name", TEXTOID, -1, 0);
    TupleDescInitEntry(tupdesc, 2, "node_count", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, 3, "edge_count", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, 4, "memory_mb", FLOAT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 5, "created_at", TIMESTAMPTZOID, -1, 0);
    tupdesc = BlessTupleDesc(tupdesc);

    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult  = tupstore;
    rsinfo->setDesc    = tupdesc;

    list = projection_store_list(&n);
    for (i = 0; i < n; i++)
    {
        Datum values[5];
        bool  nulls[5] = {false, false, false, false, false};

        values[0] = CStringGetTextDatum(list[i].name);
        values[1] = Int32GetDatum(list[i].node_count);
        values[2] = Int32GetDatum((int32) list[i].edge_count);
        values[3] = Float8GetDatum((double) list[i].file_size / (1024.0 * 1024.0));
        values[4] = TimestampTzGetDatum((TimestampTz) list[i].created_at);
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    PDB_TUPLESTORE_DONESTORING(tupstore);
    MemoryContextSwitchTo(oldcontext);
    PG_RETURN_VOID();
}

Datum
pdb_mem_project_stats(PG_FUNCTION_ARGS)
{
    text  *name_text = PG_GETARG_TEXT_PP(0);
    char  *name      = text_to_cstring(name_text);
    ProjectionCSR csr;
    StringInfoData buf;
    int32  max_out = 0, max_in = 0;
    float8 avg_out, avg_in;
    int    i;
    Size   mem = 0;

    if (!projection_store_get_csr(name, &csr))
        elog(ERROR, "projection '%s' not found", name);

    avg_out = (csr.node_count > 0)
              ? (double) csr.edge_count / csr.node_count : 0.0;
    avg_in = avg_out;   /* every edge is one out- and one in-entry */

    for (i = 0; i < csr.node_count; i++)
    {
        int32 od = (int32) (csr.fwd_offsets[i + 1] - csr.fwd_offsets[i]);
        int32 id = (int32) (csr.rev_offsets[i + 1] - csr.rev_offsets[i]);
        if (od > max_out) max_out = od;
        if (id > max_in)  max_in  = id;
    }

    mem = (Size) csr.file_size;

    initStringInfo(&buf);
    appendStringInfo(&buf,
        "{\"projection\": \"%s\", \"node_count\": %d, \"edge_count\": %lld, "
        "\"memory_bytes\": %zu, \"memory_mb\": %.2f, "
        "\"avg_out_degree\": %.2f, \"max_out_degree\": %d, "
        "\"avg_in_degree\": %.2f, \"max_in_degree\": %d, "
        "\"format\": \"CSR\", \"has_reverse\": true}",
        name, csr.node_count, (long long) csr.edge_count,
        mem, (double) mem / (1024.0 * 1024.0),
        avg_out, max_out, avg_in, max_in);

    PG_RETURN_JSONB_P(
        DatumGetJsonbP(
            DirectFunctionCall1(jsonb_in,
                CStringGetDatum(buf.data))));
}

/* ============================================================================
 * Algorithms: PageRank, Dijkstra, weakly connected components (WCC),
 * degree and triangle count, each over the CSR that
 * projection_store_get_csr() maps from the projection file.
 * ============================================================================ */

/*
 * pagerank_kernel — compute undirected PageRank over a projection CSR.
 *
 * Allocates an array of length csr->node_count, palloc'd in the caller's
 * memory context.  Caller pfree's it.  Sets *out_iterations and
 * *out_did_converge so the .write variant can return GDS-style metadata.
 *
 * Each node's degree is its forward plus its reverse run, so an edge
 * passes rank both ways and direction is ignored.
 */
static float8 *
pagerank_kernel(const ProjectionCSR *csr,
                float8 damping, int32 max_iter, float8 tolerance,
                int32 *out_iterations, bool *out_did_converge)
{
    float8 *rank, *new_rank;
    int32  *udeg;
    int     i, iter;
    float8  base_score;
    bool    did_converge = false;

    rank     = (float8 *) palloc_extended(csr->node_count * sizeof(float8), MCXT_ALLOC_HUGE);
    new_rank = (float8 *) palloc_extended(csr->node_count * sizeof(float8), MCXT_ALLOC_HUGE);
    base_score = 1.0 / csr->node_count;
    for (i = 0; i < csr->node_count; i++)
        rank[i] = base_score;

    udeg = (int32 *) palloc_extended(csr->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    for (i = 0; i < csr->node_count; i++)
        udeg[i] = (int32) ((csr->fwd_offsets[i + 1] - csr->fwd_offsets[i]) +
                           (csr->rev_offsets[i + 1] - csr->rev_offsets[i]));

    /* Scale the OpenMP team to the work (~64K edge-ops per thread): a
     * full-width team on a small projection spends more in per-iteration
     * barriers than in the math, so a right-sized team wins on small
     * projections. */
    int pr_threads = 1;
#ifdef _OPENMP
    {
        int64 work = (int64) csr->fwd_offsets[csr->node_count] +
                     (int64) csr->rev_offsets[csr->node_count];
        int hw = omp_get_max_threads();
        pr_threads = (int) (work / 65536) + 1;
        if (pr_threads > hw) pr_threads = hw;
        if (pr_threads < 1) pr_threads = 1;
    }
#endif

    for (iter = 0; iter < max_iter; iter++)
    {
        float8 diff = 0.0;
        float8 dangling_sum = 0.0;

#ifdef _OPENMP
        #pragma omp parallel for num_threads(pr_threads) reduction(+:dangling_sum) schedule(static)
#endif
        for (i = 0; i < csr->node_count; i++)
        {
            if (udeg[i] == 0)
                dangling_sum += rank[i];
        }

#ifdef _OPENMP
        #pragma omp parallel for num_threads(pr_threads) schedule(dynamic, 256)
#endif
        for (i = 0; i < csr->node_count; i++)
        {
            float8 incoming = 0.0;
            int64  j;
            for (j = csr->rev_offsets[i]; j < csr->rev_offsets[i + 1]; j++)
            {
                int32 src = csr->rev_neighbors[j];
                if (udeg[src] > 0)
                    incoming += rank[src] / udeg[src];
            }
            for (j = csr->fwd_offsets[i]; j < csr->fwd_offsets[i + 1]; j++)
            {
                int32 src = csr->fwd_neighbors[j];
                if (udeg[src] > 0)
                    incoming += rank[src] / udeg[src];
            }
            new_rank[i] = (1.0 - damping) / csr->node_count +
                          damping * (incoming + dangling_sum / csr->node_count);
        }

#ifdef _OPENMP
        #pragma omp parallel for num_threads(pr_threads) reduction(+:diff) schedule(static)
#endif
        for (i = 0; i < csr->node_count; i++)
            diff += fabs(new_rank[i] - rank[i]);

        {
            float8 *tmp = rank;
            rank = new_rank;
            new_rank = tmp;
        }

        CHECK_FOR_INTERRUPTS();
        if (diff < tolerance) { iter++; did_converge = true; break; }
    }

    pfree(udeg);
    pfree(new_rank);

    if (out_iterations != NULL)
        *out_iterations = iter;
    if (out_did_converge != NULL)
        *out_did_converge = did_converge;

    return rank;
}

/*
 * pdb_write_property_to_nodes -- bulk JSONB merge of (node_id, value) pairs
 * onto pdb_nodes.properties via SPI, one UPDATE ... FROM (VALUES ...) for
 * every node.  The property name is the caller's text: it is bound as the
 * statement's one parameter, so it is only ever a key, whatever it holds.
 * The VALUES list carries numbers only.  Returns the rows updated.
 */
int64
pdb_write_property_to_nodes(const int64 *node_ids,
                            const void *values,
                            PdbWriteValueType vtype,
                            int count,
                            const char *property_name)
{
    StringInfoData sql;
    int         i;
    int         spi_ret;
    int64       updated;
    Oid         argtypes[1] = {TEXTOID};
    Datum       argvals[1];

    if (count <= 0)
        return 0;
    if (property_name == NULL || property_name[0] == '\0' ||
        strlen(property_name) > 256)
        elog(ERROR, "invalid property_name");

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    initStringInfo(&sql);
    appendStringInfoString(&sql,
        "UPDATE pdb_nodes SET properties = properties || jsonb_build_object($1::text, v.val) "
        "FROM (VALUES ");

    for (i = 0; i < count; i++)
    {
        if (i > 0)
            appendStringInfoChar(&sql, ',');
        if (vtype == PDB_WRITE_VAL_FLOAT8)
        {
            float8 d = ((const float8 *) values)[i];
            /* %.17g preserves IEEE 754 round-trip. */
            appendStringInfo(&sql, "(" INT64_FORMAT ",%.17g::float8)", node_ids[i], d);
        }
        else if (vtype == PDB_WRITE_VAL_INT64)
        {
            int64 v = ((const int64 *) values)[i];
            appendStringInfo(&sql, "(" INT64_FORMAT "," INT64_FORMAT "::int8)", node_ids[i], v);
        }
        else /* PDB_WRITE_VAL_INT32 */
        {
            int32 v = ((const int32 *) values)[i];
            appendStringInfo(&sql, "(" INT64_FORMAT ",%d::int4)", node_ids[i], v);
        }
    }
    appendStringInfoString(&sql, ") AS v(node_id, val) "
        "WHERE pdb_nodes.node_id = v.node_id");

    argvals[0] = CStringGetTextDatum(property_name);
    spi_ret = SPI_execute_with_args(sql.data, 1, argtypes, argvals, NULL, false, 0);
    pfree(sql.data);
    if (spi_ret != SPI_OK_UPDATE)
        elog(ERROR, "SPI_execute UPDATE failed: %d", spi_ret);

    updated = (int64) SPI_processed;
    SPI_finish();
    return updated;
}

Datum
pdb_mem_project_pagerank(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "projection_name");
    text   *name_text = PG_GETARG_TEXT_PP(0);
    char   *name = text_to_cstring(name_text);
    float8  damping   = PG_ARGISNULL(1) ? 0.85   : PG_GETARG_FLOAT8(1);
    int32   max_iter  = PG_ARGISNULL(2) ? 20     : PG_GETARG_INT32(2);
    float8  tolerance = PG_ARGISNULL(3) ? 1e-6   : PG_GETARG_FLOAT8(3);
    ProjectionCSR csr;
    ReturnSetInfo  *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    Tuplestorestate *tupstore;
    TupleDesc        tupdesc;
    MemoryContext    per_query_ctx, oldcontext;
    float8 *rank;
    int     i;

    if (!projection_store_get_csr(name, &csr))
        elog(ERROR, "projection '%s' not found", name);

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 2, "score", FLOAT8OID, -1, 0);
    tupdesc = BlessTupleDesc(tupdesc);
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult  = tupstore;
    rsinfo->setDesc    = tupdesc;
    MemoryContextSwitchTo(oldcontext);

    rank = pagerank_kernel(&csr, damping, max_iter, tolerance, NULL, NULL);

    for (i = 0; i < csr.node_count; i++)
    {
        Datum values[2];
        bool  nulls[2] = {false, false};
        values[0] = Int64GetDatum(csr.node_ids[i]);
        values[1] = Float8GetDatum(rank[i]);
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    PDB_TUPLESTORE_DONESTORING(tupstore);
    pfree(rank);
    PG_RETURN_VOID();
}

/*
 * pdb_pagerank_write — GDS-equivalent of gds.pageRank.write.
 *
 * Computes PageRank on the named projection, then stores each node's
 * score as `properties->>'<property_name>'` on every node in the
 * projection, in one bulk UPDATE.  Returns one row of summary statistics
 * in the shape GDS returns.
 *
 * From Cypher, CALL pdb.pagerank.write('graph', 'pr', ...) reaches this
 * function: procedure names have their dots turned into underscores.  The
 * other .write variants are called the same way.
 */
PG_FUNCTION_INFO_V1(pdb_pagerank_write);
Datum
pdb_pagerank_write(PG_FUNCTION_ARGS)
{
    text   *name_text;
    text   *prop_text;
    char   *name;
    char   *prop_name;
    float8  damping;
    int32   max_iter;
    float8  tolerance;
    ProjectionCSR csr;
    float8 *rank;
    int32   ran_iter = 0;
    bool    did_converge = false;
    int64   props_written;
    instr_time t_compute_start, t_compute_end, t_write_end;
    int64   compute_ms, write_ms;
    ReturnSetInfo  *rsinfo;
    Tuplestorestate *tupstore;
    TupleDesc        tupdesc;
    MemoryContext    per_query_ctx, oldcontext;
    Datum  out_values[5];
    bool   out_nulls[5] = {false, false, false, false, false};

    if (PG_ARGISNULL(0))
        elog(ERROR, "projection_name cannot be null");
    if (PG_ARGISNULL(1))
        elog(ERROR, "property_name cannot be null");
    name_text = PG_GETARG_TEXT_PP(0);
    prop_text = PG_GETARG_TEXT_PP(1);
    name      = text_to_cstring(name_text);
    prop_name = text_to_cstring(prop_text);
    damping   = PG_ARGISNULL(2) ? 0.85 : PG_GETARG_FLOAT8(2);
    max_iter  = PG_ARGISNULL(3) ? 20   : PG_GETARG_INT32(3);
    tolerance = PG_ARGISNULL(4) ? 1e-6 : PG_GETARG_FLOAT8(4);

    if (!projection_store_get_csr(name, &csr))
        elog(ERROR, "projection '%s' not found", name);

    rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    if (!rsinfo || !IsA(rsinfo, ReturnSetInfo))
        elog(ERROR, "set-returning context required");
    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(5);
    TupleDescInitEntry(tupdesc, 1, "node_properties_written", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 2, "ran_iterations",          INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, 3, "did_converge",            BOOLOID, -1, 0);
    TupleDescInitEntry(tupdesc, 4, "compute_millis",          INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 5, "write_millis",            INT8OID, -1, 0);
    tupdesc = BlessTupleDesc(tupdesc);
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult  = tupstore;
    rsinfo->setDesc    = tupdesc;
    MemoryContextSwitchTo(oldcontext);

    INSTR_TIME_SET_CURRENT(t_compute_start);
    rank = pagerank_kernel(&csr, damping, max_iter, tolerance,
                           &ran_iter, &did_converge);
    INSTR_TIME_SET_CURRENT(t_compute_end);

    props_written = pdb_write_property_to_nodes(csr.node_ids, rank,
                                            PDB_WRITE_VAL_FLOAT8,
                                            csr.node_count, prop_name);
    INSTR_TIME_SET_CURRENT(t_write_end);

    {
        instr_time t = t_compute_end;
        INSTR_TIME_SUBTRACT(t, t_compute_start);
        compute_ms = (int64) INSTR_TIME_GET_MILLISEC(t);
        t = t_write_end;
        INSTR_TIME_SUBTRACT(t, t_compute_end);
        write_ms = (int64) INSTR_TIME_GET_MILLISEC(t);
    }

    out_values[0] = Int64GetDatum(props_written);
    out_values[1] = Int32GetDatum(ran_iter);
    out_values[2] = BoolGetDatum(did_converge);
    out_values[3] = Int64GetDatum(compute_ms);
    out_values[4] = Int64GetDatum(write_ms);
    tuplestore_putvalues(tupstore, tupdesc, out_values, out_nulls);

    PDB_TUPLESTORE_DONESTORING(tupstore);
    pfree(rank);
    pfree(name);
    pfree(prop_name);
    PG_RETURN_VOID();
}

Datum
pdb_mem_project_dijkstra(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "projection_name", 1, "source_id");
    text   *name_text = PG_GETARG_TEXT_PP(0);
    char   *name      = text_to_cstring(name_text);
    int64   source_id = PG_GETARG_INT64(1);
    int64   target_id = PG_ARGISNULL(2) ? -1 : PG_GETARG_INT64(2);
    text   *dir_text  = PG_ARGISNULL(3) ?
                          cstring_to_text("out") : PG_GETARG_TEXT_PP(3);
    char   *direction = pdb_direction_text(dir_text, PDB_DIRECTION_WORDS_SHORT);
    ProjectionCSR csr;
    ReturnSetInfo  *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    Tuplestorestate *tupstore;
    TupleDesc        tupdesc;
    MemoryContext    per_query_ctx, oldcontext;
    float8 *dist;
    int32  *pred;
    bool   *visited;
    int32   src_idx, tgt_idx;
    bool    use_out, use_in;
    int     i;

    if (!projection_store_get_csr(name, &csr))
        elog(ERROR, "projection '%s' not found", name);
    if ((csr.flags & PROJECTION_FLAG_HAS_WEIGHTS) == 0)
        elog(ERROR, "projection '%s' has no weights (rebuild required)", name);

    src_idx = projection_csr_idx_of(&csr, source_id);
    if (src_idx < 0)
        elog(ERROR, "source node " INT64_FORMAT " not in projection '%s'", source_id, name);
    tgt_idx = (target_id >= 0) ? projection_csr_idx_of(&csr, target_id) : -1;

    use_out = (strcmp(direction, "in") != 0);
    use_in  = (strcmp(direction, "out") != 0);

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(3);
    TupleDescInitEntry(tupdesc, 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 2, "distance", FLOAT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 3, "predecessor", INT8OID, -1, 0);
    tupdesc = BlessTupleDesc(tupdesc);
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult  = tupstore;
    rsinfo->setDesc    = tupdesc;
    MemoryContextSwitchTo(oldcontext);

    dist    = (float8 *) palloc_extended(csr.node_count * sizeof(float8), MCXT_ALLOC_HUGE);
    pred    = (int32 *) palloc_extended(csr.node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    visited = (bool *) palloc_extended(csr.node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (i = 0; i < csr.node_count; i++)
    {
        dist[i] = DBL_MAX;
        pred[i] = -1;
    }
    dist[src_idx] = 0.0;

    for (;;)
    {
        int32  u = -1;
        float8 min_dist = DBL_MAX;
        int64  j;

        for (i = 0; i < csr.node_count; i++)
        {
            if (!visited[i] && dist[i] < min_dist)
            {
                min_dist = dist[i];
                u = i;
            }
        }
        if (u < 0 || min_dist == DBL_MAX) break;
        if (tgt_idx >= 0 && u == tgt_idx) break;
        visited[u] = true;

        if (use_out)
        {
            for (j = csr.fwd_offsets[u]; j < csr.fwd_offsets[u + 1]; j++)
            {
                int32  v = csr.fwd_neighbors[j];
                float8 w = csr.fwd_weights[j];
                float8 alt = dist[u] + w;
                if (alt < dist[v])
                {
                    dist[v] = alt;
                    pred[v] = u;
                }
            }
        }
        if (use_in)
        {
            for (j = csr.rev_offsets[u]; j < csr.rev_offsets[u + 1]; j++)
            {
                int32  v = csr.rev_neighbors[j];
                float8 w = csr.rev_weights[j];
                float8 alt = dist[u] + w;
                if (alt < dist[v])
                {
                    dist[v] = alt;
                    pred[v] = u;
                }
            }
        }
        CHECK_FOR_INTERRUPTS();
    }

    for (i = 0; i < csr.node_count; i++)
    {
        Datum values[3];
        bool  nulls[3] = {false, false, false};
        if (dist[i] == DBL_MAX) continue;
        values[0] = Int64GetDatum(csr.node_ids[i]);
        values[1] = Float8GetDatum(dist[i]);
        if (pred[i] >= 0)
            values[2] = Int64GetDatum(csr.node_ids[pred[i]]);
        else
            nulls[2] = true;
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    PDB_TUPLESTORE_DONESTORING(tupstore);
    pfree(dist);
    pfree(pred);
    pfree(visited);
    PG_RETURN_VOID();
}

/* Union-find with path halving, for weakly connected components. */
static int32
uf_find(int32 *parent, int32 x)
{
    while (parent[x] != x)
    {
        parent[x] = parent[parent[x]];
        x = parent[x];
    }
    return x;
}

static void
uf_union(int32 *parent, int32 *rank_arr, int32 a, int32 b)
{
    int32 ra = uf_find(parent, a);
    int32 rb = uf_find(parent, b);
    if (ra == rb) return;
    if (rank_arr[ra] < rank_arr[rb])
        parent[ra] = rb;
    else if (rank_arr[ra] > rank_arr[rb])
        parent[rb] = ra;
    else
    {
        parent[rb] = ra;
        rank_arr[ra]++;
    }
}

/*
 * wcc_kernel — compute weakly-connected components over a projection CSR.
 *
 * Returns a palloc'd int64[node_count] mapping each node to the external
 * node_id of its component representative (UF root).  Caller pfree's it.
 * Optionally returns the component count.
 */
static int64 *
wcc_kernel(const ProjectionCSR *csr, int32 *out_component_count)
{
    int32 *parent = (int32 *) palloc_extended(csr->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    int32 *uf_rank = (int32 *) palloc_extended(csr->node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int64 *component_id;
    int    i;
    int64  j;

    for (i = 0; i < csr->node_count; i++)
        parent[i] = i;

    for (i = 0; i < csr->node_count; i++)
        for (j = csr->fwd_offsets[i]; j < csr->fwd_offsets[i + 1]; j++) {
            CHECK_FOR_INTERRUPTS();
            uf_union(parent, uf_rank, i, csr->fwd_neighbors[j]);
        }

    component_id = (int64 *) palloc_extended(csr->node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < csr->node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        component_id[i] = csr->node_ids[uf_find(parent, i)];
    }

    if (out_component_count != NULL)
    {
        /* Count distinct roots. */
        int32 count = 0;
        bool *is_root = (bool *) palloc_extended(csr->node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < csr->node_count; i++)
        {
            int32 r = uf_find(parent, i);
            CHECK_FOR_INTERRUPTS();
            if (!is_root[r]) { is_root[r] = true; count++; }
        }
        pfree(is_root);
        *out_component_count = count;
    }

    pfree(parent);
    pfree(uf_rank);
    return component_id;
}

Datum
pdb_mem_project_wcc(PG_FUNCTION_ARGS)
{
    text   *name_text = PG_GETARG_TEXT_PP(0);
    char   *name      = text_to_cstring(name_text);
    ProjectionCSR csr;
    ReturnSetInfo  *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    Tuplestorestate *tupstore;
    TupleDesc        tupdesc;
    MemoryContext    per_query_ctx, oldcontext;
    int64  *component_id;
    int     i;

    if (!projection_store_get_csr(name, &csr))
        elog(ERROR, "projection '%s' not found", name);

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 2, "component_id", INT8OID, -1, 0);
    tupdesc = BlessTupleDesc(tupdesc);
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult  = tupstore;
    rsinfo->setDesc    = tupdesc;
    MemoryContextSwitchTo(oldcontext);

    component_id = wcc_kernel(&csr, NULL);

    for (i = 0; i < csr.node_count; i++)
    {
        Datum values[2];
        bool  nulls[2] = {false, false};
        values[0] = Int64GetDatum(csr.node_ids[i]);
        values[1] = Int64GetDatum(component_id[i]);
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    PDB_TUPLESTORE_DONESTORING(tupstore);
    pfree(component_id);
    PG_RETURN_VOID();
}

/*
 * pdb_wcc_write — GDS-equivalent gds.wcc.write.
 */
PG_FUNCTION_INFO_V1(pdb_wcc_write);
Datum
pdb_wcc_write(PG_FUNCTION_ARGS)
{
    text   *name_text;
    text   *prop_text;
    char   *name;
    char   *prop_name;
    ProjectionCSR csr;
    int64  *component_id;
    int32   component_count = 0;
    int64   props_written;
    instr_time t_start, t_compute, t_write;
    int64   compute_ms, write_ms;
    ReturnSetInfo  *rsinfo;
    Tuplestorestate *tupstore;
    TupleDesc        tupdesc;
    MemoryContext    per_query_ctx, oldcontext;
    Datum  vals[4];
    bool   nulls[4] = {false, false, false, false};

    if (PG_ARGISNULL(0)) elog(ERROR, "projection_name cannot be null");
    if (PG_ARGISNULL(1)) elog(ERROR, "property_name cannot be null");
    name_text = PG_GETARG_TEXT_PP(0);
    prop_text = PG_GETARG_TEXT_PP(1);
    name      = text_to_cstring(name_text);
    prop_name = text_to_cstring(prop_text);

    if (!projection_store_get_csr(name, &csr))
        elog(ERROR, "projection '%s' not found", name);

    rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    if (!rsinfo || !IsA(rsinfo, ReturnSetInfo))
        elog(ERROR, "set-returning context required");
    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(4);
    TupleDescInitEntry(tupdesc, 1, "node_properties_written", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 2, "component_count",         INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, 3, "compute_millis",          INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 4, "write_millis",            INT8OID, -1, 0);
    tupdesc = BlessTupleDesc(tupdesc);
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult  = tupstore;
    rsinfo->setDesc    = tupdesc;
    MemoryContextSwitchTo(oldcontext);

    INSTR_TIME_SET_CURRENT(t_start);
    component_id = wcc_kernel(&csr, &component_count);
    INSTR_TIME_SET_CURRENT(t_compute);

    props_written = pdb_write_property_to_nodes(csr.node_ids, component_id,
                                            PDB_WRITE_VAL_INT64,
                                            csr.node_count, prop_name);
    INSTR_TIME_SET_CURRENT(t_write);

    {
        instr_time t = t_compute;
        INSTR_TIME_SUBTRACT(t, t_start);
        compute_ms = (int64) INSTR_TIME_GET_MILLISEC(t);
        t = t_write;
        INSTR_TIME_SUBTRACT(t, t_compute);
        write_ms = (int64) INSTR_TIME_GET_MILLISEC(t);
    }

    vals[0] = Int64GetDatum(props_written);
    vals[1] = Int32GetDatum(component_count);
    vals[2] = Int64GetDatum(compute_ms);
    vals[3] = Int64GetDatum(write_ms);
    tuplestore_putvalues(tupstore, tupdesc, vals, nulls);

    PDB_TUPLESTORE_DONESTORING(tupstore);
    pfree(component_id);
    pfree(name);
    pfree(prop_name);
    PG_RETURN_VOID();
}

Datum
pdb_mem_project_degree(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "projection_name");
    text   *name_text = PG_GETARG_TEXT_PP(0);
    char   *name      = text_to_cstring(name_text);
    text   *mode_text = PG_ARGISNULL(1) ?
                          cstring_to_text("both") : PG_GETARG_TEXT_PP(1);
    char   *mode      = text_to_cstring(mode_text);
    ProjectionCSR csr;
    ReturnSetInfo  *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    Tuplestorestate *tupstore;
    TupleDesc        tupdesc;
    MemoryContext    per_query_ctx, oldcontext;
    int     i;
    float8  max_possible;

    if (!projection_store_get_csr(name, &csr))
        elog(ERROR, "projection '%s' not found", name);

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(3);
    TupleDescInitEntry(tupdesc, 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 2, "degree", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, 3, "centrality", FLOAT8OID, -1, 0);
    tupdesc = BlessTupleDesc(tupdesc);
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult  = tupstore;
    rsinfo->setDesc    = tupdesc;
    MemoryContextSwitchTo(oldcontext);

    max_possible = (csr.node_count > 1) ? (float8)(csr.node_count - 1) : 1.0;

    for (i = 0; i < csr.node_count; i++)
    {
        Datum values[3];
        bool  nulls[3] = {false, false, false};
        int32 deg;
        int32 od = (int32) (csr.fwd_offsets[i + 1] - csr.fwd_offsets[i]);
        int32 id = (int32) (csr.rev_offsets[i + 1] - csr.rev_offsets[i]);

        if (strcmp(mode, "out") == 0)      deg = od;
        else if (strcmp(mode, "in") == 0)  deg = id;
        else                                deg = od + id;

        values[0] = Int64GetDatum(csr.node_ids[i]);
        values[1] = Int32GetDatum(deg);
        values[2] = Float8GetDatum((float8) deg / max_possible);
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    PDB_TUPLESTORE_DONESTORING(tupstore);
    PG_RETURN_VOID();
}

/*
 * pdb_degree_write — GDS-equivalent gds.degree.write.  Persists undirected
 * degree onto each node as <property_name>.
 */
PG_FUNCTION_INFO_V1(pdb_degree_write);
Datum
pdb_degree_write(PG_FUNCTION_ARGS)
{
    text   *name_text;
    text   *prop_text;
    text   *mode_text;
    char   *name;
    char   *prop_name;
    char   *mode;
    ProjectionCSR csr;
    int32  *deg_arr;
    int     i;
    int64   props_written;
    instr_time t_start, t_compute, t_write;
    int64   compute_ms, write_ms;
    ReturnSetInfo  *rsinfo;
    Tuplestorestate *tupstore;
    TupleDesc        tupdesc;
    MemoryContext    per_query_ctx, oldcontext;
    Datum  vals[3];
    bool   nulls[3] = {false, false, false};

    if (PG_ARGISNULL(0)) elog(ERROR, "projection_name cannot be null");
    if (PG_ARGISNULL(1)) elog(ERROR, "property_name cannot be null");
    name_text = PG_GETARG_TEXT_PP(0);
    prop_text = PG_GETARG_TEXT_PP(1);
    mode_text = PG_ARGISNULL(2) ? cstring_to_text("both") : PG_GETARG_TEXT_PP(2);
    name      = text_to_cstring(name_text);
    prop_name = text_to_cstring(prop_text);
    mode      = text_to_cstring(mode_text);

    if (!projection_store_get_csr(name, &csr))
        elog(ERROR, "projection '%s' not found", name);

    rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    if (!rsinfo || !IsA(rsinfo, ReturnSetInfo))
        elog(ERROR, "set-returning context required");
    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(3);
    TupleDescInitEntry(tupdesc, 1, "node_properties_written", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 2, "compute_millis",          INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 3, "write_millis",            INT8OID, -1, 0);
    tupdesc = BlessTupleDesc(tupdesc);
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult  = tupstore;
    rsinfo->setDesc    = tupdesc;
    MemoryContextSwitchTo(oldcontext);

    INSTR_TIME_SET_CURRENT(t_start);
    deg_arr = (int32 *) palloc_extended(csr.node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    for (i = 0; i < csr.node_count; i++)
    {
        int32 od = (int32) (csr.fwd_offsets[i + 1] - csr.fwd_offsets[i]);
        int32 id = (int32) (csr.rev_offsets[i + 1] - csr.rev_offsets[i]);
        if (strcmp(mode, "out") == 0)      deg_arr[i] = od;
        else if (strcmp(mode, "in") == 0)  deg_arr[i] = id;
        else                                deg_arr[i] = od + id;
    }
    INSTR_TIME_SET_CURRENT(t_compute);

    props_written = pdb_write_property_to_nodes(csr.node_ids, deg_arr,
                                            PDB_WRITE_VAL_INT32,
                                            csr.node_count, prop_name);
    INSTR_TIME_SET_CURRENT(t_write);

    {
        instr_time t = t_compute;
        INSTR_TIME_SUBTRACT(t, t_start);
        compute_ms = (int64) INSTR_TIME_GET_MILLISEC(t);
        t = t_write;
        INSTR_TIME_SUBTRACT(t, t_compute);
        write_ms = (int64) INSTR_TIME_GET_MILLISEC(t);
    }

    vals[0] = Int64GetDatum(props_written);
    vals[1] = Int64GetDatum(compute_ms);
    vals[2] = Int64GetDatum(write_ms);
    tuplestore_putvalues(tupstore, tupdesc, vals, nulls);

    PDB_TUPLESTORE_DONESTORING(tupstore);
    pfree(deg_arr);
    pfree(name);
    pfree(prop_name);
    pfree(mode);
    PG_RETURN_VOID();
}

/*
 * The triangle counts' forward-only adjacency: for each node, its
 * neighbors above it in either direction, ascending, each once.  A
 * projection stores an edge once per pair (a -> b, no mirror), so both
 * runs contribute, and a pair stored both ways appears twice.
 *
 * A projection built with sorted runs (PROJECTION_FLAG_SORTED_RUNS) is
 * merged: each run's part above the node is found by bisection, the pool
 * sized from those counts is allocated once, and the two parts merge into
 * it, deduplicated, in parallel over nodes.  A file built without that
 * flag gets the serial copy and sort, since its runs' order depends on
 * how it was built.
 * TriForward.pool is NULL on that path, whose lists are palloc'd one by
 * one.
 */
typedef struct TriForward
{
    int32  *counts;         /* each node's list length */
    int32 **lists;          /* each node's list, or NULL */
    int32  *pool;           /* all lists in one block, on the merge path */
} TriForward;

/* The first position in [s, e) whose neighbor exceeds i, runs ascending. */
static inline int64
tri_first_above(const int32 *nb, int64 s, int64 e, int32 i)
{
    while (s < e)
    {
        int64 m = s + ((e - s) >> 1);

        if (nb[m] <= i)
            s = m + 1;
        else
            e = m;
    }
    return s;
}

static void
tri_forward_build(const ProjectionCSR *csr, TriForward *tf)
{
    int32 i;

    tf->counts = (int32 *) palloc_extended((size_t) csr->node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    tf->lists  = (int32 **) palloc_extended((size_t) csr->node_count * sizeof(int32 *), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    tf->pool   = NULL;

    if (csr->flags & PROJECTION_FLAG_SORTED_RUNS)
    {
        int64  *start = (int64 *) palloc_extended(((size_t) csr->node_count + 1) * sizeof(int64),
                                                  MCXT_ALLOC_HUGE);
        int64   total = 0;

#ifdef _OPENMP
        #pragma omp parallel for schedule(dynamic, 1024)
#endif
        for (i = 0; i < csr->node_count; i++)
        {
            int64 e_f = csr->fwd_offsets[i + 1], e_r = csr->rev_offsets[i + 1];

            start[i] = (e_f - tri_first_above(csr->fwd_neighbors, csr->fwd_offsets[i], e_f, i))
                     + (e_r - tri_first_above(csr->rev_neighbors, csr->rev_offsets[i], e_r, i));
        }
        for (i = 0; i < csr->node_count; i++)
        {
            int64 n = start[i];

            start[i] = total;
            total += n;
        }
        start[csr->node_count] = total;
        tf->pool = (int32 *) palloc_extended((size_t) (total > 0 ? total : 1) * sizeof(int32),
                                             MCXT_ALLOC_HUGE);
#ifdef _OPENMP
        #pragma omp parallel for schedule(dynamic, 1024)
#endif
        for (i = 0; i < csr->node_count; i++)
        {
            int64   e_f = csr->fwd_offsets[i + 1], e_r = csr->rev_offsets[i + 1];
            int64   a = tri_first_above(csr->fwd_neighbors, csr->fwd_offsets[i], e_f, i);
            int64   b = tri_first_above(csr->rev_neighbors, csr->rev_offsets[i], e_r, i);
            int32  *out = tf->pool + start[i];
            int32   cnt = 0;

            while (a < e_f || b < e_r)
            {
                int32 v;

                if (b >= e_r || (a < e_f && csr->fwd_neighbors[a] <= csr->rev_neighbors[b]))
                    v = csr->fwd_neighbors[a++];
                else
                    v = csr->rev_neighbors[b++];
                if (cnt == 0 || out[cnt - 1] != v)
                    out[cnt++] = v;
            }
            tf->counts[i] = cnt;
            tf->lists[i]  = cnt > 0 ? out : NULL;
        }
        pfree(start);
        return;
    }

    for (i = 0; i < csr->node_count; i++)
    {
        int64 s_f = csr->fwd_offsets[i], e_f = csr->fwd_offsets[i + 1];
        int64 s_r = csr->rev_offsets[i], e_r = csr->rev_offsets[i + 1];
        int64 raw = (e_f - s_f) + (e_r - s_r);
        int32 *buf;
        int32 cnt = 0;
        int64 j;
        CHECK_FOR_INTERRUPTS();

        if (raw == 0)
            continue;
        buf = (int32 *) palloc_extended(raw * sizeof(int32), MCXT_ALLOC_HUGE);
        for (j = s_f; j < e_f; j++)
            if (csr->fwd_neighbors[j] > i)
                buf[cnt++] = csr->fwd_neighbors[j];
        for (j = s_r; j < e_r; j++)
            if (csr->rev_neighbors[j] > i)
                buf[cnt++] = csr->rev_neighbors[j];
        if (cnt > 1)
        {
            int32 w = 1, last, r;

            qsort(buf, cnt, sizeof(int32), pdb_int32_cmp);
            last = buf[0];
            for (r = 1; r < cnt; r++)
                if (buf[r] != last)
                {
                    last = buf[r];
                    buf[w++] = last;
                }
            cnt = w;
        }
        if (cnt == 0)
        {
            pfree(buf);
            continue;
        }
        tf->counts[i] = cnt;
        tf->lists[i]  = buf;
    }
}

static void
tri_forward_free(const ProjectionCSR *csr, TriForward *tf)
{
    int32 i;

    if (tf->pool != NULL)
        pfree(tf->pool);
    else
        for (i = 0; i < csr->node_count; i++)
            if (tf->lists[i])
                pfree(tf->lists[i]);
    pfree(tf->lists);
    pfree(tf->counts);
}

/*
 * pdb_mem_project_triangle_count(projection_name TEXT) -> bigint
 *
 * Count undirected triangles in a projection.  Equivalent in semantics to
 * gds.triangleCount.stats('graph') YIELD globalTriangleCount in Neo4j GDS.
 *
 * Why this exists separately from pdb_triangle_count_typed:
 * graph_store_triangle_count_typed walks the FULL CSR (every edge of every
 * type) doing the type filter inline.  When only a subset of edge types
 * are relevant, scanning the full edge set imposes a proportional scan tax.
 * This entry walks the already-filtered projection, which contains only the
 * requested node type and edge type, and runs the same forward-only
 * sorted-merge intersection on the much smaller graph.
 *
 * Algorithm:
 *   For each node u, collect "forward-typed" out-neighbors v where v > u.
 *   For each (u, v): intersect adj[u] ∩ adj[v] with sorted-merge — every
 *   match w is a triangle (u, v, w) with w > v > u, counted exactly once.
 *
 * The per-node forward lists come from tri_forward_build: a merge of the
 * two runs when the projection was built with them sorted, a sort of each
 * list otherwise.  Returns -1 if the projection is missing.
 */
PG_FUNCTION_INFO_V1(pdb_mem_project_triangle_count);
Datum
pdb_mem_project_triangle_count(PG_FUNCTION_ARGS)
{
    text   *name_text = PG_GETARG_TEXT_PP(0);
    char   *name = text_to_cstring(name_text);
    ProjectionCSR csr;
    TriForward tf;
    int32  *fwd_only_offsets;  /* per-node count of v > u */
    int32 **fwd_only_lists;    /* per-node sorted int32[] */
    int64   total = 0;
    int32   i;

    if (!projection_store_get_csr(name, &csr))
        PG_RETURN_INT64(-1);

    tri_forward_build(&csr, &tf);
    fwd_only_offsets = tf.counts;
    fwd_only_lists   = tf.lists;

    /* Sorted-merge intersection: for each u, for each v in adj[u],
     * intersect adj[u][k+1..] with adj[v][..]. */
    {
        int64 t = 0;
#ifdef _OPENMP
        #pragma omp parallel for reduction(+:t) schedule(dynamic, 256)
#endif
        for (i = 0; i < csr.node_count; i++)
        {
            int32  u_count = fwd_only_offsets[i];
            int32 *u_list  = fwd_only_lists[i];
            int32  k;

            if (u_count < 2 || pdb_omp_cancel_seen())
                continue;

            for (k = 0; k < u_count; k++)
            {
                int32  v = u_list[k];
                int32  v_count = fwd_only_offsets[v];
                int32 *v_list  = fwd_only_lists[v];
                int32  a, b;

                if (v_count == 0)
                    continue;

                a = k + 1; b = 0;
                while (a < u_count && b < v_count)
                {
                    if (u_list[a] < v_list[b])      a++;
                    else if (u_list[a] > v_list[b]) b++;
                    else { t++; a++; b++; }
                }
            }
        }
        total = t;
    }

    tri_forward_free(&csr, &tf);
    pdb_omp_cancel_end();

    pfree(name);
    PG_RETURN_INT64(total);
}

/*
 * pdb_triangle_count_write — GDS-equivalent gds.triangleCount.write.
 *
 * Counts the number of triangles each node participates in and persists
 * that per-node count onto pdb_nodes.properties.  Returns one summary row
 * with the GLOBAL triangle count plus timing — matching gds.triangleCount.write.
 *
 * Same forward-only sorted-merge intersection as the streaming variant,
 * but each match (u, v, w) increments per_node[u/v/w] (using atomic adds
 * under OpenMP since multiple threads may credit the same w).
 */
PG_FUNCTION_INFO_V1(pdb_triangle_count_write);
Datum
pdb_triangle_count_write(PG_FUNCTION_ARGS)
{
    text   *name_text;
    text   *prop_text;
    char   *name;
    char   *prop_name;
    ProjectionCSR csr;
    TriForward tf;
    int32  *per_node;
    int32  *fwd_only_offsets;
    int32 **fwd_only_lists;
    int64   global_triangles = 0;
    int     i;
    int64   props_written;
    instr_time t_start, t_compute, t_write;
    int64   compute_ms, write_ms;
    ReturnSetInfo  *rsinfo;
    Tuplestorestate *tupstore;
    TupleDesc        tupdesc;
    MemoryContext    per_query_ctx, oldcontext;
    Datum  vals[4];
    bool   nulls[4] = {false, false, false, false};

    if (PG_ARGISNULL(0)) elog(ERROR, "projection_name cannot be null");
    if (PG_ARGISNULL(1)) elog(ERROR, "property_name cannot be null");
    name_text = PG_GETARG_TEXT_PP(0);
    prop_text = PG_GETARG_TEXT_PP(1);
    name      = text_to_cstring(name_text);
    prop_name = text_to_cstring(prop_text);

    if (!projection_store_get_csr(name, &csr))
        elog(ERROR, "projection '%s' not found", name);

    rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    if (!rsinfo || !IsA(rsinfo, ReturnSetInfo))
        elog(ERROR, "set-returning context required");
    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(4);
    TupleDescInitEntry(tupdesc, 1, "node_properties_written",  INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 2, "global_triangle_count",    INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 3, "compute_millis",           INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 4, "write_millis",             INT8OID, -1, 0);
    tupdesc = BlessTupleDesc(tupdesc);
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult  = tupstore;
    rsinfo->setDesc    = tupdesc;
    MemoryContextSwitchTo(oldcontext);

    INSTR_TIME_SET_CURRENT(t_start);

    /* The same forward-only adjacency as the streaming kernel. */
    tri_forward_build(&csr, &tf);
    fwd_only_offsets = tf.counts;
    fwd_only_lists   = tf.lists;

    per_node = (int32 *) palloc_extended((size_t)csr.node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    {
        int64 total = 0;
#ifdef _OPENMP
        #pragma omp parallel for reduction(+:total) schedule(dynamic, 256)
#endif
        for (i = 0; i < csr.node_count; i++)
        {
            int32  u_count = fwd_only_offsets[i];
            int32 *u_list  = fwd_only_lists[i];
            int32  k;

            if (u_count < 2 || pdb_omp_cancel_seen()) continue;

            for (k = 0; k < u_count; k++)
            {
                int32  v = u_list[k];
                int32  v_count = fwd_only_offsets[v];
                int32 *v_list  = fwd_only_lists[v];
                int32  a, b;

                if (v_count == 0) continue;
                a = k + 1; b = 0;
                while (a < u_count && b < v_count)
                {
                    if (u_list[a] < v_list[b])      a++;
                    else if (u_list[a] > v_list[b]) b++;
                    else
                    {
                        int32 w = u_list[a];
                        total++;
                        /* Credit each of u, v and w.  The adds are atomic
                         * because a thread on another u may credit the
                         * same v or w. */
#ifdef _OPENMP
                        __sync_fetch_and_add(&per_node[i], 1);
                        __sync_fetch_and_add(&per_node[v], 1);
                        __sync_fetch_and_add(&per_node[w], 1);
#else
                        per_node[i]++;
                        per_node[v]++;
                        per_node[w]++;
#endif
                        a++; b++;
                    }
                }
            }
        }
        global_triangles = total;
    }

    tri_forward_free(&csr, &tf);
    pdb_omp_cancel_end();         /* before any count is written back */

    INSTR_TIME_SET_CURRENT(t_compute);

    props_written = pdb_write_property_to_nodes(csr.node_ids, per_node,
                                            PDB_WRITE_VAL_INT32,
                                            csr.node_count, prop_name);
    INSTR_TIME_SET_CURRENT(t_write);

    {
        instr_time t = t_compute;
        INSTR_TIME_SUBTRACT(t, t_start);
        compute_ms = (int64) INSTR_TIME_GET_MILLISEC(t);
        t = t_write;
        INSTR_TIME_SUBTRACT(t, t_compute);
        write_ms = (int64) INSTR_TIME_GET_MILLISEC(t);
    }

    vals[0] = Int64GetDatum(props_written);
    vals[1] = Int64GetDatum(global_triangles);
    vals[2] = Int64GetDatum(compute_ms);
    vals[3] = Int64GetDatum(write_ms);
    tuplestore_putvalues(tupstore, tupdesc, vals, nulls);

    PDB_TUPLESTORE_DONESTORING(tupstore);
    pfree(per_node);
    pfree(name);
    pfree(prop_name);
    PG_RETURN_VOID();
}
