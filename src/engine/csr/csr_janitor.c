/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * csr_janitor.c — the janitor: background workers that build the graph
 *                 store after writes.
 *
 * A database's store needs a build when its delta has overflowed
 * (graph_store_is_stale()), when its committed changes reach the size of
 * the base (graph_store_outgrown()), or when a declared node index is
 * not in the base yet.  Without the janitor, a store whose delta overflows
 * stays that way, and refuses writes, until someone calls
 * pdb_graph_store_build().  The janitor also writes minor folds (fold
 * segments, graph_store_segment.c) when plexaridb.segmented_store is on,
 * applies registered graphs' logged changes, reclaims delta slots of
 * dropped databases, and compacts the count store.
 *
 * The WAL-apply worker (pdb_wal_apply_worker.c), off by default, runs the
 * same stale check.  When both run, both may build; the last rename wins,
 * and either base is correct.
 *
 * Settings:
 *   plexaridb.csr_janitor_enabled      bool   default on
 *   plexaridb.csr_janitor_interval_ms  int    default 1000  (clamped 100..60000)
 *   plexaridb.csr_janitor_database     string default '*': one launcher
 *                                      starts a one-shot janitor for each
 *                                      database that needs a pass (see the
 *                                      launcher's section below).  A
 *                                      comma-separated list of names
 *                                      instead starts one resident worker
 *                                      per database, like
 *                                      plexaridb.wal_apply_database.
 *
 * On a hot standby (RecoveryInProgress()) a resident worker skips its work:
 * a build writes the base and clears the delta, and a standby can do
 * neither.
 */

#include "postgres.h"

#include "fmgr.h"
#include "miscadmin.h"
#include "pgstat.h"
#include "postmaster/bgworker.h"
#include "postmaster/interrupt.h"
#include "storage/ipc.h"
#include "storage/latch.h"
#include "storage/proc.h"
#include "executor/spi.h"
#include "access/xact.h"
#include "access/xlog.h"
#include "utils/builtins.h"
#include "utils/lsyscache.h"
#include "utils/elog.h"
#include "utils/guc.h"
#include "utils/snapmgr.h"
#include "utils/wait_event.h"
#include "utils/memutils.h"
#include "utils/timestamp.h"
#include "access/heapam.h"
#include "access/htup_details.h"
#include "access/table.h"
#include "access/tableam.h"
#include "catalog/pg_database.h"
#include "storage/lmgr.h"
#include "storage/lock.h"
#include "tcop/tcopprot.h"

#include <errno.h>

#include "plexaridb.h"
#include "pdb_worker.h"
#include "projection_store.h"
#include "graph_journal.h"  /* graph_store_is_stale, graph_store_dropped_count */
#include "pdb_error_codes.h"

/* ============================================================================
 * GUC variables. Registered from _PG_init via pdb_csr_janitor_register_gucs.
 * ============================================================================ */

bool   plexaridb_csr_janitor_enabled     = true;

/*
 * plexaridb.mapped_auto_refresh -- the janitor applies registered graphs'
 * logged changes after a write commits, so a read needs no refresh call.  It
 * runs here and not on the read path: a read that wrote would fail in a READ ONLY
 * transaction and on a standby.
 */
bool   plexaridb_mapped_auto_refresh   = false;

/*
 * plexaridb.csr_janitor_build_indexes -- a node index declared by CREATE
 * INDEX, a uniqueness constraint or pdb_store_register_node_index is built by
 * the janitor after the declaration commits, so it serves lookups without a
 * manual pdb_graph_store_build().  Off: the next build, however run.
 */
bool   plexaridb_csr_janitor_build_indexes = true;

/*
 * plexaridb.csr_fold_threshold — pending delta entries at which the
 * janitor runs a minor fold (the policy over the incremental fold).
 * The default is 5% of the default delta (plexaridb.delta_capacity):
 * a minor fold costs O(delta), not O(base), so folding early is cheap,
 * and staying clear of overflow keeps reads on the CSR fast path.  Minor
 * folds run only with plexaridb.segmented_store on.  0 disables
 * auto-fold.  Entries, not edges: one edge stages two.
 */
int plexaridb_csr_fold_threshold = 50000;
int plexaridb_csr_rebuild_min_entries = 10000;
int    plexaridb_csr_janitor_interval_ms = 1000;
char  *plexaridb_csr_janitor_database    = NULL;
extern char *plexaridb_store_directory;   /* defined in graph_store.c */
extern bool  plexaridb_csr_wal_enabled;   /* defined in graph_store.c */

/*
 * Testing only: hold a one-shot janitor at one point of its pass, so a test
 * can put a DROP DATABASE of its database there
 * (test/tap/t/021_janitor_follows_store.pl):
 *   connect  before the worker connects to its database: it waits until
 *            some backend waits on a database object's lock, ten seconds
 *            at most;
 *   lock     after the worker connects, before it takes its database's
 *            lock: it waits until another process holds or awaits that
 *            lock, ten seconds at most;
 *   pass     after the worker has connected and holds its database, before
 *            any work: it waits thirty seconds, ending early on an interrupt.
 * Each logs the database's OID when it begins.  Read from the
 * configuration file, as the worker reads every setting.
 */
enum
{
    JANITOR_DEBUG_PAUSE_OFF,
    JANITOR_DEBUG_PAUSE_CONNECT,
    JANITOR_DEBUG_PAUSE_LOCK,
    JANITOR_DEBUG_PAUSE_PASS
};

static const struct config_enum_entry janitor_debug_pause_options[] = {
    {"off", JANITOR_DEBUG_PAUSE_OFF, false},
    {"connect", JANITOR_DEBUG_PAUSE_CONNECT, false},
    {"lock", JANITOR_DEBUG_PAUSE_LOCK, false},
    {"pass", JANITOR_DEBUG_PAUSE_PASS, false},
    {NULL, 0, false}
};

static int janitor_debug_pause = JANITOR_DEBUG_PAUSE_OFF;

/* ============================================================================
 * Signal handling — same pattern as the WAL apply worker.
 * ============================================================================ */

static volatile sig_atomic_t janitor_got_sigterm = false;
static volatile sig_atomic_t janitor_got_sighup  = false;

static void
pdb_csr_janitor_sigterm(SIGNAL_ARGS)
{
    int save_errno = errno;
    janitor_got_sigterm = true;
    SetLatch(MyLatch);
    errno = save_errno;
}

static void
pdb_csr_janitor_sighup(SIGNAL_ARGS)
{
    int save_errno = errno;
    janitor_got_sighup = true;
    SetLatch(MyLatch);
    errno = save_errno;
}

/* The debug pause at one point (plexaridb.debug_janitor_pause). */
static void
janitor_debug_pause_at(int point, Oid dboid)
{
    const struct config_enum_entry *o = janitor_debug_pause_options;
    int     waited;
    bool    found = false;

    if (likely(janitor_debug_pause != point))
        return;
    while (o->name != NULL && o->val != point)
        o++;
    elog(LOG, "plexaridb.debug_janitor_pause: holding the janitor for database %u at %s",
         dboid, o->name);
    for (waited = 0; waited < (point == JANITOR_DEBUG_PAUSE_PASS ? 30000 : 10000);
         waited += 10)
    {
        if (point == JANITOR_DEBUG_PAUSE_CONNECT)
        {
            uint32  i;
            uint32  want = PG_WAIT_LOCK | LOCKTAG_OBJECT;

            for (i = 0; i < ProcGlobal->allProcCount && !found; i++)
            {
                PGPROC *p = &ProcGlobal->allProcs[i];

                found = p != MyProc && p->pid != 0 && p->wait_event_info == want;
            }
        }
        else if (point == JANITOR_DEBUG_PAUSE_LOCK)
        {
            /* the worker's own attempt, made and given back until it fails */
            LOCKTAG tag;

            SET_LOCKTAG_OBJECT(tag, InvalidOid, DatabaseRelationId, dboid, 0);
            if (LockAcquire(&tag, RowExclusiveLock, true, true) == LOCKACQUIRE_NOT_AVAIL)
                found = true;
            else
                LockRelease(&tag, RowExclusiveLock, true);
        }
        if (found)
            break;
        (void) WaitLatch(MyLatch, WL_LATCH_SET | WL_TIMEOUT | WL_EXIT_ON_PM_DEATH, 10,
                         WAIT_EVENT_PG_SLEEP);
        ResetLatch(MyLatch);
        CHECK_FOR_INTERRUPTS();
    }
    elog(LOG, "plexaridb.debug_janitor_pause: released at %s%s", o->name,
         found ? (point == JANITOR_DEBUG_PAUSE_CONNECT
                  ? " (a backend waits on an object lock)"
                  : " (another process holds or awaits the database's lock)") : "");
}

/* ============================================================================
 * Rebuild step — called when graph_store_is_stale() returns true.
 *
 * Runs SELECT pdb_graph_store_build() in its own transaction. PG_TRY/PG_CATCH
 * around the build so a transient failure (lock contention, OOM, transient
 * I/O error) doesn't crash the worker: it is logged, and the next pass
 * builds if the store is still stale.  A TRUNCATE that stopped the build
 * leaves a store that is not.
 * ============================================================================ */
static void
pdb_csr_janitor_run_rebuild(void)
{
    ereport(LOG,
            (errmsg("pdb_csr_janitor: CSR stale (dropped=%lld since last build); "
                    "rebuilding",
                    (long long) graph_store_dropped_count())));

    PG_TRY();
    {
        StartTransactionCommand();
        SPI_connect();
        PushActiveSnapshot(GetTransactionSnapshot());

        /* Schema-qualified: the worker's default search_path does not
         * include the plexaridb schema. */
        SPI_execute("SELECT plexaridb.pdb_graph_store_build()", false, 0);

        PopActiveSnapshot();
        SPI_finish();
        CommitTransactionCommand();

        ereport(LOG,
                (errmsg("pdb_csr_janitor: CSR rebuild complete")));
    }
    PG_CATCH();
    {
        EmitErrorReport();
        FlushErrorState();
        AbortCurrentTransaction();
        ereport(WARNING, (errmsg("pdb_csr_janitor: CSR rebuild failed; "
                                 "it runs again when something next calls for one"),
                          errhint("Run SELECT pdb_graph_store_build() to build the store now.")));
    }
    PG_END_TRY();
}

/*
 * Builds the store when a declared node index is not in it: the note a
 * declaration left at commit, taken once, and a build only when the registry
 * still names an index the mapped store does not hold (a manual build since
 * the declaration leaves nothing to do).  An index the build cannot capture
 * -- a key whose kind does not settle -- is not retried until the next
 * declaration.
 *
 * An index row whose property has no row in pdb_store_node_columns can
 * never come online: the build writes pairs only for a typed column.  Such
 * a row is left by a direct write to the registry or by a restore that lost
 * the column's row; it starts no build, and the pass that finds it says so
 * once in the server log (SHOW INDEXES reports it FAILED).
 */
static void
pdb_csr_janitor_run_index_build(void)
{
    bool        offline = false;
    int64       orphans = 0;

    PG_TRY();
    {
        StartTransactionCommand();
        SPI_connect();
        PushActiveSnapshot(GetTransactionSnapshot());
        if (SPI_execute("SELECT EXISTS (SELECT 1 FROM plexaridb.pdb_store_node_indexes i "
                        "  JOIN plexaridb.pdb_store_node_columns c "
                        "    ON c.node_type = i.node_type AND c.prop_key = i.prop_key "
                        "  WHERE NOT plexaridb.pdb_store_node_index_online(i.node_type, i.prop_key)), "
                        "(SELECT count(*) FROM plexaridb.pdb_store_node_indexes i "
                        "  WHERE NOT EXISTS (SELECT 1 FROM plexaridb.pdb_store_node_columns c "
                        "    WHERE c.node_type = i.node_type AND c.prop_key = i.prop_key))",
                        true, 1) == SPI_OK_SELECT && SPI_processed == 1)
        {
            bool    isnull;
            Datum   d = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull);

            offline = !isnull && DatumGetBool(d);
            d = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2, &isnull);
            orphans = isnull ? 0 : DatumGetInt64(d);
        }
        PopActiveSnapshot();
        SPI_finish();
        CommitTransactionCommand();
    }
    PG_CATCH();
    {
        EmitErrorReport();
        FlushErrorState();
        AbortCurrentTransaction();
        offline = false;
        orphans = 0;
    }
    PG_END_TRY();
    if (orphans > 0)
        ereport(WARNING,
                (errmsg("pdb_csr_janitor: %lld declared node index(es) name a property "
                        "with no typed column; not built",
                        (long long) orphans),
                 errhint("SHOW INDEXES lists them as FAILED.  Drop the index, or register "
                         "the column with pdb_store_register_node_column().")));
    if (offline)
    {
        ereport(LOG,
                (errmsg("pdb_csr_janitor: a declared node index is not in the store; building")));
        pdb_csr_janitor_run_rebuild();
    }
}

