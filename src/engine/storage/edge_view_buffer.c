/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * edge_view_buffer.c - the rows of a statement on the pdb_edges view
 *
 * pdb_edges is a view over the topology and the payload.  Its row triggers
 * queue each row here, and its statement trigger writes them when the
 * statement ends (_pdb_edges_view_flush).
 *
 * The rows wait in this backend's memory rather than in a temporary table.
 * A table with ON COMMIT DELETE ROWS is truncated at every commit, which
 * costs more than the rest of a small commit, and PREPARE TRANSACTION
 * refuses a transaction that used a temporary table.  The queued rows never
 * outlive the statement, so they need no table: a tuplestore holds them, in
 * memory up to work_mem and in a temporary file past it, so a statement of
 * any size fits.
 *
 * Each subtransaction level has its own tuplestore.  A rolled-back
 * subtransaction discards its level's rows, as a table's rows would roll
 * back with it, and a flush
 * reads only its own level's: a nested statement that fails after its flush
 * cannot lose the outer statement's rows, because it never took them.  Rows
 * left at a level when its subtransaction commits go to the parent's.
 *
 * The stores belong to the top transaction, its memory and its resource
 * owner, so a temporary file survives the subtransaction that spilled it.
 */
#include "postgres.h"

#include "access/htup_details.h"
#include "access/xact.h"
#include "catalog/pg_type.h"
#include "executor/tuptable.h"
#include "fmgr.h"
#include "funcapi.h"
#include "miscadmin.h"
#include "utils/jsonb.h"
#include "utils/memutils.h"
#include "utils/resowner.h"
#include "utils/tuplestore.h"

#include "plexaridb.h"

PG_FUNCTION_INFO_V1(pdb_edge_buf_add);
PG_FUNCTION_INFO_V1(pdb_edge_buf_kinds);
PG_FUNCTION_INFO_V1(pdb_edge_buf_rows);
PG_FUNCTION_INFO_V1(pdb_edge_buf_clear);

#define EB_COLS 11

/* _pdb_edge_buf_kinds()'s bits: what the flush has to run. */
#define EB_INSERT   1
#define EB_PAYLOAD  2           /* an insert with properties or a weight */
#define EB_UPDATE   4
#define EB_DELETE   8

typedef struct EdgeBufLevel
{
    Tuplestorestate *store;
    int64       n;
    int32       kinds;
} EdgeBufLevel;

static EdgeBufLevel *eb_levels = NULL;  /* TopMemoryContext, one per nest level */
static int  eb_cap = 0;
static TupleDesc eb_desc = NULL;
static bool eb_registered = false;

static void
eb_forget(int level)
{
    if (level < eb_cap && eb_levels[level].store != NULL)
    {
        tuplestore_end(eb_levels[level].store);
        eb_levels[level].store = NULL;
    }
    if (level < eb_cap)
    {
        eb_levels[level].n = 0;
        eb_levels[level].kinds = 0;
    }
}

/* Append values to level's store, starting it if it has none. */
static void
eb_put(int level, Datum *values, bool *nulls)
{
    EdgeBufLevel *l = &eb_levels[level];
    MemoryContext oldcxt = MemoryContextSwitchTo(TopTransactionContext);
    ResourceOwner oldowner = CurrentResourceOwner;

    CurrentResourceOwner = TopTransactionResourceOwner;
    if (l->store == NULL)
        l->store = tuplestore_begin_heap(false, false, work_mem);
    tuplestore_putvalues(l->store, eb_desc, values, nulls);
    l->n++;
    CurrentResourceOwner = oldowner;
    MemoryContextSwitchTo(oldcxt);
}

static void
eb_reserve(int level)
{
    if (level >= eb_cap)
    {
        int     ncap = level + 8;

        eb_levels = eb_levels == NULL
            ? MemoryContextAllocExtended(TopMemoryContext, ncap * sizeof(EdgeBufLevel),
                                         MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO)
            : repalloc_huge(eb_levels, ncap * sizeof(EdgeBufLevel));
        memset(eb_levels + eb_cap, 0, (ncap - eb_cap) * sizeof(EdgeBufLevel));
        eb_cap = ncap;
    }
}

/* A subtransaction committed with rows queued: they are its parent's now. */
static void
eb_hand_up(int level)
{
    EdgeBufLevel *from = &eb_levels[level];
    EdgeBufLevel *to;
    TupleTableSlot *slot;

    if (from->store == NULL || level <= 1)
        return;
    eb_reserve(level - 1);
    from = &eb_levels[level];
    to = &eb_levels[level - 1];
    if (to->store == NULL)
    {
        *to = *from;
        memset(from, 0, sizeof(*from));
        return;
    }
    slot = MakeSingleTupleTableSlot(eb_desc, &TTSOpsMinimalTuple);
    tuplestore_rescan(from->store);
    while (tuplestore_gettupleslot(from->store, true, false, slot))
    {
        slot_getallattrs(slot);
        eb_put(level - 1, slot->tts_values, slot->tts_isnull);
    }
    ExecDropSingleTupleTableSlot(slot);
    to->kinds |= from->kinds;
    eb_forget(level);
}

