/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 *
 * pdb_csr_rmgr.c — WAL resource manager for CSR delta mutations.
 *
 * WHAT THIS IS
 *
 * The graph store is authoritative for the tables on pdb_graph_am: there
 * is no heap behind them to rebuild from.  Every entry a committing
 * transaction publishes to the delta -- an edge's ADD or DEL, a property
 * version, a node op -- is written to WAL here, and redo appends it to the
 * store's journal for the record's (database, graph).  On a primary
 * recovering from a crash the journal already holds most entries (it is
 * fsynced at PRE_COMMIT, before the commit record) and redo skips them; on
 * a standby, redo is how the store's mutations arrive at all.
 *
 * WHY A CUSTOM RMGR AT ALL
 *
 * The CSR persists through raw POSIX file I/O, outside PostgreSQL's storage
 * manager.  A store that is derived data survives that: a truncated store
 * is detected, reports "not loaded", and rebuilds from the heap.  An
 * authoritative store has no heap to rebuild from, so the WAL record and
 * the journal it feeds are what replace that safety net, and they carry
 * the store through physical replication and point-in-time recovery.
 *
 * RMGR ID
 *
 * Custom ids are 128..255 and are NOT centrally allocated -- two extensions
 * choosing the same id in one cluster is a startup conflict. 137 is chosen
 * arbitrarily within the range; if it ever collides, RegisterCustomRmgr
 * raises at postmaster start rather than corrupting anything, which is the
 * failure mode to want.
 */

#include "postgres.h"
#include "graph_journal.h"

#include "access/xlog.h"
#include "access/xlog_internal.h"
#include "access/xloginsert.h"
#include "access/xlogreader.h"
#include "access/rmgr.h"
#include "access/transam.h"
#include "access/xlogutils.h"
#include "miscadmin.h"
#include "storage/procarray.h"
#include "utils/builtins.h"

#include "plexaridb.h"

#define PDB_CSR_RMGR_ID     137
#define PDB_CSR_RMGR_NAME   "pdb_csr"

/* Record types (the low 4 bits of `info`; the high bits are reserved by PG) */
#define XLOG_PDB_CSR_DELTA  0x10    /* the older edge layout: no provenance,
                                     * and in_default is zeroed padding that
                                     * redo reads as 1 */
#define XLOG_PDB_CSR_PROPS  0x30    /* a property version -- the
                                     * delta layout (from_node = owner, to_node =
                                     * blob offset, provenance = blob seq,
                                     * in_default = 0 for a tombstone) followed by
                                     * the record's bytes */
#define XLOG_PDB_CSR_DELTA_V2 0x20  /* the edge layout pdb_csr_log_delta
                                     * writes: in_default and provenance are
                                     * meaningful.  The info code tells the
                                     * layouts apart, since both are 40
                                     * bytes (the two fields sit where the
                                     * older layout had tail padding). */
#define XLOG_PDB_CSR_IDENTITY 0x40  /* a database's store identity
                                     * (xl_pdb_csr_identity): redo removes the
                                     * database's files of any other one */

#define XLOG_PDB_CSR_ROLL                                                                          \
    0x50 /* the journal's next segment                                                             \
          * (xl_pdb_csr_roll): redo makes it */

/*
 * On-disk record payload.
 *
 * Fixed-width and explicitly sized: a WAL record outlives the binary that
 * wrote it, so this struct is a format, not a convenience. Any change to it
 * is a recovery-compatibility break for anyone with unreplayed WAL.
 *
 * Mirrors DeltaEntry rather than reusing it, deliberately -- DeltaEntry is
 * private to graph_store.c and free to change; this is not.
 */