/*
 * Applies every registered graph's logged changes, in its own transaction,
 * each graph as its owner (pdb_mapped_refresh_isolated).  When a graph
 * failed or waits out its back-off, or the job failed, the note goes back, so
 * the launcher's next scan tries again.
 */
static void
pdb_csr_janitor_run_mapped_graph(void)
{
    PG_TRY();
    {
        bool        again;

        StartTransactionCommand();
        PushActiveSnapshot(GetTransactionSnapshot());
        again = pdb_mapped_refresh_isolated(0, NULL);
        PopActiveSnapshot();
        CommitTransactionCommand();
        if (again)
            graph_store_mapped_graph_note_again();
    }
    PG_CATCH();
    {
        MemoryContext cxt = MemoryContextSwitchTo(TopMemoryContext);
        ErrorData  *edata = CopyErrorData();

        MemoryContextSwitchTo(cxt);
        FlushErrorState();
        AbortCurrentTransaction();
        graph_store_mapped_graph_note_again();
        if (pdb_error_never_swallowed(edata->sqlerrcode))
            ReThrowError(edata);
        ereport(WARNING,
                (errmsg("pdb_csr_janitor: mapped refresh failed; will retry next cycle: %s",
                        edata->message)));
        FreeErrorData(edata);
    }
    PG_END_TRY();
}

/*
 * pdb_csr_janitor_run_fold — runs one minor fold, which writes the
 * committed delta as one fold segment beside the base.
 *
 * Returns true when the fold reports GS_FOLD_PUB_CAP: all four segment
 * files exist, and only a full build can take the delta, which the CALLER
 * runs (run_rebuild manages its own transaction, so it cannot be invoked
 * from inside this one).  INELIGIBLE is a quiet LOG-and-skip: the janitor
 * may be pointed at a database where folding legitimately does not apply
 * (multi-graph, store not built) and a policy loop must not spam WARNINGs
 * about it.
 */
