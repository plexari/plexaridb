/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * pdb_wal_apply_worker.c — Background worker that consumes the logical
 * decoding slot and writes the events into pdb_mapped_change_log.
 *
 * The companion decoder (src/engine/wal/pdb_logical_decoder.c) emits one JSON
 * line per row change committed to a registered source table.  This
 * worker reads those lines and turns them into change log rows.  With
 * plexaridb.wal_apply_auto_refresh on, it then refreshes each graph those
 * rows belong to (pdb_mapped_refresh_isolated); with it off, the rows
 * wait for a call to pdb_mapped_graph_refresh_incremental.
 *
 * Why a background worker rather than an external daemon:
 *   - It is registered through shared_preload_libraries, so it starts with
 *     the server, and the postmaster restarts it 5 seconds after it exits
 *     with an error.
 *   - It runs as an ordinary backend, where SPI is safe (it is not inside
 *     an output plugin's callbacks; pdb_logical_decoder.c says why that
 *     matters).
 *   - There is no separate process for an administrator to run.
 *
 * Failure modes:
 *   - The worker exits with an error: the postmaster starts it again
 *     after 5 seconds.  An ERROR raised while draining the slot (a missing
 *     slot, a decoder error) ends the worker this way; the drain is not
 *     wrapped in a catch.
 *   - The slot does not exist: the worker creates it at startup, in its
 *     own transaction, before the loop.  It is not re-created inside the
 *     loop; a slot dropped while the worker runs makes the next drain
 *     raise, and the restarted worker creates it.
 *   - The slot holds back WAL because draining fails, or waits for a
 *     registration or a commit to be visible: the slot's
 *     confirmed_flush_lsn advances only on a successful drain.  Monitor it
 *     to detect stalls; an administrator can pg_drop_replication_slot() to
 *     release the WAL.
 *
 * Settings (registered from _PG_init via pdb_wal_apply_register_gucs):
 *   plexaridb.wal_apply_enabled    bool, default off.  Needs
 *                                  wal_level=logical and a server restart.
 *   plexaridb.wal_apply_interval_ms int, default 1000 (50..60000).  The
 *                                  longest sleep between drains.
 *   plexaridb.wal_apply_idle_interval_ms int, default 100 (10..60000).
 *                                  The sleep when a drain found nothing and
 *                                  WAL has not advanced, capped by
 *                                  wal_apply_interval_ms.
 *   plexaridb.wal_apply_auto_refresh bool, default on.  Refresh each graph
 *                                  a drain logged changes for.
 *   plexaridb.wal_apply_auto_rebuild_csr bool, default on.  Run a store
 *                                  build when the delta has overflowed.
 *   plexaridb.wal_apply_slot_name  string, default 'pdb_apply'.  The prefix
 *                                  of each worker's slot name.
 *   plexaridb.wal_apply_database   string, default 'postgres'.  One
 *                                  database or a comma-separated list; one
 *                                  worker is registered per database.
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
#include "storage/procsignal.h"
#include "executor/spi.h"
#include "tcop/tcopprot.h"
#include "tcop/utility.h"
#include "access/xact.h"
#include "access/xlog.h"
#include "access/xlogdefs.h"
#include "catalog/namespace.h"
#include "storage/lmgr.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/elog.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/pg_lsn.h"
#include "utils/snapmgr.h"

#include "plexaridb.h"  /* graph_store_is_stale, graph_store_dropped_count */
#include "pdb_worker.h"
#include "utils/wait_event.h"
#include "catalog/pg_type.h"

/* The flushed WAL position; the timeline GetFlushRecPtr can report is not
 * needed here. */
#define PDB_GET_FLUSH_REC_PTR()  GetFlushRecPtr(NULL)

/* ============================================================================
 * GUC variables. The actual GUCs are registered from _PG_init via
 * pdb_wal_apply_register_gucs() so plexaridb.c only needs one line.
 * ============================================================================ */

bool   plexaridb_wal_apply_enabled = false;
bool   plexaridb_wal_apply_auto_refresh = true;
bool   plexaridb_wal_apply_auto_rebuild_csr = true;
int    plexaridb_wal_apply_interval_ms = 1000;
int    plexaridb_wal_apply_idle_interval_ms = 100;
char  *plexaridb_wal_apply_slot_name = NULL;
char  *plexaridb_wal_apply_database = NULL;

/* ============================================================================
 * Worker state
 * ============================================================================ */

static volatile sig_atomic_t got_sighup  = false;