typedef struct xl_pdb_csr_delta
{
    int64   from_node;
    int64   to_node;
    int64   edge_id;        /* the edge's id, or 0 when unknown.  The
                             * store must be able to say WHICH edge a
                             * record describes; endpoints and type are
                             * not an identity in a multigraph. */
    Oid     db_oid;         /* WHICH database's store this describes.
                             * Store files are keyed by (db, graph); a record
                             * without both cannot be applied by redo -- the
                             * startup process has no MyDatabaseId to fall
                             * back on, and guessing would apply mutations to
                             * the wrong store. */
    int32   graph_id;       /* which named graph within that database */
    int16   edge_type;
    int8    op;             /* DELTA_OP_ADD (1) / DELTA_OP_DEL (2) */
    int8    in_default;     /* the edge's default-graph bit (padding in
                             * the older layout, which has the same size) */
    int32   provenance;     /* the graph the edge was created in.
                             * graph_id above stays the STORE the entry
                             * belongs to (redo routes on it); a record with
                             * the old info code has no provenance and redo
                             * takes graph_id for it. */
    uint32  writer;         /* the transaction the entry belongs to.  Not
                             * the record header's: a commit's records may
                             * be inserted by another backend, the one that
                             * held the publish lock for a group of them,
                             * and redo stamps the journal entry with the
                             * xid its visibility is judged by. */
    uint32  unused;         /* explicit padding, written as zero */
} xl_pdb_csr_delta;

/*
 * The identity record's payload.  A primary writes it before its store
 * creates a journal file, and before it removes files of an earlier
 * database with the same OID; redo removes the database's files of any
 * other identity (gs_journal_redo_identity).  Fixed-width, as above.
 */
typedef struct xl_pdb_csr_identity
{
    Oid     db_oid;
    uint32  flags;          /* XL_PDB_IDENTITY_* */
    uint8   store_id[GS_STORE_ID_LEN];
} xl_pdb_csr_identity;

#define XL_PDB_IDENTITY_LEGACY_OK   0x1 /* files older than identities are
                                         * the store's own */
#define XL_PDB_IDENTITY_PROVISIONAL 0x2 /* the identity's row is not yet
                                         * committed: redo removes nothing */

/*
 * The roll record's payload.  A primary writes it, under the store slot's
 * lock, before it makes the journal's next segment; redo makes the segment
 * (gs_journal_redo_roll).  Fixed-width, as above.
 */
typedef struct xl_pdb_csr_roll
{
    Oid db_oid;
    int32 graph_id;
    uint32 seq;   /* the segment the journal continues in */
    uint32 flags; /* XL_PDB_CSR_ROLL_*; the bits not named are zero */
} xl_pdb_csr_roll;

/* The roll is a TRUNCATE's: the store is empty from the new segment's
 * start, and redo empties its own (graph_store_redo_truncate). */
#define XL_PDB_CSR_ROLL_TRUNCATE 0x1

XLogRecPtr
pdb_csr_log_roll(Oid db, int graph_id, uint32 seq, bool truncate)
{
    xl_pdb_csr_roll rec;

    memset(&rec, 0, sizeof(rec));
    rec.db_oid = db;
    rec.graph_id = (int32)graph_id;
    rec.seq = seq;
    rec.flags = truncate ? XL_PDB_CSR_ROLL_TRUNCATE : 0;
    XLogBeginInsert();
    XLogRegisterData((char *)&rec, sizeof(rec));
    return XLogInsert(PDB_CSR_RMGR_ID, XLOG_PDB_CSR_ROLL);
}

XLogRecPtr
pdb_csr_log_identity(Oid db, const uint8 *id, bool legacy_ok, bool provisional)
{
    xl_pdb_csr_identity rec;

    memset(&rec, 0, sizeof(rec));
    rec.db_oid = db;
    rec.flags = (legacy_ok ? XL_PDB_IDENTITY_LEGACY_OK : 0) |
                (provisional ? XL_PDB_IDENTITY_PROVISIONAL : 0);
    memcpy(rec.store_id, id, GS_STORE_ID_LEN);
    XLogBeginInsert();
    XLogRegisterData((char *) &rec, sizeof(rec));
    return XLogInsert(PDB_CSR_RMGR_ID, XLOG_PDB_CSR_IDENTITY);
}