static bool
pdb_csr_janitor_run_fold(void)
{
    bool escalate = false;

    PG_TRY();
    {
        int64       folded = 0;
        const char *why = NULL;
        GsFoldStatus_pub st;

        StartTransactionCommand();
        PushActiveSnapshot(GetTransactionSnapshot());

        /* The worker connects with the default search_path; the fold's
         * eligibility check queries pdb_graphs unqualified. LOCAL, so it
         * dies with this transaction.  No public: this worker runs as the
         * bootstrap superuser, and the check's count(*) would resolve a
         * public.count(*) aggregate ahead of the catalog's. */
        SPI_connect();
        SPI_execute("SET LOCAL search_path = plexaridb, pg_catalog, pg_temp",
                    false, 0);
        SPI_finish();

        st = graph_store_minor_fold_for_janitor(&folded, &why);

        PopActiveSnapshot();
        CommitTransactionCommand();

        switch (st)
        {
            case GS_FOLD_PUB_OK:
                ereport(LOG,
                        (errmsg("pdb_csr_janitor: minor fold consumed "
                                "%lld delta entries", (long long) folded)));
                break;
            case GS_FOLD_PUB_CAP:
                escalate = true;
                ereport(LOG,
                        (errmsg("pdb_csr_janitor: segment cap reached; "
                                "escalating to full build")));
                break;
            case GS_FOLD_PUB_INELIGIBLE:
                ereport(LOG,
                        (errmsg("pdb_csr_janitor: fold skipped: %s",
                                why ? why : "ineligible")));
                break;
            case GS_FOLD_PUB_NOTHING:
                break;
        }
    }
    PG_CATCH();
    {
        EmitErrorReport();
        FlushErrorState();
        AbortCurrentTransaction();
        ereport(WARNING,
                (errmsg("pdb_csr_janitor: minor fold failed; "
                        "will retry next cycle")));
    }
    PG_END_TRY();

    return escalate;
}

/*
 * pdb_csr_janitor_run_reclaim — scan pg_database, reclaim delta slots whose
 * db_oid no longer exists.  Called every RECLAIM_TICKS_PER_SCAN (60)
 * cycles, once a minute at the default 1 s poll interval, so the cost of
 * the SPI query doesn't dominate the loop.
 *
 * Idempotent and cheap when no DBs were dropped: a single SELECT from
 * pg_database (microseconds) plus a registry-lock scan of ~16 slots.
 */
static void
pdb_csr_janitor_run_reclaim(void)
{
    PG_TRY();
    {
        int32 reclaimed;

        StartTransactionCommand();
        SPI_connect();
        PushActiveSnapshot(GetTransactionSnapshot());

        reclaimed = graph_store_reclaim_orphaned_slots();
        /* and this database's projection slots whose files are gone, so an
         * orphan does not count against its creator's share */
        reclaimed += projection_store_reclaim_orphaned_slots();

        PopActiveSnapshot();
        SPI_finish();
        CommitTransactionCommand();

        if (reclaimed > 0)
            ereport(LOG,
                    (errmsg("pdb_csr_janitor: reclaimed %d orphaned slot(s)",
                            reclaimed)));
    }
    PG_CATCH();
    {
        EmitErrorReport();
        FlushErrorState();
        AbortCurrentTransaction();
        ereport(WARNING,
                (errmsg("pdb_csr_janitor: slot reclamation failed; "
                        "will retry next cycle")));
    }
    PG_END_TRY();
}

/*
 * pdb_csr_janitor_run_compact — merge the count store's insert-only rows:
 * the label-count deltas into their base, and the node-epoch writer rows
 * the last build's stamp no longer needs (pdb_count_store_compact).  At
 * READ COMMITTED, in its own transaction, at the reclamation cadence:
 * between builds they grow by a row per writing transaction.
 */
static void
pdb_csr_janitor_run_compact(void)
{
    PG_TRY();
    {
        StartTransactionCommand();
        SPI_connect();
        PushActiveSnapshot(GetTransactionSnapshot());
        if (SPI_execute("SELECT plexaridb.pdb_count_store_compact()", false, 0) == SPI_OK_SELECT)
            graph_store_count_deltas_compacted();
        PopActiveSnapshot();
        SPI_finish();
        CommitTransactionCommand();
    }
    PG_CATCH();
    {
        EmitErrorReport();
        FlushErrorState();
        AbortCurrentTransaction();
        ereport(WARNING,
                (errmsg("pdb_csr_janitor: count store compaction failed; "
                        "will retry next cycle")));
    }
    PG_END_TRY();
}

/*
 * pdb_csr_janitor_run_park_sweep -- empty the graph restore park when
 * nothing has written to it for a day (_pdb_graph_dump_park_sweep): a
 * restore through pdb_graph_dump that stopped before its end row leaves
 * its rows there.  In its own transaction, at the reclamation cadence.
 */
static void
pdb_csr_janitor_run_park_sweep(void)
{
    PG_TRY();
    {
        StartTransactionCommand();
        SPI_connect();
        PushActiveSnapshot(GetTransactionSnapshot());
        SPI_execute("SELECT plexaridb._pdb_graph_dump_park_sweep()", false, 0);
        PopActiveSnapshot();
        SPI_finish();
        CommitTransactionCommand();
    }
    PG_CATCH();
    {
        MemoryContext cxt = MemoryContextSwitchTo(TopMemoryContext);
        ErrorData  *edata = CopyErrorData();

        MemoryContextSwitchTo(cxt);
        FlushErrorState();
        AbortCurrentTransaction();
        if (pdb_error_never_swallowed(edata->sqlerrcode))
            ReThrowError(edata);
        ereport(WARNING,
                (errmsg("pdb_csr_janitor: the graph restore park sweep failed; "
                        "will retry next cycle: %s", edata->message)));
        FreeErrorData(edata);
    }
    PG_END_TRY();
}

/* ============================================================================
 * Worker main — one instance per database in plexaridb.csr_janitor_database.
 * ============================================================================ */

PGDLLEXPORT void pdb_csr_janitor_main(Datum main_arg);
PGDLLEXPORT void pdb_csr_janitor_launcher_main(Datum main_arg);

/* Does the database this worker is connected to hold the extension? */
static bool
pdb_csr_janitor_db_has_extension(void)
{
    bool has = false;

    SetCurrentStatementStartTimestamp();
    StartTransactionCommand();
    PushActiveSnapshot(GetTransactionSnapshot());
    if (SPI_connect() == SPI_OK_CONNECT)
    {
        if (SPI_execute("SELECT 1 FROM pg_catalog.pg_extension WHERE extname = 'plexaridb'",
                        true, 1) == SPI_OK_SELECT)
            has = SPI_processed > 0;
        SPI_finish();
    }
    PopActiveSnapshot();
    CommitTransactionCommand();
    return has;
}

/* ============================================================================
 * The launcher: with plexaridb.csr_janitor_database = '*' (the
 * default) one launcher runs, connected to no database (shared catalogs
 * only, the way the autovacuum launcher runs), and every
 * plexaridb.csr_janitor_interval_ms reads the delta pool for a slot that
 * needs a pass: stale, or past the fold threshold.  For each it starts a
 * one-shot janitor in that database -- named through a pg_database scan --
 * that does the pass and exits.  Nothing stays connected to a database
 * between passes, so DROP DATABASE keeps working: a resident janitor would
 * be "another user" of every database with a store, and DROP DATABASE
 * would refuse.
 *
 * The launcher takes no lock on a database.  InitPostgres takes the
 * database object's lock (RowExclusive) to connect, and a request queues
 * behind a conflicting waiter: a janitor connecting while a DROP DATABASE
 * waits on a lock the launcher held would queue behind the DROP, the DROP
 * would wait for the launcher, and the launcher for the janitor to exit --
 * a ring the deadlock detector cannot see (the launcher polls; it waits on
 * no lock), ended only by the DROP's lock_timeout, or never.  So the lock
 * is the janitor's own, taken after it connects (by OID, so a rename
 * cannot send it elsewhere) as a session lock without waiting: a DROP or
 * ALTER that holds or awaits it means the database is going or changing,
 * and the janitor exits before any work and leaves the slot to the
 * launcher's back-off.  Holding it, the janitor waits on nothing a DROP
 * holds, and a DROP that arrives during the pass waits for the pass
 * instead of failing on the janitor's connection.  The lock is let go on
 * every exit (before_shmem_exit).  The janitor takes SIGTERM as a backend
 * does (die), so pg_terminate_backend and a shutdown end a pass at its next
 * interrupt check; a DROP DATABASE ... WITH (FORCE) takes the database's
 * lock before it signals anyone, so it waits for the pass as a plain DROP
 * does.  scripts/check-janitor-launcher-locks.sh holds the launcher to
 * taking no database lock.
 *
 * The default watches every database: a janitor bound to one named
 * database leaves a store anywhere else without a rebuild after an
 * overflow, dropped and refusing writes.  A janitor for a database whose
 * slot names no extension exits at once; the launcher retries that
 * database with a growing delay (ten seconds, doubling to five minutes)
 * while its slot still asks for a pass -- and the same delay follows a
 * pass it could not start (no free worker slot), each attempt logged
 * with the next delay.
 *
 * Finished passes are reaped on every tick, whether or not the janitor is
 * enabled: a pass that ends after plexaridb.csr_janitor_enabled goes off
 * would otherwise keep its handle, and its database would get no pass
 * until the setting came back on or the launcher restarted.
 * ============================================================================ */