static void
pdb_wal_apply_sighup(SIGNAL_ARGS)
{
    int save_errno = errno;
    got_sighup = true;
    SetLatch(MyLatch);
    errno = save_errno;
}

/* ============================================================================
 * Create the logical slot, with the pdb_logical output plugin, if it does
 * not exist; an existing slot is left alone.  The caller has started a
 * transaction and connected to SPI.  Returns false, after a WARNING, when
 * a statement returns an unexpected result code.
 * ============================================================================ */
static bool
pdb_wal_apply_ensure_slot(const char *slot_name)
{
    int rc;
    char buf[256];
    Datum      vals[1];
    Oid        argtypes[1] = { TEXTOID };
    char       nulls[1] = { ' ' };
    bool       slot_exists;

    /* First check if the slot exists */
    vals[0] = CStringGetTextDatum(slot_name);
    rc = SPI_execute_with_args(
        "SELECT EXISTS (SELECT 1 FROM pg_replication_slots "
        " WHERE slot_name = $1::text)",
        1, argtypes, vals, nulls, true, 1);

    if (rc != SPI_OK_SELECT || SPI_processed == 0)
    {
        ereport(WARNING,
                (errmsg("pdb_wal_apply_worker: slot existence check failed (rc=%d)",
                        rc)));
        return false;
    }

    {
        bool isnull;
        Datum d = SPI_getbinval(SPI_tuptable->vals[0],
                                 SPI_tuptable->tupdesc, 1, &isnull);
        slot_exists = !isnull && DatumGetBool(d);
    }

    if (slot_exists)
        return true;

    /* Create it */
    snprintf(buf, sizeof(buf),
             "SELECT pg_create_logical_replication_slot(%s, 'pdb_logical')",
             quote_literal_cstr(slot_name));

    rc = SPI_execute(buf, false, 1);
    if (rc != SPI_OK_SELECT)
    {
        ereport(WARNING,
                (errmsg("pdb_wal_apply_worker: slot create failed (rc=%d)",
                        rc)));
        return false;
    }

    ereport(LOG,
            (errmsg("pdb_wal_apply_worker: created logical slot \"%s\" "
                    "with output plugin pdb_logical",
                    slot_name)));
    return true;
}

/* ============================================================================
 * The snapshot that says which transactions the drain may take, as text (in
 * the SPI connection's memory), or NULL while a table or a relationship is
 * being registered by a transaction not yet finished.  The caller has begun a
 * transaction, connected to SPI and taken no snapshot; this pushes one.
 *
 * A registering transaction reads the table into the graph, and a change
 * committed after it has read is found only in the slot.  The worker does not
 * see the registration, so it would pass over the change as one of no
 * graph's.
 *
 * A registration inserts into pdb_mapped_graph_mappings before it reads the
 * table, and holds that insert's lock until it ends; ShareLock conflicts with
 * it.  The snapshot is taken under that lock.  A registration that ended
 * before is seen by the drain, whose own snapshot is no older.  One that
 * inserts later reads the table under a newer snapshot, and so sees every
 * change the drain takes, unless its transaction had taken a snapshot before
 * (REPEATABLE READ).
 *
 * Whatever else holds a conflicting lock on that table (another change to it,
 * a VACUUM or ANALYZE of it) also gives NULL, and the worker looks again on
 * its next pass.
 * ============================================================================ */
static char *
pdb_wal_apply_visible(void)
{
    Oid nsp = get_namespace_oid("plexaridb", true);
    Oid relid = OidIsValid(nsp) ? get_relname_relid("pdb_mapped_graph_mappings", nsp) : InvalidOid;
    char *snapshot = NULL;

    /* Without the extension there is nothing to lock: the drain reports it. */
    if (OidIsValid(relid) && !ConditionalLockRelationOid(relid, ShareLock))
        return NULL;
    PushActiveSnapshot(GetTransactionSnapshot());
    if (SPI_execute("SELECT pg_current_snapshot()", false, 1) == SPI_OK_SELECT &&
        SPI_processed == 1)
        snapshot = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
    PopActiveSnapshot();
    if (OidIsValid(relid))
        UnlockRelationOid(relid, ShareLock);
    if (snapshot == NULL)
        elog(ERROR, "pdb_wal_apply_worker: could not read the current snapshot");
    return snapshot;
}

/* ============================================================================
 * Warn about tables whose changes arrived without their key.
 *
 * A change whose row carries no value for one of its mapping's key columns
 * names no node, so it is not logged.  That happens when the table's
 * replica identity stopped covering the key after registration (a delete
 * then carries only the identity's columns, or no row at all).  Registration
 * refuses such a key, so this is rare; each table is warned about once per
 * worker process, not once per change, so a busy table does not fill the
 * server log.  keyless is a text[] of schema-qualified table names.
 * ============================================================================ */