/*
 * pdb_csr_log_delta — emit one delta mutation to WAL.
 *
 * Called from the publish path (PRE_COMMIT staging), so a record is
 * only written for a transaction that is actually committing. An aborted
 * transaction logs nothing, which matches the delta's own semantics and means
 * redo never has to reason about visibility.
 */
XLogRecPtr
pdb_csr_log_delta(int8 op, int64 from_node, int64 to_node, int16 edge_type,
                  int64 edge_id, int32 graph_id, bool in_default,
                  TransactionId writer)
{
    xl_pdb_csr_delta rec;

    /* memset before assigning: the padding byte is written to disk and an
     * uninitialised byte makes otherwise-identical records differ, which
     * defeats WAL comparison tooling and looks like corruption in pg_waldump. */
    memset(&rec, 0, sizeof(rec));
    rec.from_node = from_node;
    rec.to_node   = to_node;
    rec.edge_id   = edge_id;
    rec.db_oid    = MyDatabaseId;
    rec.graph_id  = PDB_STORE_ALL_EDGES_GID;    /* the store, not the session's graph */
    rec.provenance = graph_id;
    rec.edge_type = edge_type;
    rec.op        = op;
    rec.in_default = in_default ? 1 : 0;
    rec.writer    = (uint32) writer;

    XLogBeginInsert();
    XLogRegisterData((char *) &rec, sizeof(rec));
    return XLogInsert(PDB_CSR_RMGR_ID, XLOG_PDB_CSR_DELTA_V2);
}

/*
 * pdb_csr_log_props -- emit a property version to WAL: the fixed part in
 * the delta layout, then the container bytes (redo writes them at the
 * primary's offset in the blob log of seq, then journals the entry).
 * `op` is the caller's (an edge's version or a node's), and so is
 * `edge_type` (for an edge's version, what it did: GS_PROPS_INSERT,
 * GS_PROPS_UPDATE or GS_PROPS_UNKNOWN); redo carries both into the
 * journal entry unread.
 */
XLogRecPtr
pdb_csr_log_props(int8 op, int64 owner, int64 edge_id, uint32 seq, int64 blob_off,
                  const char *bytes, uint32 len, TransactionId writer, int16 edge_type)
{
    xl_pdb_csr_delta rec;

    memset(&rec, 0, sizeof(rec));
    rec.from_node = owner;
    rec.to_node   = blob_off;
    rec.edge_id   = edge_id;
    rec.db_oid    = MyDatabaseId;
    rec.graph_id  = PDB_STORE_ALL_EDGES_GID;    /* the store, not the session's graph */
    rec.provenance = (int32) seq;
    rec.edge_type = edge_type;
    rec.op        = op;
    rec.in_default = (bytes != NULL) ? 1 : 0;
    rec.writer    = (uint32) writer;

    XLogBeginInsert();
    XLogRegisterData((char *) &rec, sizeof(rec));
    if (bytes != NULL && len > 0)
        XLogRegisterData((char *) bytes, len);
    return XLogInsert(PDB_CSR_RMGR_ID, XLOG_PDB_CSR_PROPS);
}

/* ---- resource manager callbacks ----------------------------------------- */

/* This recovery's property records: replayed, already held by the
 * journal (skipped), and written to the blob log.  Logged at cleanup. */
static uint64 pdb_csr_redo_props = 0;
static uint64 pdb_csr_redo_props_held = 0;
static uint64 pdb_csr_redo_blob_writes = 0;
static uint64 pdb_csr_redo_blob_restored = 0;

