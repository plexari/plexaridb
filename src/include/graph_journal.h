/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 *
 * graph_journal.h — the graph store's journal, the delta's durable copy
 *
 * The journal is the store's half of point-in-time recovery, run in tandem
 * with PostgreSQL's own: PostgreSQL replays WAL to its target and leaves the
 * commit log (pg_xact) behind; the store's base file names the journal
 * position it was built from; and replay applies every journal entry after
 * that position whose transaction the recovered commit log says committed.  A
 * base backup copies the base and the journal as ordinary files under
 * $PGDATA/pdb_csr, so any backup tool carries them, and a standby receives
 * the same entries over streaming replication (the custom resource manager's
 * redo appends them to the standby's journal).
 *
 * On disk the journal for one (database, graph) is a sequence of files,
 * each named once and never renamed:
 *
 *     plexaridb_graph_store_<db>_<graph>.delta.<seq>
 *
 * The highest seq is the ACTIVE file, the one appends go to; the others
 * are retained history.  Names are immutable so a base backup walking the
 * directory never loses a file to a rename: a file created after the
 * backup's listing holds only entries the backup's recovery would drop,
 * and a file appended during the copy ends in a torn tail the CRC catches.
 * Every file starts with a GsJournalHeader carrying its sequence number and
 * holds fixed-width GsJournalEntry records, each with the committing
 * transaction id, the WAL position of its record (0 when none was written)
 * and a CRC.  A position in the journal is
 * (seq, entry index).  A roll opens the next seq once the active file
 * exceeds plexaridb.csr_journal_segment_mb.  Only a primary decides to
 * roll, and it writes a WAL record of each one; redo rolls where the
 * records say and never by size, so a position names the same entry on a
 * primary, its standbys and a restored backup.  Files below the live base's
 * position are pruned once they exceed plexaridb.csr_journal_keep_mb,
 * oldest first -- sized by the operator the way wal_keep_size is, because
 * a base backup older than the retained history cannot be brought forward.
 *
 * A build never truncates the journal: the new base records the position
 * it consumed up to, and the entries before it become history that only an
 * older base backup needs.
 */
#ifndef PDB_GRAPH_JOURNAL_H
#define PDB_GRAPH_JOURNAL_H

#include "postgres.h"
#include "access/xlogdefs.h"

/*
 * The store is ONE all-edges file per database: the graph-1 file serves
 * both as the default graph's store and as every named graph's.  Every
 * edge lives in the graph-1 store with its per-entry graph_id /
 * in_default, and query scoping is applied at READ time: the SQL path
 * emits pdb_scope_clause, and the direct-CSR fast path runs only in a
 * single-graph default catalog (pdb_use_junction_fastpath), where all
 * edges are the default graph anyway.  PDB_STORE_ALL_EDGES_GID is the
 * store's on-disk identity -- distinct from get_current_graph_id(), which is
 * the query's scoping graph.  Pinning the store to one file is what stops a
 * per-graph build from consuming the shared delta out from under another
 * graph's edges.  A WAL record names it too: redo routes on the record's
 * graph, and a journal under any other id is one nothing reads.
 */
#define PDB_STORE_ALL_EDGES_GID 1

#define GS_JOURNAL_MAGIC    0x50444244u  /* "PDBD" */
#define GS_JOURNAL_VERSION  5u           /* the format written: its header
                                          * carries the store's identity */
#define GS_JOURNAL_VERSION_V4 4u         /* the format before it: the
                                          * watermark and no identity; read,
                                          * never written */
#define GS_JOURNAL_VERSION_V3 3u         /* the format before that: segments,
                                          * an LSN and a CRC per entry, and no
                                          * watermark; read, never written */
#define GS_JOURNAL_HDR_V3   16           /* that format's header size, where
                                          * its entries start */
#define GS_JOURNAL_HDR_V4   24           /* version 4's header size */

/* The store's identity: a random value per database, held in the
 * extension's pdb_store_identity row and written into every base and
 * journal file header the store creates (graph_store.c, the store identity
 * section).  A file of another identity belongs to an earlier database
 * that had the same OID. */
#define GS_STORE_ID_LEN     16

/* The file was begun by a TRUNCATE: its watermark is the LSN of the roll's
 * record, above whatever the file before it holds, and so says nothing about
 * how far that one was filled. */
#define GS_JOURNAL_BY_TRUNCATE 1u

typedef struct GsJournalHeader
{
    uint32  magic;
    uint32  version;
    uint32  seq;            /* this file's sequence number, 1-based */
    uint32 flags;           /* GS_JOURNAL_BY_TRUNCATE, or 0 */
    uint64  watermark;      /* every WAL record at or below this LSN is
                             * journaled in an earlier segment, or belongs to
                             * no journal this file continues (a new journal
                             * takes the WAL's insert position).  Redo appends
                             * only entries past it, so a crash at a segment's
                             * start cannot re-append the segment before it.
                             * A file in the version 3 format reads as 0. */
    uint8   store_id[GS_STORE_ID_LEN];  /* the store's identity (version 5
                                         * on); a reader takes a file only
                                         * when it is its own store's */
    uint64  identity_lsn;   /* the LSN of the identity's WAL record the file
                             * was made under (version 5 on): redo of a later
                             * record of another identity removes the file,
                             * of an earlier one keeps it */
} GsJournalHeader;

typedef struct GsJournalEntry
{
    uint32  xid;            /* TransactionId of the committing writer */
    int8    op;             /* DELTA_OP_ADD (1) / DELTA_OP_DEL (2) */
    int8    in_default;     /* the edge's default-graph bit */
    int16   edge_type;      /* the relationship's type; on a property
                             * version, what it did (GS_PROPS_INSERT and the
                             * others below), on a node's add what changed */
    int64   from_node;
    int64   to_node;
    int64   edge_id;
    uint64  lsn;            /* end LSN of the WAL record describing this
                             * entry; 0 when no record was written
                             * (csr_wal_enabled off at the time) */
    uint32  crc;            /* CRC-32C over the entry with crc = 0 */
    uint32  graph_id;       /* the edge's provenance graph */
} GsJournalEntry;

/* The entry's op: every fixed-size format (delta, journal, WAL, segment)
 * carries these values. */
#define DELTA_OP_ADD    1
#define DELTA_OP_DEL    2
/* An edge's property version, its bytes in the blob log.  The entry's
 * fields are reused, so every fixed-size format (delta, journal, WAL,
 * segment) carries it unchanged: from_node = the edge's owner (the segment
 * key), to_node = the record's offset in the blob log (-1 for a tombstone),
 * graph_id = the blob log's seq, in_default = 1 for a version and 0 for a
 * tombstone, edge_id = the edge, edge_type = what the version did: -1
 * unknown (a version written before the distinction), -2 an update of a
 * payload the edge had, -3 the edge's first payload (GS_PROPS_UNKNOWN,
 * GS_PROPS_UPDATE, GS_PROPS_INSERT below); a journal scan refuses any other
 * value.  A tombstone is written as -2.  Every topology reader skips the op
 * at its choke point. */
#define DELTA_OP_PROPS  3
/* The node ops, reusing the same fields so every fixed-size format
 * carries them unchanged.  NODE_ADD: edge_id = the node, edge_type = -1,
 * to_node = its record's offset in the blob log (-1 when it has none),
 * graph_id = the blob log's seq, in_default = 1 when it has a record; the
 * record holds the node's type and membership.
 * NODE_DEL: edge_id = the node.  NODE_PROPS: edge_id = the node, to_node =
 * the record's offset in the blob log (-1 for a tombstone), graph_id = the
 * blob log's seq, in_default = 1 for a version and 0 for a tombstone.
 * from_node is the node itself on all three: it is the segment key a fold
 * files the entry under. */
#define DELTA_OP_NODE_ADD    4
#define DELTA_OP_NODE_DEL    5
#define DELTA_OP_NODE_PROPS  6

/*
 * Only ADD and DEL are edge topology.  Every other op must be skipped by a
 * topology reader at its choke point, and the readers ask this predicate
 * rather than naming the ops they know: an op added later is non-topology
 * by default, which is the safe answer.  Reading a node entry as an edge
 * returns a wrong answer with no error -- the failure a storage engine
 * must never produce -- and it is what a missed choke point produces.
 */
#define GS_OP_IS_TOPOLOGY(op)  ((op) == DELTA_OP_ADD || (op) == DELTA_OP_DEL)
/* What a NODE_ADD entry's edge_type says of the version it replaces.  Always
 * negative, so nothing takes it for a relationship type: -1, anything may
 * differ (every new node, and a version whose type, labels or membership
 * changed); below it, only properties differ, and the mask holds the bit of
 * every top-level key added, removed or changed. */
#define GS_NODE_CHANGED_ANY        ((int16) -1)
#define GS_NODE_CHANGED_BITS       14
#define GS_NODE_CHANGED_OF(mask)   ((int16) (-2 - (int) (mask)))
#define GS_NODE_CHANGED_MASK(et)   ((uint16) (-2 - (int) (et)))
#define GS_OP_IS_NODE(op)      ((op) >= DELTA_OP_NODE_ADD && (op) <= DELTA_OP_NODE_PROPS)
/* The ops whose bytes live in the blob log: logged after their record. */
#define GS_OP_HAS_BLOB(op)     ((op) == DELTA_OP_PROPS || (op) == DELTA_OP_NODE_PROPS || \
                                (op) == DELTA_OP_NODE_ADD)
