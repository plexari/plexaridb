/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * plexaridb.c -- the extension's core SQL functions and the graph-scope
 * helpers the rest of the engine calls.
 *
 * It holds:
 *   - the current graph's resolution and the per-statement caches of the
 *     graph catalog (pdb_graphs), with the triggers and invalidation
 *     callback that keep them honest across backends;
 *   - the default-graph marker that records when a row has left the
 *     default graph;
 *   - pdb_row_security_restricts and its relatives, which decide whether
 *     the graph store may answer the caller at all;
 *   - the SQL renderers of graph membership (pdb_scope_clause and its
 *     forms);
 *   - the reserved and engine-owned property keys, and property map
 *     helpers;
 *   - the SQL functions for creating nodes and relationships, neighbors,
 *     prewarming, version and statistics, multi-graph management and
 *     materialized graph views;
 *   - the statement trigger that settles a new relationship's graph
 *     membership.
 */

#include "tenant_guard.h"
#include "plexaridb.h"
#include "pdb_error_codes.h"   /* pdb_error_never_swallowed */
#include "utils/guc.h"
#include "utils/snapmgr.h"
#include "utils/memutils.h"
#include "utils/timestamp.h"
#include "utils/jsonb.h"
#include "utils/numeric.h"
#include "executor/spi.h"
#include "access/xact.h"
#include "access/sysattr.h"
#include "access/table.h"
#include "access/tableam.h"
#include "executor/tuptable.h"
#include "utils/resowner.h"
#include "miscadmin.h"
#include "utils/rls.h"
#include "utils/acl.h"
#include "utils/syscache.h"
#include "utils/lsyscache.h"
#include "catalog/namespace.h"
#include "access/htup_details.h"
#include "catalog/pg_class.h"
#include "storage/proc.h"
#include "storage/lock.h"
#include "storage/lmgr.h"
#include "access/xlogutils.h"
#include "access/tupdesc.h"
#include "lib/stringinfo.h"
#include "utils/builtins.h"
#include "utils/inval.h"
#include "commands/trigger.h"
#include "access/genam.h"
#include "access/amapi.h"
#include "access/stratnum.h"
#include "catalog/pg_am.h"
#include "catalog/pg_index.h"
#include "catalog/pg_type.h"
#include "utils/fmgroids.h"
#include "utils/hsearch.h"
#include "utils/tuplestore.h"
#include "utils/array.h"
#include "rewrite/rowsecurity.h"
#include "funcapi.h"
#include "utils/rel.h"
#include "utils/reltrigger.h"
#include "parser/parse_relation.h"
#include "nodes/makefuncs.h"
#include <math.h>
#include "pdb_args.h"

/* The local id of the top-level transaction: a procedure's COMMIT starts a
 * new one under the same statement and command id. */
#if PG_VERSION_NUM >= 170000
#define PDB_MY_LXID (MyProc->vxid.lxid)
#else
#define PDB_MY_LXID (MyProc->lxid)
#endif


/* Function info declarations for PostgreSQL */
PG_FUNCTION_INFO_V1(pdb_version);
PG_FUNCTION_INFO_V1(pdb_check_version);
PG_FUNCTION_INFO_V1(pdb_create_node);
PG_FUNCTION_INFO_V1(pdb_create_edge);
PG_FUNCTION_INFO_V1(pdb_neighbors);
PG_FUNCTION_INFO_V1(pdb_prewarm);
PG_FUNCTION_INFO_V1(pdb_memory_cleanup);
PG_FUNCTION_INFO_V1(pdb_create_graph);
PG_FUNCTION_INFO_V1(pdb_drop_graph);
PG_FUNCTION_INFO_V1(pdb_list_graphs);
PG_FUNCTION_INFO_V1(pdb_create_materialized_view);
PG_FUNCTION_INFO_V1(pdb_refresh_materialized_view);
PG_FUNCTION_INFO_V1(pdb_drop_materialized_view);

/* =============================================================================
 * Engine-internal cache for the current-graph fastpath
 *
 * The plexaridb.current_graph GUC and its assign hook live in
 * runtime/guc/plexaridb_guc.c.  This block of static state, and the
 * resolution functions below it, stay here because they belong to the
 * graph-storage layer — they perform SPI lookups and are called by
 * engine code.  The GUC hook invalidates this cache through
 * pdb_invalidate_current_graph_cache() (declared in plexaridb.h).
 * =============================================================================
 */
static int cached_graph_id = 1;                 /* Cached resolved graph_id */
static bool graph_id_valid = false;             /* Whether cache is valid */

/*
 * Fast-path cache: when current_graph='default' AND only the default graph
 * exists in pdb_graphs, the JOIN onto pdb_node_graphs/pdb_edge_scope returns
 * the same set as a plain table scan. Algorithms that opt in via
 * pdb_use_junction_fastpath() can skip the join entirely.
 */
static bool fastpath_cached = false;
static bool fastpath_value = true;

/*
 * Both caches answer from pdb_graphs, which other backends write, so
 * neither may outlive what it read:
 *   - they are transaction-scoped: the store's transaction callback clears
 *     them at every commit and abort (pdb_graph_catalog_caches_reset), so
 *     the next transaction reads the catalog as committed;
 *   - within a transaction, they answer one statement: a later statement
 *     re-reads (graph_catalog_cache_current), under its own snapshot, so a
 *     READ COMMITTED statement sees another backend's committed change and
 *     a REPEATABLE READ transaction keeps its snapshot's answer.  A
 *     transaction holding its locks takes no invalidation until it ends,
 *     so the statement, not the invalidation, bounds the cache there;
 *   - a write of pdb_graphs by any backend reaches every other one as a
 *     relcache invalidation of the table (the statement trigger
 *     pdb_graph_catalog_changed sends it, for every writer: the create and
 *     drop functions, the bulk loader, direct DML); where it is taken the
 *     callback below marks the caches stale, and the next Cypher
 *     statement's start re-reads them (pdb_graph_catalog_refresh), within
 *     the same top-level statement too.
 * A re-read may run SPI (the graph name's does), so it runs only where a
 * query may start: a Cypher statement resolves both caches as it sets up
 * (pdb_graph_catalog_refresh, before its executor runs), and the
 * algorithms resolve at their entry.  The junction fast path is also asked
 * from inside the executor, by the store-served count paths; an SPI
 * re-read there runs a query in the middle of the one executing and
 * corrupts its state.  So neither a statement change nor an invalidation
 * drops a cache in the middle of a statement that resolved it.
 * The name's re-read runs a kept plan and the fast path's reads the two
 * tables in place, so a statement plans nothing for them.
 * The table's oid is resolved when a cache fills and forgotten with it,
 * so the callback never compares against the oid of a dropped table.
 * Changing plexaridb.current_graph clears them too (assign_current_graph).
 */
static Oid  graph_catalog_relid = InvalidOid;
static bool graph_catalog_callback_registered = false;
static TimestampTz graph_catalog_stmt = 0;  /* the statement the caches answer */
static bool graph_catalog_stale = false;    /* an invalidation since they filled */

/*
 * A full cache reset (relid InvalidOid) is not news of the catalog: the
 * backend fell behind the shared invalidation queue -- another database's
 * large GRANT is enough -- and lost the messages, whatever they were.  It
 * is told apart from a change to pdb_graphs (stale, above), which answers
 * no for the rest of the statement.  A reset is pending until the next
 * answer re-reads the two catalog tables under the latest snapshot
 * (graph_catalog_revalidate): every commit whose message the reset
 * swallowed was in the process array before the reset was taken, so that
 * snapshot sees it, as the statement's own may not.  The re-read's answer
 * is kept apart from the fill's and both must say yes, so a statement
 * never goes from no to yes; a stale cache answers no whatever the
 * re-read finds.
 */
static bool graph_catalog_reset = false;        /* a reset since the last re-read */
static bool graph_catalog_revalidated = true;   /* every re-read since the fill said yes */

static void
graph_catalog_relcache_callback(Datum arg, Oid relid)
{
    (void) arg;
    if (relid == InvalidOid)
        graph_catalog_reset = true;
    else if (relid == graph_catalog_relid)
        graph_catalog_stale = true;
}

/* Before a cache answers: it was filled in this statement, or it is
 * dropped.  Returns whether a cache may answer, the caller testing its own
 * valid flag after it. */
static inline bool
graph_catalog_cache_current(void)
{
    if (graph_catalog_stmt != GetCurrentStatementStartTimestamp())
    {
        graph_id_valid = false;
        fastpath_cached = false;
        graph_catalog_stmt = GetCurrentStatementStartTimestamp();
    }
    return true;
}

/* A cache is about to fill from pdb_graphs: make sure the invalidations
 * reach it and the transaction end clears it. */
static void
graph_catalog_cache_arm(void)
{
    if (!graph_catalog_callback_registered)
    {
        CacheRegisterRelcacheCallback(graph_catalog_relcache_callback, (Datum) 0);
        graph_catalog_callback_registered = true;
    }
    graph_store_register_xact_callbacks();
    graph_catalog_relid = pdb_relid("pdb_graphs");
}

/* Drop both caches.  Not the store's read scope resolved from them: it is
 * keyed to the command and dropped at transaction end, and a scan running
 * now holds it -- an invalidation taken mid-scan must not free it. */
void
pdb_graph_catalog_caches_reset(void)
{
    graph_id_valid = false;
    fastpath_cached = false;
    graph_catalog_relid = InvalidOid;
    graph_catalog_stale = false;
    graph_catalog_reset = false;
    graph_catalog_revalidated = true;
}

static bool junction_fastpath_catalog(void);

/* At a Cypher statement's start, before its executor runs (SPI connected):
 * drop the caches if an invalidation marked them stale or a cache reset is
 * pending, and resolve both, so no read of the catalog is left for the
 * middle of the statement. */
void
pdb_graph_catalog_refresh(void)
{
    bool    reset_pending = graph_catalog_reset;

    if (graph_catalog_stale || reset_pending)
        pdb_graph_catalog_caches_reset();
    /* The reset stays pending for the fill's answer to re-read: the fill
     * reads under the statement's snapshot, which may predate a commit
     * whose message the reset swallowed. */
    graph_catalog_reset = reset_pending;
    (void) junction_fastpath_catalog();     /* resolves the graph id first */
}

/*
 * default_graph_rederive - Clears the departure marker when the catalog
 * holds only the default graph and no row is outside it any more: a
 * dropped graph's rows go with it, and a departed row may be deleted, so a
 * database that left the default graph gets the one-graph fast path back.
 * The marker table is taken in EXCLUSIVE mode first: every transaction
 * that has departed a row holds it in ROW SHARE until it ends
 * (pdb_default_graph_departed), so the scan below, a new statement under
 * READ COMMITTED, sees every departure, and a departure after it waits for
 * this transaction.  Under REPEATABLE READ or SERIALIZABLE the snapshot
 * predates the lock, so the marker is left as it is.  Runs as the marker
 * table's owner.  The search for a departed row reads both tables directly
 * (rel_holds_departed_row), applying no policy: user isolation forces row
 * security on the tables, owner included, and a policy that hid a departed
 * row from the search would clear a marker a reader still needs.  Returns
 * whether the database is whole afterwards: one graph and no marker.
 */
/*
 * rel_holds_departed_row - whether the table relid holds a row outside the
 * default graph (in_default false or null) under the newest snapshot: 1 it
 * does, 0 it does not, -1 the table has no in_default column.  A sequential
 * scan through the table's access method, so no policy applies.
 */
static int
rel_holds_departed_row(Oid relid)
{
    Relation    rel;
    AttrNumber  bitatt = get_attnum(relid, "in_default");
    Snapshot    snap;
    TableScanDesc scan;
    TupleTableSlot *slot;
    int         found = 0;

    if (bitatt == InvalidAttrNumber)
        return -1;
    CommandCounterIncrement();
    rel = table_open(relid, AccessShareLock);
    snap = RegisterSnapshot(GetLatestSnapshot());
    slot = table_slot_create(rel, NULL);
    scan = table_beginscan(rel, snap, 0, NULL);
    while (found == 0 && table_scan_getnextslot(scan, ForwardScanDirection, slot))
    {
        bool        isnull;
        Datum       bit = slot_getattr(slot, bitatt, &isnull);

        CHECK_FOR_INTERRUPTS();
        if (isnull || !DatumGetBool(bit))
            found = 1;
    }
    table_endscan(scan);
    ExecDropSingleTupleTableSlot(slot);
    UnregisterSnapshot(snap);
    table_close(rel, AccessShareLock);
    return found;
}

/* This transaction's record of having left the marker (below, with the
 * departure trigger): the re-derive forgets it when it deletes the marker. */
static LocalTransactionId departed_lxid;

static bool
default_graph_rederive(void)
{
    Oid         owner = pdb_rel_owner("pdb_default_graph_partial");
    Oid         nodes = pdb_relid("pdb_nodes");
    Oid         edges = pdb_relid("pdb_edges_topology");
    Oid         save_userid;
    int         save_sec;
    int         nest;
    bool        whole = false;

    if (!OidIsValid(owner) || IsolationUsesXactSnapshot())
        return false;
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "default_graph_rederive: SPI_connect failed");
    GetUserIdAndSecContext(&save_userid, &save_sec);
    nest = pdb_owner_search_path_pin();
    SetUserIdAndSecContext(owner, save_sec | SECURITY_LOCAL_USERID_CHANGE |
                           SECURITY_RESTRICTED_OPERATION);
    PG_TRY();
    {
        const char *marker = pdb_ext_qualified("pdb_default_graph_partial");

        if (SPI_execute(psprintf("SELECT 1 FROM %s HAVING count(*) = 1",
                                 pdb_ext_qualified("pdb_graphs")),
                        false, 0) == SPI_OK_SELECT && SPI_processed == 1)
        {
            if (SPI_execute(psprintf("SELECT 1 FROM %s", marker), false, 0) != SPI_OK_SELECT)
                elog(ERROR, "default_graph_rederive: cannot read the default-graph marker");
            if (SPI_processed == 0)
                whole = true;
            else if (OidIsValid(nodes) && OidIsValid(edges))
            {
                if (SPI_execute(psprintf("LOCK TABLE %s IN EXCLUSIVE MODE", marker),
                                false, 0) != SPI_OK_UTILITY)
                    elog(ERROR, "default_graph_rederive: cannot lock the default-graph marker");
                if (rel_holds_departed_row(nodes) == 0 &&
                    rel_holds_departed_row(edges) == 0)
                {
                    if (SPI_execute(psprintf("DELETE FROM %s", marker),
                                    false, 0) != SPI_OK_DELETE)
                        elog(ERROR, "default_graph_rederive: cannot clear the default-graph marker");
                    whole = SPI_processed > 0;
                    /* A transaction that had left the marker would skip its
                     * next departure's write, and that departure would go
                     * unrecorded.  A subtransaction that rolls this delete
                     * back brings the marker back, and the next write then
                     * finds it and writes nothing. */
                    if (whole)
                        departed_lxid = InvalidLocalTransactionId;
                }
            }
        }
    }
    PG_FINALLY();
    {
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
    SPI_finish();
    return whole;
}

/*
 * pdb_default_graph_rederive() - the re-derive on demand (SQL).  Waits for
 * every transaction that departed a row to end, then clears the marker if
 * no row is outside the default graph.  Returns whether the database is
 * on the single-graph path afterwards.
 */
PG_FUNCTION_INFO_V1(pdb_default_graph_rederive_pg);
Datum
pdb_default_graph_rederive_pg(PG_FUNCTION_ARGS)
{
    if (IsolationUsesXactSnapshot())
        ereport(ERROR,
                (errcode(ERRCODE_ACTIVE_SQL_TRANSACTION),
                 errmsg("pdb_default_graph_rederive() must run under READ COMMITTED"),
                 errdetail("A transaction snapshot taken before the marker is locked "
                           "could miss a departure that commits in between.")));
    PG_RETURN_BOOL(default_graph_rederive());
}

/* The statement trigger on pdb_graphs: every write of the graph catalog,
 * by any path, invalidates the table's relcache entry, which every backend
 * hears (at the latest when its next transaction starts), and which the
 * callback above turns into clearing its caches. */
PG_FUNCTION_INFO_V1(pdb_graph_catalog_changed);
Datum
pdb_graph_catalog_changed(PG_FUNCTION_ARGS)
{
    TriggerData *trigdata = (TriggerData *) fcinfo->context;

    if (!CALLED_AS_TRIGGER(fcinfo))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_graph_catalog_changed: not called as a trigger")));
    CacheInvalidateRelcacheByRelid(RelationGetRelid(trigdata->tg_relation));
    if (TRIGGER_FIRED_BY_DELETE(trigdata->tg_event) ||
        TRIGGER_FIRED_BY_TRUNCATE(trigdata->tg_event))
        (void) default_graph_rederive();
    PG_RETURN_POINTER(NULL);
}

/* The row trigger on pdb_nodes and pdb_edges_topology, fired for a row that
 * is written outside the default graph (inserted with in_default false, or
 * updated from true to false): records in pdb_default_graph_partial that
 * the default graph no longer holds every row.  The single-graph shortcut
 * (junction_fastpath_catalog) reads that marker, so it stays off and reads
 * filter on the row's own bit.  The marker is written as the table's owner:
 * any role that may take a row out of the default graph must leave it.
 * The relcache invalidation of pdb_graphs drops the caches that held the
 * shortcut, here and in every other backend. */
/* The transaction, and its subtransaction, that has left the marker: later
 * rows of the same transaction skip the write.  A rollback of that
 * subtransaction takes the marker with it, so it clears the flag. */
static LocalTransactionId departed_lxid = InvalidLocalTransactionId;
static SubTransactionId departed_subxid = InvalidSubTransactionId;
static bool departed_callback_registered = false;
static SPIPlanPtr departed_plan_read = NULL;
static SPIPlanPtr departed_plan_write = NULL;

static void
departed_subxact_callback(SubXactEvent event, SubTransactionId mySubid,
                          SubTransactionId parentSubid, void *arg)
{
    (void) arg;
    if (departed_lxid == InvalidLocalTransactionId)
        return;
    if (event == SUBXACT_EVENT_ABORT_SUB && mySubid == departed_subxid)
        departed_lxid = InvalidLocalTransactionId;
    else if (event == SUBXACT_EVENT_COMMIT_SUB && mySubid == departed_subxid)
        departed_subxid = parentSubid;  /* the parent now owns the write */
}

static SPIPlanPtr
departed_plan(SPIPlanPtr *slot, const char *sql)
{
    if (*slot == NULL)
    {
        SPIPlanPtr  plan = SPI_prepare(psprintf(sql, pdb_ext_qualified("pdb_default_graph_partial")),
                                       0, NULL);

        if (plan == NULL || SPI_keepplan(plan) != 0)
            elog(ERROR, "pdb_default_graph_departed: cannot prepare the marker query");
        *slot = plan;
    }
    return *slot;
}

/*
 * pdb_lock_mark -- take a transaction-scoped ExclusiveLock on tag as a
 * mark that a later writer waits on.  *marks counts the marks this
 * transaction holds: the first cap of them are kept to the transaction's
 * end, so a second writer waits for this one to finish.  Past cap a mark
 * is not kept, and the writer only waits for another holder: the lock
 * table is asked for one (a shared lookup), and the lock is taken and
 * released only when there is one.  That leaves the same window after the
 * check that a release leaves after the wait.
 */
void
pdb_lock_mark(const LOCKTAG *tag, int *marks, int cap)
{
    LockAcquireResult r;

    if (*marks >= cap)
    {
        int         count = 0;
        VirtualTransactionId *holders = GetLockConflicts(tag, ExclusiveLock, &count);

        if (!InHotStandby)
            pfree(holders);         /* in a standby it is the lock table's own array */
        if (count == 0)
            return;
    }
    r = LockAcquire(tag, ExclusiveLock, false, false);
    if (r == LOCKACQUIRE_ALREADY_HELD || r == LOCKACQUIRE_ALREADY_CLEAR)
        return;
    if (*marks < cap)
        (*marks)++;
    else
        (void) LockRelease(tag, ExclusiveLock, false);
}

/*
 * departure_record - leaves the marker in pdb_default_graph_partial for
 * this transaction, as the marker table's owner, once a transaction: later
 * calls in the same transaction (and subtransaction) return at once.
 */
static void
departure_record(void)
{
    Oid         graphs;
    Oid         owner;
    Oid         save_userid;
    int         save_sec;
    int         nest;
    volatile int ret = SPI_ERROR_UNCONNECTED;

    if (departed_lxid == PDB_MY_LXID)
        return;

    graphs = pdb_relid("pdb_graphs");
    owner = pdb_rel_owner("pdb_default_graph_partial");
    if (!OidIsValid(owner))
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_TABLE),
                 errmsg("pdb_default_graph_partial is missing"),
                 errhint("Install the extension's current SQL.")));

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "pdb_default_graph_departed: SPI_connect failed");
    GetUserIdAndSecContext(&save_userid, &save_sec);
    nest = pdb_owner_search_path_pin();
    SetUserIdAndSecContext(owner, save_sec | SECURITY_LOCAL_USERID_CHANGE |
                           SECURITY_RESTRICTED_OPERATION);
    PG_TRY();
    {
        /* A committed marker needs no write, and taking none keeps this
         * transaction from waiting on, or locking out, another's.  FOR KEY
         * SHARE holds the table in ROW SHARE until the transaction ends,
         * so a catalog delete clearing the marker (default_graph_rederive) waits
         * for this departure to commit and then sees it. */
        ret = SPI_execute_plan(departed_plan(&departed_plan_read,
                                             "SELECT 1 FROM %s FOR KEY SHARE"),
                               NULL, NULL, false, 1);
        if (ret == SPI_OK_SELECT && SPI_processed > 0)
            ret = SPI_OK_INSERT;
        else if (ret == SPI_OK_SELECT)
            ret = SPI_execute_plan(departed_plan(&departed_plan_write,
                                                 "INSERT INTO %s (marker) VALUES (1) "
                                                 "ON CONFLICT DO NOTHING"),
                                   NULL, NULL, false, 0);
    }
    PG_FINALLY();
    {
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
    if (ret != SPI_OK_INSERT)
        elog(ERROR, "pdb_default_graph_departed: marker write failed (%d)", ret);
    SPI_finish();

    if (!departed_callback_registered)
    {
        RegisterSubXactCallback(departed_subxact_callback, NULL);
        departed_callback_registered = true;
    }
    departed_lxid = PDB_MY_LXID;
    departed_subxid = GetCurrentSubTransactionId();

    if (OidIsValid(graphs))
        CacheInvalidateRelcacheByRelid(graphs);
}

/*
 * The rows a Cypher delete is about to take out of the default graph, kept
 * for the transaction.  A delete that removes a row's default membership by
 * an UPDATE (the route a caller row security restricts always takes, and
 * every caller takes while a named graph exists) collects the row right
 * after when no graph holds it any more.  Such a row needs no marker: it is
 * gone.  So the delete registers each row before its UPDATE, the departure
 * trigger leaves the marker for every departure except a registered row's,
 * and after the collection the delete settles each registered row: one
 * that still exists outside the default graph (a named graph holds it, or
 * a policy refused its collection), or one the check cannot find out
 * about, gets the marker then.  Fail-closed: a departure nobody registered,
 * from a user trigger, plain SQL or any other path, is recorded by the
 * trigger as before.
 *
 * Each entry remembers the subtransaction that registered it: an abort of
 * that subtransaction drops it (the UPDATE it covered is rolled back too),
 * a commit hands it to the parent.  The table lives in the top
 * transaction's memory and is forgotten when the transaction ends.
 *
 * An entry is also where the collection's permission lives.  A delete
 * marks a registered row proven (pdb_departure_prove) once its own removal
 * of the graph's membership changed a row under the row lock: the row was
 * a member and has just left.  The collection primitives (pdb_scope_gc_node,
 * pdb_scope_gc_edge) collect only a proven row (_pdb_departure_collectable),
 * so a row that was in no graph before the delete is never collected by
 * it, whichever caller reached them.  The proof belongs to the
 * subtransaction that made it, as the entry does.
 *
 * An entry belongs to the operation that registered it first: each delete
 * takes a token (pdb_departure_owner) and passes it to register, settle
 * and forget.  A removal nested inside another of the same row -- a
 * trigger on the graph tables calling _pdb_membership_remove during a
 * Cypher DELETE, say -- finds the entry already there, and its settle or
 * forget leaves it to the enclosing operation, which judges the row at its
 * own settle with what both removals did.  Without the owner, the nested
 * call would take the entry off: the enclosing delete's collection would
 * then find nothing registered, and its settle nothing to judge.  A nested
 * removal that took the row out first proves it, with the graph it took
 * it out of, so the enclosing delete, whose own removal then changes
 * nothing, still collects the row it locked: a proof counts for the
 * operation that owns the entry and for that graph only
 * (pdb_departure_proven).
 */
typedef struct DepartureKey
{
    Oid         relid;
    int64       id;
} DepartureKey;

typedef struct DepartureEntry
{
    DepartureKey key;
    SubTransactionId subid;
    bool        leaves_default; /* the removal is of the default graph's
                                 * membership, which the marker records */
    bool        proven;         /* the removal changed a row: collectable */
    SubTransactionId proven_subid;  /* the subtransaction that proved it */
    int32       proven_graph;   /* the graph whose membership the proof removed */
    uint64      owner;          /* the operation that registered it first */
} DepartureEntry;

static HTAB *departure_registry = NULL;
static uint64 departure_owner_next = 0;
static LocalTransactionId departure_registry_lxid = InvalidLocalTransactionId;
static bool departure_callbacks_registered = false;