#define JANITOR_LAUNCHER_MAX_DBS      256
#define JANITOR_LAUNCHER_RETRY_MS     10000
#define JANITOR_LAUNCHER_RETRY_MAX_MS 300000
#define JANITOR_LAUNCHER_RECLAIM_MS   60000

typedef struct JanitorChild
{
    Oid                      dboid;
    BackgroundWorkerHandle  *handle;    /* the running pass, or NULL */
    bool                     warned;    /* the worker-slot warning, once a database */
    TimestampTz              not_before; /* next attempt after a pass left work */
    int                      retry_ms;
} JanitorChild;

typedef struct JanitorDb
{
    Oid   oid;
    bool  allowconn;
    char  name[NAMEDATALEN];
} JanitorDb;

static JanitorChild janitor_children[JANITOR_LAUNCHER_MAX_DBS];
static int          janitor_child_count = 0;
static TimestampTz  janitor_last_reclaim = 0;

static JanitorChild *
janitor_child_find(Oid dboid)
{
    int i;

    for (i = 0; i < janitor_child_count; i++)
        if (janitor_children[i].dboid == dboid)
            return &janitor_children[i];
    return NULL;
}

/* pg_database, read as a heap scan: the launcher has no database, so no
 * SPI; the shared catalog is readable from a transaction all the same. */
static int
janitor_launcher_databases(JanitorDb *out, int max)
{
    Relation      rel;
    TableScanDesc scan;
    HeapTuple     tup;
    int           n = 0;

    SetCurrentStatementStartTimestamp();
    StartTransactionCommand();
    (void) GetTransactionSnapshot();
    rel  = table_open(DatabaseRelationId, AccessShareLock);
    scan = table_beginscan_catalog(rel, 0, NULL);
    while (n < max && HeapTupleIsValid(tup = heap_getnext(scan, ForwardScanDirection)))
    {
        Form_pg_database db = (Form_pg_database) GETSTRUCT(tup);

        out[n].oid       = db->oid;
        out[n].allowconn = db->datallowconn && !db->datistemplate;
        strlcpy(out[n].name, NameStr(db->datname), NAMEDATALEN);
        n++;
    }
    heap_endscan(scan);
    table_close(rel, AccessShareLock);
    CommitTransactionCommand();
    return n;
}

/* The next attempt at a database waits the child's delay, which doubles up
 * to five minutes; returns the delay it set. */
static int
janitor_child_back_off(JanitorChild *child, TimestampTz now)
{
    int delay = child->retry_ms;

    child->not_before = TimestampTzPlusMilliseconds(now, delay);
    child->retry_ms   = Min(child->retry_ms * 2, JANITOR_LAUNCHER_RETRY_MAX_MS);
    return delay;
}

/* A pass ended: drop the handle.  If the slot still asks for a pass -- the
 * database holds no extension, a DROP or ALTER held its lock, or the build
 * failed -- back off before the next one. */
static void
janitor_child_reap(JanitorChild *child, bool still_wanted, TimestampTz now)
{
    pfree(child->handle);
    child->handle = NULL;
    if (still_wanted)
        (void) janitor_child_back_off(child, now);
    else
    {
        child->not_before = 0;
        child->retry_ms   = JANITOR_LAUNCHER_RETRY_MS;
    }
}

/* Passes that ended since the last tick.  `wanted` names the databases
 * whose slots still ask for a pass (NULL with nw 0 when the janitor is
 * off: nothing is retried, only released). */
static void
janitor_launcher_reap(const Oid *wanted, int32 nw, TimestampTz now)
{
    int i;

    for (i = 0; i < janitor_child_count; i++)
    {
        JanitorChild *child = &janitor_children[i];
        pid_t         pid;
        bool          still_wanted = false;
        int32         w;

        if (child->handle == NULL ||
            GetBackgroundWorkerPid(child->handle, &pid) != BGWH_STOPPED)
            continue;
        for (w = 0; w < nw; w++)
            if (wanted[w] == child->dboid)
                still_wanted = true;
        janitor_child_reap(child, still_wanted, now);
    }
}

static void
janitor_launcher_start(JanitorChild *child, const char *dbname)
{
    BackgroundWorker        worker;
    BackgroundWorkerHandle *handle = NULL;

    /* No lock on the database here: the janitor takes its own once it has
     * connected (see the launcher's comment above). */
    memset(&worker, 0, sizeof(worker));
    worker.bgw_flags        = BGWORKER_SHMEM_ACCESS | BGWORKER_BACKEND_DATABASE_CONNECTION;
    worker.bgw_start_time   = BgWorkerStart_RecoveryFinished;
    worker.bgw_restart_time = BGW_NEVER_RESTART;    /* one pass; the launcher decides the next */
    worker.bgw_main_arg     = BoolGetDatum(true);   /* launched: one pass, then exit */
    worker.bgw_notify_pid   = MyProcPid;
    snprintf(worker.bgw_library_name,  BGW_MAXLEN, "plexaridb");
    snprintf(worker.bgw_function_name, BGW_MAXLEN, "pdb_csr_janitor_main");
    snprintf(worker.bgw_name,          BGW_MAXLEN, "pdb_csr_janitor [%s]", dbname);
    snprintf(worker.bgw_type,          BGW_MAXLEN, "pdb_csr_janitor");
    /* The database's OID, then its name for the log. */
    memcpy(worker.bgw_extra, &child->dboid, sizeof(Oid));
    strlcpy(worker.bgw_extra + sizeof(Oid), dbname, BGW_EXTRALEN - sizeof(Oid));
    if (RegisterDynamicBackgroundWorker(&worker, &handle))
    {
        child->handle = handle;
        child->warned = false;
        return;
    }
    /* No free worker slot: back off as after a pass that left work,
     * instead of asking again every tick. */
    {
        int delay = janitor_child_back_off(child, GetCurrentTimestamp());

        if (!child->warned)
        {
            child->warned = true;
            ereport(WARNING,
                    (errmsg("pdb_csr_janitor: could not start a janitor for database %s: "
                            "no free worker slot (max_worker_processes = %d)",
                            dbname, max_worker_processes),
                     errhint("Raise max_worker_processes, or name the databases to "
                             "maintain in plexaridb.csr_janitor_database.")));
        }
        ereport(LOG,
                (errmsg("pdb_csr_janitor: no free worker slot for database %s; "
                        "next attempt in %d ms", dbname, delay)));
    }
}

/* The projection slots and files of databases and roles that are gone
 * (projection_store_reclaim_dead), in a transaction of their own; an error
 * is reported and the next cycle tries again.  The same transaction
 * reports graph stores whose database is gone, which are never removed
 * here (graph_store_log_orphan_stores). */