#define GS_PROPS_IS_TOMBSTONE(e) ((e)->in_default == 0)
/* What an edge's property version (DELTA_OP_PROPS) did, in its otherwise
 * unused edge_type: every fixed-size format carries it unchanged, and no
 * byte is added.  The commit's identity check counts an insert as a
 * competing payload and passes over an update (graph_store.c, gs_claim).
 * UNKNOWN is what a version written before the distinction carries, and
 * any writer that does not say: it is counted, as an insert would be, so
 * an old entry fails closed.  A reader refuses any other value
 * (GS_PROPS_KIND_VALID). */
#define GS_PROPS_UNKNOWN    ((int16) -1)
#define GS_PROPS_UPDATE     ((int16) -2)    /* the edge had a payload */
#define GS_PROPS_INSERT     ((int16) -3)    /* the edge's first payload */
#define GS_PROPS_KIND_VALID(et) \
    ((et) == GS_PROPS_UNKNOWN || (et) == GS_PROPS_UPDATE || (et) == GS_PROPS_INSERT)
#define GS_PROPS_IS_INSERT(et)  ((et) == GS_PROPS_INSERT || (et) == GS_PROPS_UNKNOWN)

/* A position in the journal: entry index `offset` within segment `seq`.
 * seq 0 means "before every segment" (offset ignored). */