static void
pdb_csr_redo(XLogReaderState *record)
{
    uint8 info = XLogRecGetInfo(record) & ~XLR_INFO_MASK;

    if (info != XLOG_PDB_CSR_DELTA && info != XLOG_PDB_CSR_DELTA_V2 && info != XLOG_PDB_CSR_PROPS &&
        info != XLOG_PDB_CSR_IDENTITY && info != XLOG_PDB_CSR_ROLL)
        elog(PANIC, "pdb_csr_redo: unknown op code %u", info);

    if (info == XLOG_PDB_CSR_ROLL)
    {
        xl_pdb_csr_roll *xlrec = (xl_pdb_csr_roll *)XLogRecGetData(record);

        if (XLogRecGetDataLen(record) < sizeof(xl_pdb_csr_roll))
            elog(PANIC, "pdb_csr_redo: roll record of %u bytes",
                 (unsigned)XLogRecGetDataLen(record));
        gs_journal_redo_roll(xlrec->db_oid, (int)xlrec->graph_id, xlrec->seq,
                             (uint64)record->EndRecPtr,
                             (xlrec->flags & XL_PDB_CSR_ROLL_TRUNCATE) != 0);
        return;
    }

    if (info == XLOG_PDB_CSR_IDENTITY)
    {
        xl_pdb_csr_identity *xlrec = (xl_pdb_csr_identity *) XLogRecGetData(record);

        if (XLogRecGetDataLen(record) < sizeof(xl_pdb_csr_identity))
            elog(PANIC, "pdb_csr_redo: identity record of %u bytes",
                 (unsigned) XLogRecGetDataLen(record));
        /* The record's own LSN orders it against the files: each carries
         * the LSN of the record it was made under. */
        gs_journal_redo_identity(xlrec->db_oid, xlrec->store_id,
                                 (xlrec->flags & XL_PDB_IDENTITY_LEGACY_OK) != 0,
                                 (xlrec->flags & XL_PDB_IDENTITY_PROVISIONAL) != 0,
                                 record->ReadRecPtr);
        return;
    }

    /*
     * The writer is a transaction this record is evidence of, as the
     * header's is to the redo loop: recovery must not hand its xid out
     * again, and a standby must know it as running.  The header names the
     * backend that inserted the record, which for a group's records is not
     * the writer -- and a writer that only set properties inserts nothing
     * of its own before its commit record.  Without this a crash between
     * the journal's flush and that commit record leaves a durable entry
     * whose xid the next transaction takes, and commits.
     */
    {
        TransactionId writer = ((xl_pdb_csr_delta *) XLogRecGetData(record))->writer;

        if (TransactionIdIsNormal(writer))
        {
            AdvanceNextFullTransactionIdPastXid(writer);
            if (standbyState >= STANDBY_INITIALIZED)
                RecordKnownAssignedTransactionIds(writer);
        }
    }

    if (info == XLOG_PDB_CSR_PROPS)
    {
        /* The bytes into the blob log at the primary's offset first, then
         * the journal entry naming them, neither flushed:
         * the journal module flushes both at its cadence and checks the
         * unflushed window's bytes at the next startup.  A record whose
         * entry the journal already holds appends nothing, and a primary's
         * crash recovery replays mostly such records (its journal is
         * fsynced at PRE_COMMIT).  Where such a record carries bytes (a
         * tombstone carries none), they are compared with the blob log's
         * all the same and written where they differ: after a crash
         * they are there, but a base backup copies the journal and the
         * blob log at different moments, and can hold the entry without
         * the bytes. */
        xl_pdb_csr_delta *xlrec = (xl_pdb_csr_delta *) XLogRecGetData(record);
        Size   total = XLogRecGetDataLen(record);
        const char *bytes = (const char *) XLogRecGetData(record) + sizeof(xl_pdb_csr_delta);
        uint32 len = total > sizeof(xl_pdb_csr_delta) ? (uint32) (total - sizeof(xl_pdb_csr_delta)) : 0;
        GsJournalEntry e;

        pdb_csr_redo_props++;
        if (!gs_journal_redo_wants(xlrec->db_oid, (int) xlrec->graph_id,
                                   (uint64) record->EndRecPtr))
        {
            pdb_csr_redo_props_held++;
            if (xlrec->in_default)
            {
                int r = gs_blob_redo_restore(xlrec->db_oid, (int)xlrec->graph_id,
                                             (uint32)xlrec->provenance, xlrec->to_node, bytes, len,
                                             (uint64)record->EndRecPtr);

                if (r > 0)
                    pdb_csr_redo_blob_restored++;
                else if (r < 0)
                    ereport(WARNING, (errcode_for_file_access(),
                                      errmsg("CSR blob log redo write failed for edge %lld: %m",
                                             (long long)xlrec->edge_id)));
            }
            return;
        }
        if (xlrec->in_default)
        {
            pdb_csr_redo_blob_writes++;
            if (!gs_blob_redo_write(xlrec->db_oid, (int) xlrec->graph_id,
                                    (uint32) xlrec->provenance, xlrec->to_node, bytes, len,
                                    (uint64) record->EndRecPtr))
                ereport(WARNING,
                        (errcode_for_file_access(),
                         errmsg("CSR blob log redo write failed for edge %lld: %m",
                                (long long) xlrec->edge_id)));
        }
        memset(&e, 0, sizeof(e));
        e.xid       = xlrec->writer;
        e.op        = xlrec->op;
        e.edge_type = xlrec->edge_type;
        e.from_node = xlrec->from_node;
        e.to_node   = xlrec->to_node;
        e.edge_id   = xlrec->edge_id;
        e.lsn       = (uint64) record->EndRecPtr;
        e.in_default = xlrec->in_default;
        e.graph_id  = (uint32) xlrec->provenance;
        gs_journal_redo_append(xlrec->db_oid, (int) xlrec->graph_id, &e);
        return;
    }

    /*
     * Redo appends the mutation to the store's journal for the record's
     * (database, graph).  On a standby this is how the
     * topology arrives: the journal is what its backends replay under their
     * own commit log.  On a primary recovering from a crash the entry is
     * normally there already (the journal was fsynced at PRE_COMMIT, before
     * the commit record); the append compares the record's LSN with the
     * last entry the file holds and skips what is already journaled.  Plain
     * file I/O only: the startup process has no shared memory slot and no
     * catalogs.
     */
    {
        xl_pdb_csr_delta *xlrec = (xl_pdb_csr_delta *) XLogRecGetData(record);
        GsJournalEntry e;

        memset(&e, 0, sizeof(e));
        e.xid       = xlrec->writer;
        e.op        = xlrec->op;
        e.edge_type = xlrec->edge_type;
        e.from_node = xlrec->from_node;
        e.to_node   = xlrec->to_node;
        e.edge_id   = xlrec->edge_id;
        e.lsn       = (uint64) record->EndRecPtr;
        e.in_default = (info == XLOG_PDB_CSR_DELTA_V2) ? xlrec->in_default : 1;
        e.graph_id  = (info == XLOG_PDB_CSR_DELTA_V2)
                      ? (uint32) xlrec->provenance : (uint32) xlrec->graph_id;

        elog(DEBUG1, "pdb_csr_redo: db %u graph %d op %d edge %lld from %lld to %lld type %d lsn %X/%X",
             xlrec->db_oid, (int) xlrec->graph_id,
             (int) xlrec->op, (long long) xlrec->edge_id,
             (long long) xlrec->from_node,
             (long long) xlrec->to_node, (int) xlrec->edge_type,
             LSN_FORMAT_ARGS(record->EndRecPtr));

        gs_journal_redo_append(xlrec->db_oid, (int) xlrec->graph_id, &e);
    }
}

