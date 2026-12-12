/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * knowledge_graph_scale.c — pdb_traversal_cursor, a breadth-first search
 * (BFS) that returns one batch of nodes per call, so a caller can walk a
 * large graph without holding the whole result.
 *
 * The entity-resolution and agent-memory functions (pdb_entity_dedup,
 * pdb_entity_merge, pdb_memory_retrieve_ranked) are not part of this
 * repository.
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "utils/jsonb.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"
#include "utils/fmgrprotos.h"
#include "utils/memutils.h"
#include "plexaridb.h"   /* get_current_graph_id() and pdb_scope_join() */
#include <math.h>
#include <string.h>
#include <limits.h>

/* The SIMD cosine similarity defined in simd_vector_ops.c. */
extern float pdb_simd_cosine_similarity(const float *a, const float *b, int len);


PG_FUNCTION_INFO_V1(pdb_traversal_cursor);

/* ============================================================================
 * pdb_traversal_cursor
 *
 * A BFS that returns one batch of nodes per call.  A call that finds the
 * current level fully returned expands it: every unvisited neighbor of the
 * level's nodes, in the current graph's scope, makes the next level, and
 * the call returns its first batch_size nodes in node id order.  The rest
 * of the level stays in the cursor (its "remainder"), and the following
 * calls return it batch by batch before the level is expanded in turn, so
 * no node of a level is skipped.
 *
 * Arguments:
 *   start_node    BIGINT   - the starting node id
 *   batch_size    INTEGER  - the most nodes per batch (default 100,
 *                            clamped to 1..10000)
 *   direction     TEXT     - 'outgoing', 'incoming', 'both' (default 'both')
 *   max_depth     INTEGER  - the deepest level (default 3, clamped to 1..10)
 *   cursor_state  JSONB    - NULL on the first call, then the value the
 *                            previous call returned
 *
 * The cursor_state is an object the caller passes back unchanged:
 *   depth      the level the returned nodes belong to
 *   frontier   the level's nodes returned so far, expanded once it is done
 *   remainder  the level's nodes not yet returned
 *   visited    every node found so far, which no later level holds again
 * Its arrays are read at the length they have, whatever the batch size.
 *
 * Returns: TABLE(node_id BIGINT, depth INTEGER, node_type TEXT,
 *                properties JSONB, cursor_state JSONB, has_more BOOLEAN)
 * ============================================================================ */

typedef struct {
    int64   node_id;
    int     depth;
    char   *node_type;
    char   *properties_json;
} CursorNode;

typedef struct {
    CursorNode *nodes;
    int         count;
    int         call_idx;
    char       *cursor_json;
    bool        has_more;
} CursorState;

/* A list of node ids, read from or written to the cursor_state. */
typedef struct {
    int64      *ids;
    int         count;
} CursorIds;

/*
 * The node ids of the cursor_state's array under key, allocated in ctx at
 * the array's own length.  A missing key is an empty list.  A value that
 * is not an array, or an element that is not a number, is an error: only
 * this function writes the state, and read as an empty list a malformed
 * one would end the traversal as though it had found everything.
 */
static CursorIds
cursor_read_ids(Jsonb *state, const char *key, MemoryContext ctx)
{
    CursorIds   out = {NULL, 0};
    JsonbValue  k;
    JsonbValue *found;
    JsonbIterator *it;
    JsonbIteratorToken tok;
    JsonbValue  elem;
    int         size;

    k.type = jbvString;
    k.val.string.val = (char *) key;
    k.val.string.len = strlen(key);
    found = findJsonbValueFromContainer(&state->root, JB_FOBJECT, &k);
    if (found == NULL)
    {
        out.ids = MemoryContextAlloc(ctx, sizeof(int64));
        return out;
    }
    if (found->type != jbvBinary || !JsonContainerIsArray(found->val.binary.data))
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("pdb_traversal_cursor: cursor_state.%s must be an array of node ids",
                        key),
                 errhint("Pass back the cursor_state the previous call returned.")));
    size = JsonContainerSize(found->val.binary.data);
    out.ids = MemoryContextAlloc(ctx, sizeof(int64) * (Size) Max(size, 1));

    it = JsonbIteratorInit(found->val.binary.data);
    while ((tok = JsonbIteratorNext(&it, &elem, true)) != WJB_DONE)
    {
        if (tok != WJB_ELEM)
            continue;
        if (elem.type != jbvNumeric || out.count >= size)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("pdb_traversal_cursor: cursor_state.%s must be an array of node ids",
                            key)));
        out.ids[out.count++] = DatumGetInt64(DirectFunctionCall1(numeric_int8,
                                                                 NumericGetDatum(elem.val.numeric)));
    }
    return out;
}