static bool
departure_registry_live(void)
{
    return departure_registry != NULL &&
        departure_registry_lxid == PDB_MY_LXID;
}

static void
departure_registry_subxact(SubXactEvent event, SubTransactionId mySubid,
                           SubTransactionId parentSubid, void *arg)
{
    HASH_SEQ_STATUS seq;
    DepartureEntry *e;

    (void) arg;
    if (!departure_registry_live())
        return;
    if (event != SUBXACT_EVENT_ABORT_SUB && event != SUBXACT_EVENT_COMMIT_SUB)
        return;
    hash_seq_init(&seq, departure_registry);
    while ((e = (DepartureEntry *) hash_seq_search(&seq)) != NULL)
    {
        if (e->proven && e->proven_subid == mySubid)
        {
            /* The removal that proved the row is rolled back with it. */
            if (event == SUBXACT_EVENT_ABORT_SUB)
                e->proven = false;
            else
                e->proven_subid = parentSubid;
        }
        if (e->subid != mySubid)
            continue;
        if (event == SUBXACT_EVENT_ABORT_SUB)
            (void) hash_search(departure_registry, &e->key, HASH_REMOVE, NULL);
        else
            e->subid = parentSubid;
    }
}

static void
departure_registry_xact(XactEvent event, void *arg)
{
    (void) arg;
    /* The table's memory goes with the top transaction's context. */
    if (event == XACT_EVENT_COMMIT || event == XACT_EVENT_ABORT ||
        event == XACT_EVENT_PARALLEL_COMMIT || event == XACT_EVENT_PARALLEL_ABORT ||
        event == XACT_EVENT_PREPARE)
    {
        departure_registry = NULL;
        departure_registry_lxid = InvalidLocalTransactionId;
    }
}

/*
 * pdb_departure_owner - a token naming one delete operation, for its
 * register, settle and forget calls (described above the registry).
 * Never 0, and never handed out twice in a backend's life.
 */
uint64
pdb_departure_owner(void)
{
    return ++departure_owner_next;
}

void
pdb_departure_register(Oid relid, int64 id, bool leaves_default, uint64 owner)
{
    DepartureKey key;
    DepartureEntry *e;
    bool        found;

    if (!OidIsValid(relid))
        return;
    if (!departure_callbacks_registered)
    {
        RegisterSubXactCallback(departure_registry_subxact, NULL);
        RegisterXactCallback(departure_registry_xact, NULL);
        departure_callbacks_registered = true;
    }
    if (!departure_registry_live())
    {
        HASHCTL     ctl;

        memset(&ctl, 0, sizeof(ctl));
        ctl.keysize = sizeof(DepartureKey);
        ctl.entrysize = sizeof(DepartureEntry);
        ctl.hcxt = TopTransactionContext;
        departure_registry = hash_create("pdb departure registry", 64, &ctl,
                                         HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        departure_registry_lxid = PDB_MY_LXID;
    }
    memset(&key, 0, sizeof(key));
    key.relid = relid;
    key.id = id;
    e = (DepartureEntry *) hash_search(departure_registry, &key, HASH_ENTER, &found);
    /* An entry an outer subtransaction or an enclosing operation made
     * keeps its subtransaction and its owner: dropping it at this
     * subtransaction's abort, or at this operation's settle, would leave
     * the enclosing removal unjudged. */
    if (!found)
    {
        e->subid = GetCurrentSubTransactionId();
        e->leaves_default = leaves_default;
        e->proven = false;
        e->proven_subid = InvalidSubTransactionId;
        e->proven_graph = 0;
        e->owner = owner;
    }
    else if (leaves_default)
        e->leaves_default = true;
}

static DepartureEntry *
departure_find(Oid relid, int64 id)
{
    DepartureKey key;

    if (!departure_registry_live())
        return NULL;
    memset(&key, 0, sizeof(key));
    key.relid = relid;
    key.id = id;
    return (DepartureEntry *) hash_search(departure_registry, &key, HASH_FIND, NULL);
}

static bool
departure_registered(Oid relid, int64 id)
{
    return departure_find(relid, id) != NULL;
}

/*
 * pdb_departure_prove - marks the registered row relid/id as having left
 * the graph: the caller's removal of its membership, made under the row
 * lock, changed a row.  Raises for a row nobody registered, which is a
 * caller's mistake: the proof is only ever made between the registration
 * and the settle.
 */
void
pdb_departure_prove(Oid relid, int64 id, int32 graph_id)
{
    DepartureEntry *e = departure_find(relid, id);

    if (e == NULL)
        elog(ERROR, "row %lld of %s is proven departed but was never registered",
             (long long) id, get_rel_name(relid));
    if (!e->proven)
    {
        e->proven = true;
        e->proven_subid = GetCurrentSubTransactionId();
        e->proven_graph = graph_id;
    }
}

/*
 * pdb_departure_proven - whether the row relid/id, registered by the
 * operation owner, is proven to have left graph graph_id: a removal under
 * its row lock, the operation's own or one nested inside it, took it out
 * of that graph.  A proof made under another operation's entry, or of
 * another graph's membership, does not count.
 */
bool
pdb_departure_proven(Oid relid, int64 id, uint64 owner, int32 graph_id)
{
    DepartureEntry *e = departure_find(relid, id);

    return e != NULL && e->proven && e->owner == owner && e->proven_graph == graph_id;
}

/*
 * pdb_departure_forget - takes the registered row relid/id off the registry
 * without judging it: the removal it was registered for changed nothing,
 * so the row is where it was, and there is no departure to record or
 * refuse.  An entry another operation owns is left to it.
 */
void
pdb_departure_forget(Oid relid, int64 id, uint64 owner)
{
    DepartureEntry *e = departure_find(relid, id);

    if (e == NULL || e->owner != owner)
        return;
    (void) hash_search(departure_registry, &e->key, HASH_REMOVE, NULL);
}

/*
 * _pdb_departure_collectable(rel, id) - whether this transaction's delete
 * proved that the row rel/id has just left a graph, and has not settled it
 * yet: the collection primitives' permission (described above the
 * registry).  It answers only from this backend's own registry, so it
 * tells a caller nothing about rows it did not delete itself.
 */
PG_FUNCTION_INFO_V1(pdb_departure_collectable);
Datum
pdb_departure_collectable(PG_FUNCTION_ARGS)
{
    DepartureEntry *e;

    if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
        PG_RETURN_BOOL(false);
    e = departure_find(PG_GETARG_OID(0), PG_GETARG_INT64(1));
    PG_RETURN_BOOL(e != NULL && e->proven);
}

/*
 * departed_rows_state - for each of n ids, whether the row relid holds
 * under the key column keyatt = id exists outside the default graph now:
 * states[i] is 1 it does, 0 it is gone or still in the default graph, -1
 * the check cannot tell (no usable index, no in_default column).  Read
 * through the table's unique index under the snapshot given, and with no
 * policy applied: row security that hides the row from the caller must not
 * make it look collected.  The index is found and opened once for all the
 * ids.  Given stop_at (one flag per id), the reading stops at the first
 * flagged row found outside the default graph, and the ids after it keep
 * -1, unread.
 */
static void
departed_rows_state(Relation rel, AttrNumber keyatt, AttrNumber bitatt,
                    const int64 *ids, int n, Snapshot snap, int *states,
                    const bool *stop_at)
{
    Oid         eq_opr = OpernameGetOprid(list_make2(makeString("pg_catalog"), makeString("=")),
                                          INT8OID, INT8OID);
    List       *indexes = RelationGetIndexList(rel);
    ListCell   *lc;
    bool        searched = false;
    int         i;

    for (i = 0; i < n; i++)
        states[i] = -1;

    foreach(lc, indexes)
    {
        Relation    irel = index_open(lfirst_oid(lc), AccessShareLock);
        Form_pg_index ix = irel->rd_index;
        int         strategy = 0;

        /* Any index on the key column alone that answers equality: the
         * extension's own indexes are not marked unique, so every match is
         * read, and each is checked against the key. */
        if (ix->indisvalid && ix->indisready && ix->indislive && !ix->indcheckxmin &&
            ix->indnkeyatts == 1 && ix->indkey.values[0] == keyatt &&
            heap_attisnull(irel->rd_indextuple, Anum_pg_index_indpred, NULL) &&
            irel->rd_indam->amgettuple != NULL)
            strategy = get_op_opfamily_strategy(eq_opr, irel->rd_opfamily[0]);
        if (strategy > 0)
        {
            ScanKeyData skey;
            IndexScanDesc scan;
            TupleTableSlot *slot = table_slot_create(rel, NULL);

#if PG_VERSION_NUM >= 180000
            scan = index_beginscan(rel, irel, snap, NULL, 1, 0);
#else
            scan = index_beginscan(rel, irel, snap, 1, 0);
#endif
            for (i = 0; i < n; i++)
            {
                CHECK_FOR_INTERRUPTS();
                ScanKeyInit(&skey, 1, strategy, F_INT8EQ, Int64GetDatum(ids[i]));
                index_rescan(scan, &skey, 1, NULL, 0);
                states[i] = 0;
                while (index_getnext_slot(scan, ForwardScanDirection, slot))
                {
                    bool        isnull;
                    Datum       v = slot_getattr(slot, keyatt, &isnull);
                    Datum       bit;

                    if (isnull || DatumGetInt64(v) != ids[i])
                        continue;
                    bit = slot_getattr(slot, bitatt, &isnull);
                    if (isnull || !DatumGetBool(bit))
                        states[i] = 1;
                }
                if (stop_at != NULL && stop_at[i] && states[i] == 1)
                    break;
            }
            index_endscan(scan);
            ExecDropSingleTupleTableSlot(slot);
            searched = true;
        }
        index_close(irel, AccessShareLock);
        if (searched)
            break;
    }
    list_free(indexes);
}

/* departed_rows_state for one id. */
static int
departed_row_state(Relation rel, AttrNumber keyatt, AttrNumber bitatt, int64 id,
                   Snapshot snap)
{
    int         state;

    departed_rows_state(rel, keyatt, bitatt, &id, 1, snap, &state, NULL);
    return state;
}

/*
 * departure_caller_restricted - whether the session writing is one a
 * departure is judged for: a scope setting or a switched identity confines
 * it (pdb_session_restricted, the rule for every write of a shared
 * catalog), or row security restricts its role on a graph table.  An
 * unrestricted session, the owner's or an administrator's, may leave a row
 * in no graph; the marker then records it.
 */
static bool
departure_caller_restricted(void)
{
    return pdb_session_restricted() || pdb_row_security_restricts();
}

/*
 * key_rows_held - for each of n keys (of type keytype, int4 or int8),
 * whether the table relid holds a row whose key column keyatt equals it,
 * under the newest snapshot, after this transaction's own writes are made
 * visible: held[i].  Each row found is locked FOR KEY SHARE until the
 * transaction ends, so a concurrent delete of it waits for this
 * transaction, and one that came first is waited for and then seen.  Read
 * through a b-tree index whose first column is the key, with no policy
 * applied: a policy that hides the row from the caller must not make it
 * look absent.  A row this transaction inserted is held without a lock: no
 * other transaction sees it before this one commits, so none can delete
 * it, and locking it would only write a lock and its WAL to the row.  The
 * command-counter step, the snapshot and the index are taken once for all
 * the keys.  Raises when the table has no such index, so the answer is
 * never a guess.
 */
static void
key_rows_held(Oid relid, AttrNumber keyatt, Oid keytype, const Datum *keys, int n,
              bool *held)
{
    Relation    rel = table_open(relid, AccessShareLock);
    Oid         eq_opr = OpernameGetOprid(list_make2(makeString("pg_catalog"), makeString("=")),
                                          keytype, keytype);
    RegProcedure eq_proc = keytype == INT4OID ? F_INT4EQ : F_INT8EQ;
    List       *indexes = RelationGetIndexList(rel);
    ListCell   *lc;
    bool        searched = false;
    Snapshot    snap;
    int         k;

    for (k = 0; k < n; k++)
        held[k] = false;

    CommandCounterIncrement();
    snap = RegisterSnapshot(GetLatestSnapshot());
    foreach(lc, indexes)
    {
        Relation    irel = index_open(lfirst_oid(lc), AccessShareLock);
        Form_pg_index ix = irel->rd_index;
        int         strategy = 0;

        if (ix->indisvalid && ix->indisready && ix->indislive && !ix->indcheckxmin &&
            ix->indkey.values[0] == keyatt &&
            heap_attisnull(irel->rd_indextuple, Anum_pg_index_indpred, NULL) &&
            irel->rd_rel->relam == BTREE_AM_OID)
            strategy = get_op_opfamily_strategy(eq_opr, irel->rd_opfamily[0]);
        if (strategy > 0)
        {
            ScanKeyData skey;
            IndexScanDesc scan;
            TupleTableSlot *slot = table_slot_create(rel, NULL);
            TupleTableSlot *lockslot = table_slot_create(rel, NULL);

#if PG_VERSION_NUM >= 180000
            scan = index_beginscan(rel, irel, snap, NULL, 1, 0);
#else
            scan = index_beginscan(rel, irel, snap, 1, 0);
#endif
            for (k = 0; k < n; k++)
            {
                List       *tids = NIL;
                ListCell   *tc;
                Datum       key = keys[k];

                CHECK_FOR_INTERRUPTS();
                ScanKeyInit(&skey, 1, strategy, eq_proc, key);
                index_rescan(scan, &skey, 1, NULL, 0);
                while (index_getnext_slot(scan, ForwardScanDirection, slot))
                {
                    ItemPointer tid;
                    bool        xmin_null;
                    bool        isnull;
                    Datum       xmin = slot_getsysattr(slot, MinTransactionIdAttributeNumber,
                                                       &xmin_null);
                    Datum       v = slot_getattr(slot, keyatt, &isnull);

                    /* Inserted by this transaction and seen under the
                     * newest snapshot: no other transaction can take it. */
                    if (!xmin_null && !isnull &&
                        TransactionIdIsCurrentTransactionId(DatumGetTransactionId(xmin)) &&
                        (keytype == INT4OID
                         ? DatumGetInt32(v) == DatumGetInt32(key)
                         : DatumGetInt64(v) == DatumGetInt64(key)))
                    {
                        held[k] = true;
                        break;
                    }
                    tid = palloc(sizeof(ItemPointerData));
                    ItemPointerCopy(&slot->tts_tid, tid);
                    tids = lappend(tids, tid);
                }
                if (held[k])
                {
                    list_free_deep(tids);
                    continue;
                }
                /* Lock the first candidate that is still there.  A row
                 * deleted since the read (TM_Deleted) is not a holder.  The
                 * scan's slot lets its buffer go first: the lock may wait. */
                ExecClearTuple(slot);
                foreach(tc, tids)
                {
                    TM_FailureData tmfd;
                    TM_Result   r;

                    r = table_tuple_lock(rel, (ItemPointer) lfirst(tc), snap, lockslot,
                                         GetCurrentCommandId(false), LockTupleKeyShare,
                                         LockWaitBlock, TUPLE_LOCK_FLAG_FIND_LAST_VERSION,
                                         &tmfd);
                    if (r == TM_Ok)
                    {
                        bool        isnull;
                        Datum       v = slot_getattr(lockslot, keyatt, &isnull);

                        if (!isnull && (keytype == INT4OID
                                        ? DatumGetInt32(v) == DatumGetInt32(key)
                                        : DatumGetInt64(v) == DatumGetInt64(key)))
                        {
                            held[k] = true;
                            break;
                        }
                    }
                }
                list_free_deep(tids);
            }
            index_endscan(scan);
            searched = true;
            ExecDropSingleTupleTableSlot(slot);
            ExecDropSingleTupleTableSlot(lockslot);
        }
        index_close(irel, AccessShareLock);
        if (searched)
            break;
    }
    list_free(indexes);
    UnregisterSnapshot(snap);
    table_close(rel, AccessShareLock);
    if (!searched)
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("%s has no b-tree index on its key column", get_rel_name(relid)),
                 errhint("Install the extension's current SQL.")));
}

/* key_rows_held for one key. */
static bool
key_row_held(Oid relid, AttrNumber keyatt, Oid keytype, Datum key)
{
    bool        held;

    key_rows_held(relid, keyatt, keytype, &key, 1, &held);
    return held;
}

/* The main table's key column and its graph junction, for nodes or
 * relationships. */
static bool
departure_rel_is_nodes(Oid relid)
{
    return relid == pdb_relid("pdb_nodes");
}

/*
 * named_graph_holds - whether a named graph holds the row of relid (a node
 * or a relationship) with this id: a row of its junction, locked as
 * key_row_held locks it.
 */
static bool
named_graph_holds(Oid relid, int64 id)
{
    bool        nodes = departure_rel_is_nodes(relid);
    Oid         junction = pdb_relid(nodes ? "pdb_node_graphs" : "pdb_edge_scope");
    AttrNumber  keyatt;

    if (!OidIsValid(junction))
        return false;
    keyatt = get_attnum(junction, nodes ? "node_id" : "edge_id");
    if (keyatt == InvalidAttrNumber)
        return false;
    return key_row_held(junction, keyatt, INT8OID, Int64GetDatum(id));
}

/*
 * named_graphs_hold - named_graph_holds for n rows of relid at once, with
 * one command-counter step, one snapshot and one index for all of them;
 * each row found is locked as key_row_held locks it.
 */
static void
named_graphs_hold(Oid relid, const int64 *ids, int n, bool *held)
{
    bool        nodes = departure_rel_is_nodes(relid);
    Oid         junction = pdb_relid(nodes ? "pdb_node_graphs" : "pdb_edge_scope");
    AttrNumber  keyatt;
    Datum      *keys;
    int         i;

    keyatt = OidIsValid(junction) ? get_attnum(junction, nodes ? "node_id" : "edge_id")
                                  : InvalidAttrNumber;
    if (keyatt == InvalidAttrNumber)
    {
        for (i = 0; i < n; i++)
            held[i] = false;
        return;
    }
    keys = palloc_extended((Size) n * sizeof(Datum), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
        keys[i] = Int64GetDatum(ids[i]);
    key_rows_held(junction, keyatt, INT8OID, keys, n, held);
    pfree(keys);
}

/* The refusal for a restricted session's row left in no graph. */
static void
departure_refuse(Oid relid, int64 id)
{
    ereport(ERROR,
            (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
             errmsg("a row leaves the default graph only by its delete, or while a named graph holds it"),
             errdetail("Row %lld of %s would be left in no graph.",
                       (long long) id, get_rel_name(relid)),
             errhint("Delete the row, or have an administrator add it to a named graph first.")));
}

/*
 * pdb_departure_settle - after a delete's collection, the registered row
 * relid/id is taken off the registry and judged.  A row still outside the
 * default graph that no named graph holds is refused for a restricted
 * session: a policy refused its collection, or the removal was not a
 * delete.  Otherwise, when the registration left the default graph, the
 * marker is left if the row still exists outside it or the check cannot
 * tell.
 */
void
pdb_departure_settle(Oid relid, int64 id, uint64 owner)
{
    DepartureKey key;
    DepartureEntry *e;
    bool        leaves_default;
    Relation    rel;
    AttrNumber  keyatt;
    AttrNumber  bitatt;
    Snapshot    snap;
    int         state = -1;

    if (!departure_registry_live() || !OidIsValid(relid))
        return;
    memset(&key, 0, sizeof(key));
    key.relid = relid;
    key.id = id;
    e = (DepartureEntry *) hash_search(departure_registry, &key, HASH_FIND, NULL);
    /* An entry another operation owns is judged at that one's settle. */
    if (e == NULL || e->owner != owner)
        return;
    leaves_default = e->leaves_default;
    (void) hash_search(departure_registry, &key, HASH_REMOVE, NULL);

    CommandCounterIncrement();
    rel = table_open(relid, AccessShareLock);
    keyatt = get_attnum(relid, relid == pdb_relid("pdb_nodes") ? "node_id" : "edge_id");
    bitatt = get_attnum(relid, "in_default");
    if (keyatt != InvalidAttrNumber && bitatt != InvalidAttrNumber)
    {
        snap = RegisterSnapshot(GetLatestSnapshot());
        state = departed_row_state(rel, keyatt, bitatt, id, snap);
        UnregisterSnapshot(snap);
    }
    table_close(rel, AccessShareLock);
    if (state == 1 && departure_caller_restricted() && !named_graph_holds(relid, id))
        departure_refuse(relid, id);
    if (state != 0 && leaves_default)
        departure_record();
}

/*
 * pdb_departure_settle_many - pdb_departure_settle for n registered rows of
 * relid at once, as a statement that registered them all settles them: one
 * command-counter step and one snapshot read every row's state, the
 * caller's restriction is asked once, the named graphs' holds of the rows
 * still outside the default graph are read and locked in one pass, and
 * the marker is recorded once.  The one snapshot for the holds is kept
 * across a wait on one of them, so a hold another session commits during
 * that wait is not seen and the row is refused: a refusal the caller can
 * retry, never an admission.  Each row is judged as
 * pdb_departure_settle judges it, except that a restricted caller is
 * refused a row whose state cannot be read; an id not (or no longer) registered,
 * or registered by another operation (owner), is skipped, so one listed
 * twice is settled once.  A caller no restriction
 * confines is refused nothing, and the rows' states decide only whether
 * the marker is recorded: their reading stops at the first row that left
 * the default graph and stands outside it.
 */
static void
pdb_departure_settle_many(Oid relid, const int64 *ids, uint64 n, uint64 owner)
{
    int64      *todo;
    int        *states;
    bool       *held;
    int         m = 0;
    int         departed = 0;
    bool        record = false;
    uint64      i;
    int         j;
    Relation    rel;
    AttrNumber  keyatt;
    AttrNumber  bitatt;
    bool        restricted;

    if (!departure_registry_live() || !OidIsValid(relid) || n == 0)
        return;
    if (n > (uint64) INT_MAX)
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("a statement registered more than %d departures", INT_MAX)));
    todo = palloc_extended((Size) n * sizeof(int64), MCXT_ALLOC_HUGE);
    states = palloc_extended((Size) n * sizeof(int), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
    {
        DepartureKey key;
        DepartureEntry *e;

        memset(&key, 0, sizeof(key));
        key.relid = relid;
        key.id = ids[i];
        e = (DepartureEntry *) hash_search(departure_registry, &key, HASH_FIND, NULL);
        /* An entry another operation owns is judged at that one's settle. */
        if (e == NULL || e->owner != owner)
            continue;
        /* Every row is judged; the marker follows any that left the
         * default graph and still stands outside it. */
        states[m] = e->leaves_default ? 1 : 0;
        todo[m++] = ids[i];
        (void) hash_search(departure_registry, &key, HASH_REMOVE, NULL);
    }
    if (m == 0)
    {
        pfree(todo);
        pfree(states);
        return;
    }

    restricted = departure_caller_restricted();
    {
        bool       *leaves = palloc_extended((Size) m * sizeof(bool), MCXT_ALLOC_HUGE);
        bool        any_leaves = false;

        for (j = 0; j < m; j++)
        {
            leaves[j] = states[j] == 1;
            any_leaves |= leaves[j];
        }
        CommandCounterIncrement();
        rel = table_open(relid, AccessShareLock);
        keyatt = get_attnum(relid, departure_rel_is_nodes(relid) ? "node_id" : "edge_id");
        bitatt = get_attnum(relid, "in_default");
        if (keyatt != InvalidAttrNumber && bitatt != InvalidAttrNumber)
        {
            Snapshot    snap = RegisterSnapshot(GetLatestSnapshot());

            /* Unrestricted, only the marker is at stake: the first row
             * that left the default graph and stands outside it records
             * it, and the rows after it are not read. */
            departed_rows_state(rel, keyatt, bitatt, todo, m, snap, states,
                                restricted || !any_leaves ? NULL : leaves);
            UnregisterSnapshot(snap);
        }
        else
            for (j = 0; j < m; j++)
                states[j] = -1;
        table_close(rel, AccessShareLock);

        /* The rows still outside the default graph, for the holds.  A
         * restricted caller is refused a row whose state cannot be read,
         * as the membership removal guard refuses one: the answer is
         * never a guess in its favour. */
        for (j = 0; j < m; j++)
        {
            if (states[j] != 0 && leaves[j])
                record = true;
            if (states[j] == -1 && restricted)
                departure_refuse(relid, todo[j]);
            if (states[j] == 1)
                todo[departed++] = todo[j];
        }
        pfree(leaves);
    }

    if (departed > 0 && restricted)
    {
        held = palloc_extended((Size) departed * sizeof(bool), MCXT_ALLOC_HUGE);
        named_graphs_hold(relid, todo, departed, held);
        for (j = 0; j < departed; j++)
            if (!held[j])
                departure_refuse(relid, todo[j]);
        pfree(held);
    }
    pfree(todo);
    pfree(states);
    if (record)
        departure_record();
}

