/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 *
 * graph_journal.c — the CSR store's durable mutation journal: file format,
 * segments, retention, position-based scans, and the redo-side append.
 *
 * See graph_journal.h for the model.  Two rules this file keeps that the
 * callers rely on:
 *
 *   1. Append-only, CRC per entry.  A file is never rewritten in place; a
 *      torn tail (crash mid-write, a backup copied mid-append) is detected by
 *      the CRC and everything before it is good.  A bad entry that is not the
 *      tail is damage (gs_journal_entry_damaged): a scan reports it, and the
 *      good entries after it are cut away only by a recovery whose WAL holds
 *      them all and appends them again.
 *   2. No truncation on the write path.  Consumption is a position recorded
 *      in the store's base header, not a change to the journal.  The only
 *      cuts are the future-transaction cut after a point-in-time recovery
 *      (gs_journal_truncate_at) and retention pruning of whole segments
 *      below the live base's position.
 *
 * Everything here is plain file I/O so the startup process can call the
 * redo side during recovery, before shared memory or catalogs are usable.
 */
#include "postgres.h"

#include <dirent.h>
#include <limits.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <unistd.h>
#ifdef __SSE4_2__
#include <nmmintrin.h>
#endif

#include "access/transam.h"
#include "access/xlog.h"
#include "catalog/pg_control.h"
#include "common/controldata_utils.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "utils/builtins.h"
#include "port/atomics.h"
#include "port/pg_crc32c.h"
#include "storage/fd.h"
#include "storage/ipc.h"
#include "storage/proc.h"
#include "storage/shmem.h"
#include "utils/hsearch.h"
#include "utils/memutils.h"
#include "utils/timeout.h"
#include "utils/timestamp.h"

#include "graph_journal.h"

/* graph_store.c owns the directory choice (plexaridb.store_directory or
 * $PGDATA/pdb_csr) and creates it on first use. */
extern const char *graph_store_dir_public(void);

int plexaridb_csr_journal_segment_mb = 64;
int plexaridb_csr_journal_keep_mb = 1024;
int plexaridb_csr_pin_journal_max_mb = 1024;

/* ---- paths ------------------------------------------------------------- */

static uint32 gs_journal_active_seq(Oid db, int graph_id, int64 *entries_out);
static int64 gs_journal_truncate_file(const char *path, int64 entry_index, int elevel);
static bool gs_redo_mark_covers(Oid db, int graph_id, uint64 *lsn);
static const char *gs_redo_mark_path(Oid db, int graph_id);
static int gs_journal_durable_read_file(const char *path, GsJournalPos *pos, uint64 *lsn);

/* The active file: the highest seq, or the first file's name when there is
 * none yet. */
const char *
gs_journal_active_path(Oid db, int graph_id)
{
    uint32 seq = gs_journal_active_seq(db, graph_id, NULL);

    return gs_journal_segment_path(db, graph_id, seq ? seq : 1);
}

const char *
gs_journal_segment_path(Oid db, int graph_id, uint32 seq)
{
    static char buf[MAXPGPATH];

    snprintf(buf, sizeof(buf), "%s/plexaridb_graph_store_%u_%d.delta.%08u",
             graph_store_dir_public(), db, graph_id, seq);
    return buf;
}

/* The blob log beside a journal segment: the bytes of the property
 * versions and node records whose journal entries name this seq.  Rolled
 * and pruned with the segment; created by the first append. */
const char *
gs_blob_segment_path(Oid db, int graph_id, uint32 seq)
{
    static char buf[MAXPGPATH];

    snprintf(buf, sizeof(buf), "%s/plexaridb_graph_store_%u_%d.blob.%08u",
             graph_store_dir_public(), db, graph_id, seq);
    return buf;
}

/* A blob record: the length, a CRC-32C over the bytes, the bytes. */
typedef struct GsBlobHeader
{
    uint32  len;
    uint32  crc;
} GsBlobHeader;

/*
 * A record length a reader accepts: at least one byte, at most max.  A
 * length of zero is lost bytes, not an empty version: the checksum of no
 * bytes is zero, so a zeroed header would pass it, and no writer appends
 * one (gs_blob_append and its kin refuse).
 */
static inline bool
gs_blob_len_ok(uint32 len, uint64 max)
{
    return len > 0 && (uint64) len <= max;
}

/*
 * The CRC-32C of a buffer, the value PostgreSQL's COMP_CRC32C gives.  On
 * x86-64 it is computed here: that macro calls a function whose name
 * depends on how the server was built (pg_comp_crc32c where it picks the
 * instruction at run time, pg_comp_crc32c_sse42 where it was compiled for a
 * CPU that has it, as RHEL's are), so a library built against one server
 * would not load in the other.  An assertion build compares the two.
 */
static pg_crc32c
gs_crc32c(const void *data, size_t len)
{
    pg_crc32c crc;
#ifdef __SSE4_2__
    const unsigned char *p = data;
    size_t left = len;
    uint64 wide;

    INIT_CRC32C(crc);
    wide = crc;
    for (; left >= sizeof(uint64); p += sizeof(uint64), left -= sizeof(uint64))
    {
        uint64 word;

        memcpy(&word, p, sizeof(word));
        wide = _mm_crc32_u64(wide, word);
    }
    crc = (pg_crc32c)wide;
    for (; left > 0; p++, left--)
        crc = _mm_crc32_u8(crc, *p);
    FIN_CRC32C(crc);
#ifdef USE_ASSERT_CHECKING
    {
        pg_crc32c server;

        INIT_CRC32C(server);
        COMP_CRC32C(server, data, len);
        FIN_CRC32C(server);
        Assert(EQ_CRC32C(crc, server));
    }
#endif
#else
    INIT_CRC32C(crc);
    COMP_CRC32C(crc, data, len);
    FIN_CRC32C(crc);
#endif
    return crc;
}

static uint32
gs_blob_crc(const void *bytes, uint32 len)
{
    return (uint32)gs_crc32c(bytes, len);
}

/*
 * gs_blob_append -- append one record to the blob log of seq and return the
 * record's offset (its header's), or -1 with errno set.  The caller holds
 * the store's slot lock: no other backend appends to this database's log,
 * so the offset read before the write is the record's.  fsynced: a journal
 * entry naming the offset is written only after this returns.
 */
int64
gs_blob_append(Oid db, int graph_id, uint32 seq, const void *bytes, uint32 len)
{
    int     fd = open(gs_blob_segment_path(db, graph_id, seq),
                      O_WRONLY | O_CREAT | O_APPEND, 0600);
    off_t   at;
    GsBlobHeader h;
    struct iovec iov[2];

    if (len == 0)               /* the readers refuse 0 as lost bytes */
    {
        if (fd >= 0)
            close(fd);
        errno = EINVAL;
        return -1;
    }
    if (fd < 0)
        return -1;
    at = lseek(fd, 0, SEEK_END);
    if (at < 0)
    {
        int e = errno; close(fd); errno = e;
        return -1;
    }
    h.len = len;
    h.crc = gs_blob_crc(bytes, len);
    iov[0].iov_base = &h;           iov[0].iov_len = sizeof(h);
    iov[1].iov_base = (void *) bytes; iov[1].iov_len = len;
    if (writev(fd, iov, 2) != (ssize_t) (sizeof(h) + len) || pg_fsync(fd) != 0)
    {
        int e = errno; close(fd); errno = e;
        return -1;
    }
    close(fd);
    return (int64) at;
}

/*
 * The batched form of gs_blob_append, for a commit that stages many
 * records: the log opened once, each record appended without a sync.  The
 * per-record fsync above costs one disk flush per record, which dominates
 * a large commit.  The durability argument needs only that a committed
 * entry's bytes are durable, and a publish flushes the log and then the
 * journal before its commit record is written (gs_journal_make_durable,
 * graph_store.c).  An entry can reach the disk ahead of its bytes only
 * for a transaction that never committed, and replay's clog test drops it.
 */
int
gs_blob_open_append(Oid db, int graph_id, uint32 seq)
{
    return open(gs_blob_segment_path(db, graph_id, seq),
                O_WRONLY | O_CREAT | O_APPEND, 0600);
}

/*
 * The gathered appends of a publish that stages many records (the log
 * opened by gs_blob_open_append).  Appending one record at a time would
 * cost an lseek and a writev per record, under the slot lock every other
 * committer waits on.  The records are the same bytes at the same offsets,
 * written in a few large writes instead.
 * GS_BLOB_BATCH_BYTES bounds the buffer; a record larger than it is
 * written from its own bytes.
 */
#define GS_BLOB_BATCH_BYTES (1024 * 1024)

void
gs_blob_batch_init(GsBlobBatch *b, int fd)
{
    memset(b, 0, sizeof(*b));
    b->fd = fd;
}

/* Every byte of buf[0..len) at the file's end: write(2) of a regular file
 * returns short only on an error or a full disk, retried until either. */
static bool
gs_blob_write_all(int fd, const char *buf, size_t len)
{
    while (len > 0)
    {
        ssize_t w = write(fd, buf, len);

        if (w < 0)
        {
            if (errno == EINTR)
                continue;
            return false;
        }
        if (w == 0)
        {
            errno = ENOSPC;
            return false;
        }
        buf += w;
        len -= (size_t) w;
    }
    return true;
}

/*
 * A writer's next statement often reads the node it wrote last: the
 * version its own commit appended.  Reading that back from the log would
 * cost an open, a read and a close in every transaction of a session that
 * writes one node after another.  So a small publish keeps what it wrote in
 * the backend's record cache, under the address a reader will ask for.
 *
 * Kept only after the write returned: the bytes at that offset are then
 * these bytes for as long as the log stands, whether or not the
 * transaction commits (an entry names a record only for a transaction
 * that did).  A record buffered and never written is not kept -- another
 * commit's record takes its offset.  The caller stamps the cache with the
 * store's identity first (gs_blob_cache_stamp), as a reader does.
 * GS_BLOB_KEEP_RECORDS bounds it: a bulk load reads none of its records
 * back and would only turn the cache over.
 */
#define GS_BLOB_KEEP_RECORDS 64

struct GsBlobKey;
static void gs_blob_cache_put(const struct GsBlobKey *k, const char *bytes, uint32 len);

void
gs_blob_batch_keep(GsBlobBatch *b, Oid db, int graph_id, uint32 seq)
{
    b->keep = true;
    b->db = db;
    b->graph_id = graph_id;
    b->seq = seq;
    b->nkept = 0;
}

static void gs_blob_batch_keep_written(const GsBlobBatch *b, int *nkept);

bool
gs_blob_batch_flush(GsBlobBatch *b)
{
    bool    ok = true;

    if (b->len > 0)
    {
        ok = gs_blob_write_all(b->fd, b->buf, b->len);
        if (ok && b->keep && b->nkept < GS_BLOB_KEEP_RECORDS)
            gs_blob_batch_keep_written(b, &b->nkept);
    }
    b->len = 0;
    return ok;
}

/* The record's offset (its header's), or -1 with errno set. */
int64
gs_blob_batch_add(GsBlobBatch *b, const void *bytes, uint32 len)
{
    GsBlobHeader h;
    size_t  need = sizeof(h) + (size_t) len;
    int64   at;

    if (len == 0)               /* the readers refuse 0 as lost bytes */
    {
        errno = EINVAL;
        return -1;
    }
    if (!b->started)
    {
        off_t   end = lseek(b->fd, 0, SEEK_END);

        if (end < 0)
            return -1;
        b->next = end;
        b->started = true;
    }
    h.len = len;
    h.crc = gs_blob_crc(bytes, len);
    at = (int64) b->next;
    if (b->len + need > GS_BLOB_BATCH_BYTES && !gs_blob_batch_flush(b))
        return -1;
    if (need > GS_BLOB_BATCH_BYTES)
    {
        struct iovec iov[2];
        ssize_t w;

        iov[0].iov_base = &h;               iov[0].iov_len = sizeof(h);
        iov[1].iov_base = (void *) bytes;   iov[1].iov_len = len;
        w = writev(b->fd, iov, 2);
        if (w != (ssize_t) need)
        {
            if (w >= 0)
                errno = ENOSPC;
            return -1;
        }
    }
    else
    {
        if (b->buf == NULL)
        {
            b->cap = GS_BLOB_BATCH_BYTES;
            b->buf = MemoryContextAlloc(TopTransactionContext, b->cap);
        }
        memcpy(b->buf + b->len, &h, sizeof(h));
        memcpy(b->buf + b->len + sizeof(h), bytes, len);
        b->len += need;
    }
    b->next += (off_t) need;
    return at;
}

void
gs_blob_batch_free(GsBlobBatch *b)
{
    if (b->buf != NULL)
        pfree(b->buf);
    b->buf = NULL;
    b->len = b->cap = 0;
}

/* ---- the read side's caches ---------------------------------------------
 *
 * A record never changes at its address: the log is append-only, and a
 * seq is not reused while the store it belongs to lives.  So a backend
 * keeps the records it has read, keyed by address, and keeps its read
 * descriptors open for the transaction.  Under sustained writes the same
 * few thousand records -- the nodes written since the build -- are read
 * by every statement (a value probe checks every touched node's label and
 * key).  Uncached, each read is an open, two preads and a close, and on
 * a large graph those syscalls are a large share of a one-hop read.
 *
 * The record cache and the descriptors are reset when the store's stamp
 * changes (gs_blob_cache_stamp, called with every read by the store: a
 * drop and re-create of the store restarts the seqs and offsets), and the
 * cache past its byte budget; the descriptors also close at every
 * transaction end, so a segment pruned under a reader is released by it
 * within one transaction.
 * ------------------------------------------------------------------------- */

#define GS_BLOB_CACHE_BUDGET   (32 * 1024 * 1024)  /* bytes of cached records */
#define GS_BLOB_CACHE_MAX_REC  (64 * 1024)         /* a larger record is read each time */
#define GS_BLOB_FDS            4

typedef struct GsBlobKey
{
    Oid     db;
    int32   graph_id;
    uint32  seq;
    uint32  pad;            /* zeroed: the key is hashed as bytes */
    int64   offset;
} GsBlobKey;

typedef struct GsBlobEnt
{
    GsBlobKey key;
    uint32    len;
    char     *bytes;
} GsBlobEnt;

static HTAB          *gs_blob_cache = NULL;
static MemoryContext  gs_blob_cache_cxt = NULL;
static size_t         gs_blob_cache_bytes = 0;
static uint64         gs_blob_cache_stamp_v = 0;
static int64          gs_blob_cache_hits = 0, gs_blob_cache_misses = 0;

static struct
{
    Oid     db;
    int32   graph_id;
    uint32  seq;
    int     fd;
    uint64  used;
} gs_blob_fds[GS_BLOB_FDS];
static int    gs_blob_nfds = 0;
static uint64 gs_blob_fd_tick = 0;

/*
 * The read window: the bytes a miss read from a log, kept so the records
 * after it need no read of their own.  A statement under writes reads the
 * versions the other writers committed since its last one, and those lie
 * one after another in the log: a header read and a body read for each was
 * two system calls a version, in every backend.
 *
 * The window is bytes, not records: a record served from it passes the
 * same CRC as one read alone, and one that fails it there (a record still
 * being written when the window was read) is read again from the file.
 * The log is only appended to, so a whole record the window holds is the
 * record at that offset for as long as the log stands; the window goes
 * with the kept descriptors -- at transaction end and when the store's
 * stamp moves.
 */
#define GS_BLOB_WINDOW 16384
static struct
{
    bool    valid;
    Oid     db;
    int32   graph_id;
    uint32  seq;
    int64   off;
    int32   len;
    char    bytes[GS_BLOB_WINDOW];
} gs_blob_win;
static int64 gs_blob_window_reads = 0, gs_blob_window_served = 0;

void gs_blob_read_end_xact(void);

void
gs_blob_cache_reset(void)
{
    if (gs_blob_cache_cxt != NULL)
        MemoryContextDelete(gs_blob_cache_cxt);
    gs_blob_cache_cxt = NULL;
    gs_blob_cache = NULL;
    gs_blob_cache_bytes = 0;
}

/* The store's identity (the slot's build time, which a drop and every build
 * move): a different one empties the record cache and closes the kept
 * descriptors, since a store created again reuses the first seqs and
 * offsets. */
void
gs_blob_cache_stamp(uint64 stamp)
{
    if (stamp != gs_blob_cache_stamp_v)
    {
        gs_blob_cache_reset();
        gs_blob_read_end_xact();
        gs_blob_cache_stamp_v = stamp;
    }
}

void
gs_blob_read_end_xact(void)
{
    int i;

    for (i = 0; i < gs_blob_nfds; i++)
    {
        close(gs_blob_fds[i].fd);
        ReleaseExternalFD();
    }
    gs_blob_nfds = 0;
    gs_blob_win.valid = false;
}

/* Window reads, and the records served from a window. */
void
gs_blob_window_counters(int64 *reads, int64 *served)
{
    *reads = gs_blob_window_reads;
    *served = gs_blob_window_served;
}

void
gs_blob_cache_counters(int64 *hits, int64 *misses)
{
    *hits = gs_blob_cache_hits;
    *misses = gs_blob_cache_misses;
}

/* A read descriptor for seq's log: a kept one, or a new one kept (the least
 * recently used given back past GS_BLOB_FDS).  -1 when the log is missing.
 * *kept false = the caller closes it (no descriptor could be reserved). */
static int
gs_blob_fd(Oid db, int graph_id, uint32 seq, bool *kept)
{
    int i, fd, victim = 0;

    *kept = true;
    for (i = 0; i < gs_blob_nfds; i++)
        if (gs_blob_fds[i].seq == seq && gs_blob_fds[i].db == db &&
            gs_blob_fds[i].graph_id == graph_id)
        {
            gs_blob_fds[i].used = ++gs_blob_fd_tick;
            return gs_blob_fds[i].fd;
        }
    fd = open(gs_blob_segment_path(db, graph_id, seq), O_RDONLY);
    if (fd < 0)
        return -1;
    if (gs_blob_nfds == GS_BLOB_FDS)
    {
        for (i = 1; i < gs_blob_nfds; i++)
            if (gs_blob_fds[i].used < gs_blob_fds[victim].used)
                victim = i;
        close(gs_blob_fds[victim].fd);
        ReleaseExternalFD();
        gs_blob_fds[victim] = gs_blob_fds[--gs_blob_nfds];
    }
    if (!AcquireExternalFD())
    {
        *kept = false;
        return fd;
    }
    gs_blob_fds[gs_blob_nfds].db = db;
    gs_blob_fds[gs_blob_nfds].graph_id = graph_id;
    gs_blob_fds[gs_blob_nfds].seq = seq;
    gs_blob_fds[gs_blob_nfds].fd = fd;
    gs_blob_fds[gs_blob_nfds].used = ++gs_blob_fd_tick;
    gs_blob_nfds++;
    return fd;
}

