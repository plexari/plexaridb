/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * label_counts.c - pdb_label_counts written once per transaction
 *
 * The label-count triggers on pdb_nodes compute each statement's per-label
 * deltas from its transition tables and stage them here, instead of
 * updating the counts themselves.  The transaction writes its net deltas
 * once, at PRE_COMMIT (or PRE_PREPARE), as rows of its own in
 * pdb_label_count_deltas: insert-only, so concurrent writers of one label
 * never update a shared row, and REPEATABLE READ and SERIALIZABLE writers
 * both commit.  pdb_label_counts reads the base plus the deltas;
 * pdb_count_store_compact() folds them into the base.
 *
 * The log keeps a watermark per nesting level, so ROLLBACK TO drops a
 * subtransaction's share.  A truncate of pdb_nodes and
 * pdb_count_store_rebuild() write the truth directly: each stages a reset
 * marker, and only the entries after the last surviving marker are
 * applied.
 *
 * The edge counts insert their own delta rows from their triggers
 * (_pdb_edge_type_counts_apply, _pdb_triple_counts_apply) and only report
 * the row count here, so the same fold bounds them.
 *
 * Until the transaction commits, pdb_label_counts shows committed counts;
 * pdb_label_counts_staged() shows what this transaction will add.
 *
 * The node epoch is recorded in the same transaction.  It counts the
 * commits that changed the node set (which node ids exist, with which type
 * and labels), and a reader uses the base's list of nodes only while the
 * epoch is where it was when the base was built.  A statement that
 * inserts, updates or deletes nodes marks the transaction
 * (pdb_store_node_epoch_touch), and the graph store's PRE_COMMIT records
 * the writer once its delta entries are published
 * (pdb_node_epoch_record_writer, called from graph_store.c).
 *
 * The node table's three UPDATE triggers that answer "nothing" to a
 * property write -- the label counts, the node epoch and the property
 * epoch -- are here too, in C: they read the transition tables directly
 * and reach the staging, the mark and the epoch only for a change.
 */
#include "postgres.h"

#include "access/amapi.h"
#include "access/genam.h"
#include "access/heapam.h"
#include "access/htup_details.h"
#include "access/table.h"
#include "access/tableam.h"
#include "access/xact.h"
#include "access/transam.h"
#include "catalog/indexing.h"
#include "catalog/namespace.h"
#include "catalog/pg_am.h"
#include "catalog/pg_namespace.h"
#include "catalog/pg_collation.h"
#include "catalog/pg_index.h"
#include "catalog/pg_operator.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_type.h"
#include "commands/trigger.h"
#include "common/hashfn.h"
#include "executor/spi.h"
#include "executor/tuptable.h"
#include "funcapi.h"
#include "miscadmin.h"
#include "nodes/value.h"
#include "utils/acl.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/datum.h"
#include "utils/fmgroids.h"
#include "utils/guc.h"
#include "utils/hsearch.h"
#include "utils/inval.h"
#include "utils/jsonb.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/tuplestore.h"
#include "utils/xid8.h"
#include "storage/bufmgr.h"
#include "storage/lmgr.h"
#include "storage/lock.h"
#include "storage/predicate.h"
#include "tenant_guard.h"
#include "utils/resowner.h"
#include "utils/rls.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"

#include "plexaridb.h"
#include "pdb_error_codes.h"

PG_FUNCTION_INFO_V1(pdb_count_deltas_note);
PG_FUNCTION_INFO_V1(pdb_label_counts_stage);
PG_FUNCTION_INFO_V1(pdb_label_counts_stage_reset);
PG_FUNCTION_INFO_V1(pdb_label_counts_staged);
PG_FUNCTION_INFO_V1(pdb_store_node_epoch_touch);
PG_FUNCTION_INFO_V1(pdb_label_counts_maintain_upd);
PG_FUNCTION_INFO_V1(pdb_label_counts_maintain_ins);
PG_FUNCTION_INFO_V1(pdb_store_node_epoch_bump_ins);
PG_FUNCTION_INFO_V1(pdb_store_node_epoch_bump_upd);
PG_FUNCTION_INFO_V1(pdb_store_prop_epoch_bump);
PG_FUNCTION_INFO_V1(pdb_registry_changed);
PG_FUNCTION_INFO_V1(pdb_node_fulltext_maintain);
PG_FUNCTION_INFO_V1(pdb_mapped_edge_payload_guard);
PG_FUNCTION_INFO_V1(pdb_store_eprop_epoch_bump);
PG_FUNCTION_INFO_V1(pdb_edge_type_counts_maintain_ins);
PG_FUNCTION_INFO_V1(pdb_triple_counts_maintain_ins);

/* One staged delta; a NULL label is a reset marker. */
typedef struct LcEntry
{
    char   *label;
    int64   delta;
} LcEntry;

static LcEntry *lc_log = NULL;          /* in TopTransactionContext */
static int      lc_count = 0;
static int      lc_cap = 0;
static int     *lc_marks = NULL;        /* log length when each level began */
static int      lc_marks_cap = 0;
static Oid      lc_writer = InvalidOid; /* the role the staging ran as */
static bool     lc_registered = false;
static bool     lc_epoch_touched = false; /* a node-DML statement ran */
static Oid      lc_epoch_writer = InvalidOid; /* the role the epoch touch ran as */
static int64    lc_edge_rows = 0;       /* edge count delta rows this transaction wrote */

/* The extension's own schema, as pg_extension records it.  Never a name a
 * session can set: the commit writes pdb_label_counts as the role the
 * staging ran as, which is the table's owner when the count triggers
 * staged, and the epoch table it bumps is read by every session. */
static const char *
lc_schema(void)
{
    Oid     nsp = pdb_extension_namespace();
    char   *name = OidIsValid(nsp) ? get_namespace_name(nsp) : NULL;

    if (name == NULL)
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_SCHEMA),
                 errmsg("plexaridb: the extension's schema was not found")));
    return name;
}

/* The commit's two writes, each a plan kept for the backend (pdb_keep_plan). */
static SPIPlanPtr lc_deltas_plan = NULL;    /* lc_apply's label deltas */
static SPIPlanPtr lc_writer_plan = NULL;    /* the node epoch's writer row */

/*
 * The kept plan in *slot, prepared from fmt (its one argument is the
 * extension's schema: %s, or %1$s where the text names it more than once)
 * when there is none.  The caller is connected to SPI, holds a snapshot, and
 * has pinned the owner's search path and identity; the plan cache analyses
 * the plan again if the path, or a relation it writes, changes.  The schema
 * is fixed (the control file), so its name in the text cannot go stale.
 */
SPIPlanPtr
pdb_keep_plan(SPIPlanPtr *slot, const char *fmt, int nargs, Oid *types)
{
    SPIPlanPtr  plan;

    if (*slot != NULL)
        return *slot;
    plan = SPI_prepare_cursor(psprintf(fmt, quote_identifier(lc_schema())), nargs, types,
                              CURSOR_OPT_GENERIC_PLAN);
    if (plan == NULL || SPI_keepplan(plan) != 0)
        elog(ERROR, "plexaridb: preparing a kept statement failed: %s",
             SPI_result_code_string(SPI_result));
    *slot = plan;
    return plan;
}

/* The staging serves the count store's triggers, which run as the table's
 * owner.  A role that cannot write the table may not stage deltas that the
 * commit would then write as that owner. */
static void
lc_check_writer(const char *fn)
{
    Oid     rel = pdb_relid("pdb_label_count_deltas");

    if (!OidIsValid(rel) ||
        pg_class_aclcheck(rel, GetUserId(), ACL_INSERT) != ACLCHECK_OK)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("%s: permission denied for table pdb_label_count_deltas", fn),
                 errhint("The count store's triggers call this function.")));
    if (!OidIsValid(lc_writer))
        lc_writer = GetUserId();
}

static void
lc_set_mark(int level, int count)
{
    if (level >= lc_marks_cap)
    {
        int     ncap = level + 16;

        lc_marks = (lc_marks == NULL)
            ? MemoryContextAllocExtended(TopMemoryContext, ncap * sizeof(int), MCXT_ALLOC_HUGE)
            : repalloc_huge(lc_marks, ncap * sizeof(int));
        lc_marks_cap = ncap;
    }
    lc_marks[level] = count;
}

static void
lc_forget(void)
{
    /* The entries went with TopTransactionContext. */
    lc_log = NULL;
    lc_count = 0;
    lc_cap = 0;
    lc_writer = InvalidOid;
    lc_epoch_touched = false;
    lc_epoch_writer = InvalidOid;
    lc_edge_rows = 0;
}

/* The rows this backend inserted straight into a table's heap, without an
 * INSERT statement (the label deltas and the writer's row at commit, a
 * relationship's triple count rows).  pdb_expand_cache_stats reports it, so
 * a test can check that a write took the direct form. */
static int64 lc_rows_direct = 0;

int64
pdb_count_rows_direct(void)
{
    return lc_rows_direct;
}

/* May the role use the schema, as a statement naming a table in it must? */
static bool
lc_schema_usable(Oid nsp, Oid role)
{
#if PG_VERSION_NUM >= 160000
    return object_aclcheck(NamespaceRelationId, nsp, role, ACL_USAGE) == ACLCHECK_OK;
#else
    return pg_namespace_aclcheck(nsp, role, ACL_USAGE) == ACLCHECK_OK;
#endif
}

static bool lc_delta_table_plain(Relation rel, int ncols, const char *const *names,
                                 const Oid *types, Oid role, bool indexed);

/*
 * Open the table's indexes for rows inserted without an INSERT statement,
 * when a plain index insert maintains every one of them whole: a btree of
 * the system's own operator families, with no expression, no predicate, no
 * exclusion, and checked immediately.  Returns NULL otherwise, and the
 * caller writes the rows with its statement.
 */
static CatalogIndexState
lc_simple_indexes(Relation rel)
{
    CatalogIndexState st = CatalogOpenIndexes(rel);
    int         i;

    for (i = 0; i < st->ri_NumIndices; i++)
    {
        IndexInfo  *ii = st->ri_IndexRelationInfo[i];
        Relation    irel = st->ri_IndexRelationDescs[i];
        Form_pg_index ix = irel->rd_index;
        bool        simple = ii->ii_Expressions == NIL && ii->ii_Predicate == NIL &&
            ii->ii_ExclusionOps == NULL && ii->ii_ReadyForInserts &&
            ix->indimmediate && ix->indisvalid &&
            irel->rd_rel->relam == BTREE_AM_OID;
        int         k;

        CHECK_FOR_INTERRUPTS();

        /* the entries are compared by the system's own operator families
         * and collations: the put runs as the committing role, and runs
         * no code a table's owner could have supplied */
        for (k = 0; simple && k < ix->indnkeyatts; k++)
            simple = irel->rd_opfamily[k] < FirstNormalObjectId &&
                irel->rd_indcollation[k] < FirstNormalObjectId;
        if (!simple)
        {
            CatalogCloseIndexes(st);
            return NULL;
        }
    }
    return st;
}

/*
 * PostgreSQL inserts into a heap only under a snapshot the transaction
 * holds (heap_insert asserts one is registered or active): the snapshot is
 * what keeps the transaction's xmin advertised while it reads and writes
 * the table and its TOAST data.  A commit callback runs after the
 * statement's snapshot is gone, so a direct insert made there takes one of
 * its own.  Returns true when it pushed a snapshot the caller must pop.
 */
static bool
lc_direct_insert_snapshot(void)
{
    if (ActiveSnapshotSet())
        return false;
    PushActiveSnapshot(GetTransactionSnapshot());
    return true;
}

/*
 * Insert the transaction's writer row, and its index entry, straight into
 * pdb_store_node_writers.  Returns true when the row is in, false when the
 * table needs the kept INSERT statement instead.  It runs no SQL and no
 * code the table supplies, so it runs as the caller, with no switch to
 * `role`: only that role's right to insert is borrowed.  A transaction puts
 * one row: the key is its own id, so a second insert would only meet the
 * first.
 */
static bool
lc_node_writer_put(Oid role)
{
    static const char *const names[] = {"writer"};
    static const Oid types[] = {XID8OID};
    static FullTransactionId put_by = {0};
    FullTransactionId me = GetTopFullTransactionId();
    Relation    rel;
    bool        put = false;

    if (FullTransactionIdEquals(put_by, me))
        return true;
    rel = table_open(pdb_relid("pdb_store_node_writers"), RowExclusiveLock);
    /* a tenant's rows are written by the INSERT, never past it */
    if (!pdb_tenant_active() && lc_delta_table_plain(rel, 1, names, types, role, true))
    {
        CatalogIndexState ix = lc_simple_indexes(rel);

        if (ix != NULL)
        {
            Datum       values[1];
            bool        nulls[1] = {false};
            HeapTuple   tup;
            bool        pushed = lc_direct_insert_snapshot();

            values[0] = FullTransactionIdGetDatum(me);
            tup = heap_form_tuple(RelationGetDescr(rel), values, nulls);
            CatalogTupleInsertWithInfo(rel, tup, ix);
            heap_freetuple(tup);
            CatalogCloseIndexes(ix);
            if (pushed)
                PopActiveSnapshot();
            CommandCounterIncrement();
            put_by = me;
            lc_rows_direct++;
            put = true;
        }
    }
    table_close(rel, RowExclusiveLock);
    return put;
}