/* The row trigger itself (described above departure_record). */
PG_FUNCTION_INFO_V1(pdb_default_graph_departed);
Datum
pdb_default_graph_departed(PG_FUNCTION_ARGS)
{
    TriggerData *trigdata = (TriggerData *) fcinfo->context;

    if (!CALLED_AS_TRIGGER(fcinfo))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_default_graph_departed: not called as a trigger")));
    if (!TRIGGER_FIRED_AFTER(trigdata->tg_event) ||
        !TRIGGER_FIRED_FOR_ROW(trigdata->tg_event))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_default_graph_departed must fire AFTER, FOR EACH ROW")));
    /* A registered row's departure by UPDATE is settled by the delete that
     * registered it, after its collection.  Any other UPDATE by a
     * restricted session must leave the row in a named graph: one left in
     * no graph would keep the marker set for every session, and only a
     * delete may take a tenant's row out of every graph.  Judged on every
     * row, before the once-a-transaction return below.  An INSERT outside
     * the default graph names a graph that exists (pdb_graph_write_guard),
     * whose membership the insert's own statement trigger writes. */
    if (TRIGGER_FIRED_BY_UPDATE(trigdata->tg_event))
    {
        Relation    rel = trigdata->tg_relation;
        Oid         relid = RelationGetRelid(rel);
        AttrNumber  keyatt = get_attnum(relid, departure_rel_is_nodes(relid)
                                        ? "node_id" : "edge_id");
        TupleTableSlot *slot = trigdata->tg_newslot;

        if (keyatt != InvalidAttrNumber && slot != NULL)
        {
            bool        isnull;
            Datum       v = slot_getattr(slot, keyatt, &isnull);

            if (!isnull && departure_registered(relid, DatumGetInt64(v)))
                PG_RETURN_POINTER(NULL);
            if (!isnull && departure_caller_restricted() &&
                !named_graph_holds(relid, DatumGetInt64(v)))
                departure_refuse(relid, DatumGetInt64(v));
        }
    }
    if (departed_lxid == PDB_MY_LXID)
        PG_RETURN_POINTER(NULL);

    departure_record();
    PG_RETURN_POINTER(NULL);
}

/*
 * The graph ids this transaction has found in pdb_graphs, and locked, in
 * the subtransaction that found them: a subtransaction's abort releases
 * its row locks, so an id is trusted again only in the subtransaction that
 * checked it.
 */
static List *graph_ids_checked = NIL;
static LocalTransactionId graph_ids_lxid = InvalidLocalTransactionId;
static SubTransactionId graph_ids_subid = InvalidSubTransactionId;

/*
 * graph_must_exist - raises unless the graph id names a graph in
 * pdb_graphs.  The catalog row is locked FOR KEY SHARE until the
 * transaction ends (key_row_held), so a concurrent pdb_drop_graph waits,
 * and a row written into the graph is never left naming a graph that is
 * gone.
 */
static void
graph_must_exist(int32 graph_id)
{
    Oid         graphs = pdb_relid("pdb_graphs");
    AttrNumber  keyatt;
    MemoryContext old;

    if (graph_ids_lxid != PDB_MY_LXID ||
        graph_ids_subid != GetCurrentSubTransactionId())
    {
        graph_ids_checked = NIL;    /* its memory went with its transaction
                                     * or is still owned by it */
        graph_ids_lxid = PDB_MY_LXID;
        graph_ids_subid = GetCurrentSubTransactionId();
    }
    if (list_member_int(graph_ids_checked, graph_id))
        return;
    if (!OidIsValid(graphs))
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_TABLE),
                 errmsg("pdb_graphs is missing"),
                 errhint("Install the extension's current SQL.")));
    keyatt = get_attnum(graphs, "graph_id");
    if (keyatt == InvalidAttrNumber ||
        !key_row_held(graphs, keyatt, INT4OID, Int32GetDatum(graph_id)))
        ereport(ERROR,
                (errcode(ERRCODE_FOREIGN_KEY_VIOLATION),
                 errmsg("graph_id %d names no graph", graph_id),
                 errhint("Create the graph with pdb_create_graph() first, or write the row "
                         "in the default graph (graph_id 1).")));
    old = MemoryContextSwitchTo(CurTransactionContext);
    graph_ids_checked = lappend_int(graph_ids_checked, graph_id);
    MemoryContextSwitchTo(old);
}

/*
 * pdb_graph_write_guard - BEFORE ROW INSERT OR UPDATE OF graph_id on
 * pdb_nodes and pdb_edges_topology.
 *   - A row's graph_id must name a graph, whoever writes it: nothing else
 *     ties the column to pdb_graphs, and a row in a graph that does not
 *     exist is outside the default graph for good.  The row's graph is
 *     locked as long as the writer's transaction lasts.
 *   - A restricted session (departure_caller_restricted) may not change a
 *     row's graph_id: the collection paths and the scope backfill act on
 *     it as the owner.
 *   - A relationship a restricted session inserts starts in the default
 *     graph; the insert's statement trigger then sets the bit from the
 *     endpoints' memberships (_pdb_edge_scope_rows).  An explicit false
 *     would otherwise record the marker for a row the statement trigger
 *     puts back.
 * Not run under session_replication_role = replica (a restore that loads
 * the rows before the catalog), as an ordinary trigger is not.
 */
PG_FUNCTION_INFO_V1(pdb_graph_write_guard);
Datum
pdb_graph_write_guard(PG_FUNCTION_ARGS)
{
    TriggerData *trigdata = (TriggerData *) fcinfo->context;
    Relation    rel;
    TupleDesc   desc;
    HeapTuple   newtup;
    AttrNumber  gatt;
    bool        gnull;
    int32       g = 1;
    bool        changed = true;

    if (!CALLED_AS_TRIGGER(fcinfo))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_graph_write_guard: not called as a trigger")));
    if (!TRIGGER_FIRED_BEFORE(trigdata->tg_event) ||
        !TRIGGER_FIRED_FOR_ROW(trigdata->tg_event) ||
        TRIGGER_FIRED_BY_DELETE(trigdata->tg_event))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_graph_write_guard must fire BEFORE INSERT OR UPDATE, FOR EACH ROW")));
    rel = trigdata->tg_relation;
    desc = RelationGetDescr(rel);
    newtup = TRIGGER_FIRED_BY_UPDATE(trigdata->tg_event)
        ? trigdata->tg_newtuple : trigdata->tg_trigtuple;
    gatt = get_attnum(RelationGetRelid(rel), "graph_id");
    if (gatt == InvalidAttrNumber)
        return PointerGetDatum(newtup);

    g = DatumGetInt32(heap_getattr(newtup, gatt, desc, &gnull));
    if (TRIGGER_FIRED_BY_UPDATE(trigdata->tg_event))
    {
        bool        onull;
        int32       og = DatumGetInt32(heap_getattr(trigdata->tg_trigtuple, gatt, desc, &onull));

        changed = (gnull != onull) || (!gnull && g != og);
        if (changed && departure_caller_restricted())
            ereport(ERROR,
                    (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                     errmsg("a restricted session cannot change a row's graph_id"),
                     errhint("Graph membership changes through the graph functions "
                             "and Cypher, not the column.")));
    }
    if (changed && !gnull && g != 1)
        graph_must_exist(g);

    if (TRIGGER_FIRED_BY_INSERT(trigdata->tg_event) &&
        !departure_rel_is_nodes(RelationGetRelid(rel)))
    {
        AttrNumber  bitatt = get_attnum(RelationGetRelid(rel), "in_default");
        bool        bnull;

        if (bitatt != InvalidAttrNumber &&
            !DatumGetBool(heap_getattr(newtup, bitatt, desc, &bnull)) && !bnull &&
            departure_caller_restricted())
        {
            int         cols[1];
            Datum       vals[1];
            bool        nulls[1];

            cols[0] = bitatt;
            vals[0] = BoolGetDatum(true);
            nulls[0] = false;
            newtup = heap_modify_tuple_by_cols(newtup, desc, 1, cols, vals, nulls);
        }
    }
    return PointerGetDatum(newtup);
}

/*
 * pdb_membership_removal_guard - AFTER DELETE FOR EACH STATEMENT on the
 * graph junctions (pdb_node_graphs, pdb_edge_scope), with the deleted rows
 * as its transition table.  A restricted session may not remove the last
 * membership of a row that is outside the default graph unless a delete
 * registered the row (pdb_departure_register), and the delete then settles
 * it: such a row would be left in no graph, and would keep the departure
 * marker set for every session.  The row and the other memberships are
 * read under the newest snapshot with no policy (departed_row_state,
 * named_graph_holds), the membership found locked, so a concurrent
 * departure of the row and this removal cannot both pass.
 */
PG_FUNCTION_INFO_V1(pdb_membership_removal_guard);
Datum
pdb_membership_removal_guard(PG_FUNCTION_ARGS)
{
    TriggerData *trigdata = (TriggerData *) fcinfo->context;
    Relation    jrel;
    bool        nodes;
    Oid         mainrel;
    AttrNumber  jkey;
    AttrNumber  mkey;
    AttrNumber  mbit;
    TupleTableSlot *slot;
    Relation    mrel;

    if (!CALLED_AS_TRIGGER(fcinfo))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_membership_removal_guard: not called as a trigger")));
    if (!TRIGGER_FIRED_AFTER(trigdata->tg_event) ||
        !TRIGGER_FIRED_FOR_STATEMENT(trigdata->tg_event) ||
        !TRIGGER_FIRED_BY_DELETE(trigdata->tg_event) ||
        trigdata->tg_oldtable == NULL)
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_membership_removal_guard must fire AFTER DELETE, FOR EACH "
                        "STATEMENT, with an OLD TABLE")));
    if (!departure_caller_restricted())
        PG_RETURN_POINTER(NULL);

    jrel = trigdata->tg_relation;
    nodes = RelationGetRelid(jrel) == pdb_relid("pdb_node_graphs");
    mainrel = pdb_relid(nodes ? "pdb_nodes" : "pdb_edges_topology");
    jkey = get_attnum(RelationGetRelid(jrel), nodes ? "node_id" : "edge_id");
    mkey = get_attnum(mainrel, nodes ? "node_id" : "edge_id");
    mbit = get_attnum(mainrel, "in_default");
    if (!OidIsValid(mainrel) || jkey == InvalidAttrNumber ||
        mkey == InvalidAttrNumber || mbit == InvalidAttrNumber)
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("pdb_membership_removal_guard: %s is not a graph junction",
                        RelationGetRelationName(jrel))));

    CommandCounterIncrement();
    mrel = table_open(mainrel, AccessShareLock);
    slot = MakeSingleTupleTableSlot(RelationGetDescr(jrel), &TTSOpsMinimalTuple);
    tuplestore_rescan(trigdata->tg_oldtable);
    while (tuplestore_gettupleslot(trigdata->tg_oldtable, true, false, slot))
    {
        bool        isnull;
        Datum       v = slot_getattr(slot, jkey, &isnull);
        int64       id;
        Snapshot    snap;
        int         state;

        CHECK_FOR_INTERRUPTS();
        if (isnull)
            continue;
        id = DatumGetInt64(v);
        if (departure_registered(mainrel, id))
            continue;
        snap = RegisterSnapshot(GetLatestSnapshot());
        state = departed_row_state(mrel, mkey, mbit, id, snap);
        UnregisterSnapshot(snap);
        /* Gone, or still in the default graph: nothing is left in no
         * graph.  A state that cannot be told is refused. */
        if (state == 0)
            continue;
        if (state == 1 && named_graph_holds(mainrel, id))
            continue;
        departure_refuse(mainrel, id);
    }
    ExecDropSingleTupleTableSlot(slot);
    table_close(mrel, AccessShareLock);
    PG_RETURN_POINTER(NULL);
}

/*
 * _pdb_membership_remove(kind, id, graph_id, collect) - removes a node's or
 * a relationship's membership of a graph, as the SQL graph functions and
 * the APOC delete helpers do: the default graph's bit cleared, or a named
 * graph's junction rows deleted.  A node takes its incident relationships'
 * membership of that graph with it.  With collect, a row left in no graph
 * is then deleted (pdb_scope_gc_node, pdb_scope_gc_edge).  Every row it
 * removes is registered first and settled at the end
 * (pdb_departure_settle): a collected row records nothing, a restricted
 * session's row left in no graph is refused, and a row that left the
 * default graph and still exists outside it records the marker.
 *
 * Runs as the caller, every statement through SPI, so the caller's
 * privileges and row security judge each row: rows the caller cannot see
 * are neither locked, registered nor changed.  The relationships it
 * changes are the ones it locked and registered, so a relationship added
 * after the lock is not taken out by a statement that never registered it.
 *
 * The row's own membership removal, made under its row lock, is the proof
 * that it was a member of the graph.  When it changes nothing (the row is
 * not a member, or the caller cannot see it), nothing else happens: a
 * node's relationships keep their membership and no row is collected.
 * Only a proven row is handed to the collection (pdb_departure_prove).
 *
 * Returns NULL when the row's membership was not removed.  Otherwise, for a
 * node, the number of its relationships whose membership went (which may
 * be 0); for a relationship, 1.
 */
PG_FUNCTION_INFO_V1(pdb_membership_remove);
Datum
pdb_membership_remove(PG_FUNCTION_ARGS)
{
    text       *kind_t;
    char       *kind;
    int64       id;
    int32       graph_id;
    bool        collect;
    bool        node;
    bool        leaves;
    Oid         nodes_rel = pdb_relid("pdb_nodes");
    Oid         edges_rel = pdb_relid("pdb_edges_topology");
    int64      *edges = NULL;
    uint64      n_edges = 0;
    int64       removed = 0;
    bool        member = false; /* the row's own membership removal changed a row */
    uint64      owner = pdb_departure_owner();
    Datum       args[3];
    Oid         argtypes[3];
    uint64      i;

    if (PG_ARGISNULL(0) || PG_ARGISNULL(1) || PG_ARGISNULL(2) || PG_ARGISNULL(3))
        PG_RETURN_NULL();
    kind_t = PG_GETARG_TEXT_PP(0);
    kind = text_to_cstring(kind_t);
    id = PG_GETARG_INT64(1);
    graph_id = PG_GETARG_INT32(2);
    collect = PG_GETARG_BOOL(3);
    if (strcmp(kind, "node") == 0)
        node = true;
    else if (strcmp(kind, "edge") == 0)
        node = false;
    else
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("_pdb_membership_remove: kind must be 'node' or 'edge'")));
    leaves = (graph_id == 1);

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "_pdb_membership_remove: SPI_connect failed");

    args[0] = Int64GetDatum(id);
    argtypes[0] = INT8OID;
    args[1] = Int32GetDatum(graph_id);
    argtypes[1] = INT4OID;

    /* cppcheck-suppress legacyUninitvar ;
     * both accepted kinds set node; any other kind raised ERROR above. */
    if (node)
    {
        static const char *const ends[2] = {"from_node", "to_node"};
        int         end;
        uint64      cap = 16;

        /* The node first, then its relationships in this graph, as the
         * engine's delete path locks them.  The second pass leaves out
         * self-loops, which the first already returned, so each
         * relationship is listed once.  The list is a huge allocation:
         * a node's relationships may outgrow a plain palloc's 1 GB. */
        if (SPI_execute_with_args("SELECT 1 FROM pdb_nodes WHERE node_id = $1 FOR UPDATE",
                                  1, argtypes, args, NULL, false, 0) != SPI_OK_SELECT)
            elog(ERROR, "_pdb_membership_remove: the node lock failed");
        if (SPI_processed == 0)
        {
            /* No such node, or one the caller cannot see. */
            SPI_finish();
            PG_RETURN_NULL();
        }
        SPI_freetuptable(SPI_tuptable);
        edges = palloc_extended(cap * sizeof(int64), MCXT_ALLOC_HUGE);
        for (end = 0; end < 2; end++)
        {
            char        q[512];
            uint64      k;

            snprintf(q, sizeof(q),
                     leaves
                     ? "SELECT edge_id FROM pdb_edges_topology e "
                       "WHERE e.%s = $1 AND e.in_default AND $2 = 1%s FOR UPDATE"
                     : "SELECT edge_id FROM pdb_edges_topology e "
                       "WHERE e.%s = $1 AND EXISTS (SELECT 1 FROM pdb_edge_scope s "
                       "WHERE s.edge_id = e.edge_id AND s.graph_id = $2)%s FOR UPDATE",
                     ends[end], end == 1 ? " AND e.from_node <> e.to_node" : "");
            if (SPI_execute_with_args(q, 2, argtypes, args, NULL, false, 0) != SPI_OK_SELECT)
                elog(ERROR, "_pdb_membership_remove: the relationship lock failed");
            for (k = 0; k < SPI_processed; k++)
            {
                bool        isnull;
                Datum       d = SPI_getbinval(SPI_tuptable->vals[k],
                                              SPI_tuptable->tupdesc, 1, &isnull);

                CHECK_FOR_INTERRUPTS();
                if (isnull)
                    continue;
                if (n_edges == cap)
                {
                    cap *= 2;
                    edges = repalloc_huge(edges, cap * sizeof(int64));
                }
                edges[n_edges++] = DatumGetInt64(d);
            }
            SPI_freetuptable(SPI_tuptable);
        }

        pdb_departure_register(nodes_rel, id, leaves, owner);
        for (i = 0; i < n_edges; i++)
        {
            CHECK_FOR_INTERRUPTS();
            pdb_departure_register(edges_rel, edges[i], leaves, owner);
        }

        {
            Datum       arr_d;
            Datum      *elems;

            /* The relationships travel to the UPDATE as one array, which
             * holds at most MaxArraySize elements. */
            if (n_edges > MaxArraySize)
                ereport(ERROR,
                        (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                         errmsg("_pdb_membership_remove: node " INT64_FORMAT
                                " has more relationships in the graph than one statement can remove",
                                id)));
            elems = palloc_extended((n_edges > 0 ? n_edges : 1) * sizeof(Datum),
                                    MCXT_ALLOC_HUGE);

            for (i = 0; i < n_edges; i++)
                elems[i] = Int64GetDatum(edges[i]);
            arr_d = PointerGetDatum(construct_array(elems, (int) n_edges, INT8OID, sizeof(int64),
                                                    FLOAT8PASSBYVAL, TYPALIGN_DOUBLE));
            args[2] = arr_d;
            argtypes[2] = INT8ARRAYOID;
        }
        /* The node's own membership first: what it changes is the proof
         * that the node was a member.  Its relationships' membership goes
         * only for a proven member. */
        if (leaves)
        {
            if (SPI_execute_with_args("UPDATE pdb_nodes SET in_default = false "
                                      "WHERE node_id = $1 AND in_default",
                                      1, argtypes, args, NULL, false, 0) != SPI_OK_UPDATE)
                elog(ERROR, "_pdb_membership_remove: the node update failed");
        }
        else if (SPI_execute_with_args("DELETE FROM pdb_node_graphs "
                                       "WHERE node_id = $1 AND graph_id = $2",
                                       2, argtypes, args, NULL, false, 0) != SPI_OK_DELETE)
            elog(ERROR, "_pdb_membership_remove: the membership delete failed");
        /* A removal nested in this call (a trigger's, on the rows locked
         * above) may have taken the node out of this graph first and
         * proved it under this call's entry. */
        member = SPI_processed > 0 ||
            pdb_departure_proven(nodes_rel, id, owner, graph_id);
        if (member)
        {
            if (leaves)
            {
                if (SPI_execute_with_args("UPDATE pdb_edges_topology SET in_default = false "
                                          "WHERE edge_id = ANY($3) AND in_default AND $2 = 1",
                                          3, argtypes, args, NULL, false, 0) != SPI_OK_UPDATE)
                    elog(ERROR, "_pdb_membership_remove: the relationship update failed");
            }
            else if (SPI_execute_with_args("DELETE FROM pdb_edge_scope "
                                           "WHERE graph_id = $2 AND edge_id = ANY($3)",
                                           3, argtypes, args, NULL, false, 0) != SPI_OK_DELETE)
                elog(ERROR, "_pdb_membership_remove: the relationship membership delete failed");
            removed = (int64) SPI_processed;
        }
        /* Proven whether or not this call collects: an enclosing delete
         * of the same row (described above the registry) collects it. */
        if (member)
            pdb_departure_prove(nodes_rel, id, graph_id);
        if (member && collect)
        {
            if (SPI_execute_with_args("SELECT pdb_scope_gc_node($1)",
                                      1, argtypes, args, NULL, false, 0) != SPI_OK_SELECT)
                elog(ERROR, "_pdb_membership_remove: the collection failed");
        }
    }
    else
    {
        uint64      locked;

        if (SPI_execute_with_args("SELECT 1 FROM pdb_edges_topology WHERE edge_id = $1 FOR UPDATE",
                                  1, argtypes, args, NULL, false, 0) != SPI_OK_SELECT)
            elog(ERROR, "_pdb_membership_remove: the relationship lock failed");
        locked = SPI_processed;
        SPI_freetuptable(SPI_tuptable);
        if (locked == 0)
        {
            /* No such relationship, or one the caller cannot see. */
            SPI_finish();
            PG_RETURN_NULL();
        }
        pdb_departure_register(edges_rel, id, leaves, owner);
        if (leaves)
        {
            if (SPI_execute_with_args("UPDATE pdb_edges_topology SET in_default = false "
                                      "WHERE edge_id = $1 AND in_default",
                                      1, argtypes, args, NULL, false, 0) != SPI_OK_UPDATE)
                elog(ERROR, "_pdb_membership_remove: the relationship update failed");
        }
        else if (SPI_execute_with_args("DELETE FROM pdb_edge_scope "
                                       "WHERE edge_id = $1 AND graph_id = $2",
                                       2, argtypes, args, NULL, false, 0) != SPI_OK_DELETE)
            elog(ERROR, "_pdb_membership_remove: the relationship membership delete failed");
        /* The relationship's own membership removal is its proof, or one
         * nested in this call that took it out of this graph first. */
        member = SPI_processed > 0 ||
            pdb_departure_proven(edges_rel, id, owner, graph_id);
        removed = member ? 1 : 0;
        if (member)
            pdb_departure_prove(edges_rel, id, graph_id);
        if (member && collect)
        {
            if (SPI_execute_with_args("SELECT pdb_scope_gc_edge($1)",
                                      1, argtypes, args, NULL, false, 1) != SPI_OK_SELECT)
                elog(ERROR, "_pdb_membership_remove: the collection failed");
        }
    }

    /* Every row registered above is settled, whichever way it ended; when
     * the row's own removal changed nothing, nothing left, and the rows
     * are only taken off the registry. */
    if (member)
    {
        if (node)
            pdb_departure_settle(nodes_rel, id, owner);
        for (i = 0; i < n_edges; i++)
        {
            CHECK_FOR_INTERRUPTS();
            pdb_departure_settle(edges_rel, edges[i], owner);
        }
        if (!node)
            pdb_departure_settle(edges_rel, id, owner);
    }
    else
    {
        if (node)
            pdb_departure_forget(nodes_rel, id, owner);
        for (i = 0; i < n_edges; i++)
            pdb_departure_forget(edges_rel, edges[i], owner);
        if (!node)
            pdb_departure_forget(edges_rel, id, owner);
    }
    SPI_finish();
    if (!member)
        PG_RETURN_NULL();
    PG_RETURN_INT64(removed);
}

void pdb_invalidate_graph_fastpath(void);
void
pdb_invalidate_graph_fastpath(void)
{
    fastpath_cached = false;
}



/* Public engine API for the GUC layer.  Drops both the resolved
 * graph_id cache and the junction fastpath in one call. */
void
pdb_invalidate_current_graph_cache(void)
{
    graph_id_valid = false;
    fastpath_cached = false;
    graph_store_scope_invalidate();   /* the read scope resolves from these */
}


/*
 * get_current_graph_id - Resolve current graph name to graph_id.
 * Lazily caches the result. Must be called within an SPI connection.
 */
/*
 * The current graph's id WITHOUT SPI: the cached answer, 1 for the default
 * graph, -1 when a named graph has not been resolved yet.  For callers
 * inside the executor or the planner (the access method, a cost
 * estimate), where SPI_execute would run a query in the middle of the one
 * being executed and corrupt its executor state.
 */
int
get_current_graph_id_nospi(void)
{
    if (graph_catalog_cache_current() && graph_id_valid)
        return cached_graph_id;
    if (plexaridb_current_graph == NULL ||
        strcmp(plexaridb_current_graph, "default") == 0)
        return 1;
    return -1;
}

/* The graph registry names every graph, and the tenant grant withholds it.
 * Resolving the session's own graph and deciding the one-graph fast path
 * are the engine's reads, so they run as the registry's owner.  Each runs
 * a plan kept for the backend (generic: its shape does not depend on the
 * name), so the per-statement re-read plans nothing.  A re-read can come
 * between a caller's own SPI query and its reading of the result (the
 * caches are dropped mid-statement by an invalidation), so it leaves the
 * caller's SPI_tuptable and SPI_processed as it found them and hands its
 * one value back: *found whether a row came, *value its first column (1
 * when NULL, the default graph).
 *
 * It takes its own SPI level.  These reads are reached from inside the
 * executor (a store reader asking which graph is current) with no connection
 * of the reader's: at top level SPI_execute_plan would refuse, but under a
 * PL/pgSQL statement it runs at that statement's level, and SPI resets the
 * level's executor memory when it ends, freeing the query still running.
 * Without an active snapshot it answers SPI_ERROR_UNCONNECTED, and the caller
 * degrades. */
static SPIPlanPtr graphs_plan_by_name = NULL;

/* The search_path SQL run as another role runs under: the system catalog
 * and, explicitly last, the temporary schema -- never a schema the caller
 * put on its path, whose functions or operators would run as that role.
 * The SQL names the extension's relations by schema (pdb_ext_qualified).
 * Taken before the identity switch; returns the GUC nest level that
 * pdb_owner_search_path_restore restores after it, however the SQL ended.
 *
 * This is safe only because the owner's SQL finds an exact match in
 * pg_catalog for every function, operator, cast and type it uses: pg_temp
 * is never searched for functions or operators, and is searched last for
 * relations and types, where an unqualified name pg_catalog lacks would
 * find one the caller made.  New owner SQL names its relations by schema
 * and qualifies its operators and casts. */