/* Keep a record read from the log (a copy in the cache's context). */
static void
gs_blob_cache_put(const struct GsBlobKey *k, const char *bytes, uint32 len)
{
    GsBlobEnt *e;
    bool       found;

    if (len > GS_BLOB_CACHE_MAX_REC)
        return;
    if (gs_blob_cache_bytes + len > GS_BLOB_CACHE_BUDGET)
        gs_blob_cache_reset();
    if (gs_blob_cache == NULL)
    {
        HASHCTL ctl;

        gs_blob_cache_cxt = AllocSetContextCreate(TopMemoryContext, "graph store blob records",
                                                  ALLOCSET_DEFAULT_SIZES);
        memset(&ctl, 0, sizeof(ctl));
        ctl.keysize = sizeof(GsBlobKey);
        ctl.entrysize = sizeof(GsBlobEnt);
        ctl.hcxt = gs_blob_cache_cxt;
        gs_blob_cache = hash_create("graph store blob records", 1024, &ctl,
                                    HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    }
    e = (GsBlobEnt *) hash_search(gs_blob_cache, k, HASH_ENTER, &found);
    if (found)
        return;
    e->len = len;
    e->bytes = MemoryContextAlloc(gs_blob_cache_cxt, len > 0 ? len : 1);
    memcpy(e->bytes, bytes, len);
    gs_blob_cache_bytes += len + sizeof(GsBlobEnt);
}

/* The records of a batch's buffer, just written at the offsets before
 * b->next, into the record cache. */
static void
gs_blob_batch_keep_written(const GsBlobBatch *b, int *nkept)
{
    off_t   at = b->next - (off_t) b->len;
    size_t  pos = 0;

    while (pos + sizeof(GsBlobHeader) <= b->len && *nkept < GS_BLOB_KEEP_RECORDS)
    {
        GsBlobHeader h;
        GsBlobKey    k;

        memcpy(&h, b->buf + pos, sizeof(h));
        if (pos + sizeof(h) + (size_t) h.len > b->len)
            break;
        memset(&k, 0, sizeof(k));
        k.db = b->db;
        k.graph_id = b->graph_id;
        k.seq = b->seq;
        k.offset = (int64) at + (int64) pos;
        gs_blob_cache_put(&k, b->buf + pos + sizeof(h), h.len);
        (*nkept)++;
        pos += sizeof(h) + (size_t) h.len;
    }
}

/*
 * The record at offset from the read window, read into it when the record
 * is not there: palloc'd bytes, or NULL for a record the window cannot
 * answer (longer than the window, cut short by the log's end, a CRC that
 * does not match) -- the caller reads it alone.
 */
static char *
gs_blob_window_read(int fd, Oid db, int graph_id, uint32 seq, int64 offset, uint32 *len_out)
{
    int     pass;

    for (pass = 0; pass < 2; pass++)
    {
        if (gs_blob_win.valid && gs_blob_win.db == db && gs_blob_win.graph_id == graph_id &&
            gs_blob_win.seq == seq && offset >= gs_blob_win.off &&
            offset + (int64) sizeof(GsBlobHeader) <= gs_blob_win.off + gs_blob_win.len)
        {
            const char  *at = gs_blob_win.bytes + (offset - gs_blob_win.off);
            int64        room = gs_blob_win.off + gs_blob_win.len - offset - (int64) sizeof(GsBlobHeader);
            GsBlobHeader h;

            memcpy(&h, at, sizeof(h));
            if (!gs_blob_len_ok(h.len, GS_BLOB_WINDOW - sizeof(GsBlobHeader)))
                return NULL;
            if ((int64) h.len <= room)
            {
                char   *buf;

                if (gs_blob_crc(at + sizeof(h), h.len) != h.crc)
                {
                    gs_blob_win.valid = false;
                    return NULL;
                }
                buf = palloc(h.len > 0 ? h.len : 1);
                memcpy(buf, at + sizeof(h), h.len);
                *len_out = h.len;
                if (pass == 0)
                    gs_blob_window_served++;
                return buf;
            }
        }
        if (pass == 0)
        {
            ssize_t n = pread(fd, gs_blob_win.bytes, GS_BLOB_WINDOW, (off_t) offset);

            gs_blob_window_reads++;
            gs_blob_win.valid = false;
            if (n < (ssize_t) sizeof(GsBlobHeader))
                return NULL;
            gs_blob_win.db = db;
            gs_blob_win.graph_id = graph_id;
            gs_blob_win.seq = seq;
            gs_blob_win.off = offset;
            gs_blob_win.len = (int32) n;
            gs_blob_win.valid = true;
        }
    }
    return NULL;
}

/*
 * gs_blob_read -- the bytes of the record at offset in seq's log, palloc'd,
 * or false (missing log, short read, a CRC that does not match).  A record
 * read before comes from the backend's cache; a miss reads through a kept
 * descriptor, and with keep the record joins the cache.
 */
static bool
gs_blob_read_keep(Oid db, int graph_id, uint32 seq, int64 offset,
                  void **bytes_out, uint32 *len_out, bool keep)
{
    GsBlobKey    k;
    GsBlobHeader h;
    char        *buf;
    bool         kept;
    int          fd;

    *bytes_out = NULL;
    *len_out = 0;
    memset(&k, 0, sizeof(k));
    k.db = db;
    k.graph_id = graph_id;
    k.seq = seq;
    k.offset = offset;
    if (gs_blob_cache != NULL)
    {
        GsBlobEnt *e = (GsBlobEnt *) hash_search(gs_blob_cache, &k, HASH_FIND, NULL);

        if (e != NULL)
        {
            buf = palloc(e->len > 0 ? e->len : 1);
            memcpy(buf, e->bytes, e->len);
            *bytes_out = buf;
            *len_out = e->len;
            gs_blob_cache_hits++;
            return true;
        }
    }
    gs_blob_cache_misses++;
    fd = gs_blob_fd(db, graph_id, seq, &kept);
    if (fd < 0)
        return false;
    if (kept && (buf = gs_blob_window_read(fd, db, graph_id, seq, offset, &h.len)) != NULL)
    {
        if (keep)
            gs_blob_cache_put(&k, buf, h.len);
        *bytes_out = buf;
        *len_out = h.len;
        return true;
    }
    if (pread(fd, &h, sizeof(h), (off_t) offset) != (ssize_t) sizeof(h) ||
        !gs_blob_len_ok(h.len, MaxAllocSize))
    {
        if (!kept)
            close(fd);
        return false;
    }
    buf = palloc(h.len > 0 ? h.len : 1);
    if (h.len > 0 &&
        pread(fd, buf, h.len, (off_t) offset + (off_t) sizeof(h)) != (ssize_t) h.len)
    {
        if (!kept)
            close(fd);
        pfree(buf);
        return false;
    }
    if (!kept)
        close(fd);
    if (gs_blob_crc(buf, h.len) != h.crc)
    {
        pfree(buf);
        return false;
    }
    if (keep)
        gs_blob_cache_put(&k, buf, h.len);
    *bytes_out = buf;
    *len_out = h.len;
    return true;
}

bool
gs_blob_read(Oid db, int graph_id, uint32 seq, int64 offset,
             void **bytes_out, uint32 *len_out)
{
    return gs_blob_read_keep(db, graph_id, seq, offset, bytes_out, len_out, true);
}

/* gs_blob_read for a record its reader takes once: served from the cache
 * when it is there, not added to it when it is read from the log. */
bool
gs_blob_read_once(Oid db, int graph_id, uint32 seq, int64 offset,
                  void **bytes_out, uint32 *len_out)
{
    return gs_blob_read_keep(db, graph_id, seq, offset, bytes_out, len_out, false);
}

/* ---- entries ----------------------------------------------------------- */

uint32
gs_journal_entry_crc(const GsJournalEntry *e)
{
    GsJournalEntry c = *e;

    c.crc = 0;
    return (uint32)gs_crc32c(&c, sizeof(c));
}

bool
gs_journal_entry_valid(const GsJournalEntry *e)
{
    return e->crc == gs_journal_entry_crc(e);
}

/* Does every field of a whole entry have a meaning this server knows: an
 * edge's property version says what it did in its edge_type
 * (GS_PROPS_KIND_VALID).  An entry whose checksum holds and which fails
 * this was written by a format this server does not know: a scan refuses
 * the file as one it cannot read, never guesses at the value, and never
 * cuts it as a torn tail. */
static bool
gs_journal_entry_declared(const GsJournalEntry *e)
{
    return e->op != DELTA_OP_PROPS || GS_PROPS_KIND_VALID(e->edge_type);
}

/* ---- headers ----------------------------------------------------------- */

/* Where a file's entries start: its header's size, by its version. */
static off_t
gs_journal_hdr_size(const GsJournalHeader *hdr)
{
    if (hdr->version == GS_JOURNAL_VERSION_V3)
        return (off_t) GS_JOURNAL_HDR_V3;
    if (hdr->version == GS_JOURNAL_VERSION_V4)
        return (off_t) GS_JOURNAL_HDR_V4;
    return (off_t) sizeof(GsJournalHeader);
}

/* Read and check a header's format from an open file: the current version
 * (GS_JOURNAL_VERSION), version 4, which has no identity, or version 3,
 * which has no watermark either (read as 0).  One read of the current
 * header's size: an older header is its first bytes, and what follows one,
 * an entry's bytes or nothing, is neither a watermark nor an identity, so
 * those fields are cleared. */
static bool
gs_journal_read_header_format(int fd, GsJournalHeader *hdr)
{
    ssize_t n;

    memset(hdr, 0, sizeof(*hdr));
    n = pread(fd, hdr, sizeof(*hdr), 0);
    if (n < (ssize_t) GS_JOURNAL_HDR_V3 || hdr->magic != GS_JOURNAL_MAGIC)
        return false;
    if (hdr->version == GS_JOURNAL_VERSION_V3 || hdr->version == GS_JOURNAL_VERSION_V4)
    {
        if (hdr->version == GS_JOURNAL_VERSION_V3)
            hdr->watermark = 0;
        else if (n < (ssize_t) GS_JOURNAL_HDR_V4)
            return false;
        memset(hdr->store_id, 0, sizeof(hdr->store_id));
        hdr->identity_lsn = 0;
        return true;
    }
    return hdr->version == GS_JOURNAL_VERSION && n == (ssize_t) sizeof(*hdr);
}

/* Whether a file is a journal of a later format than this build reads. */
static bool
gs_journal_header_newer(int fd)
{
    GsJournalHeader hdr;

    return pread(fd, &hdr, GS_JOURNAL_HDR_V3, 0) == (ssize_t)GS_JOURNAL_HDR_V3 &&
           hdr.magic == GS_JOURNAL_MAGIC && hdr.version > GS_JOURNAL_VERSION;
}

/* Does a header's file belong to this process's store?  Only a backend
 * connected to a database serves reads, and it reads only its own
 * database's journal, so the check is against that database's identity
 * (gs_store_identity_matches).  The startup process, which feeds the
 * journals during recovery, and the postmaster, which cuts them back to
 * their durable points at every start, read every database's files and
 * serve none: the identity's WAL record is how redo leaves another
 * database's files behind (gs_journal_redo_identity). */
static bool
gs_journal_header_ours(const GsJournalHeader *hdr)
{
    if (!IsUnderPostmaster || AmStartupProcess() || !OidIsValid(MyDatabaseId))
        return true;
    return gs_store_identity_matches(hdr->version >= GS_JOURNAL_VERSION, hdr->store_id);
}

/* A journal file's identity and the LSN of the identity record it was
 * made under, by path, for the startup process and the first check of a
 * store's directory (gs_store_files_reconcile): false when its header does
 * not read; *has_id false for a format older than identities. */
bool
gs_journal_file_identity(const char *path, bool *has_id, uint8 *id, uint64 *lsn)
{
    GsJournalHeader hdr;
    int     fd = open(path, O_RDONLY);
    bool    ok;

    if (fd < 0)
        return false;
    ok = gs_journal_read_header_format(fd, &hdr);
    close(fd);
    if (!ok)
        return false;
    *has_id = hdr.version >= GS_JOURNAL_VERSION;
    memcpy(id, hdr.store_id, GS_STORE_ID_LEN);
    *lsn = hdr.identity_lsn;
    return true;
}

/* Read and validate a header from an open file: its format, and that the
 * file belongs to this store.  A file of another store reads as no
 * journal at all. */
static bool
gs_journal_read_header(int fd, GsJournalHeader *hdr)
{
    return gs_journal_read_header_format(fd, hdr) && gs_journal_header_ours(hdr);
}

static int64
gs_journal_entry_count(int fd)
{
    struct stat st;
    GsJournalHeader hdr;
    off_t   hsize;

    if (!gs_journal_read_header(fd, &hdr) || fstat(fd, &st) < 0)
        return 0;
    hsize = gs_journal_hdr_size(&hdr);
    if (st.st_size < hsize)
        return 0;
    return ((int64) st.st_size - (int64) hsize) / (int64) sizeof(GsJournalEntry);
}

static uint64 gs_journal_lsn_before(int fd, const GsJournalHeader *hdr, int64 k);

uint64
gs_journal_lsn_at(Oid db, int graph_id, const GsJournalPos *pos)
{
    int fd = open(gs_journal_segment_path(db, graph_id, pos->seq), O_RDONLY);
    GsJournalHeader hdr;
    uint64 lsn = 0;

    if (fd >= 0)
    {
        if (gs_journal_read_header(fd, &hdr))
            lsn = gs_journal_lsn_before(fd, &hdr, pos->offset);
        close(fd);
    }
    return lsn;
}

/* The last valid entry's LSN in an open file, or its header's watermark
 * when it holds none: the watermark the next segment's header carries. */
static uint64
gs_journal_file_last_lsn(int fd)
{
    GsJournalHeader hdr;
    int64   k;

    if (!gs_journal_read_header(fd, &hdr))
        return 0;
    for (k = gs_journal_entry_count(fd) - 1; k >= 0; k--)
    {
        GsJournalEntry e;
        off_t off = gs_journal_hdr_size(&hdr) + (off_t) k * (off_t) sizeof(e);

        if (pread(fd, &e, sizeof(e), off) == (ssize_t) sizeof(e) &&
            gs_journal_entry_valid(&e))
            return Max(e.lsn, hdr.watermark);
    }
    return hdr.watermark;
}

/*
 * Retained segments for one journal, sorted ascending by seq.  Returns a
 * palloc'd array (may be empty).
 */
/* Session counter of directory scans (pdb_journal_dir_scans()), which
 * tests read to hold the rule that a scan is not a per-row cost.  A store
 * directory holds every database's base and journal segments -- thousands
 * of names on a busy cluster -- so a caller that asked for the active
 * segment on every row would spend its time in readdir. */
static uint64 gs_journal_dir_scans = 0;

uint64
gs_journal_dir_scan_count(void)
{
    return gs_journal_dir_scans;
}

static uint32 *
gs_journal_retained_seqs(Oid db, int graph_id, int *n_out)
{
    const char *dirpath = graph_store_dir_public();

    gs_journal_dir_scans++;
    DIR        *dir;
    struct dirent *ent;
    char        prefix[96];
    size_t      plen;
    uint32     *seqs = NULL;
    int         n = 0, cap = 0;

    snprintf(prefix, sizeof(prefix), "plexaridb_graph_store_%u_%d.delta.",
             db, graph_id);
    plen = strlen(prefix);

    dir = AllocateDir(dirpath);
    if (dir == NULL)
    {
        *n_out = 0;
        return NULL;
    }
    while ((ent = ReadDir(dir, dirpath)) != NULL)
    {
        const char *tail;
        unsigned long v;
        char *end;

        if (strncmp(ent->d_name, prefix, plen) != 0)
            continue;
        tail = ent->d_name + plen;
        if (*tail == '\0')
            continue;
        v = strtoul(tail, &end, 10);
        if (*end != '\0' || v == 0)
            continue;               /* ".tmp" and friends are not segments */
        if (n == cap)
        {
            if (cap > INT_MAX / 4)
                elog(ERROR, "too many CSR journal segments");
            cap = cap ? cap * 2 : 8;
            seqs = seqs ? repalloc_huge(seqs, cap * sizeof(uint32))
                        : palloc_extended(cap * sizeof(uint32), MCXT_ALLOC_HUGE);
        }
        seqs[n++] = (uint32) v;
    }
    FreeDir(dir);

    /* insertion sort: a handful of segments */
    for (int i = 1; i < n; i++)
    {
        uint32 v = seqs[i];
        int j = i - 1;

        while (j >= 0 && seqs[j] > v)
        {
            seqs[j + 1] = seqs[j];
            j--;
        }
        seqs[j + 1] = v;
    }
    *n_out = n;
    return seqs;
}

/* What the processes of one server share about its journals. */
typedef struct GsJournalShared
{
    /* Moves whenever a segment number may be left without a file below the
     * newest segment, in any database's journal: redo makes a segment past
     * numbers it never had, or a prune removes one from between. */
    pg_atomic_uint64 gaps;
} GsJournalShared;

static GsJournalShared *gs_journal_shared = NULL;

Size
gs_journal_shmem_size(void)
{
    return MAXALIGN(sizeof(GsJournalShared));
}

/* Called with AddinShmemInitLock held, from the store's shared memory
 * startup. */
void
gs_journal_shmem_init(void)
{
    bool found;

    gs_journal_shared = ShmemInitStruct("plexaridb_journal", gs_journal_shmem_size(), &found);
    if (!found)
        pg_atomic_init_u64(&gs_journal_shared->gaps, 0);
}

static uint64
gs_journal_gaps(void)
{
    return gs_journal_shared != NULL ? pg_atomic_read_u64(&gs_journal_shared->gaps) : 0;
}

static void
gs_journal_note_gap(void)
{
    if (gs_journal_shared != NULL)
        (void)pg_atomic_fetch_add_u64(&gs_journal_shared->gaps, 1);
}

/* The active file's seq (the highest), or 0 when there is no journal.
 *
 * The directory is scanned once and the answer cached per backend; a
 * cached seq is validated by two stats instead of a scan: the next seq's
 * file must not exist (nobody rolled past it) and the seq's own file must
 * (nobody unlinked the journal -- a DROP EXTENSION, an empty build).  A
 * primary's roll is always to seq + 1, so a roll since the scan shows in
 * the first stat as long as that file is there.  It may not be: redo's roll
 * may pass over numbers (gs_journal_redo_roll_body), and a prune removes a
 * segment with no entries while an older one stays (gs_journal_prune).
 * Both move the count of gaps, and a cached seq is good only while the
 * count stands where it was before the scan.  Otherwise a session would
 * append to the segment it remembered, behind the position of the next
 * base, and its relationships would be lost. */
static Oid    gs_journal_cache_db = InvalidOid;
static int    gs_journal_cache_gid = 0;
static uint32 gs_journal_cache_seq = 0;
static uint64 gs_journal_cache_gaps = 0;

static uint32
gs_journal_active_seq(Oid db, int graph_id, int64 *entries_out)
{
    uint32  seq = 0;
    uint32 *seqs = NULL;
    uint64 gaps = gs_journal_gaps();

    /* The count before the files: redo moves it once its file is there, so
     * a scan that missed the file is kept under the old count. */
    pg_read_barrier();
    if (gs_journal_cache_seq != 0 && gs_journal_cache_gaps == gaps && gs_journal_cache_db == db &&
        gs_journal_cache_gid == graph_id)
    {
        struct stat st;

        if (stat(gs_journal_segment_path(db, graph_id,
                                         gs_journal_cache_seq + 1), &st) != 0 &&
            errno == ENOENT &&
            stat(gs_journal_segment_path(db, graph_id,
                                         gs_journal_cache_seq), &st) == 0)
        {
            /* A prune moves the count before it removes a file, so one that
             * took the next seq's file from under the first stat shows
             * here. */
            pg_read_barrier();
            if (gs_journal_gaps() == gaps)
                seq = gs_journal_cache_seq;
        }
    }
    if (seq == 0)
    {
        int n;

        seqs = gs_journal_retained_seqs(db, graph_id, &n);
        seq = n > 0 ? seqs[n - 1] : 0;
        gs_journal_cache_db = db;
        gs_journal_cache_gid = graph_id;
        gs_journal_cache_seq = seq;
        gs_journal_cache_gaps = gaps;
    }

    if (entries_out)
        *entries_out = 0;
    if (seq && entries_out)
    {
        int fd = open(gs_journal_segment_path(db, graph_id, seq), O_RDONLY);

        if (fd >= 0)
        {
            *entries_out = gs_journal_entry_count(fd);
            close(fd);
        }
    }
    if (seqs) pfree(seqs);
    return seq;
}

/* ---- the store's identity on the writer's side ------------------------- */

/* What redo knows of each database's identity in this recovery: from the
 * identity's WAL record, or from the header of a file of the store already
 * on disk.  The startup process only, which has no catalog to read the
 * identity from. */
typedef struct GsRedoIdentity
{
    Oid     db;
    bool    legacy_ok;
    uint8   id[GS_STORE_ID_LEN];
    uint64  lsn;            /* the identity record's LSN, stamped with it */
} GsRedoIdentity;

static GsRedoIdentity *gs_redo_ids = NULL;
static int  gs_redo_ids_n = 0;
static int  gs_redo_ids_cap = 0;

static GsRedoIdentity *
gs_redo_identity_find(Oid db)
{
    int i;

    for (i = 0; i < gs_redo_ids_n; i++)
        if (gs_redo_ids[i].db == db)
            return &gs_redo_ids[i];
    return NULL;
}

static void
gs_redo_identity_set(Oid db, const uint8 *id, bool legacy_ok, uint64 lsn)
{
    GsRedoIdentity *r = gs_redo_identity_find(db);

    if (r == NULL)
    {
        if (gs_redo_ids_n == gs_redo_ids_cap)
        {
            gs_redo_ids_cap = gs_redo_ids_cap ? gs_redo_ids_cap * 2 : 8;
            gs_redo_ids = gs_redo_ids
                ? repalloc_huge(gs_redo_ids, gs_redo_ids_cap * sizeof(GsRedoIdentity))
                : MemoryContextAllocExtended(TopMemoryContext,
                                             gs_redo_ids_cap * sizeof(GsRedoIdentity),
                                             MCXT_ALLOC_HUGE);
        }
        r = &gs_redo_ids[gs_redo_ids_n++];
        r->db = db;
    }
    memcpy(r->id, id, GS_STORE_ID_LEN);
    r->legacy_ok = legacy_ok;
    r->lsn = lsn;
}

/*
 * The identity a new journal file of db's store carries in its header,
 * and the LSN of the identity record the file is made under.
 *
 * A backend stamps its own database's identity (gs_store_identity_stamp),
 * and a primary first writes and flushes the identity's WAL record, so a
 * standby knows the identity before the entries the file will hold arrive:
 * the record is in WAL ahead of every record those entries are replayed
 * from.  Redo stamps the identity and LSN the record gave it, or, when
 * this recovery began after the record, the ones the store's newest
 * journal file already carries (near_seq: the file the new one continues,
 * or 0 for the newest on disk).  Redo knowing neither stamps none, and says so: the
 * standby's backends then read nothing of that file, which fails closed.
 * False when a backend does not know its identity: the caller creates no
 * file.
 */
static bool
gs_journal_stamp(Oid db, int graph_id, uint32 near_seq, uint8 *out, uint64 *lsn)
{
    memset(out, 0, GS_STORE_ID_LEN);
    *lsn = 0;
    if (!IsUnderPostmaster || AmStartupProcess())
    {
        GsRedoIdentity *r = gs_redo_identity_find(db);
        GsJournalHeader near;
        int     fd;

        if (r != NULL)
        {
            memcpy(out, r->id, GS_STORE_ID_LEN);
            *lsn = r->lsn;
            return true;
        }
        if (near_seq == 0)
            near_seq = gs_journal_active_seq(db, graph_id, NULL);
        fd = near_seq ? open(gs_journal_segment_path(db, graph_id, near_seq), O_RDONLY) : -1;
        if (fd >= 0)
        {
            bool got = gs_journal_read_header_format(fd, &near) &&
                       near.version >= GS_JOURNAL_VERSION;

            close(fd);
            if (got)
            {
                memcpy(out, near.store_id, GS_STORE_ID_LEN);
                *lsn = near.identity_lsn;
                gs_redo_identity_set(db, near.store_id, false, near.identity_lsn);
                return true;
            }
        }
        /* Every file was lost: the base still names the store.  Only while the
         * journal is marked broken, which keeps the new file from passing for
         * the whole journal, and lets a TRUNCATE's roll see whose it is. */
        if (graph_id == PDB_STORE_ALL_EDGES_GID && gs_journal_is_broken(db, graph_id) &&
            graph_store_redo_base_identity(db, out, lsn))
            return true;
        ereport(WARNING,
                (errmsg("redo creates a journal file of database %u with no known store identity",
                        db),
                 errdetail("No identity record of the database was replayed in this recovery, and "
                           "no journal file of its store carries one; the file is read by no "
                           "backend until the store is rebuilt.")));
        return true;
    }
    if (!gs_store_identity_stamp(db, out, lsn))
    {
        ereport(WARNING,
                (errmsg("the graph store of database %u creates no journal file: "
                        "its store identity is not known", db)));
        errno = EINVAL;
        return false;
    }
    return true;
}

/* ---- writer side ------------------------------------------------------- */

/*
 * gs_journal_place_file -- make the journal file of seq with its header.
 * The file is written and flushed under another name and then renamed, so
 * no reader and no crash meets a journal file without its header: every
 * read of the store would be refused over it.  A leftover of an earlier
 * attempt is written over.  Returns 0, or -1 with errno set and nothing
 * left behind.  The caller flushes the directory.
 */
static int
gs_journal_place_file(Oid db, int graph_id, uint32 seq, const GsJournalHeader *h)
{
    char path[MAXPGPATH];
    char tmp[MAXPGPATH];
    int fd;

    strlcpy(path, gs_journal_segment_path(db, graph_id, seq), sizeof(path));
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0)
        return -1;
    errno = 0;
    if (write(fd, h, sizeof(*h)) != (ssize_t)sizeof(*h))
    {
        int e = errno ? errno : ENOSPC;

        close(fd);
        (void)unlink(tmp);
        errno = e;
        return -1;
    }
    if (pg_fsync(fd) != 0)
        ereport(PANIC, (errcode_for_file_access(), errmsg("could not fsync \"%s\": %m", tmp)));
    close(fd);
    if (rename(tmp, path) != 0)
    {
        int e = errno;

        (void)unlink(tmp);
        errno = e;
        return -1;
    }
    return 0;
}

/*
 * gs_journal_open_append — open the active file for appending, or make the
 * first one when there is none (*created_out).  Returns the fd, or -1 with
 * errno set.
 */
