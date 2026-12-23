/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 *
 * graph_store_flusher.c — the store's journal flushed behind the WAL.
 *
 * A commit that writes the store pays PostgreSQL's WAL flush and no other:
 * its journal entries and the property bytes they name stay in the page
 * cache, and this worker makes them durable, every
 * plexaridb.csr_journal_flush_ms and before any checkpoint completes past
 * them.  So synchronous_commit means for the store what it means for the
 * tables.
 *
 * WHY A CHECKPOINT MUST WAIT
 *
 * Every entry is in the WAL before its commit record, and every start cuts
 * each journal back to its durable point (graph_journal.h), so recovery
 * refills an unflushed entry from the WAL -- if recovery replays it.
 * Recovery starts at the last checkpoint's redo pointer R; an entry below
 * R must already be durable.  PostgreSQL 15-18 have no checkpoint hook,
 * but CreateCheckPoint waits for every process whose
 * MyProc->delayChkptFlags holds DELAY_CHKPT_START (after it chooses R,
 * before it flushes the buffers) and DELAY_CHKPT_COMPLETE (before it
 * writes its record).  This worker holds both, and clears each only for a
 * moment after a flush:
 *
 *   The worker reads r = GetRedoRecPtr() and compares it with the redo
 *   pointer pg_control holds; when they are equal no checkpoint is in
 *   flight.  Otherwise it flushes every store, taking each store's lock,
 *   so a writer that inserted a WAL record below r has written its entry
 *   (a commit inserts each WAL record and writes its journal entry under
 *   that same lock).  It then clears START for a moment, and clears
 *   COMPLETE only if the redo pointer is still r.  A checkpoint that chose
 *   a later R is held at START while COMPLETE is clear, so it cannot pass
 *   COMPLETE without a flush that began after its R was published.  Each
 *   flag stays clear for 15 ms, longer than the 10 ms CreateCheckPoint
 *   sleeps between checks; a checkpoint that misses the moment waits for
 *   the next pass of the loop.
 *
 * CreateCheckPoint ignores a process without a valid virtual transaction
 * id, so the worker stays inside one transaction for its life.  It takes
 * no xid, no snapshot and no database, and holds back nothing: no vacuum
 * horizon, no CREATE INDEX CONCURRENTLY (it waits on xmins), no logical
 * slot, no DROP DATABASE.  Its transaction start is not reported.
 *
 * ARMING
 *
 * One pass of the worker over every store is a "lap"
 * (graph_store_flusher_lap in graph_store.c).  A store's commits stop
 * flushing the journal themselves only once a lap has flushed it and
 * written its durable point, which marks the store's delta slot "armed"
 * under the slot's lock.  Until then, and once the worker exits, they
 * flush themselves.  The exit clears every slot's mark under its lock (a commit
 * that read the mark set has written its entries by then), flushes every
 * store, and only then lets checkpoints pass.
 */
#include "postgres.h"

#include "miscadmin.h"
#include "utils/guc.h"

#include "graph_journal.h"

#include "access/xact.h"
#include "access/xlog.h"
#include "access/xlog_internal.h"    /* GetOldestRestartPoint */
#include "pgstat.h"
#include "postmaster/bgworker.h"
#include "postmaster/interrupt.h"
#include "storage/ipc.h"
#include "storage/latch.h"
#include "storage/lwlock.h"
#include "storage/proc.h"
#include "tcop/tcopprot.h"
#include "utils/backend_status.h"
#include "utils/timestamp.h"
#include "utils/wait_event.h"
#include "pdb_worker.h"

bool    plexaridb_csr_journal_flush_at_commit = false;
int     plexaridb_csr_journal_flush_ms = 1000;

PGDLLEXPORT void pdb_store_flusher_main(Datum arg);