int
pdb_owner_search_path_pin(void)
{
    int         nest = NewGUCNestLevel();

    (void) set_config_option("search_path", "pg_catalog, pg_temp",
                             PGC_USERSET, PGC_S_SESSION, GUC_ACTION_SAVE,
                             true, 0, false);
    return nest;
}

void
pdb_owner_search_path_restore(int nest)
{
    AtEOXact_GUC(false, nest);
}

/* A relation of the extension, qualified by its schema, for SQL an owner's
 * read runs (palloc'd). */
char *
pdb_ext_qualified(const char *relname)
{
    Oid         nsp = pdb_extension_namespace();
    char       *nspname = OidIsValid(nsp) ? get_namespace_name(nsp) : NULL;

    if (nspname == NULL)
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_SCHEMA),
                 errmsg("the plexaridb extension's schema is not found")));
    return psprintf("%s.%s", quote_identifier(nspname), quote_identifier(relname));
}

static int
graphs_read(SPIPlanPtr *slot, const char *sql, int nargs, Oid *types,
            Datum *values, int64 *value, bool *found)
{
    volatile int ret = SPI_ERROR_UNCONNECTED;
    Oid         save_userid;
    int         save_sec;
    int         nest;
    Oid         owner = pdb_rel_owner("pdb_graphs");

    *found = false;

    if (!ActiveSnapshotSet() || SPI_connect() != SPI_OK_CONNECT)
        return SPI_ERROR_UNCONNECTED;
    GetUserIdAndSecContext(&save_userid, &save_sec);
    nest = pdb_owner_search_path_pin();
    if (OidIsValid(owner))
        SetUserIdAndSecContext(owner, save_sec | SECURITY_LOCAL_USERID_CHANGE |
                               SECURITY_RESTRICTED_OPERATION);
    PG_TRY();
    {
        /* sql names pdb_graphs as %s: the qualified relation */
        if (*slot == NULL)
        {
            SPIPlanPtr  plan = SPI_prepare_cursor(psprintf(sql, pdb_ext_qualified("pdb_graphs")),
                                                  nargs, types, CURSOR_OPT_GENERIC_PLAN);

            if (plan == NULL)
                ret = SPI_result;
            else if (SPI_keepplan(plan) != 0)
                ret = SPI_ERROR_ARGUMENT;
            else
                *slot = plan;
        }
        if (*slot != NULL)
            ret = SPI_execute_plan(*slot, values, NULL, true, 1);
    }
    PG_FINALLY();
    {
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
    if (*slot != NULL && ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        bool        isnull;
        Datum       d = SPI_getbinval(SPI_tuptable->vals[0],
                                      SPI_tuptable->tupdesc, 1, &isnull);

        *value = isnull ? 1 : DatumGetInt64(d);
        *found = true;
    }
    if (*slot != NULL && ret >= 0)
        SPI_freetuptable(SPI_tuptable);
    SPI_finish();               /* restores the caller's results */
    return ret;
}

/* A read-only query run as the owner of `relname`, in a restricted
 * security context, the caller's identity restored however it ends
 * (plexaridb.h). */
int
pdb_read_as_owner(const char *relname, const char *sql, int nargs,
                  Oid *types, Datum *values, long count)
{
    volatile int ret = SPI_ERROR_UNCONNECTED;
    Oid         save_userid;
    int         save_sec;
    int         nest;
    Oid         owner = pdb_rel_owner(relname);

    GetUserIdAndSecContext(&save_userid, &save_sec);
    /* pinned before the switch, restored after it, however the read ends */
    nest = pdb_owner_search_path_pin();
    if (OidIsValid(owner))
        SetUserIdAndSecContext(owner, save_sec | SECURITY_LOCAL_USERID_CHANGE |
                               SECURITY_RESTRICTED_OPERATION);
    PG_TRY();
    {
        ret = (nargs > 0)
            ? SPI_execute_with_args(sql, nargs, types, values, NULL, true, count)
            : SPI_execute(sql, true, count);
    }
    PG_FINALLY();
    {
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
    return ret;
}

int
get_current_graph_id(void)
{
    int     ret;
    int64   gid = 1;
    bool    found;

    if (graph_catalog_cache_current() && graph_id_valid)
        return cached_graph_id;
    graph_catalog_cache_arm();

    /* Default name → fast path */
    if (plexaridb_current_graph == NULL ||
        strcmp(plexaridb_current_graph, "default") == 0)
    {
        cached_graph_id = 1;
        graph_id_valid = true;
        return 1;
    }

    ret = graphs_read(&graphs_plan_by_name,
        "SELECT graph_id::bigint FROM %s WHERE graph_name = $1",
        1,
        (Oid[]) {TEXTOID},
        (Datum[]) {CStringGetTextDatum(plexaridb_current_graph)},
        &gid, &found);

    if (ret == SPI_OK_SELECT && found)
        cached_graph_id = (int) gid;
    else if (ret == SPI_ERROR_UNCONNECTED)
    {
        /* When called with no active snapshot to read under (graphs_read),
         * the name → id mapping cannot be resolved.
         *
         * Return -1 (a sentinel never used for a real graph_id) so
         * callers can detect and degrade gracefully — typically by
         * skipping a planner optimization (the predicate stays in
         * the Filter, slower but correct).  This value is NOT cached;
         * the next call with a snapshot resolves it.
         *
         * Not ereport(ERROR, "graph '%s' does not exist"): that would
         * blame the data when the calling context is what is wrong,
         * and fail valid queries.  Returning -1 lets the planner
         * skip the optimization and a later call resolve it. */
        return -1;
    }
    else
    {
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_OBJECT),
                 errmsg("graph '%s' does not exist", plexaridb_current_graph)));
    }

    graph_id_valid = true;
    return cached_graph_id;
}

/*
 * How many rows of one of the graph catalog's tables the statement's
 * snapshot sees, counted no further than `limit`; -1 where there is no
 * snapshot to read under or the table is not there.  The table is read
 * directly, as the owner's read of it was: the answer decides whether a
 * membership filter may be skipped, so it counts every row whatever the
 * caller may see, and no policy or grant narrows it.  The rows a statement
 * wrote itself are not counted (the snapshot's command), as a read-only
 * query's would not be: the invalidation its write sends answers for those.
 */
static int64
graph_catalog_rows(const char *relname, int64 limit)
{
    Oid             relid;
    Relation        rel;
    TupleTableSlot *slot;
    TableScanDesc   scan;
    int64           n = 0;

    if (!ActiveSnapshotSet())
        return -1;
    relid = pdb_relid(relname);
    if (!OidIsValid(relid))
        return -1;
    rel = table_open(relid, AccessShareLock);
    if (rel->rd_rel->relkind != RELKIND_RELATION)
    {
        /* not a table a scan can read: undeterminable */
        table_close(rel, AccessShareLock);
        return -1;
    }
    slot = table_slot_create(rel, NULL);
    scan = table_beginscan(rel, GetActiveSnapshot(), 0, NULL);
    while (n < limit && table_scan_getnextslot(scan, ForwardScanDirection, slot))
        n++;
    table_endscan(scan);
    ExecDropSingleTupleTableSlot(slot);
    table_close(rel, AccessShareLock);
    return n;
}


/* The same count under a snapshot the caller gives (the writers' newest
 * one, pdb_default_graph_alone_for_write). */
static int64
graph_catalog_rows_under(const char *relname, int64 limit, Snapshot snap)
{
    Oid             relid;
    Relation        rel;
    TupleTableSlot *slot;
    TableScanDesc   scan;
    int64           n = 0;

    relid = pdb_relid(relname);
    if (!OidIsValid(relid))
        return -1;
    rel = table_open(relid, AccessShareLock);
    if (rel->rd_rel->relkind != RELKIND_RELATION)
    {
        /* not a table a scan can read: undeterminable */
        table_close(rel, AccessShareLock);
        return -1;
    }
    slot = table_slot_create(rel, NULL);
    scan = table_beginscan(rel, snap, 0, NULL);
    while (n < limit && table_scan_getnextslot(scan, ForwardScanDirection, slot))
        n++;
    table_endscan(scan);
    ExecDropSingleTupleTableSlot(slot);
    table_close(rel, AccessShareLock);
    return n;
}

/*
 * The answer to a pending cache reset (see graph_catalog_reset): the two
 * tables read in place under the latest snapshot, registered for the read,
 * as the writers read them (pdb_default_graph_alone_for_write).  The flag
 * is cleared before the read: the read takes locks, which can deliver
 * another reset, and that one must be answered too.  Without an active
 * snapshot (outside a query), or in parallel mode, where the latest
 * snapshot cannot be taken, nothing is read and the answer is no; a
 * missing table answers no.  The result only ever narrows the fill's.
 */
static void
graph_catalog_revalidate(void)
{
    Snapshot    snap;
    int64       graphs;
    bool        alone;

    graph_catalog_reset = false;
    if (!ActiveSnapshotSet() || IsInParallelMode())
    {
        graph_catalog_revalidated = false;
        return;
    }
    snap = RegisterSnapshot(GetLatestSnapshot());
    graphs = graph_catalog_rows_under("pdb_graphs", 2, snap);
    alone = graphs >= 0 && graphs <= 1 &&
        graph_catalog_rows_under("pdb_default_graph_partial", 1, snap) == 0;
    UnregisterSnapshot(snap);
    graph_catalog_revalidated = graph_catalog_revalidated && alone;
}

/* The cached answer: no on a change to the catalog, whatever else holds;
 * else the fill's answer, narrowed by a re-read for every reset since.
 * Stale is asked again after the re-read, whose locks can deliver a
 * change. */
static bool
junction_fastpath_answer(void)
{
    if (graph_catalog_stale)
        return false;
    if (graph_catalog_reset)
        graph_catalog_revalidate();
    return fastpath_value && graph_catalog_revalidated && !graph_catalog_stale;
}

/*
 * The catalog's half of pdb_use_junction_fastpath: the current graph is the
 * default one, it is the only graph, and no row was ever written outside
 * it, so every row belongs to it and no membership clause filters
 * anything.  Cached for the statement (see the
 * cache block above).
 */
static bool
junction_fastpath_catalog(void)
{
    int64   graphs;

    /* A change to the catalog since the cache filled answers no until the
     * next statement re-reads: a row that left the default graph earlier
     * in this statement (a DO block, a function body) must be filtered by
     * the reads after it.  A cache reset alone is re-read here, in place
     * and with no query, under the latest snapshot, and can only narrow
     * the answer (graph_catalog_revalidate). */
    if (graph_catalog_cache_current() && fastpath_cached)
        return junction_fastpath_answer();
    graph_catalog_cache_arm();
    /* A reset still pending is not answered by the fill, which reads under
     * the statement's snapshot: a commit the reset swallowed may be newer
     * than it.  The answer below re-reads for it. */
    graph_catalog_revalidated = true;

    /* Condition 1: default graph */
    if (get_current_graph_id() != 1)
    {
        fastpath_value = false;
        fastpath_cached = true;
        return false;
    }

    /* Condition 2: only the default graph exists, and no row has left it
     * (pdb_default_graph_departed's marker, pdb_default_graph_partial):
     * the two tables hold one row between them.  Read in place under the
     * statement's snapshot -- every Cypher statement asks, and a query's
     * setup cost more than the two pages it read.  Undeterminable answers
     * no: the junction path filters. */
    graphs = graph_catalog_rows("pdb_graphs", 2);
    if (graphs >= 0 && graphs <= 1)
    {
        int64   departed = graph_catalog_rows("pdb_default_graph_partial", 1);

        fastpath_value = (departed == 0);
    }
    else
        fastpath_value = false;

    fastpath_cached = true;
    return junction_fastpath_answer();
}

/*
 * pdb_default_graph_alone_for_write - the writers' form of the catalog
 * half above (plexaridb.h): the same two tables, read for every write
 * under the newest snapshot, never from a cache.
 *
 * The two ways of being wrong are not alike.  A wrong "not alone" costs
 * the departure marker: the row's default membership is removed and the
 * row collected, the answer the same, and the single-graph path is off
 * until pdb_default_graph_rederive() finds no departed row.  A wrong
 * "alone" -- a named graph missed -- deletes a row that named graph still
 * holds: data loss.  So every doubt answers "not alone":
 * - the newest snapshot, not the statement's, so a graph or a departure
 *   another transaction has committed, or this transaction wrote in an
 *   earlier command of the same statement (a function body, a DO block, a
 *   query calling both), is seen;
 * - no cache, so nothing read before such a change answers after it;
 * - undeterminable (a table missing, no transaction) answers no.
 * What it does not do is answer from the readers' cache, which says no
 * after any invalidation, a full cache reset included: a backend takes one
 * whenever the cluster's other databases fill the shared invalidation
 * queue, and that no is not evidence of a named graph.  The two reads are
 * a page each.  The caller tests that its graph is the default one.
 *
 * A caller that row security restricts (pdb_row_security_restricts: a
 * tenant user, or a role under the tables' policies) is answered "not
 * alone" whatever the catalog holds.  Its delete then removes the row's
 * default membership through an UPDATE, so the UPDATE policies and the
 * tenant guard's update rules govern it, as they always have; a physical
 * DELETE would put the row under the DELETE policies instead, a different
 * policy surface that this predicate is not the place to change.
 */
bool
pdb_default_graph_alone_for_write(void)
{
    Snapshot    snap;
    int64       graphs;
    bool        answer;

    if (!IsTransactionState() || pdb_row_security_restricts())
        return false;
    snap = RegisterSnapshot(GetLatestSnapshot());
    graphs = graph_catalog_rows_under("pdb_graphs", 2, snap);
    answer = graphs >= 0 && graphs <= 1 &&
        graph_catalog_rows_under("pdb_default_graph_partial", 1, snap) == 0;
    UnregisterSnapshot(snap);
    return answer;
}

int
pdb_default_graph_partial_recorded(void)
{
    int64   n = graph_catalog_rows("pdb_default_graph_partial", 1);

    return n < 0 ? -1 : (n > 0);
}

/*
 * The graph store's source tables: every value a store reader serves comes
 * from one of them (the node records, labels and hot columns from
 * pdb_nodes; the topology from pdb_edges_topology; the edge records and hot
 * edge columns from pdb_edge_payload).  A section the store adds from
 * another table adds the table here, so the store refuses a caller who may
 * not read it.  scripts/check-algorithm-role-reads.sh holds every table
 * the store's SQL reads to this list or to its reasoned exceptions.
 */
const char *const pdb_store_source_rels[PDB_STORE_SOURCE_REL_COUNT] = {
    "pdb_nodes", "pdb_edges_topology", "pdb_edge_payload"
};

/* Why pdb_row_security_restricts last answered true for this backend. */
static bool restricts_by_privilege = false;
static bool restricts_by_source = false;

/*
 * pdb_row_security_restricts - May the graph store not answer the caller?
 * True when row security restricts the caller on a store source table, or
 * when the caller lacks SELECT on one.
 *
 * The membership junctions are not asked: they carry the extension's own
 * policies on every install, which hide a membership row only when its node
 * is hidden, so pdb_nodes answers for them -- and asking them would close
 * the store to every role that does not own the tables.
 *
 * The store's readers read the source tables directly and apply neither a
 * policy nor a privilege, so where either applies they must not answer: the
 * SQL forms do, raising permission denied or applying the caller's
 * policies.  A table-level SELECT is asked for: a role granted columns only
 * is refused the store and reads through SQL, where its column grants
 * apply.  A superuser, who bypasses both, returns before any lookup.
 * Otherwise the answer is cached for one (user, statement, command id,
 * local transaction): a SET ROLE or a security-definer call changes the
 * user, a policy, grant or ownership change within a statement is DDL,
 * which advances the command id, and a procedure's COMMIT can repeat the
 * first three.  Callers consult it per row (a prepared plan's variant), so
 * the lookups run once a statement, not once a row.
 *
 * Row security on a source table of a topology graph counts too, for the
 * role the statement runs as or for its caller (pdb_topology_restricts,
 * which keeps its own cache over both): the store lists every node of the
 * graph, so none of its readers may answer a role a source policy hides
 * rows from.  It is asked before the superuser's return: a definer
 * function a superuser owns runs for a caller the policy restricts.
 */
bool
pdb_row_security_restricts(void)
{
    static bool        cached = false;
    static bool        cached_answer = false;
    static bool        cached_privilege = false;
    static Oid         cached_user = InvalidOid;
    static TimestampTz cached_stmt = 0;
    static CommandId   cached_cid = InvalidCommandId;
    static LocalTransactionId cached_lxid = InvalidLocalTransactionId;
    Oid         user;
    TimestampTz stmt;
    CommandId   cid;
    LocalTransactionId lxid;
    bool        restricts = false;
    bool        privilege = false;
    int         i;

    restricts_by_source = pdb_topology_restricts();
    if (restricts_by_source)
    {
        restricts_by_privilege = false;
        return true;
    }
    /* A locked graph (pdb_rls_lock_holds) is answered by no store reader;
     * asked before the superuser's return for the same reason. */
    if (pdb_rls_lock_holds())
    {
        restricts_by_privilege = false;
        return true;
    }
    if (superuser())
        return false;
    user = GetUserId();
    stmt = GetCurrentStatementStartTimestamp();
    cid = GetCurrentCommandId(false);
    lxid = PDB_MY_LXID;
    if (cached && cached_user == user && cached_stmt == stmt &&
        cached_cid == cid && cached_lxid == lxid)
    {
        restricts_by_privilege = cached_privilege;
        return cached_answer;
    }

    for (i = 0; i < PDB_STORE_SOURCE_REL_COUNT && !restricts; i++)
    {
        Oid         relid = pdb_relid(pdb_store_source_rels[i]);

        if (!OidIsValid(relid))
            continue;
        if (pg_class_aclcheck(relid, user, ACL_SELECT) != ACLCHECK_OK)
            restricts = privilege = true;
        else if (check_enable_rls(relid, InvalidOid, true) == RLS_ENABLED)
            restricts = true;
    }
    cached_user = user;
    cached_stmt = stmt;
    cached_cid = cid;
    cached_lxid = lxid;
    cached_answer = restricts;
    cached_privilege = privilege;
    cached = true;
    restricts_by_privilege = privilege;
    return restricts;
}

/* After pdb_row_security_restricts answered true: whether a missing
 * privilege, rather than row security, was the reason. */
bool
pdb_store_refused_for_privilege(void)
{
    return restricts_by_privilege;
}

/* After pdb_row_security_restricts answered true: whether row security on a
 * topology graph's source, rather than on the store's own tables, was the
 * reason.  A reader that judges the store tables' policies itself
 * (cypher_visibility.c) cannot judge a source's, so it returns no result
 * and its caller reads through SQL. */
bool
pdb_store_restricted_by_source(void)
{
    return restricts_by_source;
}

/*
 * pdb_row_security_confines - Does row security confine the caller on a
 * graph table, other than through FORCE on the table's owner?  The
 * restricted session's row-security arm (pdb_session_restricted).
 *
 * Read from the catalog, not from check_enable_rls: a table with row
 * security on confines every role but a superuser, a BYPASSRLS role and
 * one with its owner's privileges, whatever FORCE says for the owner and
 * whatever the row_security setting says -- a tenant that turns
 * row_security off is still confined.  Cached for one (user, statement,
 * command id, local transaction): a procedure's COMMIT can repeat the
 * first three, and a policy or ownership change is DDL, which advances the
 * command id.
 */
bool
pdb_row_security_confines(void)
{
    static bool        cached = false;
    static bool        cached_answer = false;
    static Oid         cached_user = InvalidOid;
    static TimestampTz cached_stmt = 0;
    static CommandId   cached_cid = InvalidCommandId;
    static LocalTransactionId cached_lxid = InvalidLocalTransactionId;
    Oid         user;
    TimestampTz stmt;
    CommandId   cid;
    LocalTransactionId lxid;
    bool        confines = false;
    int         i;

    if (superuser())
        return false;
    user = GetUserId();
    stmt = GetCurrentStatementStartTimestamp();
    cid = GetCurrentCommandId(false);
    lxid = PDB_MY_LXID;
    if (cached && cached_user == user && cached_stmt == stmt &&
        cached_cid == cid && cached_lxid == lxid)
        return cached_answer;

    if (!has_bypassrls_privilege(user))
    {
        for (i = 0; i < PDB_STORE_SOURCE_REL_COUNT && !confines; i++)
        {
            Oid         relid = pdb_relid(pdb_store_source_rels[i]);
            HeapTuple   tup;

            if (!OidIsValid(relid))
                continue;
            tup = SearchSysCache1(RELOID, ObjectIdGetDatum(relid));
            if (!HeapTupleIsValid(tup))
                continue;
            if (((Form_pg_class) GETSTRUCT(tup))->relrowsecurity &&
                !has_privs_of_role(user, ((Form_pg_class) GETSTRUCT(tup))->relowner))
                confines = true;
            ReleaseSysCache(tup);
        }
    }
    cached_user = user;
    cached_stmt = stmt;
    cached_cid = cid;
    cached_lxid = lxid;
    cached_answer = confines;
    cached = true;
    return confines;
}

/*
 * The row-security record and its lock.
 *
 * pdb_enable_rls and pdb_enable_user_isolation write what they set up into
 * pdb_rls_record: their arguments, and the names of the policies and
 * triggers they left on the graph tables.  The extension marks that table
 * for pg_dump, so its rows travel in a logical dump while the policies,
 * the row-security switches and the triggers do not: pg_dump writes none
 * of them for an extension's own tables.  A restored database therefore
 * holds a record that its catalog does not meet.
 *
 * While the record names anything the catalog lacks -- a policy missing
 * from its table, row security off or not forced on a table a recorded
 * policy is on, a recorded trigger missing or disabled -- the graph is
 * locked: every read and write of the graph tables is refused to every
 * role but a superuser, through the access method's entry points and
 * through pdb_row_security_restricts, which every graph store reader
 * passes.  A superuser lifts it by applying the setup again
 * (pdb_rls_reapply), or by forgetting a record on purpose.
 *
 * The superuser exemption is judged on the outer user -- the role the
 * session runs as after SET ROLE, before any security-definer function
 * switched it -- so a function owned by a superuser and run for another
 * role is locked like its caller.
 */

/* The graph tables a record entry may name. */
static const char *const rls_record_tables[] = {
    "pdb_nodes", "pdb_edges_topology", "pdb_edge_payload",
    "pdb_node_embeddings", "pdb_node_graphs", "pdb_node_fulltext",
    "pdb_edge_scope"
};

/*
 * Is one record entry, "table/name", in force?  kind is 'p' for a policy
 * (the table must hold a policy of that name, with row security enabled
 * and forced) or 't' for a trigger (the table must hold an enabled trigger
 * of that name).  On a miss, *why is set to what is missing.  An entry
 * that names no graph table is never in force: a crafted record fails
 * closed.
 */
static bool
rls_record_entry_met(const char *entry, char kind, const char **why)
{
    const char *slash = strchr(entry, '/');
    const char *name;
    char        table[NAMEDATALEN];
    Oid         relid = InvalidOid;
    Relation    rel;
    bool        met = false;
    int         i;

    *why = "names no graph table";
    if (slash == NULL || slash == entry || slash - entry >= NAMEDATALEN)
        return false;
    memcpy(table, entry, slash - entry);
    table[slash - entry] = '\0';
    name = slash + 1;
    for (i = 0; i < (int) lengthof(rls_record_tables); i++)
        if (strcmp(table, rls_record_tables[i]) == 0)
            relid = pdb_relid(table);
    if (!OidIsValid(relid))
        return false;

    /*
     * Locked as a read locks it, so pending invalidations are processed and
     * the cache entry is current when it is read: a policy dropped and
     * committed elsewhere must count here as missing.
     */
    LockRelationOid(relid, AccessShareLock);
    rel = RelationIdGetRelation(relid);
    if (!RelationIsValid(rel))
        return false;
    if (kind == 'p')
    {
        if (!rel->rd_rel->relrowsecurity)
            *why = "row security is off on its table";
        else if (!rel->rd_rel->relforcerowsecurity)
            *why = "row security is not forced on its table";
        else
        {
            ListCell   *lc;

            *why = "the policy is missing";
            if (rel->rd_rsdesc != NULL)
                foreach(lc, rel->rd_rsdesc->policies)
                {
                    RowSecurityPolicy *p = (RowSecurityPolicy *) lfirst(lc);

                    if (strcmp(p->policy_name, name) == 0)
                    {
                        met = true;
                        break;
                    }
                }
        }
    }
    else
    {
        *why = "the trigger is missing, disabled, or fires on replicas only";
        if (rel->trigdesc != NULL)
            for (i = 0; i < rel->trigdesc->numtriggers; i++)
            {
                Trigger    *t = &rel->trigdesc->triggers[i];

                /* fires in an ordinary session: on origin, or always */
                if (strcmp(t->tgname, name) == 0 &&
                    (t->tgenabled == TRIGGER_FIRES_ON_ORIGIN ||
                     t->tgenabled == TRIGGER_FIRES_ALWAYS))
                {
                    met = true;
                    break;
                }
            }
    }
    RelationClose(rel);
    return met;
}

/*
 * Check the record against the catalog.  Returns the number of entries not
 * in force; with out == NULL it stops at the first.  With out, each miss is
 * added to it as a row (kind, "table/name", why).  The record is read under the
 * latest snapshot, so a record another session committed counts at this
 * session's next statement; inside a parallel operation, where no new
 * snapshot may be taken, under the active one.
 */