int
gs_journal_open_append(Oid db, int graph_id, uint32 *seq_out, bool *created_out)
{
    uint32 seq = gs_journal_active_seq(db, graph_id, NULL);
    int fd;

    if (created_out)
        *created_out = false;
    if (seq == 0)
        seq = 1;
    /* Read-write: the publish counts the entries through it (the header's
     * version sizes them). */
    fd = open(gs_journal_segment_path(db, graph_id, seq), O_RDWR | O_APPEND);
    if (fd < 0 && errno != ENOENT)
        return -1;
    if (fd < 0)
    {
        GsJournalHeader h;

        memset(&h, 0, sizeof(h));
        h.magic = GS_JOURNAL_MAGIC;
        h.version = GS_JOURNAL_VERSION;
        h.seq = seq;
        if (!gs_journal_stamp(db, graph_id, seq > 1 ? seq - 1 : 0, h.store_id, &h.identity_lsn))
            return -1;
        /* A journal begun now continues none: WAL records already inserted
         * are another journal's (a store dropped and made again, or one
         * truncated away), and redo after a crash must not append them
         * here.  The caller holds the slot lock, so this publish's records
         * all come after.  In recovery nothing is skipped: redo creates
         * the file for the record it is about to append. */
        h.watermark = RecoveryInProgress() ? 0 : (uint64) GetXLogInsertRecPtr();
        if (gs_journal_place_file(db, graph_id, seq, &h) != 0)
            return -1;
        /* Its durable point, at its start, before its first entry.  Without
         * one a start after a power cut has nothing to cut the journal back
         * to, and keeps what the disk happened to get of the entries: part of
         * an entry, which every later one would follow out of place, or a
         * later segment whose watermark has redo skip what this one lost.
         * Redo needs none: it writes under its own regime, and the end of
         * recovery writes the points. */
        if (!RecoveryInProgress())
        {
            GsJournalPos start = {seq, 0};

            gs_journal_durable_write(db, graph_id, &start, 0);
        }
        fd = open(gs_journal_segment_path(db, graph_id, seq), O_RDWR | O_APPEND);
        if (fd < 0)
            return -1;
        if (created_out)
            *created_out = true;
    }
    if (seq_out)
        *seq_out = seq;
    return fd;
}

void
gs_journal_fsync_dir(void)
{
    int dfd = open(graph_store_dir_public(), O_RDONLY);

    if (dfd < 0 || pg_fsync(dfd) != 0)
        ereport(PANIC,
                (errcode_for_file_access(),
                 errmsg("could not flush the CSR store directory \"%s\": %m",
                        graph_store_dir_public())));
    close(dfd);
}

/*
 * gs_journal_create_segment -- create the journal file of seq, which
 * continues the file of closing_seq: its header carries the closing file's
 * last LSN as the watermark.  The closing file keeps its name: a base
 * backup that listed the directory before the roll copies every file it
 * saw, whole.  The new file appears with its header, fsynced
 * (gs_journal_place_file), and the directory is fsynced, so a crash cannot
 * leave a nameless gap in the sequence.  Returns 1 when it
 * created the file, 0 when the file was already there, and -1 with errno
 * set when it could not be created or written (nothing is left behind).
 * stamped is the header the caller began: the format's magic and version
 * and the store's identity (gs_journal_stamp); the file's number and
 * watermark are filled in here.  A TRUNCATE's roll gives a watermark of its
 * own, its record's LSN: the closing file's last LSN is too low when that
 * file lost its end, and redo after a crash would append the lost entries,
 * which the TRUNCATE took away, to the new file.
 */
static int
gs_journal_create_segment(Oid db, int graph_id, uint32 closing_seq, uint32 seq,
                          const GsJournalHeader *stamped)
{
    GsJournalHeader h = *stamped;
    uint64  watermark = 0;
    struct stat st;
    int fd;

    /* The closing segment's last LSN: the seal of a segment with no
     * entries yet starts there (the caller holds the slot lock, or is
     * redo, so the closing file is complete). */
    fd = open(gs_journal_segment_path(db, graph_id, closing_seq), O_RDONLY);
    if (fd >= 0)
    {
        watermark = gs_journal_file_last_lsn(fd);
        close(fd);
    }
    h.seq = seq;
    h.watermark = Max(h.watermark, watermark);
    /* No other process makes the file between the two: the caller is the
     * journal's only writer. */
    if (stat(gs_journal_segment_path(db, graph_id, seq), &st) == 0)
        return 0;
    if (gs_journal_place_file(db, graph_id, seq, &h) != 0)
        return -1;
    gs_journal_fsync_dir();
    return 1;
}

/*
 * gs_journal_roll — open the next sequence number on a primary: the
 * current active file is complete, appends go to the new one.  Then prune.
 *
 * The roll is a WAL record, and the record is the only thing that makes a
 * new segment anywhere: redo rolls when it replays the record and at no
 * other time (gs_journal_redo_roll).  A base names the journal position it
 * was built from as (seq, entry index), and a base file can meet a journal
 * that redo filled -- a backup restored with a base published while it
 * ran, a standby given a primary's base -- so the entries must fall into
 * the same segments at the same indexes on both.  Entries are appended in
 * the order of their WAL records under the store slot's lock, which the
 * caller holds here too, so the record sits in the WAL exactly between the
 * closing segment's last entry and the new segment's first.
 *
 * The record is flushed before the file exists, so no start finds a
 * segment whose record a crash lost, and a checkpoint is held off from the
 * record to the file, so none can pass the record while the file is still
 * to be made.  Failing to make the file after the record is written would
 * leave this server a segment behind everything that replays the record:
 * it is a PANIC, and crash recovery makes the file from the record.  A
 * full disk at a roll therefore restarts the server where it once skipped
 * the roll: the same answer PostgreSQL gives a WAL segment it cannot make.
 *
 * With truncate, the roll is a TRUNCATE's and its record says so: the
 * caller empties the store behind the roll, and whatever replays the
 * record empties its own (gs_journal_redo_roll).
 */
void
gs_journal_roll(Oid db, int graph_id, const GsJournalPos *base_pos, bool truncate)
{
    uint32 seq = gs_journal_active_seq(db, graph_id, NULL);
    GsJournalHeader h;
    XLogRecPtr rec;
    bool delayed;

    if (seq == 0)
        return; /* nothing to roll */
    /* Redo makes segments from roll records alone, and a backend of a
     * server in recovery writes nothing to the journal. */
    if (RecoveryInProgress())
        return;
    memset(&h, 0, sizeof(h));
    h.magic = GS_JOURNAL_MAGIC;
    h.version = GS_JOURNAL_VERSION;
    if (!gs_journal_stamp(db, graph_id, seq, h.store_id, &h.identity_lsn))
        return; /* the active file stays: no roll */

    /* A caller already holding checkpoints off keeps doing so after. */
    delayed = (MyProc->delayChkptFlags & DELAY_CHKPT_START) != 0;
    START_CRIT_SECTION();
    MyProc->delayChkptFlags |= DELAY_CHKPT_START;
    rec = pdb_csr_log_roll(db, graph_id, seq + 1, truncate);
    XLogFlush(rec);
    if (truncate)
    {
        h.watermark = (uint64)rec;
        h.flags = GS_JOURNAL_BY_TRUNCATE;
    }
    if (gs_journal_create_segment(db, graph_id, seq, seq + 1, &h) < 0)
        ereport(PANIC, (errcode_for_file_access(),
                        errmsg("could not roll CSR journal to \"%s\": %m",
                               gs_journal_segment_path(db, graph_id, seq + 1))));
    if (!delayed)
        MyProc->delayChkptFlags &= ~DELAY_CHKPT_START;
    END_CRIT_SECTION();
    gs_journal_prune(db, graph_id, base_pos);
}

bool
gs_journal_roll_if_needed(Oid db, int graph_id, const GsJournalPos *base_pos)
{
    struct stat st;
    uint32  seq = gs_journal_active_seq(db, graph_id, NULL);

    if (seq == 0 || stat(gs_journal_segment_path(db, graph_id, seq), &st) != 0)
        return false;
    if (st.st_size < (off_t) plexaridb_csr_journal_segment_mb * 1024 * 1024)
        return false;
    gs_journal_roll(db, graph_id, base_pos, false);
    return gs_journal_active_seq(db, graph_id, NULL) == seq + 1;
}

/* An open journal file's entry count, by its header's size. */
int64
gs_journal_fd_entries(int fd)
{
    return gs_journal_entry_count(fd);
}

/* An open journal file's header size, by its version; -1 when it holds no
 * valid header. */
off_t
gs_journal_fd_hdr_size(int fd)
{
    GsJournalHeader hdr;

    if (!gs_journal_read_header(fd, &hdr))
        return -1;
    return gs_journal_hdr_size(&hdr);
}

/*
 * gs_journal_prune — delete retained segments below the live base's
 * position once their total size exceeds csr_journal_keep_mb, oldest
 * first.  Segments at or after the base position are never touched: they
 * are the live tail every restart replays.
 *
 * A store version a transaction pinned for its parallel workers claims the
 * journal from its own position (graph_store_pinned_journal_floor): those
 * segments are kept past the budget, up to csr_pin_journal_max_mb more;
 * past that the oldest claim is dropped (graph_store_pin_drop_oldest) and
 * its reader's workers refuse.  Both are logged with a reader's pid, from
 * the build's prune and from the commit's roll alike.
 */
#define GS_PRUNE_EMPTY(st) ((st).st_size <= (off_t) sizeof(GsJournalHeader))

/* The bytes of the retained segments the floor keeps that the budget alone
 * would prune; sizes[] by index into seqs[] (-1: not prunable). */
static int64
gs_journal_pin_held_bytes(const uint32 *seqs, const int64 *sizes, int n,
                          int64 keep_bytes, const GsJournalPos *floor)
{
    int64   below = 0;
    int64   held = 0;
    int     i;

    for (i = n - 1; i >= 0; i--)
    {
        if (sizes[i] < 0)
            continue;
        below += sizes[i];
        if (below > keep_bytes && sizes[i] > (int64) sizeof(GsJournalHeader) &&
            (floor->seq == 0 || seqs[i] >= floor->seq))
            held += sizes[i];
    }
    return held;
}

void
gs_journal_prune(Oid db, int graph_id, const GsJournalPos *base_pos)
{
    int     n;
    uint32 *seqs = gs_journal_retained_seqs(db, graph_id, &n);
    int64   keep_bytes = (int64) plexaridb_csr_journal_keep_mb * 1024 * 1024;
    int64   pin_max = (int64) plexaridb_csr_pin_journal_max_mb * 1024 * 1024;
    int64  *sizes;
    int64   below = 0;
    int     i;
    int     drops;
    GsJournalPos floor = {0, 0};
    int     holder = 0;
    bool    held = false;
    bool    held_logged = false;
    bool gap_noted = false;

    if (n == 0)
    {
        if (seqs) pfree(seqs);
        return;
    }
    /* A running base backup listed these files and has yet to copy some of
     * them: nothing is pruned until it ends (graph_backup_hold.c), unless
     * what that keeps passes plexaridb.backup_hold_max_mb. */
    {
        int backup_pid = 0;

        if (gs_backup_hold_active(&backup_pid))
        {
            int64 over = 0;

            for (i = n - 2; i >= 0; i--)
            {
                struct stat st;

                if (base_pos == NULL || base_pos->seq == 0 || seqs[i] >= base_pos->seq)
                    continue;
                if (stat(gs_journal_segment_path(db, graph_id, seqs[i]), &st) != 0)
                    continue;
                below += (int64)st.st_size;
                if (below > keep_bytes)
                    over += (int64)st.st_size;
            }
            below = 0;
            if (plexaridb_backup_hold_max_mb < 0 ||
                over <= (int64)plexaridb_backup_hold_max_mb * 1024 * 1024)
            {
                if (over > 0 && gs_backup_hold_first_report(backup_pid))
                    ereport(LOG, (errmsg("CSR journal kept past plexaridb.csr_journal_keep_mb: "
                                         "a base backup is running (pid %d) and may not have "
                                         "copied it yet",
                                         backup_pid),
                                  errdetail("%lld MB are kept until the backup ends.",
                                            (long long)(over / (1024 * 1024))),
                                  errhint("plexaridb.backup_hold_max_mb caps it.")));
                pfree(seqs);
                return;
            }
            gs_backup_hold_set_aside();
            ereport(WARNING,
                    (errmsg("CSR journal: the files a running base backup (pid %d) may not "
                            "have copied yet are no longer kept for it",
                            backup_pid),
                     errdetail("Keeping them held %lld MB past plexaridb.csr_journal_keep_mb, "
                               "more than plexaridb.backup_hold_max_mb (%d MB).",
                               (long long)(over / (1024 * 1024)), plexaridb_backup_hold_max_mb),
                     errhint("Do not rely on that backup: the store it holds may refuse to "
                             "open.  Take another.")));
        }
    }
    /* The prunable segments' sizes: not the active file, not the live
     * tail, and only once a base exists. */
    sizes = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
    {
        struct stat st;

        sizes[i] = -1;
        if (i == n - 1)
            continue;
        if (base_pos == NULL || base_pos->seq == 0 || seqs[i] >= base_pos->seq)
            continue;
        if (stat(gs_journal_segment_path(db, graph_id, seqs[i]), &st) == 0)
            sizes[i] = (int64) st.st_size;
    }

    /* The pinned versions' claim, capped. */
    for (drops = 0; drops <= 8; drops++)
    {
        int64   pin_bytes;
        int     dropped_pid;

        held = graph_store_pinned_journal_floor(db, &floor, &holder);
        if (!held)
            break;
        pin_bytes = gs_journal_pin_held_bytes(seqs, sizes, n, keep_bytes, &floor);
        if (pin_bytes <= pin_max)
            break;
        if (!graph_store_pin_drop_oldest(db, &dropped_pid))
        {
            held = false;
            break;
        }
        ereport(LOG,
                (errmsg("CSR journal: dropped the claim of a store version a transaction (pid %d) "
                        "pinned for its parallel workers, which held %lld MB past "
                        "plexaridb.csr_journal_keep_mb from segment %u",
                        dropped_pid, (long long) (pin_bytes / (1024 * 1024)), floor.seq),
                 errdetail("More than plexaridb.csr_pin_journal_max_mb (%d MB): that transaction's "
                           "parallel workers refuse (40001) until it ends.",
                           plexaridb_csr_pin_journal_max_mb),
                 errhint("idle_in_transaction_session_timeout bounds how long an idle transaction holds one.")));
    }

    /* Walk newest-first among the prunable ones, accumulating size; delete
     * once the budget is spent. */
    for (i = n - 1; i >= 0; i--)
    {
        struct stat st;
        const char *p;

        if (sizes[i] < 0)
            continue;
        p = gs_journal_segment_path(db, graph_id, seqs[i]);
        if (stat(p, &st) != 0)
            continue;
        below += (int64) st.st_size;
        /* A transaction that pinned an older base for its parallel
         * workers needs the journal from that base's position on: kept,
         * past the budget if it must (logged once a prune). */
        if (held && (floor.seq == 0 || seqs[i] >= floor.seq) && !GS_PRUNE_EMPTY(st))
        {
            if (below > keep_bytes && !held_logged)
            {
                ereport(LOG,
                        (errmsg("CSR journal kept past plexaridb.csr_journal_keep_mb from segment %u: "
                                "a transaction (pid %d) pinned an older graph store base for its "
                                "parallel workers", floor.seq, holder),
                         errhint("It is released when that transaction ends; "
                                 "plexaridb.csr_pin_journal_max_mb caps it.")));
                held_logged = true;
            }
            continue;
        }
        /* A segment with no entries carries nothing to replay: the budget
         * does not apply to it, and it goes now.  A TRUNCATE rolls the
         * journal whether or not the active file holds anything, so a
         * database truncated many times (a test suite) would otherwise
         * leave an empty file per TRUNCATE behind, and every directory
         * listing would pay for each. */
        if (below > keep_bytes || GS_PRUNE_EMPTY(st))
        {
            /* An older segment may stay: before the file goes, the backends
             * that remember it are told to look at the directory again
             * (gs_journal_active_seq). */
            if (!gap_noted)
            {
                gs_journal_note_gap();
                gap_noted = true;
            }
            if (unlink(p) == 0)
            {
                elog(DEBUG1, "pruned CSR journal segment %s", p);
                /* Its blob log carries only records those entries named. */
                if (unlink(gs_blob_segment_path(db, graph_id, seqs[i])) != 0 &&
                    errno != ENOENT)
                    ereport(WARNING,
                            (errcode_for_file_access(),
                             errmsg("could not prune CSR blob log for seq %u: %m",
                                    seqs[i])));
            }
            else
                ereport(WARNING,
                        (errcode_for_file_access(),
                         errmsg("could not prune CSR journal segment \"%s\": %m", p)));
        }
    }
    pfree(sizes);
    pfree(seqs);
    gs_journal_fsync_dir();
}

void
gs_journal_tail_pos(Oid db, int graph_id, GsJournalPos *pos)
{
    int64 entries = 0;

    pos->seq = gs_journal_active_seq(db, graph_id, &entries);
    pos->offset = entries;
}

/*
 * Whether the journal still holds every entry after `from`: its oldest
 * kept segment is no later than from's.  A position of segment 0 means
 * before any journal existed, so the journal must then begin at its first
 * segment.  Retention prunes the segments before a base's position, so a
 * database that lost its base may have lost the entries before it too;
 * the store's first empty base is never published over such a gap.
 */
bool
gs_journal_holds_from(Oid db, int graph_id, const GsJournalPos *from)
{
    int     n;
    uint32 *seqs = gs_journal_retained_seqs(db, graph_id, &n);
    bool    holds;

    if (n == 0)
        holds = (from->seq == 0);
    else if (from->seq == 0)
        holds = (seqs[0] == 1);
    else
        holds = (seqs[0] <= from->seq);
    if (seqs)
        pfree(seqs);
    return holds;
}

int
gs_journal_pos_cmp(const GsJournalPos *a, const GsJournalPos *b)
{
    if (a->seq != b->seq)
        return a->seq < b->seq ? -1 : 1;
    if (a->offset != b->offset)
        return a->offset < b->offset ? -1 : 1;
    return 0;
}

/* ---- reader side ------------------------------------------------------- */

/* Entries a scan reads at a time: a pread an entry is a system call per 48
 * bytes, and a scan of the journal since the base can be millions of them. */
#define GS_JOURNAL_SCAN_ENTRIES 4096

/* The last damage a scan met (gs_journal_damage), and whether the next append
 * would hide it: the file is shorter than it was, which nothing in it shows
 * once it has grown again. */
static char gs_damage_text[MAXPGPATH + 128];
static bool gs_damage_fades = false;

bool
gs_journal_damage_fades(void)
{
    return gs_damage_fades;
}

/* What was on disk of a journal when it was last flushed, read before the files
 * are, so that entries written meanwhile cannot make a whole file look short.
 * A primary's durable point names a position, redo's side file an LSN. */
typedef struct GsJournalCover
{
    GsJournalPos pos; /* seq 0: not known */
    uint64 lsn;       /* 0: not known */
} GsJournalCover;

static void
gs_journal_cover_read(Oid db, int graph_id, GsJournalCover *cover)
{
    memset(cover, 0, sizeof(*cover));
    if (gs_journal_durable_read(db, graph_id, &cover->pos, NULL) == 1)
        return;
    memset(cover, 0, sizeof(*cover));
    (void)gs_redo_mark_covers(db, graph_id, &cover->lsn);
}

const char *
gs_journal_damage(void)
{
    return gs_damage_text;
}

/* One entry of an open file, read and checked. */
static bool
gs_journal_read_entry(int fd, off_t start, int64 k, GsJournalEntry *e)
{
    return pread(fd, e, sizeof(*e), start + (off_t)k * (off_t)sizeof(*e)) == (ssize_t)sizeof(*e) &&
           gs_journal_entry_valid(e);
}

/* Whether a good entry follows entry k in an open file.  An entry that cannot
 * be read is passed over: the ones behind it can still be. */
static bool
gs_journal_entry_follows(int fd, off_t start, int64 k)
{
    struct stat st;
    GsJournalEntry *buf;
    int64 n;
    bool found = false;

    if (fstat(fd, &st) != 0 || st.st_size < start)
        return false;
    n = ((int64)st.st_size - (int64)start) / (int64)sizeof(GsJournalEntry);
    buf = palloc(GS_JOURNAL_SCAN_ENTRIES * sizeof(GsJournalEntry));
    for (k++; k < n && !found;)
    {
        ssize_t got =
            pread(fd, buf, (size_t)Min(n - k, GS_JOURNAL_SCAN_ENTRIES) * sizeof(GsJournalEntry),
                  start + (off_t)k * (off_t)sizeof(GsJournalEntry));
        int64 have = got > 0 ? (int64)got / (int64)sizeof(GsJournalEntry) : 0;
        int64 i;

        for (i = 0; i < have && !found; i++)
            found = gs_journal_entry_valid(&buf[i]);
        k += Max(have, 1);
    }
    pfree(buf);
    return found;
}

/* The LSN of the last good entry before entry k, or the header's watermark. */
static uint64
gs_journal_lsn_before(int fd, const GsJournalHeader *hdr, int64 k)
{
    GsJournalEntry e;

    for (k--; k >= 0; k--)
        if (gs_journal_read_entry(fd, gs_journal_hdr_size(hdr), k, &e))
            return Max(e.lsn, hdr->watermark);
    return hdr->watermark;
}

/*
 * Whether the bad entry k of an open file is damage, and not the end a crash
 * in the middle of an append leaves.  It is damage when the entry was whole
 * once: the caller knows that the journal goes on past it (`inside`), a good
 * entry follows it in the file, or it had been flushed.
 */
static bool
gs_journal_entry_damaged(const GsJournalCover *cover, const GsJournalHeader *hdr, int fd, int64 k,
                         bool inside)
{
    if (inside || gs_journal_entry_follows(fd, gs_journal_hdr_size(hdr), k))
        return true;
    if (cover->pos.seq != 0)
        return cover->pos.seq > hdr->seq || (cover->pos.seq == hdr->seq && cover->pos.offset > k);
    return cover->lsn > gs_journal_lsn_before(fd, hdr, k);
}

/*
 * Scan one file from entry index `start`, delivering entries until `stop`
 * (exclusive, or -1 for the end) or the callback declines.  `next` is the file
 * the journal goes on in, 0 when this is the last: its header says up to which
 * LSN this one was filled.  Returns the status; *keep_going is cleared when the
 * callback stopped the scan.
 */