typedef struct GsJournalPos
{
    uint32  seq;
    int64   offset;
} GsJournalPos;

typedef enum GsJournalStatus
{
    GS_JOURNAL_OK = 0,
    GS_JOURNAL_MISSING_SEGMENT, /* a segment in the chain is gone (pruned or
                                 * not in the backup): the history is broken */
    GS_JOURNAL_TORN,            /* the journal ended in a partial or corrupt
                                 * entry, as a crash in the middle of an
                                 * append leaves it; everything before it was
                                 * delivered */
    GS_JOURNAL_DAMAGED,         /* an entry that was whole once cannot be read
                                 * or fails its checksum: entries follow it, or
                                 * it was flushed.  The history after it is
                                 * unknown (gs_journal_damage names it) */
    GS_JOURNAL_BAD_FORMAT       /* unknown magic or version */
} GsJournalStatus;

/* Return false to stop the scan early (the scan then reports GS_JOURNAL_OK). */
typedef bool (*GsJournalEntryCb)(const GsJournalEntry *e, const GsJournalPos *at,
                                 void *arg);

extern int plexaridb_csr_journal_segment_mb;
extern int plexaridb_csr_redo_flush_records;
extern int plexaridb_csr_redo_flush_ms;
extern int plexaridb_csr_journal_keep_mb;
extern int plexaridb_csr_pin_journal_max_mb;
extern Size gs_journal_shmem_size(void);
extern void gs_journal_shmem_init(void);
/* The hold a running base backup places on the store's files
 * (graph_backup_hold.c). */
extern int plexaridb_backup_hold_max_mb;
extern Size gs_backup_hold_shmem_size(void);
extern void gs_backup_hold_shmem_init(void);
extern void gs_backup_hold_note_start(void);
extern void gs_backup_hold_note_stop(void);
extern bool gs_backup_hold_active(int *pid);
extern void gs_backup_hold_set_aside(void);
extern bool gs_backup_hold_first_report(int pid);
/* The journal flusher's settings and entry points, defined in
 * graph_store_flusher.c; graph_store.c runs its lap and disarms it. */
extern bool plexaridb_csr_journal_flush_at_commit;
/* With group publish on, one committer publishes the delta entries of the
 * committers waiting behind it (graph_store.c). */