static List *keyless_warned = NIL;

static void
pdb_wal_apply_warn_keyless(Datum keyless)
{
    Datum  *names;
    bool   *nulls;
    int     n;
    int     i;

    deconstruct_array(DatumGetArrayTypeP(keyless), TEXTOID, -1, false,
                      TYPALIGN_INT, &names, &nulls, &n);
    for (i = 0; i < n; i++)
    {
        char       *name;
        ListCell   *lc;
        bool        seen = false;

        if (nulls[i])
            continue;
        name = TextDatumGetCString(names[i]);
        foreach(lc, keyless_warned)
        {
            if (strcmp((const char *) lfirst(lc), name) == 0)
            {
                seen = true;
                break;
            }
        }
        if (seen)
            continue;

        ereport(WARNING,
                (errmsg("pdb_wal_apply_worker: a change to \"%s\" carries no value for its key columns, so it is not logged",
                        name),
                 errdetail("A deleted row reaches the worker only as the "
                           "table's replica identity, which no longer "
                           "covers the graph's key columns."),
                 errhint("Make the primary key or a REPLICA IDENTITY USING "
                         "INDEX cover the key columns, or set REPLICA "
                         "IDENTITY FULL, then refresh the graph with "
                         "pdb_mapped_graph_refresh().  This warning is "
                         "given once per table.")));
        {
            MemoryContext old = MemoryContextSwitchTo(TopMemoryContext);

            keyless_warned = lappend(keyless_warned, pstrdup(name));
            MemoryContextSwitchTo(old);
        }
    }
}

/* ============================================================================
 * Drain one batch from the slot, up to the given WAL position, without
 * consuming it (pdb_wal_apply_consume). Calls pg_logical_slot_peek_changes,
 * parses each row's JSON, INSERTs the relevant changelog rows.
 *
 * *consume says whether the slot may move past what was read.  Decoding
 * finds a transaction once its commit record is flushed, and other sessions
 * see it only a little later, or much later when its commit waits for a
 * synchronous standby.  A refresh that took such a change from the log would
 * read the row as it was before and count the change as applied.  While
 * visible, the snapshot from pdb_wal_apply_visible, does not see one of the
 * transactions read, nothing is logged and the slot stays.
 *
 * Returns the number of change log rows inserted: 0 when the slot was
 * empty or none of its changes belong to a node mapping, -1 when the
 * statement returns an unexpected result code (an ERROR propagates).  The
 * graphs the drain logged changes for go to *gids (in TopMemoryContext,
 * *ngids of them) when plexaridb.wal_apply_auto_refresh is on; the caller
 * refreshes them once the drain has committed.
 *
 * Each event's text is cast to jsonb, so PostgreSQL's own JSON parser
 * reads it.  The table's OID, the action and the row's columns come from
 * the event; the schema and table names come from the matching mapping in
 * pdb_mapped_graph_mappings.  A multi-column id is joined with the unit
 * separator, as the row trigger does.
 *
 * A change without a value for every key column logs nothing; the tables
 * such changes came from are warned about (pdb_wal_apply_warn_keyless).
 *
 * The whole drain is one statement in one transaction, so it holds every
 * pending event in memory at once: a large backlog is applied in one go,
 * with no batch-size limit.
 * ============================================================================ */