static GsJournalStatus
gs_journal_scan_file(Oid db, int graph_id, uint32 seq, int64 start, int64 stop, uint32 next,
                     const GsJournalCover *cover, GsJournalEntryCb cb, void *arg, bool *keep_going)
{
    const char *path = gs_journal_segment_path(db, graph_id, seq);
    int fd = open(path, O_RDONLY);
    GsJournalHeader hdr;
    GsJournalEntry *buf;
    int64 n, k;
    GsJournalEntry last;
    GsJournalStatus st = GS_JOURNAL_OK;

    *keep_going = true;
    gs_damage_fades = false;
    if (fd < 0)
        return GS_JOURNAL_MISSING_SEGMENT;
    if (!gs_journal_read_header_format(fd, &hdr) || hdr.seq != seq)
    {
        bool newer = gs_journal_header_newer(fd);

        close(fd);
        if (newer)
            return GS_JOURNAL_BAD_FORMAT;
        snprintf(gs_damage_text, sizeof(gs_damage_text), "the header of \"%s\" does not read",
                 gs_journal_shown_path(path));
        return GS_JOURNAL_DAMAGED;
    }
    if (!gs_journal_header_ours(&hdr))
    {
        close(fd);
        return GS_JOURNAL_BAD_FORMAT;
    }
    {
        struct stat st_f;
        off_t   hsize = gs_journal_hdr_size(&hdr);

        /* The header read above sizes the entries: not read again. */
        n = (fstat(fd, &st_f) == 0 && st_f.st_size >= hsize)
            ? ((int64) st_f.st_size - (int64) hsize) / (int64) sizeof(GsJournalEntry) : 0;
    }
    if (stop >= 0 && stop > n)
        st = GS_JOURNAL_DAMAGED;
    else if (stop >= 0)
        n = stop;
    else if (n > 0 && !gs_journal_read_entry(fd, gs_journal_hdr_size(&hdr), n - 1, &last))
        ; /* the scan below names the entry */
    else if (next != 0)
    {
        /* Filled before the next was made, whose header says up to where,
         * except after a TRUNCATE.  A build that began before one can scan
         * across its roll. */
        GsJournalHeader after;
        int afd = open(gs_journal_segment_path(db, graph_id, next), O_RDONLY);

        if (afd >= 0 && gs_journal_read_header(afd, &after) &&
            (after.flags & GS_JOURNAL_BY_TRUNCATE) == 0 &&
            after.watermark > gs_journal_lsn_before(fd, &hdr, n))
            st = GS_JOURNAL_DAMAGED;
        if (afd >= 0)
            close(afd);
        path = gs_journal_segment_path(db, graph_id, seq);
    }
    else if (cover->pos.seq != 0)
    {
        if (cover->pos.seq > seq || (cover->pos.seq == seq && cover->pos.offset > n))
            st = GS_JOURNAL_DAMAGED;
    }
    else if (cover->lsn > gs_journal_lsn_before(fd, &hdr, n))
        st = GS_JOURNAL_DAMAGED;
    if (st == GS_JOURNAL_DAMAGED)
    {
        snprintf(gs_damage_text, sizeof(gs_damage_text),
                 "\"%s\" ends after entry %lld, short of what had been saved in it",
                 gs_journal_shown_path(path), (long long)n);
        gs_damage_fades = stop < 0 && next == 0;
        close(fd);
        return st;
    }
    /* Sized to what is read: an extension reads tens of entries, and a
     * buffer of GS_JOURNAL_SCAN_ENTRIES (196 kB) is past malloc's mmap
     * threshold -- a mapping, its pages faulted in, and an unmap, a scan. */
    buf = palloc_extended((size_t) Max(Min(n - start, (int64) GS_JOURNAL_SCAN_ENTRIES), 1) *
                          sizeof(GsJournalEntry), MCXT_ALLOC_HUGE);
    for (k = start; k < n && *keep_going && st == GS_JOURNAL_OK;)
    {
        size_t  want = (size_t) Min(n - k, GS_JOURNAL_SCAN_ENTRIES) * sizeof(GsJournalEntry);
        off_t   off = gs_journal_hdr_size(&hdr) + (off_t) k * (off_t) sizeof(GsJournalEntry);
        ssize_t got = pread(fd, buf, want, off);
        int read_errno = got < 0 ? errno : 0;
        int64   have = got > 0 ? (int64) got / (int64) sizeof(GsJournalEntry) : 0;
        int64   i;

        if (got < 0 && read_errno == EINTR)
            continue;
        if (got < 0)
        {
            /* The disk does not give back bytes the file has. */
            snprintf(gs_damage_text, sizeof(gs_damage_text),
                     "entries from %lld on of \"%s\" cannot be read: %s", (long long)k,
                     gs_journal_shown_path(path), strerror(read_errno));
            st = GS_JOURNAL_DAMAGED;
        }
        else if (have == 0)
            st = GS_JOURNAL_TORN;       /* short of a whole entry */
        for (i = 0; i < have; i++, k++)
        {
            GsJournalPos at;

            if (!gs_journal_entry_valid(&buf[i]))
            {
                GsJournalEntry again;
                bool damaged = gs_journal_entry_damaged(cover, &hdr, fd, k, next != 0 || stop >= 0);

                /* On a standby, redo can have been writing this entry, and the
                 * ones after it since: read once more, now that they are seen. */
                if (gs_journal_read_entry(fd, gs_journal_hdr_size(&hdr), k, &again))
                    buf[i] = again;
                else
                {
                    st = damaged ? GS_JOURNAL_DAMAGED : GS_JOURNAL_TORN;
                    if (damaged)
                        snprintf(gs_damage_text, sizeof(gs_damage_text),
                                 "entry %lld of \"%s\" fails its checksum", (long long)k,
                                 gs_journal_shown_path(path));
                    break;
                }
            }
            if (!gs_journal_entry_declared(&buf[i]))
            {
                st = GS_JOURNAL_BAD_FORMAT;
                break;
            }
            at.seq = seq;
            at.offset = k;
            if (!cb(&buf[i], &at, arg))
            {
                *keep_going = false;
                break;
            }
        }
    }
    pfree(buf);
    close(fd);
    return st;
}

GsJournalStatus
gs_journal_scan(Oid db, int graph_id, GsJournalPos from, const GsJournalPos *until,
                GsJournalEntryCb cb, void *arg, uint32 *missing_seq)
{
    int     n;
    uint32 *seqs;
    uint32  seq;
    uint32  last_seq;
    GsJournalStatus st = GS_JOURNAL_OK;
    bool    keep_going = true;
    GsJournalCover cover;

    if (missing_seq)
        *missing_seq = 0;
    memset(&cover, 0, sizeof(cover));
    /* Within one segment, what an extension reads on every commit, no
     * listing of the directory is needed: the file answers for itself. */
    if (until != NULL && from.seq != 0 && until->seq == from.seq)
    {
        if (gs_journal_is_broken(db, graph_id))
            st = GS_JOURNAL_MISSING_SEGMENT;
        else
            st = gs_journal_scan_file(db, graph_id, from.seq, from.offset, until->offset, 0, &cover,
                                      cb, arg, &keep_going);
        if (st == GS_JOURNAL_MISSING_SEGMENT)
        {
            if (missing_seq)
                *missing_seq = from.seq;
            snprintf(gs_damage_text, sizeof(gs_damage_text), "\"%s\" is gone",
                     gs_journal_shown_path(gs_journal_segment_path(db, graph_id, from.seq)));
        }
        return st;
    }
    /* A caller that names no end reads to the journal's: what was flushed of
     * it, read first, says whether the files still hold it all. */
    if (until == NULL)
        gs_journal_cover_read(db, graph_id, &cover);
    seqs = gs_journal_retained_seqs(db, graph_id, &n);
    /* cppcheck-suppress nullPointerRedundantCheck ;
     * seqs is NULL only when n is 0, and it is read only when n > 0. */
    last_seq = n > 0 ? seqs[n - 1] : 0;
    /* What a caller says of GS_JOURNAL_MISSING_SEGMENT, unless damage is met. */
    snprintf(gs_damage_text, sizeof(gs_damage_text), "a file from number %u on is gone",
             Max(from.seq, 1));
    if (last_seq == 0)
    {
        if (seqs) pfree(seqs);
        if (gs_journal_is_broken(db, graph_id))
            return GS_JOURNAL_MISSING_SEGMENT;
        if (cover.pos.offset == 0 && cover.pos.seq <= 1 && cover.lsn == 0 &&
            (until == NULL || until->seq == 0))
            return GS_JOURNAL_OK; /* no journal at all */
        snprintf(gs_damage_text, sizeof(gs_damage_text),
                 "every journal file of graph %d is gone, after changes had been saved", graph_id);
        gs_damage_fades = true;
        return GS_JOURNAL_DAMAGED;
    }
    if (until && until->seq != 0 && until->seq < last_seq)
        last_seq = until->seq;
    if (from.seq > last_seq && !(until && until->seq != 0 && until->seq < from.seq))
    {
        /* The base names a position beyond every journal file: a torn or
         * foreign header, or a journal deleted from under it. Replaying
         * nothing would look exactly like "already up to date"; refuse. */
        st = GS_JOURNAL_MISSING_SEGMENT;
        if (missing_seq)
            *missing_seq = from.seq;
        if (seqs) pfree(seqs);
        return st;
    }
    if (gs_journal_is_broken(db, graph_id))
    {
        st = GS_JOURNAL_MISSING_SEGMENT;
        if (missing_seq)
            *missing_seq = last_seq;
        if (seqs) pfree(seqs);
        return st;
    }

    for (seq = (from.seq == 0 ? 1 : from.seq); seq <= last_seq && keep_going; seq++)
    {
        int64 start = (seq == from.seq) ? from.offset : 0;
        int64 stop = (until && until->seq == seq) ? until->offset : -1;
        bool present = false;
        int i;

        for (i = 0; i < n; i++)
            if (seqs[i] == seq) { present = true; break; }
        if (!present)
        {
            /* Pruned, or absent from a backup.  A gap before the first file
             * the scan needs is the base's own start point being gone; a gap
             * in the middle is the same failure. */
            st = GS_JOURNAL_MISSING_SEGMENT;
            if (missing_seq)
                *missing_seq = seq;
            snprintf(gs_damage_text, sizeof(gs_damage_text), "\"%s\" is gone",
                     gs_journal_shown_path(gs_journal_segment_path(db, graph_id, seq)));
            break;
        }
        st = gs_journal_scan_file(db, graph_id, seq, start, stop, seq < seqs[n - 1] ? seq + 1 : 0,
                                  &cover, cb, arg, &keep_going);
        if (st != GS_JOURNAL_OK)
        {
            if (st == GS_JOURNAL_MISSING_SEGMENT && missing_seq)
                *missing_seq = seq;
            break;
        }
    }
    /* The end asked for is in a file that was there when it was taken. */
    if (st == GS_JOURNAL_OK && keep_going && until != NULL && until->seq > last_seq)
    {
        snprintf(gs_damage_text, sizeof(gs_damage_text), "\"%s\" is gone",
                 gs_journal_shown_path(gs_journal_segment_path(db, graph_id, last_seq + 1)));
        st = GS_JOURNAL_DAMAGED;
    }
    if (seqs) pfree(seqs);
    return st;
}

void
gs_journal_truncate_at(Oid db, int graph_id, uint32 seq, int64 entry_index)
{
    (void) gs_journal_truncate_file(gs_journal_segment_path(db, graph_id, seq),
                                    entry_index, WARNING);
}

/*
 * Cut one file at an entry index, flushed; a file no longer than that is
 * left alone (ftruncate would extend it with zeros).  Returns the entries
 * cut, or -1 when the file could not be opened or cut (reported at elevel).
 */
static int64
gs_journal_truncate_file(const char *path, int64 entry_index, int elevel)
{
    int     fd = open(path, O_RDWR);
    GsJournalHeader hdr;
    struct stat st;
    off_t   len;
    int64   cut;

    if (fd < 0)
        return errno == ENOENT ? 0 : -1;
    if (!gs_journal_read_header(fd, &hdr) || fstat(fd, &st) != 0)
    {
        close(fd);
        return 0;
    }
    len = gs_journal_hdr_size(&hdr) + (off_t) entry_index * (off_t) sizeof(GsJournalEntry);
    if (st.st_size <= len)
    {
        close(fd);
        return 0;
    }
    cut = ((int64) st.st_size - (int64) len + (int64) sizeof(GsJournalEntry) - 1)
          / (int64) sizeof(GsJournalEntry);
    if (ftruncate(fd, len) != 0 || pg_fsync(fd) != 0)
    {
        int e = errno;

        close(fd);
        errno = e;
        ereport(elevel,
                (errcode_for_file_access(),
                 errmsg("could not cut CSR journal \"%s\" at entry %lld: %m",
                        path, (long long) entry_index)));
        return -1;
    }
    close(fd);
    return cut;
}

void
gs_journal_cut_after(Oid db, int graph_id, const GsJournalPos *at)
{
    int     n, i;
    uint32 *seqs = gs_journal_retained_seqs(db, graph_id, &n);

    /* Later files go entirely; the cut file is the journal's new end and,
     * being the highest seq left, the active file appends continue in. */
    for (i = 0; i < n; i++)
        if (seqs[i] > at->seq)
            (void) unlink(gs_journal_segment_path(db, graph_id, seqs[i]));
    gs_journal_truncate_at(db, graph_id, at->seq, at->offset);
    /* Redo's record of what it flushed names an entry that is gone now. */
    (void)unlink(gs_redo_mark_path(db, graph_id));
    if (seqs) pfree(seqs);
    gs_journal_fsync_dir();
}

int64
gs_journal_entries_between(Oid db, int graph_id,
                           const GsJournalPos *from, const GsJournalPos *to)
{
    int     n, i;
    uint32 *seqs = gs_journal_retained_seqs(db, graph_id, &n);
    uint32  first = from->seq == 0 ? 1 : from->seq;
    uint32  seq;
    int64   total = 0;

    for (seq = first; seq <= to->seq; seq++)
    {
        int64 cnt;
        int fd;
        bool present = false;

        for (i = 0; i < n; i++)
            if (seqs[i] == seq) { present = true; break; }
        if (!present)
            continue;
        fd = open(gs_journal_segment_path(db, graph_id, seq), O_RDONLY);
        if (fd < 0)
            continue;
        cnt = gs_journal_entry_count(fd);
        close(fd);
        if (seq == to->seq && to->offset < cnt)
            cnt = to->offset;
        if (seq == from->seq)
            cnt -= from->offset;
        if (cnt > 0)
            total += cnt;
    }
    if (seqs) pfree(seqs);
    return total;
}

void
gs_journal_advance(Oid db, int graph_id, const GsJournalPos *from, int64 n,
                   GsJournalPos *out)
{
    int     nseg, i;
    uint32 *seqs = gs_journal_retained_seqs(db, graph_id, &nseg);
    uint32  seq = from->seq == 0 ? 1 : from->seq;
    int64   off = from->seq == 0 ? 0 : from->offset;

    *out = *from;
    while (n > 0)
    {
        int64 cnt;
        int fd;
        bool present = false;

        for (i = 0; i < nseg; i++)
            if (seqs[i] == seq) { present = true; break; }
        if (!present)
            break;                   /* the chain ends here; keep what was read */
        fd = open(gs_journal_segment_path(db, graph_id, seq), O_RDONLY);
        if (fd < 0)
            break;
        cnt = gs_journal_entry_count(fd);
        close(fd);
        if (off + n <= cnt || seq == seqs[nseg - 1])
        {
            off += n;
            n = 0;
            if (off > cnt) off = cnt;
        }
        else
        {
            n -= (cnt - off);
            seq++;
            off = 0;
        }
        out->seq = seq;
        out->offset = off;
    }
    if (seqs) pfree(seqs);
}

/* ---- the broken marker ------------------------------------------------- */

/*
 * When redo cannot append to a journal (a read-only or full data directory
 * after a restore), the journal for that (database, graph) is incomplete
 * from that point on and nothing downstream may trust it.  Aborting
 * recovery over it would be worse than the fact; the marker makes every
 * later scan refuse (the store rebuilds from the heap while there is one)
 * and the next successful build clears it.
 */
static const char *
gs_journal_broken_path(Oid db, int graph_id)
{
    static char buf[MAXPGPATH];

    snprintf(buf, sizeof(buf), "%s/plexaridb_graph_store_%u_%d.delta.broken",
             graph_store_dir_public(), db, graph_id);
    return buf;
}

/* A store file's path as a client is shown it: from the data directory on, as
 * PostgreSQL names its own files.  Where that is, is not every role's to know. */
const char *
gs_journal_shown_path(const char *path)
{
    size_t n = DataDir != NULL ? strlen(DataDir) : 0;

    return n > 0 && strncmp(path, DataDir, n) == 0 && path[n] == '/' ? path + n + 1 : path;
}

bool
gs_journal_is_broken(Oid db, int graph_id)
{
    return access(gs_journal_broken_path(db, graph_id), F_OK) == 0;
}

/* The marker's reason, when the journal is marked broken. */
bool
gs_journal_broken_reason(Oid db, int graph_id, char *buf, size_t len)
{
    int     fd;
    ssize_t n;

    if (len == 0)
        return false;
    fd = open(gs_journal_broken_path(db, graph_id), O_RDONLY);
    if (fd < 0)
        return false;
    n = read(fd, buf, len - 1);
    close(fd);
    buf[n > 0 ? n : 0] = '\0';
    if (buf[0] == '\0')
        strlcpy(buf, "no reason recorded", len);
    return true;
}

/* The marker is written under another name and renamed, so that a session that
 * looks meanwhile finds its reason too.  Where that fails, as on a full disk,
 * the marker alone is made: its existence is the fact, its text a courtesy. */
void
gs_journal_mark_broken(Oid db, int graph_id, const char *why)
{
    const char *path = gs_journal_broken_path(db, graph_id);
    char tmp[MAXPGPATH];
    bool placed = false;
    int fd;

    snprintf(tmp, sizeof(tmp), "%s.tmp.%d", path, MyProcPid);
    fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | PG_BINARY, 0600);
    if (fd >= 0)
    {
        size_t len = why != NULL ? strlen(why) : 0;
        bool written = write(fd, why != NULL ? why : "", len) == (ssize_t)len;

        written = pg_fsync(fd) == 0 && written;
        close(fd);
        placed = written && rename(tmp, path) == 0;
        if (!placed)
            (void)unlink(tmp);
    }
    if (!placed)
    {
        fd = open(path, O_WRONLY | O_CREAT, 0600);
        if (fd < 0)
            return;
        (void)pg_fsync(fd);
        close(fd);
    }
    gs_journal_fsync_dir();
}

void
gs_journal_clear_broken(Oid db, int graph_id)
{
    if (unlink(gs_journal_broken_path(db, graph_id)) == 0)
        gs_journal_fsync_dir();
}

/* ---- recovery side ----------------------------------------------------- */

/* ---- the durable point ------------------------------------------------ */

#define GS_DURABLE_MAGIC     0x50445054u /* "PDPT" */
#define GS_DURABLE_VERSION   1u
#define GS_DURABLE_STRIDE    512         /* each record in its own sector */

typedef struct GsDurableRec
{
    uint32  magic;
    uint32  version;
    uint64  counter;        /* the later of two valid records wins */
    uint32  seq;            /* the journal position */
    uint32  reserved;
    int64   offset;
    uint64  lsn;            /* the last entry covered; the WAL is on disk to it */
    uint32  crc;            /* CRC-32C over everything before it */
    uint32  reserved2;
} GsDurableRec;

/* Where redo keeps a point that the files do not hold yet. */
static const char *
gs_redo_cover_path(Oid db, int graph_id)
{
    static char buf[MAXPGPATH];

    snprintf(buf, sizeof(buf), "%s/plexaridb_graph_store_%u_%d.delta.durable.redo",
             graph_store_dir_public(), db, graph_id);
    return buf;
}

static const char *
gs_journal_durable_path(Oid db, int graph_id)
{
    static char buf[MAXPGPATH];

    snprintf(buf, sizeof(buf), "%s/plexaridb_graph_store_%u_%d.delta.durable",
             graph_store_dir_public(), db, graph_id);
    return buf;
}

static uint32
gs_durable_crc(const GsDurableRec *r)
{
    return (uint32)gs_crc32c(r, offsetof(GsDurableRec, crc));
}

static bool
gs_durable_valid(const GsDurableRec *r)
{
    return r->magic == GS_DURABLE_MAGIC && r->version == GS_DURABLE_VERSION &&
           r->crc == gs_durable_crc(r) && r->seq != 0 && r->offset >= 0;
}

/* The two records of an open file; returns the index of the valid one with
 * the higher counter, or -1. */
static int
gs_durable_read_fd(int fd, GsDurableRec rec[2])
{
    int     i, best = -1;

    for (i = 0; i < 2; i++)
    {
        if (pread(fd, &rec[i], sizeof(GsDurableRec), (off_t) i * GS_DURABLE_STRIDE)
            != (ssize_t) sizeof(GsDurableRec) || !gs_durable_valid(&rec[i]))
        {
            memset(&rec[i], 0, sizeof(GsDurableRec));
            continue;
        }
        if (best < 0 || rec[i].counter > rec[best].counter)
            best = i;
    }
    return best;
}

/*
 * Write the durable point.  The caller made everything below it durable
 * first: the WAL to lsn, the blob logs, the journal.  The record goes over
 * the older of the two, so a torn write leaves the other.  Any failure is
 * a PANIC: a point that did not reach the disk while the commit that relied
 * on it goes ahead would cut that commit at the next start.  Callers
 * serialize per store: a flush holds the slot's sync lock, and the postmaster
 * and the startup process are alone.  The publish that begins a journal
 * holds the slot's other lock only; no flush has a position to write then,
 * since it takes one under that lock and there was no journal.  The replay
 * that cuts off the entries of another timeline holds that lock only as
 * well, before this database has published anything to flush.
 */