extern bool plexaridb_csr_group_publish;
extern int  plexaridb_csr_group_publish_delay;
/* Testing only (plexaridb.debug_claim_path): which commit-check path a
 * test forces.  OFF changes nothing.  JOURNAL makes the identity check
 * read the journal, as when the ring of recent claims no longer reaches
 * back.  GROUP_HOLD makes a group publish's leader and members wait on
 * the reserved advisory key below before the leader publishes, a wait the
 * isolation tester sees.  Neither changes an answer, only which path finds
 * it.  UNKNOWN_KIND stages an edge's property version as GS_PROPS_UNKNOWN,
 * as a writer from before inserts were told from updates did, so a test
 * can show such a version is counted. */
#define PDB_CLAIM_PATH_OFF          0
#define PDB_CLAIM_PATH_JOURNAL      1
#define PDB_CLAIM_PATH_GROUP_HOLD   2
#define PDB_CLAIM_PATH_UNKNOWN_KIND 3
extern int  pdb_debug_claim_path;
/* The advisory key GROUP_HOLD waits on, "PDBCLAIM" as a bigint, taken as
 * pg_advisory_lock(x'504442434C41494D'::bigint) takes it: reserved for the
 * test that holds it, and used by no other code. */
#define PDB_DEBUG_GROUP_HOLD_KEY  UINT64CONST(0x504442434C41494D)
extern int plexaridb_csr_journal_flush_ms;
extern void pdb_store_flusher_register_gucs(void);
extern void pdb_store_flusher_register_worker(void);
extern void graph_store_flusher_lap(bool flush_written);
extern void graph_store_flusher_disarm(void);

extern const char *gs_journal_active_path(Oid db, int graph_id);
extern const char *gs_journal_segment_path(Oid db, int graph_id, uint32 seq);
/* The blob log beside a journal file, which holds property versions and
 * node records. */
extern const char *gs_blob_segment_path(Oid db, int graph_id, uint32 seq);
extern int64 gs_blob_append(Oid db, int graph_id, uint32 seq, const void *bytes, uint32 len);
extern int   gs_blob_open_append(Oid db, int graph_id, uint32 seq);
/* One publish's appends to a blob log, gathered and written in large
 * writes.  The first record's offset comes from one lseek, and each later
 * one's from the bytes before it.  The caller holds the store slot's lock,
 * which every appender takes, and flushes before it writes a journal entry
 * that names a record. */
typedef struct GsBlobBatch
{
    int     fd;
    bool    started;        /* set once `next` holds the file's end */
    off_t   next;           /* the next record's offset */
    char   *buf;
    size_t  len;
    size_t  cap;
    bool    keep;           /* written records go to this backend's record cache */
    Oid     db;
    int     graph_id;
    uint32  seq;
    int     nkept;
} GsBlobBatch;
extern void  gs_blob_batch_init(GsBlobBatch *b, int fd);
extern void  gs_blob_batch_keep(GsBlobBatch *b, Oid db, int graph_id, uint32 seq);
extern int64 gs_blob_batch_add(GsBlobBatch *b, const void *bytes, uint32 len);
extern bool  gs_blob_batch_flush(GsBlobBatch *b);
extern void  gs_blob_batch_free(GsBlobBatch *b);
extern bool  gs_blob_read(Oid db, int graph_id, uint32 seq, int64 offset, void **bytes_out, uint32 *len_out);
extern bool  gs_blob_read_once(Oid db, int graph_id, uint32 seq, int64 offset, void **bytes_out, uint32 *len_out);
/* The read side keeps two caches, records by address and open read
 * descriptors.  Both reset when the store's stamp changes, which the caller
 * reports with gs_blob_cache_stamp before each read; the descriptors also
 * close at every transaction end. */
extern void  gs_blob_cache_reset(void);
extern void  gs_blob_cache_stamp(uint64 stamp);
extern void  gs_blob_read_end_xact(void);
extern void  gs_blob_cache_counters(int64 *hits, int64 *misses);
extern void  gs_blob_window_counters(int64 *reads, int64 *served);
extern bool  gs_blob_redo_write(Oid db, int graph_id, uint32 seq, int64 offset,
                                const void *bytes, uint32 len, uint64 lsn);
extern int gs_blob_redo_restore(Oid db, int graph_id, uint32 seq, int64 offset, const void *bytes,
                                uint32 len, uint64 lsn);
extern uint32 gs_journal_entry_crc(const GsJournalEntry *e);
extern bool gs_journal_entry_valid(const GsJournalEntry *e);

/* The writer side, called by the primary's publish at PRE_COMMIT under the
 * store slot's lock.  *created_out says the call created the file, whose
 * directory entry is not on disk until the directory is flushed. */
