/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 *
 * graph_backup_hold.c — the store prunes no journal while a base backup runs.
 *
 * A file-level backup lists the data directory and copies the files it
 * listed, some of them minutes or hours later.  pgBackRest, Barman and
 * pg_rewind list once and never copy a file that appears afterwards;
 * pg_basebackup lists each directory as it reaches it.  PostgreSQL's own
 * files survive this because the WAL replayed over the copy rebuilds
 * whatever changed.  The store's files do not all have that property: a
 * journal segment written before the backup's starting checkpoint is in no
 * WAL the restore replays, so a segment the backup listed and the store
 * then pruned is simply missing from the copy, and the base file the copy
 * holds may be the older one that needs it.  The backup tool reports
 * success; the restored store refuses to open.
 *
 * So while a base backup is running the store prunes no journal segment
 * and no blob log (gs_journal_prune asks gs_backup_hold_active).  Every
 * such file the backup listed is then still there when the backup comes
 * to copy it.
 *
 * HOW A BACKUP IS SEEN
 *
 * PostgreSQL 15 to 18 keep the count of running backups private to
 * xlog.c, so the two ways into a backup are watched instead:
 *
 *   - pg_backup_start() and pg_backup_stop(), which pgBackRest, Barman and
 *     hand-written scripts call.  The object access hook is told before any
 *     function runs, built-in ones included (the function manager's own
 *     hook is not consulted for built-in functions).  The session that
 *     calls pg_backup_start() takes a hold, and gives it back when it calls
 *     pg_backup_stop() or exits, which are the two ways PostgreSQL itself
 *     ends that session's backup.
 *
 *   - the replication command BASE_BACKUP, which pg_basebackup sends.  The
 *     walsender serving it is in the backup state, which the shared
 *     walsender array shows.
 *
 * The hook is told when an expression naming the function is set up, not
 * when the function returns.  A pg_backup_start() that then fails, or is
 * only explained and never run, leaves a hold until the session ends;
 * that errs towards keeping files, and plexaridb.backup_hold_max_mb bounds
 * it.  A pg_backup_stop() that is set up and not run gives the hold back
 * early, which takes a deliberate EXPLAIN in the backup's own session.
 *
 * A tool that copies a running server's files through neither interface
 * is not seen.  An atomic snapshot of the file system needs no hold.
 */
#include "postgres.h"

#include "miscadmin.h"
#include "port/atomics.h"
#include "replication/walsender.h"
#include "replication/walsender_private.h"
#include "storage/ipc.h"
#include "storage/shmem.h"
#include "storage/spin.h"

#include "graph_journal.h"

/* -1: a hold keeps whatever it must.  Otherwise the megabytes of prunable
 * journal a hold may keep before it is set aside. */
int plexaridb_backup_hold_max_mb = -1;

#define GS_BACKUP_IGNORED 16

typedef struct GsBackupHoldShared
{
    slock_t     mutex;
    int         sessions;       /* sessions between pg_backup_start and its end */
    int         last_pid;       /* the latest session to take a hold, for the log */
    int         reported_pid;   /* the backup the log last said journal was
                                 * kept for; 0 when none is running */
    uint64      epoch;          /* moves when the holds are set aside */
    /* The walsenders that were serving a backup when the cap was passed:
     * each is ignored until it leaves the backup state.  A walsender has
     * no hold to take away, so it is remembered instead. */
    int         nignored;
    int         ignored[GS_BACKUP_IGNORED];
    bool        ignore_all;     /* more of them than the list holds: every
                                 * walsender is ignored until none is in the
                                 * backup state */
} GsBackupHoldShared;

static GsBackupHoldShared *gs_backup_hold = NULL;

/* This session's hold, and the epoch it was taken in: a hold taken before
 * the holds were set aside is no longer counted and must not be given back. */
static bool     gs_my_hold = false;
static uint64   gs_my_hold_epoch = 0;
static bool     gs_my_exit_registered = false;

Size
gs_backup_hold_shmem_size(void)
{
    return MAXALIGN(sizeof(GsBackupHoldShared));
}

/* Called with AddinShmemInitLock held, from the store's shared memory
 * startup. */
void
gs_backup_hold_shmem_init(void)
{
    bool        found;

    gs_backup_hold = ShmemInitStruct("plexaridb_backup_hold",
                                     gs_backup_hold_shmem_size(), &found);
    if (!found)
    {
        SpinLockInit(&gs_backup_hold->mutex);
        gs_backup_hold->sessions = 0;
        gs_backup_hold->last_pid = 0;
        gs_backup_hold->reported_pid = 0;
        gs_backup_hold->epoch = 0;
        gs_backup_hold->nignored = 0;
        gs_backup_hold->ignore_all = false;
    }
}

static void
gs_backup_hold_give_back(void)
{
    if (!gs_my_hold || gs_backup_hold == NULL)
        return;
    SpinLockAcquire(&gs_backup_hold->mutex);
    if (gs_backup_hold->epoch == gs_my_hold_epoch && gs_backup_hold->sessions > 0)
        gs_backup_hold->sessions--;
    SpinLockRelease(&gs_backup_hold->mutex);
    gs_my_hold = false;
}

static void
gs_backup_hold_at_exit(int code, Datum arg)
{
    gs_backup_hold_give_back();
}