void
gs_journal_durable_write(Oid db, int graph_id, const GsJournalPos *pos, uint64 lsn)
{
    char    path[MAXPGPATH];
    GsDurableRec rec[2], w;
    int     fd, best, target;
    bool    created = false;

    strlcpy(path, gs_journal_durable_path(db, graph_id), sizeof(path));
    fd = open(path, O_RDWR | PG_BINARY);
    if (fd < 0 && errno == ENOENT)
    {
        struct stat st;
        char    tmp[MAXPGPATH];

        /* No point for a journal that is not there: a store dropped while
         * its flush was in flight must not leave one for a later store of
         * the same database oid to be cut back to. */
        if (stat(gs_journal_segment_path(db, graph_id, pos->seq), &st) != 0)
            return;
        /* A new file is written and flushed under another name, then
         * renamed: a crash while it is made leaves no point, never an empty
         * one, which the start could not tell from a damaged one. */
        snprintf(tmp, sizeof(tmp), "%s.tmp", path);
        fd = open(tmp, O_RDWR | O_CREAT | O_TRUNC | PG_BINARY, 0600);
        created = fd >= 0;
    }
    if (fd < 0)
        ereport(PANIC,
                (errcode_for_file_access(),
                 errmsg("could not open the CSR durable point \"%s\": %m", path)));
    if (created)
    {
        best = -1;              /* a new file: its first record */
        target = 0;
    }
    else
    {
        best = gs_durable_read_fd(fd, rec);
        target = best < 0 ? 0 : 1 - best;
    }
    memset(&w, 0, sizeof(w));
    w.magic = GS_DURABLE_MAGIC;
    w.version = GS_DURABLE_VERSION;
    w.counter = (best < 0 ? 0 : rec[best].counter) + 1;
    w.seq = pos->seq;
    w.offset = pos->offset;
    w.lsn = lsn;
    w.crc = gs_durable_crc(&w);
    if (pwrite(fd, &w, sizeof(w), (off_t) target * GS_DURABLE_STRIDE) != (ssize_t) sizeof(w) ||
        pg_fsync(fd) != 0)
        ereport(PANIC,
                (errcode_for_file_access(),
                 errmsg("could not write the CSR durable point \"%s\": %m", path)));
    close(fd);
    if (created)
    {
        char    tmp[MAXPGPATH];

        snprintf(tmp, sizeof(tmp), "%s.tmp", path);
        if (rename(tmp, path) != 0)
            ereport(PANIC,
                    (errcode_for_file_access(),
                     errmsg("could not rename \"%s\" to \"%s\": %m", tmp, path)));
        gs_journal_fsync_dir();
    }
}

int
gs_journal_durable_read(Oid db, int graph_id, GsJournalPos *pos, uint64 *lsn)
{
    return gs_journal_durable_read_file(gs_journal_durable_path(db, graph_id), pos, lsn);
}

static int
gs_journal_durable_read_file(const char *path, GsJournalPos *pos, uint64 *lsn)
{
    GsDurableRec rec[2];
    int fd = open(path, O_RDONLY | PG_BINARY);
    int     best;

    if (fd < 0)
        return errno == ENOENT ? 0 : -1;
    best = gs_durable_read_fd(fd, rec);
    close(fd);
    if (best < 0)
        return -1;
    pos->seq = rec[best].seq;
    pos->offset = rec[best].offset;
    if (lsn)
        *lsn = rec[best].lsn;
    return 1;
}

/* Is the file one whose making never finished: shorter than the header, or
 * nothing but zeros (a file system may keep a file's length and lose its
 * bytes), and no header that reads? */
static bool
gs_journal_file_unfinished(const char *path)
{
    int fd = open(path, O_RDONLY);
    GsJournalHeader hdr;
    struct stat st;
    bool unfinished = false;

    if (fd < 0)
        return false;
    if (!gs_journal_read_header_format(fd, &hdr) && fstat(fd, &st) == 0)
    {
        unfinished = true;
        if (st.st_size >= (off_t)sizeof(hdr))
        {
            char buf[8192];
            off_t at = 0;
            ssize_t n;
            ssize_t i;

            while (unfinished && (n = pread(fd, buf, sizeof(buf), at)) > 0)
            {
                for (i = 0; i < n && buf[i] == 0; i++)
                    ;
                unfinished = i == n;
                at += n;
            }
            unfinished = unfinished && at == st.st_size;
        }
    }
    close(fd);
    return unfinished;
}

/*
 * Removes what a crash left of a journal file that was being made: a name
 * ending in .tmp (gs_journal_place_file), and a journal's newest file
 * without a header, which versions up to 0.3.1 could leave.  Such a file
 * holds no commit: a commit flushes the file it wrote to, header first.
 * Redo makes it again when the WAL has records for it.  Otherwise the next
 * write goes on in the file before it, or makes the first file again when
 * there is none.  The file of a TRUNCATE is flushed before the floor that
 * names it is written, so a crash leaves no floor that names a file removed
 * here.  A durable point past the file's start says that entries
 * were flushed to it, so a file that then has no header is damaged and is
 * kept, for the reads that refuse it.  A point at its start says nothing of
 * the kind: those versions wrote one for a file without a header at the end
 * of the recovery after the crash.
 */
static void
gs_journal_drop_unfinished(void)
{
    const char *dirpath = graph_store_dir_public();
    DIR *dir;
    struct dirent *ent;
    bool removed = false;

    dir = AllocateDir(dirpath);
    if (dir == NULL)
        return;
    while ((ent = ReadDir(dir, dirpath)) != NULL)
    {
        unsigned int db, seq;
        int graph_id, len = 0;
        char path[MAXPGPATH];
        bool tmp;

        if (sscanf(ent->d_name, "plexaridb_graph_store_%u_%d.delta.%u%n", &db, &graph_id, &seq,
                   &len) != 3 ||
            len == 0)
            continue;
        tmp = strcmp(ent->d_name + len, ".tmp") == 0;
        if (!tmp && ent->d_name[len] != '\0')
            continue;
        snprintf(path, sizeof(path), "%s/%s", dirpath, ent->d_name);
        if (!tmp)
        {
            GsJournalPos at = {0, 0};
            uint32 *seqs;
            uint32 newest;
            int n;

            if (!gs_journal_file_unfinished(path) || gs_journal_is_broken((Oid)db, graph_id))
                continue;
            seqs = gs_journal_retained_seqs((Oid)db, graph_id, &n);
            if (seqs == NULL)
                continue;
            newest = seqs[n - 1];
            pfree(seqs);
            if (seq != newest)
                continue;
            if (gs_journal_durable_read((Oid)db, graph_id, &at, NULL) != 0 &&
                (at.seq != seq || at.offset != 0))
                continue;
        }
        /* The point at the start of the file goes first: one left behind
         * would say that a file is missing. */
        if (!tmp && unlink(gs_journal_durable_path((Oid)db, graph_id)) == 0)
            gs_journal_fsync_dir();
        if (unlink(path) != 0 && errno != ENOENT)
            ereport(FATAL,
                    (errcode_for_file_access(),
                     errmsg("could not remove the unfinished CSR journal file \"%s\": %m", path)));
        ereport(LOG, (errmsg("removed the unfinished CSR journal file \"%s\"", path),
                      errdetail("The server stopped while the file was being made; "
                                "no committed change was in it.")));
        removed = true;
    }
    FreeDir(dir);
    if (removed)
        gs_journal_fsync_dir();
}

static void gs_journal_give_points(void);

/*
 * Every start, in the postmaster before any other process exists (the
 * store's shared-memory hook, outside a child): each journal is cut back to
 * its durable point.  After a clean shutdown it ends there and nothing is
 * cut.  After a crash, whether or not redo runs ("redo is not required"
 * after a crash right behind a checkpoint), what lies past it is entries
 * the kernel may have written back before their WAL reached the disk -- a
 * transaction that never committed, whose xid recovery may hand out again
 * -- and entries redo refills from the WAL.  The cut comes before redo's
 * seal, so the seal's last LSN is the cut journal's.  A point no record of
 * which is valid refuses the start: the cut it would make is unknown.
 */
void
gs_journal_durable_cut_all(void)
{
    const char *dirpath = graph_store_dir_public();
    DIR    *dir;
    struct dirent *ent;
    int     stores = 0;
    uint64  scans = gs_journal_dir_scans;

    dir = AllocateDir(dirpath);
    if (dir == NULL)
        return;
    while ((ent = ReadDir(dir, dirpath)) != NULL)
    {
        unsigned int db;
        int     graph_id, len = 0, n, i, r;
        GsJournalPos at;
        uint32 *seqs;
        int64   cut = 0, c;

        if (sscanf(ent->d_name, "plexaridb_graph_store_%u_%d.delta.durable%n",
                   &db, &graph_id, &len) != 2 || ent->d_name[len] != '\0' || len == 0)
            continue;
        r = gs_journal_durable_read((Oid) db, graph_id, &at, NULL);
        if (r == 0)
            continue;
        if (r < 0)
            ereport(FATAL,
                    (errmsg("the CSR durable point \"%s\" has no valid record",
                            gs_journal_durable_path((Oid) db, graph_id)),
                     errdetail("It names where the store's journal is on disk; "
                               "without it a crash's unflushed entries cannot be "
                               "told from committed ones."),
                     errhint("Move the file aside to start without the cut, then "
                             "rebuild the store of database %u with "
                             "pdb_graph_store_build().", db)));
        seqs = gs_journal_retained_seqs((Oid) db, graph_id, &n);
        for (i = 0; i < n; i++)
        {
            const char *path = gs_journal_segment_path((Oid) db, graph_id, seqs[i]);

            if (seqs[i] > at.seq)
            {
                int     fd = open(path, O_RDONLY);

                c = fd >= 0 ? gs_journal_entry_count(fd) : 0;
                if (fd >= 0)
                    close(fd);
                if (unlink(path) != 0 && errno != ENOENT)
                    ereport(FATAL,
                            (errcode_for_file_access(),
                             errmsg("could not remove \"%s\" past the CSR durable point: %m",
                                    path)));
                cut += c;
            }
            else if (seqs[i] == at.seq)
            {
                c = gs_journal_truncate_file(path, at.offset, FATAL);
                cut += Max(c, 0);
            }
        }
        if (seqs)
            pfree(seqs);
        if (cut > 0)
        {
            ereport(LOG,
                    (errmsg("CSR journal of database %u: cut %lld entries past its "
                            "durable point (segment %u entry %lld); redo refills "
                            "every committed one from the WAL",
                            db, (long long) cut, at.seq, (long long) at.offset)));
            stores++;
        }
    }
    FreeDir(dir);
    if (stores > 0)
        gs_journal_fsync_dir();
    /* After the cut, which removes every file past a durable point. */
    gs_journal_drop_unfinished();
    gs_journal_give_points();
    /* The scans above are the postmaster's, and every backend it forks
     * would start with them on its own counter (pdb_journal_dir_scans()). */
    gs_journal_dir_scans = scans;
}

/* What the durable points said when this recovery began; redo sets the files
 * aside (gs_journal_startup). */
typedef struct GsRedoCover
{
    Oid db;
    int graph_id;
    GsJournalPos pos;
    uint64 lsn;         /* 0: not known */
    bool late;          /* the files do not hold it yet: checked once redo has come
                         * that far (gs_redo_cover_reached) */
    bool marked;        /* marked broken until then */
    GsJournalPos saved; /* pos as it was read: where the journal of a broken
                         * store should reach (gs_journal_durable_after_recovery) */
} GsRedoCover;

static GsRedoCover *gs_redo_covers = NULL;
static int gs_redo_ncovers = 0;
static int gs_redo_covers_cap = 0;

/*
 * The end of recovery, after redo's flush: every journal's point at its
 * end.  Redo wrote with its own regime and the point was set aside while it
 * did (gs_journal_startup); a primary's commits now move it again.
 */
void
gs_journal_durable_after_recovery(void)
{
    const char *dirpath = graph_store_dir_public();
    DIR    *dir;
    struct dirent *ent;
    int k;

    dir = AllocateDir(dirpath);
    if (dir == NULL)
        return;
    while ((ent = ReadDir(dir, dirpath)) != NULL)
    {
        unsigned int db;
        int     graph_id, len = 0;
        GsJournalPos tail, kept;
        char aside[MAXPGPATH];
        int fd, i;
        uint64  lsn = 0;

        /* One name per journal: its first retained file is enough to know it
         * exists; the tail and the point come from the active one. */
        if (sscanf(ent->d_name, "plexaridb_graph_store_%u_%d.delta.%*u%n",
                   &db, &graph_id, &len) != 2 || ent->d_name[len] != '\0' || len == 0)
            continue;
        gs_journal_tail_pos((Oid) db, graph_id, &tail);
        if (tail.seq == 0 ||
            strcmp(ent->d_name, strrchr(gs_journal_segment_path((Oid) db, graph_id, tail.seq), '/') + 1) != 0)
            continue;           /* not the active file */
        fd = open(gs_journal_segment_path((Oid) db, graph_id, tail.seq), O_RDONLY);
        if (fd >= 0)
        {
            lsn = gs_journal_file_last_lsn(fd);
            close(fd);
        }
        /* A journal that lost entries keeps the point that says how far it
         * should reach: its end as it is now would let the next write follow
         * the loss, and a TRUNCATE take the lost file's number again.  For a
         * file that is gone the point was set aside, and comes back. */
        for (i = 0; i < gs_redo_ncovers; i++)
        {
            const GsRedoCover *c = &gs_redo_covers[i];

            if (c->db == (Oid)db && c->graph_id == graph_id &&
                gs_journal_pos_cmp(&c->saved, &tail) > 0 && gs_journal_is_broken(c->db, graph_id))
            {
                tail = c->saved;
                lsn = c->lsn;
            }
        }
        strlcpy(aside, gs_redo_cover_path((Oid)db, graph_id), sizeof(aside));
        if (gs_journal_durable_read_file(aside, &kept, NULL) == 1 &&
            gs_journal_pos_cmp(&kept, &tail) == 0)
        {
            (void)durable_rename(aside, gs_journal_durable_path((Oid)db, graph_id), PANIC);
            continue;
        }
        gs_journal_durable_write((Oid) db, graph_id, &tail, lsn);
        (void)unlink(gs_redo_cover_path((Oid)db, graph_id));
    }
    FreeDir(dir);
    /* A journal that lost every file has no name above: its point comes back
     * too, or a TRUNCATE would take it for a store that never had one. */
    for (k = 0; k < gs_redo_ncovers; k++)
    {
        const GsRedoCover *c = &gs_redo_covers[k];
        char from[MAXPGPATH];

        strlcpy(from, gs_redo_cover_path(c->db, c->graph_id), sizeof(from));
        if (access(from, F_OK) == 0 && gs_journal_is_broken(c->db, c->graph_id) &&
            gs_journal_active_seq(c->db, c->graph_id, NULL) == 0)
            (void)durable_rename(from, gs_journal_durable_path(c->db, c->graph_id), PANIC);
    }
}

/*
 * The startup process appends the entries WAL redo hands it.  Two facts
 * make that exact rather than approximate:
 *
 *   - every entry carries the end LSN of its own WAL record, so "already
 *     journaled" is a comparison, not a guess: an entry is appended only when
 *     its LSN is beyond the last valid entry the file already holds;
 *   - a torn tail is cut at startup before redo begins, so the last valid
 *     entry is the file's real end and a lost suffix is simply re-appended.
 *
 * DURABILITY WITHOUT A FLUSH PER RECORD
 *
 * Redo writes a property record's bytes into the blob log and its entry
 * into the journal at once, without a flush: a hot standby's backends read
 * the journal up to the replay position, so an entry must be in the file
 * when the commit that makes it visible is replayed.  The kernel writes
 * files back in its own order, so no flush can make the bytes durable
 * ahead of the entry naming them; the bytes prove themselves instead.  A
 * record's header holds its length and a CRC over the bytes, a record is
 * never empty (a jsonb container has a header), and a region whose
 * writeback never happened reads back as zeros after an OS crash (XFS and
 * ext4 expose unwritten extents as zeros, never as stale data).  An entry
 * whose record reads back with length 0, past its file's end, or with the
 * wrong CRC did not survive.
 *
 * Redo flushes every blob log it wrote and then the journal:
 *   - every plexaridb.csr_redo_flush_records entries or
 *     plexaridb.csr_redo_flush_ms, whichever comes first;
 *   - when the server's redo pointer moves: a restartpoint began, and it
 *     will recycle the WAL before it;
 *   - before a segment roll (a roll record), at the end of recovery, and
 *     when the startup process exits;
 *   - and when redo goes idle: its first unflushed write arms a timeout of
 *     plexaridb.csr_redo_flush_ms, whose handler flushes whatever is still
 *     unflushed.  Without it a standby that stops receiving writes would
 *     keep its last ones unflushed until the next, and a restartpoint
 *     would pass them.
 *
 * A side file per (database, graph), ".delta.flushed", says whether redo
 * has written since its last flush.  Before its first write after a flush,
 * redo records "dirty from" that write's LSN, with the kernel's boot id,
 * and fsyncs it; each flush records "clean".  At the next startup a dirty
 * mark names the window to check, at most a flush interval of entries:
 *
 *   - an entry in it whose bytes do not check cuts the journal there.  Redo
 *     refills the cut from WAL when the recovery starts before it; when the
 *     recovery starts past it, that WAL may be gone, and the journal is
 *     marked broken so the graph is refused, never served short;
 *   - after an OS crash (another boot id, or none to compare), entries past
 *     the file's surviving end may be gone without a trace.  When the window
 *     began at or before the recovery's start and the file ends before it,
 *     the WAL cannot refill them: the journal is marked broken too.
 *
 * With the same boot id the page cache held every write, so nothing past
 * the file's end can be missing; the window is checked and flushed all the
 * same.  The check reads a record's bytes only for the entries in the
 * window, so a restart costs a flush interval's reads at most.
 */

#define GS_REDO_BLOB_FDS     4           /* blob logs redo keeps open per journal */
#define GS_REDO_MARK_MAGIC   0x504d524bu /* "PMRK" */

typedef struct GsRedoState
{
    Oid     db;
    int     graph_id;
    int     fd;             /* the journal: -1 closed, -2 broken for this recovery */
    uint64  last_lsn;
    bool    dirty;          /* written since the last flush */
    bool    strict;         /* the side file cannot be written: flush each record's bytes */
    bool created;           /* a blob log or the journal was created since the
                             * last flush */
    int     mark_fd;        /* the side file, -1 until first written */
    volatile sig_atomic_t flush_failed;  /* an fsync outside gs_redo_flush_state
                                          * failed (the idle timer's, an evicted
                                          * blob log's): the next flush marks the
                                          * journal broken */
    int     nblob;
    uint32  blob_seq[GS_REDO_BLOB_FDS];
    int     blob_fd[GS_REDO_BLOB_FDS];
    /* Entries the journal had and lost (gs_redo_gap_take), while it is open
     * whether the WAL brings them all back. */
    bool gap;
    bool gap_marked;  /* the files do not show the loss: the journal is
                       * marked broken until the gap is closed */
    bool gap_unmarks; /* this gap made that marker, and may remove it */
    uint32 gap_seq;   /* the file it is in */
    int64 gap_at;     /* the first lost entry's index */
    int64 gap_want;   /* how many were lost; -1 when not known */
    uint64 gap_lo;    /* they lie between these two LSNs, exclusive */
    uint64 gap_hi;
    uint64 sealed_lsn; /* the last entry redo had flushed when this recovery
                        * began, 0 when not known */
    int64 gap_have;    /* how many redo has brought back */
    GsJournalEntry *gap_entries;
} GsRedoState;

static void gs_journal_redo_append_body(Oid db, int graph_id, const GsJournalEntry *e);

/* This recovery began from a base backup that it has not caught up with: its
 * files were copied one after another, so a journal can be shorter than the
 * files copied after it say, and the WAL fills it. */
static bool gs_redo_from_backup = false;

/* The side file's one record. */
typedef struct GsRedoMark
{
    uint32  magic;
    uint32  dirty;
    uint64  lsn;            /* dirty: redo's first write since the last flush;
                             * clean: the last entry the flush covered */
    char    boot_id[40];    /* the kernel's boot id when written; "" unknown */
    uint32  crc;            /* CRC-32C over everything before it */
    uint32  reserved;
} GsRedoMark;

/* The blob logs a startup check opened, and what it found. */
typedef struct GsRedoCheck
{
    Oid     db;
    int     graph_id;
    uint64  from_lsn;       /* check the entries at or past it */
    bool    cut;            /* an entry's bytes did not check */
    uint64  cut_lsn;
    int64   checked;        /* entries whose bytes were read */
    int     nseq;
    uint32  seq[GS_REDO_BLOB_FDS * 4];
    int     fd[GS_REDO_BLOB_FDS * 4];
    off_t   size[GS_REDO_BLOB_FDS * 4];
} GsRedoCheck;

int plexaridb_csr_redo_flush_records = 10000;
int plexaridb_csr_redo_flush_ms = 1000;

static GsRedoState *gs_redo = NULL;
static int          gs_redo_n = 0;
static int          gs_redo_cap = 0;
static int64        gs_redo_unflushed = 0;  /* entries written since the last flush */
static TimestampTz  gs_redo_dirty_since = 0;    /* the first write since the last flush */
static XLogRecPtr   gs_redo_seen_redo = InvalidXLogRecPtr;  /* redo pointer at the last flush */
static XLogRecPtr   gs_redo_start = InvalidXLogRecPtr;      /* where this recovery began */
static uint64       gs_redo_flushes = 0;
static uint64       gs_redo_cuts = 0;
static bool         gs_redo_exit_hooked = false;

/* The idle timer (the startup process only).  Its handler runs in signal
 * context, so redo's own code marks itself busy and the handler then only
 * notes that a flush is due. */
static TimeoutId    gs_redo_timeout = MAX_TIMEOUTS;
static volatile sig_atomic_t gs_redo_busy = 0;
static volatile sig_atomic_t gs_redo_timer_due = 0;
static uint64       gs_redo_timer_flushes = 0;
static char         gs_redo_dir[MAXPGPATH];     /* the store directory, for the handler */

static GsRedoState *gs_redo_state(Oid db, int graph_id);
static inline void gs_redo_enter(void);
static void gs_redo_leave(void);

/* The kernel's boot id, read once; "" where the system has none. */
static const char *
gs_boot_id(void)
{
    static char id[40];
    static bool known = false;

    if (!known)
    {
        int fd = open("/proc/sys/kernel/random/boot_id", O_RDONLY);

        memset(id, 0, sizeof(id));
        if (fd >= 0)
        {
            ssize_t n = read(fd, id, sizeof(id) - 1);

            close(fd);
            if (n <= 0)
                id[0] = '\0';
            else
            {
                id[n] = '\0';
                while (n > 0 && (id[n - 1] == '\n' || id[n - 1] == ' '))
                    id[--n] = '\0';
            }
        }
        known = true;
    }
    return id;
}

static const char *
gs_redo_mark_path(Oid db, int graph_id)
{
    static char buf[MAXPGPATH];

    snprintf(buf, sizeof(buf), "%s/plexaridb_graph_store_%u_%d.delta.flushed",
             graph_store_dir_public(), db, graph_id);
    return buf;
}

/* 1 read, 0 no side file (nothing redo wrote is pending), -1 unreadable. */
static int
gs_redo_mark_read(Oid db, int graph_id, GsRedoMark *m)
{
    int fd = open(gs_redo_mark_path(db, graph_id), O_RDONLY);
    ssize_t n;

    if (fd < 0)
        return errno == ENOENT ? 0 : -1;
    n = read(fd, m, sizeof(*m));
    close(fd);
    if (n != (ssize_t) sizeof(*m) || m->magic != GS_REDO_MARK_MAGIC ||
        m->crc != gs_blob_crc(m, offsetof(GsRedoMark, crc)))
        return -1;
    m->boot_id[sizeof(m->boot_id) - 1] = '\0';
    return 1;
}