static long
pdb_wal_apply_drain_once(const char *slot_name, XLogRecPtr upto, const char *visible, int32 **gids,
                         int *ngids, bool *consume)
{
    int   rc;
    Datum vals[3];
    Oid argtypes[3] = {TEXTOID, LSNOID, TEXTOID};
    long  rows_consumed = 0;
    bool  isnull;

    vals[0] = CStringGetTextDatum(slot_name);
    vals[1] = LSNGetDatum(upto);
    vals[2] = CStringGetTextDatum(visible);
    *consume = false;

    /*
     * Read the slot AND insert into pdb_mapped_change_log in one
     * statement, which also returns the count to SPI.  The CTE reads
     * the slot, parses each event, and keeps only the change events,
     * skipping the begin and commit events the decoder also produces.
     *
     * Mapping lookup: joins pdb_mapped_graph_mappings on the table's OID
     * (source_oid, mapping_type='node') to find which graph(s) this row
     * belongs to, and logs the names the mapping was registered under: a
     * renamed table keeps feeding its mapping, and a table created under the
     * old name feeds none. A single source table can be a node
     * source for multiple graphs (uncommon but allowed); one changelog
     * row is emitted per matching mapping.
     *
     * source_pk extraction: same logic as the row-level trigger uses —
     * COALESCE(id_columns, ARRAY[id_column]) gives the column list,
     * each one is looked up in the row JSONB and unit-separator-joined.
     *
     * unseen: the decoder gives a transaction's 32-bit id with its begin
     * event.  The snapshot does not see the ids it lists as in progress, nor
     * any from its xmax on, which wraps around as the ids do.
     */
    rc = SPI_execute_with_args(
        "WITH events AS ("
        "  SELECT (data::jsonb) AS j"
        "  FROM pg_logical_slot_peek_changes($1::text, $2, NULL,"
        "        'include-xids', 'false', 'skip-empty-xacts', 'true')"
        "  WHERE data IS NOT NULL"
        "), unseen AS ("
        "  SELECT 1 FROM events"
        "   WHERE j->>'event' = 'begin'"
        "     AND ((j->>'xid')::xid IN (SELECT x::xid FROM"
        "            pg_snapshot_xip($3::pg_snapshot) x)"
        "          OR ((j->>'xid')::bigint"
        "              - (SELECT pg_snapshot_xmax($3::pg_snapshot)::xid::text::bigint)"
        "              + 4294967296) % 4294967296 < 2147483648)"
        "   LIMIT 1"
        "), changes AS ("
        "  SELECT (j->>'relid')::oid AS relid,"
        "         j->>'action'  AS act,"
        "         j->'row'      AS row"
        "    FROM events"
        "   WHERE j->>'event' = 'change'"
        "     AND NOT EXISTS (SELECT 1 FROM unseen)"
        "), mapped AS ("
        "  SELECT m.graph_id, m.source_schema, m.source_table, c.act,"
        "         (SELECT CASE WHEN count(*) FILTER (WHERE c.row->>k.col IS NULL) = 0"
        "                      THEN string_agg(c.row->>k.col, E'\\x1F' ORDER BY k.ord) END"
        "            FROM unnest(COALESCE(m.id_columns, ARRAY[m.id_column]))"
        "                 WITH ORDINALITY AS k(col, ord)) AS source_pk"
        "    FROM changes c"
        "    JOIN plexaridb.pdb_mapped_graph_mappings m"
        "      ON m.source_oid   = c.relid"
        "     AND m.mapping_type = 'node'"
        "), inserted AS ("
        "  INSERT INTO plexaridb.pdb_mapped_change_log"
        "    (graph_id, source_schema, source_table, source_pk, op)"
        "  SELECT graph_id, source_schema, source_table, source_pk,"
        "         CASE act WHEN 'I' THEN 'I' WHEN 'U' THEN 'U' ELSE 'D' END"
        "    FROM mapped"
        "   WHERE source_pk IS NOT NULL"
        "  RETURNING graph_id"
        ")"
        "SELECT (SELECT count(*) FROM inserted) AS row_count,"
        "       (SELECT array_agg(DISTINCT graph_id) FROM inserted) AS affected_graphs,"
        "       (SELECT array_agg(DISTINCT pg_catalog.format('%I.%I', source_schema, source_table))"
        "          FROM mapped WHERE source_pk IS NULL) AS keyless_tables,"
        "       NOT EXISTS (SELECT 1 FROM unseen) AS all_seen",
        3, argtypes, vals, NULL, false, 0);

    if (rc != SPI_OK_SELECT)
    {
        ereport(WARNING,
                (errmsg("pdb_wal_apply_worker: drain failed (rc=%d)",
                        rc)));
        return -1;
    }

    if (SPI_processed > 0 && SPI_tuptable && SPI_tuptable->vals[0])
    {
        Datum count_d = SPI_getbinval(SPI_tuptable->vals[0],
                                      SPI_tuptable->tupdesc, 1, &isnull);
        if (!isnull)
            rows_consumed = (long) DatumGetInt64(count_d);
        *consume =
            DatumGetBool(SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 4, &isnull));

        /*
         * The graphs this drain logged changes for.  The caller refreshes
         * them after the drain commits, each as its owner in its own
         * subtransaction: a graph whose refresh fails does not hold back the
         * slot, its WAL, or the other graphs.  With
         * plexaridb.wal_apply_auto_refresh off, the worker stops at the
         * change log and an administrator calls the refresh.
         */
        if (rows_consumed > 0 && plexaridb_wal_apply_auto_refresh)
        {
            Datum graphs_d = SPI_getbinval(SPI_tuptable->vals[0],
                                           SPI_tuptable->tupdesc, 2, &isnull);
            if (!isnull)
            {
                ArrayType *graphs = DatumGetArrayTypeP(graphs_d);
                Datum     *gid_datums;
                bool      *gid_nulls;
                int        n;
                int        i;

                deconstruct_array(graphs, INT4OID, sizeof(int32), true, 'i',
                                  &gid_datums, &gid_nulls, &n);
                *gids = MemoryContextAllocExtended(TopMemoryContext,
                                                   sizeof(int32) * Max(n, 1),
                                                   MCXT_ALLOC_HUGE);
                for (i = 0; i < n; i++)
                    if (!gid_nulls[i])
                        (*gids)[(*ngids)++] = DatumGetInt32(gid_datums[i]);
            }
        }

        {
            Datum keyless_d = SPI_getbinval(SPI_tuptable->vals[0],
                                            SPI_tuptable->tupdesc, 3,
                                            &isnull);

            if (!isnull)
                pdb_wal_apply_warn_keyless(keyless_d);
        }
    }

    return rows_consumed;
}