void
pdb_store_flusher_register_gucs(void)
{
    DefineCustomBoolVariable(
        "plexaridb.csr_journal_flush_at_commit",
        "Each commit flushes the store's journal itself.",
        "Off (the default): a commit pays the WAL flush synchronous_commit "
        "asks for, and the store flusher makes the journal durable behind "
        "it, before any checkpoint passes it.  On: every commit flushes the "
        "journal and its property bytes before its commit record, as when "
        "no flusher runs.",
        &plexaridb_csr_journal_flush_at_commit,
        false,
        PGC_SUSET,
        0, NULL, NULL, NULL);

    DefineCustomBoolVariable(
        "plexaridb.csr_group_publish",
        "A commit publishes for the commits waiting behind it.",
        "On (the default): commits that arrive together at the store are "
        "published by one of them, in one pass.  Off: every commit "
        "publishes for itself.",
        &plexaridb_csr_group_publish,
        true,
        PGC_USERSET,
        0, NULL, NULL, NULL);

    {
        static const struct config_enum_entry claim_paths[] = {
            {"off", PDB_CLAIM_PATH_OFF, false},
            {"journal", PDB_CLAIM_PATH_JOURNAL, false},
            {"group_hold", PDB_CLAIM_PATH_GROUP_HOLD, false},
            {"unknown_kind", PDB_CLAIM_PATH_UNKNOWN_KIND, false},
            {NULL, 0, false}
        };

        DefineCustomEnumVariable(
            "plexaridb.debug_claim_path",
            "Testing only: the path a commit's identity check takes.",
            "off (the default) changes nothing.  journal reads the journal, as "
            "when the ring of recent inserts no longer reaches.  group_hold makes "
            "each commit of a group wait on a reserved advisory key before the "
            "group publishes, so a test can gather commits into one group; "
            "neither changes an answer.  unknown_kind writes a relationship's "
            "property version without saying whether it is an insert, as an "
            "older writer did.",
            &pdb_debug_claim_path,
            PDB_CLAIM_PATH_OFF, claim_paths,
            PGC_SUSET,
            GUC_NO_SHOW_ALL | GUC_NOT_IN_SAMPLE | GUC_DISALLOW_IN_FILE,
            NULL, NULL, NULL);
    }

    DefineCustomIntVariable(
        "plexaridb.csr_group_publish_delay",
        "Microseconds a commit waits for others before it publishes for them.",
        "Zero (the default): no wait; the commits that queue behind the "
        "one publishing form the next group.",
        &plexaridb_csr_group_publish_delay,
        0, 0, 10000000,
        PGC_SUSET,
        0, NULL, NULL, NULL);
    DefineCustomIntVariable(
        "plexaridb.csr_journal_flush_ms",
        "Longest interval between the store flusher's flushes (ms).",
        "The flusher also flushes before every checkpoint completes.  A "
        "shorter interval leaves less of the journal for recovery to "
        "refill from the WAL after a crash.",
        &plexaridb_csr_journal_flush_ms,
        1000, 10, 60000,
        PGC_SIGHUP,
        GUC_UNIT_MS,
        NULL, NULL, NULL);
}

void
pdb_store_flusher_register_worker(void)
{
    BackgroundWorker worker;

    memset(&worker, 0, sizeof(worker));
    worker.bgw_flags        = BGWORKER_SHMEM_ACCESS |
                              BGWORKER_BACKEND_DATABASE_CONNECTION;
    worker.bgw_start_time   = BgWorkerStart_RecoveryFinished;
    worker.bgw_restart_time = 1;
    worker.bgw_main_arg     = (Datum) 0;
    worker.bgw_notify_pid   = 0;
    snprintf(worker.bgw_library_name,  BGW_MAXLEN, "plexaridb");
    snprintf(worker.bgw_function_name, BGW_MAXLEN, "pdb_store_flusher_main");
    snprintf(worker.bgw_name,          BGW_MAXLEN, "plexaridb store flusher");
    snprintf(worker.bgw_type,          BGW_MAXLEN, "plexaridb store flusher");
    RegisterBackgroundWorker(&worker);
}


/*
 * The exit, before ShutdownPostgres aborts the transaction (callbacks run
 * in reverse order of registration, and this one is registered after
 * InitPostgres's).  A FATAL from an ERROR reaches it with locks held.
 */
static void
pdb_store_flusher_exit(int code, Datum arg)
{
    (void) code;
    (void) arg;
    LWLockReleaseAll();
    graph_store_flusher_disarm();
    MyProc->delayChkptFlags &= ~(DELAY_CHKPT_START | DELAY_CHKPT_COMPLETE);
}

/* A lap, logged when it took long: while it runs every checkpoint waits. */
static void
pdb_store_flusher_timed_lap(bool flush_written)
{
    TimestampTz start = GetCurrentTimestamp();

    graph_store_flusher_lap(flush_written);
    if (flush_written)
        elog(DEBUG1, "pdb_store_flusher: a flushing lap (redo %X/%X)",
             LSN_FORMAT_ARGS(GetRedoRecPtr()));
    if (TimestampDifferenceExceeds(start, GetCurrentTimestamp(), 30000))
        ereport(LOG,
                (errmsg("the store flusher's flush took %ld ms; checkpoints waited for it",
                        (long) ((GetCurrentTimestamp() - start) / 1000))));
}