static int
rls_record_check(Tuplestorestate *out, TupleDesc outdesc)
{
    Oid             relid = pdb_relid("pdb_rls_record");
    Relation        rel;
    TupleTableSlot *slot;
    TableScanDesc   scan;
    Snapshot        snap;
    AttrNumber      att_pol,
                    att_trg;
    int             unmet = 0;

    if (!OidIsValid(relid))
        return 0;
    rel = table_open(relid, AccessShareLock);
    att_pol = attnameAttNum(rel, "policies", false);
    att_trg = attnameAttNum(rel, "triggers", false);
    if (att_pol == InvalidAttrNumber || att_trg == InvalidAttrNumber)
        elog(ERROR, "pdb_rls_record lacks its policies or triggers column");
    snap = RegisterSnapshot(IsInParallelMode() && ActiveSnapshotSet()
                            ? GetActiveSnapshot() : GetLatestSnapshot());
    slot = table_slot_create(rel, NULL);
    scan = table_beginscan(rel, snap, 0, NULL);
    while ((out != NULL || unmet == 0) &&
           table_scan_getnextslot(scan, ForwardScanDirection, slot))
    {
        int         pass;

        CHECK_FOR_INTERRUPTS();
        for (pass = 0; pass < 2; pass++)
        {
            bool        isnull;
            Datum       d = slot_getattr(slot, pass == 0 ? att_pol : att_trg, &isnull);
            Datum      *elems;
            bool       *enulls;
            int         n,
                        i;

            if (isnull)
                continue;
            deconstruct_array(DatumGetArrayTypeP(d), TEXTOID, -1, false,
                              TYPALIGN_INT, &elems, &enulls, &n);
            for (i = 0; i < n && (out != NULL || unmet == 0); i++)
            {
                const char *why;
                char       *entry;

                CHECK_FOR_INTERRUPTS();
                if (enulls[i])
                    continue;
                entry = TextDatumGetCString(elems[i]);
                if (!rls_record_entry_met(entry, pass == 0 ? 'p' : 't', &why))
                {
                    unmet++;
                    if (out != NULL)
                    {
                        Datum   v[3];
                        bool    vnull[3] = {false, false, false};

                        v[0] = CStringGetTextDatum(pass == 0 ? "policy" : "trigger");
                        v[1] = CStringGetTextDatum(entry);
                        v[2] = CStringGetTextDatum(why);
                        tuplestore_putvalues(out, outdesc, v, vnull);
                    }
                }
                pfree(entry);
            }
        }
    }
    table_endscan(scan);
    ExecDropSingleTupleTableSlot(slot);
    UnregisterSnapshot(snap);
    table_close(rel, AccessShareLock);
    return unmet;
}

/*
 * pdb_rls_record_unmet_any - Does the record name anything the catalog
 * lacks, whoever asks?  Cached for one (statement, command id, local
 * transaction): a session that was connected when a restore wrote the
 * record sees it at its next statement, and a policy change is DDL, which
 * advances the command id.
 */
bool
pdb_rls_record_unmet_any(void)
{
    static bool        cached = false;
    static bool        cached_answer = false;
    static TimestampTz cached_stmt = 0;
    static CommandId   cached_cid = InvalidCommandId;
    static LocalTransactionId cached_lxid = InvalidLocalTransactionId;
    TimestampTz stmt;
    CommandId   cid;
    LocalTransactionId lxid;

    if (!IsTransactionState())
        return false;
    stmt = GetCurrentStatementStartTimestamp();
    cid = GetCurrentCommandId(false);
    lxid = PDB_MY_LXID;
    if (cached && cached_stmt == stmt && cached_cid == cid && cached_lxid == lxid)
        return cached_answer;
    cached = false;
    cached_answer = rls_record_check(NULL, NULL) > 0;
    cached_stmt = stmt;
    cached_cid = cid;
    cached_lxid = lxid;
    cached = true;
    return cached_answer;
}

/*
 * pdb_rls_lock_holds - Is the graph locked for the caller?  False for a
 * superuser (judged on the outer user, see above), and when the record is
 * met.
 */
bool
pdb_rls_lock_holds(void)
{
    if (!IsTransactionState() || superuser_arg(GetOuterUserId()))
        return false;
    return pdb_rls_record_unmet_any();
}

/*
 * pdb_rls_lock_refuse - Raise when the graph is locked for the caller.
 * Every entry point of the graph access method that reads or writes a
 * table's rows calls it with the table and what it was asked to do
 * (scripts/check-am-rls-lock.sh holds the list to the method table).
 */
void
pdb_rls_lock_refuse(Relation rel, const char *what)
{
    if (!pdb_rls_lock_holds())
        return;
    ereport(ERROR,
            (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
             errmsg("row security recorded for this database is not in force: cannot %s \"%s\"",
                    what, RelationGetRelationName(rel)),
             errdetail("The row security set up on the graph tables was recorded, and this "
                       "database lacks part of it, as after a logical restore.  Until it is "
                       "in force again every role but a superuser is refused the graph."),
             errhint("A superuser runs SELECT plexaridb.pdb_rls_reapply(), and recreates "
                     "any policy of their own on the graph tables.")));
}

PG_FUNCTION_INFO_V1(pdb_rls_record_unmet);

/* SQL: the record's entries the catalog does not meet, one row each:
 * kind ('policy' or 'trigger'), the entry, and what is missing. */
Datum
pdb_rls_record_unmet(PG_FUNCTION_ARGS)
{
    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;

    InitMaterializedSRF(fcinfo, 0);
    (void) rls_record_check(rsinfo->setResult, rsinfo->setDesc);
    return (Datum) 0;
}

/*
 * pdb_identity_switched - Does the session run under an identity it
 * switched to?  A SET ROLE in effect (SET LOCAL ROLE included), or a
 * session user other than the one that logged in (SET SESSION
 * AUTHORIZATION).  Such a session is restricted (pdb_session_restricted):
 * it must not reach the statements that switch back -- set_config('role',
 * ...), set_config('session_authorization', ...) -- and with them every
 * privilege of the login.
 */
bool
pdb_identity_switched(void)
{
    return OidIsValid(GetCurrentRoleId()) ||
        GetSessionUserId() != GetAuthenticatedUserId();
}

/*
 * pdb_use_junction_fastpath - Returns true when a reader can skip graph
 * membership and policy filtering entirely: it may read pdb_nodes and
 * pdb_edges with no JOIN onto pdb_node_graphs/pdb_edge_scope, and the
 * store's readers may answer from the store.  Both must hold:
 *
 *   1. the catalog: the current graph is the default one, it is the only
 *      graph, and no row has left it, so every row belongs to it (cached);
 *   2. no row security restricts the caller on a graph table (cached per
 *      user, statement and command id).
 *
 * When they hold, the junction join is a no-op that still costs time on
 * iterative algorithms (pagerank, etc).  Caller must already be inside an
 * SPI connection.
 */
bool pdb_use_junction_fastpath(void);
/* One graph in the catalog, the default one, and the session on it: a
 * row's membership is then nothing a reader need test.  The caller answers
 * for row security itself. */
bool
pdb_single_default_graph(void)
{
    return junction_fastpath_catalog();
}

bool
pdb_use_junction_fastpath(void)
{
    return junction_fastpath_catalog() && !pdb_row_security_restricts();
}

/*
 * pdb_scope_elidable - may a graph reader leave its scope out entirely?
 * The junction fast path's proof (every row is visible), and no graph
 * projection's restriction set: the restriction is emitted by the scope
 * functions, so a reader that skips them would read past it.  Readers ask
 * this; pdb_use_junction_fastpath() stays the writers' and the plan
 * caches' test, where the restriction never applies.
 */
bool
pdb_scope_elidable(void)
{
    return !pdb_gds_projection_in_force && pdb_use_junction_fastpath();
}

/* ============================================================================
 * A graph projection's restriction (plexaridb.h).
 *
 * pdb_gds_run brackets one algorithm on a projection that is not the whole
 * graph with _pdb_gds_projection_enter(nodes, edges) and
 * _pdb_gds_projection_leave().  The projection's tables are held as
 * relation oids and their names are rendered from the catalog at each
 * emission, so no name written in a projection's config or catalog row is
 * ever spliced into SQL.  The restriction admits rows by id, so what an
 * algorithm sees is exactly the rows the projection captured that the
 * caller's snapshot, graph membership and policies still show.
 *
 * Nesting is allowed only with the same tables, a different restriction
 * while one is set is refused, and each level records the subtransaction
 * that entered it: an aborted subtransaction drops the levels it entered,
 * and the end of the transaction drops them all.  Each emission counts as
 * one consumption; leave returns the count since its enter, so the caller
 * can refuse an answer no scoped read produced.
 * ============================================================================ */

#define GDS_PROJ_MAX_DEPTH 8

bool        pdb_gds_projection_in_force = false;
static Oid  gds_proj_nodes = InvalidOid;
static Oid  gds_proj_edges = InvalidOid;
static int  gds_proj_depth = 0;
static int64 gds_proj_consumed = 0;
static SubTransactionId gds_proj_subid[GDS_PROJ_MAX_DEPTH];
static int64 gds_proj_consumed_at[GDS_PROJ_MAX_DEPTH];
static bool gds_proj_callbacks = false;

static void
gds_projection_settle(void)
{
    pdb_gds_projection_in_force = (gds_proj_depth > 0);
    if (gds_proj_depth == 0)
    {
        gds_proj_nodes = InvalidOid;
        gds_proj_edges = InvalidOid;
    }
}

static void
gds_projection_xact_callback(XactEvent event, void *arg)
{
    switch (event)
    {
        case XACT_EVENT_ABORT:
        case XACT_EVENT_PARALLEL_ABORT:
        case XACT_EVENT_COMMIT:
        case XACT_EVENT_PARALLEL_COMMIT:
        case XACT_EVENT_PREPARE:
            gds_proj_depth = 0;
            gds_projection_settle();
            break;
        default:
            break;
    }
}

static void
gds_projection_subxact_callback(SubXactEvent event, SubTransactionId mySubid,
                                SubTransactionId parentSubid, void *arg)
{
    int         i;

    if (event == SUBXACT_EVENT_ABORT_SUB)
    {
        while (gds_proj_depth > 0 &&
               gds_proj_subid[gds_proj_depth - 1] == mySubid)
            gds_proj_depth--;
        gds_projection_settle();
    }
    else if (event == SUBXACT_EVENT_COMMIT_SUB)
    {
        for (i = 0; i < gds_proj_depth; i++)
            if (gds_proj_subid[i] == mySubid)
                gds_proj_subid[i] = parentSubid;
    }
}

/* The qualified, quoted name of a projection table, from the catalog. */
static char *
gds_projection_relname(Oid relid)
{
    char       *rel = get_rel_name(relid);
    char       *nsp;

    if (rel == NULL)
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_TABLE),
                 errmsg("the graph projection's table %u no longer exists",
                        relid)));
    nsp = get_namespace_name(get_rel_namespace(relid));
    return quote_qualified_identifier(nsp, rel);
}

/* "alias.node_id IN (SELECT node_id FROM <nodes>)", or the edge form. */
static void
gds_projection_condition(StringInfo buf, const char *alias, PdbScopeKind kind)
{
    if (kind == PDB_SCOPE_NODE)
        appendStringInfo(buf, "%s.node_id IN (SELECT node_id FROM %s)",
                         alias, gds_projection_relname(gds_proj_nodes));
    else
        appendStringInfo(buf, "%s.edge_id IN (SELECT edge_id FROM %s)",
                         alias, gds_projection_relname(gds_proj_edges));
    gds_proj_consumed++;
}

/*
 * A restriction narrows every scoped read, and a narrowed read is not
 * always a smaller answer: a scope clause inside NOT EXISTS or an anti-join
 * admits more rows when it admits fewer.  So enter takes only a projection's
 * own tables -- pdb_proj_<name>_nodes and pdb_proj_<name>_edges of one
 * name, in the extension's schema -- that the caller owns or holds the
 * owner's privileges for, and may read.
 */
static void
gds_projection_require_table(Oid relid, const char *suffix, char **stem)
{
    HeapTuple   tup;
    Form_pg_class cls;
    const char *name;
    size_t      len;
    size_t      slen = strlen(suffix);
    Oid         owner;
    bool        ok;

    tup = SearchSysCache1(RELOID, ObjectIdGetDatum(relid));
    if (!HeapTupleIsValid(tup))
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_TABLE),
                 errmsg("relation %u does not exist", relid)));
    cls = (Form_pg_class) GETSTRUCT(tup);
    name = NameStr(cls->relname);
    len = strlen(name);
    owner = cls->relowner;
    ok = cls->relkind == RELKIND_RELATION &&
         cls->relnamespace == get_namespace_oid("plexaridb", false) &&
         len > strlen("pdb_proj_") + slen &&
         strncmp(name, "pdb_proj_", strlen("pdb_proj_")) == 0 &&
         strcmp(name + len - slen, suffix) == 0;
    if (ok)
        *stem = pnstrdup(name + strlen("pdb_proj_"),
                         len - strlen("pdb_proj_") - slen);
    ReleaseSysCache(tup);
    if (!ok)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("relation %s is not a graph projection's %s table",
                        gds_projection_relname(relid), suffix + 1)));
    if (!superuser() && !has_privs_of_role(GetUserId(), owner))
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("must own graph projection table %s",
                        gds_projection_relname(relid))));
}

static void
gds_projection_require_select(Oid relid)
{
    if (pg_class_aclcheck(relid, GetUserId(), ACL_SELECT) != ACLCHECK_OK)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("permission denied for graph projection table %s",
                        gds_projection_relname(relid))));
}

PG_FUNCTION_INFO_V1(pdb_gds_projection_enter);
Datum
pdb_gds_projection_enter(PG_FUNCTION_ARGS)
{
    Oid         nodes = PG_GETARG_OID(0);
    Oid         edges = PG_GETARG_OID(1);
    char       *node_stem;
    char       *edge_stem;

    gds_projection_require_table(nodes, "_nodes", &node_stem);
    gds_projection_require_table(edges, "_edges", &edge_stem);
    if (strcmp(node_stem, edge_stem) != 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("the node and edge tables belong to different graph projections")));
    gds_projection_require_select(nodes);
    gds_projection_require_select(edges);
    if (gds_proj_depth > 0 &&
        (nodes != gds_proj_nodes || edges != gds_proj_edges))
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("a different graph projection's restriction is already set")));
    if (gds_proj_depth >= GDS_PROJ_MAX_DEPTH)
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("graph projection restrictions nested too deeply")));
    if (!gds_proj_callbacks)
    {
        RegisterXactCallback(gds_projection_xact_callback, NULL);
        RegisterSubXactCallback(gds_projection_subxact_callback, NULL);
        gds_proj_callbacks = true;
    }
    gds_proj_nodes = nodes;
    gds_proj_edges = edges;
    gds_proj_subid[gds_proj_depth] = GetCurrentSubTransactionId();
    gds_proj_consumed_at[gds_proj_depth] = gds_proj_consumed;
    gds_proj_depth++;
    gds_projection_settle();
    PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(pdb_gds_projection_leave);
Datum
pdb_gds_projection_leave(PG_FUNCTION_ARGS)
{
    int64       used;

    if (gds_proj_depth == 0)
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("no graph projection restriction is set")));
    gds_proj_depth--;
    used = gds_proj_consumed - gds_proj_consumed_at[gds_proj_depth];
    gds_projection_settle();
    PG_RETURN_INT64(used);
}

/*
 * pdb_scope_nodes_hidden - May a node be hidden from the current user?
 * True when row security applies to the user on pdb_nodes (check_enable_rls:
 * false for a superuser, a role with BYPASSRLS and the table's owner unless
 * FORCE is set) or when a topology graph's source policy restricts the
 * statement (pdb_topology_restricts), which hides the node from pdb_nodes
 * through the access method.  A missing SELECT on pdb_nodes is not asked:
 * with no row security such a caller sees every node it can see today.
 * Cached for one (user, statement, command id, local transaction), as
 * pdb_row_security_restricts is.
 */
static bool
pdb_scope_nodes_hidden(void)
{
    static bool        cached = false;
    static bool        cached_answer = false;
    static Oid         cached_user = InvalidOid;
    static TimestampTz cached_stmt = 0;
    static CommandId   cached_cid = InvalidCommandId;
    static LocalTransactionId cached_lxid = InvalidLocalTransactionId;
    Oid         user;
    TimestampTz stmt;
    CommandId   cid;
    LocalTransactionId lxid;
    Oid         relid;
    bool        hidden;

    if (pdb_topology_restricts())
        return true;
    user = GetUserId();
    stmt = GetCurrentStatementStartTimestamp();
    cid = GetCurrentCommandId(false);
    lxid = PDB_MY_LXID;
    if (cached && cached_user == user && cached_stmt == stmt &&
        cached_cid == cid && cached_lxid == lxid)
        return cached_answer;
    relid = pdb_relid("pdb_nodes");
    hidden = OidIsValid(relid) &&
        check_enable_rls(relid, InvalidOid, true) == RLS_ENABLED;
    cached_user = user;
    cached_stmt = stmt;
    cached_cid = cid;
    cached_lxid = lxid;
    cached_answer = hidden;
    cached = true;
    return hidden;
}

/*
 * _pdb_scope_nodes_hidden() - the guard of the relationship-ends probe
 * below, asked by the probe's own statement at execution.  It answers a
 * yes or no about the caller only.
 */
PG_FUNCTION_INFO_V1(pdb_scope_nodes_hidden_sql);
Datum
pdb_scope_nodes_hidden_sql(PG_FUNCTION_ARGS)
{
    PG_RETURN_BOOL(pdb_scope_nodes_hidden());
}

/*
 * The ends rule a relationship policy may carry: a qual that is, node for
 * node,
 *
 *   EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = rel.from_node)
 *   AND EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = rel.to_node)
 *
 * with pdb_nodes the extension's own table, the comparison bigint's own
 * equality, and rel the relation the policy is on (range-table index 1 of
 * the query the qual is for, one level out of each sub-select).  The two
 * sub-selects name the two ends, one each, in either order.  Any other
 * shape answers false, so the caller keeps its own check.
 */
#define SCOPE_INT8_EQ_OPERATOR 410  /* =(bigint, bigint), pg_operator.dat */

/* Which end the sub-select compares node_id with: its attribute number, or 0. */
static AttrNumber
scope_ends_rule_exists(Node *n, Oid nodes_relid, AttrNumber node_id,
                       AttrNumber from_node, AttrNumber to_node)
{
    SubLink    *sl;
    Query      *q;
    RangeTblEntry *rte;
    RangeTblRef *ref;
    TargetEntry *te;
    OpExpr     *op;
    Var        *inner;
    Var        *outer;

    if (n == NULL || !IsA(n, SubLink))
        return 0;
    sl = (SubLink *) n;
    if (sl->subLinkType != EXISTS_SUBLINK || sl->testexpr != NULL ||
        sl->subselect == NULL || !IsA(sl->subselect, Query))
        return 0;
    q = (Query *) sl->subselect;
    if (q->commandType != CMD_SELECT || q->utilityStmt != NULL ||
        q->hasAggs || q->hasWindowFuncs || q->hasTargetSRFs ||
        q->hasSubLinks || q->hasRecursive || q->hasModifyingCTE ||
        q->hasForUpdate || q->hasRowSecurity ||
        q->cteList != NIL || q->groupClause != NIL || q->groupingSets != NIL ||
        q->havingQual != NULL || q->windowClause != NIL ||
        q->distinctClause != NIL || q->sortClause != NIL ||
        q->limitOffset != NULL || q->limitCount != NULL ||
        q->rowMarks != NIL || q->setOperations != NULL)
        return 0;
    if (list_length(q->rtable) != 1 || list_length(q->targetList) != 1)
        return 0;
    rte = linitial_node(RangeTblEntry, q->rtable);
    if (rte->rtekind != RTE_RELATION || rte->relid != nodes_relid ||
        rte->tablesample != NULL)
        return 0;
    te = linitial_node(TargetEntry, q->targetList);
    if (te->resjunk || te->expr == NULL || !IsA(te->expr, Const))
        return 0;
    if (q->jointree == NULL || list_length(q->jointree->fromlist) != 1)
        return 0;
    ref = (RangeTblRef *) linitial(q->jointree->fromlist);
    if (!IsA(ref, RangeTblRef) || ref->rtindex != 1)
        return 0;
    if (q->jointree->quals == NULL || !IsA(q->jointree->quals, OpExpr))
        return 0;
    op = (OpExpr *) q->jointree->quals;
    if (op->opno != SCOPE_INT8_EQ_OPERATOR || list_length(op->args) != 2)
        return 0;
    inner = (Var *) linitial(op->args);
    outer = (Var *) lsecond(op->args);
    if (!IsA(inner, Var) || !IsA(outer, Var))
        return 0;
    if (inner->varno != 1 || inner->varlevelsup != 0 ||
        inner->varattno != node_id || inner->vartype != INT8OID)
        return 0;
    if (outer->varno != 1 || outer->varlevelsup != 1 || outer->vartype != INT8OID)
        return 0;
    if (outer->varattno != from_node && outer->varattno != to_node)
        return 0;
    return outer->varattno;
}

static bool
scope_ends_rule(Node *qual, Oid nodes_relid, AttrNumber node_id,
                AttrNumber from_node, AttrNumber to_node)
{
    BoolExpr   *b;
    AttrNumber  a;
    AttrNumber  c;

    if (qual == NULL || !IsA(qual, BoolExpr))
        return false;
    b = (BoolExpr *) qual;
    if (b->boolop != AND_EXPR || list_length(b->args) != 2)
        return false;
    a = scope_ends_rule_exists(linitial(b->args), nodes_relid, node_id,
                               from_node, to_node);
    c = scope_ends_rule_exists(lsecond(b->args), nodes_relid, node_id,
                               from_node, to_node);
    return a != 0 && c != 0 && a != c;
}

/* Whether a view of the extension's runs its tables' policies as its caller. */
static bool
scope_view_is_invoker(const char *name)
{
    Oid         relid = pdb_relid(name);
    Relation    rel;
    bool        invoker;

    if (!OidIsValid(relid))
        return false;
    rel = table_open(relid, AccessShareLock);
    invoker = rel->rd_rel->relkind == RELKIND_VIEW &&
        RelationHasSecurityInvoker(rel);
    table_close(rel, AccessShareLock);
    return invoker;
}

/*
 * scope_ends_enforced - whether the relationship table's own policies admit
 * a relationship for the current user only when both its ends are nodes
 * the user can see, so the per-end probe would repeat them.
 *
 * Asked of PostgreSQL itself: a one-relation SELECT on pdb_edges_topology
 * is handed to get_row_security_policies, which answers with the quals the
 * planner would add for this user -- the policies' roles, command,
 * permissive or restrictive kind, the policy hooks and whether row
 * security applies at all.  Every qual in that list is ANDed into the
 * read (a restrictive policy's own, or the permissive policies' OR as
 * one), so one that is the ends rule (scope_ends_rule) is enough.  The relationship views must run as their caller, or a read
 * through them would carry their owner's policies, not the user's.
 *
 * The answer holds for a plan made for this user with these policies.  A
 * plan carries the policies of the role it was planned for, as they
 * applied when it was planned: a policy change takes a lock that waits for
 * every reader and invalidates the plans reading the table, but a change
 * of the role's membership or attributes (GRANT, BYPASSRLS) invalidates
 * nothing.  So the text records the role and this answer as they were when
 * it was written, and the guard skips only when the role is the current
 * user and both answers say enforced (pdb_scope_ends_unenforced_sql): a
 * cursor or kept text run by another role, or planned before the policy
 * applied to its role, keeps the probe.  Nothing is kept between calls;
 * what the call builds lives in a context of its own.
 */
static bool
scope_ends_enforced(void)
{
    Oid         topo = pdb_relid("pdb_edges_topology");
    Oid         nodes = pdb_relid("pdb_nodes");
    AttrNumber  node_id;
    AttrNumber  from_node;
    AttrNumber  to_node;
    Relation    rel;
    Query      *q;
    RangeTblEntry *rte;
    List       *quals = NIL;
    List       *checks = NIL;
    bool        has_rls = false;
    bool        has_sublinks = false;
    bool        enforced = false;
    ListCell   *lc;
    MemoryContext cxt;
    MemoryContext old;

    if (!OidIsValid(topo) || !OidIsValid(nodes))
        return false;
    if (pdb_topology_restricts())
        return false;
    /* With row_security off a restricted read fails on its own; asking
     * get_row_security_policies would raise instead of answering. */
    if (!row_security)
        return false;
    if (!scope_view_is_invoker("pdb_edges") ||
        !scope_view_is_invoker("pdb_edges_undirected"))
        return false;
    node_id = get_attnum(nodes, "node_id");
    from_node = get_attnum(topo, "from_node");
    to_node = get_attnum(topo, "to_node");
    if (node_id == InvalidAttrNumber || from_node == InvalidAttrNumber ||
        to_node == InvalidAttrNumber)
        return false;

    rel = table_open(topo, AccessShareLock);
    if (rel->rd_rel->relkind != RELKIND_RELATION)
    {
        /* A partitioned table's children are not what was looked at. */
        table_close(rel, AccessShareLock);
        return false;
    }
    cxt = AllocSetContextCreate(CurrentMemoryContext, "relationship ends policy",
                                ALLOCSET_SMALL_SIZES);
    old = MemoryContextSwitchTo(cxt);
    q = makeNode(Query);
    q->commandType = CMD_SELECT;
    rte = makeNode(RangeTblEntry);
    rte->rtekind = RTE_RELATION;
    rte->relid = topo;
    rte->relkind = rel->rd_rel->relkind;
    rte->rellockmode = AccessShareLock;
    rte->inh = true;
#if PG_VERSION_NUM >= 160000
    {
        RTEPermissionInfo *perm = addRTEPermissionInfo(&q->rteperminfos, rte);

        perm->requiredPerms = ACL_SELECT;
    }
#else
    rte->requiredPerms = ACL_SELECT;
#endif
    q->rtable = list_make1(rte);
    get_row_security_policies(q, rte, 1, &quals, &checks, &has_rls,
                              &has_sublinks);
    if (has_rls)
    {
        foreach(lc, quals)
        {
            if (scope_ends_rule((Node *) lfirst(lc), nodes, node_id,
                                from_node, to_node))
            {
                enforced = true;
                break;
            }
        }
    }
    MemoryContextSwitchTo(old);
    MemoryContextDelete(cxt);
    table_close(rel, AccessShareLock);
    return enforced;
}