extern int  gs_journal_open_append(Oid db, int graph_id, uint32 *seq_out, bool *created_out);
/* Returns true when it rolled to a new file, whose seq is one past the
 * active one it found. */
extern bool gs_journal_roll_if_needed(Oid db, int graph_id, const GsJournalPos *base_pos);
extern int64 gs_journal_fd_entries(int fd);
extern off_t gs_journal_fd_hdr_size(int fd);
extern void gs_journal_roll(Oid db, int graph_id, const GsJournalPos *base_pos, bool truncate);
extern void gs_journal_prune(Oid db, int graph_id, const GsJournalPos *base_pos);
/* Defined in graph_store.c.  A transaction may pin a base version for its
 * parallel workers, which keeps the journal from that base's position.  The
 * first returns the oldest position such a pin still claims, with a
 * reader's pid; the second drops the oldest claim once the journal kept
 * for it exceeds the retention budget by plexaridb.csr_pin_journal_max_mb. */
extern bool graph_store_pinned_journal_floor(Oid db, GsJournalPos *pos, int *pid);
extern bool graph_store_pin_drop_oldest(Oid db, int *pid);

/* Set *pos to the journal's end: the active file's seq and entry count. */
extern void gs_journal_tail_pos(Oid db, int graph_id, GsJournalPos *pos);
extern uint64 gs_journal_dir_scan_count(void);   /* session counter of directory scans */

/* Read entries from `from` (inclusive) to `until` (exclusive; NULL means the
 * end), across files, checking every CRC.  On GS_JOURNAL_MISSING_SEGMENT,
 * *missing_seq names the missing file. */
extern GsJournalStatus gs_journal_scan(Oid db, int graph_id, GsJournalPos from,
                                       const GsJournalPos *until,
                                       GsJournalEntryCb cb, void *arg,
                                       uint32 *missing_seq);

/* What the last scan that returned GS_JOURNAL_DAMAGED in this process met: the
 * file, the entry and what is wrong with it, for an error message. */
extern const char *gs_journal_damage(void);
/* Whether that damage would no longer show once something is appended: a caller
 * that holds writers off marks the journal broken before it lets them go. */
extern bool gs_journal_damage_fades(void);

/* Cut a file at an entry index (everything from it on is dropped). */
extern void gs_journal_truncate_at(Oid db, int graph_id, uint32 seq, int64 entry_index);
/* Cut the journal at a position: the entry there and everything after it in
 * that file and in every later segment is dropped (the future-timeline cut
 * after a point-in-time recovery). */
extern void gs_journal_cut_after(Oid db, int graph_id, const GsJournalPos *at);
/* Count the entries in [from, to) from file sizes, with no CRC pass. */
extern int64 gs_journal_entries_between(Oid db, int graph_id,
                                        const GsJournalPos *from, const GsJournalPos *to);
/* Set *out to the position n entries after `from`; file sizes decide where
 * each file ends. */
extern void gs_journal_advance(Oid db, int graph_id, const GsJournalPos *from,
                               int64 n, GsJournalPos *out);
/* Compare two positions, by seq and then by offset. */
extern int gs_journal_pos_cmp(const GsJournalPos *a, const GsJournalPos *b);
/* Whether the journal still holds every entry after a position. */
extern bool gs_journal_holds_from(Oid db, int graph_id, const GsJournalPos *from);

/* A journal that lost saved entries, or that redo could not complete, is
 * marked broken, and scans refuse it.  Redo clears the marker when it repairs
 * the loss it made it for, and when it replays a TRUNCATE; so does a TRUNCATE
 * itself.  A build clears it too, but only one from heap tables gets that far:
 * one from the store reads the journal, and refuses. */
extern bool gs_journal_is_broken(Oid db, int graph_id);
extern void gs_journal_mark_broken(Oid db, int graph_id, const char *why);
extern bool gs_journal_broken_reason(Oid db, int graph_id, char *buf, size_t len);
extern void gs_journal_clear_broken(Oid db, int graph_id);
/* A store file's path from the data directory on, for a message a client sees. */
extern const char *gs_journal_shown_path(const char *path);

/* Flush the directory the journals live in, after a file is created or
 * unlinked. */
extern void gs_journal_fsync_dir(void);