static int32
janitor_launcher_reclaim_projections(void)
{
    volatile int32 n = 0;

    PG_TRY();
    {
        SetCurrentStatementStartTimestamp();
        StartTransactionCommand();
        n = projection_store_reclaim_dead();
        graph_store_log_orphan_stores();
        CommitTransactionCommand();
    }
    PG_CATCH();
    {
        EmitErrorReport();
        FlushErrorState();
        AbortCurrentTransaction();
        n = 0;
    }
    PG_END_TRY();
    return n;
}

static void
janitor_launcher_scan(void)
{
    Oid          wanted[JANITOR_LAUNCHER_MAX_DBS];
    int32        nw;
    JanitorDb    dbs[JANITOR_LAUNCHER_MAX_DBS + 1];
    GsSlotSeen   seen[JANITOR_LAUNCHER_MAX_DBS];
    int32        n_seen = 0;
    int          ndb = -1;                  /* pg_database, read on demand */
    TimestampTz  now = GetCurrentTimestamp();
    bool         reclaim_due = (janitor_last_reclaim == 0 ||
                                TimestampDifferenceExceeds(janitor_last_reclaim, now,
                                                           JANITOR_LAUNCHER_RECLAIM_MS));
    int64        fold_at = (plexaridb_segmented_store && plexaridb_csr_fold_threshold > 0)
                           ? plexaridb_csr_fold_threshold : 0;
    int          i;

    nw = graph_store_janitor_candidates(wanted, JANITOR_LAUNCHER_MAX_DBS, fold_at);
    janitor_launcher_reap(wanted, nw, now);

    if (nw == 0 && !reclaim_due)
        return;

    /* The slots before the catalog: a slot freed because its database is
     * not in pg_database must still be the slot that was read before the
     * read (graph_store_slot_snapshot). */
    if (reclaim_due)
        n_seen = graph_store_slot_snapshot(seen, JANITOR_LAUNCHER_MAX_DBS);

    /* One more than the most kept, so a list that does not hold every
     * database is known to be short. */
    ndb = janitor_launcher_databases(dbs, JANITOR_LAUNCHER_MAX_DBS + 1);

    if (reclaim_due && ndb > JANITOR_LAUNCHER_MAX_DBS)
    {
        /* A short list would free the slots of the databases it left out. */
        ereport(LOG,
                (errmsg("pdb_csr_janitor: more than %d databases; slots of dropped databases are "
                        "freed only by their drops",
                        JANITOR_LAUNCHER_MAX_DBS)));
        projection_store_reclaim_forget();
        janitor_last_reclaim = now;
    }
    else if (reclaim_due)
    {
        Oid   live[JANITOR_LAUNCHER_MAX_DBS];
        int32 reclaimed;

        for (i = 0; i < ndb; i++)
            live[i] = dbs[i].oid;
        /* cppcheck-suppress uninitvar ;
         * live holds ndb databases, each set by the loop above, and the call
         * reads no more than ndb. */
        reclaimed = graph_store_reclaim_orphaned_slots_among(seen, n_seen, live, ndb);
        reclaimed += janitor_launcher_reclaim_projections();
        if (reclaimed > 0)
            ereport(LOG,
                    (errmsg("pdb_csr_janitor: reclaimed %d orphaned slot(s)", reclaimed)));
        janitor_last_reclaim = now;
    }
    if (ndb > JANITOR_LAUNCHER_MAX_DBS)
        ndb = JANITOR_LAUNCHER_MAX_DBS;

    for (i = 0; i < nw; i++)
    {
        JanitorChild *child = janitor_child_find(wanted[i]);
        const char   *name = NULL;
        int           d;

        if (child == NULL)
        {
            if (janitor_child_count >= JANITOR_LAUNCHER_MAX_DBS)
                continue;
            child = &janitor_children[janitor_child_count++];
            memset(child, 0, sizeof(*child));
            child->dboid    = wanted[i];
            child->retry_ms = JANITOR_LAUNCHER_RETRY_MS;
        }
        if (child->handle != NULL)
            continue;                       /* a pass is running */
        if (child->not_before != 0 && now < child->not_before)
            continue;                       /* backing off */
        for (d = 0; d < ndb; d++)
            if (dbs[d].oid == wanted[i] && dbs[d].allowconn)
                name = dbs[d].name;
        if (name == NULL)
            continue;                       /* dropped, or connections refused */
        janitor_launcher_start(child, name);
    }
}

void
pdb_csr_janitor_launcher_main(Datum main_arg)
{
    (void) main_arg;
    pqsignal(SIGTERM, pdb_csr_janitor_sigterm);
    pqsignal(SIGHUP,  pdb_csr_janitor_sighup);
    BackgroundWorkerUnblockSignals();
    BackgroundWorkerInitializeConnection(NULL, NULL, 0);
    pdb_worker_pin_search_path();
    ereport(LOG,
            (errmsg("pdb_csr_janitor: launcher started (a one-shot janitor per "
                    "database with a store to maintain; scan every %d ms)",
                    plexaridb_csr_janitor_interval_ms)));
    while (!janitor_got_sigterm)
    {
        int rc;

        if (janitor_got_sighup)
        {
            janitor_got_sighup = false;
            ProcessConfigFile(PGC_SIGHUP);
        }
        if (plexaridb_csr_janitor_enabled && !RecoveryInProgress())
            janitor_launcher_scan();
        else
            janitor_launcher_reap(NULL, 0, GetCurrentTimestamp());  /* release, start nothing */
        rc = WaitLatch(MyLatch, WL_LATCH_SET | WL_TIMEOUT | WL_POSTMASTER_DEATH,
                       plexaridb_csr_janitor_enabled ? plexaridb_csr_janitor_interval_ms : 5000,
                       PG_WAIT_EXTENSION);
        if (rc & WL_POSTMASTER_DEATH)
            proc_exit(1);
        ResetLatch(MyLatch);
        CHECK_FOR_INTERRUPTS();
    }
    ereport(LOG, (errmsg("pdb_csr_janitor: launcher shutting down on SIGTERM")));
}

/* The one-shot janitor's session lock on its database, while held. */
static Oid janitor_locked_db = InvalidOid;

static void
janitor_release_database(int code, Datum arg)
{
    (void) code;
    (void) arg;
    if (OidIsValid(janitor_locked_db))
    {
        UnlockSharedObjectForSession(DatabaseRelationId, janitor_locked_db, 0,
                                     RowExclusiveLock);
        janitor_locked_db = InvalidOid;
    }
    /* a build cut off by a FATAL (die) leaves its unfinished base */
    graph_store_remove_build_tmp();
}

/*
 * The one-shot janitor's hold on its database: the object lock as a session
 * lock, without waiting.  False when a DROP or ALTER holds or awaits it.
 */
static bool
janitor_take_database(void)
{
    LOCKTAG tag;

    janitor_debug_pause_at(JANITOR_DEBUG_PAUSE_LOCK, MyDatabaseId);
    before_shmem_exit(janitor_release_database, (Datum) 0);
    SET_LOCKTAG_OBJECT(tag, InvalidOid, DatabaseRelationId, MyDatabaseId, 0);
    if (LockAcquire(&tag, RowExclusiveLock, true, true) == LOCKACQUIRE_NOT_AVAIL)
        return false;
    janitor_locked_db = MyDatabaseId;
    return true;
}