/*
 * _pdb_scope_ends_unenforced(planned_for, enforced_then) - the guard of the
 * relationship-ends probe: true when a node may be hidden from the current
 * user (pdb_scope_nodes_hidden) and the probe is needed, false when no
 * node is hidden, or when the text was written for the current user, the
 * relationship table's policies applied the ends rule to that user when it
 * was written (enforced_then) and still do (scope_ends_enforced).  A NULL,
 * another role or a false enforced_then keeps the probe.
 */
PG_FUNCTION_INFO_V1(pdb_scope_ends_unenforced_sql);
Datum
pdb_scope_ends_unenforced_sql(PG_FUNCTION_ARGS)
{
    if (!pdb_scope_nodes_hidden())
        PG_RETURN_BOOL(false);
    if (PG_ARGISNULL(0) || PG_GETARG_OID(0) != GetUserId() ||
        PG_ARGISNULL(1) || !PG_GETARG_BOOL(1))
        PG_RETURN_BOOL(true);
    PG_RETURN_BOOL(!scope_ends_enforced());
}

/*
 * _pdb_scope_end_visible(node_id) - whether the caller sees the node with
 * this id: the relationship-ends probe the scope helpers write for each end
 * (scope_edge_ends_condition, below).
 *
 * The node is read from pdb_nodes through SPI, under the caller's
 * privileges and row-security policies, with the active snapshot (a
 * read-only execution, as a STABLE function runs).  The plan is kept for
 * the backend; PostgreSQL's plan cache plans it again when a policy on
 * pdb_nodes changes, another role runs it, or row_security differs.
 *
 * One statement asks about the same nodes many times: a relationship read
 * asks about both ends of every relationship, and a node is an end of each
 * of its relationships.  So each call site keeps the answers it has had,
 * for as long as nothing they depend on can have changed: the same role
 * and session role (a topology source's policy reads both), the same
 * row_security, the same top-level statement, command and transaction, and
 * a snapshot that sees the same transactions (its xmin, xmax and
 * completion count).  A call that finds any of these changed -- the next
 * FETCH of a cursor, the next statement of a PL/pgSQL function holding the
 * call site, another role -- forgets every answer first.  What a policy
 * reads beyond these (a setting changed by set_config inside one
 * statement) is what a STABLE function may already assume fixed within
 * the statement.
 *
 * The table is direct-mapped: a slot holds one id and its answer, a later
 * id with the same slot replaces it, and an id is asked of pdb_nodes again
 * only when its slot no longer holds it.  A slot counts only when it
 * carries the table's current generation, so forgetting is one increment.
 * The table starts small, so a statement that asks about a few nodes pays
 * for a few slots, and doubles while most of what it is asked misses, up
 * to what work_mem holds; its memory is then bounded by the setting that
 * bounds a sort's or a hash's.
 */
#define SCOPE_END_SLOTS_MIN 1024

typedef struct ScopeEndSlot
{
    int64       id;
    uint32      gen;            /* the table's generation it was set in */
    bool        visible;
} ScopeEndSlot;

typedef struct ScopeEndKey
{
    Oid         user;
    Oid         outer_user;
    bool        row_security;
    TimestampTz stmt;
    CommandId   cid;
    LocalTransactionId lxid;
    TransactionId xmin;
    TransactionId xmax;
    uint64      completions;
} ScopeEndKey;

typedef struct ScopeEndMemo
{
    ScopeEndKey key;            /* what the answers were had under */
    uint32      gen;            /* slots of another generation are empty */
    uint32      nslots;         /* a power of two */
    uint32      misses;         /* asked of pdb_nodes since the last doubling */
    ScopeEndSlot *slots;
} ScopeEndMemo;

static SPIPlanPtr scope_end_plan = NULL;

static inline uint32
scope_end_slot(int64 id, uint32 nslots)
{
    uint64      h = (uint64) id * UINT64CONST(0x9E3779B97F4A7C15);

    return (uint32) (h >> 32) & (nslots - 1);
}

static void
scope_end_key_now(ScopeEndKey *k)
{
    Snapshot    snap = ActiveSnapshotSet() ? GetActiveSnapshot() : NULL;

    memset(k, 0, sizeof(*k));
    k->user = GetUserId();
    k->outer_user = GetOuterUserId();
    k->row_security = row_security;
    k->stmt = GetCurrentStatementStartTimestamp();
    k->cid = GetCurrentCommandId(false);
    k->lxid = PDB_MY_LXID;
    if (snap != NULL)
    {
        k->xmin = snap->xmin;
        k->xmax = snap->xmax;
        k->completions = snap->snapXactCompletionCount;
    }
}

/* Ask pdb_nodes whether the caller sees the node. */
static bool
scope_end_probe(int64 id)
{
    Datum       arg = Int64GetDatum(id);
    bool        visible;
    int         rc;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "relationship-ends probe: SPI_connect failed");
    if (scope_end_plan == NULL)
    {
        Oid         argtype = INT8OID;
        SPIPlanPtr  plan;

        plan = SPI_prepare("SELECT 1 FROM plexaridb.pdb_nodes n "
                           "WHERE n.node_id OPERATOR(pg_catalog.=) $1",
                           1, &argtype);
        if (plan == NULL)
            elog(ERROR, "relationship-ends probe: SPI_prepare failed: %s",
                 SPI_result_code_string(SPI_result));
        if (SPI_keepplan(plan) != 0)
            elog(ERROR, "relationship-ends probe: SPI_keepplan failed");
        scope_end_plan = plan;
    }
    rc = SPI_execute_plan(scope_end_plan, &arg, NULL, true, 1);
    if (rc != SPI_OK_SELECT)
        elog(ERROR, "relationship-ends probe: SPI status %d", rc);
    visible = SPI_processed > 0;
    SPI_finish();
    return visible;
}

/* Double the table, carrying the answers of its current generation. */
static void
scope_end_grow(ScopeEndMemo *m, MemoryContext cxt)
{
    uint32      n = m->nslots * 2;
    ScopeEndSlot *slots = MemoryContextAllocExtended(cxt, (Size) n * sizeof(ScopeEndSlot),
                                                     MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    uint32      i;

    for (i = 0; i < m->nslots; i++)
        if (m->slots[i].gen == m->gen)
            slots[scope_end_slot(m->slots[i].id, n)] = m->slots[i];
    pfree(m->slots);
    m->slots = slots;
    m->nslots = n;
    m->misses = 0;
}

PG_FUNCTION_INFO_V1(pdb_scope_end_visible_sql);
Datum
pdb_scope_end_visible_sql(PG_FUNCTION_ARGS)
{
    MemoryContext cxt = fcinfo->flinfo->fn_mcxt;
    ScopeEndMemo *m = (ScopeEndMemo *) fcinfo->flinfo->fn_extra;
    ScopeEndKey key;
    int64       id;
    ScopeEndSlot *slot;
    bool        visible;
    Size        cap;

    /* No node has a NULL id. */
    if (PG_ARGISNULL(0))
        PG_RETURN_BOOL(false);
    id = PG_GETARG_INT64(0);
    scope_end_key_now(&key);

    if (m == NULL)
    {
        m = MemoryContextAllocZero(cxt, sizeof(ScopeEndMemo));
        m->nslots = SCOPE_END_SLOTS_MIN;
        m->slots = MemoryContextAllocExtended(cxt, (Size) m->nslots * sizeof(ScopeEndSlot),
                                              MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        m->gen = 1;             /* a zeroed slot belongs to no generation */
        m->key = key;
        fcinfo->flinfo->fn_extra = m;
    }
    else if (memcmp(&m->key, &key, sizeof(key)) != 0)
    {
        m->key = key;
        m->misses = 0;
        if (++m->gen == 0)
        {
            /* The generation wrapped: zeroed slots would count again. */
            memset(m->slots, 0, (Size) m->nslots * sizeof(ScopeEndSlot));
            m->gen = 1;
        }
    }

    slot = &m->slots[scope_end_slot(id, m->nslots)];
    if (slot->gen == m->gen && slot->id == id)
        PG_RETURN_BOOL(slot->visible);

    visible = scope_end_probe(id);
    /* The probe ran SQL, which may have run this same call site's
     * expression again (a policy reading a relationship) and changed its
     * table: take the slot afresh, and keep the answer only if the table
     * still holds this call's key. */
    m = (ScopeEndMemo *) fcinfo->flinfo->fn_extra;
    if (memcmp(&m->key, &key, sizeof(key)) == 0)
    {
        slot = &m->slots[scope_end_slot(id, m->nslots)];
        slot->id = id;
        slot->gen = m->gen;
        slot->visible = visible;
        cap = (Size) work_mem * 1024 / sizeof(ScopeEndSlot);
        if (++m->misses > m->nslots / 2 && (Size) m->nslots * 2 <= cap)
            scope_end_grow(m, cxt);
    }
    PG_RETURN_BOOL(visible);
}

/*
 * A relationship is admitted only when both its ends are nodes the
 * invoker can see -- the graph store's rule, and the endpoint policy
 * pdb_enable_rls installs.  Without it a reader of the relationship table
 * under a policy on pdb_nodes alone sees relationships whose end is a
 * hidden node, and names or counts that node.
 *
 * The condition is guarded at execution, not when the text is built: the
 * guard is an uncorrelated sub-select, run once per execution as whoever
 * executes, so a kept plan built by an owner and run after SET ROLE by a
 * restricted role applies the probe, and a caller no row security
 * restricts stops at the OR's first arm and never asks about an end.  The
 * text names the role it was written for, the role its plan is made for,
 * and whether the relationship table's own policies applied the ends rule
 * to that role then: when that role is the one executing and the policies
 * applied the rule then and still do (_pdb_scope_ends_unenforced), the
 * guard is false too and the probe would only repeat the policy.
 *
 * Each end is asked through _pdb_scope_end_visible, a C function (never
 * inlined) that reads pdb_nodes under the invoker's privileges and
 * policies.  It is not a correlated EXISTS written into the text, for two
 * reasons.  PostgreSQL never runs a plan node that references a correlated
 * sub-plan in a parallel worker, so an EXISTS would take the parallel scan
 * away from every scoped relationship read, the guard false or not; a
 * function call is parallel safe.  And the executor checks the privileges
 * on every relation a plan names when it starts, the OR's second arm
 * included, so an EXISTS would refuse a role granted the relationships but
 * not pdb_nodes even when the guard is false; the function opens
 * pdb_nodes only when it is called.  The price is a function call per end
 * for a caller the guard restricts, which reads pdb_nodes once per node and
 * call site in a statement (it keeps its answers), spread over the workers
 * when the scan is parallel.  Names are schema-qualified,
 * so no search_path reaches them.  The alias is a relationship relation
 * with from_node and to_node; the condition is rendered here and nowhere
 * else (scripts/check-scope-edge-ends.sh).
 */
static void
scope_edge_ends_condition(StringInfo buf, const char *alias)
{
    const char *role = GetUserNameFromId(GetUserId(), false);
    bool        enforced = pdb_scope_nodes_hidden() && scope_ends_enforced();

    appendStringInfo(buf,
        "(NOT (SELECT plexaridb._pdb_scope_ends_unenforced(%s::pg_catalog.regrole, '%c')) "
        "OR (plexaridb._pdb_scope_end_visible(%s.from_node) "
        "AND plexaridb._pdb_scope_end_visible(%s.to_node)))",
        quote_literal_cstr(quote_identifier(role)), enforced ? 't' : 'f',
        alias, alias);
}

/*
 * pdb_scope_clause - the projection's restriction, when one is set, then
 * the graph membership (pdb_scope_clause_membership).  The restriction is
 * emitted first and always as " AND (...)", so no fast path that leaves
 * the membership out can leave it out too.
 */
void
pdb_scope_clause(StringInfo buf, const char *alias, PdbScopeKind kind,
                 int graph_id)
{
    if (gds_proj_depth > 0)
    {
        appendStringInfoString(buf, " AND (");
        gds_projection_condition(buf, alias, kind);
        appendStringInfoChar(buf, ')');
    }
    pdb_scope_clause_membership(buf, alias, kind, graph_id);
}

/*
 * pdb_scope_clause_membership - Append the graph-membership predicate for one alias.
 *
 * The single rendering point for membership (see plexaridb.h for the
 * contract).  Emission rules, in order:
 *
 *   1. graph_id < 0 is the get_current_graph_id() planner-context
 *      sentinel: re-resolve here (emission always happens with SPI
 *      connected).  Failing that is an internal error — a scope
 *      predicate must never be silently dropped.
 *   A relationship's alias then takes the both-ends condition
 *   (scope_edge_ends_condition), whatever the rules below emit.
 *   2. Default graph with a single-graph catalog that no row has left:
 *      emit nothing.  Every row is a member, and
 *      pdb_use_junction_fastpath() invalidates on graph create/drop, a
 *      row's departure from the default graph and GUC changes.
 *   3. Default graph otherwise: the row's own bit, `alias.in_default`.
 *      The junctions hold named-graph rows only; the absence of a
 *      junction row cannot say "member of the default graph", since it
 *      also means "member of nothing".
 *   4. Named graph: junction EXISTS.  The inner alias is constant; it is
 *      scoped to its own subquery, so repeated emission in one
 *      statement cannot collide.
 */
void
pdb_scope_clause_membership(StringInfo buf, const char *alias,
                            PdbScopeKind kind, int graph_id)
{
    if (graph_id < 0)
        graph_id = get_current_graph_id();
    if (graph_id < 0)
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("cannot resolve current graph for membership predicate"),
                 errhint("plexaridb.current_graph names a graph that could not "
                         "be resolved in this execution context.")));

    /* Both ends visible, before any return below. */
    if (kind == PDB_SCOPE_EDGE)
    {
        appendStringInfoString(buf, " AND ");
        scope_edge_ends_condition(buf, alias);
    }

    if (graph_id == 1)
    {
        if (pdb_use_junction_fastpath())
            return;
        appendStringInfo(buf, " AND %s.in_default", alias);
        return;
    }

    if (kind == PDB_SCOPE_NODE)
        appendStringInfo(buf,
            " AND EXISTS (SELECT 1 FROM pdb_node_graphs _pdb_ng "
            "WHERE _pdb_ng.node_id = %s.node_id AND _pdb_ng.graph_id = %d)",
            alias, graph_id);
    else
        appendStringInfo(buf,
            " AND EXISTS (SELECT 1 FROM pdb_edge_scope _pdb_es "
            "WHERE _pdb_es.edge_id = %s.edge_id AND _pdb_es.graph_id = %d)",
            alias, graph_id);
}

/*
 * pdb_scope_join - JOIN-form of pdb_scope_clause for emitters that scope
 * inside the FROM clause.  The junction's (id, graph_id) primary key
 * guarantees at most one match per row, so the inner join is equivalent
 * to the EXISTS form and elides under the same fastpath proof.  The
 * junction alias derives from the scoped alias so one statement can
 * scope several aliases without collision.  Emits with a leading space.
 *
 * A relationship's alias first takes the both-ends condition as a one-row
 * derived table (scope_edge_ends_condition), before the fast path's return.
 *
 * Default graph in a multi-graph catalog: the bit has no table to join,
 * so the form is a one-row derived table whose ON condition is the bit
 * -- the same row-count contract (at most one match) with no junction
 * read.  The planner reduces it to the bare predicate.
 */
void
pdb_scope_join(StringInfo buf, const char *alias, PdbScopeKind kind,
               int graph_id)
{
    if (gds_proj_depth > 0)
    {
        /* A one-row derived table whose ON condition is the restriction:
         * at most one match per row, as the membership join below, and it
         * comes before the fast path's early return. */
        appendStringInfo(buf, " JOIN (SELECT 1) _pdb_gp_%s ON ", alias);
        gds_projection_condition(buf, alias, kind);
        appendStringInfoChar(buf, ' ');
    }
    /* Both ends visible, the same way, before the fast path's return. */
    if (kind == PDB_SCOPE_EDGE)
    {
        appendStringInfo(buf, " JOIN (SELECT 1) _pdb_ve_%s ON ", alias);
        scope_edge_ends_condition(buf, alias);
        appendStringInfoChar(buf, ' ');
    }
    if (graph_id < 0)
        graph_id = get_current_graph_id();
    if (graph_id < 0)
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("cannot resolve current graph for membership predicate")));

    if (graph_id == 1)
    {
        if (pdb_use_junction_fastpath())
            return;
        appendStringInfo(buf,
            " JOIN (SELECT 1) _pdb_bit_%s ON %s.in_default ", alias, alias);
        return;
    }

    /* Emits with leading AND trailing spaces: many call sites abut
     * literals with no space of their own on either side. */
    if (kind == PDB_SCOPE_NODE)
        appendStringInfo(buf,
            " JOIN pdb_node_graphs _pdb_ng_%s "
            "ON _pdb_ng_%s.node_id = %s.node_id "
            "AND _pdb_ng_%s.graph_id = %d ",
            alias, alias, alias, alias, graph_id);
    else
        appendStringInfo(buf,
            " JOIN pdb_edge_scope _pdb_es_%s "
            "ON _pdb_es_%s.edge_id = %s.edge_id "
            "AND _pdb_es_%s.graph_id = %d ",
            alias, alias, alias, alias, graph_id);
}

/*
 * pdb_scope_clause_param - Prepared-plan variant of pdb_scope_clause.
 * A relationship's alias first takes the both-ends condition
 * (scope_edge_ends_condition).  Emits both encodings keyed on gid_expr --
 * the bit when it is 1, the junction EXISTS otherwise -- and never elides; the caller decides
 * which plan text (this or an elided one) may run under the current
 * catalog state.  The junctions hold no graph-1 row, so the CASE is
 * exact for every value the parameter can take.
 */
void
pdb_scope_clause_param(StringInfo buf, const char *alias, PdbScopeKind kind,
                       const char *gid_expr)
{
    if (kind == PDB_SCOPE_EDGE)
    {
        appendStringInfoString(buf, " AND ");
        scope_edge_ends_condition(buf, alias);
    }
    if (kind == PDB_SCOPE_NODE)
        appendStringInfo(buf,
            " AND (CASE WHEN %s = 1 THEN %s.in_default "
            "ELSE EXISTS (SELECT 1 FROM pdb_node_graphs _pdb_ng "
            "WHERE _pdb_ng.node_id = %s.node_id AND _pdb_ng.graph_id = %s) END)",
            gid_expr, alias, alias, gid_expr);
    else
        appendStringInfo(buf,
            " AND (CASE WHEN %s = 1 THEN %s.in_default "
            "ELSE EXISTS (SELECT 1 FROM pdb_edge_scope _pdb_es "
            "WHERE _pdb_es.edge_id = %s.edge_id AND _pdb_es.graph_id = %s) END)",
            gid_expr, alias, alias, gid_expr);
}

/*
 * _pdb_scope_edge_text(form, alias) - the text one scope emitter writes for
 * a relationship alias in the current graph: form 'clause'
 * (pdb_scope_clause_membership), 'join' (pdb_scope_join) or 'param'
 * (pdb_scope_clause_param, with the graph id as a literal).  The tests
 * EXPLAIN a read that carries it, so the plan they check is the plan of
 * the emitted text and not of a copy.  Withheld from PUBLIC; the alias
 * must be a plain lower-case identifier.
 */
PG_FUNCTION_INFO_V1(pdb_scope_edge_text);
Datum
pdb_scope_edge_text(PG_FUNCTION_ARGS)
{
    char       *form = text_to_cstring(PG_GETARG_TEXT_PP(0));
    char       *raw = text_to_cstring(PG_GETARG_TEXT_PP(1));
    const char *alias = quote_identifier(raw);
    StringInfoData buf;
    char        gid[16];
    int         graph_id;

    /* A plain identifier only: one quote_identifier leaves unquoted. */
    if (raw[0] == '\0' || strlen(raw) > 32 || strcmp(alias, raw) != 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("alias must be a plain identifier")));
    graph_id = get_current_graph_id_nospi();
    if (graph_id < 0)
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("cannot resolve the current graph")));
    initStringInfo(&buf);
    if (strcmp(form, "clause") == 0)
        pdb_scope_clause_membership(&buf, alias, PDB_SCOPE_EDGE, graph_id);
    else if (strcmp(form, "join") == 0)
        pdb_scope_join(&buf, alias, PDB_SCOPE_EDGE, graph_id);
    else if (strcmp(form, "param") == 0)
    {
        snprintf(gid, sizeof(gid), "%d", graph_id);
        pdb_scope_clause_param(&buf, alias, PDB_SCOPE_EDGE, gid);
    }
    else
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("form must be clause, join or param")));
    PG_RETURN_TEXT_P(cstring_to_text(buf.data));
}

/*
 * pdb_is_reserved_prop_key - True when key names a system entity field.
 * One uniform reserved set for nodes and edges keeps the contract
 * simple; ids are system-assigned and read via id()/type()/labels().
 */
bool
pdb_is_reserved_prop_key(const char *key, int keylen)
{
    switch (keylen)
    {
        case 3:
            return strncmp(key, PDB_KEY_SYS_ID, 3) == 0;
        case 4:
            return strncmp(key, PDB_KEY_SYS_END, 4) == 0;
        case 5:
            return strncmp(key, PDB_KEY_SYS_TYPE, 5) == 0;
        case 6:
            return strncmp(key, PDB_KEY_SYS_START, 6) == 0;
        case 7:
            return strncmp(key, PDB_KEY_SYS_LABELS, 7) == 0;
        default:
            return false;
    }
}

/*
 * A node's and a relationship's properties are a map of keys to values:
 * every reader of them (Cypher's property access, the typed columns, the
 * store's property sections) takes the value as a JSON object.  Only the
 * root header is read, so a large value stored out of line is not fetched
 * whole.
 */
bool
pdb_props_is_object(Datum props)
{
    struct varlena *v = (struct varlena *) DatumGetPointer(props);
    uint32      header;

    if (VARATT_IS_EXTENDED(v))
        v = pg_detoast_datum_slice(v, 0, sizeof(uint32));
    memcpy(&header, VARDATA(v), sizeof(uint32));
    return (header & JB_FOBJECT) != 0;
}

void
pdb_props_require_object(Datum props, bool is_node)
{
    struct varlena *v;
    uint32      header;

    if (pdb_props_is_object(props))
        return;
    v = (struct varlena *) DatumGetPointer(props);
    if (VARATT_IS_EXTENDED(v))
        v = pg_detoast_datum_slice(v, 0, sizeof(uint32));
    memcpy(&header, VARDATA(v), sizeof(uint32));
    ereport(ERROR,
            (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
             errmsg("%s properties must be a JSON object, not %s",
                    is_node ? "a node's" : "a relationship's",
                    (header & JB_FSCALAR) ? "a JSON scalar" : "a JSON array"),
             errhint("Pass a map such as '{\"name\": \"Alice\"}', or '{}' for none.")));
}

/*
 * pdb_reject_reserved_keys - Error out when props uses a reserved key.
 * The write-side arm of the reserved-namespace contract: entity
 * identity cannot be written through the user property namespace, and
 * a stored value that reads could never return (a read of a reserved
 * name returns the system field, not the property) is refused loudly
 * instead.
 */
void
pdb_reject_reserved_keys(Datum props, const char *context)
{
    Jsonb          *jb;
    JsonbIterator  *it;
    JsonbValue      v;
    JsonbIteratorToken r;

    if (DatumGetPointer(props) == NULL)
        return;

    jb = DatumGetJsonbP(props);
    if (!JsonContainerIsObject(&jb->root))
        return;

    it = JsonbIteratorInit(&jb->root);
    r = JsonbIteratorNext(&it, &v, true);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_KEY &&
            pdb_is_reserved_prop_key(v.val.string.val, v.val.string.len))
            ereport(ERROR,
                    (errcode(ERRCODE_RESERVED_NAME),
                     errmsg("property key \"%.*s\" is reserved for system "
                            "entity fields (%s)",
                            v.val.string.len, v.val.string.val, context),
                     errhint("Entity ids are system-assigned; read them "
                             "with id()/type()/labels().  Rename the "
                             "property; for stored data see "
                             "pdb_reserved_key_check()/"
                             "pdb_reserved_key_rename().")));
    }
}

/*
 * pdb_reject_engine_key - Error out when a user write names one of the
 * engine's own keys (pdb_is_engine_key): a reserved entity field, an
 * executor marker, or a name the SQL modules manage.  Listers hide those
 * keys, so a user key stored under one would be invisible.
 */