/* The LSN of the last entry redo flushed, when it has written none since. */
static bool
gs_redo_mark_covers(Oid db, int graph_id, uint64 *lsn)
{
    GsRedoMark m;

    if (gs_redo_mark_read(db, graph_id, &m) != 1 || m.dirty)
        return false;
    *lsn = m.lsn;
    return true;
}

/* The record into an open side file: a pwrite and an fsync, nothing else,
 * so the idle timer's handler can call it (the boot id is read before the
 * first mark is written). */
static bool
gs_redo_mark_pwrite(GsRedoState *st, bool dirty, uint64 lsn)
{
    GsRedoMark m;

    memset(&m, 0, sizeof(m));
    m.magic = GS_REDO_MARK_MAGIC;
    m.dirty = dirty ? 1 : 0;
    m.lsn = lsn;
    strlcpy(m.boot_id, gs_boot_id(), sizeof(m.boot_id));
    m.crc = gs_blob_crc(&m, offsetof(GsRedoMark, crc));
    return pwrite(st->mark_fd, &m, sizeof(m), 0) == (ssize_t) sizeof(m) &&
           pg_fsync(st->mark_fd) == 0;
}

static bool
gs_redo_mark_write(GsRedoState *st, bool dirty, uint64 lsn)
{
    bool created = false;

    if (st->mark_fd < 0)
    {
        const char *path = gs_redo_mark_path(st->db, st->graph_id);

        created = access(path, F_OK) != 0;
        st->mark_fd = open(path, O_RDWR | O_CREAT, 0600);
        if (st->mark_fd < 0)
            return false;
    }
    if (!gs_redo_mark_pwrite(st, dirty, lsn))
        return false;
    if (created)
        gs_journal_fsync_dir();
    return true;
}

/*
 * Before redo's first write since a flush: the side file says "dirty from
 * lsn", durably, so a crash before the next flush is checked at restart.
 * A side file that cannot be written leaves the old order for this
 * recovery: each record's bytes flushed before its entry is written.
 */
static void
gs_redo_note_write(GsRedoState *st, uint64 lsn)
{
    if (st->dirty)
        return;
    if (!st->strict && !gs_redo_mark_write(st, true, lsn))
    {
        ereport(WARNING,
                (errcode_for_file_access(),
                 errmsg("could not write \"%s\": %m",
                        gs_redo_mark_path(st->db, st->graph_id)),
                 errdetail("Redo flushes each property record's bytes before "
                           "the journal entry naming them for the rest of "
                           "this recovery.")));
        st->strict = true;
    }
    st->dirty = true;
    if (gs_redo_dirty_since == 0)
        gs_redo_dirty_since = GetCurrentTimestamp();
    if (gs_redo_timeout < MAX_TIMEOUTS && !get_timeout_active(gs_redo_timeout))
        enable_timeout_after(gs_redo_timeout, plexaridb_csr_redo_flush_ms);
}

/* The redo state's descriptor for seq's blob log, opened on first use. */
static int
gs_redo_blob_fd(GsRedoState *st, uint32 seq)
{
    const char *path;
    int i, fd;

    for (i = 0; i < st->nblob; i++)
        if (st->blob_seq[i] == seq)
            return st->blob_fd[i];
    if (st->nblob == GS_REDO_BLOB_FDS)
    {
        /* Flushing bytes early is always safe; the oldest makes room.  A
         * failed fsync cannot be retried into proof (the pages may be
         * gone): the next flush marks the journal broken. */
        if (pg_fsync(st->blob_fd[0]) != 0)
            st->flush_failed = 1;
        close(st->blob_fd[0]);
        memmove(&st->blob_seq[0], &st->blob_seq[1], (GS_REDO_BLOB_FDS - 1) * sizeof(uint32));
        memmove(&st->blob_fd[0], &st->blob_fd[1], (GS_REDO_BLOB_FDS - 1) * sizeof(int));
        st->nblob--;
    }
    path = gs_blob_segment_path(st->db, st->graph_id, seq);
    if (access(path, F_OK) != 0)
        st->created = true;
    fd = open(path, O_RDWR | O_CREAT, 0600);
    if (fd < 0)
        return -1;
    st->blob_seq[st->nblob] = seq;
    st->blob_fd[st->nblob] = fd;
    st->nblob++;
    return fd;
}

/*
 * gs_blob_redo_write -- redo's side: the record at the primary's offset in
 * seq's log (a hole where the primary's log held records this timeline did
 * not commit is fine: nothing references them).  Not flushed: the record's
 * header proves its bytes at the next startup, and the cadence flushes
 * them (see "durability without a flush per record" above).  Redo calls it
 * only for an entry the journal does not hold yet (gs_journal_redo_wants).
 */
static bool
gs_blob_redo_write_body(Oid db, int graph_id, uint32 seq, int64 offset,
                        const void *bytes, uint32 len, uint64 lsn)
{
    GsRedoState *st = gs_redo_state(db, graph_id);
    GsBlobHeader h;
    int     fd;

    /* A record with bytes is never empty: the readers and the startup check
     * read a zero length as bytes that never reached the disk. */
    if (len == 0)
        return false;
    gs_redo_note_write(st, lsn);
    fd = gs_redo_blob_fd(st, seq);
    if (fd < 0)
        return false;
    h.len = len;
    h.crc = gs_blob_crc(bytes, len);
    if (pwrite(fd, &h, sizeof(h), (off_t) offset) != (ssize_t) sizeof(h) ||
        pwrite(fd, bytes, len, (off_t) offset + (off_t) sizeof(h)) != (ssize_t) len)
        return false;
    if (st->strict && pg_fsync(fd) != 0)
        return false;
    return true;
}

bool
gs_blob_redo_write(Oid db, int graph_id, uint32 seq, int64 offset,
                   const void *bytes, uint32 len, uint64 lsn)
{
    bool ok;

    gs_redo_enter();
    ok = gs_blob_redo_write_body(db, graph_id, seq, offset, bytes, len, lsn);
    gs_redo_leave();
    return ok;
}

/*
 * gs_blob_redo_restore -- redo's side for a property record whose journal
 * entry is already there: the bytes are written again unless the blob log
 * holds them.  Returns 1 when they were written, -1 when the write failed,
 * and 0 when nothing was written: the blob log held them, the record has
 * no bytes, the journal's segment is gone, or redo has given up on this
 * journal.
 *
 * After a crash the entry implies its bytes, since both were flushed
 * together.  A base backup copies the two files at different moments, and
 * may list the directory before the blob log exists, so its journal can
 * hold an entry whose bytes its blob log lacks; every such entry was
 * written after the backup began, and so its record is replayed here.
 * Nothing is written for a segment that is no longer there.
 */
static int
gs_blob_redo_restore_body(Oid db, int graph_id, uint32 seq, int64 offset, const void *bytes,
                          uint32 len, uint64 lsn)
{
    GsRedoState *st = gs_redo_state(db, graph_id);
    GsBlobHeader h;
    int fd;
    bool held = false;

    if (len == 0 || st->fd == -2)
        return 0;
    /* A record older than the journal's last entry may name a segment a
     * build has pruned since, blob log and all: nothing reads its bytes,
     * and writing them would leave a blob log with no segment beside it,
     * which no prune would ever remove. */
    if (access(gs_journal_segment_path(db, graph_id, seq), F_OK) != 0)
        return 0;
    fd = gs_redo_blob_fd(st, seq);
    if (fd < 0)
        return -1;
    if (pread(fd, &h, sizeof(h), (off_t)offset) == (ssize_t)sizeof(h) &&
        gs_blob_len_ok(h.len, MaxAllocSize) && h.len == len && h.crc == gs_blob_crc(bytes, len))
    {
        char *buf = palloc(len);

        held = pread(fd, buf, len, (off_t)offset + (off_t)sizeof(h)) == (ssize_t)len &&
               memcmp(buf, bytes, len) == 0;
        pfree(buf);
    }
    if (held)
        return 0;
    return gs_blob_redo_write_body(db, graph_id, seq, offset, bytes, len, lsn) ? 1 : -1;
}

int
gs_blob_redo_restore(Oid db, int graph_id, uint32 seq, int64 offset, const void *bytes, uint32 len,
                     uint64 lsn)
{
    int r;

    gs_redo_enter();
    r = gs_blob_redo_restore_body(db, graph_id, seq, offset, bytes, len, lsn);
    gs_redo_leave();
    return r;
}

/* ---- the startup check ---- */

/* Whether the record at offset in seq's blob log holds its bytes. */
static bool
gs_redo_check_bytes(GsRedoCheck *chk, uint32 seq, int64 offset)
{
    GsBlobHeader h;
    int     i, fd = -1;
    off_t   size = 0;
    char   *buf;
    bool    ok;

    for (i = 0; i < chk->nseq; i++)
        if (chk->seq[i] == seq)
        {
            fd = chk->fd[i];
            size = chk->size[i];
            break;
        }
    if (i == chk->nseq)
    {
        struct stat st;

        fd = open(gs_blob_segment_path(chk->db, chk->graph_id, seq), O_RDWR);
        if (fd >= 0 && fstat(fd, &st) == 0)
            size = st.st_size;
        if (chk->nseq < (int) lengthof(chk->seq))
        {
            chk->seq[chk->nseq] = seq;
            chk->fd[chk->nseq] = fd;
            chk->size[chk->nseq] = size;
            chk->nseq++;
        }
    }
    if (fd < 0)
        return false;               /* the log itself did not survive */
    chk->checked++;
    ok = offset >= 0 &&
         pread(fd, &h, sizeof(h), (off_t) offset) == (ssize_t) sizeof(h) &&
         gs_blob_len_ok(h.len, MaxAllocSize) &&
         (off_t) offset + (off_t) sizeof(h) + (off_t) h.len <= size;
    if (ok)
    {
        buf = palloc(h.len);
        ok = pread(fd, buf, h.len, (off_t) offset + (off_t) sizeof(h)) == (ssize_t) h.len &&
             gs_blob_crc(buf, h.len) == h.crc;
        pfree(buf);
    }
    if (i == chk->nseq && chk->nseq == (int) lengthof(chk->seq))
        close(fd);                  /* not kept: the table is full */
    return ok;
}

/* The logs a check read, made durable (they may hold writes the crash left
 * in the page cache only) and closed.  False when a flush failed. */
static bool
gs_redo_check_close(GsRedoCheck *chk)
{
    bool ok = true;
    int  i;

    for (i = 0; i < chk->nseq; i++)
        if (chk->fd[i] >= 0)
        {
            if (pg_fsync(chk->fd[i]) != 0)
                ok = false;
            close(chk->fd[i]);
        }
    chk->nseq = 0;
    return ok;
}

/*
 * Whether a journal that had been flushed up to lsn can rightly hold less when
 * this recovery begins.  Only in a base backup, whose files were copied one
 * after another, and only past the point its recovery begins at: what came
 * before was in the files before the copy began.
 */
static bool
gs_redo_may_be_short(uint64 lsn)
{
    return gs_redo_from_backup && (lsn == 0 || lsn > (uint64)gs_redo_start);
}

/* Whether a cover speaks of this database's store as it is now.  It does not
 * when the journal there began after it: a backup can copy the point of a store
 * and then the files of the one made in its place.  Nor is it needed when the
 * base holds everything up to a later file. */
static bool
gs_redo_cover_outdated(const GsRedoCover *c)
{
    int fd = open(gs_journal_segment_path(c->db, c->graph_id, 1), O_RDONLY);
    GsJournalHeader hdr;
    GsJournalEntry e;
    uint64 began = 0;

    if (fd >= 0)
    {
        if (gs_journal_read_header(fd, &hdr))
        {
            began = hdr.watermark;
            if (gs_journal_read_entry(fd, gs_journal_hdr_size(&hdr), 0, &e))
                began = Max(began, e.lsn);
            /* The point of a journal that holds one entry is that entry's. */
            if (c->lsn != 0 && began > c->lsn)
            {
                close(fd);
                return true;
            }
        }
        close(fd);
    }
    return c->graph_id == PDB_STORE_ALL_EDGES_GID && graph_store_redo_base_seq(c->db) > c->pos.seq;
}

/* The cover is settled: nothing of it stays on disk. */
static void
gs_redo_cover_done(GsRedoCover *c, bool whole)
{
    c->late = false;
    c->pos.offset = 0;
    if (whole && c->marked)
        gs_journal_clear_broken(c->db, c->graph_id);
    c->marked = false;
    if (unlink(gs_redo_cover_path(c->db, c->graph_id)) == 0)
        gs_journal_fsync_dir();
}

/*
 * Redo has come as far as what had been flushed of a journal whose files did
 * not hold it all when the recovery began: a backup's, or one that lost its
 * newest file.  Either the WAL has filled the files again, or entries are lost.
 */
static void
gs_redo_cover_reached(GsRedoCover *c)
{
    const char *path = gs_journal_segment_path(c->db, c->graph_id, c->pos.seq);
    int fd = open(path, O_RDONLY);
    GsJournalHeader hdr;
    GsJournalEntry e;
    bool whole = fd >= 0 && gs_journal_read_header(fd, &hdr) &&
                 gs_journal_read_entry(fd, gs_journal_hdr_size(&hdr), c->pos.offset - 1, &e) &&
                 (c->lsn == 0 || e.lsn == c->lsn);

    if (fd >= 0)
        close(fd);
    if (whole || gs_redo_cover_outdated(c))
    {
        gs_redo_cover_done(c, true);
        return;
    }
    path = gs_journal_segment_path(c->db, c->graph_id, c->pos.seq);
    ereport(WARNING, (errcode(ERRCODE_DATA_CORRUPTED),
                      errmsg("CSR journal file \"%s\" lost saved entries", path),
                      errdetail("It held %lld entries, and the WAL did not bring them all back.  "
                                "The graph is not read from it.",
                                (long long)c->pos.offset)));
    if (!gs_journal_is_broken(c->db, c->graph_id))
    {
        char why[MAXPGPATH + 64];

        snprintf(why, sizeof(why), "\"%s\" lost saved entries", gs_journal_shown_path(path));
        gs_journal_mark_broken(c->db, c->graph_id, why);
    }
    /* The file that keeps the point stays until the recovery ends, which
     * writes the point back (gs_journal_durable_after_recovery). */
    c->late = false;
    c->marked = false;
    c->pos.offset = 0;
}

/* The same for the journal whose entry of this LSN redo has just dealt with. */
static void
gs_redo_covers_passed(Oid db, int graph_id, uint64 lsn)
{
    int i;

    for (i = 0; i < gs_redo_ncovers; i++)
    {
        GsRedoCover *c = &gs_redo_covers[i];

        if (c->late && c->db == db && c->graph_id == graph_id && c->lsn != 0 && lsn >= c->lsn)
            gs_redo_cover_reached(c);
    }
}

/* Notes entries the journal had and lost (gs_journal_seal_tail).  When the file
 * will not show the loss, or only until something is written after it, the
 * journal is marked broken until redo has closed the gap. */
static void
gs_redo_gap_open(GsRedoState *st, uint32 seq, int64 at, int64 want, uint64 lo, uint64 hi,
                 bool marked)
{
    st->gap = true;
    st->gap_seq = seq;
    st->gap_unmarks = marked && !gs_journal_is_broken(st->db, st->graph_id);
    st->gap_marked = marked;
    st->gap_at = at;
    st->gap_want = want;
    st->gap_lo = lo;
    st->gap_hi = hi;
    st->gap_have = 0;
    st->gap_entries = NULL;
    if (st->gap_unmarks)
    {
        char why[MAXPGPATH + 128];

        snprintf(why, sizeof(why), "\"%s\" lost saved entries from entry %lld on",
                 gs_journal_shown_path(gs_journal_active_path(st->db, st->graph_id)),
                 (long long)at);
        gs_journal_mark_broken(st->db, st->graph_id, why);
    }
}

/* The WAL did not bring every lost entry back.  Redo goes on appending, so the
 * files keep the primary's numbers and indexes, and a TRUNCATE's roll finds a
 * journal it can start afresh. */
static void
gs_redo_gap_report(GsRedoState *st)
{
    if (!st->gap)
        return;
    ereport(WARNING,
            (errcode(ERRCODE_DATA_CORRUPTED),
             errmsg("CSR journal file \"%s\" is damaged at entry %lld",
                    gs_journal_active_path(st->db, st->graph_id), (long long)st->gap_at),
             errdetail("The WAL no longer holds all of the entries lost there.  The file is "
                       "left as it is, and the graph is not read from it.")));
    if (st->gap_entries != NULL)
        pfree(st->gap_entries);
    st->gap_entries = NULL;
    st->gap = false;
}

/*
 * An entry from the WAL while the journal has a gap.  Returns true when it was
 * one of the lost ones, and is dealt with here.
 *
 * Redo brings entries in the order the journal had them, so once as many have
 * come as were lost, before any the file still has, they are the lost ones, all
 * of them: the file is cut at the gap, they are written there, and redo appends
 * the ones after them again as it reaches them.  If an entry from behind the gap
 * comes first, the recovery began too late in the WAL, and the gap stays.
 */
static bool
gs_redo_gap_take(GsRedoState *st, const GsJournalEntry *e)
{
    const char *path;
    int64 i;

    if (!st->gap || e->lsn <= st->gap_lo)
        return false;
    if (e->lsn >= st->gap_hi || st->gap_want < 0)
    {
        gs_redo_gap_report(st);
        return false;
    }
    if (st->gap_entries == NULL)
        st->gap_entries = MemoryContextAllocExtended(
            TopMemoryContext, (Size)st->gap_want * sizeof(GsJournalEntry), MCXT_ALLOC_HUGE);
    st->gap_entries[st->gap_have++] = *e;
    if (st->gap_have < st->gap_want)
        return true;
    gs_redo_note_write(st, st->gap_entries[0].lsn);
    path = gs_journal_active_path(st->db, st->graph_id);
    if (gs_journal_truncate_file(path, st->gap_at, WARNING) < 0)
    {
        gs_redo_gap_report(st);
        return true;
    }
    ereport(LOG, (errmsg("CSR journal \"%s\": %lld damaged entries from entry %lld on are "
                         "written again from the WAL",
                         path, (long long)st->gap_want, (long long)st->gap_at)));
    st->gap = false;
    st->last_lsn = st->gap_lo;
    if (st->gap_unmarks)
        gs_journal_clear_broken(st->db, st->graph_id);
    for (i = 0; i < st->gap_want; i++)
        gs_journal_redo_append_body(st->db, st->graph_id, &st->gap_entries[i]);
    pfree(st->gap_entries);
    st->gap_entries = NULL;
    return true;
}

/*
 * Last valid entry's LSN in a file, cutting a torn tail on the way.  With a
 * check, every entry at or past its from_lsn that names blob bytes must
 * hold them, and the file is cut at the first that does not; the file is
 * fsynced before it is closed.
 *
 * A bad entry that had been whole is no torn tail, nor is a file shorter than
 * what had been flushed of it.  Where the WAL this recovery replays holds
 * everything from there on, the cut heals the file all the same: redo appends
 * the entries again.  Where that is not known, the loss is noted in st as a gap,
 * and the file is left as it is: cutting it would take away good entries that
 * nothing may bring back.  Redo closes the gap or reports it
 * (gs_redo_gap_take).
 */
static uint64
gs_journal_seal_tail(const char *journal_path, GsRedoState *st, GsRedoCheck *chk)
{
    char path[MAXPGPATH];
    int fd;
    GsJournalHeader hdr;
    GsJournalEntry e;
    int64 n, k;
    uint64 last;
    const GsRedoCover *cover = NULL;
    int i;

    /* The caller's path is in a buffer that naming another file writes over. */
    strlcpy(path, journal_path, sizeof(path));
    fd = open(path, O_RDWR);
    if (fd < 0)
        return 0;
    if (!gs_journal_read_header(fd, &hdr))
    {
        close(fd);
        return 0;
    }
    for (i = 0; i < gs_redo_ncovers; i++)
        if (gs_redo_covers[i].db == st->db && gs_redo_covers[i].graph_id == st->graph_id &&
            gs_redo_covers[i].pos.seq == hdr.seq && gs_redo_covers[i].pos.offset > 0 &&
            !gs_redo_cover_outdated(&gs_redo_covers[i]))
            cover = &gs_redo_covers[i];
    /* The header's watermark first: a segment cut or rolled to its start
     * holds no entry, and the segment before it holds every record up to
     * the watermark, which redo must not append again here. */
    last = hdr.watermark;
    n = gs_journal_entry_count(fd);
    for (k = 0; k < n; k++)
    {
        off_t off = gs_journal_hdr_size(&hdr) + (off_t) k * (off_t) sizeof(e);

        if (!gs_journal_read_entry(fd, gs_journal_hdr_size(&hdr), k, &e))
        {
            int64 good = k + 1;

            if (st->gap)
                continue; /* behind the gap, with what follows it */
            while (good < n && !gs_journal_read_entry(fd, gs_journal_hdr_size(&hdr), good, &e))
                good++;
            if (last < (uint64)gs_redo_start && good < n)
                gs_redo_gap_open(st, hdr.seq, k, good - k, last, e.lsn, false);
            else if (last < (uint64)gs_redo_start && cover != NULL &&
                     !gs_redo_may_be_short(cover->lsn) && cover->pos.offset > k)
                gs_redo_gap_open(st, hdr.seq, k, cover->pos.offset - k, last,
                                 cover->lsn > last ? cover->lsn + 1 : PG_UINT64_MAX, true);
            else if (last < (uint64)gs_redo_start && cover == NULL &&
                     !gs_redo_may_be_short(st->sealed_lsn) && chk == NULL && st->sealed_lsn > last)
                gs_redo_gap_open(st, hdr.seq, k, n - k, last, st->sealed_lsn + 1, true);
            else
            {
                if (ftruncate(fd, off) == 0)
                    (void)pg_fsync(fd);
                elog(LOG, "CSR journal \"%s\": cut a torn tail at entry %lld", path, (long long)k);
                n = k;
                break;
            }
            k = good - 1;
            continue;
        }
        if (chk != NULL && e.lsn >= chk->from_lsn &&
            GS_OP_HAS_BLOB(e.op) && e.to_node >= 0 &&
            !gs_redo_check_bytes(chk, e.graph_id, e.to_node))
        {
            if (ftruncate(fd, off) == 0)
                (void) pg_fsync(fd);
            elog(LOG, "CSR journal \"%s\": cut at entry %lld, whose property bytes "
                      "(blob log %u, offset %lld) did not survive",
                 path, (long long) k, e.graph_id, (long long) e.to_node);
            chk->cut = true;
            chk->cut_lsn = e.lsn;
            n = k;
            break;
        }
        if (e.lsn > last)
            last = e.lsn;
    }
    if (!st->gap && last < (uint64)gs_redo_start && (chk == NULL || !chk->cut))
    {
        if (cover != NULL && cover->pos.offset > n && !gs_redo_may_be_short(cover->lsn))
            gs_redo_gap_open(st, hdr.seq, n, cover->pos.offset - n, last,
                             cover->lsn > last ? cover->lsn + 1 : PG_UINT64_MAX, true);
        else if (cover == NULL && chk == NULL && st->sealed_lsn > last &&
                 !gs_redo_may_be_short(st->sealed_lsn))
            gs_redo_gap_open(st, hdr.seq, n, -1, last, st->sealed_lsn + 1, true);
    }
    /* A file whose length is not a whole number of entries has a partial
     * last record: cut it too. */
    {
        struct stat fst;
        off_t whole = gs_journal_hdr_size(&hdr) + (off_t) n * (off_t) sizeof(GsJournalEntry);

        if (fstat(fd, &fst) == 0 && fst.st_size > whole)
            if (ftruncate(fd, whole) == 0)
                (void) pg_fsync(fd);
    }
    if (chk != NULL)
        (void) pg_fsync(fd);
    close(fd);
    return last;
}