static void
pdb_csr_startup(void)
{
    pdb_csr_redo_props = pdb_csr_redo_props_held = pdb_csr_redo_blob_writes = 0;
    pdb_csr_redo_blob_restored = 0;
    gs_journal_startup();
}

static void
pdb_csr_cleanup(void)
{
    uint64 flushes, timer_flushes, cuts;

    gs_journal_redo_flush();
    /* Everything redo wrote is on disk: each journal's durable point at its
     * end, so a primary's first commits cut from here, not from nothing. */
    gs_journal_durable_after_recovery();
    gs_journal_redo_counters(&flushes, &timer_flushes, &cuts);
    if (pdb_csr_redo_props > 0 || cuts > 0)
        elog(LOG,
             "CSR redo: %llu property records, %llu already journaled, "
             "%llu blob writes, %llu flushes (%llu by the idle timer), "
             "%llu entries cut at startup, %llu journaled records' bytes "
             "written again",
             (unsigned long long)pdb_csr_redo_props, (unsigned long long)pdb_csr_redo_props_held,
             (unsigned long long)pdb_csr_redo_blob_writes, (unsigned long long)flushes,
             (unsigned long long)timer_flushes, (unsigned long long)cuts,
             (unsigned long long)pdb_csr_redo_blob_restored);
}