/*
 * The durable point: per store, the journal position up to which the
 * journal, every blob record its entries name, and the WAL up to the last
 * entry's LSN are all on disk.  A journal a commit begins has one, at its
 * start, before its first entry; one that redo begins gets it at the end of
 * recovery.  Every flush of the journal moves it, and
 * every start cuts the journal back to it (the postmaster, before any
 * process reads the store), so an entry the kernel wrote back ahead of its
 * WAL -- a transaction that never committed -- never survives a crash, and
 * redo refills everything above it from the WAL.  Two alternating records
 * in separate sectors, each with a counter and a CRC: a torn write damages
 * the one being written, never the other.
 */
extern void gs_journal_durable_write(Oid db, int graph_id, const GsJournalPos *pos, uint64 lsn);
/* Returns 1, with the durable point, when a valid record exists; 0 when
 * there is no file; -1 when the file has no valid record. */
extern int  gs_journal_durable_read(Oid db, int graph_id, GsJournalPos *pos, uint64 *lsn);
/* The LSN of the last entry before a position, or its file's watermark. */
extern uint64 gs_journal_lsn_at(Oid db, int graph_id, const GsJournalPos *pos);
extern void gs_journal_durable_cut_all(void);       /* the postmaster, every start */
extern void gs_journal_durable_after_recovery(void);   /* the end of recovery */

/* The recovery side, run in the startup process with no shared memory and
 * no catalogs. */
extern void gs_journal_startup(void);

/* The store's identity (graph_store.c).  gs_store_identity_matches: does a
 * file that carries an identity (has_id) or none (a format older than
 * identities) belong to this backend's store?  Only the backend's cached
 * identity is read, never the catalog.  gs_store_identity_stamp: the
 * identity a backend stamps into a file it creates for its own database,
 * and the LSN of the identity's WAL record it writes and flushes first;
 * false when the identity is not known.  gs_store_files_reconcile:
 * classify db's files against an identity and, with may_remove, remove the
 * ones that are not its own; with a valid older_than, only those made
 * under an identity record below that LSN, and none without an identity;
 * the number removed.  graph_store_redo_identity_slot: redo's release of
 * db's delta slot when its identity changed. */
extern bool gs_store_identity_matches(bool has_id, const uint8 *id);
extern bool gs_store_identity_stamp(Oid db, uint8 *id, uint64 *lsn);
extern int  gs_store_files_reconcile(Oid db, const uint8 *id, bool legacy_ok,
                                     bool may_remove, XLogRecPtr older_than,
                                     bool *ours_out);
extern void graph_store_redo_identity_slot(Oid db, const uint8 *id);

/* The identity's WAL record (pdb_csr_rmgr.c) and its redo here: written
 * before a store creates a file under an identity, or removes files of
 * another; redo removes db's files of another identity made under an
 * earlier record and forgets what it held of db.  provisional: the
 * identity is a row the writing transaction has not committed, and redo
 * removes nothing for it. */
extern bool gs_journal_file_identity(const char *path, bool *has_id, uint8 *id, uint64 *lsn);
extern XLogRecPtr pdb_csr_log_identity(Oid db, const uint8 *id, bool legacy_ok,
                                       bool provisional);
extern void gs_journal_redo_identity(Oid db, const uint8 *id, bool legacy_ok,
                                     bool provisional, XLogRecPtr lsn);
extern bool gs_journal_redo_wants(Oid db, int graph_id, uint64 lsn);
extern void gs_journal_redo_append(Oid db, int graph_id, const GsJournalEntry *e);
/* The roll's WAL record (pdb_csr_rmgr.c) and its redo here: a primary
 * writes it before it makes the segment seq, and redo makes a segment only
 * when it replays one, so a journal position names the same entry on a
 * primary and on everything that replays its WAL. */
extern XLogRecPtr pdb_csr_log_roll(Oid db, int graph_id, uint32 seq, bool truncate);
extern void gs_journal_redo_roll(Oid db, int graph_id, uint32 seq, uint64 lsn, bool truncate);
/* What the base of db's store names: the journal file it goes on from (0: no
 * base), and the store's identity (graph_store.c). */
extern uint32 graph_store_redo_base_seq(Oid db);
extern bool graph_store_redo_base_identity(Oid db, uint8 *id, uint64 *lsn);
/* Redo of a TRUNCATE's roll to segment seq: db's store, whose identity is
 * id, is emptied as the TRUNCATE emptied the primary's (graph_store.c). */
extern void graph_store_redo_truncate(Oid db, uint32 seq, const uint8 *id);
extern void gs_journal_redo_flush(void);
extern void gs_journal_redo_counters(uint64 *flushes, uint64 *timer_flushes, uint64 *cuts);

#endif /* PDB_GRAPH_JOURNAL_H */