/*
 * Cuts off what a crash can leave at a journal file's end: part of an entry,
 * and entries that do not check out.  One that does not check out but has a
 * good one after it stays: cutting there would take the good ones away.
 * Returns the number of entries left, or -1 when the file could not be read
 * or cut: nothing is taken away for an entry that could not be read.
 */
static int64
gs_journal_cut_bad_end(int fd, const char *path)
{
    GsJournalHeader hdr;
    GsJournalEntry e;
    struct stat st;
    off_t start, len;
    int64 n;

    if (!gs_journal_read_header(fd, &hdr))
        return -1; /* reported by the reads that need the file */
    if (fstat(fd, &st) != 0)
        goto failed;
    start = gs_journal_hdr_size(&hdr);
    n = ((int64)st.st_size - (int64)start) / (int64)sizeof(e);
    for (; n > 0; n--)
    {
        errno = 0;
        if (pread(fd, &e, sizeof(e), start + (off_t)(n - 1) * (off_t)sizeof(e)) !=
            (ssize_t)sizeof(e))
            goto failed;
        if (gs_journal_entry_valid(&e))
            break;
    }
    len = start + (off_t)n * (off_t)sizeof(e);
    if (st.st_size > len)
    {
        if (ftruncate(fd, len) != 0)
            goto failed;
        ereport(LOG, (errmsg("CSR journal \"%s\": cut an unfinished end at entry %lld", path,
                             (long long)n)));
    }
    return n;

failed:
    ereport(WARNING, (errcode_for_file_access(),
                      errmsg("could not check the end of the CSR journal file \"%s\": %m", path),
                      errdetail("An entry left there in part would hide the ones written after "
                                "it at the next start.")));
    return -1;
}

/*
 * Gives a journal without a durable point one, at its end, after cutting off
 * an entry a crash left in part: later entries would follow it out of place,
 * and the start after that would cut them away with it.  Versions up to
 * 0.4.0 wrote no point before the first flush of a new journal.
 *
 * A journal that redo has written to is left to it: redo set the point aside
 * and has its own record of what it flushed (the .delta.flushed file), and
 * the end of recovery writes the point.  Of any other, what is there counts
 * as durable once it is flushed here.  That can include entries of a
 * transaction whose WAL a crash lost, which nothing in the file tells from
 * the rest; they are only left out when the store is read before their
 * transaction id is given out again.  A file whose header does not read is
 * left without a point, which would say that it is empty.
 */
static void
gs_journal_give_points(void)
{
    const char *dirpath = graph_store_dir_public();
    DIR *dir;
    struct dirent *ent;

    dir = AllocateDir(dirpath);
    if (dir == NULL)
        return;
    while ((ent = ReadDir(dir, dirpath)) != NULL)
    {
        unsigned int db, seq;
        int graph_id, len = 0, n, i, kept = 0;
        GsJournalPos end = {0, 0};
        GsRedoMark mark;
        uint32 *seqs;
        uint64 lsn = 0;

        if (sscanf(ent->d_name, "plexaridb_graph_store_%u_%d.delta.%u%n", &db, &graph_id, &seq,
                   &len) != 3 ||
            len == 0 || ent->d_name[len] != '\0')
            continue;
        /* Nor one whose point an interrupted recovery still keeps: the files
         * do not hold what it names. */
        if (gs_journal_durable_read((Oid)db, graph_id, &end, NULL) != 0 ||
            gs_redo_mark_read((Oid)db, graph_id, &mark) != 0 ||
            access(gs_redo_cover_path((Oid)db, graph_id), F_OK) == 0)
            continue;
        seqs = gs_journal_retained_seqs((Oid)db, graph_id, &n);
        /* Without the numbers of names of another form, such as a copy made by
         * hand: the newest file is the newest the journal itself has. */
        for (i = 0; seqs != NULL && i < n; i++)
            if (access(gs_journal_segment_path((Oid)db, graph_id, seqs[i]), F_OK) == 0)
                seqs[kept++] = seqs[i];
        for (i = 0; i < kept; i++)
        {
            const char *path = gs_journal_segment_path((Oid)db, graph_id, seqs[i]);
            int fd = open(path, O_RDWR);

            if (fd >= 0 && i == kept - 1)
            {
                end.offset = gs_journal_cut_bad_end(fd, path);
                end.seq = end.offset >= 0 ? seqs[i] : 0;
                lsn = gs_journal_file_last_lsn(fd);
            }
            if (fd < 0 || pg_fsync(fd) != 0)
                ereport(FATAL, (errcode_for_file_access(),
                                errmsg("could not flush the CSR journal file \"%s\": %m", path)));
            close(fd);
        }
        if (seqs != NULL)
            pfree(seqs);
        if (end.seq != 0)
            gs_journal_durable_write((Oid)db, graph_id, &end, lsn);
    }
    FreeDir(dir);
}

/*
 * A journal's state for this recovery, sealed on first use: its torn tail
 * cut, and, when its side file says redo had written since its last flush,
 * the window checked (see above).
 */
static void
gs_redo_seal(GsRedoState *st)
{
    const char *path = gs_journal_active_path(st->db, st->graph_id);
    GsRedoMark  m;
    GsRedoCheck chk;
    int         r = gs_redo_mark_read(st->db, st->graph_id, &m);
    bool        same_boot, lost, flushed;

    /* No file, though redo had flushed entries to one: what redo makes from
     * here on would pass for the whole journal. */
    if (r > 0 && m.lsn != 0 && gs_journal_active_seq(st->db, st->graph_id, NULL) == 0 &&
        (m.dirty ? m.lsn <= (uint64)gs_redo_start : !gs_redo_may_be_short(m.lsn)) &&
        !gs_journal_is_broken(st->db, st->graph_id))
    {
        ereport(WARNING, (errcode(ERRCODE_DATA_CORRUPTED),
                          errmsg("every CSR journal file of database %u graph %d is gone", st->db,
                                 st->graph_id)));
        gs_journal_mark_broken(st->db, st->graph_id,
                               "every journal file is gone, after changes had been saved");
    }
    if (r == 0 || (r > 0 && !m.dirty))
    {
        st->sealed_lsn = r > 0 ? m.lsn : 0;
        st->last_lsn = gs_journal_seal_tail(path, st, NULL);
        return;
    }
    memset(&chk, 0, sizeof(chk));
    chk.db = st->db;
    chk.graph_id = st->graph_id;
    chk.from_lsn = r > 0 ? m.lsn : 0;   /* an unreadable mark checks everything */
    st->last_lsn = gs_journal_seal_tail(path, st, &chk);
    flushed = gs_redo_check_close(&chk);
    same_boot = r > 0 && m.boot_id[0] != '\0' && strcmp(m.boot_id, gs_boot_id()) == 0;
    if (chk.cut)
        gs_redo_cuts++;
    lost = chk.cut
               ? chk.cut_lsn <= (uint64)gs_redo_start
               : ((!same_boot || st->last_lsn < chk.from_lsn) && !st->gap &&
                  chk.from_lsn <= (uint64)gs_redo_start && st->last_lsn < (uint64)gs_redo_start);
    elog(LOG, "CSR journal for database %u graph %d: redo had written since its "
              "last flush (from %X/%X, %s boot; recovery starts at %X/%X); "
              "%lld entries' bytes checked%s",
         st->db, st->graph_id, LSN_FORMAT_ARGS((XLogRecPtr) chk.from_lsn),
         same_boot ? "the same" : "another", LSN_FORMAT_ARGS(gs_redo_start),
         (long long) chk.checked,
         chk.cut ? (lost ? ", a cut the WAL cannot refill"
                         : ", the cut is refilled from WAL")
                 : (lost ? ", entries past the file's end may be lost"
                         : ", every one held"));
    if (!flushed)
    {
        ereport(WARNING, (errcode_for_file_access(),
                          errmsg("could not flush the CSR blob logs of database %u graph %d: %m",
                                 st->db, st->graph_id),
                          errdetail("The bytes the journal names may not be on disk; the "
                                    "journal is marked broken, and the graph is not read "
                                    "from it.")));
        gs_journal_mark_broken(st->db, st->graph_id, "redo could not flush the checked bytes");
        st->fd = -2;
    }
    else if (lost)
    {
        ereport(WARNING, (errmsg("CSR journal for database %u graph %d lost entries the "
                                 "WAL cannot refill",
                                 st->db, st->graph_id),
                          errdetail("Redo had written them without a flush, and recovery "
                                    "starts at %X/%X, past where they began; the journal "
                                    "is marked broken, and the graph is not read from it.",
                                    LSN_FORMAT_ARGS(gs_redo_start))));
        gs_journal_mark_broken(st->db, st->graph_id, "redo lost entries the WAL cannot refill");
        st->fd = -2;
    }
    (void) gs_redo_mark_write(st, false, st->last_lsn);
}

static GsRedoState *
gs_redo_state(Oid db, int graph_id)
{
    GsRedoState *st;
    int i;

    for (i = 0; i < gs_redo_n; i++)
        if (gs_redo[i].db == db && gs_redo[i].graph_id == graph_id)
            return &gs_redo[i];
    if (gs_redo_n == gs_redo_cap)
    {
        gs_redo_cap = gs_redo_cap ? gs_redo_cap * 2 : 8;
        gs_redo = gs_redo
            ? repalloc_huge(gs_redo, gs_redo_cap * sizeof(GsRedoState))
            : MemoryContextAllocExtended(TopMemoryContext, gs_redo_cap * sizeof(GsRedoState), MCXT_ALLOC_HUGE);
    }
    st = &gs_redo[gs_redo_n];
    memset(st, 0, sizeof(*st));
    st->db = db;
    st->graph_id = graph_id;
    st->fd = -1;
    st->mark_fd = -1;
    gs_redo_n++;
    /* No journal at all: the seal reports 0 and appends start a fresh seq 1. */
    gs_redo_seal(st);
    return st;
}

/* ---- the flush ---- */

/* Every blob log the state wrote, then its journal, then the side file
 * "clean".  A failed flush marks the journal broken: the bytes may be gone
 * from the page cache as well (Linux drops pages whose writeback failed). */
static void
gs_redo_flush_state(GsRedoState *st)
{
    bool ok = true;
    int  i;

    if (!st->dirty)
        return;
    if (st->flush_failed)
        ok = false;             /* the idle timer's fsync failed: the pages may be gone */
    for (i = 0; i < st->nblob; i++)
    {
        if (pg_fsync(st->blob_fd[i]) != 0)
            ok = false;
        close(st->blob_fd[i]);
    }
    st->nblob = 0;
    if (st->created)
    {
        gs_journal_fsync_dir();
        st->created = false;
    }
    if (ok && st->fd >= 0 && pg_fsync(st->fd) != 0)
        ok = false;
    if (!ok)
    {
        ereport(WARNING, (errcode_for_file_access(), errmsg("CSR journal redo flush failed: %m"),
                          errdetail("The store's journal for database %u graph %d is "
                                    "incomplete from here; it is marked broken and the "
                                    "graph is not read from it.",
                                    st->db, st->graph_id)));
        if (st->fd >= 0)
            close(st->fd);
        gs_journal_mark_broken(st->db, st->graph_id, "redo could not flush");
        st->fd = -2;
        st->dirty = false;
        return;
    }
    if (st->strict || gs_redo_mark_write(st, false, st->last_lsn))
        st->dirty = false;
    /* else the side file stays "dirty": the next startup checks the window */
}

static void
gs_redo_flush_all(bool at_exit)
{
    bool any = false;
    int  i;

    for (i = 0; i < gs_redo_n; i++)
        if (gs_redo[i].dirty)
        {
            gs_redo_flush_state(&gs_redo[i]);
            any = true;
        }
    if (any)
        gs_redo_flushes++;
    gs_redo_unflushed = 0;
    gs_redo_dirty_since = 0;
    if (!at_exit)
        gs_redo_seen_redo = GetRedoRecPtr();
}

/* After each entry: the cadence, and the redo pointer.  The interval runs
 * from the first write since the last flush (the idle timer covers the
 * same bound when no record follows). */
static void
gs_redo_maybe_flush(void)
{
    if (gs_redo_unflushed >= plexaridb_csr_redo_flush_records ||
        GetRedoRecPtr() != gs_redo_seen_redo ||
        (gs_redo_dirty_since != 0 &&
         TimestampDifferenceExceeds(gs_redo_dirty_since, GetCurrentTimestamp(),
                                    plexaridb_csr_redo_flush_ms)))
        gs_redo_flush_all(false);
}

/*
 * The idle timer's handler.  PostgreSQL's timeout framework calls it from
 * SIGALRM, so it uses only open, fsync, pwrite and close: no allocation, no
 * elog, no shared memory.  When redo's own code is running it only notes
 * that a flush is due, and that code arms the timer again on its way out.
 * A failed fsync leaves the side file "dirty" and is reported, with the
 * journal marked broken, from normal context (Linux may drop the pages
 * whose writeback failed, so a retry proves nothing).
 */
static void
gs_redo_timer_fired(void)
{
    int i;

    if (gs_redo_busy)
    {
        gs_redo_timer_due = 1;
        return;
    }
    for (i = 0; i < gs_redo_n; i++)
    {
        GsRedoState *st = &gs_redo[i];
        bool    ok = true;
        int     b;

        /* A state whose flush failed is left to normal context, which marks
         * it broken: a retried fsync that succeeds proves nothing. */
        if (!st->dirty || st->fd == -2 || st->flush_failed ||
            (!st->strict && st->mark_fd < 0))
            continue;
        for (b = 0; b < st->nblob; b++)
            if (pg_fsync(st->blob_fd[b]) != 0)
                ok = false;
        if (ok && st->created)
        {
            int dfd = open(gs_redo_dir, O_RDONLY);

            if (dfd < 0 || pg_fsync(dfd) != 0)
                ok = false;
            if (dfd >= 0)
                close(dfd);
            if (ok)
                st->created = false;
        }
        if (ok && st->fd >= 0 && pg_fsync(st->fd) != 0)
            ok = false;
        if (!ok)
        {
            st->flush_failed = 1;
            continue;
        }
        if (st->strict || gs_redo_mark_pwrite(st, false, st->last_lsn))
        {
            st->dirty = false;
            gs_redo_timer_flushes++;
        }
    }
    for (i = 0; i < gs_redo_n; i++)
        if (gs_redo[i].dirty)
            return;
    gs_redo_unflushed = 0;
    gs_redo_dirty_since = 0;
}

/* Around every entry into redo's state: the timer's handler stays out. */
static inline void
gs_redo_enter(void)
{
    gs_redo_busy = 1;
}

static void
gs_redo_leave(void)
{
    gs_redo_busy = 0;
    if (gs_redo_timer_due)
    {
        gs_redo_timer_due = 0;
        /* It fired inside: run it again now, outside. */
        if (gs_redo_timeout < MAX_TIMEOUTS)
            enable_timeout_after(gs_redo_timeout, 1);
    }
}

/* A standby's clean shutdown ends the startup process without the resource
 * managers' cleanup: flush what redo wrote on the way out. */
static void
gs_redo_at_exit(int code, Datum arg)
{
    (void) code;
    (void) arg;
    gs_redo_busy = 1;
    gs_redo_flush_all(true);
}

/*
 * Keeps what the durable points say, which redo is about to remove, and seals
 * at once each journal that no longer holds it all: should this recovery be cut
 * short, the next one finds the journal marked broken where nothing else would
 * tell it of the loss.
 */
static void
gs_redo_read_covers(void)
{
    const char *dirpath = graph_store_dir_public();
    ControlFileData *control;
    bool crc_ok = false;
    DIR *dir;
    struct dirent *ent;
    int i;

    control = get_controlfile(DataDir, &crc_ok);
    gs_redo_from_backup = !XLogRecPtrIsInvalid(control->backupStartPoint);
    pfree(control);
    gs_redo_ncovers = 0;
    dir = AllocateDir(dirpath);
    if (dir == NULL)
        return;
    while ((ent = ReadDir(dir, dirpath)) != NULL)
    {
        unsigned int db;
        int graph_id, len = 0;
        GsRedoCover c;
        bool kept;
        struct stat st;

        if (sscanf(ent->d_name, "plexaridb_graph_store_%u_%d.delta.durable%n", &db, &graph_id,
                   &len) != 2 ||
            len == 0)
            continue;
        /* A point that an interrupted recovery had not settled, unless a
         * recovery that ended since wrote a newer one. */
        kept = strcmp(ent->d_name + len, ".redo") == 0;
        if (!kept && ent->d_name[len] != '\0')
            continue;
        if (kept && stat(gs_journal_durable_path((Oid)db, graph_id), &st) == 0)
        {
            (void)unlink(gs_redo_cover_path((Oid)db, graph_id));
            continue;
        }
        memset(&c, 0, sizeof(c));
        c.db = (Oid)db;
        c.graph_id = graph_id;
        if (gs_journal_durable_read_file(kept ? gs_redo_cover_path(c.db, c.graph_id)
                                              : gs_journal_durable_path(c.db, c.graph_id),
                                         &c.pos, &c.lsn) != 1)
            continue;
        if (gs_redo_ncovers == gs_redo_covers_cap)
        {
            gs_redo_covers_cap = gs_redo_covers_cap ? gs_redo_covers_cap * 2 : 8;
            gs_redo_covers =
                gs_redo_covers
                    ? repalloc_huge(gs_redo_covers, gs_redo_covers_cap * sizeof(GsRedoCover))
                    : MemoryContextAllocExtended(TopMemoryContext,
                                                 gs_redo_covers_cap * sizeof(GsRedoCover),
                                                 MCXT_ALLOC_HUGE);
        }
        c.saved = c.pos;
        gs_redo_covers[gs_redo_ncovers++] = c;
    }
    FreeDir(dir);
    for (i = 0; i < gs_redo_ncovers; i++)
    {
        GsRedoCover *c = &gs_redo_covers[i];
        int fd;
        GsJournalHeader hdr;
        GsJournalEntry e;
        bool readable, whole;

        if (c->pos.offset == 0 || gs_redo_cover_outdated(c))
        {
            gs_redo_cover_done(c, false);
            continue;
        }
        fd = open(gs_journal_segment_path(c->db, c->graph_id, c->pos.seq), O_RDONLY);
        if (fd < 0 && errno != ENOENT)
            continue; /* reported by the reads that need the file */
        readable = fd >= 0 && gs_journal_read_header(fd, &hdr);
        whole =
            readable && gs_journal_read_entry(fd, gs_journal_hdr_size(&hdr), c->pos.offset - 1, &e);
        if (fd >= 0 && !readable && gs_journal_header_newer(fd))
            whole = true;
        if (fd >= 0)
            close(fd);
        if (whole)
        {
            GsRedoState st;
            GsRedoMark m;
            int r = gs_redo_mark_read(c->db, c->graph_id, &m);

            (void)unlink(gs_redo_cover_path(c->db, c->graph_id));
            /* The point is about to go, and redo writes its own record of what
             * is on disk only once it writes to this journal, which for a quiet
             * database can be never.  The point's LSN takes its place. */
            memset(&st, 0, sizeof(st));
            st.db = c->db;
            st.graph_id = c->graph_id;
            st.mark_fd = -1;
            if (readable && (r == 0 || (r > 0 && !m.dirty && m.lsn < e.lsn)) &&
                !gs_redo_mark_write(&st, false, e.lsn))
                ereport(WARNING,
                        (errcode_for_file_access(), errmsg("could not write \"%s\": %m",
                                                           gs_redo_mark_path(c->db, c->graph_id))));
            if (st.mark_fd >= 0)
                close(st.mark_fd);
            continue;
        }
        if (gs_redo_may_be_short(c->lsn))
            c->late = c->lsn != 0;
        else if (!readable)
        {
            /* The file is gone, or its header is.  Redo makes a file again
             * only where it replays the roll that made it, so the journal is
             * marked broken until it has. */
            c->late = true;
            c->marked = !gs_journal_is_broken(c->db, c->graph_id);
            if (c->marked)
            {
                char why[MAXPGPATH + 64];

                snprintf(
                    why, sizeof(why), "\"%s\" %s",
                    gs_journal_shown_path(gs_journal_segment_path(c->db, c->graph_id, c->pos.seq)),
                    fd < 0 ? "is gone" : "has a header that does not read");
                gs_journal_mark_broken(c->db, c->graph_id, why);
            }
        }
        /* Kept until it is settled, should this recovery be cut short. */
        if (c->late)
        {
            char from[MAXPGPATH];

            strlcpy(from, gs_journal_durable_path(c->db, c->graph_id), sizeof(from));
            if (access(from, F_OK) == 0)
                (void)durable_rename(from, gs_redo_cover_path(c->db, c->graph_id), PANIC);
        }
        gs_redo_enter();
        (void)gs_redo_state(c->db, c->graph_id);
        gs_redo_leave();
    }
}