/*
 * pdb_node_epoch_record_writer -- the committing transaction wrote a node:
 * insert its xid into pdb_store_node_writers and advance the shared-memory
 * mirror.  The graph store's PRE_COMMIT and PRE_PREPARE call it AFTER
 * publishing the transaction's delta entries; see the safety argument at
 * the call (graph_store.c, gs_xact_callback).  It runs as the role the
 * epoch touch ran as, the table's owner (the trigger functions run as the
 * owner), so a tenant's node write records itself without a grant on the
 * table.  A touch from a subtransaction that rolled back still records: a
 * writer row with no committed node write only leaves the epoch stale,
 * never wrong.
 */
void
pdb_node_epoch_record_writer(void)
{
    Oid     save_userid;
    int     save_sec;
    int     nest;

    if (!lc_epoch_touched)
        return;
    if (lc_node_writer_put(OidIsValid(lc_epoch_writer) ? lc_epoch_writer : GetUserId()))
    {
        graph_store_node_epoch_bumped();
        return;
    }
    GetUserIdAndSecContext(&save_userid, &save_sec);
    nest = pdb_owner_search_path_pin();
    SetUserIdAndSecContext(OidIsValid(lc_epoch_writer) ? lc_epoch_writer : save_userid,
                           save_sec | SECURITY_LOCAL_USERID_CHANGE |
                           SECURITY_RESTRICTED_OPERATION);
    PG_TRY();
    {
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "pdb_store_node_writers: SPI_connect failed");
        PushActiveSnapshot(GetTransactionSnapshot());
        if (SPI_execute_plan(pdb_keep_plan(&lc_writer_plan,
                                          "INSERT INTO %s.pdb_store_node_writers (writer) "
                                          "VALUES (pg_current_xact_id()) ON CONFLICT DO NOTHING",
                                          0, NULL),
                             NULL, NULL, false, 0) != SPI_OK_INSERT)
            elog(ERROR, "pdb_store_node_writers: the writer's row was not written");
        PopActiveSnapshot();
        SPI_finish();
    }
    PG_FINALLY();
    {
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
    graph_store_node_epoch_bumped();
}

/* Does this transaction have a node write pending?  When it does, readers
 * must not serve it the base's node set, even when the epoch still equals
 * the one the base was built at. */
bool
pdb_node_epoch_pending(void)
{
    return lc_epoch_touched;
}

static void
lc_push(const char *label, int64 delta)
{
    MemoryContext old = MemoryContextSwitchTo(TopTransactionContext);

    if (lc_count == lc_cap)
    {
        int     ncap = lc_cap ? lc_cap * 2 : 64;

        lc_log = (lc_log == NULL)
            ? palloc_extended(ncap * sizeof(LcEntry), MCXT_ALLOC_HUGE)
            : repalloc_huge(lc_log, ncap * sizeof(LcEntry));
        lc_cap = ncap;
    }
    lc_log[lc_count].label = label ? pstrdup(label) : NULL;
    lc_log[lc_count].delta = delta;
    lc_count++;
    MemoryContextSwitchTo(old);
}

static int
lc_entry_cmp(const void *a, const void *b)
{
    return strcmp(((const LcEntry *) a)->label, ((const LcEntry *) b)->label);
}

/* The net delta per label since the last surviving reset marker, sorted by
 * label, zero nets dropped.  Allocated in the current context. */
static int
lc_net(LcEntry **out)
{
    int         start = 0, i, n = 0, k = 0;
    LcEntry    *v;

    *out = NULL;
    for (i = lc_count - 1; i >= 0; i--)
        if (lc_log[i].label == NULL)
        {
            start = i + 1;
            break;
        }
    if (lc_count <= start)
        return 0;
    v = palloc_extended((lc_count - start) * sizeof(LcEntry), MCXT_ALLOC_HUGE);
    for (i = start; i < lc_count; i++)
        v[n++] = lc_log[i];
    qsort(v, n, sizeof(LcEntry), lc_entry_cmp);
    for (i = 0; i < n; i++)
    {
        if (k > 0 && strcmp(v[k - 1].label, v[i].label) == 0)
            v[k - 1].delta += v[i].delta;
        else
            v[k++] = v[i];
    }
    n = 0;
    for (i = 0; i < k; i++)
        if (v[i].delta != 0)
            v[n++] = v[i];
    *out = v;
    return n;
}

/*
 * The bound on the uncompacted deltas, a soft one.  A READ COMMITTED
 * writer that finds at least LC_COMPACT_THRESHOLD rows pending folds them
 * at its commit, provided no other fold holds the lock
 * (pdb_count_fold_lock, which pdb_count_store_compact() takes too).  One
 * that finds the lock taken goes on without folding.  The holder read the
 * deltas before that commit, so it does not fold them either: they wait
 * for the next fold (the janitor's, a build's, or the next writer past the
 * threshold), and until then a reader adds up more than the threshold's
 * worth.  The counts are right either way.
 *
 * A REPEATABLE READ or SERIALIZABLE writer never compacts (the fold's
 * DELETE and base UPDATE could meet rows a later writer moved), nor does a
 * PREPARE: a prepared transaction cannot hold an advisory lock, and it
 * would hold the base rows until COMMIT PREPARED.
 *
 * The fold runs as the role that staged the deltas -- the count store's
 * triggers, which run as the table's owner, so a tenant writer without
 * EXECUTE on the function folds too -- and in a subtransaction, so a
 * failure (a lock or statement timeout) leaves the rows for the next fold
 * instead of aborting the writer's commit.  Where READ COMMITTED writers
 * run, a reader adds up at most about this many rows between folds; the
 * janitor and every store build fold too.
 */
#define LC_COMPACT_THRESHOLD 4096

/* The fold's lock, to the end of the transaction: an advisory lock in the
 * extension's own field.  Waits for it, or (wait false) answers whether it
 * was free. */
bool
pdb_count_fold_lock(bool wait)
{
    LOCKTAG     tag;

    SET_LOCKTAG_ADVISORY(tag, MyDatabaseId, 0, 0, PDB_COUNT_FOLD_LOCK_FIELD);
    return LockAcquire(&tag, ExclusiveLock, false, !wait) != LOCKACQUIRE_NOT_AVAIL;
}

PG_FUNCTION_INFO_V1(pdb_count_fold_lock_sql);

/* _pdb_count_fold_lock(): pdb_count_store_compact's lock. */
Datum
pdb_count_fold_lock_sql(PG_FUNCTION_ARGS)
{
    (void) pdb_count_fold_lock(true);
    PG_RETURN_VOID();
}

/* Would a commit with this many rows pending fold them? */
static bool
lc_compact_due(int64 pending)
{
    return pending >= LC_COMPACT_THRESHOLD && !IsolationUsesXactSnapshot();
}

static void
lc_maybe_compact(int64 pending)
{
    MemoryContext   cxt = CurrentMemoryContext;
    ResourceOwner   owner = CurrentResourceOwner;
    const char     *nsp;

    if (!lc_compact_due(pending))
        return;

    nsp = quote_identifier(lc_schema());
    BeginInternalSubTransaction(NULL);
    MemoryContextSwitchTo(cxt);
    PG_TRY();
    {
        bool    got = pdb_count_fold_lock(false);

        if (got &&
            SPI_execute(psprintf("SELECT %s.pdb_count_store_compact()", nsp), false, 1)
            != SPI_OK_SELECT)
            elog(ERROR, "pdb_count_store_compact: the fold did not run");
        ReleaseCurrentSubTransaction();
        MemoryContextSwitchTo(cxt);
        CurrentResourceOwner = owner;
        if (got)
            graph_store_count_deltas_compacted();
    }
    PG_CATCH();
    {
        ErrorData  *e;

        /* the rows stay for the next fold and the writer's commit goes on,
         * unless the error is one no catch swallows (a cancel) */
        MemoryContextSwitchTo(cxt);
        e = CopyErrorData();
        FlushErrorState();
        RollbackAndReleaseCurrentSubTransaction();
        MemoryContextSwitchTo(cxt);
        CurrentResourceOwner = owner;
        if (pdb_error_never_swallowed(e->sqlerrcode))
            ReThrowError(e);
        FreeErrorData(e);
    }
    PG_END_TRY();
}

/*
 * Insert the net label deltas, and their index entries, straight into the
 * table.  Returns true when the rows are in, false when the table needs the
 * kept INSERT statement instead.  Like the writer's row, this runs as the
 * caller and borrows only `role`'s right to insert.
 */
static bool
lc_label_deltas_put(const LcEntry *net, int n, Oid role)
{
    static const char *const names[] = {"xid", "label", "delta"};
    static const Oid types[] = {XID8OID, TEXTOID, INT8OID};
    Relation    rel = table_open(pdb_relid("pdb_label_count_deltas"), RowExclusiveLock);
    bool        put = false;

    /* a tenant's rows are written by the INSERT, never past it */
    if (!pdb_tenant_active() && lc_delta_table_plain(rel, 3, names, types, role, true))
    {
        CatalogIndexState ix = lc_simple_indexes(rel);

        if (ix != NULL)
        {
            Datum       values[3];
            bool        nulls[3] = {false, false, false};
            int         i;
            bool        pushed = lc_direct_insert_snapshot();

            values[0] = FullTransactionIdGetDatum(GetTopFullTransactionId());
            for (i = 0; i < n; i++)
            {
                HeapTuple   tup;

                CHECK_FOR_INTERRUPTS();
                values[1] = CStringGetTextDatum(net[i].label);
                values[2] = Int64GetDatum(net[i].delta);
                tup = heap_form_tuple(RelationGetDescr(rel), values, nulls);
                CatalogTupleInsertWithInfo(rel, tup, ix);
                heap_freetuple(tup);
                pfree(DatumGetPointer(values[1]));
                lc_rows_direct++;
            }
            CatalogCloseIndexes(ix);
            if (pushed)
                PopActiveSnapshot();
            CommandCounterIncrement();
            put = true;
        }
    }
    table_close(rel, RowExclusiveLock);
    return put;
}

/* The commit's SQL as the writer role: the kept INSERT where the rows were
 * not put directly, and the fold where one is due. */
static void
lc_apply_sql(const LcEntry *net, int n, bool put, int64 pending, bool may_compact)
{
    Oid         save_userid;
    int         save_sec;
    int         nest;

    GetUserIdAndSecContext(&save_userid, &save_sec);
    nest = pdb_owner_search_path_pin();
    SetUserIdAndSecContext(OidIsValid(lc_writer) ? lc_writer : save_userid,
                           save_sec | SECURITY_LOCAL_USERID_CHANGE |
                           SECURITY_RESTRICTED_OPERATION);
    PG_TRY();
    {
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "pdb_label_count_deltas: SPI_connect failed");
        /* PRE_COMMIT runs after the last statement's snapshot is gone; an
         * error below aborts the transaction, which clears the stack. */
        PushActiveSnapshot(GetTransactionSnapshot());
        if (!put)
        {
            if (n > 0)
            {
                Oid         types[2] = {TEXTARRAYOID, INT8ARRAYOID};
                Datum      *labels = palloc_extended(n * sizeof(Datum), MCXT_ALLOC_HUGE);
                Datum      *deltas = palloc_extended(n * sizeof(Datum), MCXT_ALLOC_HUGE);
                Datum       args[2];
                int         i;

                for (i = 0; i < n; i++)
                {
                    labels[i] = CStringGetTextDatum(net[i].label);
                    deltas[i] = Int64GetDatum(net[i].delta);
                }
                args[0] = PointerGetDatum(construct_array(labels, n, TEXTOID, -1, false,
                                                          TYPALIGN_INT));
                args[1] = PointerGetDatum(construct_array(deltas, n, INT8OID, 8,
                                                          FLOAT8PASSBYVAL, TYPALIGN_DOUBLE));
                if (SPI_execute_plan(pdb_keep_plan(&lc_deltas_plan,
                                                  "INSERT INTO %s.pdb_label_count_deltas (xid, label, delta) "
                                                  "SELECT pg_current_xact_id(), l, d FROM unnest($1, $2) AS u(l, d)",
                                                  2, types),
                                     args, NULL, false, 0) != SPI_OK_INSERT)
                    elog(ERROR, "pdb_label_count_deltas: the insert failed");
            }
            pending = graph_store_count_deltas_added(n + lc_edge_rows);
        }
        if (may_compact)
            lc_maybe_compact(pending);
        PopActiveSnapshot();
        SPI_finish();
    }
    PG_FINALLY();
    {
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
}