void
pdb_reject_engine_key(const char *key, int keylen, const char *context)
{
    if (!pdb_is_engine_key(key, keylen))
        return;
    if (pdb_is_reserved_prop_key(key, keylen))
        ereport(ERROR,
                (errcode(ERRCODE_RESERVED_NAME),
                 errmsg("property key \"%.*s\" is reserved for system "
                        "entity fields (%s)", keylen, key, context),
                 errhint("Entity ids are system-assigned; read them "
                         "with id()/type()/labels().")));
    ereport(ERROR,
            (errcode(ERRCODE_RESERVED_NAME),
             errmsg("property key \"%.*s\" is one the engine manages (%s)",
                    keylen, key, context),
             errhint("The engine's own keys are not listed by keys() or "
                     "properties(); rename the property.")));
}

/*
 * pdb_reject_engine_keys - pdb_reject_engine_key for every top-level key
 * of a property map a user writes.
 */
void
pdb_reject_engine_keys(Datum props, const char *context)
{
    Jsonb          *jb;
    JsonbIterator  *it;
    JsonbValue      v;
    JsonbIteratorToken r;

    if (DatumGetPointer(props) == NULL)
        return;

    /* A reserved field raises with the map writes' own message first. */
    pdb_reject_reserved_keys(props, context);

    jb = DatumGetJsonbP(props);
    if (!JsonContainerIsObject(&jb->root))
        return;

    it = JsonbIteratorInit(&jb->root);
    r = JsonbIteratorNext(&it, &v, true);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_KEY)
            pdb_reject_engine_key(v.val.string.val, v.val.string.len,
                                  context);
    }
}

/*
 * pdb_jsonb_object_values - whether an object's top-level values hold a
 * null and whether they hold a list or a map, read from the container's
 * entries without an iterator: an object's entries are its keys, then its
 * values in the same order.  Either out may be NULL.
 */
void
pdb_jsonb_object_values(const JsonbContainer *jc, bool *any_null, bool *any_container)
{
    uint32      n = JsonContainerSize(jc);
    uint32      i;
    bool        nul = false, cont = false;

    for (i = 0; i < n; i++)
    {
        JEntry      e = jc->children[n + i];

        nul |= JBE_ISNULL(e);
        cont |= JBE_ISCONTAINER(e);
    }
    if (any_null)
        *any_null = nul;
    if (any_container)
        *any_container = cont;
}

/*
 * pdb_props_drop_nulls - props without its top-level null values: a
 * property set to null is a property not set, as Cypher stores it.  A
 * null inside a list or map value is data and is kept.  A map with no
 * null, a non-object and NULL come back unchanged, without a copy.
 */
Datum
pdb_props_drop_nulls(Datum props)
{
    Jsonb          *jb;
    JsonbIterator  *it;
    JsonbValue      v;
    JsonbIteratorToken r;
    JsonbParseState *state = NULL;
    bool            any_null = false;

    if (DatumGetPointer(props) == NULL)
        return props;

    jb = DatumGetJsonbP(props);
    if (!JsonContainerIsObject(&jb->root))
        return props;

    pdb_jsonb_object_values(&jb->root, &any_null, NULL);
    if (!any_null)
        return props;

    pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);
    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_KEY)
        {
            JsonbValue  key = v;

            r = JsonbIteratorNext(&it, &v, true);
            if (v.type == jbvNull)
                continue;
            pushJsonbValue(&state, WJB_KEY, &key);
            pushJsonbValue(&state, WJB_VALUE, &v);
        }
    }
    return JsonbPGetDatum(JsonbValueToJsonb(pushJsonbValue(&state, WJB_END_OBJECT, NULL)));
}

/* Raise a cancel a parallel loop stopped for (pdb_omp_cancel_seen). */
void
pdb_omp_cancel_end(void)
{
    if (!pdb_omp_cancel_seen())
        return;
    CHECK_FOR_INTERRUPTS();
    ereport(ERROR,
            (errcode(ERRCODE_QUERY_CANCELED),
             errmsg("canceling statement due to user request")));
}

PG_FUNCTION_INFO_V1(pdb_props_drop_nulls_sql);

/* pdb_props_drop_nulls(jsonb) for the SQL write paths. */
Datum
pdb_props_drop_nulls_sql(PG_FUNCTION_ARGS)
{
    PG_RETURN_DATUM(pdb_props_drop_nulls(PG_GETARG_DATUM(0)));
}

/*
 * pdb_memory_cleanup — release all session-level caches.
 *
 * Long-running sessions (pooled connections, background workers) keep the
 * Cypher plan cache and the mmap'd CSR (graph store).  This
 * releases them; they are re-created on next use.  No algorithm keeps graph
 * data across calls: each call reads its adjacency as the caller, under the
 * caller's snapshot.
 */
Datum
pdb_memory_cleanup(PG_FUNCTION_ARGS)
{
    cypher_plan_cache_reset();
    /* Drop this backend's CSR mmap so the next graph_store_ensure_loaded()
     * maps the current base.  The delta stays: with the nodes and the
     * topology in the store it holds every committed write since the base,
     * and clearing it would lose them (a build would then carry deleted
     * nodes forward from the old base). */
    graph_store_release();

    elog(LOG, "PlexariDB: session caches released (cypher plan, graph store)");
    PG_RETURN_VOID();
}

/*
 * Version function
 */
Datum
pdb_version(PG_FUNCTION_ARGS)
{
    PG_RETURN_TEXT_P(cstring_to_text(PLEXARIDB_VERSION_STRING));
}

/*
 * pdb_check_version: report whether the loaded library and the catalog
 * name the same version of the extension.
 *
 * Installing a new release replaces the library, but each database keeps
 * the version its catalog recorded until ALTER EXTENSION plexaridb UPDATE
 * runs there.  A data directory kept across a container image upgrade is
 * the common case.  This function reads the version from pg_extension
 * and compares it with the version built into the library.
 *
 * Returns one row: (binary_version text, installed_version text,
 *                   match boolean, upgrade_sql text).  upgrade_sql is the
 * statement that brings the catalog up to date, or NULL when they match.
 */
Datum
pdb_check_version(PG_FUNCTION_ARGS)
{
    TupleDesc   tupdesc;
    Datum       values[4];
    bool        nulls[4] = {false, false, false, false};
    HeapTuple   tuple;
    int         spi_result;
    const char *installed_version = NULL;
    bool        match;
    MemoryContext caller_ctx = CurrentMemoryContext;

    /* Build return tuple descriptor */
    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");

    tupdesc = BlessTupleDesc(tupdesc);

    /* Query pg_extension for installed version */
    spi_result = SPI_connect();
    if (spi_result != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed with code %d", spi_result);

    spi_result = SPI_execute(
        "SELECT extversion FROM pg_catalog.pg_extension WHERE extname = 'plexaridb'",
        true, 1);

    if (spi_result == SPI_OK_SELECT && SPI_processed > 0)
    {
        bool isnull;
        (void) SPI_getbinval(SPI_tuptable->vals[0],
                             SPI_tuptable->tupdesc, 1, &isnull);
        /* Copied out: the version is read after SPI_finish. */
        if (!isnull)
            installed_version = MemoryContextStrdup(caller_ctx,
                SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1));
    }

    SPI_finish();

    /* binary_version */
    values[0] = CStringGetTextDatum(PLEXARIDB_VERSION_STRING);

    /* installed_version (from pg_extension) */
    if (installed_version)
        values[1] = CStringGetTextDatum(installed_version);
    else
    {
        nulls[1] = true;
        values[1] = (Datum) 0;
    }

    /* match */
    if (installed_version)
    {
        /* Both come from plexaridb.control's default_version. */
        match = (strcmp(installed_version, PLEXARIDB_VERSION_STRING) == 0);
    }
    else
        match = false;

    values[2] = BoolGetDatum(match);

    /* upgrade_sql — hint for fixing mismatch */
    if (!match && installed_version)
        values[3] = CStringGetTextDatum(
            "ALTER EXTENSION plexaridb UPDATE; -- then reconnect");
    else if (!installed_version)
        values[3] = CStringGetTextDatum(
            "CREATE EXTENSION plexaridb; -- extension not installed");
    else
    {
        nulls[3] = true;
        values[3] = (Datum) 0;
    }

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}


/*
 * pdb_spi_insert_node_absorbing_duplicate -- run an INSERT into pdb_nodes
 * that must not fail when a concurrent transaction inserts the same node id
 * first -- the case ON CONFLICT (node_id) DO NOTHING absorbs on a heap
 * table.  ON CONFLICT needs a b-tree key, which the node table on the
 * graph access method does not have.
 *
 * The statement guards the ids it can see itself (WHERE NOT EXISTS).  What
 * it cannot see is an insert of the same id still in flight: the node key
 * waits for that transaction and raises a unique violation when it
 * commits.  The statement runs in a subtransaction, so that violation --
 * on the node key only -- rolls back this statement alone and reads as
 * nothing inserted, as DO NOTHING would.  Any other error propagates.
 *
 * The statement runs to completion (tcount 0), so its AFTER STATEMENT
 * triggers fire.  Returns the rows inserted, 0 when a duplicate was
 * absorbed; with RETURNING, SPI_tuptable then holds the inserted rows.
 * nargs == 0 runs the text as it is.  The caller is connected to SPI.
 * pdb_spi_insert_node_plan_absorbing_duplicate runs a prepared plan the
 * same way.
 */
static uint64
spi_insert_node_absorbing(const char *sql, SPIPlanPtr plan, int nargs,
                          Oid *argtypes, Datum *values, const char *nulls)
{
    MemoryContext   oldcxt = CurrentMemoryContext;
    ResourceOwner   oldowner = CurrentResourceOwner;
    volatile uint64 processed = 0;

    BeginInternalSubTransaction(NULL);
    MemoryContextSwitchTo(oldcxt);
    PG_TRY();
    {
        int     ret = plan != NULL
            ? SPI_execute_plan(plan, values, nulls, false, 0)
            : nargs > 0
            ? SPI_execute_with_args(sql, nargs, argtypes, values, nulls, false, 0)
            : SPI_execute(sql, false, 0);

        if (ret != SPI_OK_INSERT && ret != SPI_OK_INSERT_RETURNING)
            elog(ERROR, "node insert returned SPI status %d", ret);
        processed = SPI_processed;
        ReleaseCurrentSubTransaction();
        MemoryContextSwitchTo(oldcxt);
        CurrentResourceOwner = oldowner;
    }
    PG_CATCH();
    {
        ErrorData  *edata;

        MemoryContextSwitchTo(oldcxt);
        edata = CopyErrorData();
        FlushErrorState();
        RollbackAndReleaseCurrentSubTransaction();
        MemoryContextSwitchTo(oldcxt);
        CurrentResourceOwner = oldowner;
        if (pdb_error_never_swallowed(edata->sqlerrcode))
            ReThrowError(edata);
        if (edata->sqlerrcode != ERRCODE_UNIQUE_VIOLATION ||
            edata->constraint_name == NULL ||
            strcmp(edata->constraint_name, "pdb_nodes_pkey") != 0)
            ReThrowError(edata);
        FreeErrorData(edata);
        SPI_processed = 0;
        SPI_tuptable = NULL;
        processed = 0;
    }
    PG_END_TRY();
    return processed;
}

uint64
pdb_spi_insert_node_absorbing_duplicate(const char *sql, int nargs,
                                        Oid *argtypes, Datum *values,
                                        const char *nulls)
{
    return spi_insert_node_absorbing(sql, NULL, nargs, argtypes, values, nulls);
}

uint64
pdb_spi_insert_node_plan_absorbing_duplicate(SPIPlanPtr plan, Datum *values,
                                             const char *nulls)
{
    return spi_insert_node_absorbing(NULL, plan, 0, NULL, values, nulls);
}

/*
 * pdb_create_node -- create a node, or add an existing one to the current
 * graph.
 *
 * Semantics:
 *   - New node_id: INSERT into pdb_nodes with graph_id = current; the
 *     insert hooks make it a member of that graph (the default graph's
 *     bit, or a pdb_node_graphs row for a named graph).
 *   - Existing node_id: Does NOT overwrite node_type or properties. Only
 *     adds the current graph's membership. Use pdb_update_node() for
 *     intentional property/type changes.
 *
 * The existing-node path goes through pdb_add_node_to_graph_id, which
 * also brings in incident edges whose other endpoint is a member:
 * O(degree-in-new-graph).
 */
Datum
pdb_create_node(PG_FUNCTION_ARGS)
{
    int64 node_id = PG_GETARG_INT64(0);
    text *node_type_text = PG_GETARG_TEXT_PP(1);
    Jsonb *properties = PG_GETARG_JSONB_P(2);

    pdb_reject_reserved_keys(JsonbPGetDatum(properties), "pdb_create_node");
    properties = DatumGetJsonbP(pdb_props_drop_nulls(JsonbPGetDatum(properties)));
    char *node_type = text_to_cstring(node_type_text);
    int ret;
    bool need_to_finish = false;
    int gid;

    /* Basic validation */
    if (node_id <= 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("node_id must be positive")));

    if (strlen(node_type) == 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("node_type cannot be empty")));

    /* Connect to SPI only if not already connected */
    {
        int spi_result = SPI_connect();
        if (spi_result == SPI_OK_CONNECT)
            need_to_finish = true;
        else if (spi_result != SPI_ERROR_CONNECT)
        {
            pfree(node_type);
            elog(ERROR, "SPI_connect failed with code %d", spi_result);
        }
    }

    gid = get_current_graph_id();

    /*
     * Step 1: Non-destructive INSERT into pdb_nodes.
     * An existing node keeps its node_type, properties, and advisory
     * graph_id (first-create wins): WHERE NOT EXISTS skips a node that is
     * visible, and the helper absorbs one a concurrent transaction inserts
     * first.
     *
     * The count of rows inserted tells whether the row was actually
     * inserted, so the conflict-recovery path runs only when needed.  For
     * the fresh-insert path (common case), the STATEMENT-level trigger on
     * pdb_nodes maintains pdb_node_graphs automatically — Steps 2 and 3
     * below are redundant and skipped.
     */
    if (pdb_spi_insert_node_absorbing_duplicate(
            "INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels) "
            "SELECT $1, $2, $3, $4, ARRAY[$2]::text[] "
            "WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = $1)",
            4,
            (Oid[]) {INT8OID, TEXTOID, JSONBOID, INT4OID},
            (Datum[]) {Int64GetDatum(node_id), CStringGetTextDatum(node_type),
                       JsonbPGetDatum(properties), Int32GetDatum(gid)},
            NULL) == 0)
    {
        /*
         * Conflict-recovery path: node already exists, INSERT was a no-op,
         * trigger didn't fire.  The membership primitive registers the
         * existing node for the current graph (the default graph's bit or
         * a junction row) and brings in the incident edges whose other
         * endpoint is also a member.  Under a tenant the existing node must
         * be the tenant's: adding another tenant's node to a graph is a
         * write to it (tenant_guard.c).
         */
        if (pdb_tenant_active())
        {
            bool        isnull = true;
            Datum       props = (Datum) 0;

            ret = SPI_execute_with_args(
                "SELECT properties FROM pdb_nodes WHERE node_id = $1",
                1, (Oid[]) {INT8OID}, (Datum[]) {Int64GetDatum(node_id)},
                NULL, false, 1);
            if (ret == SPI_OK_SELECT && SPI_processed > 0)
                props = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull);
            if (isnull || !pdb_tenant_props_carry(DatumGetJsonbP(props)))
                ereport(ERROR,
                        (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                         errmsg("pdb_create_node: node %lld exists and is not the tenant's",
                                (long long) node_id),
                         errdetail("Under plexaridb.tenant_id only the tenant's own nodes can "
                                   "be added to a graph.")));
        }
        ret = SPI_execute_with_args(
            "SELECT pdb_add_node_to_graph_id($1, $2)",
            2,
            (Oid[]) {INT8OID, INT4OID},
            (Datum[]) {Int64GetDatum(node_id), Int32GetDatum(gid)},
            NULL,
            false,
            0
        );

        if (ret != SPI_OK_SELECT)
        {
            if (need_to_finish) SPI_finish();
            pfree(node_type);
            elog(ERROR, "failed to add node to graph membership (SPI=%d)", ret);
        }
    }

    if (need_to_finish) SPI_finish();

    pfree(node_type);

    PG_RETURN_INT64(node_id);
}

/*
 * Edge creation function
 */
Datum
pdb_create_edge(PG_FUNCTION_ARGS)
{
    int64 from_node = PG_GETARG_INT64(0);
    int64 to_node = PG_GETARG_INT64(1);
    text *edge_type_text = PG_GETARG_TEXT_PP(2);
    Jsonb *properties = PG_GETARG_JSONB_P(3);

    pdb_reject_reserved_keys(JsonbPGetDatum(properties), "pdb_create_edge");
    properties = DatumGetJsonbP(pdb_props_drop_nulls(JsonbPGetDatum(properties)));
    char *edge_type = text_to_cstring(edge_type_text);
    int64 edge_id;
    int64 new_edge_id = 0;
    int ret;
    bool isnull;
    bool need_to_finish = false;

    /* Basic validation */
    if (from_node <= 0 || to_node <= 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("node IDs must be positive")));

    if (strlen(edge_type) == 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("edge_type cannot be empty")));

    /* Connect to SPI only if not already connected */
    int spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
    {
        need_to_finish = true;
    }
    else if (spi_result != SPI_ERROR_CONNECT)
    {
        pfree(edge_type);
        elog(ERROR, "SPI_connect failed with code %d", spi_result);
    }

    /* Prevent nextval() errors in parallel workers */
    pdb_disable_parallel_for_nextval();

    /* Single combined SQL statement that:
     *   1. validates both endpoints exist (via JOIN against pdb_nodes)
     *   2. allocates edge_id via inline nextval()
     *   3. inserts the row
     *   4. returns the new edge_id for the C caller
     *
     * One SPI roundtrip per pdb_create_edge call covers the nextval, the
     * endpoint check and the insert.  No pdb_edge_scope INSERT is issued
     * here: the topology's STATEMENT-level AFTER-INSERT trigger maintains
     * the scope junction.
     *
     * Endpoint validation runs in-query as `WHERE EXISTS (SELECT 1 FROM
     * pdb_nodes WHERE ...)` per endpoint. The two-node case requires both
     * to exist; the self-loop case (from_node = to_node) collapses to a
     * single existence check.  If validation fails, SPI_processed == 0
     * and a clear error is raised.
     */
    {
        int gid = get_current_graph_id();
        int16 type_id;

        /* The type's id, registered if new, in a statement of its own: the
         * insert's RETURNING applies row security's SELECT policies to the
         * new row, and the type policy would not see a type registered
         * inside the insert itself. */
        ret = SPI_execute_with_args("SELECT pdb_edge_type_id($1)", 1,
                                    (Oid[]) {TEXTOID},
                                    (Datum[]) {CStringGetTextDatum(edge_type)},
                                    NULL, false, 1);
        if (ret != SPI_OK_SELECT || SPI_processed != 1)
            elog(ERROR, "registering the relationship type failed (SPI=%d)", ret);
        {
            bool tisnull;

            type_id = DatumGetInt16(SPI_getbinval(SPI_tuptable->vals[0],
                                                  SPI_tuptable->tupdesc, 1, &tisnull));
            if (tisnull)
                elog(ERROR, "registering the relationship type returned no id");
        }

        /* A rule on the edge tables, put in place past the refusal at its
         * creation, is an error naming it (graph_rule_guard.c). */
        pdb_graph_write_rules_check();

        /* An id no live edge holds (pdb_next_edge_id): an explicit-id
         * insert can leave the sequence behind its ids. */
        ret = SPI_execute("SELECT pdb_next_edge_id()", false, 0);
        if (ret != SPI_OK_SELECT || SPI_processed != 1)
            elog(ERROR, "drawing an edge id failed (SPI=%d)", ret);
        new_edge_id = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                                  SPI_tuptable->tupdesc, 1, &isnull));

        if (from_node == to_node)
        {
            ret = SPI_execute_with_args(
                "WITH t AS (INSERT INTO pdb_edges_topology "
                "  (edge_id, from_node, to_node, edge_type_id, graph_id) "
                "  SELECT $6, $1, $2, $3, $5 "
                "  WHERE EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = $1) "
                "  RETURNING edge_id), "
                "p AS (INSERT INTO pdb_edge_payload (edge_id, properties) "
                "  SELECT t.edge_id, $4 FROM t WHERE $4 <> '{}'::jsonb RETURNING 1) "
                "SELECT edge_id FROM t",
                6,
                (Oid[]) {INT8OID, INT8OID, INT2OID, JSONBOID, INT4OID, INT8OID},
                (Datum[]) {
                    Int64GetDatum(from_node),
                    Int64GetDatum(to_node),
                    Int16GetDatum(type_id),
                    JsonbPGetDatum(properties),
                    Int32GetDatum(gid),
                    Int64GetDatum(new_edge_id)
                },
                NULL, false, 0
            );
        }
        else
        {
            ret = SPI_execute_with_args(
                "WITH t AS (INSERT INTO pdb_edges_topology "
                "  (edge_id, from_node, to_node, edge_type_id, graph_id) "
                "  SELECT $6, $1, $2, $3, $5 "
                "  WHERE (SELECT COUNT(DISTINCT node_id) FROM pdb_nodes WHERE node_id IN ($1, $2)) = 2 "
                "  RETURNING edge_id), "
                "p AS (INSERT INTO pdb_edge_payload (edge_id, properties) "
                "  SELECT t.edge_id, $4 FROM t WHERE $4 <> '{}'::jsonb RETURNING 1) "
                "SELECT edge_id FROM t",
                6,
                (Oid[]) {INT8OID, INT8OID, INT2OID, JSONBOID, INT4OID, INT8OID},
                (Datum[]) {
                    Int64GetDatum(from_node),
                    Int64GetDatum(to_node),
                    Int16GetDatum(type_id),
                    JsonbPGetDatum(properties),
                    Int32GetDatum(gid),
                    Int64GetDatum(new_edge_id)
                },
                NULL, false, 0
            );
        }

        if (ret != SPI_OK_SELECT)
        {
            if (need_to_finish) SPI_finish();
            pfree(edge_type);
            elog(ERROR, "failed to insert edge (SPI=%d)", ret);
        }

        if (SPI_processed == 0)
        {
            if (need_to_finish) SPI_finish();
            pfree(edge_type);
            ereport(ERROR,
                    (errcode(ERRCODE_UNDEFINED_OBJECT),
                     errmsg("one or both nodes (%ld, %ld) do not exist",
                            (long) from_node, (long) to_node)));
        }

        edge_id = DatumGetInt64(
            SPI_getbinval(SPI_tuptable->vals[0],
                          SPI_tuptable->tupdesc, 1, &isnull));
        if (isnull)
        {
            if (need_to_finish) SPI_finish();
            pfree(edge_type);
            elog(ERROR, "INSERT RETURNING produced NULL edge_id");
        }
    }

    if (need_to_finish) SPI_finish();

    pfree(edge_type);

    PG_RETURN_INT64(edge_id);
}

/*
 * Simple neighbors function - returns direct neighbors of a node
 */
Datum
pdb_neighbors(PG_FUNCTION_ARGS)
{
    int64 node_id;
    text *direction_text;
    char *direction;
    ReturnSetInfo *rsinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;
    char *query;
    StringInfoData qbuf;
    int ret;
    bool need_to_finish = false;

    /* Check for NULL parameters since the function is not STRICT */
    if (PG_ARGISNULL(0) || PG_ARGISNULL(1)) {
        ereport(NOTICE, (errmsg("pdb_neighbors: NULL parameters detected")));
        PDB_SRF_RETURN_EMPTY();
    }

    /* Initialize parameters */
    node_id = PG_GETARG_INT64(0);
    direction_text = PG_GETARG_TEXT_PP(1);
    direction = pdb_direction_text(direction_text, PDB_DIRECTION_WORDS_SHORT);
    rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    

    /* Set up result set */
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    if (!(rsinfo->allowedModes & SFRM_Materialize))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("materialize mode required, but it is not allowed in this context")));

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(1);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
    tupdesc = BlessTupleDesc(tupdesc);

    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult = tupstore;
    rsinfo->setDesc = tupdesc;

    MemoryContextSwitchTo(oldcontext);

    /* Query neighbors using SPI */
    int spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
    {
        need_to_finish = true;
    }
    else if (spi_result != SPI_ERROR_CONNECT)
    {
        pfree(direction);
        elog(ERROR, "SPI_connect failed with code %d", spi_result);
    }

    /* Each branch reads the current graph's relationships whose both ends
     * the caller can see (pdb_scope_clause). */
    initStringInfo(&qbuf);
    if (strcmp(direction, "in") != 0)
    {
        appendStringInfoString(&qbuf,
            "SELECT e.to_node FROM pdb_edges e WHERE e.from_node = $1");
        pdb_scope_clause(&qbuf, "e", PDB_SCOPE_EDGE, -1);
    }
    if (strcmp(direction, "both") == 0)
        appendStringInfoString(&qbuf, " UNION ");
    if (strcmp(direction, "out") != 0)
    {
        appendStringInfoString(&qbuf,
            "SELECT e.from_node FROM pdb_edges e WHERE e.to_node = $1");
        pdb_scope_clause(&qbuf, "e", PDB_SCOPE_EDGE, -1);
    }
    query = qbuf.data;

    ret = SPI_execute_with_args(
        query,
        1,
        (Oid[]) {INT8OID},
        (Datum[]) {Int64GetDatum(node_id)},
        NULL,
        true,
        0
    );

    if (ret == SPI_OK_SELECT)
    {
        uint64 i;
        for (i = 0; i < SPI_processed; i++)
        {
            Datum values[1];
            bool nulls[1] = {false};
            bool isnull;

            values[0] = SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 1, &isnull);
            if (isnull)
                nulls[0] = true;

            tuplestore_putvalues(tupstore, tupdesc, values, nulls);
        }
    }
    else
    {
        ereport(WARNING, (errmsg("pdb_neighbors: SPI query failed with return code %d", ret)));
    }

    /* tuplestore_donestoring has been a no-op since PostgreSQL 9.0 and is
     * gone from 17 (plexaridb.h). */