void
pdb_csr_janitor_main(Datum main_arg)
{
    char db_name[NAMEDATALEN];
    Oid  dboid = InvalidOid;
    bool launched = DatumGetBool(main_arg);

    MyBgworkerEntry->bgw_extra[BGW_EXTRALEN - 1] = '\0';
    if (launched)
    {
        /* the launcher's: the database's OID, then its name */
        memcpy(&dboid, MyBgworkerEntry->bgw_extra, sizeof(Oid));
        strlcpy(db_name, MyBgworkerEntry->bgw_extra + sizeof(Oid), NAMEDATALEN);
    }
    else
        strlcpy(db_name, MyBgworkerEntry->bgw_extra, NAMEDATALEN);

    /* One pass ends on SIGTERM as a backend's statement does, at its next
     * interrupt check; a resident janitor finishes its pass first. */
    pqsignal(SIGTERM, launched ? die : pdb_csr_janitor_sigterm);
    pqsignal(SIGHUP,  pdb_csr_janitor_sighup);
    BackgroundWorkerUnblockSignals();

    if (!plexaridb_csr_janitor_enabled)
    {
        ereport(LOG,
                (errmsg("pdb_csr_janitor: not enabled "
                        "(plexaridb.csr_janitor_enabled = off); exiting")));
        return;
    }

    if (launched)
    {
        janitor_debug_pause_at(JANITOR_DEBUG_PAUSE_CONNECT, dboid);
        BackgroundWorkerInitializeConnectionByOid(dboid, InvalidOid, 0);
        pdb_worker_pin_search_path();
    }
    else
    {
        BackgroundWorkerInitializeConnection(db_name, NULL, 0);
        pdb_worker_pin_search_path();
    }

    /* a worker the launcher started for a database it found in
     * pg_database serves only a database that holds the extension; any
     * other exits quietly, and the launcher's next scan starts it again
     * (cheap: one catalog read a minute) so an extension created later is
     * picked up without configuration. */
    if (launched)
    {
        /* One pass: the launcher started this worker because the slot asked
         * for one.  The database's lock first, before any work. */
        if (!janitor_take_database())
        {
            ereport(LOG,
                    (errmsg("pdb_csr_janitor: database %s is being dropped or altered; "
                            "no pass", db_name)));
            return;
        }
        if (!pdb_csr_janitor_db_has_extension())
        {
            ereport(DEBUG1,
                    (errmsg("pdb_csr_janitor: database %s has no plexaridb extension; exiting",
                            db_name)));
            return;
        }
        janitor_debug_pause_at(JANITOR_DEBUG_PAUSE_PASS, MyDatabaseId);
        if (!RecoveryInProgress())
        {
            if (plexaridb_segmented_store &&
                plexaridb_csr_fold_threshold > 0 &&
                graph_store_delta_count() >= plexaridb_csr_fold_threshold &&
                pdb_csr_janitor_run_fold())
                pdb_csr_janitor_run_rebuild();
            if (graph_store_is_stale() || graph_store_outgrown())
                pdb_csr_janitor_run_rebuild();
            if (plexaridb_csr_janitor_build_indexes && graph_store_index_take_pending())
                pdb_csr_janitor_run_index_build();
            if (plexaridb_mapped_auto_refresh && graph_store_mapped_graph_take_pending())
                pdb_csr_janitor_run_mapped_graph();
        }
        ereport(DEBUG1,
                (errmsg("pdb_csr_janitor: pass over database %s done; exiting", db_name)));
        return;
    }

    ereport(LOG,
            (errmsg("pdb_csr_janitor: started (db=%s interval=%d ms)",
                    db_name, plexaridb_csr_janitor_interval_ms)));

    {
    int reclaim_tick = 0;
    /* Run reclamation every RECLAIM_TICKS_PER_SCAN cycles. At the default
     * 1000ms poll interval this is once per minute, which keeps SPI
     * traffic to pg_database minimal even on busy clusters. */
#define RECLAIM_TICKS_PER_SCAN 60

    while (!janitor_got_sigterm)
    {
        int  rc;
        int  sleep_ms;

        if (janitor_got_sighup)
        {
            janitor_got_sighup = false;
            ProcessConfigFile(PGC_SIGHUP);
        }

        /* Quick exit if disabled at runtime — the loop still checks
         * the GUC so a SIGHUP that flips it back on will resume work. */
        if (!plexaridb_csr_janitor_enabled)
        {
            /* Stay alive but idle — sleep a long-ish interval. */
            sleep_ms = 5000;
        }
        else if (RecoveryInProgress())
        {
            /* Hot standby: no transaction writes here, so the delta
             * can't overflow, and a build could not write a base anyway.
             * Sleep at the configured interval and check again. */
            sleep_ms = plexaridb_csr_janitor_interval_ms;
        }
        else
        {
            /* The work: a build, in its own transaction, when the delta
             * has overflowed or reached the size of the base.
             * graph_store_is_stale reads a flag in shared memory and takes
             * no lock. */
            /* With segments on, a minor fold runs early, at
             * plexaridb.csr_fold_threshold delta entries, so the delta
             * seldom overflows and reads keep using the store.  The
             * build below still covers whatever a fold cannot take. */
            if (plexaridb_segmented_store &&
                plexaridb_csr_fold_threshold > 0 &&
                graph_store_delta_count() >= plexaridb_csr_fold_threshold)
            {
                if (pdb_csr_janitor_run_fold())
                    pdb_csr_janitor_run_rebuild();  /* four segments: build */
            }

            if (graph_store_is_stale() || graph_store_outgrown())
                pdb_csr_janitor_run_rebuild();
            if (plexaridb_csr_janitor_build_indexes && graph_store_index_take_pending())
                pdb_csr_janitor_run_index_build();

            /* Periodic slot reclamation: scan pg_database for delta
             * slots whose database was dropped while the slot was bound.
             * It uses SPI, so it runs once every RECLAIM_TICKS_PER_SCAN
             * cycles rather than every cycle. */
            if (++reclaim_tick >= RECLAIM_TICKS_PER_SCAN)
            {
                reclaim_tick = 0;
                pdb_csr_janitor_run_reclaim();
                pdb_csr_janitor_run_compact();
                pdb_csr_janitor_run_park_sweep();
            }

            sleep_ms = plexaridb_csr_janitor_interval_ms;
        }

        rc = WaitLatch(MyLatch,
                       WL_LATCH_SET | WL_TIMEOUT | WL_POSTMASTER_DEATH,
                       sleep_ms,
                       PG_WAIT_EXTENSION);

        if (rc & WL_POSTMASTER_DEATH)
            proc_exit(1);

        ResetLatch(MyLatch);

        CHECK_FOR_INTERRUPTS();
    }
    }  /* close reclaim_tick scope */

    ereport(LOG,
            (errmsg("pdb_csr_janitor: shutting down on SIGTERM")));
}

/* ============================================================================
 * Registration helpers — called from plexaridb.c _PG_init.
 * ============================================================================ */

void pdb_csr_janitor_register_gucs(void);
void pdb_csr_janitor_register_worker(void);

/*
 * GUC range check for interval_ms — clamp to a reasonable window so
 * customers can't accidentally set 0 (busy loop) or 24h (defeating
 * the point of having a janitor).
 */
static bool
pdb_csr_janitor_check_interval(int *newval, void **extra, GucSource source)
{
    (void) extra;
    (void) source;
    if (*newval < 100)
    {
        GUC_check_errdetail("plexaridb.csr_janitor_interval_ms must be at least 100");
        return false;
    }
    if (*newval > 60000)
    {
        GUC_check_errdetail("plexaridb.csr_janitor_interval_ms must be at most 60000");
        return false;
    }
    return true;
}