/* Write the net deltas: one row per label, under this transaction's xid,
 * inserted -- never an update of a row another writer may also write.  The
 * edge count rows are already written; they only join the fold's tally.
 * Rows put directly run no SQL; only a table that needs the statement, or
 * a fold that is due, goes on to SQL as the writer role. */
static void
lc_apply(bool may_compact)
{
    LcEntry    *net = NULL;
    int         n = 0;
    bool        put;
    int64       pending = 0;

    if (lc_count > 0)
        n = lc_net(&net);
    if (n == 0 && lc_edge_rows == 0)
        return;

    put = (n == 0) ||
        lc_label_deltas_put(net, n, OidIsValid(lc_writer) ? lc_writer : GetUserId());
    if (put)
        pending = graph_store_count_deltas_added(n + lc_edge_rows);
    if (!put || (may_compact && lc_compact_due(pending)))
        lc_apply_sql(net, n, put, pending, may_compact);
}

static void
lc_xact_callback(XactEvent event, void *arg)
{
    (void) arg;
    switch (event)
    {
        case XACT_EVENT_PRE_COMMIT:
        case XACT_EVENT_PRE_PREPARE:
            /* PRE_COMMIT: the transaction can still abort if this fails.
             * The node writer is recorded by the graph store's PRE_COMMIT,
             * after it publishes (pdb_node_epoch_record_writer). */
            lc_apply(event == XACT_EVENT_PRE_COMMIT);
            break;
        case XACT_EVENT_COMMIT:
        case XACT_EVENT_PARALLEL_COMMIT:
        case XACT_EVENT_ABORT:
        case XACT_EVENT_PARALLEL_ABORT:
        case XACT_EVENT_PREPARE:
            lc_forget();
            break;
        default:
            break;
    }
}

static void
lc_subxact_callback(SubXactEvent event, SubTransactionId mySubid,
                    SubTransactionId parentSubid, void *arg)
{
    int     level = GetCurrentTransactionNestLevel();

    (void) mySubid;
    (void) parentSubid;
    (void) arg;
    switch (event)
    {
        case SUBXACT_EVENT_START_SUB:
            lc_set_mark(level, lc_count);
            break;
        case SUBXACT_EVENT_ABORT_SUB:
            if (level < lc_marks_cap && lc_count > lc_marks[level])
                lc_count = lc_marks[level];
            break;
        default:
            break;
    }
}

static void
lc_register(void)
{
    int     level, l;

    if (lc_registered)
        return;
    RegisterXactCallback(lc_xact_callback, NULL);
    RegisterSubXactCallback(lc_subxact_callback, NULL);
    lc_registered = true;
    /* The subtransactions open now began before the callbacks existed; the
     * log is empty, so each one's watermark is its start. */
    level = GetCurrentTransactionNestLevel();
    for (l = 1; l <= level; l++)
        lc_set_mark(l, lc_count);
}

/* _pdb_label_counts_stage(labels text[], deltas bigint[]) */
Datum
pdb_label_counts_stage(PG_FUNCTION_ARGS)
{
    Datum  *ld, *dd;
    bool   *ln, *dn;
    int     nl, nd, i;

    if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
        PG_RETURN_VOID();
    lc_check_writer("_pdb_label_counts_stage");
    deconstruct_array(PG_GETARG_ARRAYTYPE_P(0), TEXTOID, -1, false,
                      TYPALIGN_INT, &ld, &ln, &nl);
    deconstruct_array(PG_GETARG_ARRAYTYPE_P(1), INT8OID, 8, FLOAT8PASSBYVAL,
                      TYPALIGN_DOUBLE, &dd, &dn, &nd);
    if (nl != nd)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("_pdb_label_counts_stage: %d labels but %d deltas", nl, nd)));
    lc_register();
    for (i = 0; i < nl; i++)
    {
        char   *l;

        if (ln[i] || dn[i] || DatumGetInt64(dd[i]) == 0)
            continue;
        l = TextDatumGetCString(ld[i]);
        lc_push(l, DatumGetInt64(dd[i]));
        pfree(l);
    }
    PG_RETURN_VOID();
}

/* _pdb_count_deltas_note(n): this transaction inserted n edge count delta
 * rows.  A subtransaction that rolled back still counts: the tally only
 * decides when a fold runs. */
Datum
pdb_count_deltas_note(PG_FUNCTION_ARGS)
{
    lc_check_writer("_pdb_count_deltas_note");
    lc_register();
    lc_edge_rows += PG_GETARG_INT64(0);
    PG_RETURN_VOID();
}

/* A node-DML statement ran in this transaction; the epoch bumps once when
 * it commits.  The SQL entry point and the UPDATE trigger share it. */
static void
lc_epoch_touch(void)
{
    Oid     rel = pdb_relid("pdb_store_node_writers");

    /* The bump triggers run as the table's owner.  A role that cannot
     * write the writers' table may not have the commit write it as that
     * owner. */
    if (!OidIsValid(rel) ||
        pg_class_aclcheck(rel, GetUserId(), ACL_INSERT) != ACLCHECK_OK)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("_pdb_store_node_epoch_touch: permission denied for table pdb_store_node_writers"),
                 errhint("The node epoch's triggers call this function.")));
    lc_register();
    /* The record is made by the graph store's commit callback, after it
     * publishes: it must exist in this backend. */
    graph_store_register_xact_callbacks();
    if (!OidIsValid(lc_epoch_writer))
        lc_epoch_writer = GetUserId();
    lc_epoch_touched = true;
}

/* _pdb_store_node_epoch_touch(): the node-DML triggers' mark. */
Datum
pdb_store_node_epoch_touch(PG_FUNCTION_ARGS)
{
    (void) fcinfo;
    lc_epoch_touch();
    PG_RETURN_VOID();
}

/* ------------------------------------------------------------------------
 * The node table's UPDATE triggers
 *
 * A write that changes only properties leaves every label count and the
 * node set where they were, and the property epoch too unless it writes a
 * registered key.  These triggers read the UPDATE's two transition tables
 * themselves, so that answer is a walk of the rows rather than a planned
 * query over them; what they find goes to the same staging and the same
 * marks that the comments on their SQL declarations describe.  The
 * executor stores a row's old and new versions at one position in the two
 * tables (both are added by one call), so the tables are read in step;
 * equal bytes in a pair are an equal value, and anything else is compared
 * as SQL would compare it.
 * ------------------------------------------------------------------------ */

typedef struct LcPairs
{
    Tuplestorestate *olds;
    Tuplestorestate *news;
    TupleTableSlot *old_slot;
    TupleTableSlot *new_slot;
    TupleDesc   td;
} LcPairs;

static TriggerData *
lc_update_trigger(FunctionCallInfo fcinfo, const char *fn)
{
    TriggerData *trig;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "%s: not called as a trigger", fn);
    trig = (TriggerData *) fcinfo->context;
    if (!TRIGGER_FIRED_BY_UPDATE(trig->tg_event) ||
        !TRIGGER_FIRED_AFTER(trig->tg_event) ||
        !TRIGGER_FIRED_FOR_STATEMENT(trig->tg_event) ||
        trig->tg_oldtable == NULL || trig->tg_newtable == NULL)
        elog(ERROR, "%s: must fire for each UPDATE statement, referencing both transition tables",
             fn);
    return trig;
}

static int
lc_attnum(TupleDesc td, const char *name)
{
    int     i;

    for (i = 0; i < td->natts; i++)
    {
        Form_pg_attribute att = TupleDescAttr(td, i);

        if (!att->attisdropped && strcmp(NameStr(att->attname), name) == 0)
            return i + 1;
    }
    elog(ERROR, "plexaridb: the table has no column \"%s\"", name);
    return 0;                   /* not reached */
}

static void
lc_pairs_begin(LcPairs *p, TriggerData *trig)
{
    p->olds = trig->tg_oldtable;
    p->news = trig->tg_newtable;
    p->td = RelationGetDescr(trig->tg_relation);
    p->old_slot = MakeSingleTupleTableSlot(p->td, &TTSOpsMinimalTuple);
    p->new_slot = MakeSingleTupleTableSlot(p->td, &TTSOpsMinimalTuple);
    tuplestore_rescan(p->olds);
    tuplestore_rescan(p->news);
}

/* The next row of each table; false where that table has ended. */
static void
lc_pairs_next(LcPairs *p, bool *has_old, bool *has_new)
{
    *has_old = tuplestore_gettupleslot(p->olds, true, false, p->old_slot);
    *has_new = tuplestore_gettupleslot(p->news, true, false, p->new_slot);
}

static void
lc_pairs_end(LcPairs *p)
{
    ExecDropSingleTupleTableSlot(p->old_slot);
    ExecDropSingleTupleTableSlot(p->new_slot);
}

/* Both null, or the same stored bytes: the same value.  Different bytes
 * may still be equal values (another toast copy, an array carrying a null
 * bitmap with no null in it), so false means "look". */
static bool
lc_same_bytes(LcPairs *p, int attno)
{
    Form_pg_attribute att = TupleDescAttr(p->td, attno - 1);
    bool    on, nn;
    Datum   od = slot_getattr(p->old_slot, attno, &on);
    Datum   nd = slot_getattr(p->new_slot, attno, &nn);

    if (on || nn)
        return on && nn;
    return datumIsEqual(od, nd, att->attbyval, att->attlen);
}

/* IS DISTINCT FROM under the column's collation. */
static bool
lc_text_distinct(Datum a, bool an, Datum b, bool bn, Oid coll)
{
    if (an || bn)
        return !(an && bn);
    return !DatumGetBool(DirectFunctionCall2Coll(texteq, coll, a, b));
}

static bool
lc_array_distinct(FmgrInfo *eq, Datum a, bool an, Datum b, bool bn, Oid coll)
{
    if (an || bn)
        return !(an && bn);
    return !DatumGetBool(FunctionCall2Coll(eq, coll, a, b));
}

/* --- label counts ------------------------------------------------------ */

typedef struct LcLabelKey
{
    const char *s;
    int         len;
} LcLabelKey;

typedef struct LcLabelSum
{
    LcLabelKey  key;
    int64       delta;
    int64       last_row;       /* the row that last counted it */
} LcLabelSum;

static uint32
lc_label_hash(const void *key, Size keysize)
{
    const LcLabelKey *k = (const LcLabelKey *) key;

    (void) keysize;
    return hash_bytes((const unsigned char *) k->s, k->len);
}

static int
lc_label_match(const void *a, const void *b, Size keysize)
{
    const LcLabelKey *x = (const LcLabelKey *) a;
    const LcLabelKey *y = (const LcLabelKey *) b;

    (void) keysize;
    return !(x->len == y->len && memcmp(x->s, y->s, x->len) == 0);
}

/* The per-label sums of one statement, keyed by the label's bytes. */
static HTAB *
lc_sums_create(MemoryContext cxt)
{
    HASHCTL     ctl;

    memset(&ctl, 0, sizeof(ctl));
    ctl.keysize = sizeof(LcLabelKey);
    ctl.entrysize = sizeof(LcLabelSum);
    ctl.hash = lc_label_hash;
    ctl.match = lc_label_match;
    ctl.hcxt = cxt;
    return hash_create("pdb label count sums", 64, &ctl,
                       HASH_ELEM | HASH_FUNCTION | HASH_COMPARE | HASH_CONTEXT);
}

/* Stage every label whose sum is not zero, as _pdb_label_counts_stage
 * stages its arrays; where none is, nothing is checked. */
static void
lc_sums_stage(HTAB *sums)
{
    HASH_SEQ_STATUS seq;
    LcLabelSum *e;
    LcLabelSum **moved = palloc_extended(sizeof(LcLabelSum *) *
                                         Max(hash_get_num_entries(sums), 1),
                                         MCXT_ALLOC_HUGE);
    int         nmoved = 0;
    int         i;

    hash_seq_init(&seq, sums);
    while ((e = (LcLabelSum *) hash_seq_search(&seq)) != NULL)
        if (e->delta != 0)
            moved[nmoved++] = e;
    if (nmoved > 0)
    {
        lc_check_writer("_pdb_label_counts_stage");
        lc_register();
        for (i = 0; i < nmoved; i++)
            lc_push(moved[i]->key.s, moved[i]->delta);
    }
    pfree(moved);
}

/* Add sign for each distinct non-null label of one row's array: a NULL
 * array or element counts nothing, a label the array repeats counts once
 * (DISTINCT over text, whose collation -- the database's, deterministic --
 * compares bytes). */