/* ============================================================================
 * Consume from the slot what pdb_wal_apply_drain_once read up to the same
 * position.  The caller has committed that drain: PostgreSQL moves the slot
 * at once and a rollback does not move it back, so a slot moved before the
 * commit would lose the changes of a drain that failed or was terminated.
 * Terminated between the two, the worker logs the same changes again when it
 * next starts, and a refresh that syncs a row twice leaves it as once.
 *
 * Both calls stop at the first WAL record that ends at or after upto, so
 * they read the same changes.
 * ============================================================================ */
static void
pdb_wal_apply_consume(const char *slot_name, XLogRecPtr upto)
{
    Datum vals[2];
    Oid argtypes[2] = {TEXTOID, LSNOID};
    int rc;

    vals[0] = CStringGetTextDatum(slot_name);
    vals[1] = LSNGetDatum(upto);
    rc =
        SPI_execute_with_args("SELECT count(*) FROM pg_logical_slot_get_changes($1::text, $2, NULL,"
                              "        'include-xids', 'false', 'skip-empty-xacts', 'true')",
                              2, argtypes, vals, NULL, false, 0);
    if (rc != SPI_OK_SELECT)
        elog(ERROR, "pdb_wal_apply_worker: the slot was not consumed (rc=%d)", rc);
}

/* A store build cut off by the worker's exit leaves its unfinished files. */
static void
pdb_wal_apply_exit(int code, Datum arg)
{
    (void)code;
    (void)arg;
    graph_store_remove_build_tmp();
}

/* ============================================================================
 * Main worker loop
 * ============================================================================ */

PGDLLEXPORT void pdb_wal_apply_worker_main(Datum main_arg);