/* Clear one of the two delay flags for longer than CreateCheckPoint sleeps
 * between checks, so a checkpoint waiting on it can pass. */
static void
pdb_store_flusher_window(int flag)
{
    MyProc->delayChkptFlags &= ~flag;
    pg_memory_barrier();
    pg_usleep(15000L);
    MyProc->delayChkptFlags |= flag;
    pg_memory_barrier();
}

void
pdb_store_flusher_main(Datum arg)
{
    TimestampTz last;
    XLogRecPtr  flushed_for = InvalidXLogRecPtr;   /* the redo pointer a lap flushed for */

    (void) arg;

    pqsignal(SIGTERM, die);
    pqsignal(SIGHUP, SignalHandlerForConfigReload);
    BackgroundWorkerUnblockSignals();
    BackgroundWorkerInitializeConnection(NULL, NULL, 0);
    pdb_worker_pin_search_path();
    before_shmem_exit(pdb_store_flusher_exit, (Datum) 0);

    StartTransactionCommand();
    pgstat_report_xact_timestamp(0);

    MyProc->delayChkptFlags |= DELAY_CHKPT_START | DELAY_CHKPT_COMPLETE;
    pg_memory_barrier();

    pdb_store_flusher_timed_lap(true);  /* arms every store bound to a database now */
    last = GetCurrentTimestamp();

    for (;;)
    {
        XLogRecPtr  r, done;
        TimeLineID  tli;
        TimestampTz now;
        bool        due;

        CHECK_FOR_INTERRUPTS();
        if (ConfigReloadPending)
        {
            ConfigReloadPending = false;
            ProcessConfigFile(PGC_SIGHUP);
        }

        r = GetRedoRecPtr();
        GetOldestRestartPoint(&done, &tli);
        if (r == done)
        {
            now = GetCurrentTimestamp();
            due = TimestampDifferenceExceeds(last, now, plexaridb_csr_journal_flush_ms);

            /* Every poll arms a store bound since the last poll; the
             * stores written since their last flush are flushed once the
             * interval has passed. */
            pdb_store_flusher_timed_lap(due);
            if (due)
                last = now;
            (void) WaitLatch(MyLatch, WL_LATCH_SET | WL_TIMEOUT | WL_EXIT_ON_PM_DEATH,
                             Min(100, plexaridb_csr_journal_flush_ms), PG_WAIT_EXTENSION);
            ResetLatch(MyLatch);
            continue;
        }

        /* A checkpoint chose r: every entry below it is durable once the
         * first lap after r was read is done -- a writer with a record below
         * r holds its slot's lock from before the insert until its entry is
         * written, and the lap takes that lock.  Every later lap for the same
         * r flushes only entries written since, whose records lie above r,
         * which this checkpoint does not need: so one lap flushes for r, and
         * after it the flush interval holds as between checkpoints.  A spread
         * checkpoint is in flight most of the time under writes, and a lap on
         * every loop would keep the journal's fsyncs stalling the commits
         * that append to it.  The windows still open on every loop: a
         * checkpoint that chose a later R while START was clear is held at
         * START during the COMPLETE window, and the next loop flushes for R
         * before it clears COMPLETE again.  A checkpoint that failed, or the
         * one a promotion requests, leaves the redo pointer ahead of
         * pg_control's until the next completes: the loop cycles the windows
         * every 30 ms or so, holding nothing. */
        if (r != flushed_for)
        {
            pdb_store_flusher_timed_lap(true);
            flushed_for = r;        /* a lap that fails raises PANIC */
            last = GetCurrentTimestamp();
        }
        else
        {
            now = GetCurrentTimestamp();
            due = TimestampDifferenceExceeds(last, now, plexaridb_csr_journal_flush_ms);
            pdb_store_flusher_timed_lap(due);       /* arms new stores either way */
            if (due)
                last = now;
        }
        pdb_store_flusher_window(DELAY_CHKPT_START);
        if (GetRedoRecPtr() == r)
            pdb_store_flusher_window(DELAY_CHKPT_COMPLETE);
    }
}