static void
lc_count_row(HTAB *sums, MemoryContext keycxt, Datum labels, bool isnull,
             int64 row, int64 sign)
{
    Datum  *elems;
    bool   *nulls;
    int     n;
    int     i;

    if (isnull)
        return;
    deconstruct_array(DatumGetArrayTypeP(labels), TEXTOID, -1, false, TYPALIGN_INT,
                      &elems, &nulls, &n);
    for (i = 0; i < n; i++)
    {
        LcLabelKey  k;
        LcLabelSum *e;
        bool        found;

        if (nulls[i])
            continue;
        k.s = VARDATA_ANY(DatumGetPointer(elems[i]));
        k.len = VARSIZE_ANY_EXHDR(DatumGetPointer(elems[i]));
        e = (LcLabelSum *) hash_search(sums, &k, HASH_ENTER, &found);
        if (!found)
        {
            char   *copy = MemoryContextAlloc(keycxt, k.len + 1);

            memcpy(copy, k.s, k.len);
            copy[k.len] = '\0';
            e->key.s = copy;
            e->key.len = k.len;
            e->delta = 0;
            e->last_row = -1;
        }
        if (e->last_row == row)
            continue;
        e->last_row = row;
        e->delta += sign;
    }
}

/*
 * _pdb_label_counts_maintain_upd -- AFTER UPDATE on pdb_nodes, FOR EACH
 * STATEMENT, REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows.
 * Stages, per label, the new rows carrying it less the old rows carrying
 * it; a label whose sum is zero is not staged.  A pair whose label arrays
 * are the same bytes adds as much as it takes away and is passed over, so
 * a property write stages nothing and checks nothing.
 */
Datum
pdb_label_counts_maintain_upd(PG_FUNCTION_ARGS)
{
    TriggerData *trig = lc_update_trigger(fcinfo, "_pdb_label_counts_maintain_upd");
    const char *skip = GetConfigOption("plexaridb.skip_count_store", true, false);
    LcPairs     p;
    int         a_labels;
    MemoryContext cxt;
    MemoryContext rowcxt;
    HTAB       *sums = NULL;
    int64       row = 0;

    if (skip != NULL && strcmp(skip, "on") == 0)
        return PointerGetDatum(NULL);

    lc_pairs_begin(&p, trig);
    a_labels = lc_attnum(p.td, "node_labels");
    cxt = AllocSetContextCreate(CurrentMemoryContext, "pdb label count sums",
                                ALLOCSET_DEFAULT_SIZES);
    rowcxt = AllocSetContextCreate(cxt, "pdb label count row", ALLOCSET_DEFAULT_SIZES);
    for (;;)
    {
        bool        has_old;
        bool        has_new;
        bool        isnull;
        MemoryContext old;

        CHECK_FOR_INTERRUPTS();
        lc_pairs_next(&p, &has_old, &has_new);
        if (!has_old && !has_new)
            break;
        if (has_old && has_new && lc_same_bytes(&p, a_labels))
            continue;
        if (sums == NULL)
            sums = lc_sums_create(cxt);
        old = MemoryContextSwitchTo(rowcxt);
        if (has_old)
        {
            Datum       labels = slot_getattr(p.old_slot, a_labels, &isnull);

            lc_count_row(sums, cxt, labels, isnull, row++, -1);
        }
        if (has_new)
        {
            Datum       labels = slot_getattr(p.new_slot, a_labels, &isnull);

            lc_count_row(sums, cxt, labels, isnull, row++, 1);
        }
        MemoryContextSwitchTo(old);
        MemoryContextReset(rowcxt);
    }
    lc_pairs_end(&p);

    if (sums != NULL)
        lc_sums_stage(sums);
    MemoryContextDelete(cxt);
    return PointerGetDatum(NULL);
}

/* The trigger data of fn, which fires after each INSERT statement and
 * names the new rows; anything else is refused. */
static TriggerData *
lc_insert_trigger(FunctionCallInfo fcinfo, const char *fn)
{
    TriggerData *trig;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "%s: not called as a trigger", fn);
    trig = (TriggerData *) fcinfo->context;
    if (!TRIGGER_FIRED_BY_INSERT(trig->tg_event) ||
        !TRIGGER_FIRED_AFTER(trig->tg_event) ||
        !TRIGGER_FIRED_FOR_STATEMENT(trig->tg_event) ||
        trig->tg_newtable == NULL)
        elog(ERROR, "%s: must fire after each INSERT statement, referencing the new rows", fn);
    return trig;
}

/*
 * _pdb_label_counts_maintain_ins -- AFTER INSERT on pdb_nodes, FOR EACH
 * STATEMENT, REFERENCING NEW TABLE AS new_rows.  Stages, per label, the
 * number of new rows whose array holds it: a row counts once for a label
 * it repeats, and a NULL array or element counts nothing.  A statement
 * that inserted no row stages nothing and checks nothing.
 */
Datum
pdb_label_counts_maintain_ins(PG_FUNCTION_ARGS)
{
    TriggerData *trig = lc_insert_trigger(fcinfo, "_pdb_label_counts_maintain_ins");
    const char *skip = GetConfigOption("plexaridb.skip_count_store", true, false);
    TupleDesc   td;
    TupleTableSlot *slot;
    int         a_labels;
    MemoryContext cxt;
    MemoryContext rowcxt;
    HTAB       *sums;
    int64       row = 0;

    if (skip != NULL && strcmp(skip, "on") == 0)
        return PointerGetDatum(NULL);
    if (tuplestore_tuple_count(trig->tg_newtable) == 0)
        return PointerGetDatum(NULL);

    td = RelationGetDescr(trig->tg_relation);
    a_labels = lc_attnum(td, "node_labels");
    cxt = AllocSetContextCreate(CurrentMemoryContext, "pdb label count sums",
                                ALLOCSET_DEFAULT_SIZES);
    rowcxt = AllocSetContextCreate(cxt, "pdb label count row", ALLOCSET_DEFAULT_SIZES);
    sums = lc_sums_create(cxt);
    slot = MakeSingleTupleTableSlot(td, &TTSOpsMinimalTuple);
    tuplestore_rescan(trig->tg_newtable);
    while (tuplestore_gettupleslot(trig->tg_newtable, true, false, slot))
    {
        bool        isnull;
        Datum       labels;
        MemoryContext old;

        CHECK_FOR_INTERRUPTS();
        old = MemoryContextSwitchTo(rowcxt);
        labels = slot_getattr(slot, a_labels, &isnull);
        lc_count_row(sums, cxt, labels, isnull, row++, 1);
        MemoryContextSwitchTo(old);
        MemoryContextReset(rowcxt);
    }
    ExecDropSingleTupleTableSlot(slot);
    tuplestore_rescan(trig->tg_newtable);
    lc_sums_stage(sums);
    MemoryContextDelete(cxt);
    return PointerGetDatum(NULL);
}

/*
 * _pdb_store_node_epoch_bump_ins -- AFTER INSERT on pdb_nodes, FOR EACH
 * STATEMENT, REFERENCING NEW TABLE AS new_rows: a statement that inserted
 * a row changed the node set, and one that inserted none marks nothing.
 */
Datum
pdb_store_node_epoch_bump_ins(PG_FUNCTION_ARGS)
{
    TriggerData *trig = lc_insert_trigger(fcinfo, "_pdb_store_node_epoch_bump_ins");

    if (tuplestore_tuple_count(trig->tg_newtable) > 0)
        lc_epoch_touch();
    return PointerGetDatum(NULL);
}

/* --- node epoch -------------------------------------------------------- */

typedef struct LcTypeLabels
{
    Datum       type;
    bool        type_null;
    Datum       labels;
    bool        labels_null;
} LcTypeLabels;

typedef struct LcNodeRows
{
    int64       id;
    List       *rows;           /* LcTypeLabels of each new row holding the id */
} LcNodeRows;

/*
 * The test the trigger's SQL declaration describes: an old row whose id no
 * new row holds, or whose new row (any, by id) has a distinct type or
 * label array, changed the node set.
 */