void
pdb_wal_apply_worker_main(Datum main_arg)
{
    char db_name[NAMEDATALEN];
    char slot_name[NAMEDATALEN];
    MyBgworkerEntry->bgw_extra[BGW_EXTRALEN - 1] = '\0';
    strncpy(db_name, MyBgworkerEntry->bgw_extra, NAMEDATALEN - 1);
    db_name[NAMEDATALEN - 1] = '\0';

    /* A shutdown or pg_terminate_backend() ends the worker at its next
     * interrupt check, as it ends a session.  The checks matter most inside
     * the decoding functions: they wait there for the rest of a WAL record
     * that is flushed in part, and during a shutdown nothing may ever flush
     * the rest. */
    pqsignal(SIGTERM, die);
    pqsignal(SIGHUP,  pdb_wal_apply_sighup);
    BackgroundWorkerUnblockSignals();

    if (!plexaridb_wal_apply_enabled)
    {
        ereport(LOG,
                (errmsg("pdb_wal_apply_worker: not enabled "
                        "(plexaridb.wal_apply_enabled = off); exiting")));
        return;
    }

    /* Each worker's slot is named <prefix>_<database>, so workers for
     * different databases never share a slot.  The prefix is
     * plexaridb.wal_apply_slot_name, or pdb_apply when that is empty. */
    if (plexaridb_wal_apply_slot_name && plexaridb_wal_apply_slot_name[0])
        snprintf(slot_name, sizeof(slot_name), "%s_%s",
                 plexaridb_wal_apply_slot_name, db_name);
    else
        snprintf(slot_name, sizeof(slot_name), "pdb_apply_%s", db_name);

    BackgroundWorkerInitializeConnection(db_name, NULL, 0);
    pdb_worker_pin_search_path();
    before_shmem_exit(pdb_wal_apply_exit, (Datum)0);

    ereport(LOG,
            (errmsg("pdb_wal_apply_worker: started "
                    "(db=%s slot=%s interval=%d ms)",
                    db_name, slot_name,
                    plexaridb_wal_apply_interval_ms)));

    /* Create the slot if it does not exist.  This runs once, at startup:
     * if the slot is dropped while the worker runs, the next drain raises
     * an ERROR, the worker exits, and the postmaster restarts it, which
     * creates the slot here again. */
    StartTransactionCommand();
    SPI_connect();
    PushActiveSnapshot(GetTransactionSnapshot());
    pdb_wal_apply_ensure_slot(slot_name);
    PopActiveSnapshot();
    SPI_finish();
    CommitTransactionCommand();

    /*
     * Main loop.  Three rules decide when to drain again:
     *
     *   Layer 1 (adaptive drain):
     *     A drain that logged rows is followed immediately by another
     *     drain, with no sleep, so a steady stream of writes is drained
     *     as it arrives.
     *
     *   Layer 2 (LSN short-circuit):
     *     Before sleeping, compare GetFlushRecPtr() to the last
     *     observed LSN.  If WAL has advanced past it, new commits may be
     *     waiting and the loop drains again right away.  This catches a
     *     source commit that lands during a drain, which would otherwise
     *     wait up to idle_interval_ms.  Any WAL the cluster flushes counts,
     *     not only the source tables' changes.  A pass that could not take
     *     its changes yet (a registration or a commit not visible) skips
     *     this rule and sleeps, from 1 ms up to the idle sleep: it would
     *     read the same changes again.
     *
     *   Layer 3 (idle floor):
     *     When neither rule fires, the loop sleeps for
     *     plexaridb.wal_apply_idle_interval_ms, or for
     *     plexaridb.wal_apply_interval_ms when that is shorter.
     *
     * Together they drain a busy system without pauses, except while a pass
     * has to wait, keep an idle one mostly asleep, and bound the delay of a
     * first write after an idle period by the sleep.
     */
    {
        XLogRecPtr last_seen_lsn = InvalidXLogRecPtr;
        XLogRecPtr upto = InvalidXLogRecPtr;
        bool caught_up = false; /* the changes logged before this start */
        int waits = 0;          /* passes in a row that had to wait */

        for (;;)
        {
            long       drained = 0;
            int32     *gids = NULL;
            int        ngids = 0;
            int        rc;
            int        sleep_ms;
            XLogRecPtr current_lsn;
            char *visible;
            bool consume = false;
            bool catch_up;

            CHECK_FOR_INTERRUPTS();
            if (got_sighup)
            {
                got_sighup = false;
                ProcessConfigFile(PGC_SIGHUP);
            }

            /* Drain in its own transaction, then consume the slot in the
             * next, so that neither an error nor a termination loses an
             * event.  plexaridb.wal_apply_enabled takes effect only at
             * server start, and the worker exits above when it is off, so a
             * reload cannot switch the drain off here.
             *
             * A drain that could not take its changes yet tries the same
             * position again.  With a newer one, commits that keep arriving
             * and wait for a synchronous standby could hold it off without
             * end. */
            if (XLogRecPtrIsInvalid(upto))
                upto = PDB_GET_FLUSH_REC_PTR();
            gids = NULL;
            ngids = 0;
            StartTransactionCommand();
            SPI_connect();
            visible = pdb_wal_apply_visible();
            if (visible != NULL)
            {
                PushActiveSnapshot(GetTransactionSnapshot());
                drained =
                    pdb_wal_apply_drain_once(slot_name, upto, visible, &gids, &ngids, &consume);
                PopActiveSnapshot();
            }
            SPI_finish();
            CommitTransactionCommand();

            if (consume)
            {
                StartTransactionCommand();
                SPI_connect();
                PushActiveSnapshot(GetTransactionSnapshot());
                pdb_wal_apply_consume(slot_name, upto);
                PopActiveSnapshot();
                SPI_finish();
                CommitTransactionCommand();
                upto = InvalidXLogRecPtr;
                waits = 0;
            }

            /* Refresh each graph as its owner, after the drain has
             * committed.  The first pass that drains with
             * plexaridb.wal_apply_auto_refresh on takes every graph with
             * changes not yet applied: a worker that ended between a drain
             * and its refresh left them in the log, and the slot is past
             * them. */
            catch_up = consume && !caught_up && plexaridb_wal_apply_auto_refresh;
            if (ngids > 0 || catch_up)
            {
                StartTransactionCommand();
                PushActiveSnapshot(GetTransactionSnapshot());
                if (catch_up)
                    (void)pdb_mapped_refresh_isolated(0, NULL);
                else
                    (void)pdb_mapped_refresh_isolated(ngids, gids);
                PopActiveSnapshot();
                CommitTransactionCommand();
            }
            if (catch_up)
                caught_up = true;
            if (gids != NULL)
                pfree(gids);

            if (drained > 0)
                ereport(DEBUG1,
                        (errmsg("pdb_wal_apply_worker: drained %ld "
                                "changelog rows", drained)));

            /*
             * When this database's delta has overflowed since the last
             * build (graph_store_is_stale), algorithms read the graph
             * through SQL instead of the store until a build runs, so
             * run one now.
             *
             * The build is its own transaction; a successful
             * pdb_graph_store_build() clears the overflow flag.  A
             * failed build (a lock conflict, out of memory) is logged,
             * and the next pass builds if the store is still stale.  A
             * TRUNCATE that stopped the build leaves one that is not.
             */
            if (plexaridb_wal_apply_auto_rebuild_csr &&
                graph_store_is_stale())
            {
                ereport(LOG,
                        (errmsg("pdb_wal_apply_worker: CSR stale "
                                "(dropped=%lld since last build); "
                                "rebuilding",
                                (long long) graph_store_dropped_count())));
                PG_TRY();
                {
                    StartTransactionCommand();
                    SPI_connect();
                    PushActiveSnapshot(GetTransactionSnapshot());

                    /* Schema-qualified like every other call in this
                     * file: a worker's search_path does not include
                     * plexaridb. */
                    SPI_execute("SELECT plexaridb.pdb_graph_store_build()",
                                false, 0);

                    PopActiveSnapshot();
                    SPI_finish();
                    CommitTransactionCommand();

                    ereport(LOG,
                            (errmsg("pdb_wal_apply_worker: CSR rebuild "
                                    "complete")));
                }
                PG_CATCH();
                {
                    /* Keep the worker running: log the error; the next
                     * pass builds if the store is still stale.
                     * AbortCurrentTransaction cleans
                     * up the failed SPI and snapshot state. */
                    EmitErrorReport();
                    FlushErrorState();
                    AbortCurrentTransaction();
                    ereport(WARNING, (errmsg("pdb_wal_apply_worker: CSR rebuild "
                                             "failed; it runs again when something "
                                             "next calls for one"),
                                      errhint("Run SELECT pdb_graph_store_build() to "
                                              "build the store now.")));
                }
                PG_END_TRY();
            }

            /* Layer 1: a drain that logged rows loops again immediately */
            if (drained > 0)
                continue;

            /* Layer 2: LSN advanced since the last check → loop immediately,
             * unless this pass had to wait: it would read the same again. */
            current_lsn = PDB_GET_FLUSH_REC_PTR();
            if (consume && current_lsn > last_seen_lsn)
            {
                last_seen_lsn = current_lsn;
                continue;
            }

            /* Layer 3: idle, so sleep idle_interval, capped by interval_ms */
            sleep_ms = plexaridb_wal_apply_idle_interval_ms;
            if (sleep_ms > plexaridb_wal_apply_interval_ms)
                sleep_ms = plexaridb_wal_apply_interval_ms;

            /* An ordinary commit is visible a moment after its WAL is
             * flushed, so a pass that had to wait tries again after 1 ms,
             * then after twice as long each time, up to the idle sleep. */
            if (!consume)
            {
                sleep_ms = Min(sleep_ms, 1 << waits);
                if (waits < 16)
                    waits++;
            }

            rc = WaitLatch(MyLatch,
                           WL_LATCH_SET | WL_TIMEOUT | WL_POSTMASTER_DEATH,
                           sleep_ms,
                           PG_WAIT_EXTENSION);

            if (rc & WL_POSTMASTER_DEATH)
                proc_exit(1);

            ResetLatch(MyLatch);
        }
    }
}

