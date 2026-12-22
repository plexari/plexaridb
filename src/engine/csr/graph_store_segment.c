/* Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 *
 * graph_store_segment.c — the fold segment file: writer, reader, filter.
 *
 * A fold segment holds the committed delta's changes, grouped by node, in a
 * file beside the base.  A minor fold (graph_store.c) writes one from the
 * committed delta in time proportional to the delta, instead of rewriting
 * the whole base the way a build does.  With plexaridb.segmented_store on,
 * a read of a node's neighbors probes each open segment through
 * gs_segment_lookup beside the base.  The self-test at the end of this file
 * checks the on-disk contract without a store.
 *
 * A segment is written the way the base is: to a temporary file, fsynced,
 * then renamed with durable_rename (which fsyncs the directory).  The
 * reader opens none that is cut short or put together from two writes: it
 * checks every size against the header, and the header's id against the
 * trailer's (pdb_file_trailer.h), which a segment of the version before
 * the trailer does not have.  A segment that is not opened loses
 * nothing: the journal is kept from the base's own position on
 * (gs_retention_journal_pos), so it still holds what the segment was
 * written from, and replay starts after the last segment that is read.
 */
#include "postgres.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "storage/fd.h"
#include "lib/stringinfo.h"     /* transitively present on PG 16+, not 14/15 */
#include "utils/builtins.h"

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include "pdb_file_trailer.h"
#include "pdb_graph_segment.h"

#define GS_SEGMENT_MAGIC   0x50444253    /* 'PDBS' */
/* The file ends in a trailer and names its base's build id, entries carry
 * graph_id and in_default, and the fingerprint carries a journal position. */
#define GS_SEGMENT_VERSION 4
/* The version before, without the trailer and the base's build id, is still
 * opened: the engine that wrote it could prune the journal behind a segment,
 * whose file is then the only copy of its changes.  Nothing shows that such
 * a file was put together from two. */
#define GS_SEGMENT_VERSION_NO_TRAILER 3

typedef struct GsSegmentHeader
{
    uint32  magic;
    uint32  version;
    int64   entry_count;
    int64   node_count;
    uint32  bloom_bits_log2;
    uint32 build_id; /* this write's id; the trailer holds it too */
    GsSegFingerprint fp;
} GsSegmentHeader;

/* ---- Bloom filter over the segment's nodes: about 10 bits a key, 2 probes
 * Every segment has one: a segment covers a small fraction of the nodes, so
 * nearly every probe misses, and without the filter each lookup would pay a
 * cache-missing binary search in every segment. */

static inline uint64
gs_bhash1(int64 x)
{
    uint64 h = (uint64) x * UINT64CONST(0x9E3779B97F4A7C15);
    return h ^ (h >> 29);
}

static inline uint64
gs_bhash2(int64 x)
{
    uint64 h = (uint64) x * UINT64CONST(0xC2B2AE3D27D4EB4F);
    return h ^ (h >> 31);
}

static uint32
gs_bloom_bits_log2(int64 node_count)
{
    uint64 want = (uint64) node_count * 10;
    uint32 lg = 10;                 /* floor: 1024 bits */

    while ((UINT64CONST(1) << lg) < want && lg < 40)
        lg++;
    return lg;
}

/* ---- writer ---- */

static int
gs_seg_input_cmp(const void *a, const void *b)
{
    const GsSegInput *x = (const GsSegInput *) a;
    const GsSegInput *y = (const GsSegInput *) b;

    if (x->node != y->node)
        return (x->node > y->node) ? 1 : -1;
    /* Stable by construction: the caller appends a strictly increasing
     * journal position into e.pad before sorting; ops must apply in
     * journal order within an owner (DEL then re-ADD). */
    return (x->e.pad > y->e.pad) ? 1 : (x->e.pad < y->e.pad) ? -1 : 0;
}