static bool
lc_node_set_changed(LcPairs *p, int a_id, int a_type, int a_labels)
{
    Form_pg_attribute ta = TupleDescAttr(p->td, a_type - 1);
    Form_pg_attribute la = TupleDescAttr(p->td, a_labels - 1);
    MemoryContext cxt = AllocSetContextCreate(CurrentMemoryContext, "pdb node epoch rows",
                                              ALLOCSET_DEFAULT_SIZES);
    MemoryContext old = MemoryContextSwitchTo(cxt);
    HASHCTL     ctl;
    HTAB       *byid;
    FmgrInfo    array_eq_fn;
    bool        changed = false;

    memset(&ctl, 0, sizeof(ctl));
    ctl.keysize = sizeof(int64);
    ctl.entrysize = sizeof(LcNodeRows);
    ctl.hcxt = cxt;
    byid = hash_create("pdb node epoch rows", 256, &ctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    fmgr_info_cxt(F_ARRAY_EQ, &array_eq_fn, cxt);

    tuplestore_rescan(p->news);
    while (tuplestore_gettupleslot(p->news, true, false, p->new_slot))
    {
        bool        isnull;
        Datum       d = slot_getattr(p->new_slot, a_id, &isnull);
        int64       id;
        LcNodeRows *e;
        LcTypeLabels *r;
        bool        found;

        CHECK_FOR_INTERRUPTS();
        if (isnull)
            continue;           /* joins no old row */
        id = DatumGetInt64(d);
        e = (LcNodeRows *) hash_search(byid, &id, HASH_ENTER, &found);
        if (!found)
            e->rows = NIL;
        r = palloc(sizeof(LcTypeLabels));
        d = slot_getattr(p->new_slot, a_type, &r->type_null);
        r->type = r->type_null ? (Datum) 0 : datumCopy(d, ta->attbyval, ta->attlen);
        d = slot_getattr(p->new_slot, a_labels, &r->labels_null);
        r->labels = r->labels_null ? (Datum) 0 : datumCopy(d, la->attbyval, la->attlen);
        e->rows = lappend(e->rows, r);
    }

    tuplestore_rescan(p->olds);
    while (!changed && tuplestore_gettupleslot(p->olds, true, false, p->old_slot))
    {
        bool        id_null;
        bool        type_null;
        bool        labels_null;
        Datum       id = slot_getattr(p->old_slot, a_id, &id_null);
        Datum       type = slot_getattr(p->old_slot, a_type, &type_null);
        Datum       labels = slot_getattr(p->old_slot, a_labels, &labels_null);
        int64       key;
        LcNodeRows *e;
        ListCell   *lc;

        CHECK_FOR_INTERRUPTS();
        if (id_null)
        {
            changed = true;
            break;
        }
        key = DatumGetInt64(id);
        e = (LcNodeRows *) hash_search(byid, &key, HASH_FIND, NULL);
        if (e == NULL)
        {
            changed = true;
            break;
        }
        foreach(lc, e->rows)
        {
            LcTypeLabels *r = (LcTypeLabels *) lfirst(lc);

            if (lc_text_distinct(r->type, r->type_null, type, type_null, ta->attcollation) ||
                lc_array_distinct(&array_eq_fn, r->labels, r->labels_null, labels, labels_null,
                                  la->attcollation))
            {
                changed = true;
                break;
            }
        }
    }
    MemoryContextSwitchTo(old);
    MemoryContextDelete(cxt);
    return changed;
}

/*
 * _pdb_store_node_epoch_bump_upd -- AFTER UPDATE on pdb_nodes, FOR EACH
 * STATEMENT, REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows.
 * Marks the transaction when the statement changed the node set: a row
 * whose id, type or labels differ between its versions.  When every pair
 * holds the same bytes in all three nothing changed; otherwise the old
 * rows are matched to the new by id.
 */
Datum
pdb_store_node_epoch_bump_upd(PG_FUNCTION_ARGS)
{
    TriggerData *trig = lc_update_trigger(fcinfo, "_pdb_store_node_epoch_bump_upd");
    LcPairs     p;
    int         a_id;
    int         a_type;
    int         a_labels;
    bool        same = true;

    lc_pairs_begin(&p, trig);
    a_id = lc_attnum(p.td, "node_id");
    a_type = lc_attnum(p.td, "node_type");
    a_labels = lc_attnum(p.td, "node_labels");
    for (;;)
    {
        bool        has_old;
        bool        has_new;

        CHECK_FOR_INTERRUPTS();
        lc_pairs_next(&p, &has_old, &has_new);
        if (!has_old && !has_new)
            break;
        if (!has_old || !has_new || !lc_same_bytes(&p, a_id) ||
            !lc_same_bytes(&p, a_type) || !lc_same_bytes(&p, a_labels))
        {
            same = false;
            break;
        }
    }
    if (!same && lc_node_set_changed(&p, a_id, a_type, a_labels))
        lc_epoch_touch();
    lc_pairs_end(&p);
    return PointerGetDatum(NULL);
}

/* --- property epoch ---------------------------------------------------- */

typedef struct LcRegistered
{
    text       *node_type;
    text       *prop_key;
} LcRegistered;

/*
 * What the registries say, kept by the backend: the (node type, key) rows of
 * both property registries, and whether any full-text index is registered.
 * A write of a registry table invalidates the table's relcache entry
 * (pdb_registry_changed, a trigger on each), which every backend hears and
 * the callback turns into a reload at the next use.  A load reads under the
 * latest snapshot, not the transaction's: an answer older than an
 * invalidation already heard would stay.
 */
static bool lc_reg_callback_registered = false;
static uint64 lc_reg_invals = 0;    /* invalidations heard, of either cache */
static Oid  lc_hot_oid = InvalidOid;
static Oid  lc_cols_oid = InvalidOid;
static Oid  lc_ft_oid = InvalidOid;
static bool lc_reg_valid = false;
static MemoryContext lc_reg_cxt = NULL;
static LcRegistered *lc_reg = NULL;
static int  lc_nreg = 0;
static int  lc_reg_cap = 0;
static bool lc_ft_valid = false;
static bool lc_ft_any = false;

static void
lc_registry_callback(Datum arg, Oid relid)
{
    (void) arg;
    if (relid == InvalidOid || relid == lc_hot_oid || relid == lc_cols_oid)
        lc_reg_valid = false;
    if (relid == InvalidOid || relid == lc_ft_oid)
        lc_ft_valid = false;
    lc_reg_invals++;
}

/* Hear what there is to hear before answering: this statement's own
 * registry writes (the command boundary delivers them, and lets the scan see
 * their rows) and other backends' commits. */
static void
lc_registry_heard(void)
{
    if (!lc_reg_callback_registered)
    {
        CacheRegisterRelcacheCallback(lc_registry_callback, (Datum) 0);
        lc_reg_callback_registered = true;
    }
    CommandCounterIncrement();
    AcceptInvalidationMessages();
}

/* Every row of a registry table the latest snapshot sees, to row() until
 * it answers false.  A table that is not there has no rows. */
static void
lc_registry_scan(Oid relid, bool (*row) (TupleTableSlot *slot, TupleDesc td))
{
    Relation    rel;
    Snapshot    snap;
    TupleTableSlot *slot;
    TableScanDesc scan;

    if (!OidIsValid(relid))
        return;
    rel = table_open(relid, AccessShareLock);
    snap = RegisterSnapshot(GetLatestSnapshot());
    slot = table_slot_create(rel, NULL);
    scan = table_beginscan(rel, snap, 0, NULL);
    while (table_scan_getnextslot(scan, ForwardScanDirection, slot))
    {
        CHECK_FOR_INTERRUPTS();
        if (!row(slot, RelationGetDescr(rel)))
            break;
    }
    table_endscan(scan);
    ExecDropSingleTupleTableSlot(slot);
    UnregisterSnapshot(snap);
    table_close(rel, AccessShareLock);
}

static bool
lc_registry_row(TupleTableSlot *slot, TupleDesc td)
{
    bool        tn;
    bool        kn;
    Datum       t = slot_getattr(slot, lc_attnum(td, "node_type"), &tn);
    Datum       k = slot_getattr(slot, lc_attnum(td, "prop_key"), &kn);
    MemoryContext old = MemoryContextSwitchTo(lc_reg_cxt);

    if (lc_nreg == lc_reg_cap)
    {
        lc_reg_cap = Max(lc_reg_cap * 2, 16);
        lc_reg = lc_reg == NULL
            ? palloc_extended(sizeof(LcRegistered) * lc_reg_cap, MCXT_ALLOC_HUGE)
            : repalloc_huge(lc_reg, sizeof(LcRegistered) * lc_reg_cap);
    }
    lc_reg[lc_nreg].node_type = tn ? NULL : DatumGetTextPCopy(t);
    lc_reg[lc_nreg].prop_key = kn ? NULL : DatumGetTextPCopy(k);
    lc_nreg++;
    MemoryContextSwitchTo(old);
    return true;
}

/* Both registries' rows.  The array is the backend's and stands until the
 * next call. */
static int
lc_registry_cached(LcRegistered **out)
{
    lc_registry_heard();
    if (!lc_reg_valid)
    {
        uint64      heard;

        if (lc_reg_cxt == NULL)
            lc_reg_cxt = AllocSetContextCreate(TopMemoryContext, "pdb property registries",
                                               ALLOCSET_SMALL_SIZES);
        else
            MemoryContextReset(lc_reg_cxt);
        lc_reg = NULL;
        lc_nreg = 0;
        lc_reg_cap = 0;
        lc_hot_oid = pdb_relid("pdb_store_hot_properties");
        lc_cols_oid = pdb_relid("pdb_store_node_columns");
        heard = lc_reg_invals;
        lc_registry_scan(lc_hot_oid, lc_registry_row);
        lc_registry_scan(lc_cols_oid, lc_registry_row);
        /* An invalidation heard while reading may be of a row the scan
         * passed: these rows answer this call and no later one. */
        lc_reg_valid = (heard == lc_reg_invals);
    }
    *out = lc_reg;
    return lc_nreg;
}

static bool
lc_fulltext_row(TupleTableSlot *slot, TupleDesc td)
{
    (void) slot;
    (void) td;
    lc_ft_any = true;
    return false;
}

/* Is any full-text index registered? */
static bool
lc_fulltext_any(void)
{
    lc_registry_heard();
    if (!lc_ft_valid)
    {
        uint64      heard;

        lc_ft_any = false;
        lc_ft_oid = pdb_relid("pdb_node_fulltext_indexes");
        heard = lc_reg_invals;
        lc_registry_scan(lc_ft_oid, lc_fulltext_row);
        lc_ft_valid = (heard == lc_reg_invals);
    }
    return lc_ft_any;
}

/*
 * _pdb_registry_changed -- BEFORE INSERT OR UPDATE OR DELETE on a registry
 * table, FOR EACH ROW, enabled always: every backend drops what it keeps of
 * that table.  A row trigger, since logical replication's apply fires no
 * other, and a BEFORE one, so that a statement that both registers and
 * writes nodes has said so by the time its node triggers ask.  TRUNCATE
 * invalidates the entry by itself.
 *
 * The trigger's arguments name the columns the backends keep; an UPDATE that
 * leaves them as they were (all of them, with no argument) changes no
 * answer and does nothing here.
 *
 * A commit is visible to snapshots before its invalidations are sent, so a
 * node write beginning in between would answer from what it kept and miss
 * the registration.  Node writers therefore wait for the registering
 * transaction, as they do for CREATE CONSTRAINT: the lock goes after the
 * invalidations have, and a writer that waited for it hears them before it
 * runs.  A writer already past it finishes first.
 */
Datum
pdb_registry_changed(PG_FUNCTION_ARGS)
{
    TriggerData *trig = (TriggerData *) fcinfo->context;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "_pdb_registry_changed: not called as a trigger");
    if (!TRIGGER_FIRED_BEFORE(trig->tg_event) || !TRIGGER_FIRED_FOR_ROW(trig->tg_event))
        elog(ERROR, "_pdb_registry_changed: must fire before each row");
    if (TRIGGER_FIRED_BY_UPDATE(trig->tg_event))
    {
        TupleDesc   td = RelationGetDescr(trig->tg_relation);
        bool        same = true;
        int         i;

        for (i = 0; i < trig->tg_trigger->tgnargs && same; i++)
        {
            int         att = SPI_fnumber(td, trig->tg_trigger->tgargs[i]);
            char       *was;
            char       *now;

            if (att <= 0)
                elog(ERROR, "_pdb_registry_changed: no column \"%s\"",
                     trig->tg_trigger->tgargs[i]);
            was = SPI_getvalue(trig->tg_trigtuple, td, att);
            now = SPI_getvalue(trig->tg_newtuple, td, att);
            same = (was == NULL || now == NULL) ? was == now : strcmp(was, now) == 0;
        }
        if (same)
            return PointerGetDatum(trig->tg_newtuple);
    }
    LockRelationOid(pdb_relid("pdb_nodes"), ShareRowExclusiveLock);
    CacheInvalidateRelcacheByRelid(RelationGetRelid(trig->tg_relation));
    return PointerGetDatum(TRIGGER_FIRED_BY_UPDATE(trig->tg_event)
                           ? trig->tg_newtuple : trig->tg_trigtuple);
}

/*
 * The function a trigger is handing its rows to at this moment, or NULL.
 * A function that reads a trigger's transition tables with its owner's
 * rights asks for its own name here before anything else
 * (_pdb_trigger_forwarded), so it runs only when one of this extension's
 * C trigger functions, having checked where it is attached, called it.
 */
static const char *forwarded_rows_fn = NULL;

/*
 * Hand a trigger's call to the trigger function rows_fn of the
 * extension's schema, which reads this trigger's transition tables as its
 * own, and answer what it returned.  By the catalog's key: a lookup by name
 * would ask the writing role for a privilege on the schema, which a
 * trigger's firing never asked of it.
 */
static Datum
trigger_forward(TriggerData *trig, const char *fn, const char *rows_fn)
{
    Oid         rows_oid;
    FmgrInfo    flinfo;
    Datum       result = (Datum) 0;
    const char *outer = forwarded_rows_fn;
    LOCAL_FCINFO(rows_fcinfo, 0);

    rows_oid = GetSysCacheOid3(PROCNAMEARGSNSP, Anum_pg_proc_oid,
                               CStringGetDatum(rows_fn),
                               PointerGetDatum(buildoidvector(NULL, 0)),
                               ObjectIdGetDatum(pdb_extension_namespace()));
    if (!OidIsValid(rows_oid))
        elog(ERROR, "%s: %s is not installed", fn, rows_fn);
    fmgr_info(rows_oid, &flinfo);
    InitFunctionCallInfoData(*rows_fcinfo, &flinfo, 0, InvalidOid, (Node *) trig, NULL);
    forwarded_rows_fn = rows_fn;
    PG_TRY();
    {
        result = FunctionCallInvoke(rows_fcinfo);
        if (rows_fcinfo->isnull)
            result = PointerGetDatum(NULL);
    }
    PG_FINALLY();
    {
        forwarded_rows_fn = outer;
    }
    PG_END_TRY();
    return result;
}

void
pdb_trigger_call_rows(TriggerData *trig, const char *fn, const char *rows_fn)
{
    (void) trigger_forward(trig, fn, rows_fn);
}

/*
 * _pdb_trigger_forwarded(fn text) -- the first statement of every trigger
 * function that reads a transition table with its owner's rights.  Passes
 * once when a C trigger function of this extension is handing its call to
 * fn, and refuses otherwise: such a function attached to a table directly
 * would take, as the rows of one of the extension's tables, whatever rows
 * that table's owner wrote into it.
 */
PG_FUNCTION_INFO_V1(_pdb_trigger_forwarded);
Datum
_pdb_trigger_forwarded(PG_FUNCTION_ARGS)
{
    char       *fn = text_to_cstring(PG_GETARG_TEXT_PP(0));

    if (forwarded_rows_fn == NULL || strcmp(forwarded_rows_fn, fn) != 0)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("%s runs only from the trigger the plexaridb extension attaches it to", fn)));
    forwarded_rows_fn = NULL;
    PG_RETURN_VOID();
}

/*
 * Where each trigger function served by pdb_definer_trigger may be
 * attached: the extension's table (NULL for a source table of a mapped
 * graph, which is any table), and for each event the names its trigger
 * must give the old and the new transition table (NULL for none; an event
 * with neither is not served).  row_delete also serves a row trigger
 * before a delete.
 */
typedef struct DefinerTrigger
{
    const char *fn;
    const char *table;
    const char *ins_new;
    const char *upd_old;
    const char *upd_new;
    const char *del_old;
    bool        row_delete;
} DefinerTrigger;

static const DefinerTrigger definer_triggers[] = {
    {"_pdb_node_graphs_maintain", "pdb_nodes", "new_nodes", NULL, NULL, NULL, false},
    {"_pdb_edge_cascade_delete", "pdb_edges_topology", NULL, NULL, NULL, "old_edges", false},
    {"_pdb_label_counts_maintain_del", "pdb_nodes", NULL, NULL, NULL, "old_rows", false},
    {"_pdb_edge_type_counts_maintain_del", "pdb_edges_topology", NULL, NULL, NULL, "old_rows", false},
    {"_pdb_edge_type_counts_maintain_upd", "pdb_edges_topology", NULL, "old_rows", "new_rows", NULL, false},
    {"_pdb_triple_counts_maintain_del", "pdb_edges_topology", NULL, NULL, NULL, "old_rows", false},
    {"_pdb_triple_counts_maintain_upd", "pdb_edges_topology", NULL, "old_rows", "new_rows", NULL, false},
    {"_pdb_store_node_epoch_bump_del", "pdb_nodes", NULL, NULL, NULL, "old_rows", false},
    {"_pdb_vchange_stmt_insert", NULL, "new_rows", NULL, NULL, NULL, false},
    {"_pdb_vchange_stmt_update", NULL, NULL, "old_rows", "new_rows", NULL, false},
    {"_pdb_vchange_stmt_delete", NULL, NULL, NULL, NULL, "old_rows", false},
    {"pdb_cdc_node_trigger", "pdb_nodes", "new_rows", NULL, "new_rows", "old_rows", false},
    {"pdb_cdc_edge_trigger", "pdb_edges_topology", "new_rows", NULL, NULL, NULL, true},
};