/* ============================================================================
 * Registration helpers, called from plexaridb.c _PG_init
 * ============================================================================ */

void pdb_wal_apply_register_gucs(void);
void pdb_wal_apply_register_worker(void);

void
pdb_wal_apply_register_gucs(void)
{
    DefineCustomBoolVariable(
        "plexaridb.wal_apply_enabled",
        "Enable the WAL-apply background worker (logical replication consumer).",
        "When ON, a background worker drains the configured logical "
        "replication slot every plexaridb.wal_apply_interval_ms and writes "
        "changes into pdb_mapped_change_log. Requires wal_level=logical. "
        "Default OFF — opt in only when ready.",
        &plexaridb_wal_apply_enabled,
        false,
        PGC_POSTMASTER,  /* must restart to enable; bgworker registers in _PG_init */
        0, NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.wal_apply_auto_refresh",
                             "Refresh each graph the WAL apply worker has logged changes for.",
                             "When on (the default), the worker commits the changes to "
                             "pdb_mapped_change_log, then refreshes those graphs in a later "
                             "transaction; one whose refresh fails is left for a later one.  When "
                             "off, the worker stops at the change log, and "
                             "pdb_mapped_graph_refresh_incremental() applies it.",
                             &plexaridb_wal_apply_auto_refresh, true, PGC_SIGHUP, 0, NULL, NULL,
                             NULL);

    DefineCustomBoolVariable(
        "plexaridb.wal_apply_auto_rebuild_csr",
        "Auto-rebuild the in-memory CSR when its delta buffer overflows.",
        "When ON (default), the WAL-apply worker checks graph_store_is_stale() "
        "after each drain and runs pdb_graph_store_build() if the CSR has "
        "fallen behind the source-of-truth. Without this, sustained writes "
        "past plexaridb.delta_capacity mutations between rebuilds make algorithms fall back "
        "from CSR fast-path to SPI (correct but slower). Set OFF to schedule "
        "rebuilds via cron yourself.",
        &plexaridb_wal_apply_auto_rebuild_csr,
        true,
        PGC_SIGHUP,
        0, NULL, NULL, NULL);

    DefineCustomIntVariable(
        "plexaridb.wal_apply_interval_ms",
        "Max sleep between drains (milliseconds) — backstop only.",
        "Adaptive drain runs immediately after each productive drain. This "
        "value is the upper bound on idle sleep, not the actual cadence. "
        "Default 1000ms is fine — the LSN short-circuit handles burst latency.",
        &plexaridb_wal_apply_interval_ms,
        1000,
        50, 60000,
        PGC_SIGHUP,
        0, NULL, NULL, NULL);

    DefineCustomIntVariable(
        "plexaridb.wal_apply_idle_interval_ms",
        "Sleep between empty drains when WAL hasn't advanced (milliseconds).",
        "Tunes the idle floor. Lower = lower first-write latency after an "
        "idle period (and more wakeups). The LSN short-circuit and adaptive "
        "drain mean active workloads bypass this entirely. 10ms minimum.",
        &plexaridb_wal_apply_idle_interval_ms,
        100,
        10, 60000,
        PGC_SIGHUP,
        0, NULL, NULL, NULL);

    DefineCustomStringVariable(
        "plexaridb.wal_apply_slot_name",
        "Logical replication slot name the WAL-apply worker uses.",
        NULL,
        &plexaridb_wal_apply_slot_name,
        "pdb_apply",
        PGC_POSTMASTER,
        0, NULL, NULL, NULL);

    DefineCustomStringVariable(
        "plexaridb.wal_apply_database",
        "Database(s) the WAL-apply bgworker connects to.",
        "Background workers are bound to one database. Pass a single DB "
        "name or a comma-separated list (one bgworker per DB will be "
        "registered, each with its own slot suffix).",
        &plexaridb_wal_apply_database,
        "postgres",
        PGC_POSTMASTER,
        0, NULL, NULL, NULL);
}