/* Append a JSON array of ids to buf. */
static void
cursor_write_ids(StringInfo buf, const int64 *ids, int count)
{
    int         i;

    appendStringInfoChar(buf, '[');
    for (i = 0; i < count; i++)
    {
        if (i > 0)
            appendStringInfoChar(buf, ',');
        appendStringInfo(buf, INT64_FORMAT, ids[i]);
    }
    appendStringInfoChar(buf, ']');
}

/* An int8[] datum of the ids, for a query parameter. */
static Datum
cursor_id_array(const CursorIds *list)
{
    Datum      *d = palloc(sizeof(Datum) * (Size) Max(list->count, 1));
    int         i;

    for (i = 0; i < list->count; i++)
        d[i] = Int64GetDatum(list->ids[i]);
    return PointerGetDatum(construct_array(d, list->count, INT8OID, sizeof(int64),
                                           FLOAT8PASSBYVAL, TYPALIGN_DOUBLE));
}

/*
 * The next level: every node in scope one hop from the frontier in the
 * direction, not in visited, in node id order.  The ids are allocated in
 * ctx.  Runs inside the caller's SPI connection.
 */
static CursorIds
cursor_expand(const CursorIds *frontier, const CursorIds *visited,
              const char *direction, MemoryContext ctx)
{
    StringInfoData sql;
    int         gid = get_current_graph_id();
    bool        out_side = strcmp(direction, "incoming") != 0;
    bool        in_side = strcmp(direction, "outgoing") != 0;
    Oid         types[2] = {INT8ARRAYOID, INT8ARRAYOID};
    Datum       values[2];
    CursorIds   level = {NULL, 0};
    uint64      i;

    initStringInfo(&sql);
    appendStringInfoString(&sql, "SELECT DISTINCT x.node_id FROM (");
    if (out_side)
    {
        appendStringInfoString(&sql, "SELECT n.node_id FROM pdb_edges e ");
        pdb_scope_join(&sql, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfoString(&sql, "JOIN pdb_nodes n ON n.node_id = e.to_node ");
        pdb_scope_join(&sql, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&sql, "WHERE e.from_node IN (SELECT unnest($1))");
    }
    if (out_side && in_side)
        appendStringInfoString(&sql, " UNION ALL ");
    if (in_side)
    {
        appendStringInfoString(&sql, "SELECT n.node_id FROM pdb_edges e ");
        pdb_scope_join(&sql, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfoString(&sql, "JOIN pdb_nodes n ON n.node_id = e.from_node ");
        pdb_scope_join(&sql, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&sql, "WHERE e.to_node IN (SELECT unnest($1))");
    }
    appendStringInfoString(&sql, ") x WHERE x.node_id NOT IN (SELECT unnest($2)) ORDER BY x.node_id");

    values[0] = cursor_id_array(frontier);
    values[1] = cursor_id_array(visited);
    if (SPI_execute_with_args(sql.data, 2, types, values, NULL, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "pdb_traversal_cursor: the neighbor query failed");
    pfree(sql.data);

    if (SPI_processed > (uint64) (MaxAllocSize / sizeof(int64)))
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("pdb_traversal_cursor: a level of " UINT64_FORMAT " nodes is too large",
                        SPI_processed)));
    level.ids = MemoryContextAlloc(ctx, sizeof(int64) * (Size) Max(SPI_processed, 1));
    for (i = 0; i < SPI_processed; i++)
    {
        bool        isnull;

        level.ids[level.count++] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                               SPI_tuptable->tupdesc, 1, &isnull));
    }
    return level;
}