/* Whether a trigger's transition table name is the expected one; both may
 * be none. */
static bool
transition_named(const char *have, const char *want)
{
    return (have == NULL || want == NULL) ? have == want : strcmp(have, want) == 0;
}

/*
 * pdb_definer_trigger -- the trigger function in front of each function of
 * definer_triggers.  The work is in a function of the same name with _rows
 * added, which runs with its owner's rights over this trigger's transition
 * tables.  This front checks, before that function sees a row, that the
 * trigger is on the table the function maintains and names the transition
 * tables the function reads, at the event and level it is written for.
 */
PG_FUNCTION_INFO_V1(pdb_definer_trigger);
Datum
pdb_definer_trigger(PG_FUNCTION_ARGS)
{
    TriggerData *trig = (TriggerData *) fcinfo->context;
    const DefinerTrigger *def = NULL;
    char       *fn;
    bool        ok;

    if (!CALLED_AS_TRIGGER(fcinfo))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("this function runs only as a trigger")));
    fn = get_func_name(fcinfo->flinfo->fn_oid);
    if (fn != NULL && get_func_namespace(fcinfo->flinfo->fn_oid) == pdb_extension_namespace())
        for (int i = 0; i < lengthof(definer_triggers); i++)
            if (strcmp(fn, definer_triggers[i].fn) == 0)
                def = &definer_triggers[i];
    if (def == NULL)
        elog(ERROR, "pdb_definer_trigger serves no function named %s", fn ? fn : "?");

    ok = def->table == NULL ||
        RelationGetRelid(trig->tg_relation) == pdb_relid(def->table);
    if (ok && TRIGGER_FIRED_FOR_ROW(trig->tg_event))
        ok = def->row_delete && TRIGGER_FIRED_BEFORE(trig->tg_event) &&
            TRIGGER_FIRED_BY_DELETE(trig->tg_event);
    else if (ok)
    {
        const char *want_old = NULL;
        const char *want_new = NULL;

        if (TRIGGER_FIRED_BY_INSERT(trig->tg_event))
            want_new = def->ins_new;
        else if (TRIGGER_FIRED_BY_UPDATE(trig->tg_event))
        {
            want_old = def->upd_old;
            want_new = def->upd_new;
        }
        else if (TRIGGER_FIRED_BY_DELETE(trig->tg_event))
            want_old = def->del_old;
        ok = TRIGGER_FIRED_AFTER(trig->tg_event) &&
            (want_old != NULL || want_new != NULL) &&
            transition_named(trig->tg_trigger->tgoldtable, want_old) &&
            transition_named(trig->tg_trigger->tgnewtable, want_new);
    }
    if (!ok)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("%s runs only from the trigger the plexaridb extension attaches it to", fn),
                 errdetail("Trigger \"%s\" on \"%s\" is not that trigger.",
                           trig->tg_trigger->tgname, RelationGetRelationName(trig->tg_relation))));
    return trigger_forward(trig, fn, psprintf("%s_rows", fn));
}

/*
 * _pdb_node_fulltext_maintain_ins / _upd -- AFTER INSERT / AFTER UPDATE on
 * pdb_nodes, FOR EACH STATEMENT, with the transition tables.  With no index
 * registered there is no document to write, and that is all a write pays
 * here; with one, the statement's rows go to the function that writes the
 * documents, which reads this trigger's transition tables as its own.
 */
Datum
pdb_node_fulltext_maintain(PG_FUNCTION_ARGS)
{
    TriggerData *trig = (TriggerData *) fcinfo->context;
    const char *skip;
    const char *rows_fn;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "_pdb_node_fulltext_maintain: not called as a trigger");
    if (!TRIGGER_FIRED_AFTER(trig->tg_event) ||
        !TRIGGER_FIRED_FOR_STATEMENT(trig->tg_event) ||
        trig->tg_newtable == NULL)
        elog(ERROR, "_pdb_node_fulltext_maintain: must fire after each statement, "
             "referencing the new rows");
    if (RelationGetRelid(trig->tg_relation) != pdb_relid("pdb_nodes"))
        elog(ERROR, "_pdb_node_fulltext_maintain: must fire on pdb_nodes");
    if (TRIGGER_FIRED_BY_UPDATE(trig->tg_event) && trig->tg_oldtable != NULL)
        rows_fn = "_pdb_node_fulltext_rows_upd";
    else if (TRIGGER_FIRED_BY_INSERT(trig->tg_event))
        rows_fn = "_pdb_node_fulltext_rows_ins";
    else
    {
        elog(ERROR, "_pdb_node_fulltext_maintain: must fire for INSERT, or for UPDATE "
             "referencing the old rows");
        rows_fn = NULL;         /* not reached */
    }

    skip = GetConfigOption("plexaridb.skip_count_store", true, false);
    if ((skip != NULL && strcmp(skip, "on") == 0) || !lc_fulltext_any())
        return PointerGetDatum(NULL);

    pdb_trigger_call_rows(trig, "_pdb_node_fulltext_maintain", rows_fn);
    return PointerGetDatum(NULL);
}

/*
 * Is the extension's table empty because it has no pages?  A table with no
 * page holds no row for any snapshot or under any policy, and a row another
 * transaction is writing gets its page before that transaction commits.
 * The test is made only for an ordinary table with no inheritance children,
 * whose own pages are the only place its rows can be.  A serializable
 * transaction is recorded as having read the table, as the scan this test
 * stands for would record it.
 */
bool
pdb_table_has_no_page(const char *table)
{
    Relation    rel = table_open(pdb_relid(table), AccessShareLock);
    bool        none = rel->rd_rel->relkind == RELKIND_RELATION &&
        !rel->rd_rel->relhassubclass && RelationGetNumberOfBlocks(rel) == 0;

    if (none)
        PredicateLockRelation(rel, GetTransactionSnapshot());

    table_close(rel, AccessShareLock);
    return none;
}

static bool lc_direct_read_ok(Oid relid);
static Snapshot lc_statement_snapshot(void);
static void lc_statement_snapshot_done(Snapshot snap);

/*
 * May the table hold a row the function's next statement would see, whose
 * text column col (where one is named) is val?  A table with no page holds
 * no row for any snapshot, and is not read.  One this cannot read as that
 * statement would (lc_direct_read_ok) may; otherwise it is read under that
 * statement's snapshot.
 */
static bool
lc_table_holds(const char *table, const char *col, const char *val)
{
    Relation    rel;
    bool        found = false;

    if (pdb_table_has_no_page(table))
        return false;
    if (!lc_direct_read_ok(pdb_relid(table)))
        return true;
    rel = table_open(pdb_relid(table), AccessShareLock);
    {
        Snapshot    snap;
        TupleTableSlot *slot;
        TableScanDesc scan;
        int         att = col != NULL ? lc_attnum(RelationGetDescr(rel), col) : 0;

        snap = lc_statement_snapshot();
        slot = table_slot_create(rel, NULL);
        scan = table_beginscan(rel, snap, 0, NULL);
        while (!found && table_scan_getnextslot(scan, ForwardScanDirection, slot))
        {
            CHECK_FOR_INTERRUPTS();
            if (att == 0)
                found = true;
            else
            {
                bool        isnull;
                Datum       d = slot_getattr(slot, att, &isnull);

                if (!isnull)
                {
                    char       *v = TextDatumGetCString(d);

                    found = strcmp(v, val) == 0;
                    pfree(v);
                }
            }
        }
        table_endscan(scan);
        ExecDropSingleTupleTableSlot(slot);
        lc_statement_snapshot_done(snap);
    }
    table_close(rel, AccessShareLock);
    return found;
}

/* The trigger data of fn, which fires after each statement on
 * pdb_edge_payload and names its rows; anything else is refused. */
static TriggerData *
lc_payload_trigger(FunctionCallInfo fcinfo, const char *fn)
{
    TriggerData *trig;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "%s: not called as a trigger", fn);
    trig = (TriggerData *) fcinfo->context;
    if (!TRIGGER_FIRED_AFTER(trig->tg_event) ||
        !TRIGGER_FIRED_FOR_STATEMENT(trig->tg_event) ||
        (trig->tg_newtable == NULL && trig->tg_oldtable == NULL))
        elog(ERROR, "%s: must fire after each statement, referencing its rows", fn);
    if (RelationGetRelid(trig->tg_relation) != pdb_relid("pdb_edge_payload"))
        elog(ERROR, "%s: must fire on pdb_edge_payload", fn);
    return trig;
}

/*
 * _pdb_mapped_edge_payload_guard and _pdb_store_eprop_epoch_bump -- the
 * AFTER statement triggers of pdb_edge_payload.  Each has a registry to
 * consult, and with nothing in it nothing to do: no relationship type is
 * synced by a mapped graph, no relationship property is registered hot.
 * That question is all a write pays here; with a row there, the
 * statement's rows go to the function that judges them, which reads this
 * trigger's transition tables as its own.
 */
Datum
pdb_mapped_edge_payload_guard(PG_FUNCTION_ARGS)
{
    TriggerData *trig = lc_payload_trigger(fcinfo, "_pdb_mapped_edge_payload_guard");

    if (lc_table_holds("pdb_mapped_graph_mappings", "mapping_type", "edge"))
        pdb_trigger_call_rows(trig, "_pdb_mapped_edge_payload_guard",
                              "_pdb_mapped_edge_payload_rows");
    return PointerGetDatum(NULL);
}

Datum
pdb_store_eprop_epoch_bump(PG_FUNCTION_ARGS)
{
    TriggerData *trig = lc_payload_trigger(fcinfo, "_pdb_store_eprop_epoch_bump");

    if (lc_table_holds("pdb_store_hot_edge_properties", NULL, NULL))
        pdb_trigger_call_rows(trig, "_pdb_store_eprop_epoch_bump",
                              "_pdb_store_eprop_epoch_rows");
    return PointerGetDatum(NULL);
}

/*
 * Reading a row by its key without the executor.  When a statement inserts
 * one relationship, its insert triggers each need a node or two and a type
 * by key, and an executor run costs more than the read.  These read what the
 * function's statement would: as the role the function runs as, which must
 * hold the privilege and have no policy applied to it (lc_direct_read_ok),
 * under the snapshot that statement would take (lc_statement_snapshot),
 * through the index on the key.  Where any of that cannot be had, the
 * caller runs its statement.
 */
static bool
lc_direct_read_ok(Oid relid)
{
    return pg_class_aclcheck(relid, GetUserId(), ACL_SELECT) == ACLCHECK_OK &&
        check_enable_rls(relid, InvalidOid, true) != RLS_ENABLED;
}

/* The snapshot the function's next statement would take and run under:
 * the transaction's, new under READ COMMITTED, past this command's writes,
 * and the active one while the read lasts (the store builds its view of a
 * statement from the active snapshot). */
static Snapshot
lc_statement_snapshot(void)
{
    Snapshot    snap;

    CommandCounterIncrement();
    snap = RegisterSnapshot(GetTransactionSnapshot());
    PushActiveSnapshot(snap);
    return snap;
}

static void
lc_statement_snapshot_done(Snapshot snap)
{
    PopActiveSnapshot();
    UnregisterSnapshot(snap);
}

/*
 * The rows of rel whose column att, of type keytype, equals key: none
 * (0), one, left in the slot as its own copy (1), or more (2).  -1 where
 * no valid, whole index on that column alone, usable by every snapshot,
 * serves the operator.
 */