/* This session is about to run pg_backup_start(). */
void
gs_backup_hold_note_start(void)
{
    if (gs_backup_hold == NULL || gs_my_hold)
        return;
    if (!gs_my_exit_registered)
    {
        before_shmem_exit(gs_backup_hold_at_exit, (Datum) 0);
        gs_my_exit_registered = true;
    }
    SpinLockAcquire(&gs_backup_hold->mutex);
    gs_backup_hold->sessions++;
    gs_backup_hold->last_pid = MyProcPid;
    gs_my_hold_epoch = gs_backup_hold->epoch;
    SpinLockRelease(&gs_backup_hold->mutex);
    gs_my_hold = true;
}

/* This session is about to run pg_backup_stop(): its copying is over. */
void
gs_backup_hold_note_stop(void)
{
    gs_backup_hold_give_back();
}

/* The walsenders serving BASE_BACKUP: up to max process ids into pids[],
 * and the number there are. */
static int
gs_backup_walsenders(int *pids, int max)
{
    int         i;
    int         n = 0;

    if (WalSndCtl == NULL)
        return 0;
    for (i = 0; i < max_wal_senders; i++)
    {
        WalSnd     *w = &WalSndCtl->walsnds[i];
        int         pid;
        WalSndState state;

        SpinLockAcquire(&w->mutex);
        pid = w->pid;
        state = w->state;
        SpinLockRelease(&w->mutex);
        if (pid != 0 && state == WALSNDSTATE_BACKUP)
        {
            if (n < max)
                pids[n] = pid;
            n++;
        }
    }
    return n;
}

/*
 * gs_backup_hold_active — is a base backup running that the store must
 * keep its files for?  *pid names one backend that is taking it, for the
 * log.  A backup whose hold was set aside does not count; one that began
 * after that does.
 */
bool
gs_backup_hold_active(int *pid)
{
    int         senders[GS_BACKUP_IGNORED * 2];
    int         nsenders;
    int         sessions;
    int         holder;
    int         walsender = 0;
    int         i, j, kept = 0;

    if (pid)
        *pid = 0;
    if (gs_backup_hold == NULL)
        return false;
    nsenders = gs_backup_walsenders(senders, lengthof(senders));
    SpinLockAcquire(&gs_backup_hold->mutex);
    sessions = gs_backup_hold->sessions;
    holder = gs_backup_hold->last_pid;
    if (nsenders == 0)
        gs_backup_hold->ignore_all = false;
    /* Forget the ignored walsenders that are no longer serving a backup,
     * and find one that is serving and is not ignored. */
    for (i = 0; i < gs_backup_hold->nignored; i++)
    {
        for (j = 0; j < Min(nsenders, (int) lengthof(senders)); j++)
            if (senders[j] == gs_backup_hold->ignored[i])
                break;
        if (j < Min(nsenders, (int) lengthof(senders)))
            gs_backup_hold->ignored[kept++] = gs_backup_hold->ignored[i];
    }
    gs_backup_hold->nignored = kept;
    if (!gs_backup_hold->ignore_all)
    {
        if (nsenders > (int) lengthof(senders))
            walsender = senders[0];     /* more than the list: one of them counts */
        for (j = 0; walsender == 0 && j < nsenders; j++)
        {
            for (i = 0; i < kept; i++)
                if (gs_backup_hold->ignored[i] == senders[j])
                    break;
            if (i == kept)
                walsender = senders[j];
        }
    }
    if (sessions == 0 && walsender == 0)
        gs_backup_hold->reported_pid = 0;
    SpinLockRelease(&gs_backup_hold->mutex);

    if (sessions == 0 && walsender == 0)
        return false;
    if (pid)
        *pid = walsender != 0 ? walsender : holder;
    return true;
}

/*
 * gs_backup_hold_first_report — whether the log has yet to say that
 * journal is kept for the backup pid is taking; true once per backup, so
 * a prune at every commit that rolls the journal does not repeat it.
 */
bool
gs_backup_hold_first_report(int pid)
{
    bool        first;

    if (gs_backup_hold == NULL)
        return false;
    SpinLockAcquire(&gs_backup_hold->mutex);
    first = gs_backup_hold->reported_pid != pid;
    gs_backup_hold->reported_pid = pid;
    SpinLockRelease(&gs_backup_hold->mutex);
    return first;
}

/*
 * gs_backup_hold_set_aside — the hold kept more than
 * plexaridb.backup_hold_max_mb: the sessions' holds are forgotten, and
 * the walsenders serving a backup now are ignored until each leaves that
 * state.  A backup that begins afterwards holds as any other.
 */
void
gs_backup_hold_set_aside(void)
{
    int         senders[GS_BACKUP_IGNORED];
    int         nsenders;

    if (gs_backup_hold == NULL)
        return;
    nsenders = gs_backup_walsenders(senders, lengthof(senders));
    SpinLockAcquire(&gs_backup_hold->mutex);
    gs_backup_hold->sessions = 0;
    gs_backup_hold->epoch++;
    gs_backup_hold->nignored = Min(nsenders, GS_BACKUP_IGNORED);
    memcpy(gs_backup_hold->ignored, senders,
           gs_backup_hold->nignored * sizeof(int));
    gs_backup_hold->ignore_all = nsenders > GS_BACKUP_IGNORED;
    SpinLockRelease(&gs_backup_hold->mutex);
}