void
gs_journal_startup(void)
{
    DIR    *dir;
    struct dirent *ent;
    const char *dirpath = graph_store_dir_public();

    gs_redo_n = 0;
    gs_redo_unflushed = 0;
    gs_redo_flushes = gs_redo_cuts = gs_redo_timer_flushes = 0;
    strlcpy(gs_redo_dir, dirpath, sizeof(gs_redo_dir));
    (void) gs_boot_id();        /* read now: the timer's handler only copies it */
    if (MyBackendType == B_STARTUP && gs_redo_timeout == MAX_TIMEOUTS)
        gs_redo_timeout = RegisterTimeout(USER_TIMEOUT, gs_redo_timer_fired);
    else if (gs_redo_timeout < MAX_TIMEOUTS)
        disable_timeout(gs_redo_timeout, false);
    gs_redo_start = GetRedoRecPtr();
    gs_redo_seen_redo = gs_redo_start;
    gs_redo_dirty_since = 0;
    if (!gs_redo_exit_hooked)
    {
        before_shmem_exit(gs_redo_at_exit, (Datum) 0);
        gs_redo_exit_hooked = true;
    }

    /* Redo writes with its own regime (its side file, its flushes, the
     * window check), as on a standby: the durable points go first, before
     * anything is appended.  The postmaster cut every journal back to its
     * point already; a later start must not cut back past what redo wrote
     * and a restartpoint then passed.  The end of recovery writes them again
     * (gs_journal_durable_after_recovery). */
    gs_redo_read_covers();
    dir = AllocateDir(dirpath);
    if (dir == NULL)
        return;
    {
        int     unlinked = 0;

        while ((ent = ReadDir(dir, dirpath)) != NULL)
        {
            unsigned int db;
            int     graph_id, len = 0;
            char    full[MAXPGPATH];

            if (sscanf(ent->d_name, "plexaridb_graph_store_%u_%d.delta.durable%n",
                       &db, &graph_id, &len) != 2 || ent->d_name[len] != '\0' || len == 0)
                continue;
            snprintf(full, sizeof(full), "%s/%s", dirpath, ent->d_name);
            if (unlink(full) != 0 && errno != ENOENT)
                ereport(PANIC,
                        (errcode_for_file_access(),
                         errmsg("could not remove the CSR durable point \"%s\": %m", full)));
            unlinked++;
        }
        FreeDir(dir);
        if (unlinked > 0)
            gs_journal_fsync_dir();
    }

    /* A journal redo left unflushed is checked now, whether or not this
     * recovery replays anything of its own; every other one is sealed
     * lazily, on its first record. */
    dir = AllocateDir(dirpath);
    if (dir == NULL)
        return;
    gs_redo_enter();
    while ((ent = ReadDir(dir, dirpath)) != NULL)
    {
        unsigned int db;
        int     graph_id, len = 0;
        GsRedoMark m;
        int     r;

        if (sscanf(ent->d_name, "plexaridb_graph_store_%u_%d.delta.flushed%n",
                   &db, &graph_id, &len) != 2 || ent->d_name[len] != '\0' || len == 0)
            continue;
        r = gs_redo_mark_read((Oid) db, graph_id, &m);
        if (r < 0 || (r > 0 && m.dirty))
            (void) gs_redo_state((Oid) db, graph_id);
    }
    FreeDir(dir);
    gs_redo_leave();
}

/*
 * gs_journal_redo_wants -- whether redo will append the entry of the record
 * ending at lsn: false when the journal already holds it (the rule
 * gs_journal_redo_append applies) or was marked broken earlier in this
 * recovery.  Redo asks before rewriting a property record's blob bytes.  A
 * held entry's bytes are on disk if its transaction committed: the primary
 * flushes the bytes and the entry before the commit record, and an entry
 * redo wrote was either flushed with its bytes or checked at this startup
 * (the side file's window).  An entry of a transaction that did not commit
 * may have outrun its bytes; no reader reaches them, as clog drops it.
 */
bool
gs_journal_redo_wants(Oid db, int graph_id, uint64 lsn)
{
    GsRedoState *st;
    bool    wants;

    gs_redo_enter();
    st = gs_redo_state(db, graph_id);
    wants = st->fd != -2 && (lsn == 0 || lsn > st->last_lsn || (st->gap && lsn > st->gap_lo));
    gs_redo_leave();
    return wants;
}

static void
gs_journal_redo_append_body(Oid db, int graph_id, const GsJournalEntry *e)
{
    GsRedoState *st = gs_redo_state(db, graph_id);
    GsJournalEntry w = *e;
    uint32 seq;

    if (gs_redo_gap_take(st, e))
        return;
    if (e->lsn != 0 && e->lsn <= st->last_lsn)
        return;                      /* already journaled before the crash */

    if (st->fd == -2)
        return;                      /* marked broken earlier in this recovery */
    gs_redo_note_write(st, e->lsn);

    if (st->fd < 0)
    {
        bool    created;

        st->fd = gs_journal_open_append(db, graph_id, &seq, &created);
        if (created)
            st->created = true;
        if (st->fd < 0)
        {
            ereport(WARNING, (errcode_for_file_access(),
                              errmsg("could not open CSR journal \"%s\" for redo: %m",
                                     gs_journal_active_path(db, graph_id)),
                              errdetail("The store's journal for this database and graph "
                                        "is incomplete from here; it is marked broken and "
                                        "the graph is not read from it.")));
            gs_journal_mark_broken(db, graph_id, "redo could not open the journal");
            st->fd = -2;
            return;
        }
    }
    w.crc = gs_journal_entry_crc(&w);
    if (write(st->fd, &w, sizeof(w)) != (ssize_t) sizeof(w))
    {
        ereport(WARNING, (errcode_for_file_access(), errmsg("CSR journal redo append failed: %m"),
                          errdetail("The store's journal for database %u graph %d is "
                                    "incomplete from here; it is marked broken and the "
                                    "graph is not read from it.",
                                    db, graph_id)));
        close(st->fd);
        gs_journal_mark_broken(db, graph_id, "redo could not append");
        st->fd = -2;
        return;
    }
    st->last_lsn = e->lsn;
    gs_redo_unflushed++;
    gs_redo_maybe_flush();
}

void
gs_journal_redo_append(Oid db, int graph_id, const GsJournalEntry *e)
{
    gs_redo_enter();
    gs_journal_redo_append_body(db, graph_id, e);
    gs_redo_covers_passed(db, graph_id, e->lsn);
    gs_redo_leave();
}

/*
 * Redo of a roll record: the journal's next segment is seq, from here on.
 *
 * The primary wrote the record between the last entry of the segment
 * before and the first entry of seq, so redo, which appends entries in
 * record order, has the closing segment as full as the primary's when it
 * gets here, and the entries that follow land in seq at the primary's
 * indexes.  Redo makes a segment for no other reason: its size plays no
 * part, so plexaridb.csr_journal_segment_mb need not agree between a
 * primary and what replays its WAL.
 *
 * The files redo meets are the ones the server had when it stopped, not
 * the ones it had at the record, so the record is safe to replay at any
 * point: a journal that already has seq or a later
 * segment keeps what it has (a crash recovery passing a roll it made
 * before), and a database with no journal has none to continue (the
 * store was dropped since).  What redo wrote to the closing segment is
 * flushed first: its entries name bytes in the blob logs.  Nothing is
 * pruned here; the base's position belongs to the backends.
 *
 * A record more than one past the newest segment means rolls this
 * journal never saw.  The segment is still made under the record's
 * number, so that later positions agree with the primary's, and the gap
 * stays: a scan from a position below it reports a missing segment, and
 * that store is rebuilt and never served from the entries it has.
 *
 * A TRUNCATE's roll (truncate) also empties the store, as the TRUNCATE did
 * on the primary once its roll was made: nothing else in the WAL says the
 * store was emptied, and a standby, or a restored backup holding a base
 * from before the TRUNCATE, would go on serving every row of it.  The
 * store is emptied when redo makes seq, and also when it finds seq already
 * there: a primary that stopped between its roll and the removal of its
 * base, or a backup that copied the base before the TRUNCATE and the
 * journal after.
 *
 * The record does not name its store, and a recovery passes the records of
 * a store the database had before, dropped and created again since.  Such
 * a record is told by the identity the journal's files carry, the files
 * being the ones the end of the WAL left: a store's first identity record
 * precedes every record of that store, so a segment made under an identity
 * record at or after this record is a later store's, and the record does
 * nothing to its journal.  The identity redo itself holds for the database
 * does not tell: it is the one in force at this point of the WAL, the
 * earlier store's.  A store is emptied only where the segment's identity
 * is known, older than the record, and the one redo holds if it holds one.
 */
typedef enum GsRollOwner
{
    GS_ROLL_OURS,    /* the segment's identity is known and precedes the record */
    GS_ROLL_UNKNOWN, /* the segment names no identity, or does not read */
    GS_ROLL_LATER    /* the segment is a later store's */
} GsRollOwner;

static GsRollOwner
gs_journal_redo_roll_owner(Oid db, int graph_id, uint32 seq, uint64 lsn, uint8 *id)
{
    GsRedoIdentity *r = gs_redo_identity_find(db);
    bool has_id = false;
    uint64 made_under = 0;

    if (!gs_journal_file_identity(gs_journal_segment_path(db, graph_id, seq), &has_id, id,
                                  &made_under) ||
        !has_id || made_under == 0)
        return GS_ROLL_UNKNOWN;
    if (made_under >= lsn)
        return GS_ROLL_LATER;
    if (r != NULL && memcmp(r->id, id, GS_STORE_ID_LEN) != 0)
        return GS_ROLL_LATER;
    return GS_ROLL_OURS;
}

static void
gs_journal_redo_roll_body(Oid db, int graph_id, uint32 seq, uint64 lsn, bool truncate)
{
    GsRedoState *st = gs_redo_state(db, graph_id);
    uint32 active;
    GsJournalHeader h;
    uint8 id[GS_STORE_ID_LEN];
    GsRollOwner owner;
    int i;

    /* Only the store of all relationships is emptied by a TRUNCATE. */
    if (graph_id != PDB_STORE_ALL_EDGES_GID)
        truncate = false;
    if (st->fd == -2)
        return; /* marked broken earlier in this recovery */
    active = gs_journal_active_seq(db, graph_id, NULL);
    if (active == 0)
    {
        /* None to continue.  But where the files were lost, a TRUNCATE ends the
         * need for them: the store begins again at this segment, under the
         * identity its base names. */
        memset(&h, 0, sizeof(h));
        if (!truncate || !gs_journal_is_broken(db, graph_id) ||
            !graph_store_redo_base_identity(db, h.store_id, &h.identity_lsn) ||
            h.identity_lsn >= lsn)
            return;
        h.magic = GS_JOURNAL_MAGIC;
        h.version = GS_JOURNAL_VERSION;
        h.watermark = lsn;
        h.flags = GS_JOURNAL_BY_TRUNCATE;
        memcpy(id, h.store_id, GS_STORE_ID_LEN);
        gs_journal_cache_seq = 0;
        if (gs_journal_create_segment(db, graph_id, 0, seq, &h) < 0)
            return; /* still marked broken */
        gs_journal_note_gap();
        graph_store_redo_truncate(db, seq, id);
        /* Redo's record of what it flushed names an entry of a lost file. */
        (void)gs_redo_mark_write(st, false, 0);
        /* Nor is the point of the lost files waited for any more. */
        for (i = 0; i < gs_redo_ncovers; i++)
            if (gs_redo_covers[i].db == db && gs_redo_covers[i].graph_id == graph_id &&
                gs_redo_covers[i].saved.seq < seq)
                gs_redo_cover_done(&gs_redo_covers[i], false);
        (void)unlink(gs_redo_cover_path(db, graph_id));
        gs_journal_clear_broken(db, graph_id);
        return;
    }
    if (st->gap && !(truncate && seq > active) &&
        (lsn >= st->gap_hi || (seq > active && lsn > st->gap_lo)))
        gs_redo_gap_report(st);
    /* What the journal held before a TRUNCATE is not needed any more. */
    for (i = 0; truncate && i < gs_redo_ncovers; i++)
    {
        GsRedoCover *c = &gs_redo_covers[i];

        if (c->db != db || c->graph_id != graph_id || c->saved.seq >= seq)
            continue;
        if (c->late)
            gs_redo_cover_done(c, true);
        else
            (void)unlink(gs_redo_cover_path(db, graph_id)); /* lost for good */
    }
    if (seq <= active)
    {
        if (truncate && gs_journal_redo_roll_owner(db, graph_id, seq, lsn, id) == GS_ROLL_OURS)
        {
            int64 entries = 0;

            graph_store_redo_truncate(db, seq, id);
            /* A server that stopped between the roll and the end of the
             * TRUNCATE kept the marker.  While the roll's file is the newest
             * and has no entry, the marker speaks of the files before it. */
            if (!st->gap && gs_journal_active_seq(db, graph_id, &entries) == seq && entries == 0)
                gs_journal_clear_broken(db, graph_id);
        }
        return;
    }
    /* A roll follows the last entry of the segment it closes, so a record
     * at or below the newest segment's last LSN is not this journal's: it
     * was written by an earlier store of the database, dropped and made
     * again since, whose records this recovery passes on its way.  The
     * same comparison keeps that store's entries out
     * (gs_journal_redo_append); a new journal's first file takes the
     * WAL's insert position as its watermark, above all of them. */
    if (lsn <= st->last_lsn)
        return;
    /* Nor is a record the newest segment's identity shows to be an earlier
     * store's, which holds where the comparison above has nothing to go
     * by: a journal whose newest segment redo made, with no entry in it
     * yet. */
    owner = gs_journal_redo_roll_owner(db, graph_id, active, lsn, id);
    if (owner == GS_ROLL_LATER)
        return;
    gs_redo_flush_state(st);
    if (st->fd == -2)
        return; /* the flush failed: the journal is broken */
    if (st->fd >= 0)
    {
        close(st->fd);
        st->fd = -1;
    }
    if (seq != active + 1)
        ereport(WARNING,
                (errmsg("CSR journal of database %u graph %d rolls to segment %u from segment %u",
                        db, graph_id, seq, active),
                 errdetail("The segments between were never made here; a graph that needs "
                           "them is not read.")));
    memset(&h, 0, sizeof(h));
    h.magic = GS_JOURNAL_MAGIC;
    h.version = GS_JOURNAL_VERSION;
    (void)gs_journal_stamp(db, graph_id, active, h.store_id, &h.identity_lsn);
    if (truncate && owner == GS_ROLL_OURS)
    {
        h.watermark = lsn;
        h.flags = GS_JOURNAL_BY_TRUNCATE;
    }
    /* The newest segment is no longer the one this process last found, and
     * across a gap the next number's absence would not show it. */
    gs_journal_cache_seq = 0;
    if (gs_journal_create_segment(db, graph_id, active, seq, &h) < 0)
    {
        ereport(WARNING, (errcode_for_file_access(),
                          errmsg("could not roll CSR journal to \"%s\" in redo: %m",
                                 gs_journal_segment_path(db, graph_id, seq)),
                          errdetail("The store's journal for this database and graph "
                                    "is incomplete from here; it is marked broken and "
                                    "the graph is not read from it.")));
        gs_journal_mark_broken(db, graph_id, "redo could not roll the journal");
        st->fd = -2;
        return;
    }
    /* After the file exists: the backends that remember the segment before
     * the gap look at the directory again (gs_journal_active_seq). */
    if (seq != active + 1)
        gs_journal_note_gap();
    if (truncate && owner == GS_ROLL_OURS)
    {
        graph_store_redo_truncate(db, seq, id);
        /* The store begins again at this file: whatever the ones before it
         * lost is not needed any more. */
        if (st->gap_entries != NULL)
            pfree(st->gap_entries);
        st->gap_entries = NULL;
        st->gap = false;
        /* Redo's record of what it flushed can name an entry of a lost file. */
        (void)gs_redo_mark_write(st, false, st->last_lsn);
        if (gs_journal_is_broken(db, graph_id))
            gs_journal_clear_broken(db, graph_id);
    }
    else if (st->gap)
        gs_redo_gap_report(st);
}

void
gs_journal_redo_roll(Oid db, int graph_id, uint32 seq, uint64 lsn, bool truncate)
{
    gs_redo_enter();
    gs_journal_redo_roll_body(db, graph_id, seq, lsn, truncate);
    gs_redo_leave();
}

/*
 * Redo of the store identity's record, at lsn: db's store is the one of
 * this identity from here on.
 *
 * A file of db whose header names another identity and the LSN of an
 * earlier identity record belongs to an earlier database that had the same
 * OID (a standby never removes a dropped database's files, and a primary
 * can be left some by a crash), or to an earlier identity of this one.  It
 * is removed, after what redo holds of db is flushed and closed and
 * forgotten, so the next entry for db opens the files that remain and
 * reads its position from them, as at a start.  Redo sees the files as the
 * end of the WAL left them, not as they were at the record, so a file made
 * under a LATER record -- of a newer identity of the OID, which a recovery
 * starting before this record has yet to replay -- is kept, and so are a
 * file of this identity, a file with no identity (an older format, or a
 * header not yet written) and one whose header does not read: the record
 * is safe to replay at any point and any number of times.  A provisional
 * record, written under an identity row its transaction had not committed,
 * removes nothing: the transaction may roll back to the identity the files
 * have.  Then the delta slot db holds, if it holds one under another
 * identity, is given back (graph_store_redo_identity_slot).
 */
void
gs_journal_redo_identity(Oid db, const uint8 *id, bool legacy_ok, bool provisional,
                         XLogRecPtr lsn)
{
    int     i;
    int     b;
    int     removed;
    bool    ours = false;

    gs_redo_enter();
    for (i = 0; i < gs_redo_n; i++)
    {
        GsRedoState *st = &gs_redo[i];

        if (st->db != db)
            continue;
        gs_redo_flush_state(st);
        if (st->fd >= 0)
            close(st->fd);
        if (st->mark_fd >= 0)
            close(st->mark_fd);
        for (b = 0; b < st->nblob; b++)
            close(st->blob_fd[b]);
        /* A build writes this record too, for the store there is: a gap in
         * its journal keeps the entries already brought back. */
        if (st->gap)
        {
            if (st->fd >= 0)
                st->fd = -1;
            st->mark_fd = -1;
            st->nblob = 0;
            continue;
        }
        gs_redo[i] = gs_redo[gs_redo_n - 1];
        gs_redo_n--;
        i--;
    }
    gs_redo_identity_set(db, id, legacy_ok, (uint64) lsn);
    removed = provisional ? 0 : gs_store_files_reconcile(db, id, legacy_ok, true, lsn, &ours);
    for (i = 0; i < gs_redo_n; i++)
    {
        GsRedoState *st = &gs_redo[i];

        if (st->db != db || !st->gap ||
            access(gs_journal_segment_path(db, st->graph_id, st->gap_seq), F_OK) == 0)
            continue;
        if (st->gap_entries != NULL)
            pfree(st->gap_entries);
        gs_redo[i] = gs_redo[gs_redo_n - 1];
        gs_redo_n--;
        i--;
    }
    /* What an earlier store's journal held is not this one's. */
    for (i = 0; removed > 0 && i < gs_redo_ncovers; i++)
        if (gs_redo_covers[i].db == db && gs_redo_covers[i].lsn < (uint64)lsn)
        {
            gs_redo_cover_done(&gs_redo_covers[i], true);
            gs_redo_covers[i] = gs_redo_covers[gs_redo_ncovers - 1];
            gs_redo_ncovers--;
            i--;
        }
    gs_redo_leave();
    if (removed > 0)
    {
        gs_journal_fsync_dir();
        ereport(LOG,
                (errmsg("redo removed %d graph store file(s) of database %u that belong to "
                        "another store identity", removed, db),
                 errdetail("They were left by an earlier database with the same OID.")));
    }
    graph_store_redo_identity_slot(db, id);
}

/* The end of recovery: everything redo wrote flushed, the files closed. */
void
gs_journal_redo_flush(void)
{
    int i;

    gs_redo_enter();
    if (gs_redo_timeout < MAX_TIMEOUTS)
        disable_timeout(gs_redo_timeout, false);
    gs_redo_flush_all(false);
    for (i = 0; i < gs_redo_ncovers; i++)
        if (gs_redo_covers[i].late)
            gs_redo_cover_reached(&gs_redo_covers[i]);
    for (i = 0; i < gs_redo_n; i++)
    {
        gs_redo_gap_report(&gs_redo[i]);
        if (gs_redo[i].fd >= 0)
        {
            close(gs_redo[i].fd);
            gs_redo[i].fd = -1;
        }
        if (gs_redo[i].mark_fd >= 0)
        {
            close(gs_redo[i].mark_fd);
            gs_redo[i].mark_fd = -1;
        }
    }
    gs_redo_busy = 0;           /* recovery is over: nothing arms the timer again */
    gs_redo_timer_due = 0;
}

/* This recovery's flushes (and how many the idle timer made), and the
 * entries its startup check cut. */
void
gs_journal_redo_counters(uint64 *flushes, uint64 *timer_flushes, uint64 *cuts)
{
    *flushes = gs_redo_flushes;
    *timer_flushes = gs_redo_timer_flushes;
    *cuts = gs_redo_cuts;
}

/* ---- self-test: what an all-zero record is to its reader ---------------
 *
 * A block of the store's files damaged at rest reads as zeros.  Each kind
 * of record must refuse that shape, not take it for a valid one: a journal
 * entry (its checksum covers every byte), a durable record (its checksum,
 * and a sequence that is never 0), and a blob record (its checksum of no
 * bytes is zero and passes, so its length is refused).  It also reports
 * which kinds of an edge's property version a journal scan takes: the
 * three declared (GS_PROPS_UNKNOWN, _UPDATE, _INSERT) and no other.
 */
PG_FUNCTION_INFO_V1(pdb_graph_store_record_selftest);

Datum
pdb_graph_store_record_selftest(PG_FUNCTION_ARGS)
{
    GsJournalEntry e;
    GsDurableRec r;
    GsBlobHeader h;
    bool        entry_refused,
                durable_refused,
                blob_crc_passes,
                blob_refused;
    GsJournalEntry pv;
    StringInfoData kinds;
    int         kind;

    memset(&e, 0, sizeof(e));
    memset(&r, 0, sizeof(r));
    memset(&h, 0, sizeof(h));
    entry_refused = !gs_journal_entry_valid(&e);
    durable_refused = !gs_durable_valid(&r);
    blob_crc_passes = gs_blob_crc(NULL, h.len) == h.crc;
    blob_refused = !gs_blob_len_ok(h.len, MaxAllocSize) &&
        !gs_blob_len_ok(h.len, GS_BLOB_WINDOW - sizeof(GsBlobHeader));
    memset(&pv, 0, sizeof(pv));
    pv.op = DELTA_OP_PROPS;
    initStringInfo(&kinds);
    for (kind = -5; kind <= 1; kind++)
    {
        pv.edge_type = (int16) kind;
        if (gs_journal_entry_declared(&pv))
            appendStringInfo(&kinds, "%s%d", kinds.len > 0 ? " " : "", kind);
    }
    PG_RETURN_TEXT_P(cstring_to_text(psprintf(
        "zeroed journal entry: %s; zeroed durable record: %s; "
        "zeroed blob header: checksum %s, length %s; "
        "property version kinds taken (of -5 to 1): %s",
        entry_refused ? "refused" : "ACCEPTED",
        durable_refused ? "refused" : "ACCEPTED",
        blob_crc_passes ? "passes" : "fails",
        blob_refused ? "refused" : "ACCEPTED",
        kinds.data)));
}