static int
lc_row_by_key(Relation rel, AttrNumber att, Oid keytype, Datum key,
              Snapshot snap, TupleTableSlot *slot)
{
    Oid         eq_opr = OpernameGetOprid(list_make2(makeString("pg_catalog"), makeString("=")),
                                          keytype, keytype);
    List       *indexes = RelationGetIndexList(rel);
    ListCell   *lc;
    int         n = -1;

    foreach(lc, indexes)
    {
        Relation    irel = index_open(lfirst_oid(lc), AccessShareLock);
        Form_pg_index ix = irel->rd_index;
        int         strategy = 0;

        CHECK_FOR_INTERRUPTS();
        if (ix->indisvalid && ix->indisready && ix->indislive && !ix->indcheckxmin &&
            ix->indnkeyatts == 1 && ix->indkey.values[0] == att &&
            heap_attisnull(irel->rd_indextuple, Anum_pg_index_indpred, NULL) &&
            irel->rd_indam->amgettuple != NULL)
            strategy = get_op_opfamily_strategy(eq_opr, irel->rd_opfamily[0]);
        if (strategy > 0)
        {
            RegProcedure eq_proc = get_opcode(eq_opr);
            ScanKeyData skey;
            IndexScanDesc scan;
            TupleTableSlot *seen = table_slot_create(rel, NULL);

            ScanKeyInit(&skey, 1, strategy, eq_proc, key);
#if PG_VERSION_NUM >= 180000
            scan = index_beginscan(rel, irel, snap, NULL, 1, 0);
#else
            scan = index_beginscan(rel, irel, snap, 1, 0);
#endif
            index_rescan(scan, &skey, 1, NULL, 0);
            n = 0;
            while (n < 2 && index_getnext_slot(scan, ForwardScanDirection, seen))
            {
                bool        isnull;
                Datum       v;

                CHECK_FOR_INTERRUPTS();
                v = slot_getattr(seen, att, &isnull);
                if (isnull || !DatumGetBool(OidFunctionCall2Coll(eq_proc, InvalidOid, v, key)))
                    continue;   /* the index's answer was a superset */
                if (n == 0)
                {
                    ExecCopySlot(slot, seen);
                    ExecMaterializeSlot(slot);
                }
                n++;
            }
            index_endscan(scan);
            ExecDropSingleTupleTableSlot(seen);
        }
        index_close(irel, AccessShareLock);
        if (n >= 0)
            break;
    }
    list_free(indexes);
    return n;
}

/*
 * The nodes named ids[0..n-1] (with the boolean column flag_col of each,
 * where one is named, and their labels, where wanted, in the caller's
 * context) and the name of the relationship type type_id (where
 * type_name is given; NULL for a type that is not there), all under one
 * snapshot.  False where a read cannot be had directly, or a key names
 * more than one row.
 */
bool
pdb_endpoints_seen(int n, const Datum *ids, const char *flag_col, bool want_labels,
                   PdbNodeSeen *out, Datum type_id, char **type_name)
{
    Oid         nodes_oid = pdb_relid("pdb_nodes");
    Oid         types_oid = type_name != NULL ? pdb_relid("pdb_edge_types") : InvalidOid;
    Relation    rel;
    TupleDesc   td;
    TupleTableSlot *slot;
    Snapshot    snap;
    bool        ok = true;
    int         i;

    if (!lc_direct_read_ok(nodes_oid) ||
        (type_name != NULL && !lc_direct_read_ok(types_oid)))
        return false;
    snap = lc_statement_snapshot();
    rel = table_open(nodes_oid, AccessShareLock);
    td = RelationGetDescr(rel);
    slot = table_slot_create(rel, NULL);
    for (i = 0; ok && i < n; i++)
    {
        int         rows;

        CHECK_FOR_INTERRUPTS();
        rows = lc_row_by_key(rel, lc_attnum(td, "node_id"), INT8OID,
                             ids[i], snap, slot);
        ok = (rows == 0 || rows == 1);
        out[i].found = (rows == 1);
        out[i].labels = NULL;
        if (rows == 1)
        {
            bool        isnull = true;
            Datum       d = (Datum) 0;

            if (flag_col != NULL)
                d = slot_getattr(slot, lc_attnum(td, flag_col), &isnull);
            out[i].flag_null = isnull;
            out[i].flag = !isnull && DatumGetBool(d);
            if (want_labels)
            {
                d = slot_getattr(slot, lc_attnum(td, "node_labels"), &isnull);
                if (!isnull)
                    out[i].labels = DatumGetArrayTypePCopy(d);
            }
        }
    }
    ExecDropSingleTupleTableSlot(slot);
    table_close(rel, AccessShareLock);
    if (ok && type_name != NULL)
    {
        int         rows;

        rel = table_open(types_oid, AccessShareLock);
        td = RelationGetDescr(rel);
        slot = table_slot_create(rel, NULL);
        rows = lc_row_by_key(rel, lc_attnum(td, "type_id"), INT2OID,
                             type_id, snap, slot);
        ok = (rows == 0 || rows == 1);
        *type_name = NULL;
        if (rows == 1)
        {
            bool        isnull;
            Datum       d = slot_getattr(slot, lc_attnum(td, "edge_type"), &isnull);

            if (isnull)
                ok = false;     /* the statement's error to raise */
            else
                *type_name = TextDatumGetCString(d);
        }
        ExecDropSingleTupleTableSlot(slot);
        table_close(rel, AccessShareLock);
    }
    lc_statement_snapshot_done(snap);
    return ok;
}

/*
 * The AFTER INSERT statement triggers of pdb_edges_topology: the edge's
 * scope (plexaridb.c), the edge-type counts and the triple counts.  A
 * statement that inserted one row -- a created relationship -- is answered
 * in C, by one kept statement each, run as the functions' owner as the
 * set-based functions' statements are.  Any other statement, and a row
 * that cannot be judged, goes to those functions (_pdb_edge_scope_rows,
 * _pdb_edge_type_counts_rows_ins, _pdb_triple_counts_rows_ins), which read
 * the transition table.
 */
static SPIPlanPtr lc_edge_type_plan = NULL;
static SPIPlanPtr lc_edge_triple_plan = NULL;

/* The trigger data of fn, which fires after each INSERT statement on
 * pdb_edges_topology and names the new rows; anything else is refused. */
TriggerData *
pdb_edge_insert_trigger(FunctionCallInfo fcinfo, const char *fn)
{
    TriggerData *trig;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "%s: not called as a trigger", fn);
    trig = (TriggerData *) fcinfo->context;
    if (!TRIGGER_FIRED_BY_INSERT(trig->tg_event) ||
        !TRIGGER_FIRED_AFTER(trig->tg_event) ||
        !TRIGGER_FIRED_FOR_STATEMENT(trig->tg_event) ||
        trig->tg_newtable == NULL)
        elog(ERROR, "%s: must fire after each INSERT statement, referencing the new rows", fn);
    if (RelationGetRelid(trig->tg_relation) != pdb_relid("pdb_edges_topology"))
        elog(ERROR, "%s: must fire on pdb_edges_topology", fn);
    return trig;
}

/*
 * The named columns of the statement's row, where it inserted exactly one
 * and none of them is null (the values are by-value types).  False sends
 * the statement to the set-based function.
 */
bool
pdb_trigger_one_row(TriggerData *trig, int ncols, const char *const *cols, Datum *vals)
{
    TupleDesc   td = RelationGetDescr(trig->tg_relation);
    TupleTableSlot *slot;
    bool        ok = false;

    if (tuplestore_tuple_count(trig->tg_newtable) != 1)
        return false;
    slot = MakeSingleTupleTableSlot(td, &TTSOpsMinimalTuple);
    tuplestore_rescan(trig->tg_newtable);
    if (tuplestore_gettupleslot(trig->tg_newtable, true, false, slot))
    {
        int     i;

        ok = true;
        for (i = 0; i < ncols; i++)
        {
            bool    isnull;

            CHECK_FOR_INTERRUPTS();
            vals[i] = slot_getattr(slot, lc_attnum(td, cols[i]), &isnull);
            if (isnull)
                ok = false;
        }
    }
    ExecDropSingleTupleTableSlot(slot);
    tuplestore_rescan(trig->tg_newtable);
    return ok;
}

/* The counts are off for this session (a bulk load that rebuilds them). */
static bool
lc_counts_skipped(void)
{
    const char *skip = GetConfigOption("plexaridb.skip_count_store", true, false);

    return skip != NULL && strcmp(skip, "on") == 0;
}

/* This transaction wrote n edge count delta rows (_pdb_count_deltas_note). */
static void
lc_edge_rows_note(const char *fn, int64 n)
{
    lc_check_writer(fn);
    lc_register();
    lc_edge_rows += n;
}

/*
 * Is the delta table the plain heap its rows can be put on directly:
 * exactly the named columns of the given types, and nothing an INSERT
 * would have to serve besides -- no index, trigger, rule, policy, default,
 * check, identity or generated column, no partition bound, no other access
 * method -- and may the given role insert into it?  `indexed` admits
 * indexes, for a caller that maintains them (lc_simple_indexes).
 */
static bool
lc_delta_table_plain(Relation rel, int ncols, const char *const *names, const Oid *types,
                     Oid role, bool indexed)
{
    TupleDesc   td = RelationGetDescr(rel);
    int         i;

    if (rel->rd_rel->relkind != RELKIND_RELATION || rel->rd_rel->relispartition ||
        rel->rd_rel->relam != HEAP_TABLE_AM_OID || (rel->rd_rel->relhasindex && !indexed) ||
        rel->rd_rel->relhasrules || rel->trigdesc != NULL ||
        rel->rd_rel->relrowsecurity || td->natts != ncols ||
        pg_class_aclcheck(RelationGetRelid(rel), role, ACL_INSERT) != ACLCHECK_OK ||
        !lc_schema_usable(RelationGetNamespace(rel), role) ||
        (td->constr != NULL &&
         (td->constr->num_check != 0 || td->constr->num_defval != 0 ||
          td->constr->has_generated_stored)))
        return false;
    for (i = 0; i < ncols; i++)
    {
        Form_pg_attribute att = TupleDescAttr(td, i);

        if (att->attisdropped || att->atttypid != types[i] ||
            att->attidentity != '\0' || att->attgenerated != '\0' ||
            strcmp(NameStr(att->attname), names[i]) != 0)
            return false;
    }
    return true;
}

/* Collect the array's distinct, non-null labels (none for a NULL array). */
static int
lc_distinct_labels(ArrayType *arr, Datum **out)
{
    Datum      *elems;
    bool       *nulls;
    int         n;
    int         kept = 0;
    int         i;
    int         j;

    *out = NULL;
    if (arr == NULL)
        return 0;
    deconstruct_array(arr, TEXTOID, -1, false, TYPALIGN_INT, &elems, &nulls, &n);
    for (i = 0; i < n; i++)
    {
        bool        dup = nulls[i];

        for (j = 0; !dup && j < kept; j++)
        {
            CHECK_FOR_INTERRUPTS();
            dup = DatumGetBool(DirectFunctionCall2Coll(texteq, C_COLLATION_OID,
                                                       elems[j], elems[i]));
        }
        if (!dup)
            elems[kept++] = elems[i];
    }
    *out = elems;
    return kept;
}

/*
 * The triple counts' rows for one new relationship, read and put directly:
 * one for each (source label, type, target label) the endpoints' distinct,
 * non-null labels make, none where an endpoint or the type is not there.
 * The count of rows put, or -1 where the reads or the table need the kept
 * statement.
 */
static int64
lc_edge_triple_deltas_put(Datum from_node, Datum to_node, Datum type_id)
{
    static const char *const names[] = {"src_label", "rel_type", "dst_label", "xid", "delta"};
    static const Oid types[] = {TEXTOID, TEXTOID, TEXTOID, XID8OID, INT8OID};
    Relation    rel = table_open(pdb_relid("pdb_triple_count_deltas"), RowExclusiveLock);
    int64       put = -1;
    Datum       ids[2];
    PdbNodeSeen seen[2];
    char       *type_name = NULL;

    ids[0] = from_node;
    ids[1] = to_node;
    /* a tenant's rows are written by the INSERT, never past it */
    if (!pdb_tenant_active() && lc_delta_table_plain(rel, 5, names, types, GetUserId(), false) &&
        pdb_endpoints_seen(2, ids, NULL, true, seen, type_id, &type_name))
    {
        put = 0;
        if (seen[0].found && seen[1].found && type_name != NULL)
        {
            Datum      *src;
            Datum      *dst;
            int         nsrc = lc_distinct_labels(seen[0].labels, &src);
            int         ndst = lc_distinct_labels(seen[1].labels, &dst);
            Datum       values[5];
            bool        nulls[5] = {false, false, false, false, false};
            int         i;
            int         j;

            values[1] = CStringGetTextDatum(type_name);
            values[3] = FullTransactionIdGetDatum(GetTopFullTransactionId());
            values[4] = Int64GetDatum(1);
            for (i = 0; i < nsrc; i++)
            {
                for (j = 0; j < ndst; j++)
                {
                    HeapTuple   tup;

                    CHECK_FOR_INTERRUPTS();
                    values[0] = src[i];
                    values[2] = dst[j];
                    tup = heap_form_tuple(RelationGetDescr(rel), values, nulls);
                    simple_heap_insert(rel, tup);
                    heap_freetuple(tup);
                    put++;
                    lc_rows_direct++;
                }
            }
            if (put > 0)
                CommandCounterIncrement();
        }
    }
    table_close(rel, RowExclusiveLock);
    return put;
}