Datum
pdb_traversal_cursor(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;
    CursorState     *state;

    if (SRF_IS_FIRSTCALL())
    {
        MemoryContext   oldcontext;
        TupleDesc       tupdesc;
        int64           start_node;
        int             batch_size;
        char           *direction;
        int             max_depth;
        int             depth = 0;
        CursorIds       frontier;
        CursorIds       remainder = {NULL, 0};
        CursorIds       visited;
        int             take = 0;
        MemoryContext   mcc;

        funcctx = SRF_FIRSTCALL_INIT();
        mcc = funcctx->multi_call_memory_ctx;
        oldcontext = MemoryContextSwitchTo(mcc);

        /* Read the arguments. */
        if (PG_ARGISNULL(0))
            ereport(ERROR,
                    (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                     errmsg("start_node cannot be NULL")));

        start_node = PG_GETARG_INT64(0);
        batch_size = PG_ARGISNULL(1) ? 100 : PG_GETARG_INT32(1);
        direction  = PG_ARGISNULL(2) ? "both" : pdb_direction_text(PG_GETARG_TEXT_PP(2), PDB_DIRECTION_WORDS_LONG);
        max_depth  = PG_ARGISNULL(3) ? 3 : PG_GETARG_INT32(3);

        if (batch_size < 1) batch_size = 1;
        if (batch_size > 10000) batch_size = 10000;
        if (max_depth < 1) max_depth = 1;
        if (max_depth > 10) max_depth = 10;

        /* Read cursor_state through the jsonb C API rather than SPI, which
         * avoids memory context trouble when the call runs under LATERAL. */
        if (!PG_ARGISNULL(4))
        {
            Jsonb      *cursor_jb = PG_GETARG_JSONB_P(4);
            JsonbValue  key_val, *found;

            if (!JB_ROOT_IS_OBJECT(cursor_jb))
                ereport(ERROR,
                        (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                         errmsg("pdb_traversal_cursor: cursor_state must be the object a previous call returned")));
            key_val.type = jbvString;
            key_val.val.string.val = "depth";
            key_val.val.string.len = 5;
            found = findJsonbValueFromContainer(&cursor_jb->root, JB_FOBJECT, &key_val);
            if (found == NULL || found->type != jbvNumeric)
                ereport(ERROR,
                        (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                         errmsg("pdb_traversal_cursor: cursor_state.depth must be a number"),
                         errhint("Pass back the cursor_state the previous call returned.")));
            depth = DatumGetInt32(DirectFunctionCall1(numeric_int4,
                NumericGetDatum(found->val.numeric)));

            frontier = cursor_read_ids(cursor_jb, "frontier", mcc);
            remainder = cursor_read_ids(cursor_jb, "remainder", mcc);
            visited = cursor_read_ids(cursor_jb, "visited", mcc);
        }
        else
        {
            /* The first call: level 0 is start_node alone, already returned. */
            frontier.ids = MemoryContextAlloc(mcc, sizeof(int64));
            frontier.ids[0] = start_node;
            frontier.count = 1;
            visited.ids = MemoryContextAlloc(mcc, sizeof(int64));
            visited.ids[0] = start_node;
            visited.count = 1;
        }

        /* Connect SPI for the level's queries. */
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "pdb_traversal_cursor: SPI_connect failed");

        /*
         * The state and every string it holds are read by the later calls,
         * after SPI_finish: they go in the multi-call context by name, since
         * SPI_connect and each SPI_execute make SPI's own context current.
         */
        state = MemoryContextAllocZero(mcc, sizeof(CursorState));
        state->nodes = MemoryContextAlloc(mcc, sizeof(CursorNode) * batch_size);

        /* A level fully returned is expanded into the next one, which
         * becomes the remainder; nothing of it is returned yet. */
        if (remainder.count == 0 && depth < max_depth && frontier.count > 0)
        {
            CursorIds   level = cursor_expand(&frontier, &visited, direction, mcc);
            int64      *grown;

            if (level.count > 0)
            {
                grown = MemoryContextAlloc(mcc, sizeof(int64) *
                                           ((Size) visited.count + level.count));
                memcpy(grown, visited.ids, sizeof(int64) * (Size) visited.count);
                memcpy(grown + visited.count, level.ids, sizeof(int64) * (Size) level.count);
                visited.ids = grown;
                visited.count += level.count;
            }
            remainder = level;
            frontier.count = 0;
            depth++;
        }

        /* Return the next batch of the level's remainder, with each node's
         * type and properties, and move it to the frontier. */
        take = Min(remainder.count, batch_size);
        if (take > 0)
        {
            CursorIds   batch = {remainder.ids, take};
            Oid         types[1] = {INT8ARRAYOID};
            Datum       values[1];
            int64      *grown;
            uint64      i;
            StringInfoData sql;

            initStringInfo(&sql);
            appendStringInfoString(&sql,
                "SELECT n.node_id, n.node_type, n.properties::text FROM pdb_nodes n ");
            pdb_scope_join(&sql, "n", PDB_SCOPE_NODE, get_current_graph_id());
            appendStringInfoString(&sql, "WHERE n.node_id IN (SELECT unnest($1)) ORDER BY n.node_id");
            values[0] = cursor_id_array(&batch);
            if (SPI_execute_with_args(sql.data, 1, types, values, NULL, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "pdb_traversal_cursor: the node query failed");
            pfree(sql.data);

            for (i = 0; i < SPI_processed && state->count < batch_size; i++)
            {
                bool        isnull;
                Datum       d;
                CursorNode *cn = &state->nodes[state->count++];

                cn->node_id = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                          SPI_tuptable->tupdesc, 1, &isnull));
                cn->depth = depth;
                d = SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 2, &isnull);
                cn->node_type = MemoryContextStrdup(mcc, isnull ? "unknown" : TextDatumGetCString(d));
                d = SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 3, &isnull);
                cn->properties_json = MemoryContextStrdup(mcc, isnull ? "{}" : TextDatumGetCString(d));
            }

            grown = MemoryContextAlloc(mcc, sizeof(int64) * ((Size) frontier.count + take));
            if (frontier.count > 0)
                memcpy(grown, frontier.ids, sizeof(int64) * (Size) frontier.count);
            memcpy(grown + frontier.count, remainder.ids, sizeof(int64) * (Size) take);
            frontier.ids = grown;
            frontier.count += take;
            remainder.ids += take;
            remainder.count -= take;
        }

        /* More is to come while the level has a remainder, or while a
         * deeper level may still be found from it. */
        state->has_more = remainder.count > 0 ||
            (take > 0 && depth < max_depth);

        {
            StringInfoData cj;

            initStringInfo(&cj);
            appendStringInfo(&cj, "{\"depth\": %d, \"frontier\": ", depth);
            cursor_write_ids(&cj, frontier.ids, frontier.count);
            appendStringInfoString(&cj, ", \"remainder\": ");
            cursor_write_ids(&cj, remainder.ids, remainder.count);
            appendStringInfoString(&cj, ", \"visited\": ");
            cursor_write_ids(&cj, visited.ids, visited.count);
            appendStringInfo(&cj, ", \"total_visited\": %d}", visited.count);
            state->cursor_json = MemoryContextStrdup(mcc, cj.data);
        }

        SPI_finish();

        /* Build the result's tuple descriptor. */
        tupdesc = CreateTemplateTupleDesc(6);
        TupleDescInitEntry(tupdesc, 1, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, 2, "depth", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, 3, "node_type", TEXTOID, -1, 0);
        TupleDescInitEntry(tupdesc, 4, "properties", JSONBOID, -1, 0);
        TupleDescInitEntry(tupdesc, 5, "cursor_state", JSONBOID, -1, 0);
        TupleDescInitEntry(tupdesc, 6, "has_more", BOOLOID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (CursorState *)funcctx->user_fctx;

    if (state->call_idx < state->count)
    {
        Datum       values[6];
        bool        nulls[6] = {false, false, false, false, false, false};
        HeapTuple   tuple;
        CursorNode *cn = &state->nodes[state->call_idx];

        values[0] = Int64GetDatum(cn->node_id);
        values[1] = Int32GetDatum(cn->depth);
        values[2] = CStringGetTextDatum(cn->node_type ? cn->node_type : "");
        values[3] = DirectFunctionCall1(jsonb_in,
                        CStringGetDatum(cn->properties_json ?
                            cn->properties_json : "{}"));
        values[4] = DirectFunctionCall1(jsonb_in,
                        CStringGetDatum(state->cursor_json));
        values[5] = BoolGetDatum(state->has_more);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        state->call_idx++;
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