static void
eb_xact_callback(XactEvent event, void *arg)
{
    int     i;

    (void) arg;
    switch (event)
    {
        case XACT_EVENT_COMMIT:
        case XACT_EVENT_PARALLEL_COMMIT:
        case XACT_EVENT_ABORT:
        case XACT_EVENT_PARALLEL_ABORT:
        case XACT_EVENT_PREPARE:
            for (i = 0; i < eb_cap; i++)
                eb_forget(i);
            break;
        default:
            break;
    }
}

static void
eb_subxact_callback(SubXactEvent event, SubTransactionId mySubid,
                    SubTransactionId parentSubid, void *arg)
{
    int     level = GetCurrentTransactionNestLevel();

    (void) mySubid;
    (void) parentSubid;
    (void) arg;
    if (event == SUBXACT_EVENT_ABORT_SUB)
        eb_forget(level);
    else if (event == SUBXACT_EVENT_COMMIT_SUB && level < eb_cap)
        eb_hand_up(level);
}

/* The store's row shape, and the callbacks, on first use in a session. */
static void
eb_register(void)
{
    MemoryContext oldcxt;

    if (eb_registered)
        return;
    oldcxt = MemoryContextSwitchTo(TopMemoryContext);
    eb_desc = CreateTemplateTupleDesc(EB_COLS);
    /* The columns of _pdb_edge_buf_rows, by type: the store never reads
     * them by name. */
    {
        static const Oid types[EB_COLS] = {
            INT8OID, CHAROID, INT8OID, INT8OID, INT8OID, INT8OID,
            INT2OID, INT4OID, BOOLOID, JSONBOID, FLOAT4OID
        };
        int     i;

        for (i = 0; i < EB_COLS; i++)
            TupleDescInitEntry(eb_desc, (AttrNumber) (i + 1), NULL, types[i], -1, 0);
    }
    MemoryContextSwitchTo(oldcxt);
    RegisterXactCallback(eb_xact_callback, NULL);
    RegisterSubXactCallback(eb_subxact_callback, NULL);
    eb_registered = true;
}

/*
 * _pdb_edge_buf_add(op, old_edge_id, edge_id, from_node, to_node,
 *                   edge_type_id, graph_id, in_default, properties, weight)
 */
Datum
pdb_edge_buf_add(PG_FUNCTION_ARGS)
{
    int     level = GetCurrentTransactionNestLevel();
    Datum   values[EB_COLS];
    bool    nulls[EB_COLS];
    char    op;
    int     i;

    if (PG_ARGISNULL(0))
        elog(ERROR, "a pdb_edges buffer row has no op");
    op = PG_GETARG_CHAR(0);
    eb_register();
    eb_reserve(level);
    values[0] = Int64GetDatum(eb_levels[level].n + 1);
    nulls[0] = false;
    for (i = 0; i < EB_COLS - 1; i++)
    {
        nulls[i + 1] = PG_ARGISNULL(i);
        values[i + 1] = nulls[i + 1] ? (Datum) 0 : PG_GETARG_DATUM(i);
    }
    if (!PG_ARGISNULL(8))
        values[9] = PointerGetDatum(PG_GETARG_JSONB_P(8));  /* detoasted copy */
    if (op == 'I')
    {
        Jsonb  *props = nulls[9] ? NULL : DatumGetJsonbP(values[9]);

        eb_levels[level].kinds |= EB_INSERT;
        if (!nulls[10] ||
            (props != NULL && !(JB_ROOT_IS_OBJECT(props) && JB_ROOT_COUNT(props) == 0)))
            eb_levels[level].kinds |= EB_PAYLOAD;
    }
    else if (op == 'U')
        eb_levels[level].kinds |= EB_UPDATE;
    else if (op == 'D')
        eb_levels[level].kinds |= EB_DELETE;
    else
        elog(ERROR, "unknown pdb_edges buffer op \"%c\"", op);
    eb_put(level, values, nulls);
    PG_RETURN_VOID();
}

/* What this level holds, as bits; 0 for nothing queued. */
Datum
pdb_edge_buf_kinds(PG_FUNCTION_ARGS)
{
    int     level = GetCurrentTransactionNestLevel();

    (void) fcinfo;
    PG_RETURN_INT32(level < eb_cap ? eb_levels[level].kinds : 0);
}

/* This level's rows, in the order they were queued. */
Datum
pdb_edge_buf_rows(PG_FUNCTION_ARGS)
{
    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    int     level = GetCurrentTransactionNestLevel();
    TupleTableSlot *slot;

    InitMaterializedSRF(fcinfo, 0);
    if (level >= eb_cap || eb_levels[level].store == NULL)
        return (Datum) 0;
    slot = MakeSingleTupleTableSlot(eb_desc, &TTSOpsMinimalTuple);
    tuplestore_rescan(eb_levels[level].store);
    while (tuplestore_gettupleslot(eb_levels[level].store, true, false, slot))
    {
        slot_getallattrs(slot);
        tuplestore_putvalues(rsinfo->setResult, rsinfo->setDesc,
                             slot->tts_values, slot->tts_isnull);
    }
    ExecDropSingleTupleTableSlot(slot);
    return (Datum) 0;
}

/* Called once the flush has written this level's rows: discard them. */
Datum
pdb_edge_buf_clear(PG_FUNCTION_ARGS)
{
    (void) fcinfo;
    eb_forget(GetCurrentTransactionNestLevel());
    PG_RETURN_VOID();
}