void
pdb_csr_janitor_register_gucs(void)
{
    DefineCustomBoolVariable(
        "plexaridb.mapped_auto_refresh",
        "The janitor applies registered graphs' logged changes after a write commits.",
        "When ON, a change to a source table with change-log triggers reaches its "
        "registered graph within about a janitor interval, with no call to "
        "pdb_mapped_graph_refresh_incremental(). It does not read your own "
        "writes: a read right after a commit can precede the refresh. Default off.",
        &plexaridb_mapped_auto_refresh,
        false,
        PGC_SIGHUP,
        0, NULL, NULL, NULL);

    DefineCustomBoolVariable(
        "plexaridb.csr_janitor_build_indexes",
        "The janitor builds the store after a node index is declared.",
        "When ON (default), an index declared by CREATE INDEX, a uniqueness "
        "constraint or pdb_store_register_node_index is built by the janitor "
        "about a janitor interval after the declaration commits, and serves "
        "lookups from then on; SHOW INDEXES reports it POPULATING until then. "
        "When OFF, or with the janitor off, it waits for the next "
        "pdb_graph_store_build().",
        &plexaridb_csr_janitor_build_indexes,
        true,
        PGC_SIGHUP,
        0, NULL, NULL, NULL);

    DefineCustomBoolVariable(
        "plexaridb.csr_janitor_enabled",
        "Enable the CSR janitor background worker.",
        "When ON (default), a background worker polls graph_store_is_stale() "
        "every plexaridb.csr_janitor_interval_ms and runs pdb_graph_store_build() "
        "if the in-memory CSR delta has overflowed. This keeps CSR-aware "
        "algorithms on the fast path under sustained writes without requiring "
        "logical replication (plexaridb.wal_apply_enabled). Set OFF to run "
        "rebuilds via cron or the WAL-apply worker only.",
        &plexaridb_csr_janitor_enabled,
        true,
        PGC_SIGHUP,
        0, NULL, NULL, NULL);

    DefineCustomEnumVariable(
        "plexaridb.debug_janitor_pause",
        "Testing only: hold a one-shot janitor at one point of its pass.",
        "connect holds the janitor before it connects to its database, until "
        "some backend waits on a database object's lock (ten seconds at most); "
        "lock holds it after it connects, until another process holds or awaits "
        "its database's lock (ten seconds at most); pass holds it after it "
        "connects and holds its database, thirty seconds or until it is "
        "interrupted.",
        &janitor_debug_pause,
        JANITOR_DEBUG_PAUSE_OFF, janitor_debug_pause_options,
        PGC_SIGHUP,
        GUC_NO_SHOW_ALL | GUC_NOT_IN_SAMPLE,
        NULL, NULL, NULL);

    DefineCustomIntVariable(
        "plexaridb.csr_janitor_interval_ms",
        "Janitor poll interval in milliseconds.",
        "How often to check graph_store_is_stale() and rebuild if needed. "
        "Lower = faster recovery from delta overflow but more CPU; higher = "
        "longer SPI fallback window after overflow. Clamped to [100, 60000].",
        &plexaridb_csr_janitor_interval_ms,
        1000,
        100, 60000,
        PGC_SIGHUP,
        0,
        pdb_csr_janitor_check_interval,
        NULL, NULL);

    /*
     * PGC_POSTMASTER, so this registration MUST stay inside the
     * shared_preload_libraries gate its caller applies: PG rejects
     * PGC_POSTMASTER registrations made after startup with a FATAL, which
     * takes out the connection rather than degrading.
     */
    DefineCustomStringVariable(
        "plexaridb.store_directory",
        "Directory holding CSR snapshot files.",
        "Empty (default) means <data_directory>/pdb_csr. Was hardcoded to "
        "/tmp, where systemd-tmpfiles may delete a live store -- making the "
        "graph read as EMPTY while pdb_edges is unchanged, with no error and "
        "no janitor recovery. Requires a restart: backends map the store at "
        "startup, and a mid-session change would leave different backends "
        "reading different files.",
        &plexaridb_store_directory,
        "",
        PGC_POSTMASTER,
        0, NULL, NULL, NULL);

    DefineCustomBoolVariable(
        "plexaridb.csr_wal_enabled",
        "Emit WAL records and journal entries for CSR delta mutations.",
        "ON by default: the store holds the edge topology, and its "
        "journal and WAL records are the only copy of a write until "
        "compaction. The access method refuses to write with this off. "
        "SIGHUP-scoped: it can be toggled with a config reload, but not "
        "per-session, because a mixture of backends logging and not logging "
        "would produce a WAL stream that does not describe the delta.",
        &plexaridb_csr_wal_enabled,
        true,
        PGC_SIGHUP,
        0, NULL, NULL, NULL);

    /*
     * The journal's segment size and retention.  The journal is the
     * store's half of backup and point-in-time recovery, in tandem with
     * the heap's WAL.  The active journal rolls into a retained segment
     * past segment_mb; segments below the live base's position are pruned
     * once they exceed keep_mb, oldest first. keep_mb is sized the way
     * wal_keep_size is: a base backup older than the retained history
     * cannot be brought forward and the store rebuilds from the heap
     * instead (or, when the store is authoritative, refuses).
     */
    DefineCustomIntVariable(
        "plexaridb.csr_journal_segment_mb",
        "Size at which the CSR journal's active file rolls into a retained segment (MB).",
        NULL,
        &plexaridb_csr_journal_segment_mb,
        64, 1, 4096,
        PGC_SIGHUP,
        0, NULL, NULL, NULL);

    /*
     * Redo writes the store's journal entries and property bytes without a
     * flush per record, and flushes them at this cadence (and when a
     * restartpoint begins, before a segment roll and at the end of
     * recovery).  A restart checks at most one interval's entries.
     */
    DefineCustomIntVariable(
        "plexaridb.csr_redo_flush_records",
        "Journal entries redo writes between flushes of the CSR journal and blob logs.",
        "A standby's restart after a crash checks the bytes of at most this many "
        "entries.",
        &plexaridb_csr_redo_flush_records,
        10000, 1, INT_MAX,
        PGC_SIGHUP,
        0, NULL, NULL, NULL);

    DefineCustomIntVariable(
        "plexaridb.csr_redo_flush_ms",
        "Longest interval between redo's flushes of the CSR journal and blob logs.",
        NULL,
        &plexaridb_csr_redo_flush_ms,
        1000, 1, INT_MAX,
        PGC_SIGHUP,
        GUC_UNIT_MS, NULL, NULL, NULL);

    DefineCustomIntVariable(
        "plexaridb.csr_journal_keep_mb",
        "Retained CSR journal history kept below the live base's position (MB).",
        "Segments the live base no longer needs are deleted oldest-first once "
        "their total exceeds this. Size it to cover the interval between base "
        "backups, the way wal_keep_size covers the interval between WAL "
        "archives: a base backup older than the retained history cannot be "
        "brought forward.",
        &plexaridb_csr_journal_keep_mb,
        1024, 0, 1048576,
        PGC_SIGHUP,
        0, NULL, NULL, NULL);

    DefineCustomIntVariable(
        "plexaridb.csr_pin_journal_max_mb",
        "Most CSR journal kept past plexaridb.csr_journal_keep_mb for store versions transactions pinned for their parallel workers (MB).",
        "A transaction that may run a parallel plan keeps the journal from its "
        "store version's position for its workers.  Past this, the oldest such "
        "claim is dropped: that transaction's parallel workers refuse (40001), "
        "and the journal is pruned as if it had not pinned.  "
        "idle_in_transaction_session_timeout bounds how long an idle reader holds one.",
        &plexaridb_csr_pin_journal_max_mb,
        1024, 0, 1048576,
        PGC_SUSET,
        GUC_UNIT_MB, NULL, NULL, NULL);

    DefineCustomIntVariable(
        "plexaridb.backup_hold_max_mb",
        "Most CSR journal kept past plexaridb.csr_journal_keep_mb for a running base backup (MB).",
        "While a base backup runs (pg_backup_start() to pg_backup_stop(), or "
        "pg_basebackup) the store prunes none of its journal, since the backup "
        "may have listed one it has yet to copy.  -1 keeps whatever that "
        "takes.  Otherwise, past this much the files are pruned and a warning "
        "says that the running backup must not be relied on.",
        &plexaridb_backup_hold_max_mb, -1, -1, 1048576, PGC_SUSET, GUC_UNIT_MB, NULL, NULL, NULL);

    DefineCustomBoolVariable(
        "plexaridb.store_first_base",
        "Publishes an empty store base on the first read of a database that has none.",
        "A database without its store files (a copy of a template) gets, on its "
        "first read and before anything pins, the empty base CREATE EXTENSION "
        "gives a new database, so no transaction begins reading without a base "
        "and none is refused (40001) when the first full build publishes.  Off: "
        "such a database reads without a base until its first build.",
        &plexaridb_store_first_base,
        true,
        PGC_SUSET,
        0, NULL, NULL, NULL);

    DefineCustomBoolVariable(
        "plexaridb.segmented_store",
        "Read fold segments alongside the CSR base.",
        "OFF by default. When on, reads merge base + up "
        "to 4 fold segments behind per-segment bloom filters; fast paths "
        "that cannot merge yet treat pending segment entries like pending "
        "delta entries and fall back. SIGHUP-scoped for the same reason as "
        "csr_wal_enabled: per-session divergence would give two sessions "
        "two different graphs once folds write segments.",
        &plexaridb_segmented_store,
        false,
        PGC_SIGHUP,
        0, NULL, NULL, NULL);

    DefineCustomIntVariable(
        "plexaridb.csr_fold_threshold",
        "Pending delta entries at which the janitor runs a minor fold.",
        "0 disables auto-fold. Entries, not edges (one edge stages two "
        "directions). Effective only with plexaridb.segmented_store on; "
        "at the K=4 segment cap the janitor escalates to the full build "
        "instead. Default 50000 = half the delta buffer.",
        &plexaridb_csr_fold_threshold,
        50000, 0, INT_MAX,
        PGC_SIGHUP,
        0, NULL, NULL, NULL);

    DefineCustomIntVariable(
        "plexaridb.csr_rebuild_min_entries",
        "Pending delta entries at which the janitor rebuilds a store that has outgrown its base.",
        "Besides a store whose delta overflowed, the janitor rebuilds one whose "
        "committed pending entries reach this many and the base's own size "
        "(nodes plus directed entries): a database with no base gets one, and a "
        "growing one is rebuilt each time its changes reach what its base "
        "holds, so the builds together cost about twice the last.  0 rebuilds "
        "on overflow alone.",
        &plexaridb_csr_rebuild_min_entries,
        10000, 0, INT_MAX,
        PGC_SIGHUP,
        0, NULL, NULL, NULL);

    DefineCustomStringVariable(
        "plexaridb.csr_janitor_database",
        "Database(s) the CSR janitor maintains.",
        "'*' (the default): every database with a store to maintain, found by "
        "a launcher that watches the delta pool and starts a one-shot "
        "janitor in a database when its store is stale (nothing stays "
        "connected between passes, so DROP DATABASE keeps working). A name or a "
        "comma-separated list (the shape of plexaridb.wal_apply_database) "
        "is the override: one static worker each, nothing else maintained.",
        &plexaridb_csr_janitor_database,
        "*",
        PGC_POSTMASTER,
        0, NULL, NULL, NULL);
}