static void
pdb_csr_desc(StringInfo buf, XLogReaderState *record)
{
    char  *rec = XLogRecGetData(record);
    uint8  info = XLogRecGetInfo(record) & ~XLR_INFO_MASK;

    if (info == XLOG_PDB_CSR_DELTA || info == XLOG_PDB_CSR_DELTA_V2 ||
        info == XLOG_PDB_CSR_PROPS)
    {
        xl_pdb_csr_delta *xlrec = (xl_pdb_csr_delta *) rec;

        appendStringInfo(buf, "db %u graph %d op %d edge %lld from %lld to %lld type %d",
                         xlrec->db_oid, (int) xlrec->graph_id,
                         (int) xlrec->op,
                         (long long) xlrec->edge_id,
                         (long long) xlrec->from_node,
                         (long long) xlrec->to_node,
                         (int) xlrec->edge_type);
    }
    else if (info == XLOG_PDB_CSR_ROLL)
    {
        xl_pdb_csr_roll *xlrec = (xl_pdb_csr_roll *)rec;

        appendStringInfo(buf, "db %u graph %d segment %u%s", xlrec->db_oid, (int)xlrec->graph_id,
                         xlrec->seq, (xlrec->flags & XL_PDB_CSR_ROLL_TRUNCATE) ? " truncate" : "");
    }
    else if (info == XLOG_PDB_CSR_IDENTITY)
    {
        xl_pdb_csr_identity *xlrec = (xl_pdb_csr_identity *) rec;
        int     i;

        appendStringInfo(buf, "db %u legacy_ok %u provisional %u identity ", xlrec->db_oid,
                         (xlrec->flags & XL_PDB_IDENTITY_LEGACY_OK) ? 1u : 0u,
                         (xlrec->flags & XL_PDB_IDENTITY_PROVISIONAL) ? 1u : 0u);
        for (i = 0; i < GS_STORE_ID_LEN; i++)
            appendStringInfo(buf, "%02x", xlrec->store_id[i]);
    }
}

static const char *
pdb_csr_identify(uint8 info)
{
    switch (info & ~XLR_INFO_MASK)
    {
        case XLOG_PDB_CSR_DELTA:
            return "DELTA";
        case XLOG_PDB_CSR_DELTA_V2:
            return "DELTA_V2";
        case XLOG_PDB_CSR_PROPS:
            return "PROPS";
        case XLOG_PDB_CSR_IDENTITY:
            return "IDENTITY";
        case XLOG_PDB_CSR_ROLL:
            return "ROLL";
        default:
            return NULL;
    }
}

static const RmgrData pdb_csr_rmgr = {
    .rm_name      = PDB_CSR_RMGR_NAME,
    .rm_redo      = pdb_csr_redo,
    .rm_desc      = pdb_csr_desc,
    .rm_identify  = pdb_csr_identify,
    .rm_startup   = pdb_csr_startup,
    .rm_cleanup   = pdb_csr_cleanup,
    .rm_mask      = NULL,
    .rm_decode    = NULL,
};

/*
 * pdb_csr_register_rmgr — called from _PG_init.
 *
 * MUST be inside the shared_preload_libraries gate: RegisterCustomRmgr
 * requires process_shared_preload_libraries_in_progress and errors otherwise.
 * A resource manager that is not registered on every backend AND during
 * recovery cannot replay its own records, so this is not optional the way a
 * GUC default might be.
 */
void
pdb_csr_register_rmgr(void)
{
    RegisterCustomRmgr(PDB_CSR_RMGR_ID, &pdb_csr_rmgr);
}