void
pdb_wal_apply_register_worker(void)
{
    char *db_list;
    char *db_list_copy;
    char *tok;
    char *saveptr;
    int   workers_registered = 0;

    /* The GUC may be a single DB or a comma-separated list. Register
     * one bgworker per DB; each gets its own slot (suffixed with the
     * db name) so they don't collide on confirmed_flush_lsn. */
    db_list = plexaridb_wal_apply_database
              ? plexaridb_wal_apply_database
              : "postgres";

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
                 "pdb_wal_apply_worker_main");
        snprintf(worker.bgw_name,          BGW_MAXLEN,
                 "pdb_wal_apply [%s]", tok);
        snprintf(worker.bgw_type,          BGW_MAXLEN, "pdb_wal_apply");

        /* Pass the database name through bgw_extra (NUL-terminated). */
        strncpy(worker.bgw_extra, tok, BGW_EXTRALEN - 1);
        worker.bgw_extra[BGW_EXTRALEN - 1] = '\0';

        RegisterBackgroundWorker(&worker);
        workers_registered++;
    }
    pfree(db_list_copy);

    if (workers_registered == 0)
        ereport(WARNING,
                (errmsg("pdb_wal_apply_register_worker: no databases parsed "
                        "from plexaridb.wal_apply_database='%s'", db_list)));
}