void
gs_segment_write(const char *path, GsSegInput *in, int64 n,
                 const GsSegFingerprint *fp)
{
    GsSegmentHeader hdr;
    char        tmp_path[MAXPGPATH];
    int         fd;
    int64       i,
                nn = 0;
    int64      *nodes,
               *offs;
    GsSegEntry *entries;
    uint64     *bloom;
    uint64      bloom_bytes;
    uint32      lg;
    PdbFileTrailer trailer;

    for (i = 0; i < n; i++)
        in[i].e.pad = (int32) i;    /* journal position = stable sort key */
    qsort(in, n, sizeof(GsSegInput), gs_seg_input_cmp);

    nodes = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);
    offs = palloc_extended((n + 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    entries = palloc_extended(n * sizeof(GsSegEntry), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
    {
        if (nn == 0 || in[i].node != nodes[nn - 1])
        {
            nodes[nn] = in[i].node;
            offs[nn] = i;
            nn++;
        }
        entries[i] = in[i].e;
        entries[i].pad = 0;         /* scratch key does not hit disk */
    }
    offs[nn] = n;

    lg = gs_bloom_bits_log2(nn);
    bloom_bytes = (UINT64CONST(1) << lg) / 8;
    bloom = palloc0(bloom_bytes);
    for (i = 0; i < nn; i++)
    {
        uint64 mask = (UINT64CONST(1) << lg) - 1;
        uint64 a = gs_bhash1(nodes[i]) & mask;
        uint64 b = gs_bhash2(nodes[i]) & mask;

        bloom[a >> 6] |= UINT64CONST(1) << (a & 63);
        bloom[b >> 6] |= UINT64CONST(1) << (b & 63);
    }

    memset(&hdr, 0, sizeof(hdr));
    hdr.magic = GS_SEGMENT_MAGIC;
    hdr.version = GS_SEGMENT_VERSION;
    hdr.entry_count = n;
    hdr.node_count = nn;
    hdr.bloom_bits_log2 = lg;
    hdr.fp = *fp;
    if (!pdb_file_build_id_draw(&hdr.build_id))
        ereport(ERROR, (errcode(ERRCODE_INTERNAL_ERROR),
                        errmsg("could not draw an id for segment file \"%s\"", path)));
    trailer = pdb_file_trailer(hdr.build_id);

    snprintf(tmp_path, sizeof(tmp_path), "%s.tmp", path);
    fd = open(tmp_path, O_CREAT | O_TRUNC | O_WRONLY, 0600);
    if (fd < 0)
        ereport(ERROR,
                (errcode_for_file_access(),
                 errmsg("could not create segment file \"%s\": %m", tmp_path)));

    {
        struct iovec_like
        {
            const void *p;
            size_t len;
        } parts[6] = {
            {&hdr, sizeof(hdr)},
            {nodes, nn * sizeof(int64)},
            {offs, (nn + 1) * sizeof(int64)},
            {entries, n * sizeof(GsSegEntry)},
            {bloom, bloom_bytes},
            {&trailer, sizeof(trailer)},
        };
        int p;

        for (p = 0; p < 6; p++)
        {
            const char *buf = parts[p].p;
            size_t left = parts[p].len;

            while (left > 0)
            {
                ssize_t w = write(fd, buf, left);

                if (w < 0)
                {
                    int save = errno;

                    close(fd);
                    unlink(tmp_path);
                    errno = save;
                    ereport(ERROR,
                            (errcode_for_file_access(),
                             errmsg("could not write segment file \"%s\": %m",
                                    tmp_path)));
                }
                buf += w;
                left -= (size_t) w;
            }
        }
    }

    if (pg_fsync(fd) != 0)
    {
        int save = errno;

        close(fd);
        unlink(tmp_path);
        errno = save;
        ereport(ERROR,
                (errcode_for_file_access(),
                 errmsg("could not fsync segment file \"%s\": %m", tmp_path)));
    }
    close(fd);
    durable_rename(tmp_path, path, ERROR);

    pfree(nodes);
    pfree(offs);
    pfree(entries);
    pfree(bloom);
}

/* ---- reader ---- */

bool
gs_segment_open(const char *path, GsSegment *seg)
{
    int         fd;
    struct stat st;
    const GsSegmentHeader *hdr;
    size_t      expect;
    const char *base;
    const char *why;

    memset(seg, 0, sizeof(*seg));
    fd = open(path, O_RDONLY);
    if (fd < 0)
        return false;
    if (fstat(fd, &st) != 0 || (size_t) st.st_size < sizeof(GsSegmentHeader))
    {
        elog(LOG, "PlexariDB: fold segment \"%s\" is not read: it is shorter than its header",
             path);
        close(fd);
        return false;
    }
    seg->map_size = (size_t) st.st_size;
    seg->map = mmap(NULL, seg->map_size, PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (seg->map == MAP_FAILED)
    {
        seg->map = NULL;
        return false;
    }

    hdr = (const GsSegmentHeader *) seg->map;
    why = "it is not a segment of a version this engine reads";
    if (hdr->magic != GS_SEGMENT_MAGIC ||
        (hdr->version != GS_SEGMENT_VERSION && hdr->version != GS_SEGMENT_VERSION_NO_TRAILER))
        goto bad;
    seg->names_base = hdr->version == GS_SEGMENT_VERSION;
    why = !seg->names_base ? NULL
                           : pdb_mapped_trailer_invalid(seg->map, seg->map_size,
                                                        sizeof(GsSegmentHeader), hdr->build_id);
    if (why != NULL)
        goto bad;

    /* counts the file can hold, so that no size below overflows */
    why = "its sizes do not match its header";
    if (hdr->node_count < 0 || hdr->entry_count < hdr->node_count ||
        (uint64)hdr->entry_count > seg->map_size / sizeof(GsSegEntry) ||
        hdr->bloom_bits_log2 < 10 || hdr->bloom_bits_log2 > 40)
        goto bad;

    expect = sizeof(GsSegmentHeader) + (size_t)hdr->node_count * sizeof(int64) +
             ((size_t)hdr->node_count + 1) * sizeof(int64) +
             (size_t)hdr->entry_count * sizeof(GsSegEntry) +
             ((size_t)1 << hdr->bloom_bits_log2) / 8 +
             (seg->names_base ? sizeof(PdbFileTrailer) : 0);
    if (expect != seg->map_size)
        goto bad;

    base = (const char *) seg->map + sizeof(GsSegmentHeader);
    seg->entry_count = hdr->entry_count;
    seg->node_count = hdr->node_count;
    seg->nodes = (const int64 *) base;
    seg->offs = (const int64 *) (base + hdr->node_count * sizeof(int64));
    seg->entries = (const GsSegEntry *)
        (base + (2 * hdr->node_count + 1) * sizeof(int64));
    seg->bloom = (const uint64 *)
        ((const char *) seg->entries + hdr->entry_count * sizeof(GsSegEntry));
    seg->bloom_mask = (UINT64CONST(1) << hdr->bloom_bits_log2) - 1;
    seg->fp = hdr->fp;

    /* Every consumer walks offs[] (a lookup, and the row view's index
     * over the whole segment), so it is validated once here, and a bad
     * array refuses the open. */
    {
        int64 ni;

        why = "its offsets are out of order";
        if (seg->offs[0] != 0 || seg->offs[hdr->node_count] != hdr->entry_count)
            goto bad;
        for (ni = 0; ni < hdr->node_count; ni++)
            if (seg->offs[ni] > seg->offs[ni + 1])
                goto bad;
    }
    return true;

bad:
    elog(LOG, "PlexariDB: fold segment \"%s\" is not read: %s", path, why);
    munmap(seg->map, seg->map_size);
    memset(seg, 0, sizeof(*seg));
    return false;
}

void
gs_segment_close(GsSegment *seg)
{
    if (seg->map != NULL)
        munmap(seg->map, seg->map_size);
    memset(seg, 0, sizeof(*seg));
}

bool
gs_segment_lookup(const GsSegment *seg, int64 node,
                  int64 *start, int64 *end)
{
    uint64      a = gs_bhash1(node) & seg->bloom_mask;
    uint64      b;
    int64       lo,
                hi;

    if (!((seg->bloom[a >> 6] >> (a & 63)) & 1))
        return false;
    b = gs_bhash2(node) & seg->bloom_mask;
    if (!((seg->bloom[b >> 6] >> (b & 63)) & 1))
        return false;

    lo = 0;
    hi = seg->node_count - 1;
    while (lo <= hi)
    {
        int64 mid = (lo + hi) >> 1;

        if (seg->nodes[mid] < node)
            lo = mid + 1;
        else if (seg->nodes[mid] > node)
            hi = mid - 1;
        else
        {
            *start = seg->offs[mid];
            *end = seg->offs[mid + 1];
            return true;
        }
    }
    return false;
}

/* ---- self-test: the format's proving function -------------------------
 *
 * Deterministic synthetic entries -> write -> reopen -> verify:
 *   - every owner's run matches the input group, in journal order
 *   - the filter has zero false negatives (a false negative is data loss)
 *   - false-positive rate reported (informational; ~1% expected at
 *     10 bits/key)
 *   - fingerprint round-trips
 * The file is written next to the store (same durability path) and
 * removed on completion or error.
 */

extern const char *graph_store_dir_public(void);

PG_FUNCTION_INFO_V1(pdb_graph_store_segment_selftest);

Datum
pdb_graph_store_segment_selftest(PG_FUNCTION_ARGS)
{
    int32       n = PG_GETARG_INT32(0);
    char        path[MAXPGPATH];
    GsSegInput *in,
               *chk;
    GsSegment   seg;
    uint64      rng = UINT64CONST(0x243F6A8885A308D3);
    int64       i,
                fp_hits = 0,
                probes = 0;
    StringInfoData out;

    if (n < 8 || n > 10000000)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("segment selftest size must be in [8, 10000000]")));

    snprintf(path, sizeof(path), "%s/segment_selftest_%d.seg",
             graph_store_dir_public(), MyProcPid);

    /* Owners drawn from a small id space so multi-entry runs occur; ~10%
     * DELs; every edge expands to its two directed rows like a real fold. */
    in = palloc_extended(sizeof(GsSegInput) * n * 2, MCXT_ALLOC_HUGE);
    chk = palloc_extended(sizeof(GsSegInput) * n * 2, MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
    {
        int64 from,
              to,
              eid;
        int16 ty;
        int8  op;

        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        from = (int64) (rng % (uint64) (n / 4 + 1)) + 1000;
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        to = (int64) (rng % (uint64) (n / 4 + 1)) + 1000;
        eid = 900000 + i;
        ty = (int16) (i % 13);
        op = (int8) ((rng % 10) == 0 ? 2 : 1);

        in[i * 2].node = from;
        in[i * 2].e.neighbor = to;
        in[i * 2].e.edge_id = eid;
        in[i * 2].e.edge_type = ty;
        in[i * 2].e.dir = 0;
        in[i * 2].e.op = op;
        in[i * 2].e.pad = 0;
        in[i * 2 + 1].node = to;
        in[i * 2 + 1].e.neighbor = from;
        in[i * 2 + 1].e.edge_id = eid;
        in[i * 2 + 1].e.edge_type = ty;
        in[i * 2 + 1].e.dir = 1;
        in[i * 2 + 1].e.op = op;
        in[i * 2 + 1].e.pad = 0;
    }
    memcpy(chk, in, sizeof(GsSegInput) * n * 2);

    {
        GsSegFingerprint f = {42, 77, 4242, 424242};

        gs_segment_write(path, in, (int64) n * 2, &f);
    }

    if (!gs_segment_open(path, &seg))
    {
        unlink(path);
        ereport(ERROR,
                (errcode(ERRCODE_DATA_CORRUPTED),
                 errmsg("segment selftest: written segment failed to open")));
    }

    PG_TRY();
    {
        if (seg.entry_count != (int64) n * 2)
            elog(ERROR, "segment selftest: entry_count %lld != %lld",
                 (long long) seg.entry_count, (long long) n * 2);
        if (seg.fp.base_node_count != 42 || seg.fp.base_build_id != 77 ||
            seg.fp.base_total_neighbors != 4242 || seg.fp.base_sum_degree_squared != 424242)
            elog(ERROR, "segment selftest: fingerprint did not round-trip");

        /* Every input entry must be found in its owner's run, in journal
         * order.  Walk inputs; per owner keep a cursor into the run. */
        for (i = 0; i < (int64) n * 2; i++)
        {
            int64 s,
                  e,
                  j;
            bool  found = false;

            if (!gs_segment_lookup(&seg, chk[i].node, &s, &e))
                elog(ERROR, "segment selftest: FALSE NEGATIVE for owner %lld",
                     (long long) chk[i].node);
            for (j = s; j < e; j++)
            {
                if (seg.entries[j].edge_id == chk[i].e.edge_id &&
                    seg.entries[j].dir == chk[i].e.dir &&
                    seg.entries[j].neighbor == chk[i].e.neighbor &&
                    seg.entries[j].op == chk[i].e.op &&
                    seg.entries[j].edge_type == chk[i].e.edge_type)
                {
                    found = true;
                    break;
                }
            }
            if (!found)
                elog(ERROR, "segment selftest: entry (edge %lld dir %d) "
                     "missing from owner %lld's run",
                     (long long) chk[i].e.edge_id, (int) chk[i].e.dir,
                     (long long) chk[i].node);
        }

        /* Journal order within a run: pad was the position; disk pad is 0,
         * so verify order via edge_id monotonicity per (owner,dir) for ADDs
         * generated with increasing ids sharing an owner. */
        {
            int64 k;

            for (k = 0; k < seg.node_count; k++)
            {
                int64 s = seg.offs[k],
                      e = seg.offs[k + 1],
                      last0 = -1,
                      last1 = -1,
                      j;

                for (j = s; j < e; j++)
                {
                    int64 *last = seg.entries[j].dir == 0 ? &last0 : &last1;

                    if (seg.entries[j].edge_id < *last)
                        elog(ERROR, "segment selftest: journal order broken "
                             "in owner %lld's run", (long long) seg.nodes[k]);
                    *last = seg.entries[j].edge_id;
                }
            }
        }

        /* False positives on ids guaranteed absent (outside owner space). */
        for (i = 0; i < (int64) n; i++)
        {
            int64 s,
                  e;

            probes++;
            if (gs_segment_lookup(&seg, 5000000000LL + i, &s, &e))
                fp_hits++;
        }
    }
    PG_CATCH();
    {
        gs_segment_close(&seg);
        unlink(path);
        PG_RE_THROW();
    }
    PG_END_TRY();

    gs_segment_close(&seg);
    unlink(path);

    initStringInfo(&out);
    appendStringInfo(&out,
                     "ok: entries=%lld owners_verified=all false_negatives=0 "
                     "bloom_fp=%.2f%% fingerprint=roundtrip",
                     (long long) n * 2,
                     probes ? 100.0 * fp_hits / probes : 0.0);
    PG_RETURN_TEXT_P(cstring_to_text(out.data));
}