#if PG_VERSION_NUM < 170000
    PDB_TUPLESTORE_DONESTORING(tupstore);
#endif

    if (need_to_finish) SPI_finish();

    pfree(direction);

    PG_RETURN_VOID();
}



/*
 * pdb_prewarm - Load graph tables and indexes into PostgreSQL shared buffers.
 *
 * Forces sequential and index scans to pull all pages into the buffer cache,
 * ensuring subsequent graph queries hit warm data rather than cold disk reads.
 * Returns the total number of rows (nodes + edges) in the graph.
 */
/* Whether the named table is on the graph access method: its rows are the
 * store's, and it has no heap pages to warm. */
static bool
pdb_prewarm_on_store(const char *relname)
{
    char   *sql = psprintf("SELECT am.amname = 'pdb_graph_am' FROM pg_class c "
                           "JOIN pg_am am ON am.oid = c.relam "
                           "WHERE c.oid = to_regclass('%s')", relname);
    bool    on_store = false;

    if (SPI_execute(sql, true, 0) == SPI_OK_SELECT && SPI_processed > 0)
    {
        bool    isnull;
        Datum   d = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull);

        on_store = !isnull && DatumGetBool(d);
    }
    pfree(sql);
    return on_store;
}

Datum
pdb_prewarm(PG_FUNCTION_ARGS)
{
    int64 total_rows = 0;
    bool need_to_finish = false;
    bool isnull;
    bool nodes_on_store, topology_on_store, payload_on_store;

    int spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed: %d", spi_result);

    nodes_on_store = pdb_prewarm_on_store("pdb_nodes");
    topology_on_store = pdb_prewarm_on_store("pdb_edges_topology");
    payload_on_store = pdb_prewarm_on_store("pdb_edge_payload");
    /* The store's counts are the whole graph's: a caller the store may not
     * answer warms and counts through its own reads below instead. */
    if (pdb_row_security_restricts())
        nodes_on_store = topology_on_store = payload_on_store = false;

    /* Update planner statistics so subsequent JOINs pick optimal plans */
    SPI_execute("ANALYZE pdb_nodes", false, 0);
    SPI_execute("ANALYZE pdb_edges_topology; ANALYZE pdb_edge_payload", false, 0);

    /* A store-backed table is warmed by one read of the store's mapping,
     * not by a count: on the access method a count assembles every row,
     * and the pages it would warm are the mapping's, which the read makes
     * resident.
     * The rows reported are the base's. */
    if (nodes_on_store || topology_on_store || payload_on_store)
    {
        (void) graph_store_prewarm();
        if (nodes_on_store)
            total_rows += graph_store_node_count();
        if (topology_on_store)
        {
            int64   edges = graph_store_edge_index_count();

            if (edges > 0)
                total_rows += edges;
        }
    }

    /* Warm heap pages via sequential scan + count */
    if (!nodes_on_store)
    {
        SPI_execute("SELECT count(*) FROM pdb_nodes", true, 0);
        if (SPI_processed > 0)
            total_rows += DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                        SPI_tuptable->tupdesc, 1, &isnull));
    }

    /* The edge row is split into topology and payload tables behind the
     * pdb_edges view: warm the tables directly.  A count through the view
     * joins every topology row to the payload and the type catalog, which
     * on a large graph runs past the Bolt server's statement timeout; a
     * plain scan of each table does not. */
    if (!topology_on_store)
    {
        SPI_execute("SELECT count(*) FROM pdb_edges_topology", true, 0);
        if (SPI_processed > 0)
            total_rows += DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                        SPI_tuptable->tupdesc, 1, &isnull));
    }

    /* Warm index pages - forces index scans that load B-tree pages */
    if (!nodes_on_store)
        SPI_execute("SELECT count(*) FROM pdb_nodes WHERE node_type IS NOT NULL", true, 0);
    if (!topology_on_store)
        SPI_execute("SELECT count(*) FROM pdb_edges_topology WHERE edge_type_id IS NOT NULL", true, 0);

    /* Warm JSONB TOAST pages - critical for property access queries */
    if (!nodes_on_store)
        SPI_execute("SELECT count(*) FROM pdb_nodes WHERE properties IS NOT NULL", true, 0);
    if (!payload_on_store)
        SPI_execute("SELECT count(*) FROM pdb_edge_payload WHERE properties IS NOT NULL", true, 0);

    if (need_to_finish)
        SPI_finish();

    PG_RETURN_INT64(total_rows);
}

/* ============================================================================
 * Multi-Graph Management Functions
 * ============================================================================ */

Datum
pdb_create_graph(PG_FUNCTION_ARGS)
{
    text *name_text = PG_GETARG_TEXT_PP(0);
    char *name = text_to_cstring(name_text);
    int ret;
    bool isnull;
    int32 graph_id;
    bool need_to_finish = false;

    /* Graphs belong to no tenant or user: the catalog is written only
     * without either (membership_guard.c). */
    pdb_graph_catalog_refuse("pdb_create_graph");

    int spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed: %d", spi_result);

    ret = SPI_execute_with_args(
        "INSERT INTO pdb_graphs (graph_name) VALUES ($1) RETURNING graph_id",
        1, (Oid[]) {TEXTOID},
        (Datum[]) {CStringGetTextDatum(name)},
        NULL, false, 0);

    if (ret != SPI_OK_INSERT_RETURNING || SPI_processed == 0)
    {
        /* As in pdb_drop_graph, `name` must not be freed before errmsg reads
         * it (a use after free), or the message reports graph '' instead. */
        if (need_to_finish) SPI_finish();
        ereport(ERROR,
                (errcode(ERRCODE_UNIQUE_VIOLATION),
                 errmsg("graph '%s' already exists", name)));
    }

    graph_id = DatumGetInt32(
        SPI_getbinval(SPI_tuptable->vals[0],
                      SPI_tuptable->tupdesc, 1, &isnull));

    if (need_to_finish) SPI_finish();
    pfree(name);
    pdb_invalidate_graph_fastpath();
    PG_RETURN_INT32(graph_id);
}

Datum
pdb_drop_graph(PG_FUNCTION_ARGS)
{
    text *name_text = PG_GETARG_TEXT_PP(0);
    char *name = text_to_cstring(name_text);
    int ret;
    bool isnull;
    int32 graph_id;
    bool need_to_finish = false;

    /* A drop deletes the graph's nodes, relationships and every member's
     * membership, whoever's they are: the catalog is written only without
     * a tenant or a user (membership_guard.c). */
    pdb_graph_catalog_refuse("pdb_drop_graph");

    if (strcmp(name, "default") == 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("cannot drop the default graph")));

    int spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed: %d", spi_result);

    /* Look up graph_id */
    ret = SPI_execute_with_args(
        "SELECT graph_id FROM pdb_graphs WHERE graph_name = $1",
        1, (Oid[]) {TEXTOID},
        (Datum[]) {CStringGetTextDatum(name)},
        NULL, true, 1);

    if (ret != SPI_OK_SELECT || SPI_processed == 0)
    {
        /* Don't pfree(name) before the errmsg — ereport reads the format
         * args after this scope, and reading freed memory shows up as
         * "graph '' does not exist" instead of the actual name. */
        if (need_to_finish) SPI_finish();
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_OBJECT),
                 errmsg("graph '%s' does not exist", name)));
    }

    graph_id = DatumGetInt32(
        SPI_getbinval(SPI_tuptable->vals[0],
                      SPI_tuptable->tupdesc, 1, &isnull));

    /* Cascade delete edges, nodes, then graph */
    {
        char sql[128];
        /* Every edge in the graph goes, user-created ones included: that is
         * what drop means, and pdb_mapped_graph_drop in
         * 012_mapped_graph.sql deletes the same way.
         * pdb-edge-delete-ok: dropping the whole graph the caller named. */
        snprintf(sql, sizeof(sql),
                 "DELETE FROM pdb_edges_topology WHERE graph_id = %d", graph_id);
        SPI_execute(sql, false, 0);

        snprintf(sql, sizeof(sql),
                 "DELETE FROM pdb_nodes WHERE graph_id = %d", graph_id);
        SPI_execute(sql, false, 0);

        snprintf(sql, sizeof(sql),
                 "DELETE FROM pdb_graphs WHERE graph_id = %d", graph_id);
        SPI_execute(sql, false, 0);
    }

    /* Invalidate cache if dropping current graph */
    graph_id_valid = false;
    pdb_invalidate_graph_fastpath();

    if (need_to_finish) SPI_finish();
    pfree(name);
    PG_RETURN_VOID();
}

Datum
pdb_list_graphs(PG_FUNCTION_ARGS)
{
    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx, oldcontext;
    int ret;
    bool need_to_finish = false;

    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    if (!(rsinfo->allowedModes & SFRM_Materialize))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("materialize mode required, but it is not allowed in this context")));

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult = tupstore;
    rsinfo->setDesc = tupdesc;

    MemoryContextSwitchTo(oldcontext);

    int spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed: %d", spi_result);

    ret = SPI_execute("SELECT graph_id, graph_name, created_at FROM pdb_graphs ORDER BY graph_id",
                      true, 0);

    if (ret == SPI_OK_SELECT)
    {
        uint64 i;
        for (i = 0; i < SPI_processed; i++)
        {
            Datum values[3];
            bool nulls[3] = {false, false, false};
            bool isnull;

            values[0] = SPI_getbinval(SPI_tuptable->vals[i],
                                      SPI_tuptable->tupdesc, 1, &isnull);
            if (isnull) nulls[0] = true;

            values[1] = SPI_getbinval(SPI_tuptable->vals[i],
                                      SPI_tuptable->tupdesc, 2, &isnull);
            if (isnull) nulls[1] = true;

            values[2] = SPI_getbinval(SPI_tuptable->vals[i],
                                      SPI_tuptable->tupdesc, 3, &isnull);
            if (isnull) nulls[2] = true;

            tuplestore_putvalues(tupstore, tupdesc, values, nulls);
        }
    }

    PDB_TUPLESTORE_DONESTORING(tupstore);
    if (need_to_finish) SPI_finish();
    PG_RETURN_VOID();
}

/* ============================================================================
 * Materialized Graph Views
 * ============================================================================ */

Datum
pdb_create_materialized_view(PG_FUNCTION_ARGS)
{
    text *name_text = PG_GETARG_TEXT_PP(0);
    text *query_text = PG_GETARG_TEXT_PP(1);
    char *name = text_to_cstring(name_text);
    char *cypher_query = text_to_cstring(query_text);
    StringInfoData sql;
    int ret;
    bool need_to_finish = false;
    int gid;

    int spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed: %d", spi_result);

    gid = get_current_graph_id();

    /* Insert catalog entry */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "INSERT INTO pdb_materialized_views (view_name, cypher_query, graph_id) "
        "VALUES (%s, %s, %d)",
        quote_literal_cstr(name),
        quote_literal_cstr(cypher_query),
        gid);
    ret = SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    if (ret != SPI_OK_INSERT)
    {
        /* Free `name` only after errmsg reads it; a use after free would
         * print ''. */
        if (need_to_finish) SPI_finish();
        ereport(ERROR,
                (errcode(ERRCODE_UNIQUE_VIOLATION),
                 errmsg("materialized view '%s' already exists", name)));
    }

    /* Create backing table from Cypher query results.
     * `name` is interpolated into the table identifier — must be quoted
     * as an identifier (quote_identifier wraps in "..." and escapes inner
     * quotes), NOT as a literal.  Without this an attacker who can call
     * this function with name="x; DROP TABLE ...--" gets arbitrary SQL
     * execution. */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "CREATE TABLE %s AS SELECT * FROM pdb_cypher(%s)",
        quote_identifier(psprintf("pdb_matview_%s", name)),
        quote_literal_cstr(cypher_query));
    ret = SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    if (ret != SPI_OK_UTILITY)
    {
        /* Clean up catalog entry on failure */
        initStringInfo(&sql);
        appendStringInfo(&sql,
            "DELETE FROM pdb_materialized_views WHERE view_name = %s",
            quote_literal_cstr(name));
        SPI_execute(sql.data, false, 0);
        pfree(sql.data);

        if (need_to_finish) SPI_finish();
        pfree(name);
        pfree(cypher_query);
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("failed to create materialized view backing table")));
    }

    /* Update refreshed_at */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "UPDATE pdb_materialized_views SET refreshed_at = NOW() "
        "WHERE view_name = %s",
        quote_literal_cstr(name));
    SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    if (need_to_finish) SPI_finish();
    pfree(name);
    pfree(cypher_query);
    PG_RETURN_VOID();
}

Datum
pdb_refresh_materialized_view(PG_FUNCTION_ARGS)
{
    text *name_text = PG_GETARG_TEXT_PP(0);
    char *name = text_to_cstring(name_text);
    StringInfoData sql;
    int ret;
    char *cypher_query;
    bool need_to_finish = false;

    int spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed: %d", spi_result);

    /* Look up the stored query */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT cypher_query FROM pdb_materialized_views WHERE view_name = %s",
        quote_literal_cstr(name));
    ret = SPI_execute(sql.data, true, 1);
    pfree(sql.data);

    if (ret != SPI_OK_SELECT || SPI_processed == 0)
    {
        /* Freeing `name` before errmsg reads it (a use after free) would
         * print ''. */
        if (need_to_finish) SPI_finish();
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_OBJECT),
                 errmsg("materialized view '%s' does not exist", name)));
    }

    cypher_query = SPI_getvalue(SPI_tuptable->vals[0],
                                SPI_tuptable->tupdesc, 1);

    /* Truncate and re-populate.  Same identifier-quoting requirement
     * as pdb_create_materialized_view above — `name` is part of the
     * table identifier, not a literal. */
    {
        const char *qual = quote_identifier(psprintf("pdb_matview_%s", name));
        initStringInfo(&sql);
        appendStringInfo(&sql, "TRUNCATE %s", qual);
        SPI_execute(sql.data, false, 0);
        pfree(sql.data);

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "INSERT INTO %s SELECT * FROM pdb_cypher(%s)",
            qual, quote_literal_cstr(cypher_query));
        SPI_execute(sql.data, false, 0);
        pfree(sql.data);
    }

    /* Update refreshed_at */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "UPDATE pdb_materialized_views SET refreshed_at = NOW() "
        "WHERE view_name = %s",
        quote_literal_cstr(name));
    SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    if (need_to_finish) SPI_finish();
    pfree(name);
    PG_RETURN_VOID();
}

Datum
pdb_drop_materialized_view(PG_FUNCTION_ARGS)
{
    text *name_text = PG_GETARG_TEXT_PP(0);
    char *name = text_to_cstring(name_text);
    StringInfoData sql;
    bool need_to_finish = false;

    int spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed: %d", spi_result);

    /* Drop the backing table, quoting `name` as an identifier as above. */
    initStringInfo(&sql);
    appendStringInfo(&sql, "DROP TABLE IF EXISTS %s",
                     quote_identifier(psprintf("pdb_matview_%s", name)));
    SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    /* Remove catalog entry */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "DELETE FROM pdb_materialized_views WHERE view_name = %s",
        quote_literal_cstr(name));
    SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    if (need_to_finish) SPI_finish();
    pfree(name);
    PG_RETURN_VOID();
}

/*
 * pdb_require_record_result - refuse a caller's column definition list
 * that is not the function's own row type (plexaridb.h).
 */
void
pdb_require_record_result(TupleDesc desc, const Oid *types, int ntypes,
                          const char *fname)
{
    bool        ok = (desc != NULL && desc->natts == ntypes);
    int         i;

    for (i = 0; ok && i < ntypes; i++)
    {
        Form_pg_attribute att = TupleDescAttr(desc, i);

        ok = !att->attisdropped && att->atttypid == types[i];
    }
    if (!ok)
    {
        StringInfoData want;

        initStringInfo(&want);
        for (i = 0; i < ntypes; i++)
            appendStringInfo(&want, "%s%s", i > 0 ? ", " : "",
                             format_type_be(types[i]));
        ereport(ERROR,
                (errcode(ERRCODE_DATATYPE_MISMATCH),
                 errmsg("%s returns rows of (%s)", fname, want.data),
                 errhint("Declare the column definition list as (%s).", want.data)));
    }
}


/*
 * The scope trigger's flip of a new relationship's default-graph bit.
 *
 * _pdb_edge_scope_maintain is the trigger's function and runs as the
 * session writing the relationships.  It opens a frame, then calls
 * _pdb_edge_scope_due, which runs as the extension's owner because the
 * endpoints' memberships must be read whatever the writer may see.  When
 * that function's statements turn a relationship's bit off, they register
 * the relationship's departure through _pdb_scope_flip_register in the
 * same statement, before the departure trigger fires, so the trigger
 * skips it.  Back in the writer's context, the frame settles every
 * relationship it registered (pdb_departure_settle): a session that row
 * security or a scope confines is refused a relationship left in no
 * graph, and a departure that stands records the marker.  The decision
 * is never taken as the owner, who would pass for unrestricted, or for
 * restricted on a host whose owner row security confines.
 */
typedef struct ScopeFlipFrame
{
    MemoryContext cxt;
    int64      *ids;
    uint64      n;
    uint64      cap;
    uint64      owner;          /* the frame's token (pdb_departure_owner) */
} ScopeFlipFrame;

static ScopeFlipFrame *scope_flip_frame = NULL;

PG_FUNCTION_INFO_V1(pdb_scope_flip_register);

/*
 * _pdb_scope_flip_register(ids bigint[]) -- registers the departure of
 * relationships the scope function is turning out of the default graph,
 * for the open frame to settle, and returns how many.  Outside a frame
 * it does nothing: the departure trigger then judges the rows as it
 * judges any write.  Only its EXECUTE privilege, revoked from PUBLIC,
 * keeps other callers from it; an id registered by mistake gains nothing,
 * since the frame settles every id it holds as the writing session.
 */
Datum
pdb_scope_flip_register(PG_FUNCTION_ARGS)
{
    ArrayType  *arr;
    Datum      *elems;
    bool       *nulls;
    int         n;
    int         i;
    Oid         edges_rel;
    ScopeFlipFrame *f = scope_flip_frame;
    int64       registered = 0;

    if (PG_ARGISNULL(0) || f == NULL)
        PG_RETURN_INT64(0);
    arr = PG_GETARG_ARRAYTYPE_P(0);
    if (ARR_ELEMTYPE(arr) != INT8OID)
        elog(ERROR, "_pdb_scope_flip_register: expects bigint[]");
    deconstruct_array(arr, INT8OID, sizeof(int64), FLOAT8PASSBYVAL, TYPALIGN_DOUBLE,
                      &elems, &nulls, &n);
    edges_rel = pdb_relid("pdb_edges_topology");
    for (i = 0; i < n; i++)
    {
        CHECK_FOR_INTERRUPTS();
        if (nulls[i])
            continue;
        if (f->n == f->cap)
        {
            f->cap = f->cap ? f->cap * 2 : 64;
            f->ids = f->ids
                ? repalloc_huge(f->ids, f->cap * sizeof(int64))
                : MemoryContextAllocExtended(f->cxt, f->cap * sizeof(int64), MCXT_ALLOC_HUGE);
        }
        f->ids[f->n++] = DatumGetInt64(elems[i]);
        pdb_departure_register(edges_rel, DatumGetInt64(elems[i]), true, f->owner);
        registered++;
    }
    PG_RETURN_INT64(registered);
}

PG_FUNCTION_INFO_V1(pdb_edge_scope_settle);

/*
 * _pdb_edge_scope_maintain -- the AFTER INSERT statement trigger on
 * pdb_edges_topology, run as the writing session: the frame described
 * above, around _pdb_edge_scope_due.
 */
Datum
pdb_edge_scope_settle(PG_FUNCTION_ARGS)
{
    TriggerData *trig = pdb_edge_insert_trigger(fcinfo, "_pdb_edge_scope_maintain");
    ScopeFlipFrame frame;
    ScopeFlipFrame *prev = scope_flip_frame;
    Oid         edges_rel;

    frame.cxt = CurrentMemoryContext;
    frame.ids = NULL;
    frame.n = 0;
    frame.cap = 0;
    frame.owner = pdb_departure_owner();
    scope_flip_frame = &frame;
    PG_TRY();
    {
        pdb_trigger_call_rows(trig, "_pdb_edge_scope_maintain", "_pdb_edge_scope_due");
    }
    PG_FINALLY();
    {
        scope_flip_frame = prev;
    }
    PG_END_TRY();

    edges_rel = pdb_relid("pdb_edges_topology");
    pdb_departure_settle_many(edges_rel, frame.ids, frame.n, frame.owner);
    if (frame.ids != NULL)
        pfree(frame.ids);
    return PointerGetDatum(NULL);
}


/*
 * _pdb_edge_scope_due -- called by the scope trigger's frame, as the
 * extension's owner, to settle a new edge's graph membership.  The
 * settling is
 * _pdb_edge_scope_rows' (001_schema.sql), set-based over the statement's
 * rows.  A statement that inserted one row -- a created relationship --
 * is first asked whether that function would write at all: its two
 * conditions, word for word -- the row's default-graph bit disagrees
 * with its endpoints', or the endpoints share a graph other than the
 * default.  A row either way, or a row this cannot judge, and the
 * function runs; with none there is nothing to settle.  Nothing is
 * written here.  The read takes a new snapshot, so an endpoint the same
 * statement created is seen, and runs as the trigger function's owner,
 * as that function's statements do.  While the membership table has no
 * page, no row of it is there for any snapshot or policy, the second
 * condition cannot hold, and the first is read from the two endpoints'
 * rows by key (pdb_edge_default_bit_due) where that read is the
 * statement's own.
 */
PG_FUNCTION_INFO_V1(pdb_edge_scope_maintain);

static SPIPlanPtr pdb_edge_scope_due_plan = NULL;

/*
 * Whether the two endpoints' rows put a new relationship's default-graph
 * bit in question: there is a row for each, and in_default is distinct
 * from the AND of theirs.  False where the rows cannot be read directly;
 * the caller then asks by its statement.
 */
static bool
pdb_edge_default_bit_due(Datum from_node, Datum to_node, bool in_default, bool *due)
{
    Datum       ids[2];
    PdbNodeSeen seen[2];

    ids[0] = from_node;
    ids[1] = to_node;
    if (!pdb_endpoints_seen(2, ids, "in_default", false, seen, (Datum) 0, NULL))
        return false;
    *due = false;
    if (seen[0].found && seen[1].found)
    {
        bool        f = !seen[0].flag_null && !seen[0].flag;
        bool        t = !seen[1].flag_null && !seen[1].flag;

        if (f || t)             /* a false makes the AND false */
            *due = in_default;
        else if (seen[0].flag_null || seen[1].flag_null)
            *due = true;        /* a null AND is distinct from any bit */
        else
            *due = !in_default;
    }
    return true;
}

Datum
pdb_edge_scope_maintain(PG_FUNCTION_ARGS)
{
    static const char *const cols[] = {"from_node", "to_node", "in_default"};
    TriggerData *trig = pdb_edge_insert_trigger(fcinfo, "_pdb_edge_scope_due");
    Datum       args[3];

    if (pdb_trigger_one_row(trig, 3, cols, args))
    {
        Oid         types[3] = {INT8OID, INT8OID, BOOLOID};
        bool        due;

        if (!pdb_table_has_no_page("pdb_node_graphs") ||
            !pdb_edge_default_bit_due(args[0], args[1], DatumGetBool(args[2]), &due))
        {
            if (SPI_connect() != SPI_OK_CONNECT)
                elog(ERROR, "_pdb_edge_scope_due: SPI_connect failed");
            if (SPI_execute_plan(pdb_keep_plan(&pdb_edge_scope_due_plan,
                                               "(SELECT 1 FROM %1$s.pdb_nodes nf, %1$s.pdb_nodes nt "
                                               "WHERE nf.node_id OPERATOR(pg_catalog.=) $1 "
                                               "AND nt.node_id OPERATOR(pg_catalog.=) $2 "
                                               "AND $3 IS DISTINCT FROM (nf.in_default AND nt.in_default)) "
                                               "UNION ALL "
                                               "(SELECT 1 FROM %1$s.pdb_node_graphs ng_from "
                                               "JOIN %1$s.pdb_node_graphs ng_to "
                                               "ON ng_to.node_id OPERATOR(pg_catalog.=) $2 "
                                               "AND ng_to.graph_id OPERATOR(pg_catalog.=) ng_from.graph_id "
                                               "WHERE ng_from.node_id OPERATOR(pg_catalog.=) $1 "
                                               "AND ng_from.graph_id OPERATOR(pg_catalog.<>) 1) "
                                               "LIMIT 1",
                                               3, types),
                                 args, NULL, false, 0) != SPI_OK_SELECT)
                elog(ERROR, "_pdb_edge_scope_due: the read failed");
            due = SPI_processed > 0;
            SPI_finish();
        }
        if (!due)
            return PointerGetDatum(NULL);
    }
    pdb_trigger_call_rows(trig, "_pdb_edge_scope_due", "_pdb_edge_scope_rows");
    return PointerGetDatum(NULL);
}