void
pdb_csr_janitor_register_worker(void)
{
    char *db_list;
    char *db_list_copy;
    char *tok;
    char *saveptr;
    int   workers_registered = 0;

    db_list = plexaridb_csr_janitor_database
              ? plexaridb_csr_janitor_database
              : "*";

    /* The default, '*', is every database: one launcher, which starts
     * a one-shot janitor in each database whose slot needs a pass.  A
     * list of names instead registers one resident worker per name. */
    if (strcmp(db_list, "*") == 0 || db_list[0] == '\0')
    {
        BackgroundWorker worker;

        memset(&worker, 0, sizeof(worker));
        worker.bgw_flags        = BGWORKER_SHMEM_ACCESS |
                                  BGWORKER_BACKEND_DATABASE_CONNECTION;
        worker.bgw_start_time   = BgWorkerStart_RecoveryFinished;
        worker.bgw_restart_time = 5;
        worker.bgw_main_arg     = (Datum) 0;
        worker.bgw_notify_pid   = 0;
        snprintf(worker.bgw_library_name,  BGW_MAXLEN, "plexaridb");
        snprintf(worker.bgw_function_name, BGW_MAXLEN, "pdb_csr_janitor_launcher_main");
        snprintf(worker.bgw_name,          BGW_MAXLEN, "pdb_csr_janitor launcher");
        snprintf(worker.bgw_type,          BGW_MAXLEN, "pdb_csr_janitor launcher");
        RegisterBackgroundWorker(&worker);
        return;
    }

    db_list_copy = pstrdup(db_list);
    for (tok = strtok_r(db_list_copy, ", \t", &saveptr);
         tok != NULL;
         tok = strtok_r(NULL, ", \t", &saveptr))
    {
        BackgroundWorker worker;

        if (tok[0] == '\0')
            continue;

        memset(&worker, 0, sizeof(worker));
        worker.bgw_flags        = BGWORKER_SHMEM_ACCESS |
                                  BGWORKER_BACKEND_DATABASE_CONNECTION;
        worker.bgw_start_time   = BgWorkerStart_RecoveryFinished;
        worker.bgw_restart_time = 5;
        worker.bgw_main_arg     = (Datum) 0;
        worker.bgw_notify_pid   = 0;

        snprintf(worker.bgw_library_name,  BGW_MAXLEN, "plexaridb");
        snprintf(worker.bgw_function_name, BGW_MAXLEN,
                 "pdb_csr_janitor_main");
        snprintf(worker.bgw_name,          BGW_MAXLEN,
                 "pdb_csr_janitor [%s]", tok);
        snprintf(worker.bgw_type,          BGW_MAXLEN, "pdb_csr_janitor");

        strncpy(worker.bgw_extra, tok, BGW_EXTRALEN - 1);
        worker.bgw_extra[BGW_EXTRALEN - 1] = '\0';

        RegisterBackgroundWorker(&worker);
        workers_registered++;
    }
    pfree(db_list_copy);

    if (workers_registered == 0)
        ereport(WARNING,
                (errmsg("pdb_csr_janitor_register_worker: no databases parsed "
                        "from plexaridb.csr_janitor_database='%s'", db_list)));
}

/*
 * The store identity's worker (graph_store.c, gs_identity_regenerate
 * starts it): in its own transaction, the row gets this database's OID and
 * a new identity, if it still names another database.  Here, among the
 * extension's background workers, whose SPI names every object by its
 * schema (scripts/check-worker-spi-qualified.sh).
 */
PGDLLEXPORT void pdb_store_identity_worker_main(Datum main_arg);

void
pdb_store_identity_worker_main(Datum main_arg)
{
    Oid         db = DatumGetObjectId(main_arg);
    Oid         relid;

    BackgroundWorkerUnblockSignals();
    BackgroundWorkerInitializeConnectionByOid(db, InvalidOid, 0);
    pdb_worker_pin_search_path();
    SetCurrentStatementStartTimestamp();
    StartTransactionCommand();
    PushActiveSnapshot(GetTransactionSnapshot());
    relid = pdb_relid("pdb_store_identity");
    if (OidIsValid(relid))
    {
        char   *sql = psprintf("UPDATE %s SET db_oid = %u, "
                               "store_id = pg_catalog.gen_random_uuid(), legacy_ok = false "
                               "WHERE db_oid OPERATOR(pg_catalog.<>) %u",
                               quote_qualified_identifier(get_namespace_name(get_rel_namespace(relid)),
                                                          get_rel_name(relid)),
                               db, db);

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "store identity worker: SPI_connect failed");
        if (SPI_execute(sql, false, 0) != SPI_OK_UPDATE)
            elog(ERROR, "store identity worker: the update of the identity row failed");
        SPI_finish();
    }
    PopActiveSnapshot();
    CommitTransactionCommand();
    proc_exit(0);
}