/* _pdb_edge_type_counts_maintain_ins: one row is one delta row for its
 * type. */
Datum
pdb_edge_type_counts_maintain_ins(PG_FUNCTION_ARGS)
{
    TriggerData *trig = pdb_edge_insert_trigger(fcinfo, "_pdb_edge_type_counts_maintain_ins");
    static const char *const cols[] = {"edge_type_id"};
    Datum       args[1];

    if (lc_counts_skipped())
        return PointerGetDatum(NULL);
    if (pdb_trigger_one_row(trig, 1, cols, args))
    {
        Oid         types[1] = {INT2OID};

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "_pdb_edge_type_counts_maintain_ins: SPI_connect failed");
        if (SPI_execute_plan(pdb_keep_plan(&lc_edge_type_plan,
                                          "INSERT INTO %1$s.pdb_edge_type_count_deltas (type_id, xid, delta) "
                                          "VALUES ($1, pg_catalog.pg_current_xact_id(), 1)",
                                          1, types),
                             args, NULL, false, 0) != SPI_OK_INSERT)
            elog(ERROR, "_pdb_edge_type_counts_maintain_ins: the insert failed");
        SPI_finish();
        lc_edge_rows_note("_pdb_edge_type_counts_maintain_ins", 1);
        return PointerGetDatum(NULL);
    }
    pdb_trigger_call_rows(trig, "_pdb_edge_type_counts_maintain_ins", "_pdb_edge_type_counts_rows_ins");
    return PointerGetDatum(NULL);
}

/* _pdb_triple_counts_maintain_ins: one row counts once for each (source
 * label, type, target label) its endpoints' distinct, non-null labels
 * make, and for none where an endpoint or the type's name is not there. */
Datum
pdb_triple_counts_maintain_ins(PG_FUNCTION_ARGS)
{
    TriggerData *trig = pdb_edge_insert_trigger(fcinfo, "_pdb_triple_counts_maintain_ins");
    static const char *const cols[] = {"from_node", "to_node", "edge_type_id"};
    Datum       args[3];

    if (lc_counts_skipped())
        return PointerGetDatum(NULL);
    if (pdb_trigger_one_row(trig, 3, cols, args))
    {
        Oid         types[3] = {INT8OID, INT8OID, INT2OID};
        int64       n = lc_edge_triple_deltas_put(args[0], args[1], args[2]);

        if (n >= 0)
        {
            if (n > 0)
                lc_edge_rows_note("_pdb_triple_counts_maintain_ins", n);
            return PointerGetDatum(NULL);
        }
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "_pdb_triple_counts_maintain_ins: SPI_connect failed");
        if (SPI_execute_plan(pdb_keep_plan(&lc_edge_triple_plan,
                                          "INSERT INTO %1$s.pdb_triple_count_deltas "
                                          "(src_label, rel_type, dst_label, xid, delta) "
                                          "SELECT a.l, tc.edge_type, b.l, pg_catalog.pg_current_xact_id(), 1 "
                                          "FROM %1$s.pdb_nodes s, %1$s.pdb_nodes d, %1$s.pdb_edge_types tc, "
                                          "LATERAL (SELECT DISTINCT l FROM pg_catalog.unnest(s.node_labels) l "
                                          "WHERE l IS NOT NULL) a, "
                                          "LATERAL (SELECT DISTINCT l FROM pg_catalog.unnest(d.node_labels) l "
                                          "WHERE l IS NOT NULL) b "
                                          "WHERE s.node_id OPERATOR(pg_catalog.=) $1 "
                                          "AND d.node_id OPERATOR(pg_catalog.=) $2 "
                                          "AND tc.type_id OPERATOR(pg_catalog.=) $3",
                                          3, types),
                             args, NULL, false, 0) != SPI_OK_INSERT)
            elog(ERROR, "_pdb_triple_counts_maintain_ins: the insert failed");
        n = (int64) SPI_processed;
        SPI_finish();
        if (n > 0)
            lc_edge_rows_note("_pdb_triple_counts_maintain_ins", n);
        return PointerGetDatum(NULL);
    }
    pdb_trigger_call_rows(trig, "_pdb_triple_counts_maintain_ins", "_pdb_triple_counts_rows_ins");
    return PointerGetDatum(NULL);
}

/* properties -> key: NULL for a NULL or non-object container or a key it
 * does not hold, as jsonb_object_field answers. */
static Jsonb *
lc_json_field(Jsonb *props, const text *key)
{
    JsonbValue *v;

    if (props == NULL || !JB_ROOT_IS_OBJECT(props))
        return NULL;
    v = getKeyJsonValueFromContainer(&props->root, VARDATA_ANY(key),
                                     VARSIZE_ANY_EXHDR(key), NULL);
    return v == NULL ? NULL : JsonbValueToJsonb(v);
}

/* (OLD.properties -> key) IS DISTINCT FROM (NEW.properties -> key), by
 * jsonb equality. */
static bool
lc_json_distinct(Jsonb *op, Jsonb *np, const text *key)
{
    Jsonb      *a = lc_json_field(op, key);
    Jsonb      *b = lc_json_field(np, key);

    if (a == NULL || b == NULL)
        return (a == NULL) != (b == NULL);
    return compareJsonbContainers(&a->root, &b->root) != 0;
}

/*
 * The row trigger's test of one OLD/NEW pair: a key registered for NEW's
 * type whose value differs, or a changed type with any key registered for
 * either type.
 */
static bool
lc_pair_bumps(LcPairs *p, int a_type, int a_props, Oid tcoll,
              const LcRegistered *reg, int nreg)
{
    bool        otn;
    bool        ntn;
    bool        opn;
    bool        npn;
    Datum       ot = slot_getattr(p->old_slot, a_type, &otn);
    Datum       nt = slot_getattr(p->new_slot, a_type, &ntn);
    Datum       opd = slot_getattr(p->old_slot, a_props, &opn);
    Datum       npd = slot_getattr(p->new_slot, a_props, &npn);
    Jsonb      *op = opn ? NULL : DatumGetJsonbP(opd);
    Jsonb      *np = npn ? NULL : DatumGetJsonbP(npd);
    bool        type_moved = lc_text_distinct(ot, otn, nt, ntn, tcoll);
    int         i;

    for (i = 0; i < nreg; i++)
    {
        bool        for_new;
        bool        for_old;

        if (reg[i].node_type == NULL || reg[i].prop_key == NULL)
            continue;
        for_new = !ntn && !lc_text_distinct(PointerGetDatum(reg[i].node_type), false,
                                            nt, false, tcoll);
        if (for_new && lc_json_distinct(op, np, reg[i].prop_key))
            return true;
        if (!type_moved)
            continue;
        for_old = !otn && !lc_text_distinct(PointerGetDatum(reg[i].node_type), false,
                                            ot, false, tcoll);
        if (for_new || for_old)
            return true;
    }
    return false;
}

/*
 * _pdb_store_prop_epoch_bump -- AFTER UPDATE on pdb_nodes, FOR EACH
 * STATEMENT, REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows.
 * Bumps pdb_store_prop_epoch once when any row changed a registered key's
 * value or moved between types one of which has a registered key.  A pair
 * with the same properties and type bytes cannot, and reads nothing; the
 * registries are asked once, at the first pair that might, and answer from
 * the backend's copy.  Readers compare the epoch for equality, so one bump
 * for the statement tells them as much as one per row would.
 */
Datum
pdb_store_prop_epoch_bump(PG_FUNCTION_ARGS)
{
    TriggerData *trig = lc_update_trigger(fcinfo, "_pdb_store_prop_epoch_bump");
    LcPairs     p;
    int         a_type;
    int         a_props;
    Oid         tcoll;
    MemoryContext cxt;
    MemoryContext rowcxt;
    LcRegistered *reg = NULL;
    int         nreg = -1;
    bool        bump = false;
    bool        connected = false;

    lc_pairs_begin(&p, trig);
    a_type = lc_attnum(p.td, "node_type");
    a_props = lc_attnum(p.td, "properties");
    tcoll = TupleDescAttr(p.td, a_type - 1)->attcollation;
    cxt = AllocSetContextCreate(CurrentMemoryContext, "pdb property epoch",
                                ALLOCSET_DEFAULT_SIZES);
    rowcxt = AllocSetContextCreate(cxt, "pdb property epoch row", ALLOCSET_DEFAULT_SIZES);
    for (;;)
    {
        bool        has_old;
        bool        has_new;
        MemoryContext old;

        CHECK_FOR_INTERRUPTS();
        lc_pairs_next(&p, &has_old, &has_new);
        if (!has_old && !has_new)
            break;
        if (has_old && has_new && lc_same_bytes(&p, a_props) && lc_same_bytes(&p, a_type))
            continue;
        if (!has_old || !has_new)
        {
            /* Tables of different lengths, which the executor does not
             * write: no pairing to trust, so the store reads the rows. */
            bump = true;
            break;
        }
        if (nreg < 0)
            nreg = lc_registry_cached(&reg);
        if (nreg == 0)
            break;              /* nothing registered: no row can bump */
        old = MemoryContextSwitchTo(rowcxt);
        bump = lc_pair_bumps(&p, a_type, a_props, tcoll, reg, nreg);
        MemoryContextSwitchTo(old);
        MemoryContextReset(rowcxt);
        if (bump)
            break;
    }
    lc_pairs_end(&p);

    if (bump)
    {
        StringInfoData sql;

        if (!connected)
        {
            if (SPI_connect() != SPI_OK_CONNECT)
                elog(ERROR, "_pdb_store_prop_epoch_bump: SPI_connect failed");
            connected = true;
        }
        initStringInfo(&sql);
        appendStringInfo(&sql, "UPDATE %s.pdb_store_prop_epoch SET epoch = epoch + 1",
                         quote_identifier(lc_schema()));
        if (SPI_execute(sql.data, false, 0) != SPI_OK_UPDATE)
            elog(ERROR, "_pdb_store_prop_epoch_bump: the epoch update failed");
        pfree(sql.data);
    }
    if (connected)
        SPI_finish();
    MemoryContextDelete(cxt);
    return PointerGetDatum(NULL);
}

/*
 * For a writer that stands in for the node table's update triggers: would a
 * write of key's value on a node of node_type be nothing to the full-text
 * and the property epoch's triggers?  No full-text index registered, and
 * (node_type, key) in no row of either property registry -- the pair
 * lc_pair_bumps compares; a row without a type or a key bumps nothing, as it
 * passes it.
 */
bool
pdb_node_prop_write_untracked(const char *key, const char *node_type)
{
    LcRegistered *reg = NULL;
    int         nreg;
    size_t      len = strlen(key);
    size_t      tlen = strlen(node_type);
    int         i;

    if (lc_fulltext_any())
        return false;
    nreg = lc_registry_cached(&reg);
    for (i = 0; i < nreg; i++)
    {
        if (reg[i].node_type == NULL || reg[i].prop_key == NULL)
            continue;
        if (VARSIZE_ANY_EXHDR(reg[i].prop_key) == len &&
            memcmp(VARDATA_ANY(reg[i].prop_key), key, len) == 0 &&
            VARSIZE_ANY_EXHDR(reg[i].node_type) == tlen &&
            memcmp(VARDATA_ANY(reg[i].node_type), node_type, tlen) == 0)
            return false;
    }
    return true;
}

/* _pdb_label_counts_stage_reset(): the table now holds the truth. */
Datum
pdb_label_counts_stage_reset(PG_FUNCTION_ARGS)
{
    (void) fcinfo;
    lc_check_writer("_pdb_label_counts_stage_reset");
    lc_register();
    lc_push(NULL, 0);
    PG_RETURN_VOID();
}

/* pdb_label_counts_staged(): this transaction's net deltas, by label. */
Datum
pdb_label_counts_staged(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;
    LcEntry    *net;

    if (SRF_IS_FIRSTCALL())
    {
        MemoryContext old;
        TupleDesc   td;
        int         n;

        funcctx = SRF_FIRSTCALL_INIT();
        old = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
        if (get_call_result_type(fcinfo, NULL, &td) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "pdb_label_counts_staged: return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(td);
        n = lc_net(&net);
        funcctx->user_fctx = net;
        funcctx->max_calls = n;
        MemoryContextSwitchTo(old);
    }
    funcctx = SRF_PERCALL_SETUP();
    net = (LcEntry *) funcctx->user_fctx;
    if (funcctx->call_cntr < funcctx->max_calls)
    {
        Datum   values[2];
        bool    nulls[2] = {false, false};
        LcEntry *e = &net[funcctx->call_cntr];

        values[0] = CStringGetTextDatum(e->label);
        values[1] = Int64GetDatum(e->delta);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(
            heap_form_tuple(funcctx->tuple_desc, values, nulls)));
    }
    SRF_RETURN_DONE(funcctx);
}
