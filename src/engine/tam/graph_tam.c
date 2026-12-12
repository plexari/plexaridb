/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 *
 * graph_tam.c — pdb_graph_am, the table access method (AM) whose rows are the
 * graph store's CSR (compressed sparse row) adjacency.
 *
 * The graph's tables live on this access method: the node set (pdb_nodes),
 * the edge topology (pdb_edges_topology) and the edge payload
 * (pdb_edge_payload), told apart by their column shapes.  Their rows are
 * the store's -- the mmap'd base, the segments a minor fold writes beside
 * it, and the delta of committed and staged (this transaction's own,
 * uncommitted) writes -- not heap pages, so each stays an ordinary
 * SQL table (joinable, transactional, read under the statement's MVCC
 * snapshot) while the adjacency the traversals walk is the storage itself.
 *
 * Reads: sequential, parallel, sample and ANALYZE scans merge the base
 * with the segments and the delta as the scan's snapshot sees it, and
 * index fetches resolve the TIDs encoded below (pdb_graph_idx is the
 * index access method over the same store).  Writes: insert, update,
 * delete and tuple_lock stage into the store's delta, which is journaled
 * (and WAL-logged where the server has custom resource managers),
 * published at commit and discarded on abort; the store is the only copy
 * of these rows.  The foreign keys a heap table would carry into the node
 * table are the triggers at the end of this file.
 *
 * The operations the store has no equivalent of -- TID-range scans,
 * index_delete_tuples, speculative insertion, a rewrite by VACUUM FULL or
 * CLUSTER, an index other than pdb_graph_idx -- refuse by name, so a
 * statement that reaches one fails loudly rather than answering from rows
 * that are not there.  GetTableAmRoutine() asserts that the required
 * callbacks are non-NULL, so each refusal is a real function.
 */

#include "postgres.h"
#include "utils/jsonb.h"
#include "utils/memutils.h"

#include <math.h>

#include "access/tableam.h"
#include "utils/lsyscache.h"
#include "catalog/namespace.h"
#include "commands/sequence.h"

extern bool plexaridb_csr_wal_enabled;   /* graph_store.c */

/* A topology graph's values, read ahead of the rows that want them: one query
 * for a window of nodes, not one a row.  `at` walks ids in the reader's own
 * order.  A fetch has no positions to look ahead along, so it reads ahead only
 * while its nodes follow one another in the store: `run` counts that. */
typedef struct PdbExtWindow
{
    MemoryContext cxt;
    int32   gid;
    char   *label;
    int     n;
    int     at;
    int64  *ids;
    Jsonb **props;
    int32   last_idx;
    int     run;
    bool    values;     /* the window read values, not only whether rows are there */
} PdbExtWindow;

/*
 * Under row security on a topology graph's source, whether each node a
 * relationship scan or fetch meets as an end is there for this read
 * (pdb_external_judge), kept for the descriptor's life and one snapshot:
 * nothing outlives the scan that asked.
 */
typedef struct PdbEdgeJudge
{
    HTAB       *seen;       /* node id -> visible */
    Snapshot    snap;
} PdbEdgeJudge;

/* ---- cross-version compatibility ---------------------------------------- */
/* PG16 renamed RelFileNode to RelFileLocator (and the callback with it);
 * PG16 also introduced the TU_UpdateIndexes enum where 14/15 used bool*. */
#if PG_VERSION_NUM < 160000
typedef RelFileNode RelFileLocator;
#endif
#include "port/atomics.h"
#include "catalog/pg_type.h"
#include "access/heapam.h"
#include "access/htup_details.h"  /* heap_form_tuple */
#include "catalog/index.h"
#include "access/multixact.h"
#include "commands/vacuum.h"
#include "executor/tuptable.h"
#include "fmgr.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"
#include "access/tsmapi.h"
#include "storage/lock.h"
#include "miscadmin.h"          /* MyDatabaseId */
#include <unistd.h>
#include "access/xact.h"
#include "storage/proc.h"
#include "access/parallel.h"
#include "executor/execdesc.h"     /* QueryDesc: the leader's note */
#include "executor/executor.h"     /* EXEC_FLAG_EXPLAIN_ONLY */
#include "utils/guc.h"
#include "utils/hsearch.h"
#include "access/transam.h"     /* FrozenTransactionId */
#include "access/sysattr.h"
#include "storage/lmgr.h"
#include "catalog/storage.h"     /* RelationCreateStorage */
#include "optimizer/plancat.h"   /* get_relation_info_hook */
#include "commands/defrem.h"     /* get_table_am_oid */
#include "utils/syscache.h"
#include "catalog/pg_class.h"
#include "catalog/pg_opfamily.h"   /* INTEGER_BTREE_FAM_OID */
#include "commands/trigger.h"   /* the node foreign-key triggers */
#include "access/table.h"
#include "utils/varlena.h"      /* textToQualifiedNameList */
#include "access/genam.h"        /* systable_beginscan: the admission's reads */
#include "catalog/indexing.h"    /* ClassOidIndexId, ExtensionNameIndexId */
#include "catalog/pg_extension.h"
#include "utils/acl.h"           /* has_privs_of_role */
#include "utils/fmgroids.h"      /* F_OIDEQ, F_NAMEEQ */
#include "pgstat.h"              /* the writes' counts, for autovacuum */
#include "utils/timestamp.h"     /* GetCurrentTimestamp */
#include "plexaridb.h"
#include "graph_journal.h"      /* a payload version's kind (GS_PROPS_INSERT) */
#include "tenant_guard.h"
#include "graph_constraints.h"
#include "catalog/dependency.h"     /* getExtensionOfObject */
#include "catalog/pg_proc.h"
#include "catalog/pg_trigger.h"     /* TRIGGER_FOR_UPDATE */
#include "commands/extension.h"     /* get_extension_oid */

/* The refusing callbacks, and several others, leave interface parameters
 * unused. */
#pragma GCC diagnostic ignored "-Wunused-parameter"

/*
 * pdb_tam_unimplemented — the refusal point for a callback the store has no
 * equivalent of.
 *
 * Named rather than inlined so a stack trace, a regress diff, and a log line
 * all say the same thing: which callback.  The graph tables themselves live
 * on this access method, so the message cannot send the reader to a heap.
 */
#if PG_VERSION_NUM >= 180000
/* PG18 removed pg_attribute_noreturn() in favour of the C11-style prefix. */
pg_noreturn static void pdb_tam_unimplemented(const char *cb);
#else
static void pdb_tam_unimplemented(const char *cb) pg_attribute_noreturn();
#endif

static void
pdb_tam_unimplemented(const char *cb)
{
    ereport(ERROR,
            (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
             errmsg("pdb_graph_am: %s is not supported", cb),
             errdetail("The table's rows live in the graph store, which has no "
                       "equivalent of this operation.")));
}

#define PDB_TAM_STUB(name) pdb_tam_unimplemented(#name)

/* ---- slot ---------------------------------------------------------------- */

/*
 * Heap-tuple ops.  The topology row is six datums from the store, so a
 * virtual slot would carry the values -- but UPDATE and DELETE resolve
 * the row identity by evaluating the junk `ctid` Var against the scan
 * slot's getsysattr, which every virtual slot answers with `cannot
 * retrieve a system column in this context`.  A copy of TTSOpsVirtual
 * that overrides only getsysattr is not enough: the executor recognizes
 * virtual slots by the ops pointer (TTS_IS_VIRTUAL) and in JIT-compiled
 * deforming, and a look-alike breaks both.  &TTSOpsHeapTuple is a
 * standard ops the JIT deformer compiles natively: each emitted row is a
 * HeapTuple formed from the six values with t_self set to the row's
 * encoded TID (pdb_tam_finish_heap), so getsysattr(ctid) returns t_self
 * and the UPDATE/DELETE paths that fire from the scope, count and cascade
 * triggers resolve their rows.  A store row has no real xmin, and the
 * foreign-key checks do not need one (the endpoint checks below).
 */
static const TupleTableSlotOps *
pdb_tam_slot_callbacks(Relation rel)
{
    return &TTSOpsHeapTuple;
}

/* ---- TID encoding --------------------------------------------------------- */
/*
 * A TID is 6 bytes: BlockNumber (uint32) + OffsetNumber (uint16).  PostgreSQL
 * treats it as opaque, but every index stores it and index_fetch_tuple must
 * resolve it -- so its meaning is the storage layer's most load-bearing
 * decision.
 *
 * Bit 31 of the BlockNumber says which kind of address the TID holds (the
 * PDB_TID_TIER_* names below):
 *
 *   bit 31 clear   a position in the immutable base: the entry's index
 *   bit 31 set     a row outside the base (in a segment or the delta),
 *                  named by its id; staged and registry node addresses
 *                  use the higher offset ranges (below)
 *
 * with the number spread over BlockNumber bits 30..0 and the OffsetNumber.
 *
 * Why a flag bit rather than one flat address space: a build MOVES an edge
 * from the delta into the base.  Under a single address space that is a
 * renumbering, which invalidates every index entry on every build.  With
 * the flag it is a TID CHANGE for the moved rows only, which PostgreSQL
 * already models as a tuple update.
 *
 * Capacity: 2^31 blocks x PDB_TID_PER_BLOCK offsets for each kind.
 *
 * OffsetNumber 0 is InvalidOffsetNumber, so offsets are stored 1-based.
 */
/* PDB_TID_PER_BLOCK (plexaridb.h): 2^31 blocks x 291 = 6.2e11 addresses of
 * each kind. */
#define PDB_TID_TIER_BIT      0x80000000u
#define PDB_TID_TIER_DELTA    1
#define PDB_TID_TIER_BASE     0

/* A notional block of the store, for the paths the planner and ANALYZE
 * denominate in pages: 18 bytes per adjacency entry is the store's own
 * per-entry footprint (relation_estimate_size prices with the same). */
#define PDB_TAM_ENTRY_BYTES        18
#define PDB_TAM_ENTRIES_PER_BLOCK  (BLCKSZ / PDB_TAM_ENTRY_BYTES)

static inline void
pdb_tid_encode(ItemPointer tid, int tier, int64 index)
{
    BlockNumber blk = (BlockNumber) (index / PDB_TID_PER_BLOCK);
    OffsetNumber off = (OffsetNumber) (index % PDB_TID_PER_BLOCK) + 1;

    if (tier == PDB_TID_TIER_DELTA)
        blk |= PDB_TID_TIER_BIT;

    ItemPointerSet(tid, blk, off);
}

static inline int
pdb_tid_tier(ItemPointer tid)
{
    return (ItemPointerGetBlockNumber(tid) & PDB_TID_TIER_BIT) ? PDB_TID_TIER_DELTA
                                                              : PDB_TID_TIER_BASE;
}

static inline int64
pdb_tid_index(ItemPointer tid)
{
    BlockNumber blk = ItemPointerGetBlockNumber(tid) & ~PDB_TID_TIER_BIT;
    OffsetNumber off = ItemPointerGetOffsetNumber(tid);

    return (int64) blk * PDB_TID_PER_BLOCK + (off - 1);
}

/*
 * A row outside the base -- in a segment or the delta -- is addressed by
 * its edge id: with bit 31 set the TID carries the id where a base address
 * carries the entry index.
 * The address space is 31 + log2(PDB_TID_PER_BLOCK) bits; an id beyond it
 * cannot be given a TID, and the row is refused rather than aliased.
 */
#define PDB_TID_EDGE_MAX  (((int64) 0x7FFFFFFF) * PDB_TID_PER_BLOCK + (PDB_TID_PER_BLOCK - 1))
StaticAssertDecl(PDB_TID_EDGE_MAX < PDB_PAYLOAD_CLAIM_BIT,
                 "a payload claim's bit must lie above every relationship id");

static void
pdb_tid_for_edge(ItemPointer tid, int64 edge_id)
{
    if (edge_id <= 0 || edge_id > PDB_TID_EDGE_MAX)
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("pdb_graph_am: edge id %lld is outside the TID address space",
                        (long long) edge_id),
                 errdetail("A row that is not in the store's base is addressed "
                           "by its edge id, which must be between 1 and %lld.",
                           (long long) PDB_TID_EDGE_MAX)));
    pdb_tid_encode(tid, PDB_TID_TIER_DELTA, edge_id);
}

static void pdb_tid_for_staged(ItemPointer tid, int64 handle);

/* A row the view resolved: its base index, or outside the base its edge
 * id -- or, when the row is a version this transaction wrote, that
 * version's staged address (pdb_tid_for_staged).  The scans' views all
 * see the transaction's own writes, so the staging is asked directly. */
static inline void
pdb_tid_for_row(ItemPointer tid, const GsRow *row)
{
    int64   handle;

    if (row->base_index >= 0)
        pdb_tid_encode(tid, PDB_TID_TIER_BASE, row->base_index);
    else if (graph_store_edge_staged_last(NULL, row->edge_id, &handle))
        pdb_tid_for_staged(tid, handle);
    else
        pdb_tid_for_edge(tid, row->edge_id);
}

/*
 * A node row's address names a VERSION, as a heap TID does.  The executor
 * reads rows back by address after changing them: before an UPDATE, the row
 * being updated, to build the new one from it; after, the old row for an
 * AFTER trigger, a transition table and DELETE ... RETURNING, and the new
 * one for an AFTER ROW trigger's NEW -- some at the end of the statement,
 * some at commit.  An address keyed by the node id alone cannot tell those
 * reads apart: remembering the last version the transaction displaced,
 * keyed by id, answers the reads after a change but also the next
 * statement's pre-update read, which then builds its new row from the
 * displaced columns.  So a node address is one of two kinds:
 *
 *   base (bit 31 clear) and plain delta (bit 31 set, the node id): the node's
 *     committed version.  An MVCC read gets the version its snapshot sees;
 *     a read of any version (SnapshotAny) gets the latest committed one,
 *     this transaction's writes hidden -- which, once the transaction has
 *     written the node, is the version it displaced: it holds the node's
 *     lock, so no other writer can have moved it since;
 *   staged (bit 31 set, offset above PDB_TID_PER_BLOCK): a version this
 *     transaction wrote, by the handle its write returned -- the staged
 *     position, with the staging's generation in the block's upper bits,
 *     so an address that outlived its entry resolves to nothing.
 *
 * An insert or update hands out the staged address of what it wrote, and a
 * read that finds the transaction's own version hands out that version's,
 * so every address the executor holds keeps naming the version it read.
 */
#define PDB_TID_STAGED_POS_BITS 23      /* the position's block bits; the generation's 8 above */

StaticAssertDecl(2 * PDB_TID_PER_BLOCK <= MaxOffsetNumber,
                 "a staged node address needs a second offset range");

static void
pdb_tid_for_staged(ItemPointer tid, int64 handle)
{
    int64       pos = handle & INT64CONST(0x7FFFFFFF);
    BlockNumber blk = (BlockNumber) (pos / PDB_TID_PER_BLOCK);

    if (blk >= ((BlockNumber) 1 << PDB_TID_STAGED_POS_BITS))
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("pdb_graph_am: too many rows staged in one transaction to address them")));
    blk |= ((BlockNumber) ((handle >> 32) & 0xFF)) << PDB_TID_STAGED_POS_BITS;
    ItemPointerSet(tid, blk | PDB_TID_TIER_BIT,
                   (OffsetNumber) (pos % PDB_TID_PER_BLOCK) + 1 + PDB_TID_PER_BLOCK);
}

static inline bool
pdb_tid_is_staged(ItemPointer tid)
{
    OffsetNumber off = ItemPointerGetOffsetNumber(tid);

    return (ItemPointerGetBlockNumber(tid) & PDB_TID_TIER_BIT) != 0 &&
           off > PDB_TID_PER_BLOCK && off <= 2 * PDB_TID_PER_BLOCK;
}

static int64
pdb_tid_staged_handle(ItemPointer tid)
{
    BlockNumber blk = ItemPointerGetBlockNumber(tid) & ~PDB_TID_TIER_BIT;
    BlockNumber pblk = blk & (((BlockNumber) 1 << PDB_TID_STAGED_POS_BITS) - 1);
    int64       pos = (int64) pblk * PDB_TID_PER_BLOCK +
                      (ItemPointerGetOffsetNumber(tid) - 1 - PDB_TID_PER_BLOCK);

    return ((int64) (blk >> PDB_TID_STAGED_POS_BITS) << 32) | pos;
}

/*
 * A node outside the base whose id is past the id address space
 * (PDB_TID_EDGE_MAX, 6.25e11): ids that carry a type prefix in their high
 * digits can reach about 6e14.  Such a node is addressed by its index in
 * this registry, a third kind of address (bit 31 set, offset in the third
 * range).  Like a
 * staged address it lasts for the transaction, with the registry's
 * generation in the block's upper bits, so an address from an earlier
 * transaction resolves to nothing.  The registry grows with the distinct
 * large-id delta nodes the transaction reads, which the delta's own size
 * bounds; it names the node's committed version, as a plain id does.
 */
StaticAssertDecl(3 * PDB_TID_PER_BLOCK <= MaxOffsetNumber,
                 "a registry node address needs a third offset range");

typedef struct PdbNodeRegEntry
{
    int64   node_id;
    int32   index;
} PdbNodeRegEntry;

static HTAB  *pdb_node_reg = NULL;          /* node id -> index */
static int64 *pdb_node_reg_ids = NULL;      /* index -> node id */
static int64 pdb_tam_node_scan_count = 0;   /* scans opened on node-kind relations, this backend */
static int64 pdb_tam_node_props_read_count = 0; /* node rows built with their properties, this backend */
static int64 pdb_tam_topology_scan_count = 0;   /* scans opened on the topology, this backend */
static int32  pdb_node_reg_count = 0;
static int32  pdb_node_reg_cap = 0;
static uint8  pdb_node_reg_gen = 0;

static inline bool
pdb_tid_is_registered(ItemPointer tid)
{
    return (ItemPointerGetBlockNumber(tid) & PDB_TID_TIER_BIT) != 0 &&
           ItemPointerGetOffsetNumber(tid) > 2 * PDB_TID_PER_BLOCK;
}

static void
pdb_tid_for_registered(ItemPointer tid, int32 index)
{
    BlockNumber blk = (BlockNumber) (index / PDB_TID_PER_BLOCK);

    blk |= ((BlockNumber) pdb_node_reg_gen) << PDB_TID_STAGED_POS_BITS;
    ItemPointerSet(tid, blk | PDB_TID_TIER_BIT,
                   (OffsetNumber) (index % PDB_TID_PER_BLOCK) + 1 + 2 * PDB_TID_PER_BLOCK);
}

/* The node a registry address names, or 0 when it is not this
 * transaction's. */
static int64
pdb_tid_registered_id(ItemPointer tid)
{
    BlockNumber blk = ItemPointerGetBlockNumber(tid) & ~PDB_TID_TIER_BIT;
    BlockNumber pblk = blk & (((BlockNumber) 1 << PDB_TID_STAGED_POS_BITS) - 1);
    int64       index = (int64) pblk * PDB_TID_PER_BLOCK +
                        (ItemPointerGetOffsetNumber(tid) - 1 - 2 * PDB_TID_PER_BLOCK);

    if ((blk >> PDB_TID_STAGED_POS_BITS) != pdb_node_reg_gen ||
        index < 0 || index >= pdb_node_reg_count)
        return 0;
    return pdb_node_reg_ids[index];
}

/*
 * No row version is remembered here.  A row's address names its version
 * (pdb_tid_for_staged): the versions this transaction wrote stay in the
 * store's staging until commit and the committed one stays in the store, so
 * every read by address resolves there.  What the access method does keep
 * per transaction is below, dropped at the transaction's end and at a
 * subtransaction's abort.
 */
static bool  pdb_tam_xact_cb = false;

/*
 * The nodes whose latest version a row lock handed the executor, having
 * found a change the caller's snapshot does not see (READ COMMITTED
 * re-evaluating the statement, pdb_tam_node_tuple_lock).  The update or
 * delete that follows acts on that version, under the lock taken then, so
 * it must not report the same change again: the executor would lock and
 * re-evaluate forever.  Dropped with the transaction, and at a
 * subtransaction abort, which releases the lock it relied on.
 */
static HTAB *pdb_node_traversed = NULL;

/* The node insert marks this transaction holds (pdb_tam_node_insert_mark). */
static int  pdb_node_marks = 0;
static int  pdb_payload_marks = 0;   /* the payload marks it holds (pdb_tam_payload_mark) */

static void
pdb_tam_xact_event(XactEvent event, void *arg)
{
    switch (event)
    {
        case XACT_EVENT_COMMIT:
        case XACT_EVENT_PARALLEL_COMMIT:
        case XACT_EVENT_PREPARE:
        case XACT_EVENT_ABORT:
        case XACT_EVENT_PARALLEL_ABORT:
            pdb_node_traversed = NULL;  /* its memory went with the transaction */
            pdb_node_marks = 0;         /* and the marks with its locks */
            pdb_payload_marks = 0;
            /* so did the registry's, and its addresses end with it */
            pdb_node_reg = NULL;
            pdb_node_reg_ids = NULL;
            pdb_node_reg_count = pdb_node_reg_cap = 0;
            pdb_node_reg_gen++;
            break;
        default:
            break;
    }
}

/* A subtransaction's abort releases the locks the traversals relied on. */
static void
pdb_tam_subxact_event(SubXactEvent event, SubTransactionId mySubid,
                      SubTransactionId parentSubid, void *arg)
{
    (void) mySubid;
    (void) parentSubid;
    (void) arg;
    if (event == SUBXACT_EVENT_ABORT_SUB)
        pdb_node_traversed = NULL;
}

static void
pdb_tam_register_xact_callbacks(void)
{
    if (!pdb_tam_xact_cb)
    {
        RegisterXactCallback(pdb_tam_xact_event, NULL);
        RegisterSubXactCallback(pdb_tam_subxact_event, NULL);
        pdb_tam_xact_cb = true;
    }
}

/* A large-id delta node's registry index, registered the first time the
 * transaction hands out an address for it. */
static int32
pdb_tam_node_register(int64 node_id)
{
    PdbNodeRegEntry *e;
    bool    found;

    pdb_tam_register_xact_callbacks();
    if (pdb_node_reg == NULL)
    {
        HASHCTL ctl;

        memset(&ctl, 0, sizeof(ctl));
        ctl.keysize = sizeof(int64);
        ctl.entrysize = sizeof(PdbNodeRegEntry);
        ctl.hcxt = TopTransactionContext;
        pdb_node_reg = hash_create("pdb_graph_am large node ids", 64, &ctl,
                                   HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    }
    e = (PdbNodeRegEntry *) hash_search(pdb_node_reg, &node_id, HASH_ENTER, &found);
    if (!found)
    {
        if (pdb_node_reg_count == pdb_node_reg_cap)
        {
            int32   ncap = pdb_node_reg_cap == 0 ? 64 : pdb_node_reg_cap * 2;

            pdb_node_reg_ids = pdb_node_reg_ids == NULL
                ? MemoryContextAllocExtended(TopTransactionContext, (Size) ncap * sizeof(int64), MCXT_ALLOC_HUGE)
                : repalloc_huge(pdb_node_reg_ids, (Size) ncap * sizeof(int64));
            pdb_node_reg_cap = ncap;
        }
        pdb_node_reg_ids[pdb_node_reg_count] = node_id;
        e->index = pdb_node_reg_count++;
    }
    return e->index;
}

/*
 * A node row's committed-version address (pdb_tid_for_staged): its base
 * index, else its id, else -- for an id past the id address space --
 * its index in the transaction's registry.  The node index's key scan uses
 * it too, so an index scan hands the executor the addresses the table's
 * own scan does.
 */
void
pdb_tam_node_tid(ItemPointer tid, int64 node_id, int32 base_index)
{
    if (base_index >= 0)
        pdb_tid_encode(tid, PDB_TID_TIER_BASE, base_index);
    else if (node_id > 0 && node_id <= PDB_TID_EDGE_MAX)
        pdb_tid_encode(tid, PDB_TID_TIER_DELTA, node_id);
    else
        pdb_tid_for_registered(tid, pdb_tam_node_register(node_id));
}

/* ---- sequential scan ----------------------------------------------------- */

/*
 * PdbGraphScanDesc — a sequential scan over the store.
 *
 * The scan walks nodes in CSR index order and, for each, its contiguous
 * adjacency run.  That is deliberate: the runs are contiguous mmap'd
 * arrays, the layout every traversal reads, so a plain SQL scan reads them
 * in sequence rather than visiting edges in any other order.
 */
typedef struct PdbGraphScanDesc
{
    TableScanDescData base;

    bool    empty;          /* ANALYZE of a table that is not the extension's:
                             * no store, no pin, no rows */

    int64  *nodes;          /* CSR node ids, from graph_store_get_all_nodes */
    int32   node_count;
    int32   node_pos;       /* the node whose run is being read */

    int64  *nbrs;           /* current node's adjacency run — zero-copy */
    int16  *types;
    int64  *edge_ids;
    int8   *dirs;
    int32  *gids;           /* graph membership per entry; NULL when the
                             * base has no membership section */
    uint8  *indef;
    int32   nbr_count;
    int32   nbr_pos;

    int64   base_index;     /* running index of this node's run in the base */
    int64   emitted;        /* rows produced, for the merge-cost measurement */

    /* Bitmap scan position.  Separate from the sequential fields above: a
     * bitmap scan visits CSR indexes in bitmap order, not in node order, so
     * it cannot reuse the run-walking cursor. */
    int32   bm_pos;         /* next offsets[] slot within the current block */

    /* Materialized rows.  With no visible delta entry and no segment the
     * base is the answer and the zero-copy run walk above is taken; otherwise
     * each owner's rows are materialized with the segments and the visible
     * delta applied, and owners the view adds (nodes with edges only in
     * the delta or a segment) follow the base nodes. */
    GsDeltaView *view;
    bool    fast;
    GsRow  *rows;
    int32   row_count;
    int32   row_pos;
    int64   cur_owner;
    /* ANALYZE's sample cursor.  A notional block is a slice of the base
     * (an_total entries over an_nblocks blocks); within the slice the
     * sampler examines every an_stride-th entry, and each examined entry
     * stands for its stride in the live and dead counts. */
    int64   an_pos;
    int64   an_end;
    int64   an_stride;
    int64   an_total;
    BlockNumber an_block;
    BlockNumber an_nblocks;
    BlockNumber an_step;
    int64  *extra;
    int32   extra_count;

    /* The payload relation kind: the base section's ids in order, then the
     * edges held only in the base's typed edge-property columns, then the
     * ids with a version outside the base. */
    bool    payload;
    int64   pl_count;
    int64   pl_covered;     /* positions over the base's typed edge-property
                             * columns, for edges with no payload record */
    int64   pl_pos;         /* next position in [0, pl_count + pl_covered +
                             * pl_extra_count); a serial node scan uses it
                             * for its position too */
    int64  *pl_extra;
    int32   pl_extra_count;

    /* The node relation kind: the base's nodes in index order, then the
     * nodes the delta added. */
    bool    nodes_kind;
    bool    want_props;     /* the running execution reads the properties (tam_columns.c) */
    bool    want_source;    /* and may read them from a source table */
    int64   nd_count;
    PdbExtWindow ext;       /* a topology graph's values read ahead */
    int64  *nd_extra;
    int32   nd_extra_count;
    PdbEdgeJudge judge;     /* relationship ends under row security on a source */
} PdbGraphScanDesc;

/* ----------------------------------------------------------------------
 * A row's working memory.  A row builder allocates as it goes -- the text
 * datums, the labels array, the JSONB the payload decoder and the typed
 * columns assemble, and the parser's and decoder's own scratch -- in the
 * caller's context, which for a scan is the executor's per-query memory,
 * released only when the query ends: there, a scan of every node would
 * leave its rows' scratch behind until the end, and a large node table
 * would ask for more memory than the host has.  Every builder runs in one
 * backend-wide row context, reset on entry; the tuple the caller forms
 * from the datums (pdb_tam_finish_heap) copies them into the slot's own
 * memory, and every call site forms it before the next row is built, so
 * nothing outlives the reset.  An empty container is one shared datum, not
 * a parse per row.
 * ---------------------------------------------------------------------- */
static MemoryContext pdb_tam_rowcxt = NULL;
static uint32 pdb_tam_rowcxt_rows = 0;

/* The reset is batched: every 256th row, or sooner when a run of large
 * rows has grown the context past 8 MB.  A reset per row costs measurably
 * when rows are cheap, as a node row whose properties all come from typed
 * columns is.  The reset happens at an entry, never under a row still in
 * use, and the bound keeps the context from growing with the scan. */
static inline MemoryContext
pdb_tam_row_enter(void)
{
    if (pdb_tam_rowcxt == NULL)
        pdb_tam_rowcxt = AllocSetContextCreate(TopMemoryContext, "pdb_tam row",
                                               ALLOCSET_DEFAULT_SIZES);
    else if ((++pdb_tam_rowcxt_rows & 0xFF) == 0 ||
             MemoryContextMemAllocated(pdb_tam_rowcxt, false) > 8 * 1024 * 1024)
        MemoryContextReset(pdb_tam_rowcxt);
    return MemoryContextSwitchTo(pdb_tam_rowcxt);
}

static inline void
pdb_tam_row_leave(MemoryContext old)
{
    MemoryContextSwitchTo(old);
}

static Datum
pdb_tam_empty_jsonb(void)
{
    static Jsonb *empty = NULL;

    if (empty == NULL)
    {
        MemoryContext old = MemoryContextSwitchTo(TopMemoryContext);

        empty = DatumGetJsonbP(DirectFunctionCall1(jsonb_in, CStringGetDatum("{}")));
        MemoryContextSwitchTo(old);
    }
    return PointerGetDatum(empty);
}

/* A payload row into the slot, its container decoded. */
static void
pdb_tam_fill_payload_slot(TupleTableSlot *slot, int64 edge_id, const char *bytes, uint32 len)
{
    void   *props = NULL;
    bool    wnull = true;
    float4  w = 0;

    graph_store_props_decode(bytes, len, &props, &wnull, &w);
    ExecClearTuple(slot);
    slot->tts_values[0] = Int64GetDatum(edge_id);
    slot->tts_isnull[0] = false;
    if (props != NULL)
        slot->tts_values[1] = PointerGetDatum(props);
    else
        slot->tts_values[1] = pdb_tam_empty_jsonb();
    slot->tts_isnull[1] = false;
    slot->tts_values[2] = Float4GetDatum(w);
    slot->tts_isnull[2] = wnull;
}

/* A deleted edge takes its payload with it -- at the delete, not only at
 * the next build: a later edge may reuse the id (a reloaded fixture, a
 * restarted sequence), and the version this edge carried must not answer
 * for it.  Stages a tombstone when a container stands under the
 * statement's snapshot; a second direction of the same edge finds the
 * tombstone and stages nothing. */
static void
pdb_tam_tombstone_payload(int64 edge_id, Snapshot snapshot)
{
    GsDeltaView *view = graph_store_delta_view_open(snapshot);
    char   *bytes;
    uint32  len;
    bool    have = graph_store_edge_props(view, edge_id, &bytes, &len);

    graph_store_delta_view_close(view);
    if (!have)
        return;
    pfree(bytes);
    graph_store_edge_props_stage(edge_id, NULL, true, 0, true, GS_PROPS_UPDATE);
}

/* The current row of a payload id under the view, if the edge is live and
 * carries a container.  A version this transaction staged stands before
 * its topology row does (the view's flush writes the payload first), so
 * the edge's existence is required only of committed rows; such a version
 * is handed out under its staged address (pdb_tid_for_staged).  Through a
 * committed view the row is the committed one, this transaction's versions
 * hidden: what a read of any version wants for a plain address. */
static bool
pdb_tam_payload_row_impl(const GsDeltaView *view, int64 edge_id, TupleTableSlot *slot)
{
    char   *bytes;
    uint32  len;
    int64   owner, handle;
    bool    own;

    if (!graph_store_edge_props(view, edge_id, &bytes, &len))
        return false;
    own = graph_store_edge_props_staged_last(view, edge_id, &handle);
    if (!own && !graph_store_edge_owner_by_id(view, edge_id, &owner))
    {
        pfree(bytes);
        return false;
    }
    pdb_tam_fill_payload_slot(slot, edge_id, bytes, len);
    pfree(bytes);
    if (own)
        pdb_tid_for_staged(&slot->tts_tid, handle);
    else
        pdb_tid_for_edge(&slot->tts_tid, edge_id);
    return true;
}

/* Under row security on a topology graph's source, a relationship's payload
 * row is a row only when both of its ends are there for this read. */
static bool
pdb_tam_payload_judged(int64 edge_id, Snapshot snap)
{
    int64   ends[2];
    bool    visible[2];

    if (!pdb_topology_restricts() || snap == NULL || !IsMVCCSnapshot(snap))
        return true;
    if (!pdb_tam_edge_endpoints(edge_id, &ends[0], &ends[1]))
        return true;
    pdb_external_judge(ends, ends[0] == ends[1] ? 1 : 2, snap, false, visible);
    return visible[0] && (ends[0] == ends[1] || visible[1]);
}

static bool
pdb_tam_payload_row(const GsDeltaView *view, int64 edge_id, TupleTableSlot *slot)
{
    MemoryContext old = pdb_tam_row_enter();
    bool    ok = pdb_tam_payload_row_impl(view, edge_id, slot);

    pdb_tam_row_leave(old);
    return ok && pdb_tam_payload_judged(edge_id, graph_store_view_snapshot(view));
}

/* A payload version this transaction staged, by its handle. */
static bool
pdb_tam_payload_row_staged_impl(int64 handle, TupleTableSlot *slot)
{
    int64   edge_id = 0;
    char   *bytes = NULL;
    uint32  len = 0;

    if (!graph_store_edge_props_staged_at(handle, &edge_id, &bytes, &len))
        return false;
    pdb_tam_fill_payload_slot(slot, edge_id, bytes, len);
    pfree(bytes);
    pdb_tid_for_staged(&slot->tts_tid, handle);
    return true;
}

static bool
pdb_tam_payload_row_staged(int64 handle, TupleTableSlot *slot)
{
    MemoryContext old = pdb_tam_row_enter();
    bool    ok = pdb_tam_payload_row_staged_impl(handle, slot);

    pdb_tam_row_leave(old);
    return ok && pdb_tam_payload_judged(DatumGetInt64(slot->tts_values[0]),
                                        ActiveSnapshotSet() ? GetActiveSnapshot() : NULL);
}

/* The edge a payload address names, or 0: a staged address through its
 * entry (*handle set to it, else -1), a plain one being the edge id. */
static int64
pdb_tam_payload_tid_id(ItemPointer tid, int64 *handle)
{
    int64   edge_id = 0;

    *handle = -1;
    if (pdb_tid_is_staged(tid))
    {
        *handle = pdb_tid_staged_handle(tid);
        return graph_store_edge_props_staged_at(*handle, &edge_id, NULL, NULL) ? edge_id : 0;
    }
    return pdb_tid_tier(tid) == PDB_TID_TIER_DELTA ? pdb_tid_index(tid) : 0;
}

/* An index fetch carries its own view of the delta under the snapshot the
 * executor hands it, opened at the first fetch and kept for the scan. */
typedef struct PdbIndexFetch
{
    IndexFetchTableData base;
    GsDeltaView *view;
    Snapshot     view_snap;
    GsDeltaView *cview;     /* the committed state, for a node read of any version */
    bool         want_props; /* the execution reads the properties (tam_columns.c) */
    bool         want_source; /* and may read them from a source table */
    Snapshot     want_snap;  /* the snapshot want_props was decided for */
    PdbExtWindow ext;        /* a topology graph's values read ahead */
    int          kind;       /* the relation's kind, by identity (fetch_begin) */
    PdbEdgeJudge judge;      /* relationship ends under row security on a source */
} PdbIndexFetch;

typedef struct PdbParallelScanDescData
{
    ParallelTableScanDescData base;
    pg_atomic_uint64          next_node;   /* shared cursor into nodes[] */
    bool                      leader_mapped; /* the leader had a base mapped */
    uint32                    build_id;    /* ... and this was its identity */
} PdbParallelScanDescData;


/*
 * The column types of each relation kind: the AM's tuple contract, which
 * pdb_tam_check_shape enforces.
 *
 * The scan writes the topology's six values into the slot -- (edge_id,
 * from_node, to_node, edge_type_id, graph_id, in_default) -- straight from
 * the mmap'd CSR arrays, and tuple_insert reads the same six back out of a
 * slot the executor filled.  A table of another shape would leave slot
 * values uninitialised, and the first consumer to materialize the slot
 * would hand heap_form_tuple garbage and crash the backend.
 *
 * The check runs when the relation is first served
 * (pdb_store_relation_require), and its result is cached on the relation
 * until a relcache invalidation, so a column change is caught at the next
 * scan or insert.
 */
#define PDB_TAM_NATTS 6
static const Oid pdb_tam_types[PDB_TAM_NATTS] = { INT8OID, INT8OID, INT8OID, INT2OID, INT4OID, BOOLOID };

/* The second relation kind, the edge payload -- rows (edge_id bigint,
 * properties jsonb, weight real) from the store's payload section and the
 * delta's property versions. */
#define PDB_TAM_PAYLOAD_NATTS 3
static const Oid pdb_tam_payload_types[PDB_TAM_PAYLOAD_NATTS] = { INT8OID, JSONBOID, FLOAT4OID };

/* The third relation kind, the node set -- rows (node_id, node_type,
 * properties, vector_embedding, graph_id, created_at, updated_at,
 * node_labels, in_default) from the store's node tables, its typed
 * columns and its node payload section. */
#define PDB_TAM_NODE_NATTS 9
#define PDB_TAM_NODE_PROPS_COL   2
#define PDB_TAM_NODE_GRAPH_COL   4
#define PDB_TAM_NODE_LABELS_COL  7
#define PDB_TAM_NODE_INDEFAULT_COL 8
static const Oid pdb_tam_node_types[PDB_TAM_NODE_NATTS] = {
    INT8OID, TEXTOID, JSONBOID, FLOAT4ARRAYOID, INT4OID,
    TIMESTAMPOID, TIMESTAMPOID, TEXTARRAYOID, BOOLOID
};

bool
pdb_tam_rel_is_node(Relation rel)
{
    TupleDesc   td = RelationGetDescr(rel);
    int         i;

    if (td->natts != PDB_TAM_NODE_NATTS)
        return false;
    for (i = 0; i < PDB_TAM_NODE_NATTS; i++)
        if (TupleDescAttr(td, i)->atttypid != pdb_tam_node_types[i])
            return false;
    return true;
}

/*
 * One node row into the slot: the id and the type from the store's tables,
 * the container from the typed columns or the payload section, the labels,
 * the membership and the timestamps from their own sections -- or all of
 * it from one record, for a node the delta holds.  The embedding is the one
 * column the store does not hold: it has its own table.  The slot's address
 * names the version read (pdb_tid_for_staged).
 */
#define PDB_TAM_MAX_LABELS PDB_STORE_MAX_NODE_LABELS

/*
 * Columns 1 to 8 from a node record, the delta's row-wise form.  The labels
 * are the record's own, an empty list included: a node written without
 * labels reads back without them, as a heap row would.  The container is
 * the rest of the record, which the caller frees before the row is formed,
 * so it is copied out -- to an aligned home as well, since the record packs
 * it at whatever offset the labels leave.
 */
static bool
pdb_tam_node_fill_record(TupleTableSlot *slot, const char *rec, uint32 reclen)
{
    const char *rtype = NULL, *rlabels[PDB_TAM_MAX_LABELS];
    int     rtype_len = 0, rlabel_lens[PDB_TAM_MAX_LABELS], rn = 0, i;
    int32   rgid = 1;
    bool    rindef = true;
    int64   rc = 0, ru = 0;
    void   *rprops = NULL;
    uint8   rtnulls = 3;
    Datum   labels[PDB_TAM_MAX_LABELS];

    if (!graph_store_node_record_read(rec, reclen, &rtype, &rtype_len, &rgid, &rindef,
                                      &rc, &ru, rlabels, rlabel_lens, &rn,
                                      PDB_TAM_MAX_LABELS, &rprops, &rtnulls))
        return false;
    slot->tts_values[1] = PointerGetDatum(cstring_to_text_with_len(rtype, rtype_len));
    slot->tts_isnull[1] = false;
    if (rprops != NULL)
    {
        Size    plen = (Size) ((rec + reclen) - (const char *) rprops);
        void   *copy = palloc(plen);

        memcpy(copy, rprops, plen);
        slot->tts_values[2] = PointerGetDatum(copy);
    }
    else
        slot->tts_values[2] = pdb_tam_empty_jsonb();
    slot->tts_isnull[2] = false;
    slot->tts_values[3] = (Datum) 0;
    slot->tts_isnull[3] = true;             /* the embedding: its own table */
    slot->tts_values[4] = Int32GetDatum(rgid);
    slot->tts_isnull[4] = false;
    slot->tts_values[5] = TimestampGetDatum((Timestamp) rc);
    slot->tts_isnull[5] = (rtnulls & 1) != 0;
    slot->tts_values[6] = TimestampGetDatum((Timestamp) ru);
    slot->tts_isnull[6] = (rtnulls & 2) != 0;
    for (i = 0; i < rn; i++)
        labels[i] = PointerGetDatum(cstring_to_text_with_len(rlabels[i], rlabel_lens[i]));
    slot->tts_values[7] = PointerGetDatum(
        construct_array(labels, rn, TEXTOID, -1, false, TYPALIGN_INT));
    slot->tts_isnull[7] = false;
    slot->tts_values[8] = BoolGetDatum(rindef);
    slot->tts_isnull[8] = false;
    return true;
}

/* The nodes read ahead at a time, at most. */
#define PDB_TAM_EXTERNAL_AHEAD 1000

/* The scan's node at a position, as pdb_tam_node_next reads it. */
static int64
pdb_tam_scan_node_at(PdbGraphScanDesc *scan, int64 pos)
{
    return pos < scan->nd_count ? graph_store_node_id_at((int32) pos)
        : scan->nd_extra[pos - scan->nd_count];
}

/*
 * node_id's container through a window, reading the next window when the node
 * is past this one: for a scan, its coming positions; for a fetch (scan NULL),
 * the nodes after this one in the store, once a run says they are coming.  A
 * window holds one graph and one label: a read of another label's table is
 * one this execution may have no right to.  Ids of others in the window answer
 * nothing and are never asked for.  The containers live in w->cxt, reset with
 * the next window, by when the row that holds one has been passed on.
 */
static Jsonb *
pdb_tam_external_ahead(PdbExtWindow *w, PdbGraphScanDesc *scan, int32 gid, const char *label,
                       int64 node_id, Snapshot snap, bool values)
{
    MemoryContext old;
    int     n = 0;
    int     want = PDB_TAM_EXTERNAL_AHEAD;
    int32   idx = -1;

    if (scan == NULL)
    {
        idx = graph_store_node_index(node_id);
        w->run = (idx >= 0 && idx == w->last_idx + 1) ? w->run + 1 : 0;
        w->last_idx = idx;
        want = w->run < 2 ? 1 : (w->run >= 10 ? PDB_TAM_EXTERNAL_AHEAD
                                 : Min(1 << w->run, PDB_TAM_EXTERNAL_AHEAD));
    }
    if (w->gid == gid && w->label != NULL && strcmp(w->label, label) == 0 &&
        w->values == values)
        for (; w->at < w->n; w->at++)
            if (w->ids[w->at] == node_id)
                return w->props[w->at++];

    if (w->cxt == NULL)
        w->cxt = AllocSetContextCreate(TopTransactionContext, "pdb_tam topology read",
                                       ALLOCSET_DEFAULT_SIZES);
    else
        MemoryContextReset(w->cxt);
    old = MemoryContextSwitchTo(w->cxt);
    w->ids = palloc_extended(sizeof(int64) * want, MCXT_ALLOC_HUGE);
    w->props = palloc_extended(sizeof(Jsonb *) * want, MCXT_ALLOC_HUGE);
    w->ids[n++] = node_id;
    if (scan != NULL)
    {
        int64   total = scan->nd_count + (int64) scan->nd_extra_count;
        int64   pos;

        for (pos = scan->pl_pos; pos < total && n < want; pos++)
        {
            int64   id = pdb_tam_scan_node_at(scan, pos);

            if (id != 0)
                w->ids[n++] = id;
        }
    }
    else if (idx >= 0)
    {
        int64   count = graph_store_node_count();
        int64   pos;

        for (pos = (int64) idx + 1; pos < count && n < want; pos++)
        {
            int64   id = graph_store_node_id_at((int32) pos);

            if (id != 0)
                w->ids[n++] = id;
        }
    }
    w->label = pstrdup(label);
    pdb_external_read(gid, label, w->ids, n, snap, w->props, values);
    MemoryContextSwitchTo(old);
    w->values = values;
    w->gid = gid;
    w->n = n;
    w->at = 1;
    return w->props[0];
}

static void
pdb_tam_ext_window_end(PdbExtWindow *w)
{
    if (w->cxt != NULL)
        MemoryContextDelete(w->cxt);
    memset(w, 0, sizeof(*w));
    w->last_idx = -2;
}

/* May this row reach the execution?  A scan's label test reads node_labels,
 * so any of them can be the one it asked for. */
static bool
pdb_tam_node_label_wanted(TupleTableSlot *slot, const char *type_name, Snapshot snap)
{
    Datum  *elems;
    bool   *nulls;
    int     n, i;

    if (pdb_tam_columns_label_wanted(snap, type_name))
        return true;
    if (slot->tts_isnull[PDB_TAM_NODE_LABELS_COL])
        return false;
    deconstruct_array(DatumGetArrayTypeP(slot->tts_values[PDB_TAM_NODE_LABELS_COL]), TEXTOID,
                      -1, false, TYPALIGN_INT, &elems, &nulls, &n);
    for (i = 0; i < n; i++)
        if (!nulls[i] && pdb_tam_columns_label_wanted(snap, TextDatumGetCString(elems[i])))
            return true;
    return false;
}

/*
 * Is the node a member of graph g, as the statement's membership test reads
 * it: the default graph's bit on the row, or the junction's (node_id, g) row
 * under the scan's snapshot, found through its primary key.  The junction and
 * its key are named in the extension's schema, never through search_path.
 * Its own row security is not applied: the answer only decides whether the
 * values are read, and the statement's join still applies the policy.
 */
static bool
pdb_tam_scope_member(TupleTableSlot *slot, int64 node_id, int32 g, Snapshot snap)
{
    Oid         nsp, relid, idx;
    Relation    rel;
    ScanKeyData key[2];
    SysScanDesc scan;
    bool        found;

    if (g == 1)
        return !slot->tts_isnull[PDB_TAM_NODE_INDEFAULT_COL] &&
            DatumGetBool(slot->tts_values[PDB_TAM_NODE_INDEFAULT_COL]);
    nsp = pdb_extension_namespace();
    relid = OidIsValid(nsp) ? get_relname_relid("pdb_node_graphs", nsp) : InvalidOid;
    idx = OidIsValid(nsp) ? get_relname_relid("pdb_node_graphs_pkey", nsp) : InvalidOid;
    if (!OidIsValid(relid) || !OidIsValid(idx))
        return true;
    rel = table_open(relid, AccessShareLock);
    ScanKeyInit(&key[0], 1, BTEqualStrategyNumber, F_INT8EQ, Int64GetDatum(node_id));
    ScanKeyInit(&key[1], 2, BTEqualStrategyNumber, F_INT4EQ, Int32GetDatum(g));
    scan = systable_beginscan(rel, idx, true, snap, 2, key);
    found = HeapTupleIsValid(systable_getnext(scan));
    systable_endscan(scan);
    table_close(rel, AccessShareLock);
    return found;
}

/* Who may read a topology graph's values out of its source. */
#define PDB_SOURCE_NO        0   /* nobody asked: the row carries {} */
#define PDB_SOURCE_EXECUTION 1   /* a running execution, for the labels it keeps */
#define PDB_SOURCE_READER    2   /* a direct reader, under the caller's snapshot */

/*
 * A node of a topology graph holds no values here, whatever produced its row:
 * {} unless an execution or a direct reader asked, under an MVCC snapshot,
 * and then the source's.  This is opt-in on purpose.  ANALYZE, a build, a key
 * probe, a read of any version and a caller not yet written all fall to {},
 * so no source value reaches the store or the statistics.  A row whose label
 * the execution's scans all reject is {} too: their quals drop it, and a read
 * would cost a query and might raise on a table the query never named.  False
 * when the source does not show the node to this snapshot: no such row.
 *
 * Under row security on the node's source (pdb_external_restricted) the
 * existence is not opt-in: every MVCC read asks the source whether the row
 * is there, reading the key alone when no value is wanted, so a node the
 * policy hides is no row to a count, an id or a label test either.
 *
 * A graph's membership is a join above the scan, so a scan in one graph meets
 * every graph's nodes of its label.  When the execution's plan proves every
 * property-reading node scan reaches the output only through one graph's
 * membership test (pdb_tam_columns_scope_graph), a node of another graph that
 * is not a member of it keeps {} and its source is not read: the join drops
 * it, and its source may be one this role was never granted.  The row itself
 * is still returned.
 */
static bool
pdb_tam_node_external(const GsDeltaView *view, int64 node_id, TupleTableSlot *slot,
                      int source, PdbExtWindow *w, PdbGraphScanDesc *scan)
{
    int32   gid = DatumGetInt32(slot->tts_values[PDB_TAM_NODE_GRAPH_COL]);
    Snapshot snap;
    Jsonb  *props = NULL;
    char   *label;

    bool    values;
    bool    judged;

    if (!pdb_external_graph(gid))
        return true;
    slot->tts_values[PDB_TAM_NODE_PROPS_COL] = pdb_tam_empty_jsonb();
    slot->tts_isnull[PDB_TAM_NODE_PROPS_COL] = false;
    snap = graph_store_view_snapshot(view);
    if (snap == NULL || !IsMVCCSnapshot(snap))
        return true;
    label = TextDatumGetCString(slot->tts_values[1]);
    judged = pdb_external_restricted(gid, label);
    values = !pdb_external_values_withheld && source != PDB_SOURCE_NO &&
        (source != PDB_SOURCE_EXECUTION || pdb_tam_node_label_wanted(slot, label, snap));
    if (values && source == PDB_SOURCE_EXECUTION)
    {
        int32   scope = pdb_tam_columns_scope_graph(snap);

        if (scope > 0 && scope != gid)
        {
            values = pdb_tam_scope_member(slot, node_id, scope, snap);
            w = NULL;           /* another graph's node: read alone */
        }
    }
    if (!values && !judged)
        return true;
    if (w != NULL)
        props = pdb_tam_external_ahead(w, scan, gid, label, node_id, snap, values);
    else
        pdb_external_read(gid, label, &node_id, 1, snap, &props, values);
    if (props == NULL)
        return false;
    if (values)
        slot->tts_values[PDB_TAM_NODE_PROPS_COL] = PointerGetDatum(props);
    return true;
}

/* A version this transaction wrote, by the handle its write returned. */
static bool
pdb_tam_node_row_staged_impl(int64 handle, TupleTableSlot *slot)
{
    int64   nid = 0;
    char   *rec = NULL;
    uint32  reclen = 0;
    bool    ok;

    if (!graph_store_node_staged(handle, &nid, &rec, &reclen))
        return false;
    ExecClearTuple(slot);
    slot->tts_values[0] = Int64GetDatum(nid);
    slot->tts_isnull[0] = false;
    ok = pdb_tam_node_fill_record(slot, rec, reclen);
    pfree(rec);
    if (ok)
        pdb_tid_for_staged(&slot->tts_tid, handle);
    return ok;
}

static bool
pdb_tam_node_row_staged(const GsDeltaView *view, int64 handle, TupleTableSlot *slot,
                        int source)
{
    MemoryContext old = pdb_tam_row_enter();
    bool    ok = pdb_tam_node_row_staged_impl(handle, slot);

    if (ok)
        ok = pdb_tam_node_external(view, DatumGetInt64(slot->tts_values[0]), slot, source,
                                   NULL, NULL);
    pdb_tam_row_leave(old);
    return ok;
}

/* The node an address names, or 0: a staged address through its entry
 * (*handle set to it, else -1), a base address through the base's node
 * table, a plain delta address being the id itself. */
static int64
pdb_tam_node_tid_id(ItemPointer tid, int64 *handle)
{
    int64   nid = 0;

    *handle = -1;
    if (pdb_tid_is_staged(tid))
    {
        *handle = pdb_tid_staged_handle(tid);
        return graph_store_node_staged(*handle, &nid, NULL, NULL) ? nid : 0;
    }
    if (pdb_tid_is_registered(tid))
        return pdb_tid_registered_id(tid);      /* a large id outside the base */
    if (pdb_tid_tier(tid) == PDB_TID_TIER_BASE)
        return graph_store_node_id_at((int32) pdb_tid_index(tid));
    return pdb_tid_index(tid);
}

/* want_props false: the running execution reads no properties of this
 * relation's rows (tam_columns.c), so the column holds {} and the
 * assembly from the typed columns and the payload record is skipped. */
static bool
pdb_tam_node_row_impl(const GsDeltaView *view, int64 node_id, TupleTableSlot *slot,
                 bool want_props)
{
    const char *tname;
    char   *bytes;
    uint32  len;
    int32   idx = graph_store_node_index(node_id);
    Datum   labels[PDB_TAM_MAX_LABELS];
    int     nlabels = 0;
    char   *rec = NULL;
    uint32  reclen = 0;
    int64   handle;

    if (!graph_store_node_exists(view, node_id))
        return false;
    if (want_props)
        pdb_tam_node_props_read_count++;
    ExecClearTuple(slot);
    slot->tts_values[0] = Int64GetDatum(node_id);
    slot->tts_isnull[0] = false;

    /* A node the delta holds carries its whole row in one record; a base
     * node is assembled from the store's columns.  The delta wins. */
    if (graph_store_node_record(view, node_id, &rec, &reclen))
    {
        bool    ok = pdb_tam_node_fill_record(slot, rec, reclen);

        pfree(rec);
        if (ok)
        {
            if (graph_store_node_staged_last(view, node_id, &handle))
                pdb_tid_for_staged(&slot->tts_tid, handle);    /* this transaction's */
            else
                pdb_tam_node_tid(&slot->tts_tid, node_id, idx);
            return true;
        }
    }
    tname = idx >= 0 ? graph_store_node_type_name_at(idx) : NULL;
    slot->tts_values[1] = CStringGetTextDatum(tname ? tname : "");
    slot->tts_isnull[1] = false;
    if (want_props && graph_store_node_props(view, node_id, &bytes, &len))
    {
        void   *props = NULL;
        bool    wnull = true;
        float4  w = 0;

        graph_store_props_decode(bytes, len, &props, &wnull, &w);
        pfree(bytes);
        slot->tts_values[2] = props != NULL ? PointerGetDatum(props)
            : pdb_tam_empty_jsonb();
    }
    else
        slot->tts_values[2] = pdb_tam_empty_jsonb();
    slot->tts_isnull[2] = false;
    {
        /* The base's own sections: membership, timestamps and the labels
         * of a node whose labels are not exactly its type.  A section the
         * base lacks means every node takes the default. */
        int32   bgid = 1;
        bool    bindef = true;
        int64   bcreated = 0, bupdated = 0;
        uint8   btnulls = 3;
        const char *blabels[PDB_STORE_MAX_NODE_LABELS];
        int     blens[PDB_STORE_MAX_NODE_LABELS];
        int     bn, i;

        (void) graph_store_node_attrs(idx, &bgid, &bindef, &bcreated, &bupdated, &btnulls);
        slot->tts_values[3] = (Datum) 0;
        slot->tts_isnull[3] = true;         /* the embedding: its own table */
        slot->tts_values[4] = Int32GetDatum(bgid);
        slot->tts_isnull[4] = false;
        slot->tts_values[5] = TimestampGetDatum((Timestamp) bcreated);
        slot->tts_isnull[5] = (btnulls & 1) != 0;
        slot->tts_values[6] = TimestampGetDatum((Timestamp) bupdated);
        slot->tts_isnull[6] = (btnulls & 2) != 0;
        /* -1: the node keeps the rule, its labels being its type; else the
         * section's own list, which is empty for a node that has none. */
        bn = graph_store_node_labels_at(idx, blabels, blens, PDB_STORE_MAX_NODE_LABELS);
        if (bn >= 0)
        {
            for (i = 0; i < bn; i++)
                labels[i] = PointerGetDatum(cstring_to_text_with_len(blabels[i], blens[i]));
            nlabels = bn;
        }
        else
        {
            labels[0] = CStringGetTextDatum(tname ? tname : "");
            nlabels = 1;
        }
        slot->tts_values[7] = PointerGetDatum(
            construct_array(labels, nlabels, TEXTOID, -1, false, TYPALIGN_INT));
        slot->tts_isnull[7] = false;
        slot->tts_values[8] = BoolGetDatum(bindef);
        slot->tts_isnull[8] = false;
    }
    pdb_tam_node_tid(&slot->tts_tid, node_id, idx);
    return true;
}

static bool
pdb_tam_node_row(const GsDeltaView *view, int64 node_id, TupleTableSlot *slot,
                 bool want_props, int source)
{
    MemoryContext old = pdb_tam_row_enter();
    bool    ok = pdb_tam_node_row_impl(view, node_id, slot, want_props);

    if (ok)
        ok = pdb_tam_node_external(view, node_id, slot, source, NULL, NULL);
    pdb_tam_row_leave(old);
    return ok;
}

/* The row an index fetch produces. */
static bool
pdb_tam_node_row_fetch(PdbExtWindow *w, const GsDeltaView *view, int64 node_id,
                       TupleTableSlot *slot, bool want_props, int source)
{
    MemoryContext old = pdb_tam_row_enter();
    bool    ok = pdb_tam_node_row_impl(view, node_id, slot, want_props);

    if (ok)
        ok = pdb_tam_node_external(view, node_id, slot, source, w, NULL);
    pdb_tam_row_leave(old);
    return ok;
}

/* The row a serial scan of the node relation produces. */
static bool
pdb_tam_node_row_scan(PdbGraphScanDesc *scan, int64 node_id, TupleTableSlot *slot)
{
    MemoryContext old = pdb_tam_row_enter();
    bool    ok = pdb_tam_node_row_impl(scan->view, node_id, slot, scan->want_props);

    if (ok)
        ok = pdb_tam_node_external(scan->view, node_id, slot,
                                   scan->want_source ? PDB_SOURCE_EXECUTION : PDB_SOURCE_NO,
                                   &scan->ext, scan);
    pdb_tam_row_leave(old);
    return ok;
}

/* The by-id reads a Cypher fast path uses to take a hop's properties
 * without running SQL: the row builders an index fetch reaches
 * (pdb_tam_node_row, pdb_tam_payload_row), into virtual slots, under a
 * view of the caller's snapshot -- so a node's labels and properties and an
 * edge's properties are the values the SQL path's join reads, rows the
 * delta changed included.  The builders' row context resets, so each read
 * copies what it hands back. */
struct PdbTamPropsReader
{
    GsDeltaView    *view;
    Relation        nrel;
    Relation        prel;
    TupleTableSlot *nslot;
    TupleTableSlot *pslot;
};

/* The builders fill the columns by position: properties and node_labels
 * of pdb_nodes, properties of pdb_edge_payload. */
#define PDB_TAM_PAYLOAD_PROPS_COL 1

static bool
pdb_tam_col_named(TupleDesc desc, int col, const char *name)
{
    return col < desc->natts &&
        strcmp(NameStr(TupleDescAttr(desc, col)->attname), name) == 0;
}

/* Is pdb_nodes laid out as pdb_tam_fetch_node_row fills a row of it? */
bool
pdb_tam_node_row_layout_ok(TupleDesc desc)
{
    return pdb_tam_col_named(desc, PDB_TAM_NODE_PROPS_COL, "properties") &&
        pdb_tam_col_named(desc, PDB_TAM_NODE_GRAPH_COL, "graph_id") &&
        pdb_tam_col_named(desc, PDB_TAM_NODE_LABELS_COL, "node_labels") &&
        pdb_tam_col_named(desc, PDB_TAM_NODE_INDEFAULT_COL, "in_default");
}

/* Opens a reader under snapshot.  Returns NULL when the relations are not
 * laid out as the builders fill them. */
PdbTamPropsReader *
pdb_tam_props_reader_open(Snapshot snapshot)
{
    PdbTamPropsReader *r = palloc0(sizeof(PdbTamPropsReader));

    r->nrel = table_open(pdb_relid("pdb_nodes"), AccessShareLock);
    r->prel = table_open(pdb_relid("pdb_edge_payload"), AccessShareLock);
    if (!pdb_tam_col_named(RelationGetDescr(r->nrel), PDB_TAM_NODE_PROPS_COL, "properties") ||
        !pdb_tam_col_named(RelationGetDescr(r->nrel), PDB_TAM_NODE_LABELS_COL, "node_labels") ||
        !pdb_tam_col_named(RelationGetDescr(r->prel), PDB_TAM_PAYLOAD_PROPS_COL, "properties"))
    {
        table_close(r->nrel, AccessShareLock);
        table_close(r->prel, AccessShareLock);
        pfree(r);
        return NULL;
    }
    r->nslot = MakeSingleTupleTableSlot(RelationGetDescr(r->nrel), &TTSOpsVirtual);
    r->pslot = MakeSingleTupleTableSlot(RelationGetDescr(r->prel), &TTSOpsVirtual);
    r->view = graph_store_delta_view_open(snapshot);
    return r;
}

void
pdb_tam_props_reader_close(PdbTamPropsReader *r)
{
    if (r == NULL)
        return;
    graph_store_delta_view_close(r->view);
    ExecDropSingleTupleTableSlot(r->nslot);
    ExecDropSingleTupleTableSlot(r->pslot);
    table_close(r->nrel, AccessShareLock);
    table_close(r->prel, AccessShareLock);
    pfree(r);
}

/* A node's labels joined by ',' (as array_to_string joins them: a null
 * element skipped) and its properties, palloc'd in the caller's context;
 * false when the node has no row under the view. */
bool
pdb_tam_props_reader_node(PdbTamPropsReader *r, int64 node_id,
                          char **labels_csv, Jsonb **props)
{
    StringInfoData buf;
    Datum   ld;

    if (!pdb_tam_node_row(r->view, node_id, r->nslot, true, PDB_SOURCE_READER))
        return false;
    initStringInfo(&buf);
    ld = r->nslot->tts_values[PDB_TAM_NODE_LABELS_COL];
    if (!r->nslot->tts_isnull[PDB_TAM_NODE_LABELS_COL])
    {
        Datum  *elems;
        bool   *nulls;
        int     n, i;
        bool    first = true;

        deconstruct_array(DatumGetArrayTypeP(ld), TEXTOID, -1, false, TYPALIGN_INT,
                          &elems, &nulls, &n);
        for (i = 0; i < n; i++)
        {
            if (nulls[i])
                continue;
            if (!first)
                appendStringInfoChar(&buf, ',');
            appendBinaryStringInfo(&buf, VARDATA_ANY(DatumGetPointer(elems[i])),
                                   VARSIZE_ANY_EXHDR(DatumGetPointer(elems[i])));
            first = false;
        }
    }
    *labels_csv = buf.data;
    *props = r->nslot->tts_isnull[PDB_TAM_NODE_PROPS_COL] ? NULL
        : DatumGetJsonbPCopy(r->nslot->tts_values[PDB_TAM_NODE_PROPS_COL]);
    return true;
}

/* A node's labels (a text[] or NULL), its graph, its default-graph bit and
 * its properties (NULL: none), copied into the caller's context; false when
 * the node has no row under the view.  These are what a uniqueness key is
 * computed from, for the check of uniqueness constraints at commit. */
bool
pdb_tam_props_reader_node_state(PdbTamPropsReader *r, int64 node_id, ArrayType **labels,
                                int32 *graph_id, bool *in_default, Jsonb **props)
{
    TupleTableSlot *s = r->nslot;

    if (!pdb_tam_node_row(r->view, node_id, s, true, PDB_SOURCE_NO))
        return false;
    *labels = s->tts_isnull[PDB_TAM_NODE_LABELS_COL] ? NULL
        : DatumGetArrayTypePCopy(s->tts_values[PDB_TAM_NODE_LABELS_COL]);
    *graph_id = s->tts_isnull[PDB_TAM_NODE_GRAPH_COL] ? 1
        : DatumGetInt32(s->tts_values[PDB_TAM_NODE_GRAPH_COL]);
    *in_default = s->tts_isnull[PDB_TAM_NODE_INDEFAULT_COL] ? true
        : DatumGetBool(s->tts_values[PDB_TAM_NODE_INDEFAULT_COL]);
    *props = s->tts_isnull[PDB_TAM_NODE_PROPS_COL] ? NULL
        : DatumGetJsonbPCopy(s->tts_values[PDB_TAM_NODE_PROPS_COL]);
    return true;
}

/* Session-local: the node rows read with a key list, as a hop reads them
 * when only some of the node's property keys are used above it. */
static int64 pdb_tam_keyed_node_read_count = 0;

int64
pdb_tam_keyed_node_reads(void)
{
    return pdb_tam_keyed_node_read_count;
}

/* A node's labels and its properties restricted to keys -- what
 * pdb_tam_props_reader_node gives, restricted -- when nothing above the
 * hop reads any other key.  A node the delta holds whole takes the whole
 * reader, restricted; a base node's labels are the row builder's base
 * branch's, and its properties are built from the keys alone
 * (graph_store_node_props_keys), the attributes nothing reads skipped. */
bool
pdb_tam_props_reader_node_keys(PdbTamPropsReader *r, int64 node_id,
                               const char *const *keys, int nkeys,
                               char **labels_csv, Jsonb **props)
{
    char       *rec = NULL;
    uint32      reclen = 0;
    int32       idx;
    const char *tname;
    const char *blabels[PDB_STORE_MAX_NODE_LABELS];
    int         blens[PDB_STORE_MAX_NODE_LABELS];
    int         bn, i;
    StringInfoData buf;

    if (!graph_store_node_exists(r->view, node_id))
        return false;
    if (graph_store_node_record(r->view, node_id, &rec, &reclen))
    {
        Jsonb  *whole;

        pfree(rec);
        if (!pdb_tam_props_reader_node(r, node_id, labels_csv, &whole))
            return false;
        *props = graph_store_jsonb_restrict(whole, keys, nkeys);
        return true;
    }
    idx = graph_store_node_index(node_id);
    if (idx >= 0 && pdb_external_any())
    {
        int32   gid = 1;
        bool    indef = true;
        int64   c = 0, u = 0;
        uint8   tn = 3;

        (void) graph_store_node_attrs(idx, &gid, &indef, &c, &u, &tn);
        if (pdb_external_graph(gid))
        {
            Jsonb  *whole;

            if (!pdb_tam_props_reader_node(r, node_id, labels_csv, &whole))
                return false;
            *props = graph_store_jsonb_restrict(whole, keys, nkeys);
            return true;
        }
    }
    /* Count a node row built with some of its properties, as the whole
     * reader's rows are counted. */
    pdb_tam_node_props_read_count++;
    pdb_tam_keyed_node_read_count++;
    tname = idx >= 0 ? graph_store_node_type_name_at(idx) : NULL;
    initStringInfo(&buf);
    bn = graph_store_node_labels_at(idx, blabels, blens, PDB_STORE_MAX_NODE_LABELS);
    if (bn >= 0)
    {
        for (i = 0; i < bn; i++)
        {
            if (i > 0)
                appendStringInfoChar(&buf, ',');
            appendBinaryStringInfo(&buf, blabels[i], blens[i]);
        }
    }
    else if (tname != NULL)
        appendStringInfoString(&buf, tname);
    *labels_csv = buf.data;
    *props = graph_store_node_props_keys(r->view, node_id, keys, nkeys);
    return true;
}

/*
 * For a reader by id, outside a scan's row: true when node_id belongs to a
 * topology graph, with *props its container under the active snapshot, in
 * the caller's context, or NULL when the source does not show it.
 */
bool
pdb_tam_external_node(int64 node_id, Jsonb **props)
{
    PdbTamPropsReader *r;
    bool    external = false;

    if (!ActiveSnapshotSet())
        return false;
    r = pdb_tam_props_reader_open(GetActiveSnapshot());
    if (r == NULL)
        return false;
    if (!pdb_tam_node_row(r->view, node_id, r->nslot, false, PDB_SOURCE_NO))
    {
        /* Under a policy on a source, a node the policy hides is no row
         * here; it must not then be read from the store as a node of its
         * own, so it answers as a topology node with nothing to show. */
        if (pdb_topology_restricts())
        {
            external = true;
            *props = NULL;
        }
    }
    else if (pdb_external_graph(DatumGetInt32(r->nslot->tts_values[PDB_TAM_NODE_GRAPH_COL])))
    {
        external = true;
        *props = NULL;
        if (pdb_tam_node_row(r->view, node_id, r->nslot, true, PDB_SOURCE_READER))
            *props = DatumGetJsonbPCopy(r->nslot->tts_values[PDB_TAM_NODE_PROPS_COL]);
    }
    pdb_tam_props_reader_close(r);
    return external;
}

/* An edge's payload properties, palloc'd in the caller's context; false
 * when the edge has no payload row under the view (the SQL path's
 * COALESCE(properties, '{}')).  The caller read the edge from the view's
 * own adjacency, so the edge is live under it: the payload row's check
 * that a committed edge still exists (graph_store_edge_owner_by_id) would
 * pass, and is skipped -- otherwise this is pdb_tam_payload_row_impl. */
bool
pdb_tam_props_reader_edge(PdbTamPropsReader *r, int64 edge_id, Jsonb **props)
{
    MemoryContext old = pdb_tam_row_enter();
    char   *bytes;
    uint32  len;
    bool    ok = graph_store_edge_props(r->view, edge_id, &bytes, &len);

    if (ok)
    {
        pdb_tam_fill_payload_slot(r->pslot, edge_id, bytes, len);
        pfree(bytes);
    }
    pdb_tam_row_leave(old);
    if (!ok)
        return false;
    *props = r->pslot->tts_isnull[PDB_TAM_PAYLOAD_PROPS_COL] ? NULL
        : DatumGetJsonbPCopy(r->pslot->tts_values[PDB_TAM_PAYLOAD_PROPS_COL]);
    return true;
}

/*
 * A node row, and an edge's payload row, by id: what a scan of the table
 * under view returns for it, for a reader outside the executor.  The
 * Cypher executor's native evaluation of a chain of hops fetches the
 * properties of the rows it kept this way rather than through a query.
 * Neither checks privileges or row security, so a caller
 * reads directly only when it may select the table and no policy applies
 * to it.  The row is built in the shared row context: it stays valid until
 * the next row is built, and the caller copies what it keeps.
 */
bool
pdb_tam_fetch_node_row(const GsDeltaView *view, int64 node_id, TupleTableSlot *slot)
{
    graph_store_pin();
    return pdb_tam_node_row(view, node_id, slot, true, PDB_SOURCE_READER);
}

bool
pdb_tam_fetch_payload_row(const GsDeltaView *view, int64 edge_id, TupleTableSlot *slot)
{
    graph_store_pin();
    return pdb_tam_payload_row(view, edge_id, slot);
}

/* The payload row of an edge the caller walked under view: the row
 * pdb_tam_fetch_payload_row returns for it, without the existence check
 * that row makes -- an edge in the view's adjacency has its owner -- as
 * pdb_tam_props_reader_edge reads one.  False when it has no payload. */
bool
pdb_tam_fetch_walked_payload_row(const GsDeltaView *view, int64 edge_id,
                                 TupleTableSlot *slot)
{
    MemoryContext old;
    char   *bytes;
    uint32  len;
    bool    ok;

    graph_store_pin();
    old = pdb_tam_row_enter();
    ok = graph_store_edge_props(view, edge_id, &bytes, &len);
    if (ok)
    {
        pdb_tam_fill_payload_slot(slot, edge_id, bytes, len);
        pfree(bytes);
    }
    pdb_tam_row_leave(old);
    return ok;
}

/*
 * A node's lock.  A store row has no header to record a locker in, so, as
 * for an edge (pdb_tam_edge_locktag), the lock object is a transaction-
 * scoped advisory lock on a stripe of the id -- field4 PDB_NODE_LOCK_FIELD,
 * apart from the edge family and the SQL advisory locks.  Unlike the edge's
 * two strengths, a node keeps the heap's four apart, mapped the way the heap
 * maps them onto its own tuple locks: a foreign-key check's KEY SHARE must
 * not wait for an UPDATE that leaves the key alone, and a node update never
 * changes the key.  An INSERT takes the KEY SHARE strength: it waits for
 * a delete, and two inserts of one id are ordered by the store's identity
 * check at commit, not here (pdb_tam_tuple_insert).
 * PDB_NODE_LOCK_STRIPES stripes (plexaridb.h): a transaction that writes any
 * number of nodes holds at most that many lock-table entries, beside the
 * edge family's PDB_EDGE_LOCK_STRIPES.
 */

static LOCKMODE
pdb_tam_node_lockmode(LockTupleMode mode)
{
    switch (mode)
    {
        case LockTupleKeyShare:
            return AccessShareLock;
        case LockTupleShare:
            return RowShareLock;
        case LockTupleNoKeyExclusive:
            return ExclusiveLock;
        case LockTupleExclusive:
            break;
    }
    return AccessExclusiveLock;
}

/*
 * The stripes this subtransaction took at AccessShareLock: a second take
 * of one only counts it again in the local lock table, so a bulk insert
 * asks once a stripe.  Nothing releases a stripe before the transaction
 * ends but a subtransaction's abort, so the record holds for one
 * (transaction, subtransaction) and is dropped when either differs.
 */
#if PG_VERSION_NUM >= 170000
#define PDB_TAM_MY_LXID (MyProc->vxid.lxid)
#else
#define PDB_TAM_MY_LXID (MyProc->lxid)
#endif
static uint64 pdb_node_stripes_shared[PDB_NODE_LOCK_STRIPES / 64];
static LocalTransactionId pdb_node_stripes_lxid = InvalidLocalTransactionId;
static SubTransactionId pdb_node_stripes_subid = InvalidSubTransactionId;

/* Take the node's lock; false only when SKIP LOCKED finds it held. */
static bool
pdb_tam_node_lock(Relation rel, int64 node_id, LOCKMODE lm, LockWaitPolicy policy)
{
    LOCKTAG tag;
    uint32  stripe = (uint32) (((uint64) node_id) % PDB_NODE_LOCK_STRIPES);

    SET_LOCKTAG_ADVISORY(tag, MyDatabaseId, 0, stripe, PDB_NODE_LOCK_FIELD);
    if (policy == LockWaitBlock && lm == AccessShareLock)
    {
        uint64  bit = UINT64CONST(1) << (stripe % 64);

        if (pdb_node_stripes_lxid != PDB_TAM_MY_LXID ||
            pdb_node_stripes_subid != GetCurrentSubTransactionId())
        {
            memset(pdb_node_stripes_shared, 0, sizeof(pdb_node_stripes_shared));
            pdb_node_stripes_lxid = PDB_TAM_MY_LXID;
            pdb_node_stripes_subid = GetCurrentSubTransactionId();
        }
        if (pdb_node_stripes_shared[stripe / 64] & bit)
            return true;
        (void) LockAcquire(&tag, lm, false, false);
        pdb_node_stripes_shared[stripe / 64] |= bit;
        return true;
    }
    if (policy == LockWaitBlock)
    {
        (void) LockAcquire(&tag, lm, false, false);
        return true;
    }
    if (LockAcquire(&tag, lm, false, true) != LOCKACQUIRE_NOT_AVAIL)
        return true;
    if (policy == LockWaitSkip)
        return false;
    ereport(ERROR,
            (errcode(ERRCODE_LOCK_NOT_AVAILABLE),
             errmsg("could not obtain lock on row in relation \"%s\"",
                    RelationGetRelationName(rel))));
    return false;                   /* keep the compiler quiet */
}

/*
 * A node insert's mark: a transaction-scoped advisory lock on the exact id
 * (PDB_NODE_INSERT_LOCK_FIELD, the id's two halves), ExclusiveLock, so a
 * second insert of the id waits for the first transaction to end and then
 * finds the node -- the wait a unique index's check makes, which the
 * upserts and MERGE rely on to update or match what the first inserted.
 * Inserts of different ids never meet on it.  A transaction keeps at most
 * PDB_NODE_INSERT_MARKS of them, so a bulk load does not fill the shared
 * lock table; past that an insert still waits for a mark another holds
 * (pdb_lock_mark), and two unmarked inserts of one id
 * are refused at the second commit by the store's identity check
 * (graph_store_node_id_held).
 */
#define PDB_NODE_INSERT_MARKS  256

static void
pdb_tam_node_insert_mark(int64 node_id)
{
    LOCKTAG         tag;

    SET_LOCKTAG_ADVISORY(tag, MyDatabaseId,
                         (uint32) (((uint64) node_id) >> 32),
                         (uint32) ((uint64) node_id & 0xFFFFFFFF),
                         PDB_NODE_INSERT_LOCK_FIELD);
    pdb_tam_register_xact_callbacks();  /* the count ends with the transaction */
    pdb_lock_mark(&tag, &pdb_node_marks, PDB_NODE_INSERT_MARKS);
}

/*
 * A payload's mark: the node insert's mark, on the exact relationship id
 * under a field of its own (PDB_PAYLOAD_INSERT_LOCK_FIELD).  A payload
 * insert takes it, so a second insert of the id waits for the first
 * transaction to end and then finds its payload, as a primary key's check
 * waits; a payload delete takes it too, so an insert after another
 * transaction's delete waits for that one, and succeeds when it commits.
 * Capped as the node marks are: past the cap a mark is not kept, so an
 * insert still waits for a transaction holding the id's mark, but of two
 * inserts both past their caps neither waits, and whichever commits
 * second refuses (graph_store_payload_held, the commit's identity check).
 * The mark always waits, NOWAIT or not: a delete reaches it holding the
 * relationship's write lock, which every other holder of the mark that
 * deletes holds first, so a NOWAIT delete has refused before it.
 */
static void
pdb_tam_payload_mark(int64 edge_id)
{
    LOCKTAG         tag;

    SET_LOCKTAG_ADVISORY(tag, MyDatabaseId,
                         (uint32) (((uint64) edge_id) >> 32),
                         (uint32) ((uint64) edge_id & 0xFFFFFFFF),
                         PDB_PAYLOAD_INSERT_LOCK_FIELD);
    pdb_tam_register_xact_callbacks();  /* the count ends with the transaction */
    pdb_lock_mark(&tag, &pdb_payload_marks, PDB_NODE_INSERT_MARKS);
}

/*
 * The probe the endpoint triggers (the foreign keys of the edge tables onto
 * pdb_nodes, at the end of this file) make for a row that names a node: the
 * node's lock at KEY SHARE, as a foreign key's probe locks the referenced
 * row, so a delete of the node waits for this transaction; then whether the
 * node exists in the latest committed state or among this transaction's
 * own writes, the question the node insert's duplicate check asks.  It
 * reads the store directly, because an SPI query per key would cost a
 * planned statement for every row checked.
 */
static bool
pdb_tam_node_named_exists(Relation rel, int64 node_id)
{
    GsDeltaView *view;
    bool         exists;

    (void) pdb_tam_node_lock(rel, node_id, AccessShareLock, LockWaitBlock);
    (void) graph_store_ensure_loaded();
    graph_store_pin();
    view = graph_store_delta_view_open(SnapshotAny);
    exists = graph_store_node_exists(view, node_id);
    graph_store_delta_view_close(view);
    return exists;
}

/* Checks one endpoint, raising the foreign key's own error when the node
 * is missing. */
static void
pdb_tam_endpoint_check(Relation rel, int64 node_id, const char *column,
                       const char *key)
{
    if (!pdb_tam_node_named_exists(rel, node_id))
        ereport(ERROR,
                (errcode(ERRCODE_FOREIGN_KEY_VIOLATION),
                 errmsg("insert or update on table \"%s\" violates foreign key constraint \"%s\"",
                        RelationGetRelationName(rel), key),
                 errdetail("Key (%s)=(%lld) is not present in table \"pdb_nodes\".",
                           column, (long long) node_id)));
}

/*
 * Is node_id one of the session's tenant's nodes?  For the relationship
 * guard (edge_tenant_guard.c).  The node's lock at SHARE first, as Cypher's
 * write locks an endpoint, so a concurrent change of the node waits; then
 * the latest committed state and this transaction's own writes, read from
 * the store directly as the endpoint keys' probe reads -- no policy and no
 * privilege filters it, so it answers what is stored, not what the role
 * sees.  False when the node does not exist (a deferred or missing
 * endpoint) or its tenant_id is another tenant's, not a string, or absent.
 * slot is a virtual slot of nrel's descriptor (pdb_nodes).
 */
bool
pdb_tam_node_of_tenant(Relation nrel, TupleTableSlot *slot, int64 node_id)
{
    GsDeltaView *view;
    bool         ok = false;

    (void) pdb_tam_node_lock(nrel, node_id, RowShareLock, LockWaitBlock);
    (void) graph_store_ensure_loaded();
    graph_store_pin();
    view = graph_store_delta_view_open(SnapshotAny);
    if (pdb_tam_node_row(view, node_id, slot, true, PDB_SOURCE_NO) &&
        !slot->tts_isnull[PDB_TAM_NODE_PROPS_COL])
        ok = pdb_tenant_props_carry(DatumGetJsonbP(slot->tts_values[PDB_TAM_NODE_PROPS_COL]));
    graph_store_delta_view_close(view);
    return ok;
}

/*
 * Whose is node_id, for the membership guard (membership_guard.c): one read
 * under the node's SHARE lock, as pdb_tam_node_of_tenant reads it, giving
 * one of three answers -- the node does not exist, own(properties) holds
 * (the session's tenant or user), or it is another's (own fails, or the
 * node has no properties).  The lock comes first, so a concurrent change
 * or delete of the node waits for this transaction and the answer holds to
 * its end; the read is the latest committed state and this transaction's
 * own writes, from the store directly.
 */
int
pdb_tam_node_owner_state(Relation nrel, TupleTableSlot *slot, int64 node_id,
                         bool (*own) (Jsonb *props))
{
    GsDeltaView *view;
    int          state = PDB_NODE_MISSING;

    (void) pdb_tam_node_lock(nrel, node_id, RowShareLock, LockWaitBlock);
    (void) graph_store_ensure_loaded();
    graph_store_pin();
    view = graph_store_delta_view_open(SnapshotAny);
    if (pdb_tam_node_row(view, node_id, slot, true, PDB_SOURCE_NO))
        state = (!slot->tts_isnull[PDB_TAM_NODE_PROPS_COL] &&
                 own(DatumGetJsonbP(slot->tts_values[PDB_TAM_NODE_PROPS_COL])))
            ? PDB_NODE_OWN : PDB_NODE_OTHER;
    graph_store_delta_view_close(view);
    return state;
}

/*
 * A relationship's endpoints by its id, as the access method resolves the
 * row (pdb_tam_edge_live's order): a live row outside the base, then a base
 * entry the view has neither deleted nor moved, normalised by direction.
 * Under the latest committed state and this transaction's own writes, read
 * from the store directly.  False when the edge is not live.
 */
bool
pdb_tam_edge_endpoints(int64 edge_id, int64 *from_node, int64 *to_node)
{
    GsDeltaView *view;
    GsRow        row;
    int64        owner, pos, nbr, eid;
    int16        type;
    int8         dir;
    bool         found = false;

    (void) graph_store_ensure_loaded();
    graph_store_pin();
    view = graph_store_delta_view_open(SnapshotAny);
    if (graph_store_view_row_by_edge_id(view, edge_id, &owner, &row))
    {
        *from_node = owner;
        *to_node = row.nbr;
        found = true;
    }
    else if (graph_store_edge_index_lookup(edge_id, &pos) &&
             !graph_store_view_touches_edge(view, edge_id) &&
             graph_store_entry_at(pos, &owner, &nbr, &type, &eid, &dir))
    {
        *from_node = dir == 0 ? owner : nbr;
        *to_node = dir == 0 ? nbr : owner;
        found = true;
    }
    graph_store_delta_view_close(view);
    return found;
}

/*
 * A relationship's properties by its id, as a read under the active
 * snapshot sees the payload row (pdb_tam_payload_row's rule: a version this
 * transaction staged, or a committed one whose edge is live), read from the
 * store directly: no policy and no privilege filters it.  For the
 * row-security helpers that answer only about the caller's own setting
 * (pdb_edge_creator_admits, tenant_guard.c).  NULL when the edge has no
 * payload.  Allocated in the caller's context.  A parallel worker does not
 * see the leader's staged versions; it reads the committed ones.
 */
Jsonb *
pdb_tam_edge_props_by_id(int64 edge_id)
{
    GsDeltaView *view;
    char       *bytes;
    uint32      len;
    int64       owner, handle;
    void       *props = NULL;
    bool        wnull;
    float4      w;

    (void) graph_store_ensure_loaded();
    graph_store_pin();
    view = graph_store_delta_view_open(GetActiveSnapshot());
    if (graph_store_edge_props(view, edge_id, &bytes, &len))
    {
        if (graph_store_edge_props_staged_last(view, edge_id, &handle) ||
            graph_store_edge_owner_by_id(view, edge_id, &owner))
            graph_store_props_decode(bytes, len, &props, &wnull, &w);
        pfree(bytes);
    }
    graph_store_delta_view_close(view);
    return (Jsonb *) props;
}

static void
pdb_tam_node_traversed_add(int64 node_id)
{
    pdb_tam_register_xact_callbacks();
    if (pdb_node_traversed == NULL)
    {
        HASHCTL ctl;

        memset(&ctl, 0, sizeof(ctl));
        ctl.keysize = sizeof(int64);
        ctl.entrysize = sizeof(int64);
        ctl.hcxt = TopTransactionContext;
        pdb_node_traversed = hash_create("pdb_graph_am traversed nodes", 16, &ctl,
                                         HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    }
    (void) hash_search(pdb_node_traversed, &node_id, HASH_ENTER, NULL);
}

/*
 * Has a transaction the caller's snapshot does not see committed a change to
 * this node?  Asked with the node's lock held, so nothing is in flight, and
 * answered the way a heap answers: TM_Updated or TM_Deleted, which READ
 * COMMITTED follows (it locks the latest version and re-evaluates the
 * statement against it) and REPEATABLE READ raises as a serialization
 * failure.  TM_Ok when not, or when the executor already holds the latest
 * version (pdb_node_traversed).
 */
static TM_Result
pdb_tam_node_recheck(int64 node_id, Snapshot snapshot, ItemPointer tid,
                     TM_FailureData *tmfd)
{
    GsDeltaView *view;
    bool    changed, exists = false;

    if (snapshot == NULL || !IsMVCCSnapshot(snapshot) ||
        (pdb_node_traversed != NULL &&
         hash_search(pdb_node_traversed, &node_id, HASH_FIND, NULL) != NULL))
        return TM_Ok;
    /* every committed entry: the latest state, for a node whose lock is held */
    view = graph_store_delta_view_open(SnapshotAny);
    changed = graph_store_view_node_changed_since(view, node_id, snapshot);
    if (changed)
        exists = graph_store_node_exists(view, node_id);
    graph_store_delta_view_close(view);
    if (!changed)
        return TM_Ok;
    memset(tmfd, 0, sizeof(*tmfd));
    tmfd->ctid = *tid;
    tmfd->xmax = InvalidTransactionId;      /* the store records no deleter */
    tmfd->cmax = InvalidCommandId;
    return exists ? TM_Updated : TM_Deleted;
}

/*
 * The row's labels for the store: at most PDB_TAM_MAX_LABELS, none NULL.
 * Both are refused rather than trimmed -- a heap stores what it is given,
 * and a label dropped on the way in is a node MATCH cannot find by it, with
 * no error to say why.  A NULL array is no labels.
 */
#define PDB_TAM_LABELS_MEMO_MAX 256

static int
pdb_tam_node_labels(TupleTableSlot *slot, const char **labels)
{
    /* The last array's labels, by its bytes: a bulk insert's rows mostly
     * carry one array, and each would deconstruct it.  The strings live in
     * TopMemoryContext; the store copies what it keeps. */
    static char memo_bytes[PDB_TAM_LABELS_MEMO_MAX];
    static Size memo_len = 0;
    static int  memo_n = -1;
    static char *memo_labels[PDB_TAM_MAX_LABELS];
    struct varlena *raw;
    Size        rawlen = 0;
    bool        memo_ok;
    Datum  *elems;
    bool   *nulls;
    int     n = 0, i;

    if (slot->tts_isnull[7])
        return 0;
    raw = (struct varlena *) DatumGetPointer(slot->tts_values[7]);
    memo_ok = !VARATT_IS_EXTENDED(raw) || VARATT_IS_SHORT(raw);
    if (memo_ok)
        rawlen = VARSIZE_ANY_EXHDR(raw);
    memo_ok = memo_ok && rawlen <= PDB_TAM_LABELS_MEMO_MAX;
    if (memo_ok && memo_n >= 0 && memo_len == rawlen &&
        memcmp(memo_bytes, VARDATA_ANY(raw), rawlen) == 0)
    {
        for (i = 0; i < memo_n; i++)
            labels[i] = memo_labels[i];
        return memo_n;
    }
    deconstruct_array(DatumGetArrayTypeP(slot->tts_values[7]), TEXTOID, -1, false,
                      TYPALIGN_INT, &elems, &nulls, &n);
    if (n > PDB_TAM_MAX_LABELS)
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("pdb_graph_am: a node carries at most %d labels", PDB_TAM_MAX_LABELS),
                 errdetail("The row has %d.", n)));
    for (i = 0; i < n; i++)
    {
        if (nulls[i])
            ereport(ERROR,
                    (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                     errmsg("pdb_graph_am: a node's labels cannot include NULL")));
        labels[i] = TextDatumGetCString(elems[i]);
    }
    if (memo_ok)
    {
        for (i = 0; i < memo_n; i++)
            pfree(memo_labels[i]);
        memo_n = -1;
        for (i = 0; i < n; i++)
            memo_labels[i] = MemoryContextStrdup(TopMemoryContext, labels[i]);
        memcpy(memo_bytes, VARDATA_ANY(raw), rawlen);
        memo_len = rawlen;
        memo_n = n;
    }
    return n;
}

static bool
pdb_tam_rel_is_payload(Relation rel)
{
    TupleDesc   td = RelationGetDescr(rel);
    int         i;

    if (td->natts != PDB_TAM_PAYLOAD_NATTS)
        return false;
    for (i = 0; i < PDB_TAM_PAYLOAD_NATTS; i++)
        if (TupleDescAttr(td, i)->atttypid != pdb_tam_payload_types[i])
            return false;
    return true;
}

/* The extension's own relation of each kind, by OID: the relation its
 * schema holds under the name, probed every call (plexaridb.h). */
int
pdb_store_relid_identity(Oid relid)
{
    if (!OidIsValid(relid))
        return PDB_TAM_KIND_NONE;
    if (relid == pdb_relid("pdb_edges_topology"))
        return PDB_TAM_KIND_TOPOLOGY;
    if (relid == pdb_relid("pdb_nodes"))
        return PDB_TAM_KIND_NODE;
    if (relid == pdb_relid("pdb_edge_payload"))
        return PDB_TAM_KIND_PAYLOAD;
    return PDB_TAM_KIND_NONE;
}

/*
 * A relation's kind, kept on its relcache entry (rd_amcache) for a relation
 * this access method serves, so the catalog is not asked on every fetch,
 * lock and insert.  The entry's cache is freed by any relcache
 * invalidation of the relation -- a rename, a schema or access method
 * change, a column change, its drop -- so it holds what the probe would
 * answer: the identity can change only by such an event on the relation
 * itself (a table renamed aside is invalidated, and the one created in its
 * place is a new entry).  Only a relation whose table routine is this
 * one's is written: another access method's cache is its own.
 * shape_ok: pdb_tam_check_shape passed for the kind.
 */
#define PDB_TAM_REL_CACHE_MAGIC 0x50544b43      /* "PTKC" */

typedef struct PdbTamRelCache
{
    uint32      magic;
    int         kind;
    bool        shape_ok;
} PdbTamRelCache;

static const TableAmRoutine pdb_graph_am_methods;

static PdbTamRelCache *
pdb_tam_rel_cache(Relation rel)
{
    PdbTamRelCache *c;

    if (!plexaridb_tam_relation_cache || rel->rd_tableam != &pdb_graph_am_methods ||
        rel->rd_amcache == NULL)
        return NULL;
    c = (PdbTamRelCache *) rel->rd_amcache;
    return c->magic == PDB_TAM_REL_CACHE_MAGIC ? c : NULL;
}

static void
pdb_tam_rel_cache_set(Relation rel, int kind)
{
    PdbTamRelCache *c;

    if (!plexaridb_tam_relation_cache || rel->rd_tableam != &pdb_graph_am_methods)
        return;
    if (rel->rd_amcache == NULL)
        rel->rd_amcache = MemoryContextAllocZero(CacheMemoryContext, sizeof(PdbTamRelCache));
    else if (((PdbTamRelCache *) rel->rd_amcache)->magic != PDB_TAM_REL_CACHE_MAGIC)
        return;                 /* not this access method's to write */
    c = (PdbTamRelCache *) rel->rd_amcache;
    c->magic = PDB_TAM_REL_CACHE_MAGIC;
    c->kind = kind;
    c->shape_ok = false;
}

/* The graph access method's OID, looked up every call: a DROP and CREATE
 * EXTENSION gives it a new one. */
static Oid
pdb_graph_am_oid(void)
{
    return get_table_am_oid("pdb_graph_am", true);
}

/* The extension's own relation of a kind, on the graph access method. */
int
pdb_store_relation_kind(Relation rel)
{
    Oid         am;
    PdbTamRelCache *c;
    int         kind;

    if (rel == NULL)
        return PDB_TAM_KIND_NONE;
    c = pdb_tam_rel_cache(rel);
    if (c != NULL)
        return c->kind;
    am = pdb_graph_am_oid();
    if (!OidIsValid(am) || rel->rd_rel->relam != am)
        return PDB_TAM_KIND_NONE;
    kind = pdb_store_relid_identity(RelationGetRelid(rel));
    pdb_tam_rel_cache_set(rel, kind);
    return kind;
}

/* The same for a relation known by its OID, its access method read from
 * the catalog. */
int
pdb_store_relid_kind(Oid relid)
{
    Oid         am = pdb_graph_am_oid();
    HeapTuple   tp;
    Oid         relam;

    if (!OidIsValid(relid) || !OidIsValid(am))
        return PDB_TAM_KIND_NONE;
    tp = SearchSysCache1(RELOID, ObjectIdGetDatum(relid));
    if (!HeapTupleIsValid(tp))
        return PDB_TAM_KIND_NONE;
    relam = ((Form_pg_class) GETSTRUCT(tp))->relam;
    ReleaseSysCache(tp);
    return relam == am ? pdb_store_relid_identity(relid) : PDB_TAM_KIND_NONE;
}

/* The extension's own table holds its kind's columns: the access method
 * writes those types into the slot directly, so a table whose columns
 * were altered would be a wrong answer or a crash rather than a cast. */
static void
pdb_tam_check_shape(Relation rel, int kind)
{
    bool        ok;

    if (kind == PDB_TAM_KIND_NODE)
        ok = pdb_tam_rel_is_node(rel);
    else if (kind == PDB_TAM_KIND_PAYLOAD)
        ok = pdb_tam_rel_is_payload(rel);
    else
    {
        TupleDesc   td = RelationGetDescr(rel);
        int         i;

        ok = td->natts == PDB_TAM_NATTS;
        for (i = 0; ok && i < PDB_TAM_NATTS; i++)
            if (TupleDescAttr(td, i)->atttypid != pdb_tam_types[i])
                ok = false;
    }
    if (!ok)
        ereport(ERROR,
                (errcode(ERRCODE_DATATYPE_MISMATCH),
                 errmsg("pdb_graph_am: table \"%s\" no longer has its columns",
                        RelationGetRelationName(rel)),
                 errdetail("The access method writes the extension's column types into "
                           "the tuple slot directly.")));
}

/*
 * The kind of a relation the access method is asked to serve, or an ERROR:
 * the store is the extension's graph, read and written only through the
 * extension's own tables, where their grants, row security and triggers
 * apply.  Every entry that reads or writes the store asks this first.
 */
int
pdb_store_relation_require(Relation rel, const char *what)
{
    int         kind = pdb_store_relation_kind(rel);
    PdbTamRelCache *c;

    if (kind != PDB_TAM_KIND_NONE && (c = pdb_tam_rel_cache(rel)) != NULL && c->shape_ok)
        return kind;
    if (kind == PDB_TAM_KIND_NONE)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("pdb_graph_am serves only the extension's own tables: \"%s.%s\" is not one of them",
                        get_namespace_name(RelationGetNamespace(rel)),
                        RelationGetRelationName(rel)),
                 errdetail("%s refused.  The graph is read and written through the "
                           "extension's pdb_nodes, pdb_edges and pdb_edge_payload.", what)));
    pdb_tam_check_shape(rel, kind);
    if ((c = pdb_tam_rel_cache(rel)) != NULL && c->kind == kind)
        c->shape_ok = true;
    return kind;
}

/* The table's kind by identity (NONE for a relation that is not one of the
 * extension's own); the index access method and the executor ask it. */
int
pdb_tam_relation_kind(Relation rel)
{
    return pdb_store_relation_kind(rel);
}

/*
 * Admission to the access method.  A new relation on it is one of the
 * extension's own -- one of the three names in the extension's schema --
 * or a binary upgrade restoring one; anything else is refused when it is
 * created, superusers included.  At creation the new pg_class row is not
 * yet visible to the syscache, so pdb_relid cannot find it: its name and
 * schema are what the identity check (pdb_store_relid_identity) will
 * resolve once it is, and this is the one place they are compared.
 */
static int
pdb_store_name_kind(const char *relname)
{
    if (strcmp(relname, "pdb_edges_topology") == 0)
        return PDB_TAM_KIND_TOPOLOGY;
    if (strcmp(relname, "pdb_nodes") == 0)
        return PDB_TAM_KIND_NODE;
    if (strcmp(relname, "pdb_edge_payload") == 0)
        return PDB_TAM_KIND_PAYLOAD;
    return PDB_TAM_KIND_NONE;
}

/* Whether a relation of that name in that schema is the extension's own. */
static bool
pdb_store_name_is_own(const char *relname, Oid relnamespace)
{
    Oid         nsp;

    if (IsBinaryUpgrade)
        return true;            /* pg_upgrade restores the members one by one */
    nsp = pdb_extension_namespace();
    return OidIsValid(nsp) && relnamespace == nsp &&
        pdb_store_name_kind(relname) != PDB_TAM_KIND_NONE;
}

/* Whether a new relation is the transient table of a rewrite of one of the
 * extension's own tables (VACUUM FULL, CLUSTER, ALTER TABLE): named
 * pg_temp_<oid> after its source, in the source's schema, which only that
 * schema's owner can create in.  It is admitted so the rewrite reaches the
 * access method's own refusal (relation_copy_for_cluster, relation_copy_data)
 * with its reason; the transient has no identity, so its reads and writes
 * are refused as any other's. */
static bool
pdb_store_transient_of_own(const char *relname, Oid relnamespace)
{
    Oid         src;

    if (strncmp(relname, "pg_temp_", 8) != 0)
        return false;
    src = (Oid) strtoul(relname + 8, NULL, 10);
    return OidIsValid(src) && relnamespace == pdb_extension_namespace() &&
        pdb_store_relid_identity(src) != PDB_TAM_KIND_NONE;
}

/* The admission of a new relation on the access method: one of the
 * extension's own, or a rewrite's transient table of one. */
static bool
pdb_store_admits_new(const char *relname, Oid relnamespace)
{
    return pdb_store_name_is_own(relname, relnamespace) ||
        pdb_store_transient_of_own(relname, relnamespace);
}

/* The extension's owner, or InvalidOid while it is not installed. */
static Oid
pdb_extension_owner(void)
{
    Relation    rel;
    ScanKeyData key;
    SysScanDesc scan;
    HeapTuple   tup;
    Oid         owner = InvalidOid;

    rel = table_open(ExtensionRelationId, AccessShareLock);
    ScanKeyInit(&key, Anum_pg_extension_extname, BTEqualStrategyNumber,
                F_NAMEEQ, CStringGetDatum("plexaridb"));
    scan = systable_beginscan(rel, ExtensionNameIndexId, true, NULL, 1, &key);
    tup = systable_getnext(scan);
    if (HeapTupleIsValid(tup))
        owner = ((Form_pg_extension) GETSTRUCT(tup))->extowner;
    systable_endscan(scan);
    table_close(rel, AccessShareLock);
    return owner;
}

/* A refusal naming the user's table: a rewrite's transient table is named
 * pg_temp_<oid> after the table it rewrites. */
static void
pdb_store_refuse_relation(const char *verb, const char *relname, Oid relnamespace)
{
    const char *shown = relname;
    Oid         nsp = relnamespace;
    Oid         extnsp = pdb_extension_namespace();

    if (strncmp(relname, "pg_temp_", 8) == 0)
    {
        Oid         src = (Oid) strtoul(relname + 8, NULL, 10);
        char       *name = OidIsValid(src) ? get_rel_name(src) : NULL;

        if (name != NULL)
        {
            shown = name;
            nsp = get_rel_namespace(src);
            verb = "rewrite";   /* VACUUM FULL, CLUSTER, SET ACCESS METHOD */
        }
    }
    ereport(ERROR,
            (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
             errmsg("cannot %s \"%s.%s\" on the graph access method",
                    verb, get_namespace_name_or_temp(nsp), shown),
             errdetail("pdb_graph_am serves the graph store, which is read and written "
                       "only through the extension's own pdb_nodes, pdb_edges_topology "
                       "and pdb_edge_payload, where their grants, row security and "
                       "triggers apply."),
             pdb_store_name_kind(shown) != PDB_TAM_KIND_NONE
             ? errhint("The extension's tables are in schema \"%s\"; a table of the same "
                       "name in another schema (created through search_path) is not one "
                       "of them.",
                       OidIsValid(extnsp) ? get_namespace_name(extnsp) : "plexaridb")
             : errhint("Create the table without USING pdb_graph_am, and read the graph "
                       "through the extension's tables.")));
}

/* The new or altered pg_class row, as this command wrote it: SnapshotSelf
 * sees the version not yet visible to the syscache. */
static bool
pdb_store_class_row_self(Oid relid, NameData *relname, Oid *relnamespace, Oid *relam)
{
    Relation    rel;
    ScanKeyData key;
    SysScanDesc scan;
    HeapTuple   tup;
    bool        found = false;

    rel = table_open(RelationRelationId, AccessShareLock);
    ScanKeyInit(&key, Anum_pg_class_oid, BTEqualStrategyNumber,
                F_OIDEQ, ObjectIdGetDatum(relid));
    scan = systable_beginscan(rel, ClassOidIndexId, true, SnapshotSelf, 1, &key);
    tup = systable_getnext(scan);
    if (HeapTupleIsValid(tup))
    {
        Form_pg_class form = (Form_pg_class) GETSTRUCT(tup);

        *relname = form->relname;
        *relnamespace = form->relnamespace;
        *relam = form->relam;
        found = true;
    }
    systable_endscan(scan);
    table_close(rel, AccessShareLock);
    return found;
}

/*
 * OAT_POST_CREATE of a relation (graph_store.c's object-access hook): a
 * relation on the access method that is not one of the extension's own is
 * refused -- every relkind, CREATE TABLE, TEMP, a partition, CREATE TABLE
 * AS, a materialized view, and the transient table of ALTER TABLE ... SET
 * ACCESS METHOD pdb_graph_am, which would copy a heap's rows into the
 * store.  An own one also needs the extension owner's privileges.
 */
void
pdb_tam_admit_created_relation(Oid relid)
{
    NameData    relname;
    Oid         relnamespace;
    Oid         relam;
    Oid         am = pdb_graph_am_oid();
    Oid         owner;

    if (!OidIsValid(am) ||
        !pdb_store_class_row_self(relid, &relname, &relnamespace, &relam) ||
        relam != am)
        return;
    if (!pdb_store_admits_new(NameStr(relname), relnamespace))
        pdb_store_refuse_relation("create", NameStr(relname), relnamespace);
    if (IsBinaryUpgrade || superuser() ||
        pdb_store_transient_of_own(NameStr(relname), relnamespace))
        return;
    owner = pdb_extension_owner();
    if (OidIsValid(owner) && !has_privs_of_role(GetUserId(), owner))
        pdb_store_refuse_relation("create", NameStr(relname), relnamespace);
}

/*
 * OAT_POST_ALTER of a relation: an own table on the access method keeps its
 * name and schema (renamed or moved, it would no longer resolve: its reads
 * refused and its drop leaving the store), and no table on the access
 * method takes one of the three names in the extension's schema.  The old
 * row is the syscache's, the new one this command's.  SET ACCESS METHOD
 * changes neither and passes.
 */
void
pdb_tam_check_altered_relation(Oid relid)
{
    NameData    relname;
    NameData    oldname;
    Oid         relnamespace;
    Oid         oldnsp;
    Oid         oldam;
    Oid         relam;
    Oid         am = pdb_graph_am_oid();
    HeapTuple   tp;
    bool        moved;

    if (!OidIsValid(am) ||
        !pdb_store_class_row_self(relid, &relname, &relnamespace, &relam) ||
        relam != am)
        return;
    tp = SearchSysCache1(RELOID, ObjectIdGetDatum(relid));
    if (!HeapTupleIsValid(tp))
        return;
    oldname = ((Form_pg_class) GETSTRUCT(tp))->relname;
    oldnsp = ((Form_pg_class) GETSTRUCT(tp))->relnamespace;
    oldam = ((Form_pg_class) GETSTRUCT(tp))->relam;
    ReleaseSysCache(tp);
    moved = oldnsp != relnamespace ||
        strcmp(NameStr(oldname), NameStr(relname)) != 0;
    if (!moved || IsBinaryUpgrade)
        return;
    if (oldam == am && pdb_store_relid_identity(relid) != PDB_TAM_KIND_NONE)
        pdb_store_refuse_relation("rename or move", NameStr(oldname), oldnsp);
    if (pdb_store_name_is_own(NameStr(relname), relnamespace))
        pdb_store_refuse_relation("rename or move a table to", NameStr(relname), relnamespace);
}

/* Fill a slot with one edge from a run entry, normalised by direction: an
 * incoming entry is the same edge seen from its target. */
static void
pdb_tam_fill_slot(TupleTableSlot *slot, int64 owner, int64 nbr, int16 type,
                  int64 edge_id, int8 dir, int32 graph_id, bool in_default)
{
    ExecClearTuple(slot);
    slot->tts_values[0] = Int64GetDatum(edge_id);
    slot->tts_isnull[0] = false;
    slot->tts_values[1] = Int64GetDatum(dir == 0 ? owner : nbr);
    slot->tts_isnull[1] = false;
    slot->tts_values[2] = Int64GetDatum(dir == 0 ? nbr : owner);
    slot->tts_isnull[2] = false;
    slot->tts_values[3] = Int16GetDatum(type);
    slot->tts_isnull[3] = (type < 0);
    slot->tts_values[4] = Int32GetDatum(graph_id);
    slot->tts_isnull[4] = false;
    slot->tts_values[5] = BoolGetDatum(in_default);
    slot->tts_isnull[5] = false;
}

static void
pdb_tam_judge_end(PdbEdgeJudge *j)
{
    if (j->seen != NULL)
        hash_destroy(j->seen);
    j->seen = NULL;
    j->snap = NULL;
}

/* Judge the nodes ids[] names that this judge has not seen, in one read. */
static void
pdb_tam_judge_ahead(PdbEdgeJudge *j, Snapshot snap, const int64 *ids, int n)
{
    int64  *ask;
    bool   *visible;
    int     nask = 0;
    int     i;

    if (j->snap != snap)
        pdb_tam_judge_end(j);
    if (j->seen == NULL)
    {
        HASHCTL ctl;

        memset(&ctl, 0, sizeof(ctl));
        ctl.keysize = sizeof(int64);
        ctl.entrysize = sizeof(int64) + sizeof(bool);
        /* the descriptor's life, not a row's: a scan's rows are made in
         * per-tuple contexts the executor resets */
        ctl.hcxt = TopTransactionContext;
        j->seen = hash_create("topology graph relationship ends", 256, &ctl,
                              HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        j->snap = snap;
    }
    ask = palloc_extended(sizeof(int64) * Max(n, 1), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
    {
        bool    found;

        (void) hash_search(j->seen, &ids[i], HASH_FIND, &found);
        if (!found)
        {
            int     k;

            for (k = 0; k < nask && ask[k] != ids[i]; k++)
                ;
            if (k == nask)
                ask[nask++] = ids[i];
        }
    }
    if (nask > 0)
    {
        visible = palloc_extended(sizeof(bool) * nask, MCXT_ALLOC_HUGE);
        pdb_external_judge(ask, nask, snap, true, visible);
        for (i = 0; i < nask; i++)
        {
            char   *e = hash_search(j->seen, &ask[i], HASH_ENTER, NULL);

            *(bool *) (e + sizeof(int64)) = visible[i];
        }
        pfree(visible);
    }
    pfree(ask);
}

static bool
pdb_tam_judge_node(PdbEdgeJudge *j, Snapshot snap, int64 node_id)
{
    char   *e;

    pdb_tam_judge_ahead(j, snap, &node_id, 1);
    e = hash_search(j->seen, &node_id, HASH_FIND, NULL);
    return e != NULL && *(bool *) (e + sizeof(int64));
}

/* Does row security on a source restrict this read of graph gid's
 * relationships?  Then each end is judged before the row is made. */
static inline bool
pdb_tam_judging(Snapshot snap, int32 graph_id)
{
    return snap != NULL && IsMVCCSnapshot(snap) && pdb_topology_restricts() &&
        pdb_external_graph(graph_id);
}

/*
 * The one way a relationship row is made: pdb_tam_fill_slot after both ends
 * pass the judge, when row security restricts this read on a source of the
 * relationship's graph.  False, with the slot untouched, when either end is
 * a node the policy hides: no such row.  A relationship of a join table
 * under a policy raises (pdb_external_join_check).
 * scripts/check-topology-row-security.sh holds every relationship row to it.
 */
static bool
pdb_tam_edge_row(PdbEdgeJudge *j, Snapshot snap, TupleTableSlot *slot, int64 owner,
                 int64 nbr, int16 type, int64 edge_id, int8 dir, int32 graph_id,
                 bool in_default)
{
    if (pdb_tam_judging(snap, graph_id))
    {
        pdb_external_join_check(graph_id, type >= 0 ? graph_store_get_edge_type_name(type)
                                : NULL);
        if (!pdb_tam_judge_node(j, snap, owner) || !pdb_tam_judge_node(j, snap, nbr))
            return false;
    }
    pdb_tam_fill_slot(slot, owner, nbr, type, edge_id, dir, graph_id, in_default);
    return true;
}

/*
 * Emit a scanned row into a heap-tuple slot.  The caller has filled
 * slot->tts_values / tts_isnull (pdb_tam_fill_slot) and set slot->tts_tid to
 * the row's encoded TID.  This forms a HeapTuple from those values, stamps
 * its t_self with that TID -- so getsysattr(ctid) returns it and UPDATE /
 * DELETE resolve the row -- and hand it to the slot to own and free.  A store
 * row is synthesised, not read from a buffer, so TTSOpsHeapTuple (not
 * TTSOpsBufferHeapTuple) is the right ops (see pdb_tam_slot_callbacks).
 */
static inline void
pdb_tam_finish_heap(TupleTableSlot *slot)
{
    ItemPointerData tid = slot->tts_tid;
    MemoryContext   old = MemoryContextSwitchTo(slot->tts_mcxt);
    HeapTuple       htup = heap_form_tuple(slot->tts_tupleDescriptor,
                                           slot->tts_values, slot->tts_isnull);

    /* Formed in the slot's own context, as a materialized heap slot's tuple
     * is: the slot frees it when it is next cleared, and a caller may reset
     * the context it scans in before that (ALTER TABLE's rewrite and
     * validation loop resets its per-row context after every row). */
    MemoryContextSwitchTo(old);
    htup->t_self = tid;
    ExecStoreHeapTuple(htup, slot, true);   /* slot frees the tuple */
}

/*
 * The base a parallel leader reads, for its workers.
 *
 * A base TID is a POSITION in a base (pdb_tam_node_tid, pdb_tid_for_row),
 * and a position names another row in another base.  A transaction reads
 * the base it pinned at its first scan until it ends; a worker maps for
 * itself, and a build published since gives it a newer base.  Its ROWS are
 * still the snapshot's (a build folds only changes every live snapshot sees
 * alike, "Fold admission" in graph_store.c), but its TIDs are positions in a
 * base the transaction does not read: a ctid a worker emits, resolved later
 * on the leader's base (a TID scan in the same transaction), would name
 * another node.  So a leader running a plan that needs parallel mode and reads a
 * store table pins its base before the plan starts, and names it in this
 * setting, which every worker inherits with the leader's settings; a worker
 * scan or index fetch on another base refuses (pdb_tam_worker_base_differs,
 * and a parallel-aware scan by the build id in its shared state).
 *
 * A worker on another base refuses rather than claiming nothing and leaving
 * the positions to the leader: a Parallel Append marks a partial branch
 * finished as soon as any participant completes it, so the leader would
 * skip a branch such a worker had completed at once, and its rows would be
 * lost.  The isolation spec store_build_mid_parallel covers this.
 *
 * "" = not set (no worker check); "none" = the leader has no base mapped;
 * else the decimal build id; either followed by ":<dsm handle>" when the
 * transaction has uncommitted store writes, which the workers adopt
 * (graph_store_ship_staging, gs_worker_adopt_staging).  Local to the transaction, whose pin it names:
 * a later transaction's workers never compare with an earlier base.
 * Superuser-only (PGC_SUSET): the workers trust it, and a value set by
 * hand equal to a worker's newer base would turn the check off.  The
 * leader sets it from C with PGC_SUSET whatever its current role, and a
 * worker's restore of the leader's settings replays that context, so a
 * non-superuser leader, after SET ROLE too, still hands it to its workers.
 */
static char *pdb_tam_parallel_leader_base = NULL;
int         pdb_parallel_ship_max_kb = 256 * 1024;
int         pdb_debug_parallel_handoff = PDB_HANDOFF_OFF;

static const struct config_enum_entry pdb_handoff_options[] = {
    {"off", PDB_HANDOFF_OFF, false},
    {"malformed_name", PDB_HANDOFF_MALFORMED_NAME, false},
    {"truncated_writes", PDB_HANDOFF_TRUNCATED_WRITES, false},
    {NULL, 0, false}
};

void
pdb_tam_define_parallel_leader_setting(void)
{
    DefineCustomStringVariable("plexaridb.parallel_leader_base",
                               "Internal: the store base a parallel leader reads, for its workers.",
                               "Set by the leader before a parallel plan that reads a store table "
                               "starts, and inherited by its workers, which compare their own base "
                               "with it. Not a tuning knob.",
                               &pdb_tam_parallel_leader_base,
                               "",
                               PGC_SUSET,
                               GUC_NO_SHOW_ALL | GUC_NOT_IN_SAMPLE | GUC_DISALLOW_IN_FILE,
                               NULL, NULL, NULL);
    DefineCustomIntVariable("plexaridb.parallel_ship_max_kb",
                            "Most uncommitted store writes a transaction ships to its parallel workers.",
                            "A parallel plan cached before the transaction wrote to the store ships "
                            "those writes to its workers at each start; past this size it is refused, "
                            "with a non-retryable error naming the workaround.",
                            &pdb_parallel_ship_max_kb,
                            256 * 1024, 1, INT_MAX / 1024,
                            PGC_SUSET,
                            GUC_UNIT_KB,
                            NULL, NULL, NULL);
    DefineCustomEnumVariable("plexaridb.debug_parallel_handoff",
                             "Testing only: corrupt what a parallel leader hands its workers.",
                             "malformed_name names a base no worker can read; truncated_writes "
                             "ships uncommitted writes whose header claims more than the "
                             "segment holds.  The workers must refuse either.",
                             &pdb_debug_parallel_handoff,
                             PDB_HANDOFF_OFF, pdb_handoff_options,
                             PGC_SUSET,
                             GUC_NO_SHOW_ALL | GUC_NOT_IN_SAMPLE | GUC_DISALLOW_IN_FILE,
                             NULL, NULL, NULL);
}

/* Whether a plan's leader names a base for its workers: it needs parallel
 * mode and runs here, in the leader, outside parallel mode (where settings
 * cannot change); *reads_store says whether it scans a store table. */
static bool
pdb_tam_parallel_leader_plan(QueryDesc *qd, int eflags, bool *reads_store)
{
    PlannedStmt *ps = qd ? qd->plannedstmt : NULL;
    ListCell   *lc;

    *reads_store = false;
    if (ps == NULL || !ps->parallelModeNeeded ||
        (eflags & EXEC_FLAG_EXPLAIN_ONLY) ||
        IsParallelWorker() || IsInParallelMode())
        return false;
    foreach(lc, ps->rtable)
    {
        RangeTblEntry *rte = (RangeTblEntry *) lfirst(lc);

        if (rte->rtekind == RTE_RELATION &&
            pdb_store_relid_kind(rte->relid) != PDB_TAM_KIND_NONE)
        {
            *reads_store = true;
            break;
        }
    }
    return true;
}

/* The leader, at executor start: a parallel plan that reads a store table
 * pins this backend's base now, before any worker maps one -- a build that
 * publishes between this and the workers' launch leaves the base pinned
 * here the one they read (its version is kept for them). */
void
pdb_tam_pin_parallel_leader(QueryDesc *qd, int eflags)
{
    bool        reads_store;

    if (!pdb_tam_parallel_leader_plan(qd, eflags, &reads_store) || !reads_store)
        return;
    (void) graph_store_ensure_loaded();
    graph_store_pin();
}

/*
 * The leader, as the plan runs (col_ExecutorRun), before its Gather
 * launches workers: name the base and the shipped writes for them -- or,
 * for a plan that scans no store table, no base, so a worker's store read
 * refuses (pdb_tam_worker_require_named).  Named here, not at executor
 * start: over the extended protocol a later portal's start would otherwise
 * rename the base under an earlier portal whose workers had not launched.
 * The name before is returned, palloc'd ("" for none), for
 * pdb_tam_restore_parallel_leader once the run ends, so a nested run's name
 * never outlives it; NULL when this plan names nothing.
 */
char *
pdb_tam_note_parallel_leader(QueryDesc *qd, int eflags)
{
    bool        reads_store;
    uint32      id = 0;
    uint32      staged = 0;
    char        buf[64];
    char       *before;

    if (!pdb_tam_parallel_leader_plan(qd, eflags, &reads_store))
        return NULL;
    before = pstrdup(pdb_tam_parallel_leader_base ? pdb_tam_parallel_leader_base : "");
    if (!reads_store)
        buf[0] = '\0';
    else
    {
        (void) graph_store_ensure_loaded();
        graph_store_pin();
        /* Not a base from before a TRUNCATE: its workers could not tell. */
        graph_store_refuse_behind_truncate();
        /* The base, how many fold segments the leader reads with it (a
         * minor fold may write another before the workers map), and when
         * it mapped them (the workers key their view by it). */
        if (graph_store_mapped_build_id(&id))
            snprintf(buf, sizeof(buf), "%u/%d@" INT64_FORMAT, id,
                     graph_store_mapped_seg_count(), graph_store_mapped_build_time());
        else
            strlcpy(buf, "none", sizeof(buf));
        /* The transaction's own uncommitted writes go to the workers too,
         * in a segment this setting names after the base: ":<handle>". */
        if (graph_store_ship_staging(&staged))
            snprintf(buf + strlen(buf), sizeof(buf) - strlen(buf), ":%u", staged);
        if (pdb_debug_parallel_handoff == PDB_HANDOFF_MALFORMED_NAME)
            strlcpy(buf, "17/x@0", sizeof(buf));
    }
    if (strcmp(before, buf) != 0)
        (void) set_config_option("plexaridb.parallel_leader_base", buf,
                                 PGC_SUSET, PGC_S_SESSION, GUC_ACTION_LOCAL,
                                 true, 0, false);
    return before;
}

/* After a run that named a base: the name before it. */
void
pdb_tam_restore_parallel_leader(const char *before)
{
    if (before == NULL)
        return;
    if (strcmp(before, pdb_tam_parallel_leader_base ? pdb_tam_parallel_leader_base : "") != 0)
        (void) set_config_option("plexaridb.parallel_leader_base", before,
                                 PGC_SUSET, PGC_S_SESSION, GUC_ACTION_LOCAL,
                                 true, 0, false);
}

/* Whether this parallel worker reads another base than its leader named
 * (always false outside a worker, or when the leader named none). */
static bool
pdb_tam_worker_base_differs(void)
{
    uint32      id = 0;
    char        buf[24];

    if (!IsParallelWorker() || pdb_tam_parallel_leader_base == NULL ||
        pdb_tam_parallel_leader_base[0] == '\0')
        return false;
    if (graph_store_mapped_build_id(&id))
        snprintf(buf, sizeof(buf), "%u/%d", id, graph_store_mapped_seg_count());
    else
        strlcpy(buf, "none", sizeof(buf));
    /* The setting is "<base>/<segments>@<mapped time>" or "none", either
     * followed by ":<staging segment>". */
    return strncmp(buf, pdb_tam_parallel_leader_base, strlen(buf)) != 0 ||
        (pdb_tam_parallel_leader_base[strlen(buf)] != '\0' &&
         pdb_tam_parallel_leader_base[strlen(buf)] != '@' &&
         pdb_tam_parallel_leader_base[strlen(buf)] != ':');
}

static void
pdb_tam_worker_base_refuse(void)
{
    ereport(ERROR,
            (errcode(ERRCODE_T_R_SERIALIZATION_FAILURE),
             errmsg("could not serialize access: a parallel worker mapped a different graph store base than its leader"),
             errdetail("A store rebuild published a newer base than the one the leader's transaction reads, and the rows' addresses differ between the two."),
             errhint("Retry the transaction.")));
}

/*
 * A store read in a parallel worker whose leader named no base: the plan
 * that launched it scans no store table, so its leader neither pinned a
 * base nor shipped its uncommitted writes -- a PARALLEL SAFE function
 * reading a store table, called from a plan over heap tables, read without
 * them.  Refused, whatever the reader: a scan, an index fetch, or a
 * function's own read (pdb_tam_worker_store_read_check).
 */
static void
pdb_tam_worker_require_named(const char *what)
{
    if (!IsParallelWorker())
        return;
    if (pdb_tam_parallel_leader_base == NULL ||
        pdb_tam_parallel_leader_base[0] == '\0')
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("%s: a parallel worker cannot read the graph store when its leader named no base", what),
                 errdetail("The plan scans no graph store table, so its leader neither pinned a base nor shipped its uncommitted writes."),
                 errhint("SET max_parallel_workers_per_gather = 0 for this query.")));
}

/*
 * For a PARALLEL SAFE function that reads the graph store outside a store
 * table's scan: in a parallel worker it reads only on the base its leader
 * names, with the leader's uncommitted writes adopted.  A plan that scans
 * no store table names none -- its leader neither pinned a base nor
 * shipped its writes -- and the worker refuses rather than read without
 * them (a node's degree read so would miss the transaction's own new
 * relationship).  Rule 9 of scripts/check-parallel-worker-base.sh requires
 * the call.
 */
void
pdb_tam_worker_store_read_check(const char *fn)
{
    if (!IsParallelWorker())
        return;
    pdb_tam_worker_require_named(fn);
    (void) graph_store_ensure_loaded();
    if (pdb_tam_worker_base_differs())
        pdb_tam_worker_base_refuse();
}

static TableScanDesc
pdb_tam_scan_begin(Relation rel, Snapshot snapshot, int nkeys, ScanKey key,
                   ParallelTableScanDesc pscan, uint32 flags)
{
    PdbGraphScanDesc *scan;
    int         kind;

    /* The row-security lock (pdb_rls_lock_holds) refuses every scan but
     * ANALYZE's, which reads statistics for the planner and returns no row
     * to a caller.  A parallel worker asks too: with the leader not
     * participating, workers are the only readers, and a worker judges by
     * the leader's active snapshot and outer user, which it restores. */
    if (!(flags & SO_TYPE_ANALYZE))
        pdb_rls_lock_refuse(rel, "scan");
    kind = pdb_store_relation_kind(rel);
    /* ANALYZE, autovacuum's included, runs as a superuser past the lock;
     * while the record is not met it reads nothing, so pg_stats, which
     * hides a table's values only while row security is on, shows no
     * value of a locked graph. */
    if ((flags & SO_TYPE_ANALYZE) && pdb_rls_record_unmet_any())
        kind = PDB_TAM_KIND_NONE;

    /* A table on the access method that is not one of the extension's own
     * reads nothing -- asked before the store is read.  ANALYZE (a
     * database-wide one, autovacuum) gets an empty scan rather than an
     * error, so a leftover table cannot stop it; every other scan raises. */
    if (kind == PDB_TAM_KIND_NONE)
    {
        if (!(flags & SO_TYPE_ANALYZE))
            (void) pdb_store_relation_require(rel, "A scan");
        scan = (PdbGraphScanDesc *) palloc0(sizeof(PdbGraphScanDesc));
        scan->base.rs_rd = rel;
        scan->base.rs_snapshot = snapshot;
        scan->base.rs_nkeys = nkeys;
        scan->base.rs_key = key;
        scan->base.rs_flags = flags;
        scan->base.rs_parallel = pscan;
        scan->empty = true;
        return (TableScanDesc) scan;
    }
    pdb_tam_check_shape(rel, kind);
    pdb_tam_worker_require_named("A scan of a graph store table");

    /* The CSR is loaded lazily per backend; a scan is execution-time and
     * MAY fault the store in.  A database with no base yet (before its
     * first build, or after a truncate) has an empty base: its rows are
     * the delta's, and the scan serves them from the view. */
    (void) graph_store_ensure_loaded();

    if (kind == PDB_TAM_KIND_NODE)
        pdb_tam_node_scan_count++;
    else if (kind == PDB_TAM_KIND_TOPOLOGY)
        pdb_tam_topology_scan_count++;

    /*
     * Pin the mapping for the life of this scan.  Without it a concurrent
     * pdb_graph_store_build() swaps the store underneath an open snapshot
     * and the same transaction reads two different answers.  ANALYZE's
     * sample never runs in a parallel plan, so it registers no version for
     * workers (an autovacuum worker's would hold one for nothing).
     */
    if (flags & SO_TYPE_ANALYZE)
        graph_store_pin_serial();
    else
        graph_store_pin();

    /*
     * A parallel worker claims node indexes from the leader's cursor, so it
     * must read the base the leader read.  A worker maps for itself, and a
     * build published in between -- or a leader still pinned on an older
     * base in its transaction -- gives it another one: its indexes would
     * name other nodes.  That is refused, never served or silently
     * skipped; a retry runs on one base.
     */
    if (pscan != NULL && IsParallelWorker())
    {
        PdbParallelScanDescData *p = (PdbParallelScanDescData *) pscan;
        uint32  mine = 0;
        bool    mapped = graph_store_mapped_build_id(&mine);

        /* Claiming nothing instead would leave the positions to the
         * leader, which a Parallel Append does not guarantee: it marks a
         * partial branch finished once any participant completes it. */
        if (mapped != p->leader_mapped || mine != p->build_id)
            pdb_tam_worker_base_refuse();
    }
    else if (pdb_tam_worker_base_differs())
    {
        /* A scan that is not parallel-aware in a worker (a single-copy
         * Gather, the inner side of a parallel join) must read every row,
         * and its TIDs would be positions in another base. */
        pdb_tam_worker_base_refuse();
    }

    scan = (PdbGraphScanDesc *) palloc0(sizeof(PdbGraphScanDesc));
    scan->base.rs_rd = rel;
    scan->base.rs_snapshot = snapshot;
    scan->base.rs_nkeys = nkeys;
    scan->base.rs_key = key;
    scan->base.rs_flags = flags;
    scan->base.rs_parallel = pscan;

    /*
     * nkeys is ZERO here even for "WHERE from_node = X".  PostgreSQL
     * evaluates the qual ABOVE the access method, so a table AM cannot use it to
     * seek -- it can only stream rows and let the executor filter.  That is
     * a property of the interface rather than of the CSR, and it is why
     * lookups by endpoint or id go through pdb_graph_idx, an index access
     * method, which does receive the predicate.
     */
    scan->node_count = graph_store_loaded_raw() ? graph_store_node_count() : 0;
    scan->node_pos = -1;    /* advanced on first getnextslot */

    /* The delta as of this scan's snapshot, taken while pinned so a
     * compaction underneath the scan can neither hide entries (moved into
     * a base this scan does not see) nor show them twice. */
    scan->view = graph_store_delta_view_open(snapshot);
    scan->fast = graph_store_delta_view_is_empty(scan->view);

    if (kind == PDB_TAM_KIND_NODE)
    {
        /* The node kind's streams: the base's node table in index order,
         * then the nodes this view's delta added. */
        scan->nodes_kind = true;
        scan->want_props = pdb_tam_columns_want_props(RelationGetRelid(rel), snapshot);
        scan->want_source = pdb_tam_columns_execution_wants(RelationGetRelid(rel), snapshot);
        scan->nd_count = graph_store_loaded_raw() ? graph_store_node_count() : 0;
        scan->nd_extra = graph_store_view_added_nodes(scan->view, &scan->nd_extra_count);
        scan->pl_pos = 0;
    }
    else if (kind == PDB_TAM_KIND_PAYLOAD)
    {
        /* The payload's streams: the base section's ids, then the ids
         * with a version outside it.  The topology's staged-owner list is
         * not collected: it grows with the transaction's rows, and a
         * by-id lookup inside a large load must not pay for it. */
        scan->payload = true;
        scan->pl_count = graph_store_payload_base_count();
        scan->pl_covered = graph_store_payload_covered_count();
        scan->pl_extra = graph_store_view_props_ids(scan->view, &scan->pl_extra_count);
        scan->pl_pos = 0;
    }
    else
        scan->extra = graph_store_view_extra_owners(scan->view, &scan->extra_count);

    return (TableScanDesc) scan;
}

/* The node scan: the base's nodes by index, then the delta's additions. */
static bool
pdb_tam_node_next(PdbGraphScanDesc *scan, TupleTableSlot *slot)
{
    for (;;)
    {
        int64   pos, node_id;
        int64   total = scan->nd_count + (int64) scan->nd_extra_count;

        if (scan->base.rs_parallel != NULL)
        {
            PdbParallelScanDescData *p = (PdbParallelScanDescData *) scan->base.rs_parallel;

            /* The shared cursor covers the base and the added nodes alike:
             * every participant's view is the leader's (a worker adopts the
             * leader's staging), so the added nodes are the same list in
             * every process.  No participant may keep rows to itself: a
             * Parallel Append marks a partial branch finished once any
             * participant completes it, so rows a participant held back
             * for itself would be lost if it never joined. */
            pos = (int64) pg_atomic_fetch_add_u64(&p->next_node, 1);
        }
        else
            pos = scan->pl_pos++;
        if (pos >= total)
            return false;
        node_id = pdb_tam_scan_node_at(scan, pos);
        if (node_id == 0)
            continue;
        /* Each worker claims one position at a time, so only a serial scan
         * can know the positions ahead of it. */
        if (scan->base.rs_parallel == NULL
            ? pdb_tam_node_row_scan(scan, node_id, slot)
            : pdb_tam_node_row(scan->view, node_id, slot, scan->want_props,
                               scan->want_source ? PDB_SOURCE_EXECUTION : PDB_SOURCE_NO))
        {
            pdb_tam_finish_heap(slot);
            scan->emitted++;
            return true;
        }
    }
}

/* The payload scan: the base section's ids, then the view's; a parallel
 * scan claims positions from the shared cursor over the same sequence. */
static bool
pdb_tam_payload_next(PdbGraphScanDesc *scan, TupleTableSlot *slot)
{
    for (;;)
    {
        int64   pos, edge_id;
        int64   total = scan->pl_count + scan->pl_covered + (int64) scan->pl_extra_count;

        if (scan->base.rs_parallel != NULL)
        {
            PdbParallelScanDescData *p = (PdbParallelScanDescData *) scan->base.rs_parallel;

            pos = (int64) pg_atomic_fetch_add_u64(&p->next_node, 1);
        }
        else
            pos = scan->pl_pos++;
        if (pos >= total)
            return false;
        /* Three streams: the payload section's ids; the edges whose
         * properties the base holds only in its typed edge-property
         * columns, each id at its first column; the view's. */
        if (pos < scan->pl_count)
            edge_id = graph_store_payload_base_id_at(pos);
        else if (pos < scan->pl_count + scan->pl_covered)
            edge_id = graph_store_payload_covered_id_at(pos - scan->pl_count);
        else
            edge_id = scan->pl_extra[pos - scan->pl_count - scan->pl_covered];
        if (edge_id == 0)
            continue;
        if (pdb_tam_payload_row(scan->view, edge_id, slot))
        {
            pdb_tam_finish_heap(slot);
            scan->emitted++;
            return true;
        }
    }
}

static void
pdb_tam_scan_end(TableScanDesc sscan)
{
    PdbGraphScanDesc *scan = (PdbGraphScanDesc *) sscan;

    pdb_tam_ext_window_end(&scan->ext);
    pdb_tam_judge_end(&scan->judge);

    /*
     * SO_TEMP_SNAPSHOT means the executor handed this scan a snapshot it
     * expects the AM to unregister here -- tableam.h states the contract.
     * Parallel scans set the flag; ignoring it leaks a snapshot reference
     * in every worker.
     *
     * Leaking a snapshot holds back the xmin horizon, which stops VACUUM from
     * reclaiming rows across the whole database. On a long-lived connection
     * that is a slow bloat leak with no obvious cause.
     */
    if (!scan->empty)
    {
        graph_store_unpin();
        graph_store_delta_view_close(scan->view);
    }
    if (scan->rows)
        pfree(scan->rows);
    if (scan->extra)
        pfree(scan->extra);

    if (scan->base.rs_flags & SO_TEMP_SNAPSHOT)
        UnregisterSnapshot(scan->base.rs_snapshot);

    if (scan->nodes)
        pfree(scan->nodes);
    if (scan->pl_extra)
        pfree(scan->pl_extra);
    if (scan->nd_extra)
        pfree(scan->nd_extra);
    pfree(scan);
}

static void
pdb_tam_scan_rescan(TableScanDesc sscan, ScanKey key, bool set_params,
                    bool allow_strat, bool allow_sync, bool allow_pagemode)
{
    PdbGraphScanDesc *scan = (PdbGraphScanDesc *) sscan;

    scan->ext.n = scan->ext.at = 0;     /* the window read for the last pass */

    scan->node_pos = -1;
    scan->nbr_count = scan->nbr_pos = 0;
    scan->base_index = 0;
    scan->emitted = 0;
    scan->row_count = scan->row_pos = 0;
    scan->pl_pos = 0;
}

/* Under row security on a source, judge the ends of the owner's run just
 * loaded in one read rather than one a relationship. */
static void
pdb_tam_judge_run(PdbGraphScanDesc *scan)
{
    Snapshot    snap = scan->base.rs_snapshot;
    int64      *ids;
    int         n = 0;
    int         i;
    int         count = scan->fast ? scan->nbr_count : scan->row_count;

    if (count <= 0 || snap == NULL || !IsMVCCSnapshot(snap) || !pdb_topology_restricts())
        return;
    ids = palloc_extended(sizeof(int64) * (count + 1), MCXT_ALLOC_HUGE);
    for (i = 0; i < count; i++)
    {
        int32   gid;
        int64   nbr;

        if (scan->fast)
        {
            if (scan->dirs && scan->dirs[i] != 0)
                continue;
            gid = scan->gids ? scan->gids[i] : 1;
            nbr = GS_RUN_ID(scan->nbrs, scan->base_index, i);
        }
        else
        {
            if (scan->rows[i].dir != 0)
                continue;
            gid = scan->rows[i].graph_id;
            nbr = scan->rows[i].nbr;
        }
        if (!pdb_external_graph(gid))
            continue;
        if (n == 0)
            ids[n++] = scan->cur_owner;
        ids[n++] = nbr;
    }
    if (n > 0)
        pdb_tam_judge_ahead(&scan->judge, snap, ids, n);
    pfree(ids);
}

static bool
pdb_tam_scan_getnextslot(TableScanDesc sscan, ScanDirection direction,
                         TupleTableSlot *slot)
{
    PdbGraphScanDesc *scan = (PdbGraphScanDesc *) sscan;

    if (scan->empty)
        return false;
    if (direction != ForwardScanDirection)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("pdb_graph_am: only forward scans are implemented")));

    if (scan->nodes_kind)
        return pdb_tam_node_next(scan, slot);
    if (scan->payload)
        return pdb_tam_payload_next(scan, slot);

    for (;;)
    {
        int64   owner;

        if (scan->fast)
        {
            /* Still inside a node's adjacency run? */
            if (scan->nbr_pos < scan->nbr_count)
            {
                int32 i = scan->nbr_pos++;

                /* One row per edge: the store holds both directions and the
                 * outgoing entry is the row. */
                if (scan->dirs && scan->dirs[i] != 0)
                    continue;
                if (!pdb_tam_edge_row(&scan->judge, sscan->rs_snapshot, slot,
                                      scan->cur_owner,
                                      GS_RUN_ID(scan->nbrs, scan->base_index, i),
                                      scan->types ? scan->types[i] : -1,
                                      scan->edge_ids ? scan->edge_ids[i] : 0,
                                      0,
                                      scan->gids ? scan->gids[i] : 1,
                                      scan->indef ? scan->indef[i] != 0 : true))
                    continue;

                /* The scan's position IS the base index: nodes in CSR
                 * order, each node's contiguous run. */
                pdb_tid_encode(&slot->tts_tid, PDB_TID_TIER_BASE,
                               scan->base_index + i);
                pdb_tam_finish_heap(slot);
                scan->emitted++;
                return true;
            }
        }
        else
        {
            while (scan->row_pos < scan->row_count)
            {
                const GsRow *r = &scan->rows[scan->row_pos++];

                if (r->dir != 0)
                    continue;
                if (!pdb_tam_edge_row(&scan->judge, sscan->rs_snapshot, slot,
                                      scan->cur_owner, r->nbr, r->edge_type,
                                      r->edge_id, 0, r->graph_id, r->in_default != 0))
                    continue;
                pdb_tid_for_row(&slot->tts_tid, r);
                pdb_tam_finish_heap(slot);
                scan->emitted++;
                return true;
            }
        }

        /* The next owner: base nodes in CSR order, then the owners the
         * view adds.  A parallel scan claims owners from the shared cursor
         * over the same sequence. */
        if (sscan->rs_parallel != NULL)
        {
            PdbParallelScanDescData *p =
                (PdbParallelScanDescData *) sscan->rs_parallel;
            uint64  claimed = pg_atomic_fetch_add_u64(&p->next_node, 1);

            if (claimed >= (uint64) scan->node_count + (uint64) scan->extra_count)
                return false;
            scan->node_pos = (int32) claimed;
        }
        else
        {
            scan->node_pos++;
            if (scan->node_pos >= scan->node_count + scan->extra_count)
                return false;
        }
        if (scan->node_pos < scan->node_count)
            owner = graph_store_node_id_at(scan->node_pos);
        else
            owner = scan->extra[scan->node_pos - scan->node_count];
        scan->cur_owner = owner;

        if (scan->fast)
        {
            int32 mc = 0;

            scan->nbr_pos = 0;
            /* The view is empty: the base run is every row.  The viewed
             * run read does not refuse when the delta's shared buffer was
             * dropped, because the view then reads the journal. */
            if (!graph_store_get_neighbor_run_viewed(owner, &scan->nbrs, &scan->types,
                                                     &scan->edge_ids, &scan->dirs,
                                                     &scan->nbr_count,
                                                     &scan->base_index))
                scan->nbr_count = 0;
            if (!graph_store_base_run_membership(owner, &scan->gids,
                                                 &scan->indef, &mc))
                scan->gids = NULL, scan->indef = NULL;
        }
        else
        {
            /* The rows live with the scan, not in whatever per-tuple
             * context the executor happens to be in. */
            MemoryContext old = MemoryContextSwitchTo(GetMemoryChunkContext(scan));

            if (scan->rows)
                pfree(scan->rows);
            scan->rows = NULL;
            scan->row_count = graph_store_rows_for_node(owner, scan->view, &scan->rows);
            scan->row_pos = 0;
            MemoryContextSwitchTo(old);
        }
        pdb_tam_judge_run(scan);
    }
}

static void
pdb_tam_scan_set_tidrange(TableScanDesc scan, ItemPointer mintid,
                          ItemPointer maxtid)
{
    PDB_TAM_STUB(scan_set_tidrange);
}

static bool
pdb_tam_scan_getnextslot_tidrange(TableScanDesc scan, ScanDirection direction,
                                  TupleTableSlot *slot)
{
    PDB_TAM_STUB(scan_getnextslot_tidrange);
}

/* ---- parallel scan ------------------------------------------------------- */

/*
 * relation_estimate_size reports real page counts, so a table large enough
 * to cross min_parallel_table_scan_size gets a `Parallel Seq Scan` and these
 * callbacks run.  The estimate is an input to plan SHAPES, not just to plan
 * prices.  Small regression fixtures sit below the parallel threshold at
 * any setting, so only a large table reaches this code.
 *
 * The parallel state is a single shared cursor over the node array. Each
 * worker atomically claims the next node index and emits that node's entire
 * adjacency run, so runs are never split across workers and no worker needs
 * to know where another stopped. That works because the CSR is immutable for
 * the life of a scan and every worker maps the same store.
 */
static Size
pdb_tam_parallelscan_estimate(Relation rel)
{
    return sizeof(PdbParallelScanDescData);
}

static Size
pdb_tam_parallelscan_initialize(Relation rel, ParallelTableScanDesc pscan)
{
    PdbParallelScanDescData *p = (PdbParallelScanDescData *) pscan;

    pdb_rls_lock_refuse(rel, "scan");
    /* The fields every access method's descriptor starts with are this
     * callback's to fill: table_beginscan_parallel() checks, in every
     * participant, that the descriptor names the relation it is given (by
     * its file since PostgreSQL 18, by its oid before).  Positions are
     * claimed from next_node, never from a synchronized scan's shared
     * start. */
#if PG_VERSION_NUM >= 180000
    pscan->phs_locator = rel->rd_locator;
#else
    pscan->phs_relid = RelationGetRelid(rel);
#endif
    pscan->phs_syncscan = false;
    pg_atomic_init_u64(&p->next_node, 0);

    /* The leader fixes the base every participant reads: mapped and pinned
     * here, before any worker starts, and named by the header's build id.
     * A worker maps for itself (pdb_tam_scan_begin compares). */
    p->leader_mapped = false;
    p->build_id = 0;
    if (pdb_store_relation_kind(rel) != PDB_TAM_KIND_NONE)
    {
        (void) graph_store_ensure_loaded();
        graph_store_pin();
        p->leader_mapped = graph_store_mapped_build_id(&p->build_id);
    }
    return sizeof(PdbParallelScanDescData);
}

static void
pdb_tam_parallelscan_reinitialize(Relation rel, ParallelTableScanDesc pscan)
{
    PdbParallelScanDescData *p = (PdbParallelScanDescData *) pscan;

    pg_atomic_write_u64(&p->next_node, 0);
}

/* ---- index fetch --------------------------------------------------------- */

static IndexFetchTableData *
pdb_tam_index_fetch_begin(Relation rel)
{
    int         kind;
    PdbIndexFetch *f;

    pdb_rls_lock_refuse(rel, "fetch from");
    kind = pdb_store_relation_require(rel, "An index fetch");

    /* An index scan in a worker resolves and hands on TIDs: positions,
     * which must be the leader's base's (pdb_tam_note_parallel_leader). */
    pdb_tam_worker_require_named("An index fetch from a graph store table");
    (void) graph_store_ensure_loaded();
    if (pdb_tam_worker_base_differs())
        pdb_tam_worker_base_refuse();
    f = palloc0(sizeof(PdbIndexFetch));

    f->kind = kind;
    f->base.rel = rel;
    f->want_props = true;
    f->want_snap = NULL;
    return &f->base;
}

static void
pdb_tam_index_fetch_reset(IndexFetchTableData *scan)
{
    /* No per-fetch state to reset: resolution is a direct index computation
     * rather than a positioned scan.  That is a property of CSR addressing,
     * not an omission. */
}

static void
pdb_tam_index_fetch_end(IndexFetchTableData *scan)
{
    PdbIndexFetch *f = (PdbIndexFetch *) scan;

    pdb_tam_ext_window_end(&f->ext);
    pdb_tam_judge_end(&f->judge);
    graph_store_delta_view_close(f->view);
    graph_store_delta_view_close(f->cview);
    pfree(f);
}

/* The fetch's view of the delta under `snapshot`, opened on first use and
 * reopened only if the executor hands the fetch a different snapshot. */
static GsDeltaView *
pdb_tam_fetch_view(PdbIndexFetch *f, Snapshot snapshot)
{
    graph_store_pin();          /* the fetch reads this mapping for the transaction */
    if (f->view == NULL || f->view_snap != snapshot)
    {
        MemoryContext old = MemoryContextSwitchTo(GetMemoryChunkContext(f));

        graph_store_delta_view_close(f->view);
        f->view = graph_store_delta_view_open(snapshot);
        f->view_snap = snapshot;
        MemoryContextSwitchTo(old);
    }
    return f->view;
}

/* The committed state, for a node read of any version (pdb_tid_for_staged):
 * every committed entry, this transaction's own writes hidden. */
static GsDeltaView *
pdb_tam_fetch_committed_view(PdbIndexFetch *f)
{
    graph_store_pin();
    if (f->cview == NULL)
    {
        MemoryContext old = MemoryContextSwitchTo(GetMemoryChunkContext(f));

        f->cview = graph_store_delta_view_open_committed(SnapshotAny);
        MemoryContextSwitchTo(old);
    }
    return f->cview;
}

/*
 * pdb_tam_index_fetch_tuple — resolve a TID to a row.
 *
 * The TID encoding (see "TID encoding" above), resolved.  This is the
 * first callback that can
 * produce a WRONG ANSWER rather than an error: a mis-resolved TID returns a
 * real row that is not the row the index pointed at, and nothing upstream
 * can tell.
 *
 * Resolving a base address binary-searches the CSR's offsets array -- a prefix
 * sum -- to find which node's run contains the index.  O(log n), not O(1).
 * Walking the runs to accumulate a base index instead would make every
 * index-driven point lookup O(n).
 */
static bool
pdb_tam_index_fetch_tuple(struct IndexFetchTableData *scan, ItemPointer tid,
                          Snapshot snapshot, TupleTableSlot *slot,
                          bool *call_again, bool *all_dead)
{
    int64   index;

    *call_again = false;
    if (all_dead)
        *all_dead = false;

    (void) graph_store_ensure_loaded();     /* with no base, an id address
                                             * still resolves */

    {
        PdbIndexFetch *f = (PdbIndexFetch *) scan;
        GsDeltaView *view = pdb_tam_fetch_view(f, snapshot);

        /* SnapshotAny and its kin (a trigger reading the row the statement
         * just deleted or moved) want any version: the base entry as it
         * is, or the last row the view wrote for the id. */
        bool    any = (snapshot == NULL || !IsMVCCSnapshot(snapshot));

        if (f->kind == PDB_TAM_KIND_NODE)
        {
            /* A node row: the version its address names
             * (pdb_tid_for_staged).  A staged address is a version this
             * transaction wrote, whatever the snapshot.  Otherwise the
             * committed version: the one an MVCC snapshot sees -- handed
             * out under its staged address when it is this transaction's
             * own -- or, for a read of any version, the latest committed
             * one with this transaction's writes hidden, which is what an
             * AFTER trigger or a transition table wants for the old side
             * of a change this transaction made. */
            int64   handle;
            int64   nid = pdb_tam_node_tid_id(tid, &handle);

            if (nid <= 0)
                return false;
            if (handle >= 0)
            {
                if (!pdb_tam_node_row_staged(view, handle, slot,
                                             !any && pdb_tam_columns_execution_wants(RelationGetRelid(scan->rel),
                                                                                     snapshot)
                                             ? PDB_SOURCE_EXECUTION : PDB_SOURCE_NO))
                    return false;
            }
            else
            {
                if (f->want_snap != snapshot)
                {
                    f->want_props = pdb_tam_columns_want_props(RelationGetRelid(scan->rel), snapshot);
                    f->want_source = pdb_tam_columns_execution_wants(RelationGetRelid(scan->rel), snapshot);
                    f->want_snap = snapshot;
                }
                if (!pdb_tam_node_row_fetch(&f->ext, any ? pdb_tam_fetch_committed_view(f) : view,
                                            nid, slot, f->want_props,
                                            !any && f->want_source
                                            ? PDB_SOURCE_EXECUTION : PDB_SOURCE_NO))
                    return false;
                if (!pdb_tid_is_staged(&slot->tts_tid))
                    ItemPointerCopy(tid, &slot->tts_tid);
            }
            pdb_tam_finish_heap(slot);
            return true;
        }
        if (f->kind == PDB_TAM_KIND_PAYLOAD)
        {
            /* A payload row is addressed by its edge id (bit 31 set), or by a
             * staged address for a version this transaction wrote.  A
             * plain address names the committed container: the one the
             * snapshot sees -- handed out under its staged address when it
             * is this transaction's own -- or, for a read of any version,
             * the committed one with this transaction's versions hidden. */
            int64   handle;
            int64   pl_id = pdb_tam_payload_tid_id(tid, &handle);

            if (pl_id == 0)
                return false;
            if (handle >= 0)
            {
                if (!pdb_tam_payload_row_staged(handle, slot))
                    return false;
            }
            else
            {
                if (!pdb_tam_payload_row(any ? pdb_tam_fetch_committed_view(f) : view,
                                         pl_id, slot))
                    return false;
                if (!pdb_tid_is_staged(&slot->tts_tid))
                    ItemPointerCopy(tid, &slot->tts_tid);
            }
            pdb_tam_finish_heap(slot);
            return true;
        }

        if (pdb_tid_is_staged(tid))
        {
            /* An edge version this transaction wrote, whatever the snapshot. */
            GsRow   row;
            int64   owner;

            if (!graph_store_edge_staged(pdb_tid_staged_handle(tid), &owner, &row))
                return false;
            if (!pdb_tam_edge_row(&f->judge, snapshot, slot, owner, row.nbr, row.edge_type,
                                  row.edge_id, 0, row.graph_id, row.in_default != 0))
                return false;
            ItemPointerCopy(tid, &slot->tts_tid);
            pdb_tam_finish_heap(slot);
            return true;
        }

        if (pdb_tid_tier(tid) == PDB_TID_TIER_DELTA)
        {
            /* An id address: the row by its edge id.  Under the snapshot, the
             * current row, handed out under its staged address when it is
             * this transaction's own.  For a read of any version, the
             * committed one with this transaction's writes hidden, a later
             * committed DEL notwithstanding: the version that a change
             * this transaction made displaced (pdb_tid_for_staged). */
            GsRow   row;
            int64   owner, handle;
            int64   eid = pdb_tid_index(tid);

            if (!(any ? graph_store_view_last_row_by_edge_id(pdb_tam_fetch_committed_view(f),
                                                             eid, &owner, &row)
                      : graph_store_view_row_by_edge_id(view, eid, &owner, &row)))
                return false;
            if (!pdb_tam_edge_row(&f->judge, snapshot, slot, owner, row.nbr, row.edge_type,
                                  row.edge_id, 0, row.graph_id, row.in_default != 0))
                return false;
            if (!any && graph_store_edge_staged_last(view, eid, &handle))
                pdb_tid_for_staged(&slot->tts_tid, handle);
            else
                ItemPointerCopy(tid, &slot->tts_tid);
            pdb_tam_finish_heap(slot);
            return true;
        }

        index = pdb_tid_index(tid);

        /*
         * A base address: O(log n) -- graph_store_entry_at binary-searches
         * offsets[], a prefix sum, for the run holding this global index.
         * Walking every node's run to accumulate counts would be O(n) per
         * TID and lose to a B-tree.  The base entry is the row only while
         * the view has nothing for its edge: a visible delete or re-add
         * moved the row out of the base.
         */
        {
            int64   owner, nbr, eid;
            int16   type;
            int8    dir;
            int32   gid = 1;
            bool    indef = true;

            if (!graph_store_entry_at(index, &owner, &nbr, &type, &eid, &dir))
                return false;       /* TID beyond the end of the base */
            if (!any && graph_store_view_touches_edge(view, eid))
                return false;
            (void) graph_store_entry_membership_at(index, &gid, &indef);
            if (!pdb_tam_edge_row(&f->judge, snapshot, slot, owner, nbr, type, eid, dir, gid,
                                  indef))
                return false;
        }
        ItemPointerCopy(tid, &slot->tts_tid);
        pdb_tam_finish_heap(slot);
        return true;
    }
}

static void pdb_tam_lock_edge_for_write(int64 edge_id, bool wait);

/* ---- tuple access -------------------------------------------------------- */

/*
 * tuple_fetch_row_version — resolve a TID outside an index scan.
 *
 * Shares pdb_tam_index_fetch_tuple's resolution: same TID, same row, or the
 * two paths could disagree and a Tid Scan would return something a Seq Scan
 * does not -- a wrong answer with no error, the failure an access method
 * must never have.  So the code path is shared rather than reimplemented.
 */
static bool
pdb_tam_tuple_fetch_row_version(Relation rel, ItemPointer tid,
                                Snapshot snapshot, TupleTableSlot *slot)
{
    IndexFetchTableData *fetch;
    bool call_again = false;
    bool found;

    pdb_rls_lock_refuse(rel, "fetch from");
    fetch = pdb_tam_index_fetch_begin(rel);
    found = pdb_tam_index_fetch_tuple(fetch, tid, snapshot, slot,
                                      &call_again, NULL);
    pdb_tam_index_fetch_end(fetch);
    return found;
}

/*
 * tuple_tid_valid — is this TID within the addressable range?
 *
 * Called by Tid Scan BEFORE fetching.  Range-checks without resolving: a
 * base TID needs a non-negative index and a plain id address a
 * positive edge id; staged and registry addresses pass, and the fetch
 * resolves them or finds them gone.
 */
static bool
pdb_tam_tuple_tid_valid(TableScanDesc scan, ItemPointer tid)
{
    if (!ItemPointerIsValid(tid))
        return false;
    if (pdb_tid_is_staged(tid) || pdb_tid_is_registered(tid))
        return true;                        /* a node version, or a large node id */
    if (pdb_tid_tier(tid) == PDB_TID_TIER_DELTA)
        return pdb_tid_index(tid) > 0;      /* an edge id */
    return pdb_tid_index(tid) >= 0;
}

static void
pdb_tam_tuple_get_latest_tid(TableScanDesc scan, ItemPointer tid)
{
    pdb_rls_lock_refuse(scan->rs_rd, "fetch from");
    PDB_TAM_STUB(tuple_get_latest_tid);
}

static bool
pdb_tam_tuple_satisfies_snapshot(Relation rel, TupleTableSlot *slot,
                                 Snapshot snapshot)
{
    /*
     * The base is visible as a whole.
     *
     * Every edge in the CSR base is older than the build's transaction
     * horizon (graph_store_get_build_xid_horizon) by construction: a build
     * moves a change into the base only when every snapshot already sees
     * it, and anything written since lives in the delta.  So a base tuple
     * is visible to every snapshot, and the base stores no per-tuple
     * visibility metadata.
     *
     * Segments a minor fold wrote hold committed entries and are read as
     * built, like the base.  Delta and staging entries carry their writer's transaction
     * id, and the scan and fetch paths apply the snapshot to them when they
     * resolve a row (graph_store_delta_view_open).  A slot this access
     * method filled therefore already holds a row its view saw as visible;
     * this callback does not re-check it.
     */
    return true;
}

static TransactionId
pdb_tam_index_delete_tuples(Relation rel, TM_IndexDeleteOp *delstate)
{ PDB_TAM_STUB(index_delete_tuples); }

/* ---- modification -------------------------------------------------------- */

/*
 * Is an edge id live under a snapshot -- a row its reader could return?
 * The access method's own resolution: the view (the delta and this
 * backend's staging), then the base's edge-id section.  Opening a view per
 * probe is cheap: the delta index is cached by the SHARED delta's state
 * and this backend's staging has its own live index.  An insert's
 * uniqueness asks the store instead (graph_store_edge_id_held): no
 * snapshot sees a writer still committing.
 */
static bool
pdb_tam_edge_live_under(Snapshot snapshot, int64 edge_id)
{
    GsDeltaView *v;
    bool         live;

    int64        owner;
    GsRow        row;
    int64        pos;

    (void) graph_store_ensure_loaded();     /* no base: the view alone decides */
    v = graph_store_delta_view_open(snapshot);
    /* The access method's own order.  A live row outside the base (delta,
     * staging, segments) first: graph_store_view_touches_edge is for a
     * caller that HOLDS the base entry, and answers "still the base row"
     * for an edge the base never had -- asked first, it would make every
     * edge inserted since the last build read as absent.  Then a base
     * entry the view has neither deleted nor moved. */
    live = graph_store_view_row_by_edge_id(v, edge_id, &owner, &row);
    if (!live && graph_store_edge_index_lookup(edge_id, &pos))
        live = !graph_store_view_touches_edge(v, edge_id);
    graph_store_delta_view_close(v);
    return live;
}

static bool
pdb_tam_edge_live(int64 edge_id)
{
    return pdb_tam_edge_live_under(GetActiveSnapshot(), edge_id);
}

/*
 * pdb_tam_next_edge_id -- the next edge id no live edge holds: the
 * sequence's next value, drawn again past any id an explicit-id insert left
 * ahead of it.  Held as the insert's check holds it
 * (graph_store_edge_id_held): the latest committed state, this
 * transaction's own writes and the writers still committing, so an id
 * another session committed since this statement began is passed over, as
 * a fresh statement's snapshot passed it over.  An id another transaction
 * holds unpublished is drawn, and whichever commits second refuses.
 *
 * Reads the store directly because it runs per row.  A planned probe is
 * planned once, against the table as it stood: on a store with few edges
 * that plan is a scan, and a bulk insert's own rows grow under it.  The
 * caller needs what the probe needed, SELECT on the topology: the ids it
 * skips say which ids are held.
 */
int64
pdb_tam_next_edge_id(void)
{
    Oid     seq = pdb_relid("pdb_edge_id_seq");
    Oid     topology = pdb_relid("pdb_edges_topology");
    int64   id;

    if (!OidIsValid(seq) || !OidIsValid(topology))
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_TABLE),
                 errmsg("pdb_edge_id_seq or pdb_edges_topology is missing"),
                 errhint("Install the extension's current SQL.")));
    id = nextval_internal(seq, true);
    if (pg_class_aclcheck(topology, GetUserId(), ACL_SELECT) != ACLCHECK_OK)
        aclcheck_error(ACLCHECK_NO_PRIV, OBJECT_TABLE, "pdb_edges_topology");
    while (graph_store_edge_id_held(id, false))
        id = nextval_internal(seq, true);
    return id;
}

/*
 * n node ids from pdb_node_id_seq, in draw order, each passing over an id
 * a node holds as the insert's own check finds it (graph_store_node_exists
 * under SnapshotAny: the latest committed state and this transaction's own
 * writes), so an id committed after the caller's snapshot is passed over
 * where the insert would refuse it.  An id another transaction is still
 * inserting is not published until it commits: the insert waits on the
 * id's lock and then refuses it, as one row's insert does.  The caller
 * needs what one row's NOT EXISTS needed, SELECT on the nodes: the ids it
 * passes over say which are held.
 */
void
pdb_tam_next_node_ids(int64 *ids, int n)
{
    Oid         seq = pdb_relid("pdb_node_id_seq");
    Oid         nodes = pdb_relid("pdb_nodes");
    GsDeltaView *view;
    int         i;

    if (!OidIsValid(seq) || !OidIsValid(nodes))
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_TABLE),
                 errmsg("pdb_node_id_seq or pdb_nodes is missing"),
                 errhint("Install the extension's current SQL.")));
    if (pg_class_aclcheck(nodes, GetUserId(), ACL_SELECT) != ACLCHECK_OK)
        aclcheck_error(ACLCHECK_NO_PRIV, OBJECT_TABLE, "pdb_nodes");
    /* nextval()'s own privilege check, asked once for the batch: the draws
     * below skip it, and the rest of nextval_internal's checks run each time. */
    if (pg_class_aclcheck(seq, GetUserId(), ACL_USAGE | ACL_UPDATE) != ACLCHECK_OK)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("permission denied for sequence %s", get_rel_name(seq))));
    view = graph_store_delta_view_open(SnapshotAny);
    PG_TRY();
    {
        for (i = 0; i < n; i++)
        {
            int64       id = nextval_internal(seq, false);

            while (graph_store_node_exists(view, id))
                id = nextval_internal(seq, false);
            ids[i] = id;
        }
    }
    PG_FINALLY();
    {
        graph_store_delta_view_close(view);
    }
    PG_END_TRY();
}

PG_FUNCTION_INFO_V1(pdb_next_edge_id);
Datum
pdb_next_edge_id(PG_FUNCTION_ARGS)
{
    (void) fcinfo;
    PG_RETURN_INT64(pdb_tam_next_edge_id());
}

/* The next node id no node holds: pdb_tam_next_node_ids for one. */
PG_FUNCTION_INFO_V1(pdb_next_node_id);
Datum
pdb_next_node_id(PG_FUNCTION_ARGS)
{
    int64       id;

    (void) fcinfo;
    pdb_tam_next_node_ids(&id, 1);
    PG_RETURN_INT64(id);
}

/* A properties value as the store keeps it: detoasted, and without its
 * top-level nulls -- a property set to null is a property not set, as
 * Cypher and the SQL storage functions store it.  Every row reaches the
 * store through here, a raw INSERT and COPY included. */
static void *
pdb_tam_stored_props(Datum props)
{
    return DatumGetPointer(pdb_props_drop_nulls(PointerGetDatum(PG_DETOAST_DATUM(props))));
}

/*
 * A topology graph's rows follow its source tables, so a write here has no
 * source row: a new node would count and never read, a value set would read
 * back as the source's, and the next refresh would undo either.  Refused where
 * every writer meets, Cypher, SQL and COPY alike, and passed only by the sync,
 * which is what writes them.  The flag is SET LOCAL by the sync and any session
 * can set it: this guards against accident, as the mapped guards do.  On a
 * database with no such graph it costs one integer comparison.
 */
static void
pdb_tam_refuse_external(int32 gid)
{
    if (plexaridb_mapped_sync_in_progress || !pdb_external_graph(gid))
        return;
    ereport(ERROR,
            (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
             errmsg("graph %d reads its rows from its source tables, and this write has no source row",
                    gid),
             errhint("Write to the source table.  A refresh brings the change into the graph.")));
}

/* The same, for a node an update or a delete names by id. */
static void
pdb_tam_refuse_external_node(int64 nid, Snapshot snapshot)
{
    PdbTamPropsReader *r;

    if (plexaridb_mapped_sync_in_progress || !pdb_external_any())
        return;
    r = pdb_tam_props_reader_open(snapshot);
    if (r != NULL)
    {
        if (pdb_tam_node_row(r->view, nid, r->nslot, false, PDB_SOURCE_NO))
            pdb_tam_refuse_external(DatumGetInt32(r->nslot->tts_values[PDB_TAM_NODE_GRAPH_COL]));
        pdb_tam_props_reader_close(r);
    }
}

/* The same, for an edge's payload, which names its edge by id.  An edge this
 * transaction has not created yet has no row: its topology write answers.
 * The access method's own order (pdb_tam_edge_live): a live row outside the
 * base, then a base entry the view has neither deleted nor moved. */
static void
pdb_tam_refuse_external_edge(int64 edge_id, Snapshot snapshot)
{
    GsDeltaView *view;
    GsRow   row;
    int64   owner, pos;
    int32   gid = 0;
    bool    indef;
    bool    found = false;

    if (plexaridb_mapped_sync_in_progress || !pdb_external_any())
        return;
    (void) graph_store_ensure_loaded();
    view = graph_store_delta_view_open(snapshot);
    if (graph_store_view_row_by_edge_id(view, edge_id, &owner, &row))
    {
        gid = row.graph_id;
        found = true;
    }
    else if (graph_store_edge_index_lookup(edge_id, &pos) &&
             !graph_store_view_touches_edge(view, edge_id))
        found = graph_store_entry_membership_at(pos, &gid, &indef);
    graph_store_delta_view_close(view);
    if (found)
        pdb_tam_refuse_external(gid);
}

/*
 * The writes are counted in the table's statistics as a heap counts its
 * own, so autovacuum sees the changes and ANALYZEs the table in its worker,
 * outside every user's statement.  Without the counts the tables would
 * never reach an autovacuum threshold, and their statistics would stay
 * fresh only through an explicit ANALYZE.
 */
static inline void
pdb_tam_count_insert(Relation rel)
{
    pgstat_count_heap_insert(rel, 1);
}

static inline TM_Result
pdb_tam_counted_delete(Relation rel)
{
    pgstat_count_heap_delete(rel);
    return TM_Ok;
}

static inline TM_Result
pdb_tam_counted_update(Relation rel)
{
#if PG_VERSION_NUM >= 160000
    pgstat_count_heap_update(rel, false, false);
#else
    pgstat_count_heap_update(rel, false);
#endif
    return TM_Ok;
}

/*
 * A row written to pdb_nodes or pdb_edge_payload carries properties that are
 * a JSON object (pdb_props_require_object), or an SQL NULL.  An UPDATE that
 * leaves the properties as they were is not refused for them: when the new
 * value is not an object, it is compared with the row's current one, read
 * from the store under the statement's snapshot, and only a changed value is
 * refused (compared as jsonb values).  No writer stores a non-object now,
 * so the comparison serves a row stored before the check existed.  An
 * object costs one header read and no store read.
 */
static void
pdb_tam_require_object_properties(TupleTableSlot *slot, int kind, bool updating)
{
    int         col;
    bool        is_node;

    if (kind == PDB_TAM_KIND_NODE)
    {
        col = PDB_TAM_NODE_PROPS_COL;
        is_node = true;
    }
    else if (kind == PDB_TAM_KIND_PAYLOAD)
    {
        col = PDB_TAM_PAYLOAD_PROPS_COL;
        is_node = false;
    }
    else
        return;

    slot_getallattrs(slot);
    if (slot->tts_isnull[col] || pdb_props_is_object(slot->tts_values[col]))
        return;
    if (updating && !slot->tts_isnull[0])
    {
        int64       id = DatumGetInt64(slot->tts_values[0]);
        Jsonb      *now = (Jsonb *) pdb_tam_stored_props(slot->tts_values[col]);
        Jsonb      *was = NULL;
        GsDeltaView *v = graph_store_delta_view_open(GetActiveSnapshot());

        if (is_node)
            was = graph_store_node_props_jsonb(v, id, -1);
        else
        {
            char       *bytes;
            uint32      len;
            bool        wnull;
            float4      w;
            void       *p = NULL;

            if (graph_store_edge_props(v, id, &bytes, &len))
                graph_store_props_decode(bytes, len, &p, &wnull, &w);
            was = (Jsonb *) p;
        }
        graph_store_delta_view_close(v);
        /* jsonb equality, not bytes: the store rebuilds the value from
         * its own encoding, so the same value need not come back byte
         * for byte. */
        if (was != NULL && now != NULL &&
            DatumGetBool(DirectFunctionCall2(jsonb_eq, JsonbPGetDatum(was),
                                             JsonbPGetDatum(now))))
            return;
    }
    pdb_props_require_object(slot->tts_values[col], is_node);
}

static void
pdb_tam_tuple_insert(Relation rel, TupleTableSlot *slot, CommandId cid,
                     int options, BulkInsertState bistate)
{
    int         kind;
    int64   from_node;
    int64   to_node;
    int16   type_id;
    int64   edge_id;
    int32   graph_id;
    bool    in_default;

    pdb_rls_lock_refuse(rel, "insert into");
    kind = pdb_store_relation_require(rel, "An INSERT");
    graph_store_require_delta_slot();   /* the row's only home must exist */

    /*
     * The store is authoritative for this row: there is no heap row
     * behind it, and the delta and its journal are the only copy.
     *
     * Everything hard already lives below this function. Staging is
     * transactional (published to the shared delta at PRE_COMMIT,
     * discarded on abort), durable (the journal is fsynced),
     * identified (edge_id through the whole chain), crash-recoverable
     * (the journal is replayed), carried into the next base by a build,
     * and visible to this transaction's own reads (a view includes the
     * transaction's staged entries).  All this function does is extract
     * the row's columns, mint an identity, and stage.
     */

    /*
     * Store mode (plexaridb.csr_wal_enabled on) is a hard requirement,
     * not a preference.  In cache mode the delta is discarded by every
     * rebuild from the heap, so an edge written through this access method
     * -- which has no heap row -- would be silently deleted by the next
     * rebuild.  A build from the store itself, which carries such an edge
     * into the new base, runs only in store mode.
     */
    if (!plexaridb_csr_wal_enabled)
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("pdb_graph_am: INSERT requires store mode"),
                 errdetail("plexaridb.csr_wal_enabled is off. In cache mode "
                           "the CSR is rebuilt from pdb_edges, and an edge "
                           "written through this table has no pdb_edges row "
                           "-- the next rebuild would silently delete it."),
                 errhint("SET plexaridb.csr_wal_enabled = on (postgresql.conf "
                         "or ALTER SYSTEM; reload) to enable durable "
                         "CSR-native writes.")));


    slot_getallattrs(slot);
    pdb_tam_require_object_properties(slot, kind, false);

    /* Under a tenant, a node row reaches the store only carrying the
     * tenant's tag: the node trigger stamps, this backs it up for a write
     * that skipped it (tenant_guard.c).  A payload row may carry no tag, but
     * never another tenant's.  It never stamps. */
    if (pdb_tenant_active())
    {
        slot_getallattrs(slot);
        if (kind == PDB_TAM_KIND_NODE)
            pdb_tenant_store_backstop(slot->tts_values[2], slot->tts_isnull[2], "node");
        else if (kind == PDB_TAM_KIND_PAYLOAD)
            pdb_tenant_payload_backstop(slot->tts_values[1], slot->tts_isnull[1]);
    }

    if (kind == PDB_TAM_KIND_NODE)
    {
        /* A node: its identity and its container as one record.  The same
         * store call serves an insert and an update of one id (the last
         * record wins), so a second insert for a live id is refused here
         * rather than silently replacing it, with the unique violation a
         * primary key would raise.  Two inserts of one id serialize on the
         * node's lock, and the check reads the latest committed state and
         * this transaction's own writes, so the second waits for the first
         * and then fails, as it would against a unique index. */
        int64   nid, handle;
        const char *labels[PDB_TAM_MAX_LABELS];
        int     nlabels;
        char   *tname;
        bool    exists;

        slot_getallattrs(slot);
        pdb_tam_refuse_external(slot->tts_isnull[PDB_TAM_NODE_GRAPH_COL] ? 1
                                : DatumGetInt32(slot->tts_values[PDB_TAM_NODE_GRAPH_COL]));
        if (slot->tts_isnull[0])
            ereport(ERROR,
                    (errcode(ERRCODE_NOT_NULL_VIOLATION),
                     errmsg("pdb_graph_am: a node row needs its node_id")));
        if (slot->tts_isnull[1])
            ereport(ERROR,
                    (errcode(ERRCODE_NOT_NULL_VIOLATION),
                     errmsg("pdb_graph_am: a node row needs its node_type")));
        if (!slot->tts_isnull[3])
            ereport(ERROR,
                    (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                     errmsg("pdb_graph_am: a node's embedding is not stored here"),
                     errhint("Embeddings live in their own table, pdb_node_embeddings.")));
        nid = DatumGetInt64(slot->tts_values[0]);
        if (nid <= 0)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("pdb_graph_am: node_id must be positive"),
                     errdetail("The row has %lld; 0 and negative ids are the access method's own sentinels.", (long long) nid)));
        if (VARSIZE_ANY_EXHDR(PG_DETOAST_DATUM(slot->tts_values[1])) >= PDB_STORE_NODE_TYPE_NAME_LEN)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("pdb_graph_am: a node_type is at most %d bytes", PDB_STORE_NODE_TYPE_NAME_LEN - 1),
                     errdetail("The store's type table holds the name whole; a longer one would be cut.")));
        nlabels = pdb_tam_node_labels(slot, labels);
        /* The stripe at KEY SHARE strength: an insert waits for a delete or
         * a FOR UPDATE of a node in the stripe (a delete then a reinsert of
         * one id still serializes), never for another insert or an update,
         * so bulk writers neither queue nor deadlock on each other.  Two
         * inserts of one id meet on the id's mark, the second waiting for
         * the first (pdb_tam_node_insert_mark); past the marks a
         * transaction keeps, the check below claims the id and whichever
         * commits second refuses (graph_store_node_id_held, gs_claim). */
        (void) pdb_tam_node_lock(rel, nid, AccessShareLock, LockWaitBlock);
        pdb_tam_node_insert_mark(nid);
        exists = graph_store_node_id_held(nid, true);
        if (exists)
            ereport(ERROR,
                    (errcode(ERRCODE_UNIQUE_VIOLATION),
                     errmsg("duplicate key value violates unique constraint \"pdb_nodes_pkey\""),
                     errdetail("Key (node_id)=(%lld) already exists.", (long long) nid),
                     errtableconstraint(rel, "pdb_nodes_pkey")));
        tname = TextDatumGetCString(slot->tts_values[1]);
        handle = graph_store_node_write(nid, tname,
                                        slot->tts_isnull[4] ? 1 : DatumGetInt32(slot->tts_values[4]),
                                        slot->tts_isnull[8] ? true : DatumGetBool(slot->tts_values[8]),
                                        slot->tts_isnull[5] ? 0 : (int64) DatumGetTimestamp(slot->tts_values[5]),
                                        slot->tts_isnull[6] ? 0 : (int64) DatumGetTimestamp(slot->tts_values[6]),
                                        (uint8) ((slot->tts_isnull[5] ? 1 : 0) | (slot->tts_isnull[6] ? 2 : 0)),
                                        labels, nlabels,
                                        slot->tts_isnull[2] ? NULL : pdb_tam_stored_props(slot->tts_values[2]), 0);
        pdb_tid_for_staged(&slot->tts_tid, handle);
        (void) cid; (void) options; (void) bistate;
        pdb_tam_count_insert(rel);
        return;
    }

    if (kind == PDB_TAM_KIND_PAYLOAD)
    {
        /* (edge_id, properties, weight): a version for an edge that exists
         * or is being created in this transaction (the owner resolves at
         * publish if it must); a second row for the same id raises the
         * unique violation a primary key on edge_id would.  The id's mark
         * first, then the latest committed state, the writers still
         * committing and this transaction's own writes, not the
         * statement's snapshot: under REPEATABLE READ a payload another
         * transaction committed since is still a duplicate, as a unique
         * index finds it.  The commit checks again for a writer that
         * staged the same id beside this one (graph_store_payload_held). */
        int64   pl_id, handle;
        ItemPointerData probe;

        if (slot->tts_isnull[0])
            ereport(ERROR,
                    (errcode(ERRCODE_NOT_NULL_VIOLATION),
                     errmsg("pdb_graph_am: a payload row needs its edge_id")));
        pl_id = DatumGetInt64(slot->tts_values[0]);
        pdb_tid_for_edge(&probe, pl_id);    /* refuses an id no relationship can carry */
        pdb_tam_refuse_external_edge(pl_id, GetActiveSnapshot());
        pdb_tam_payload_mark(pl_id);
        if (graph_store_payload_held(pl_id))
        {
            ereport(ERROR,
                    (errcode(ERRCODE_UNIQUE_VIOLATION),
                     errmsg("duplicate key value violates unique constraint \"pdb_edge_payload_pkey\""),
                     errdetail("Key (edge_id)=(%lld) already exists.", (long long) pl_id)));
        }
        handle = graph_store_edge_props_stage(pl_id,
                                              slot->tts_isnull[1] ? NULL : pdb_tam_stored_props(slot->tts_values[1]),
                                              slot->tts_isnull[2],
                                              slot->tts_isnull[2] ? 0 : DatumGetFloat4(slot->tts_values[2]),
                                              false, GS_PROPS_INSERT);
        pdb_tid_for_staged(&slot->tts_tid, handle);    /* the version just staged */
        (void) cid; (void) options; (void) bistate;
        pdb_tam_count_insert(rel);
        return;
    }

    /* Every column of the topology is NOT NULL, and PostgreSQL checks that
     * before a row reaches the access method -- the id included: every
     * writer draws it from pdb_edge_id_seq itself.  A NULL here is a caller
     * that skipped the check; it is refused, not filled in. */
    {
        TupleDesc   td = RelationGetDescr(rel);
        int         c;

        for (c = 0; c < PDB_TAM_NATTS; c++)
            if (slot->tts_isnull[c])
                ereport(ERROR,
                        (errcode(ERRCODE_NOT_NULL_VIOLATION),
                         errmsg("pdb_graph_am: an edge row's %s cannot be NULL",
                                NameStr(TupleDescAttr(td, c)->attname))));
    }

    edge_id   = DatumGetInt64(slot->tts_values[0]);
    from_node = DatumGetInt64(slot->tts_values[1]);
    to_node   = DatumGetInt64(slot->tts_values[2]);
    type_id   = DatumGetInt16(slot->tts_values[3]);
    graph_id  = DatumGetInt32(slot->tts_values[4]);
    pdb_tam_refuse_external(graph_id);
    in_default = DatumGetBool(slot->tts_values[5]);

    /* Identity is unique at INSERT, as a primary key would make it: an id
     * a relationship holds is refused with the unique violation a key
     * would raise, not staged as a second edge under the same id.  Held
     * by the latest committed state, not the statement's snapshot: under
     * REPEATABLE READ an id another session committed since is still
     * held.  And by a writer still committing; one that stages the id
     * beside this transaction meets it at the commit, which checks again
     * (graph_store_edge_id_held). */
    if (edge_id != 0 && graph_store_edge_id_held(edge_id, true))
        ereport(ERROR,
                (errcode(ERRCODE_UNIQUE_VIOLATION),
                 errmsg("duplicate key value violates edge identity"),
                 errdetail("Key (edge_id)=(%lld) already exists.",
                           (long long) edge_id)));

    {
        ItemPointerData probe;

        pdb_tid_for_edge(&probe, edge_id);  /* refuses an id no address can carry */
    }

    /* Stage both directions; PRE_COMMIT publishes to WAL, the journal and
     * the shared delta. An abort discards.  The row's address is the staged
     * version's (pdb_tid_for_staged): an AFTER ROW trigger reads the row
     * back by it at the end of the statement, and RETURNING ctid shows it.
     * It is good for this transaction only. */
    pdb_tid_for_staged(&slot->tts_tid,
                       graph_store_delta_add_edge_ext(from_node, to_node, type_id, edge_id,
                                                      graph_id, in_default));

    (void) cid;
    (void) options;
    (void) bistate;
    pdb_tam_count_insert(rel);
}

/*
 * What a node's new version records of the row it replaces (graph_store_
 * props_changed), read with the node's lock held: this transaction's own
 * latest version, else the latest committed one, built as every reader
 * builds a row, so a base node's row is its columns and record.  Zero --
 * the version says nothing -- unless type, labels and membership are the
 * same and both property values are objects.  The row is built in its own
 * context: the new row's values may still point into the shared one.  A
 * topology graph's node is not read: its update is refused before this,
 * and the sync's own write is not compared.
 */
static int16
pdb_tam_node_changed(Relation rel, int64 nid, TupleTableSlot *slot,
                     const char **labels, int nlabels, void *new_props)
{
    static MemoryContext replaced_cxt = NULL;
    MemoryContext   old;
    TupleTableSlot *prev;
    GsDeltaView    *view;
    int64           reads = pdb_tam_node_props_read_count;
    int16           changed = 0;

    /* A topology graph's node reaches here only from the sync (the update
     * refused it otherwise), and its version says nothing. */
    if (!plexaridb_node_changed_keys || new_props == NULL ||
        plexaridb_mapped_sync_in_progress)
        return 0;
    if (replaced_cxt == NULL)
        replaced_cxt = AllocSetContextCreate(TopMemoryContext, "pdb_graph_am replaced row",
                                    ALLOCSET_DEFAULT_SIZES);
    MemoryContextReset(replaced_cxt);    /* what an error left */
    old = MemoryContextSwitchTo(replaced_cxt);
    prev = MakeSingleTupleTableSlot(RelationGetDescr(rel), &TTSOpsVirtual);
    view = graph_store_delta_view_open(SnapshotAny);
    if (pdb_tam_node_row_impl(view, nid, prev, true) &&
        !prev->tts_isnull[1] && !prev->tts_isnull[2] && !prev->tts_isnull[7] &&
        strcmp(TextDatumGetCString(prev->tts_values[1]),
               slot->tts_isnull[1] ? "" : TextDatumGetCString(slot->tts_values[1])) == 0 &&
        (prev->tts_isnull[4] ? 1 : DatumGetInt32(prev->tts_values[4])) ==
            (slot->tts_isnull[4] ? 1 : DatumGetInt32(slot->tts_values[4])) &&
        (prev->tts_isnull[8] ? true : DatumGetBool(prev->tts_values[8])) ==
            (slot->tts_isnull[8] ? true : DatumGetBool(slot->tts_values[8])))
    {
        Datum  *elems;
        bool   *nulls;
        int     n = 0, i;
        bool    same;

        deconstruct_array(DatumGetArrayTypeP(prev->tts_values[7]), TEXTOID, -1, false,
                          TYPALIGN_INT, &elems, &nulls, &n);
        same = n == nlabels;
        for (i = 0; same && i < n; i++)
            same = !nulls[i] && strcmp(TextDatumGetCString(elems[i]), labels[i]) == 0;
        if (same)
            changed = graph_store_props_changed(
                PG_DETOAST_DATUM(prev->tts_values[2]), new_props);
    }
    graph_store_delta_view_close(view);
    ExecDropSingleTupleTableSlot(prev);
    MemoryContextSwitchTo(old);
    MemoryContextReset(replaced_cxt);
    pdb_tam_node_props_read_count = reads;      /* not a row a statement read */
    return changed;
}

/* INSERT ... ON CONFLICT: PostgreSQL arbitrates it on a unique B-tree, and
 * none can be built over this access method, whose rows' ids are unique by
 * its own rule, checked at insert.  Refused with its own message rather
 * than the generic one pdb_tam_unimplemented gives. */
static void
pdb_tam_tuple_insert_speculative(Relation rel, TupleTableSlot *slot,
                                 CommandId cid, int options,
                                 BulkInsertState bistate, uint32 specToken)
{
    pdb_rls_lock_refuse(rel, "insert into");
    (void) slot;
    (void) cid;
    (void) options;
    (void) bistate;
    (void) specToken;
    ereport(ERROR,
            (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
             errmsg("INSERT ... ON CONFLICT is not supported on \"%s\"",
                    RelationGetRelationName(rel)),
             errdetail("A table on the graph access method has no unique index for ON CONFLICT "
                       "to arbitrate on; a duplicate id is refused at insert."),
             errhint("Insert with WHERE NOT EXISTS, or absorb the unique violation the "
                     "duplicate raises.")));
}

static void
pdb_tam_tuple_complete_speculative(Relation rel, TupleTableSlot *slot,
                                   uint32 specToken, bool succeeded)
{ PDB_TAM_STUB(tuple_complete_speculative); }

static void
pdb_tam_multi_insert(Relation rel, TupleTableSlot **slots, int nslots,
                     CommandId cid, int options, BulkInsertState bistate)
{
    int i;

    pdb_rls_lock_refuse(rel, "insert into");
    (void) pdb_store_relation_require(rel, "A COPY or bulk insert");

    /* COPY and the bulk loaders: each row is one staged ADD, the same
     * path a single INSERT takes. */
    for (i = 0; i < nslots; i++)
        pdb_tam_tuple_insert(rel, slots[i], cid, options, bistate);
}

/*
 * The node a Cypher DETACH DELETE is removing for a role that row security
 * confines, while the statements that remove its row run.  The caller's
 * DETACH has already removed every relationship of the node it can see, so
 * a relationship the store still finds is one the policies hide.  The
 * store's refusal (an edge still names the node) is then raised as the
 * documented DETACH refusal, SQLSTATE 42501, which names neither the
 * relationship nor the node in its message or detail.
 *
 * Only C code in this library sets it (pdb_detach_hidden_push), so SQL
 * cannot.  A nested Cypher statement inside the window, run by a trigger
 * on the graph tables, sets its own node and restores this one when it
 * ends, so the window is saved and restored, never just cleared.  The
 * transaction callbacks drop a window whose subtransaction or transaction
 * aborts without passing the restore.
 */
static int64 detach_hidden_node = 0;
static int   detach_hidden_level = 0;   /* transaction nesting level that set it */
static bool  detach_hidden_callbacks = false;

static void
detach_hidden_xact(XactEvent event, void *arg)
{
    (void) event;
    (void) arg;
    detach_hidden_node = 0;
    detach_hidden_level = 0;
}

static void
detach_hidden_subxact(SubXactEvent event, SubTransactionId mySubid,
                      SubTransactionId parentSubid, void *arg)
{
    (void) mySubid;
    (void) parentSubid;
    (void) arg;
    /* A window set inside the subtransaction that aborts ends with it. */
    if (event == SUBXACT_EVENT_ABORT_SUB && detach_hidden_node != 0 &&
        detach_hidden_level >= GetCurrentTransactionNestLevel())
    {
        detach_hidden_node = 0;
        detach_hidden_level = 0;
    }
}

/*
 * pdb_detach_hidden_push - open the window for node_id and return the
 * window it replaces, for pdb_detach_hidden_pop.  The caller pops in
 * PG_FINALLY.
 */
PdbDetachHiddenSave
pdb_detach_hidden_push(int64 node_id)
{
    PdbDetachHiddenSave save;

    if (!detach_hidden_callbacks)
    {
        RegisterXactCallback(detach_hidden_xact, NULL);
        RegisterSubXactCallback(detach_hidden_subxact, NULL);
        detach_hidden_callbacks = true;
    }
    save.node_id = detach_hidden_node;
    save.level = detach_hidden_level;
    detach_hidden_node = node_id;
    detach_hidden_level = GetCurrentTransactionNestLevel();
    return save;
}

void
pdb_detach_hidden_pop(PdbDetachHiddenSave save)
{
    detach_hidden_node = save.node_id;
    detach_hidden_level = save.level;
}

/*
 * pdb_detach_hidden_refuse - the DETACH DELETE refusal for a relationship
 * the caller cannot see: the same SQLSTATE and message the scoping
 * settings' check raises.  No detail names the node or the relationship.
 */
void
pdb_detach_hidden_refuse(void)
{
    ereport(ERROR,
            (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
             errmsg("DETACH DELETE would delete a relationship the statement cannot see"),
             errdetail("The node has a relationship the row security policies hide."),
             errhint("An administrator must remove that relationship "
                     "before the node can be deleted.")));
}

static TM_Result
pdb_tam_tuple_delete(Relation rel, ItemPointer tid, CommandId cid,
                     Snapshot snapshot, Snapshot crosscheck, bool wait,
                     TM_FailureData *tmfd, bool changingPart)
{
    int         kind;
    int64   from_node, to_node, edge_id;
    int16   type_id;
    int8    dir;

    pdb_rls_lock_refuse(rel, "delete from");
    kind = pdb_store_relation_require(rel, "A DELETE");
    graph_store_require_delta_slot();   /* the row's only home must exist */

    /* Same gate and same reason as tuple_insert: outside store mode the
     * staged delete is discarded by the next rebuild from the heap,
     * silently resurrecting the edge. */
    if (!plexaridb_csr_wal_enabled)
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("pdb_graph_am: DELETE requires store mode"),
                 errhint("SET plexaridb.csr_wal_enabled = on.")));

    if (kind == PDB_TAM_KIND_NODE)
    {
        /* A node's removal, and its payload record with it, under the
         * node's lock at the strength a heap DELETE takes; a change another
         * transaction committed since the caller's snapshot is reported as
         * a heap reports it (pdb_tam_node_recheck).  A node an edge still
         * names is refused, as an ON DELETE RESTRICT foreign key from the
         * edge tables would refuse it. */
        int64   handle;
        int64   nid = pdb_tam_node_tid_id(tid, &handle);

        if (nid <= 0)
            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                     errmsg("pdb_graph_am: TID does not resolve to a node row")));
        pdb_tam_refuse_external_node(nid, snapshot);
        (void) pdb_tam_node_lock(rel, nid, AccessExclusiveLock,
                                 wait ? LockWaitBlock : LockWaitError);
        if (handle < 0)
        {
            TM_Result r = pdb_tam_node_recheck(nid, snapshot, tid, tmfd);

            if (r != TM_Ok)
                return r;
        }
        /* Asked of the latest committed state and this transaction's own
         * writes, after the lock: an edge inserted by a transaction this
         * delete waited for names the node, and the caller's snapshot
         * predates it. */
        if (graph_store_node_has_edges(SnapshotAny, nid))
        {
            /* Inside a confined DETACH DELETE of this very node, the edge
             * is one the caller cannot see (described above the window). */
            if (detach_hidden_node == nid)
                pdb_detach_hidden_refuse();
            ereport(ERROR,
                    (errcode(ERRCODE_FOREIGN_KEY_VIOLATION),
                     errmsg("update or delete on table \"pdb_nodes\" violates foreign key constraint on table \"pdb_edges_topology\""),
                     errdetail("Key (node_id)=(%lld) is still referenced by an edge.",
                               (long long) nid)));
        }
        graph_store_node_remove(nid);
        (void) cid; (void) crosscheck; (void) tmfd; (void) changingPart; (void) wait;
        return pdb_tam_counted_delete(rel);
    }

    if (kind == PDB_TAM_KIND_PAYLOAD)
    {
        /* A tombstone for the edge's payload, under the edge's lock.  The
         * version it removes stays readable by the address the executor
         * holds (pdb_tid_for_staged), for the AFTER trigger and RETURNING. */
        int64   handle;
        int64   pl_id = pdb_tam_payload_tid_id(tid, &handle);

        if (pl_id == 0)
            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                     errmsg("pdb_graph_am: TID does not resolve to a payload row")));
        pdb_tam_refuse_external_edge(pl_id, snapshot);
        pdb_tam_lock_edge_for_write(pl_id, wait);
        pdb_tam_payload_mark(pl_id);
        graph_store_edge_props_stage(pl_id, NULL, true, 0, true, GS_PROPS_UPDATE);
        (void) cid; (void) crosscheck; (void) tmfd; (void) changingPart;
        return pdb_tam_counted_delete(rel);
    }

    /*
     * Resolve the TID to the edge's identity and stage a full-edge DEL --
     * both directions, one edge_id -- through the same PRE_COMMIT chain as
     * inserts. A DELETE whose scan emits BOTH directions of an edge stages
     * the DEL twice; at the build the first DEL frees the id and the second
     * finds nothing, which is a no-op by design.
     *
     * The edge's lock is taken for the write (pdb_tam_lock_edge_for_write),
     * so a second transaction deleting the same edge waits for the first,
     * but there is no MVCC conflict signalling: both stage DELs, and the
     * second is a no-op at the build.  TM_Ok unconditionally is honest for
     * a store whose mutations are commutative deletes-by-identity.
     */
    if (pdb_tid_tier(tid) == PDB_TID_TIER_DELTA)
    {
        /* An id address: the version a staged address names, or the row
         * by its edge id as this statement sees it.  Either stays readable by the
         * address afterwards (pdb_tid_for_staged): a staged version in the
         * staging, a committed one in the store. */
        GsRow   row;
        int64   owner;
        bool    live;

        if (pdb_tid_is_staged(tid))
            live = graph_store_edge_staged(pdb_tid_staged_handle(tid), &owner, &row);
        else
        {
            GsDeltaView *view = graph_store_delta_view_open(snapshot);

            live = graph_store_view_row_by_edge_id(view, pdb_tid_index(tid), &owner, &row);
            graph_store_delta_view_close(view);
        }
        if (!live)
            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                     errmsg("pdb_graph_am: TID does not resolve to a store entry"),
                     errdetail("The row was deleted or the store was rebuilt "
                               "since this scan started.")));
        pdb_tam_refuse_external(row.graph_id);
        pdb_tam_lock_edge_for_write(row.edge_id, wait);
        pdb_tam_tombstone_payload(row.edge_id, snapshot);
        graph_store_delta_remove_edge_ext(owner, row.nbr, row.edge_type, row.edge_id,
                                          row.graph_id, row.in_default != 0);
    }
    else
    {
        int32 gid = 1;
        bool  indef = true;

        if (!graph_store_entry_at(pdb_tid_index(tid), &from_node, &to_node,
                                  &type_id, &edge_id, &dir))
            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                     errmsg("pdb_graph_am: TID does not resolve to a store entry"),
                     errdetail("The store may have been rebuilt since this scan "
                               "started.")));

        /* The TID may name either direction; stage the DEL with the edge's
         * canonical orientation so the build's identity match sees the same
         * shape an ADD produced. */
        (void) graph_store_entry_membership_at(pdb_tid_index(tid), &gid, &indef);
        pdb_tam_refuse_external(gid);
        pdb_tam_lock_edge_for_write(edge_id, wait);
        pdb_tam_tombstone_payload(edge_id, snapshot);
        if (dir == 0)
            graph_store_delta_remove_edge_ext(from_node, to_node, type_id, edge_id, gid, indef);
        else
            graph_store_delta_remove_edge_ext(to_node, from_node, type_id, edge_id, gid, indef);
    }

    (void) rel; (void) cid; (void) snapshot; (void) crosscheck;
    (void) wait; (void) changingPart;
    memset(tmfd, 0, sizeof(*tmfd));
    return pdb_tam_counted_delete(rel);
}

static TM_Result
pdb_tam_tuple_update(Relation rel, ItemPointer otid, TupleTableSlot *slot,
                     CommandId cid, Snapshot snapshot, Snapshot crosscheck,
                     bool wait, TM_FailureData *tmfd, LockTupleMode *lockmode,
#if PG_VERSION_NUM >= 160000
                     TU_UpdateIndexes *update_indexes)
#else
                     bool *update_indexes)
#endif
{
    int         kind;
    int64   old_from, old_to, old_eid;
    int16   old_type;
    int8    old_dir;
    int64   new_from, new_to, new_eid;
    int16   new_type;
    int32   new_gid, old_gid = 1;
    bool    new_indef, old_indef = true;
    Oid     seq_oid;

    pdb_rls_lock_refuse(rel, "update");
    kind = pdb_store_relation_require(rel, "An UPDATE");
    graph_store_require_delta_slot();   /* the row's only home must exist */

    /*
     * UPDATE is DELETE + INSERT by identity, through the same staged chain.
     * An edge has no mutable-in-place form anywhere in the store -- the base
     * is immutable between builds and the delta only appends entries -- so
     * an update ends one version and begins the next, under
     * the same edge id: the id is the relationship's identity, which its
     * properties and every policy that follows it read, and it cannot
     * change (as a node's node_id and a payload row's edge_id cannot).
     */
    if (!plexaridb_csr_wal_enabled)
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("pdb_graph_am: UPDATE requires store mode"),
                 errhint("SET plexaridb.csr_wal_enabled = on.")));

    pdb_tam_require_object_properties(slot, kind, true);

    /* Under a tenant, a node row reaches the store only carrying the
     * tenant's tag: the node trigger stamps, this backs it up for a write
     * that skipped it (tenant_guard.c).  A payload row may carry no tag, but
     * never another tenant's.  It never stamps. */
    if (pdb_tenant_active())
    {
        slot_getallattrs(slot);
        if (kind == PDB_TAM_KIND_NODE)
            pdb_tenant_store_backstop(slot->tts_values[2], slot->tts_isnull[2], "node");
        else if (kind == PDB_TAM_KIND_PAYLOAD)
            pdb_tenant_payload_backstop(slot->tts_values[1], slot->tts_isnull[1]);
    }

    if (kind == PDB_TAM_KIND_NODE)
    {
        /* A new record for the same node (its id is the row's identity
         * and does not change), under the node's lock at the strength a
         * heap UPDATE that keeps the key takes.  A change another
         * transaction committed since the caller's snapshot is reported
         * as a heap reports it (pdb_tam_node_recheck); a version this
         * transaction wrote cannot have one, its lock held since then. */
        int64   handle;
        int64   nid = pdb_tam_node_tid_id(otid, &handle);
        const char *labels[PDB_TAM_MAX_LABELS];
        int     nlabels;
        void   *new_props;

        *lockmode = LockTupleNoKeyExclusive;    /* also what a retry locks with */
        if (nid <= 0)
            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                     errmsg("pdb_graph_am: TID does not resolve to a node row")));
        slot_getallattrs(slot);
        if (!slot->tts_isnull[0] && DatumGetInt64(slot->tts_values[0]) != nid)
            ereport(ERROR,
                    (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                     errmsg("pdb_graph_am: a node's node_id cannot change"),
                     errhint("Delete the row and insert the other node.")));
        pdb_tam_refuse_external_node(nid, snapshot);
        if (!slot->tts_isnull[3])
            ereport(ERROR,
                    (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                     errmsg("pdb_graph_am: a node's embedding is not stored here"),
                     errhint("Embeddings live in their own table, pdb_node_embeddings.")));
        nlabels = pdb_tam_node_labels(slot, labels);
        (void) pdb_tam_node_lock(rel, nid, ExclusiveLock,
                                 wait ? LockWaitBlock : LockWaitError);
        if (handle < 0)
        {
            TM_Result r = pdb_tam_node_recheck(nid, snapshot, otid, tmfd);

            if (r != TM_Ok)
                return r;
        }
        new_props = slot->tts_isnull[2] ? NULL : pdb_tam_stored_props(slot->tts_values[2]);
        handle = graph_store_node_write(nid,
                                        slot->tts_isnull[1] ? "" : TextDatumGetCString(slot->tts_values[1]),
                                        slot->tts_isnull[4] ? 1 : DatumGetInt32(slot->tts_values[4]),
                                        slot->tts_isnull[8] ? true : DatumGetBool(slot->tts_values[8]),
                                        slot->tts_isnull[5] ? 0 : (int64) DatumGetTimestamp(slot->tts_values[5]),
                                        slot->tts_isnull[6] ? 0 : (int64) DatumGetTimestamp(slot->tts_values[6]),
                                        (uint8) ((slot->tts_isnull[5] ? 1 : 0) | (slot->tts_isnull[6] ? 2 : 0)),
                                        labels, nlabels, new_props,
                                        pdb_tam_node_changed(rel, nid, slot, labels, nlabels,
                                                             new_props));
        pdb_tid_for_staged(&slot->tts_tid, handle);
#if PG_VERSION_NUM >= 160000
        *update_indexes = TU_None;
#else
        *update_indexes = false;
#endif
        (void) cid; (void) crosscheck;
        return pdb_tam_counted_update(rel);
    }

    if (kind == PDB_TAM_KIND_PAYLOAD)
    {
        /* A new version of the same edge's payload (the id is the row's
         * identity and does not change), handed out under its own staged
         * address.  The version it replaces stays readable by the address
         * the executor holds (pdb_tid_for_staged). */
        int64   handle;
        int64   pl_id = pdb_tam_payload_tid_id(otid, &handle);
        int64   new_id;

        if (pl_id == 0)
            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                     errmsg("pdb_graph_am: TID does not resolve to a payload row")));
        pdb_tam_refuse_external_edge(pl_id, snapshot);
        slot_getallattrs(slot);
        new_id = slot->tts_isnull[0] ? pl_id : DatumGetInt64(slot->tts_values[0]);
        if (new_id != pl_id)
            ereport(ERROR,
                    (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                     errmsg("pdb_graph_am: a payload row's edge_id cannot change"),
                     errhint("Delete the row and insert one for the other edge.")));
        pdb_tam_lock_edge_for_write(pl_id, wait);
        handle = graph_store_edge_props_stage(pl_id,
                                              slot->tts_isnull[1] ? NULL : pdb_tam_stored_props(slot->tts_values[1]),
                                              slot->tts_isnull[2],
                                              slot->tts_isnull[2] ? 0 : DatumGetFloat4(slot->tts_values[2]),
                                              false, GS_PROPS_UPDATE);
        pdb_tid_for_staged(&slot->tts_tid, handle);
#if PG_VERSION_NUM >= 160000
        *update_indexes = TU_None;
#else
        *update_indexes = false;
#endif
        (void) cid; (void) crosscheck; (void) tmfd; (void) lockmode;
        return pdb_tam_counted_update(rel);
    }

    if (pdb_tid_tier(otid) == PDB_TID_TIER_DELTA)
    {
        /* The version a staged address names, or the row by its edge id
         * as this statement sees it (pdb_tid_for_staged). */
        GsRow   row;
        int64   owner;
        bool    live;

        if (pdb_tid_is_staged(otid))
            live = graph_store_edge_staged(pdb_tid_staged_handle(otid), &owner, &row);
        else
        {
            GsDeltaView *view = graph_store_delta_view_open(snapshot);

            live = graph_store_view_row_by_edge_id(view, pdb_tid_index(otid), &owner, &row);
            graph_store_delta_view_close(view);
        }
        if (!live)
            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                     errmsg("pdb_graph_am: TID does not resolve to a store entry"),
                     errdetail("The row was deleted or the store was rebuilt "
                               "since this scan started.")));
        old_from = owner;
        old_to = row.nbr;
        old_type = row.edge_type;
        old_eid = row.edge_id;
        old_dir = 0;
        old_gid = row.graph_id;
        old_indef = row.in_default != 0;
    }
    else
    {
        if (!graph_store_entry_at(pdb_tid_index(otid), &old_from, &old_to,
                                  &old_type, &old_eid, &old_dir))
            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                     errmsg("pdb_graph_am: TID does not resolve to a store entry"),
                     errdetail("The store may have been rebuilt since this scan "
                               "started.")));
        (void) graph_store_entry_membership_at(pdb_tid_index(otid), &old_gid, &old_indef);
    }

    slot_getallattrs(slot);
    if (slot->tts_isnull[1] || slot->tts_isnull[2])
        ereport(ERROR,
                (errcode(ERRCODE_NOT_NULL_VIOLATION),
                 errmsg("pdb_graph_am: from_node and to_node cannot be NULL")));

    new_from = DatumGetInt64(slot->tts_values[1]);
    new_to   = DatumGetInt64(slot->tts_values[2]);
    new_type = slot->tts_isnull[3] ? -1 : DatumGetInt16(slot->tts_values[3]);
    new_gid  = slot->tts_isnull[4] ? 1 : DatumGetInt32(slot->tts_values[4]);
    pdb_tam_refuse_external(new_gid);
    new_indef = slot->tts_isnull[5] ? true : DatumGetBool(slot->tts_values[5]);

    /* Same identity source as tuple_insert. */
    seq_oid = pdb_relid("pdb_edge_id_seq");
    if (!OidIsValid(seq_oid))
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_TABLE),
                 errmsg("pdb_graph_am: sequence pdb_edge_id_seq not found")));
    /* The id is the relationship's identity: a statement that sets
     * another would leave two live rows under one id, the properties
     * following either. */
    new_eid = slot->tts_isnull[0] ? old_eid : DatumGetInt64(slot->tts_values[0]);
    if (new_eid != old_eid)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("pdb_graph_am: a relationship's edge_id cannot change"),
                 errhint("Delete the relationship and insert it under the other id.")));

    /* DEL old (canonical orientation), then ADD new -- ordering matters if
     * the new edge has the same endpoints: a build applies the entries in
     * order, and DEL-then-ADD of distinct ids is commutative anyway, but
     * keeping journal order == statement order costs nothing. */
    {
        ItemPointerData probe;

        pdb_tid_for_edge(&probe, new_eid);  /* refuses an id no address can carry */
    }
    pdb_tam_lock_edge_for_write(old_eid, wait);
    if (old_dir == 0)
        graph_store_delta_remove_edge_ext(old_from, old_to, old_type, old_eid, old_gid, old_indef);
    else
        graph_store_delta_remove_edge_ext(old_to, old_from, old_type, old_eid, old_gid, old_indef);

    /* The new version's address is its staged one (pdb_tid_for_staged),
     * which an AFTER ROW trigger's NEW reads it back by; the replaced
     * version stays readable by the address the executor passed in. */
    pdb_tid_for_staged(&slot->tts_tid,
                       graph_store_delta_add_edge_ext(new_from, new_to, new_type, new_eid,
                                                      new_gid, new_indef));

    *lockmode = LockTupleExclusive;
#if PG_VERSION_NUM >= 160000
    *update_indexes = TU_None;      /* the index stores nothing to update */
#else
    *update_indexes = false;        /* the index stores nothing to update */
#endif
    (void) rel; (void) cid; (void) snapshot; (void) crosscheck; (void) wait;
    memset(tmfd, 0, sizeof(*tmfd));
    return pdb_tam_counted_update(rel);
}

/*
 * tuple_lock -- FOR UPDATE / FOR SHARE and the foreign-key checks.  A store
 * row has no header to write a locker into, so the lock object is a
 * transaction-scoped advisory lock on the edge id (field4 =
 * PDB_EDGE_LOCK_FIELD, apart from the SQL advisory-lock families): two
 * transactions that lock the same edge serialize on it the way two heap
 * lockers would, which is what the edge MERGE paths and the pdb_edges
 * view's flush into the topology and payload tables rely on.  The row is
 * fetched under the caller's snapshot, the lock taken (waiting, skipping
 * or erroring per the policy), and the row fetched again under the latest
 * snapshot: a deleter that committed during the wait leaves nothing to
 * lock, and the caller sees TM_Deleted and moves on, as with a heap.
 */

/*
 * Striped: the lock is on the edge id's stripe, not the id, so a statement
 * that locks, deletes or updates any number of rows takes at most
 * PDB_EDGE_LOCK_STRIPES lock-table entries (plexaridb.h; a heap row lock
 * lives in the tuple header and needs none; a heavyweight lock per row
 * would exhaust max_locks_per_transaction).  Two edges that share a stripe
 * serialize their writers spuriously, once in PDB_EDGE_LOCK_STRIPES;
 * NOWAIT and SKIP LOCKED see the stripe.
 */
static void
pdb_tam_edge_locktag(LOCKTAG *tag, int64 edge_id)
{
    SET_LOCKTAG_ADVISORY(*tag, MyDatabaseId, 0,
                         (uint32) (((uint64) edge_id) % PDB_EDGE_LOCK_STRIPES),
                         PDB_EDGE_LOCK_FIELD);
}

/*
 * tuple_lock for a node row: the row as the caller's snapshot sees it, the
 * node's lock at the strength asked (pdb_tam_node_lock), then the heap's
 * question -- has a transaction the snapshot does not see committed a
 * change to it?  If not, the row is locked as fetched; a version this
 * transaction wrote is never asked about, its lock held since the write.
 * If so, READ COMMITTED asks for the latest version (FIND_LAST_VERSION)
 * and gets it, as the row to lock and re-evaluate the statement against,
 * and the node is noted so the update or delete that follows does not
 * report the same change again (pdb_node_traversed); REPEATABLE READ gets
 * TM_Updated, and a node removed meanwhile is TM_Deleted.
 */
static TM_Result pdb_tam_node_lock_fetched(Relation rel, int64 nid, ItemPointer tid,
                                           bool staged, Snapshot snapshot,
                                           TupleTableSlot *slot, LockTupleMode mode,
                                           LockWaitPolicy wait_policy, uint8 flags,
                                           TM_FailureData *tmfd);

static TM_Result
pdb_tam_node_tuple_lock(Relation rel, ItemPointer tid, Snapshot snapshot,
                        TupleTableSlot *slot, LockTupleMode mode,
                        LockWaitPolicy wait_policy, uint8 flags,
                        TM_FailureData *tmfd)
{
    TM_Result   result;

    if (!pdb_tam_tuple_fetch_row_version(rel, tid, snapshot, slot))
        return TM_Deleted;      /* nothing there for this snapshot */
    slot_getallattrs(slot);
    result = pdb_tam_node_lock_fetched(rel, DatumGetInt64(slot->tts_values[0]), tid,
                                       pdb_tid_is_staged(&slot->tts_tid), snapshot,
                                       slot, mode, wait_policy, flags, tmfd);
    if (result == TM_Ok)
        slot_getallattrs(slot);
    return result;
}

/*
 * The node row lock for a caller that has just read the row itself: read,
 * the row pdb_tam_fetch_node_row returned under snapshot, in this
 * command, with nothing written between -- the row tuple_lock's own first
 * fetch would return.  The rest is tuple_lock's: the node's lock, then the
 * committed change the snapshot does not see, the latest version into slot
 * under FIND_LAST_VERSION (tmfd->traversed).  slot holds a row only when
 * traversed; otherwise the row locked is read.  The id is the row's own.
 */
TM_Result
pdb_tam_node_lock_read(Relation rel, TupleTableSlot *read, Snapshot snapshot,
                       TupleTableSlot *slot, LockTupleMode mode,
                       LockWaitPolicy wait_policy, uint8 flags,
                       TM_FailureData *tmfd)
{
    ItemPointerData tid;

    if (pdb_store_relation_require(rel, "A row lock") != PDB_TAM_KIND_NODE)
        ereport(ERROR,
                (errcode(ERRCODE_WRONG_OBJECT_TYPE),
                 errmsg("pdb_graph_am: a node lock on a relation that holds no nodes")));
    if (read->tts_isnull[0])
        elog(ERROR, "pdb_graph_am: a node row without its id");
    memset(tmfd, 0, sizeof(*tmfd));
    ItemPointerCopy(&read->tts_tid, &tid);
    ExecClearTuple(slot);
    return pdb_tam_node_lock_fetched(rel, DatumGetInt64(read->tts_values[0]), &tid,
                                     pdb_tid_is_staged(&tid), snapshot, slot, mode,
                                     wait_policy, flags, tmfd);
}

/* tuple_lock for a node after its row is fetched: nid and tid are the
 * row's, staged whether this transaction wrote the version. */
static TM_Result
pdb_tam_node_lock_fetched(Relation rel, int64 nid, ItemPointer tid, bool staged,
                          Snapshot snapshot, TupleTableSlot *slot, LockTupleMode mode,
                          LockWaitPolicy wait_policy, uint8 flags,
                          TM_FailureData *tmfd)
{
    GsDeltaView *view;
    TM_Result   result = TM_Ok;

    if (!pdb_tam_node_lock(rel, nid, pdb_tam_node_lockmode(mode), wait_policy))
        return TM_WouldBlock;
    if (staged || snapshot == NULL || !IsMVCCSnapshot(snapshot))
        return TM_Ok;

    /* every committed entry: the latest state, now that the lock is held */
    view = graph_store_delta_view_open(SnapshotAny);
    if (!graph_store_view_node_changed_since(view, nid, snapshot))
        result = TM_Ok;
    else if (!(flags & TUPLE_LOCK_FLAG_FIND_LAST_VERSION))
        result = graph_store_node_exists(view, nid) ? TM_Updated : TM_Deleted;
    else if (pdb_tam_node_row(view, nid, slot, true, PDB_SOURCE_NO))
    {
        ItemPointerCopy(tid, &slot->tts_tid);
        pdb_tam_finish_heap(slot);
        pdb_tam_node_traversed_add(nid);
        tmfd->traversed = true;
    }
    else
        result = TM_Deleted;
    graph_store_delta_view_close(view);
    if (result != TM_Ok)
    {
        /* the store records no updater, so xmax stays invalid, as for an edge */
        tmfd->ctid = *tid;
        tmfd->xmax = InvalidTransactionId;
        tmfd->cmax = InvalidCommandId;
        return result;
    }
    return TM_Ok;
}

/*
 * A SET's nodes written as store versions rather than through the table's
 * UPDATE (set_rows_batch).  No trigger fires for a version, so the writer
 * may take this path only where every trigger an UPDATE of properties would
 * fire guarantees nothing for it.  The update triggers of pdb_nodes this
 * path stands in for, named by function; each is a member of the extension:
 *
 *   tenant and user guards     pass with no tenant and no user (the caller's gate)
 *   embedding guard            refuses a stored embedding; a version stores none
 *   mapped write guard       fires for graph_id > 1; each node is in graph 1
 *   keys unkept                fires in a replica session; the caller does
 *                              not take this path in one
 *   default graph departed     fires when in_default goes false; it does not
 *   graph write guard          fires when graph_id changes; a version keeps it
 *   constraints                the caller does not take this path for a key
 *                              any constraint names; no other key changes
 *                              (see _write)
 *   label counts, node epoch   nothing for a write keeping id, type and labels
 *   full text, property epoch  nothing for a key no registry names for the
 *                              node's type (asked per node in _prepare)
 *
 * Any other enabled trigger that fires on UPDATE -- the extension's optional
 * ones (immutable properties, schema validation, automatic embeddings,
 * change capture, view tracking) included -- makes the caller use the
 * UPDATE instead, as does a CHECK constraint, a rule or a generated column
 * on the table.
 */
static int
pdb_int64_cmp(const void *a, const void *b)
{
    int64       x = *(const int64 *) a;
    int64       y = *(const int64 *) b;

    return x < y ? -1 : x > y;
}

static const char *const pdb_tam_version_triggers[] = {
    "pdb_node_tenant_guard",
    "pdb_node_creator_guard",
    "_pdb_nodes_embedding_guard",
    "_pdb_mapped_node_write_guard",
    "_pdb_graph_constraints_keys_unkept",
    "pdb_default_graph_departed",
    "pdb_graph_write_guard",
    "_pdb_graph_constraints_nodes",
    "_pdb_label_counts_maintain_upd",
    "_pdb_store_node_epoch_bump_upd",
    "_pdb_node_fulltext_maintain_upd",
    "_pdb_store_prop_epoch_bump",
    NULL
};

static bool
pdb_tam_version_trigger_known(Oid fn)
{
    Oid         ext = get_extension_oid("plexaridb", true);
    char       *name;
    int         i;

    if (!OidIsValid(ext) || getExtensionOfObject(ProcedureRelationId, fn) != ext)
        return false;
    name = get_func_name(fn);
    if (name == NULL)
        return false;
    for (i = 0; pdb_tam_version_triggers[i] != NULL; i++)
        if (strcmp(name, pdb_tam_version_triggers[i]) == 0)
            return true;
    return false;
}

/* The table's own conditions, read under the caller's RowExclusiveLock, so
 * a trigger or constraint created after the answer waits for this
 * transaction to end. */
bool
pdb_tam_node_versions_gate(Relation rel)
{
    TupleDesc   desc = RelationGetDescr(rel);
    int         i;

    if (pdb_store_relation_require(rel, "A property version") != PDB_TAM_KIND_NODE ||
        rel->rd_rel->relhasrules ||
        (desc->constr != NULL &&
         (desc->constr->num_check > 0 || desc->constr->has_generated_stored)))
        return false;
    if (rel->trigdesc == NULL)
        return true;
    for (i = 0; i < rel->trigdesc->numtriggers; i++)
    {
        const Trigger *t = &rel->trigdesc->triggers[i];

        if (!TRIGGER_FOR_UPDATE(t->tgtype) || t->tgenabled == TRIGGER_DISABLED ||
            t->tgenabled == TRIGGER_FIRES_ON_REPLICA)
            continue;           /* fires on no update in an origin session */
        if (t->tgisinternal || !pdb_tam_version_trigger_known(t->tgfoid))
            return false;
    }
    return true;
}

/*
 * One node's fields a version needs, read as pdb_tam_node_row assembles a
 * node the delta holds no record for, without the rest of its row: false
 * when the node is absent, held as a record, outside graph 1's default
 * membership or in a topology graph, has key registered for its type, or
 * carries a non-object container.  A topology graph's node answers false
 * before its container is read: its values are in its source, not the
 * store.  *props is its container ({} for none) and *labels its labels as a
 * comma list, both palloc'd in the caller's context.
 */
static bool
pdb_tam_node_version_read(const GsDeltaView *view, int64 node_id, const char *key,
                          Jsonb **props, char **labels)
{
    int32       idx;
    const char *tname;
    char       *bytes;
    uint32      len;
    int32       gid = 1;
    bool        indef = true;
    int64       created = 0;
    int64       updated = 0;
    uint8       tnulls = 3;
    const char *blabels[PDB_STORE_MAX_NODE_LABELS];
    int         blens[PDB_STORE_MAX_NODE_LABELS];
    int         bn;
    int         i;
    size_t      total;
    char       *w;

    if (!graph_store_node_exists(view, node_id))
        return false;
    if (graph_store_node_record(view, node_id, &bytes, &len))
    {
        pfree(bytes);
        return false;
    }
    idx = graph_store_node_index(node_id);
    tname = idx >= 0 ? graph_store_node_type_name_at(idx) : NULL;
    if (tname == NULL)
        tname = "";
    (void) graph_store_node_attrs(idx, &gid, &indef, &created, &updated, &tnulls);
    if (gid != 1 || !indef || pdb_external_graph(gid) ||
        !pdb_node_prop_write_untracked(key, tname))
        return false;

    pdb_tam_node_props_read_count++;
    *props = graph_store_node_props_jsonb(view, node_id, idx);
    if (*props == NULL)
    {
        Jsonb      *empty = DatumGetJsonbP(pdb_tam_empty_jsonb());

        *props = (Jsonb *) palloc(VARSIZE(empty));
        memcpy(*props, empty, VARSIZE(empty));
    }
    else if (!JB_ROOT_IS_OBJECT(*props) || JB_ROOT_IS_SCALAR(*props))
        return false;

    /* The labels: the base's own list when it keeps one, else the type. */
    bn = graph_store_node_labels_at(idx, blabels, blens, PDB_STORE_MAX_NODE_LABELS);
    if (bn < 0)
    {
        *labels = pstrdup(tname);
        return true;
    }
    for (i = 0, total = 1; i < bn; i++)
        total += blens[i] + 1;
    *labels = w = palloc(total);
    for (i = 0; i < bn; i++)
    {
        if (i > 0)
            *w++ = ',';
        memcpy(w, blabels[i], blens[i]);
        w += blens[i];
    }
    *w = '\0';
    return true;
}

/*
 * Each node, under the active snapshot, as the update's own steps would
 * take it: its lock (ExclusiveLock, the update's, in id order), then the
 * recheck -- no committed change the snapshot does not see -- then whether
 * the delta holds it as a record, then its row.  False, with nothing
 * staged, when any node is absent, changed, held as a record, outside graph
 * 1's default membership, has key registered for its type (in either
 * property registry, or any full-text index) or carries a non-object
 * container: the caller runs the UPDATE, whose recheck and serialization
 * failure answer it.  Else
 * props[i] and labels[i] are node ids[i]'s container ({} for none) and its
 * labels as the UPDATE's answer gives them.  The locks are kept, as the
 * update keeps them.
 */
bool
pdb_tam_node_versions_prepare(Relation rel, const char *key, const int64 *ids, int n,
                              Jsonb **props, char **labels)
{
    Snapshot    snap = GetActiveSnapshot();
    int64      *sorted;
    GsDeltaView *latest;
    GsDeltaView *view;
    bool        ok = true;
    int         i;

    if (snap == NULL || !IsMVCCSnapshot(snap))
        return false;
    sorted = palloc_extended(sizeof(int64) * Max(n, 1), MCXT_ALLOC_HUGE);
    memcpy(sorted, ids, sizeof(int64) * n);
    qsort(sorted, n, sizeof(int64), pdb_int64_cmp);
    for (i = 0; i < n; i++)
        if (i == 0 || sorted[i] != sorted[i - 1])
            (void) pdb_tam_node_lock(rel, sorted[i], ExclusiveLock, LockWaitBlock);
    pfree(sorted);

    (void) graph_store_ensure_loaded();
    latest = graph_store_delta_view_open(SnapshotAny);
    for (i = 0; i < n && ok; i++)
        if (graph_store_view_node_changed_since(latest, ids[i], snap))
            ok = false;
    graph_store_delta_view_close(latest);
    if (!ok)
        return false;

    view = graph_store_delta_view_open(snap);
    for (i = 0; i < n && ok; i++)
    {
        CHECK_FOR_INTERRUPTS();
        ok = pdb_tam_node_version_read(view, ids[i], key, &props[i], &labels[i]);
    }
    graph_store_delta_view_close(view);
    return ok;
}

/*
 * The versions pdb_tam_node_versions_prepare proved each node may take, in
 * the access method's stored form (top-level nulls dropped; props[i] is
 * replaced by it), each counted as the update counts.  Only key changes:
 * every constraint kind (not null, type, unique, node key) is a test of the
 * properties it names on a node of its label and graph, so with key named by
 * none and the node's labels, type and graph kept, each answers what it
 * answered before the write, and none is asked.  Asserted here.
 */
void
pdb_tam_node_versions_write(Relation rel, const char *key, const int64 *ids,
                            Jsonb **props, int n)
{
    int         i;

    if (pdb_graph_constraints_node_prop_constrained(key))
        elog(ERROR, "pdb_graph_am: a version of a constrained property written past its check");
    for (i = 0; i < n; i++)
    {
        Jsonb      *stored = (Jsonb *) pdb_tam_stored_props(JsonbPGetDatum(props[i]));

        CHECK_FOR_INTERRUPTS();
        graph_store_node_version_stage(ids[i], stored);
        (void) pdb_tam_counted_update(rel);
        props[i] = stored;
    }
}

static TM_Result
pdb_tam_tuple_lock(Relation rel, ItemPointer tid, Snapshot snapshot,
                   TupleTableSlot *slot, CommandId cid, LockTupleMode mode,
                   LockWaitPolicy wait_policy, uint8 flags,
                   TM_FailureData *tmfd)
{
    int         kind;
    LOCKTAG     tag;
    LOCKMODE    lm;
    int64       edge_id;
    Snapshot    latest;

    pdb_rls_lock_refuse(rel, "lock a row of");
    kind = pdb_store_relation_require(rel, "A row lock");
    memset(tmfd, 0, sizeof(*tmfd));

    if (kind == PDB_TAM_KIND_NODE)
        return pdb_tam_node_tuple_lock(rel, tid, snapshot, slot, mode,
                                       wait_policy, flags, tmfd);
    if (!pdb_tam_tuple_fetch_row_version(rel, tid, snapshot, slot))
        return TM_Deleted;      /* nothing there for this snapshot */
    slot_getallattrs(slot);
    edge_id = DatumGetInt64(slot->tts_values[0]);
    if (edge_id == 0)
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("pdb_graph_am: cannot lock an edge without an id")));

    /* KEY SHARE / SHARE take a share lock, the exclusive modes an
     * exclusive one; the four heap modes collapse to two, which is
     * coarser only in that a KEY SHARE conflicts with a NO KEY UPDATE. */
    lm = (mode == LockTupleKeyShare || mode == LockTupleShare)
         ? ShareLock : ExclusiveLock;
    pdb_tam_edge_locktag(&tag, edge_id);

    switch (wait_policy)
    {
        case LockWaitBlock:
            (void) LockAcquire(&tag, lm, false, false);
            break;
        case LockWaitSkip:
            if (LockAcquire(&tag, lm, false, true) == LOCKACQUIRE_NOT_AVAIL)
                return TM_WouldBlock;
            break;
        case LockWaitError:
            if (LockAcquire(&tag, lm, false, true) == LOCKACQUIRE_NOT_AVAIL)
                ereport(ERROR,
                        (errcode(ERRCODE_LOCK_NOT_AVAILABLE),
                         errmsg("could not obtain lock on row in relation \"%s\"",
                                RelationGetRelationName(rel))));
            break;
    }

    /* A version this transaction wrote: no other transaction can see it,
     * or have changed the edge since, the write having taken its lock. */
    if (pdb_tid_is_staged(&slot->tts_tid))
        return TM_Ok;

    /* The row as it is now that the lock is held, resolved by its id: a
     * TID names an address, and an UPDATE that committed during the wait
     * moved the row to another one (an id address, keyed by the id). */
    latest = GetLatestSnapshot();
    {
        GsDeltaView *view = graph_store_delta_view_open(latest);
        GsRow   row;
        int64   owner;
        bool    gone = false;

        /* The heap's question, not an address comparison: has a transaction
         * this caller's snapshot does not see committed a change to the row?
         * An address cannot answer it -- an index scan hands the AM the
         * id-keyed TID for base and delta rows alike, so the "moved" address
         * is the one it already holds -- and the entries' xids can, because
         * every published entry carries its writer's. */
        if (!graph_store_view_edge_changed_since(view, edge_id, snapshot))
        {
            /* the row as fetched: nothing committed against it outside
             * the caller's snapshot */
        }
        else if (graph_store_view_row_by_edge_id(view, edge_id, &owner, &row))
        {
            ItemPointerData newtid;

            pdb_tid_for_edge(&newtid, edge_id);
            /* The latest version.  Under READ COMMITTED the executor asks
             * for it (FIND_LAST_VERSION) and takes it as the row to lock;
             * under a transaction snapshot it must see the update and
             * raise, as it does for a heap row. */
            if (!(flags & TUPLE_LOCK_FLAG_FIND_LAST_VERSION))
            {
                graph_store_delta_view_close(view);
                tmfd->ctid = newtid;
                tmfd->xmax = InvalidTransactionId;
                tmfd->cmax = InvalidCommandId;
                return TM_Updated;
            }
            pdb_tam_fill_slot(slot, owner, row.nbr, row.edge_type, row.edge_id,
                              0, row.graph_id, row.in_default != 0);
            slot->tts_tid = newtid;
            pdb_tam_finish_heap(slot);
            tmfd->traversed = true;
        }
        else
            gone = true;
        graph_store_delta_view_close(view);
        if (gone)
        {
            /* Deleted during the wait.  The lock is left held: the id is
             * what the caller asked to lock.  No deleter xid is known to
             * the store, so xmax stays invalid. */
            tmfd->ctid = *tid;
            tmfd->xmax = InvalidTransactionId;
            tmfd->cmax = InvalidCommandId;
            return TM_Deleted;
        }
    }
    slot_getallattrs(slot);

    (void) cid;
    return TM_Ok;
}

/* DELETE and UPDATE take the edge's lock before staging, so a FOR UPDATE
 * holder blocks them the way a heap locker blocks a heap updater. */
static void
pdb_tam_lock_edge_for_write(int64 edge_id, bool wait)
{
    LOCKTAG tag;

    if (edge_id == 0)
        return;
    pdb_tam_edge_locktag(&tag, edge_id);
    if (wait)
        (void) LockAcquire(&tag, ExclusiveLock, false, false);
    else if (LockAcquire(&tag, ExclusiveLock, false, true) == LOCKACQUIRE_NOT_AVAIL)
        ereport(ERROR,
                (errcode(ERRCODE_LOCK_NOT_AVAILABLE),
                 errmsg("could not obtain lock on edge %lld", (long long) edge_id)));
}

/*
 * pdb_tam_payload_write_begin -- what a payload write made outside the
 * table (pdb_edge_props_write, pdb_edge_props_delete) takes before it
 * stages, so it meets the table's writers on the same terms: the
 * relationship's write lock, as an UPDATE or DELETE of the row takes it,
 * then the payload's mark, as an insert takes it.  For a removal that is
 * all.  For a version: an UPDATE of the payload standing in the latest
 * committed state or this transaction's own writes, or else an INSERT,
 * claimed as the table's insert claims it (graph_store_payload_write_kind).
 * Returns the kind the version is staged as.  The order (write lock, then
 * mark) is the table delete's; a transaction that inserted the payload row
 * holds the mark and then updates its row wants the write lock, so it and
 * a call waiting on that mark form a cycle the deadlock detector breaks,
 * as between the table's own insert and delete.
 */
int16
pdb_tam_payload_write_begin(int64 edge_id, bool removal)
{
    pdb_tam_lock_edge_for_write(edge_id, true);
    pdb_tam_payload_mark(edge_id);
    if (removal)
        return GS_PROPS_UPDATE;
    return graph_store_payload_write_kind(edge_id);
}

/* COPY's closing call.  Nothing to flush: every row a COPY or a bulk
 * insert wrote is staged already, and is published at commit as a single
 * row's is. */
static void
pdb_tam_finish_bulk_insert(Relation rel, int options)
{
    (void) rel;
    (void) options;
}

/* ---- DDL ----------------------------------------------------------------- */

static void
pdb_tam_relation_set_new_filelocator(Relation rel,
                                     const RelFileLocator *newrlocator,
                                     char persistence,
                                     TransactionId *freezeXid,
                                     MultiXactId *minmulti)
{
    /* A TRUNCATE gives a table new storage; a table being created has no
     * rows to lose, and CREATE EXTENSION runs before any record exists. */
    if (rel->rd_createSubid == InvalidSubTransactionId)
        pdb_rls_lock_refuse(rel, "truncate");
    /* A second check behind the creation refusal
     * (pdb_tam_admit_created_relation): a relation given storage on this
     * access method is one of the extension's own by name and schema --
     * CREATE EXTENSION, an extension update, a TRUNCATE of one of them --
     * or it gets none. */
    if (!pdb_store_admits_new(RelationGetRelationName(rel), RelationGetNamespace(rel)))
        pdb_store_refuse_relation(rel->rd_createSubid != InvalidSubTransactionId
                                  ? "create" : "truncate",
                                  RelationGetRelationName(rel), RelationGetNamespace(rel));

    /* Called by CREATE TABLE.  The rows live in the store, not here, but
     * the relation still gets an (empty) main fork: a bitmap heap scan
     * prefetches blocks through the buffer manager, which opens the
     * relation's file and fails on a table that has none.  An empty file
     * costs nothing; a prefetch past its end is a no-op. */
    RelationCreateStorage(*newrlocator, persistence, true);
    *freezeXid = InvalidTransactionId;
    *minmulti = InvalidMultiXactId;
}

static void
pdb_tam_relation_nontransactional_truncate(Relation rel)
{
    int         kind;

    pdb_rls_lock_refuse(rel, "truncate");
    kind = pdb_store_relation_require(rel, "A TRUNCATE");

    /* The payload has no storage of its own: the topology's TRUNCATE
     * publishes an empty base and the versions of edges that no longer
     * exist are never read again.  Truncated alone it is a no-op; rows go
     * with DELETE. */
    if (kind == PDB_TAM_KIND_PAYLOAD || kind == PDB_TAM_KIND_NODE)
        return;
    PDB_TAM_STUB(relation_nontransactional_truncate);
}

static void
pdb_tam_relation_copy_data(Relation rel, const RelFileLocator *newrlocator)
{
    pdb_rls_lock_refuse(rel, "copy");
    PDB_TAM_STUB(relation_copy_data);
}

static void
pdb_tam_relation_copy_for_cluster(Relation OldTable, Relation NewTable,
                                  Relation OldIndex, bool use_sort,
                                  TransactionId OldestXmin,
                                  TransactionId *xid_cutoff,
                                  MultiXactId *multi_cutoff,
                                  double *num_tuples, double *tups_vacuumed,
                                  double *tups_recently_dead)
{
    pdb_rls_lock_refuse(OldTable, "copy");
    /* VACUUM FULL and CLUSTER rewrite a table into a new file.  The rows
     * are the store's, which keeps no file of the table's to rewrite; a
     * build is its rewrite. */
    ereport(ERROR,
            (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
             errmsg("cannot rewrite \"%s\": VACUUM FULL and CLUSTER are not supported "
                    "on the graph access method", RelationGetRelationName(OldTable)),
             errdetail("The rows live in the graph store, not in a file of the table's own."),
             errhint("pdb_graph_store_build() compacts the store; a plain VACUUM has "
                     "nothing to do.")));
}

static void
pdb_tam_relation_vacuum(Relation rel, VacuumParams *params,
                        BufferAccessStrategy bstrategy)
{
    /* Nothing to vacuum: the store has no dead tuples, and a build is its
     * vacuum.  A refusal here would fail autovacuum on the topology every
     * cycle; VACUUM FULL and CLUSTER (relation_copy_for_cluster) still
     * refuse, and their error names them.  The vacuum is reported, as a heap's
     * is, so the counts the writes left (pdb_tam_count_insert) start again
     * and autovacuum does not come back to the table every cycle. */
    TimestampTz started = GetCurrentTimestamp();

    (void) params; (void) bstrategy;
#if PG_VERSION_NUM >= 180000
    pgstat_report_vacuum(RelationGetRelid(rel), rel->rd_rel->relisshared,
                         (PgStat_Counter) Max(rel->rd_rel->reltuples, 0), 0, started);
#else
    (void) started;
    pgstat_report_vacuum(RelationGetRelid(rel), rel->rd_rel->relisshared,
                         (PgStat_Counter) Max(rel->rd_rel->reltuples, 0), 0);
#endif
}

/*
 * ANALYZE drives these two, and it decides HOW MANY blocks to sample from
 * RelationGetNumberOfBlocks -- relation_size of the main fork -- not from
 * relation_estimate_size.  With zero blocks ANALYZE samples nothing, calls
 * neither callback, and writes back reltuples = 0: that REPLACES the
 * "unknown" marker (-1) with a confident zero, and a zero-row table makes
 * every plan above it wrong.  So relation_size reports a notional extent
 * and these callbacks sample from it.
 */
/*
 * ANALYZE samples real rows.  relation_estimate_size supplies the row
 * count, but a count is not enough: with no sample there is no
 * pg_statistic row for edge_id, every id equality falls to the default
 * 0.5% selectivity, and on a large graph the planner prices an id probe
 * at a large fraction of the table and hashes the payload table rather
 * than probing it.
 *
 * The relation has no pages, and the sampler believes it does: on PG16 it
 * prefetches every block it chooses through the main fork, which is a
 * 0-block file -- a prefetch inside the first segment is an fadvise past
 * the end and harmless, one beyond it opens a segment file that does not
 * exist.  So the notional extent stays inside one segment
 * (PDB_TAM_ANALYZE_MAX_BLOCKS), a block is a slice of the base, and the
 * sampler examines a strided handful of entries per block, each standing
 * for its stride in the live and dead counts: reltuples extrapolates to
 * the edge count, the returned sample stays bounded.  One row per edge
 * (the forward copy); an entry the delta deleted or moved is dead.
 * Rows only in the delta are not sampled: they are the recent minority.  Blocks
 * are slices of the base's OWNERS, for the reason the next note gives.
 */
#define PDB_TAM_ANALYZE_MAX_BLOCKS   131071     /* RELSEG_SIZE - 1 at 1 GB segments */
#define PDB_TAM_ANALYZE_PER_BLOCK    8          /* owners examined per block */

/*
 * The sample is OWNER-uniform, not entry-uniform.  An entry-uniform sample
 * lands on a hub as often as its degree, so from_node repeats in the
 * sample and the distinct estimator undercounts the owners by orders of
 * magnitude on a skewed graph: a from_node or to_node probe is then
 * planned at hundreds or thousands of rows against a dozen in truth, and
 * the Cypher plans, which expect a node lookup to read as about one row
 * (as the heap's statistics give it), misplan badly.  One forward entry
 * per sampled owner reads from_node as unique, the regime the query plans
 * are tuned for; each examined owner stands for its stride of owners and
 * its whole run in the live and dead counts, so reltuples still
 * extrapolates to the edge count.
 */
static BlockNumber
pdb_tam_analyze_nblocks(int64 owners)
{
    return (BlockNumber) Min(Max(owners, 1), PDB_TAM_ANALYZE_MAX_BLOCKS);
}

static bool
pdb_tam_analyze_position(PdbGraphScanDesc *scan, BlockNumber blockno)
{
    int64   per_block;

    if (scan->empty)
        return false;
    if (scan->an_total == 0)
    {
        (void) graph_store_ensure_loaded();
        scan->an_total = graph_store_loaded_raw()
            ? (scan->payload ? graph_store_payload_base_count() + graph_store_payload_covered_count()
                             : graph_store_node_count())
            : 0;
        if (scan->an_total <= 0)
            return false;
        scan->an_nblocks = pdb_tam_analyze_nblocks(scan->an_total);
    }
    if (blockno >= scan->an_nblocks)
        return false;
    per_block = (scan->an_total + scan->an_nblocks - 1) / scan->an_nblocks;
    scan->an_pos = (int64) blockno * per_block;
    if (scan->an_pos >= scan->an_total)
        return false;
    scan->an_end = Min(scan->an_pos + per_block, scan->an_total);
    scan->an_stride = Max(1, per_block / PDB_TAM_ANALYZE_PER_BLOCK);
    return true;
}

#if PG_VERSION_NUM >= 170000
/* PG17 hands the callback a read stream whose buffers would come from the
 * relation's empty main fork: pulling one reads a block that does not
 * exist.  The sampler's block choice is inside that stream, so this side
 * chooses: a systematic walk of up to PDB_TAM_ANALYZE_BLOCKS notional
 * blocks.  The stream is left unread; ANALYZE then keeps reltuples as it
 * was, which the planner does not read for this access method
 * (relation_estimate_size answers it). */
#define PDB_TAM_ANALYZE_BLOCKS 300
static bool
pdb_tam_scan_analyze_next_block(TableScanDesc sscan, ReadStream *stream)
{
    PdbGraphScanDesc *scan = (PdbGraphScanDesc *) sscan;

    if (scan->an_step == 0)
    {
        if (!pdb_tam_analyze_position(scan, 0))
            return false;
        scan->an_step = Max(1, scan->an_nblocks / PDB_TAM_ANALYZE_BLOCKS);
        scan->an_block = 0;
        return true;
    }
    scan->an_block += scan->an_step;
    return pdb_tam_analyze_position(scan, scan->an_block);
}
#else
static bool
pdb_tam_scan_analyze_next_block(TableScanDesc sscan, BlockNumber blockno,
                                BufferAccessStrategy bstrategy)
{
    return pdb_tam_analyze_position((PdbGraphScanDesc *) sscan, blockno);
}
#endif

static bool
pdb_tam_scan_analyze_next_tuple(TableScanDesc sscan, TransactionId OldestXmin,
                                double *liverows, double *deadrows,
                                TupleTableSlot *slot)
{
    PdbGraphScanDesc *scan = (PdbGraphScanDesc *) sscan;

    if (scan->empty)
        return false;
    if (scan->nodes_kind)
    {
        /* One node per examined position; live when the view still holds
         * it (the base's node table is the sample frame). */
        while (scan->an_pos < scan->an_end)
        {
            int64 node_id = graph_store_node_id_at((int32) scan->an_pos);

            scan->an_pos += scan->an_stride;
            if (node_id != 0 && pdb_tam_node_row(scan->view, node_id, slot, true, PDB_SOURCE_NO))
            {
                *liverows += (double) scan->an_stride;
                pdb_tam_finish_heap(slot);
                return true;
            }
            *deadrows += (double) scan->an_stride;
        }
        return false;
    }
    if (scan->payload)
    {
        /* One record per examined position; live when its edge and its
         * container still stand under the scan's view. */
        while (scan->an_pos < scan->an_end)
        {
            /* Positions run over the section's records, then over the
             * base's typed edge-property columns (a position there may
             * yield no id: an edge a later column repeats, or one a record
             * already holds). */
            int64   nbase = graph_store_payload_base_count();
            int64   edge_id = scan->an_pos < nbase
                ? graph_store_payload_base_id_at(scan->an_pos)
                : graph_store_payload_covered_id_at(scan->an_pos - nbase);

            scan->an_pos += scan->an_stride;
            if (edge_id == 0)
                continue;
            if (pdb_tam_payload_row(scan->view, edge_id, slot))
            {
                *liverows += (double) scan->an_stride;
                pdb_tam_finish_heap(slot);
                return true;
            }
            *deadrows += (double) scan->an_stride;
        }
        return false;
    }

    while (scan->an_pos < scan->an_end)
    {
        int32   idx = (int32) scan->an_pos;
        int64  *nbrs, *eids, base_index, owner;
        int16  *types;
        int8   *dirs;
        int32   count, i, start, live = 0, dead = 0, pick = -1;

        scan->an_pos += scan->an_stride;
        /* Each entry is judged through the view below, which reads the
         * journal when the delta's shared buffer was dropped, so the base
         * run is read without that refusal. */
        if (!(scan->view != NULL
              ? graph_store_neighbor_run_at_viewed(idx, &nbrs, &types, &eids, &dirs, &count, &base_index)
              : graph_store_neighbor_run_at(idx, &nbrs, &types, &eids, &dirs, &count, &base_index))
            || count <= 0)
            continue;
        owner = graph_store_node_id_at(idx);
        /* Walk the run once: count its forward entries live or dead, and
         * keep one live one -- the first from a start that varies with the
         * owner, so the kept entry is not always the run's smallest type. */
        start = (int32) (((uint64) idx * UINT64CONST(2654435761)) % (uint64) count);
        for (i = 0; i < count; i++)
        {
            int32 k = (start + i) % count;

            if (dirs != NULL && dirs[k] != 0)
                continue;                   /* the reverse copy of an edge */
            if (scan->view != NULL && eids != NULL &&
                graph_store_view_touches_edge(scan->view, eids[k]))
            {
                dead++;
                continue;
            }
            live++;
            if (pick < 0)
                pick = k;
        }
        *liverows += (double) live * (double) scan->an_stride;
        *deadrows += (double) dead * (double) scan->an_stride;
        if (pick < 0)
            continue;
        pdb_tam_fill_slot(slot, owner, GS_RUN_ID(nbrs, base_index, pick),
                          types ? types[pick] : -1,
                          eids ? eids[pick] : 0, 0, 1, true);
        pdb_tid_encode(&slot->tts_tid, PDB_TID_TIER_BASE, base_index + pick);
        pdb_tam_finish_heap(slot);
        return true;
    }
    return false;
}

/*
 * An index access method that builds by scanning the table -- B-tree, GIN,
 * GiST and the rest -- has nothing to scan here: the rows live in the store,
 * which keeps no index but its own, so only pdb_graph_idx can be built on a
 * table on this access method.  Refused by name, with the store's own
 * alternative for the kind, rather than with the generic message of
 * pdb_tam_unimplemented.
 */
static void
pdb_tam_refuse_index_build(Relation table_rel, Relation index_rel)
{
    (void) pdb_store_relation_require(table_rel, "An index build");
    ereport(ERROR,
            (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
             errmsg("cannot build index \"%s\" on \"%s\": a table on the graph access method "
                    "takes only pdb_graph_idx indexes",
                    RelationGetRelationName(index_rel), RelationGetRelationName(table_rel)),
             errdetail("The rows live in the graph store, which keeps no index but its own."),
             pdb_store_relation_kind(table_rel) == PDB_TAM_KIND_NODE
             ? errhint("A node property a query filters or sorts on is registered as a typed "
                       "column with pdb_store_register_node_column().")
             : errhint("An edge property read often is registered with "
                       "pdb_store_register_hot_edge_property().")));
}

static double
pdb_tam_index_build_range_scan(Relation table_rel, Relation index_rel,
                               IndexInfo *index_info, bool allow_sync,
                               bool anyvisible, bool progress,
                               BlockNumber start_blockno,
                               BlockNumber numblocks,
                               IndexBuildCallback callback,
                               void *callback_state, TableScanDesc scan)
{
    pdb_rls_lock_refuse(table_rel, "index");
    pdb_tam_refuse_index_build(table_rel, index_rel);
    return 0;                   /* keep the compiler quiet */
}

static void
pdb_tam_index_validate_scan(Relation table_rel, Relation index_rel,
                            IndexInfo *index_info, Snapshot snapshot,
                            ValidateIndexState *state)
{
    pdb_rls_lock_refuse(table_rel, "index");
    pdb_tam_refuse_index_build(table_rel, index_rel);
}

/* ---- size / planner ------------------------------------------------------ */

static uint64
pdb_tam_relation_size(Relation rel, ForkNumber forkNumber)
{
    /* The main fork's notional extent: one block per owner of the base
     * (the unit ANALYZE samples in), capped inside one segment file (see
     * the ANALYZE note: the sampler prefetches the blocks it chooses
     * through the empty main fork).  There are no such pages on
     * disk; the paths that would read one are not offered this relation.
     * Other forks have no extent. */
    int64 nodes = 0, neighbors = 0;
    int   kind = pdb_store_relation_kind(rel);

    /* A table that is not the extension's own holds nothing. */
    if (forkNumber != MAIN_FORKNUM || kind == PDB_TAM_KIND_NONE)
        return 0;
    /* The header is read only under this backend's store identity, which a
     * session that has not used the store yet has not read. */
    graph_store_identity_learn();
    if (kind == PDB_TAM_KIND_NODE)
    {
        /* A node's own bytes in the store: priced like the payload's rows
         * so a scan of the node set is not free to the planner.  Read
         * from the header, as the other kinds are: a backend that has not
         * mapped the store (ANALYZE in a fresh session) must answer the
         * same, or it samples nothing and writes reltuples = 0. */
        if (!graph_store_header_counts(&nodes, &neighbors) || nodes <= 0)
            return 0;
        return (uint64) pdb_tam_analyze_nblocks(nodes) * BLCKSZ;
    }
    if (kind == PDB_TAM_KIND_PAYLOAD)
    {
        /* The records and the edges held only in the typed edge-property
         * columns: both are rows of the relation, read from the header so a backend
         * that has not mapped the store answers the same. */
        int64 pc = 0, pb = 0, pcov = 0;

        if (!graph_store_header_payload(&pc, &pb, &pcov) || pc + pcov <= 0)
            return 0;
        return (uint64) pdb_tam_analyze_nblocks(pc + pcov) * BLCKSZ;
    }
    if (!graph_store_header_counts(&nodes, &neighbors) || neighbors <= 0)
        return 0;
    return (uint64) pdb_tam_analyze_nblocks(nodes) * BLCKSZ;
}

static bool
pdb_tam_relation_needs_toast_table(Relation rel)
{
    /* No storage, therefore nothing to TOAST.  This is the true answer,
     * not a placeholder. */
    return false;
}

static void
pdb_tam_relation_estimate_size(Relation rel, int32 *attr_widths,
                               BlockNumber *pages, double *tuples,
                               double *allvisfrac)
{
    /* The planner's view of the relation.  Zeros are not neutral -- they
     * are a claim that a full scan of this table is FREE and returns NO
     * rows: a seq scan would cost 0.00..0.00, no index could ever win, and
     * `WHERE from_node = N` would choose a full scan and filter.  The index
     * AM's own cost model means something only against an honest estimate
     * here -- the two estimates are read together.
     *
     * For the topology, from the CSR header and the delta:
     *
     *   tuples = total_neighbors / 2 + delta rows   one row per edge
     *   pages  = total_neighbors x 18 B / BLCKSZ    the entries' extent
     *
     * pages is a fiction in the same way the bitmap's blockno is: there are
     * no heap pages, but the planner's cost model is denominated in them, so
     * the honest move is to report the store's actual extent rather than
     * zero. allvisfrac is 1.0 because every base entry is visible to every
     * snapshot (see pdb_tam_tuple_satisfies_snapshot) -- there is no
     * per-tuple visibility work to charge for, which is a real property of
     * the store rather than an optimistic guess.
     */
    int64   total_neighbors;
    int     kind = pdb_store_relation_kind(rel);

    /* A table that is not the extension's own: nothing (its scan raises). */
    if (kind == PDB_TAM_KIND_NONE)
    {
        *pages = 0;
        *tuples = 0;
        *allvisfrac = 0;
        return;
    }
    if (kind == PDB_TAM_KIND_NODE)
    {
        /* Every node is a row, and a scan assembles each one's container:
         * priced like the payload's rows so the planner does not read the
         * node set as free.  The count comes from the header, not the
         * mapping: the planner asks before any scan has mapped the store,
         * and a backend answering "one row" here plans every node
         * predicate as a sequential scan. */
        int64   nodes = 0, neighbors = 0;
        double  delta_rows = (double) graph_store_delta_count()
                           + (double) graph_store_staged_count();

        (void) graph_store_header_counts(&nodes, &neighbors);

        *tuples = Max(1.0, (double) nodes + delta_rows);
        /* A node row is assembled from the store's typed columns and its
         * payload record, about what a sequential page read costs: priced
         * as one page a row, so a sequential scan of the node table costs
         * what it costs and an index scan's fetches are compared with a
         * by-id probe at their real price.  Priced by bytes instead, a
         * label-wide scan of hundreds of thousands of rows would come out
         * cheaper than a few hundred by-id probes, and the planner would
         * hash the scan. */
        *pages = (BlockNumber) Min((double) MaxBlockNumber,
                                   Max(1.0, (double) nodes + delta_rows));
        *allvisfrac = 1.0;
        return;
    }
    if (kind == PDB_TAM_KIND_PAYLOAD)
    {
        /* The base's records plus the delta's versions (an upper bound on
         * the rows: a version may replace a base record). */
        int64   pc = 0, pb = 0, pcov = 0;
        double  delta_rows = (double) graph_store_delta_count()
                           + (double) graph_store_staged_count();

        (void) graph_store_header_payload(&pc, &pb, &pcov);
        pc += pcov;
        *tuples = Max(1.0, (double) pc + delta_rows);
        /* Pages price the scan.  A row held only in the typed columns is
         * not sixteen bytes read in sequence: it is assembled from the
         * columns (binary searches over their pairs and the edge-id
         * section, a JSONB built), a cost the per-tuple constant does not
         * carry.  Priced at 512 bytes a row the planner still scans the
         * relation when it must and probes the index when it can; at
         * sixteen bytes it hashes the whole relation to join a few
         * thousand rows. */
        *pages = (BlockNumber) Max(1.0, ceil(((double) pb + (double) pcov * 512.0 + delta_rows * 48.0) / (double) BLCKSZ));
        *allvisfrac = 1.0;
        return;
    }

    /*
     * The header, not is_loaded() and not ensure_loaded().  A planning
     * backend that has not yet read the store has it unmapped, so
     * is_loaded() answers "no" on every FRESH CONNECTION and the estimate
     * would be the confident zero this function exists to avoid; loading
     * the store here instead would process invalidations under the
     * planner's own structures.  graph_store_header_counts reads the
     * mapping when there is one, else the file header, and fails only when
     * there is no base, which is the condition the fallback below is for.
     */
    /* The rows a scan yields: one per edge -- the base's forward entries
     * (half its directed entries) plus the delta's (two entries per edge
     * in the shared buffer and in this backend's staging).  A store with no
     * base yet is not empty: a database's first bulk statement is its
     * whole topology, staged, and a zero here would put that scan on the
     * inner side of a nested loop that rescans it per outer row. */
    {
        double delta_rows = ((double) graph_store_delta_count()
                             + (double) graph_store_staged_count()) / 2.0;

        int64   hdr_nodes = 0;

        /* Passive: never load the store while planning (see
         * graph_store_header_counts). */
        if (!graph_store_header_counts(&hdr_nodes, &total_neighbors))
        {
            *tuples = delta_rows;
            *pages = (BlockNumber) Max(1, (int64) (delta_rows * 24 / BLCKSZ) + 1);
            *allvisfrac = 1.0;
            return;
        }
        /* total_neighbors stays the count of directed base entries,
         * without the delta: the pages below and the index cost model are
         * calibrated against it. */
        /* One row per edge: the base holds both directions of each and the
         * scan emits the forward copy; delta_rows is already per edge. */
        *tuples = (double) total_neighbors / 2.0 + delta_rows;
    }

    /*
     * Per emitted row the scan touches: from_node (int64, via the node array),
     * to_node (int64) and type (int16) -- 18 bytes of live data. Rounded up
     * to whole pages, floored at 1 so a non-empty table never costs zero.
     */
    *pages = (BlockNumber) Max(1.0,
                 ceil((double) total_neighbors * 18.0 / (double) BLCKSZ));

    *allvisfrac = 1.0;
}

/* ---- bitmap / sample ----------------------------------------------------- */

/*
 * The bitmap interface is block-oriented, and the CSR has no blocks.  What
 * makes it work anyway is that the TID encoding of a base position is a
 * pure function of the global index:
 *
 *     blockno = index / PDB_TID_PER_BLOCK
 *     offset  = index % PDB_TID_PER_BLOCK + 1
 *
 * so a (blockno, offset) pair from the bitmap inverts back to exactly the
 * index the index AM put in, with no lookup and no stored mapping.  The
 * "block" is an arithmetic fiction shared by both AMs rather than a thing on
 * disk -- which is the same trick that lets an index AM address CSR entries
 * at all.
 */
#if PG_VERSION_NUM >= 180000
/*
 * PG18 removed scan_bitmap_next_block and moved block iteration inside the
 * AM (scan_bitmap_next_tuple now drives a read stream and reports
 * lossy/exact page counts), and that interface is not ported: the index
 * AM publishes amgetbitmap = NULL on PG18, so the planner never builds a
 * bitmap plan for pdb_graph_idx and this refusal is unreachable.  IN lists
 * still use the index through its array key.
 */
static bool
pdb_tam_scan_bitmap_next_tuple(TableScanDesc scan, TupleTableSlot *slot,
                               bool *recheck, uint64 *lossy_pages,
                               uint64 *exact_pages)
{
    pdb_tam_unimplemented("scan_bitmap_next_tuple (PG18 read-stream form)");
}
#else
static bool
pdb_tam_scan_bitmap_next_block(TableScanDesc scan, TBMIterateResult *tbmres)
{
    PdbGraphScanDesc *s = (PdbGraphScanDesc *) scan;

    /*
     * A lossy bitmap (ntuples < 0) names a block without naming rows in it.
     * For a heap that means "scan the whole page and recheck"; here the
     * "page" is PDB_TID_PER_BLOCK CSR entries that may not exist, and the
     * recheck qual would be evaluated against rows this scan invented.
     *
     * Refusing is the honest answer: a lossy block cannot be rescanned
     * here, and returning rows the scan invented, with no error, is the
     * one failure a storage engine must never have.  The hint tells the
     * caller how to keep the bitmap exact.
     */
    if (tbmres->ntuples < 0)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("pdb_graph_am: lossy bitmap scans are not implemented"),
                 errdetail("A lossy bitmap identifies blocks rather than "
                           "rows, and this access method has no blocks to "
                           "rescan -- the block number is a function of the "
                           "CSR index, not a location."),
                 errhint("Raise work_mem so the bitmap stays exact, or "
                         "disable bitmap scans for this query.")));

    s->bm_pos = 0;

    /* True means "this block has tuples to return"; the executor then calls
     * scan_bitmap_next_tuple until it returns false. */
    return tbmres->ntuples > 0;
}

static bool
pdb_tam_scan_bitmap_next_tuple(TableScanDesc scan, TBMIterateResult *tbmres,
                               TupleTableSlot *slot)
{
    PdbGraphScanDesc *s = (PdbGraphScanDesc *) scan;
    int64       index;

    if (s->bm_pos >= tbmres->ntuples)
        return false;

    /* Invert the encoding.  offsets[] is 1-based, matching pdb_tid_encode_idx;
     * bit 31 of the block number marks an id address rather than a base
     * position. */
    index = (int64) (tbmres->blockno & ~PDB_TID_TIER_BIT) * PDB_TID_PER_BLOCK
            + (int64) tbmres->offsets[s->bm_pos] - 1;
    s->bm_pos++;

    (void) graph_store_ensure_loaded();

    if (tbmres->blockno & PDB_TID_TIER_BIT)
    {
        GsRow   row;
        int64   owner;

        if (!graph_store_view_row_by_edge_id(s->view, index, &owner, &row))
            return false;
        if (!pdb_tam_edge_row(&s->judge, scan->rs_snapshot, slot, owner, row.nbr,
                              row.edge_type, row.edge_id, 0, row.graph_id,
                              row.in_default != 0))
            return false;
        /* After the fill: it clears the slot, the TID included. */
        ItemPointerSet(&slot->tts_tid, tbmres->blockno, tbmres->offsets[s->bm_pos - 1]);
        pdb_tam_finish_heap(slot);
        return true;
    }

    /*
     * Same resolution index_fetch_tuple uses, and deliberately the same
     * call: if these two ever diverge, a bitmap scan and an index scan
     * over the same predicate return different rows.  The test asserts they
     * agree rather than trusting this comment.
     */
    {
        int64   owner, nbr, eid;
        int16   type;
        int8    dir;
        int32   gid = 1;
        bool    indef = true;

        if (!graph_store_entry_at(index, &owner, &nbr, &type, &eid, &dir))
            return false;
        if (graph_store_view_touches_edge(s->view, eid))
            return false;
        (void) graph_store_entry_membership_at(index, &gid, &indef);
        if (!pdb_tam_edge_row(&s->judge, scan->rs_snapshot, slot, owner, nbr, type, eid, dir,
                              gid, indef))
            return false;
    }
    ItemPointerSet(&slot->tts_tid, tbmres->blockno, tbmres->offsets[s->bm_pos - 1]);
    pdb_tam_finish_heap(slot);
    return true;
}
#endif   /* PG_VERSION_NUM < 180000 */

/*
 * TABLESAMPLE: a "block" is one owner (a base node in CSR order, then the
 * owners the view adds), its tuples the owner's forward rows.  The sampling
 * method picks blocks and offsets over that fiction the way it would over
 * heap pages; the rows come from the same materializer the scan uses.
 */
static bool
pdb_tam_scan_sample_next_block(TableScanDesc sscan, SampleScanState *scanstate)
{
    PdbGraphScanDesc *scan = (PdbGraphScanDesc *) sscan;
    TsmRoutine *tsm = scanstate->tsmroutine;
    BlockNumber nblocks = (BlockNumber) (scan->node_count + scan->extra_count);
    BlockNumber blockno;
    int64       owner;
    MemoryContext old;
    int32       n, i, w;

    /* A payload relation has no order of blocks to sample over. */
    if (scan->payload)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("pdb_graph_am: TABLESAMPLE is supported on the edge and node relations only"),
                 errhint("Sample with a WHERE clause on random() instead.")));

    /* A node relation's block is one node, in the scan's own order (the
     * base's nodes, then the ones the view adds); its one tuple is the node
     * when it lives under the view (pdb_tam_scan_sample_next_tuple). */
    if (scan->nodes_kind)
    {
        BlockNumber nb = (BlockNumber) (scan->nd_count + scan->nd_extra_count);

        if (tsm->NextSampleBlock)
            blockno = tsm->NextSampleBlock(scanstate, nb);
        else
        {
            blockno = (BlockNumber) (scan->node_pos + 1);
            if (blockno >= nb)
                blockno = InvalidBlockNumber;
        }
        if (blockno == InvalidBlockNumber || blockno >= nb)
            return false;
        scan->node_pos = (int32) blockno;
        scan->cur_owner = blockno < (BlockNumber) scan->nd_count
            ? graph_store_node_id_at((int32) blockno)
            : scan->nd_extra[blockno - scan->nd_count];
        scan->row_count = 1;
        return true;
    }

    /* An edge relation's block is an owner's run of forward rows. */
    if (tsm->NextSampleBlock)
        blockno = tsm->NextSampleBlock(scanstate, nblocks);
    else
    {
        /* sequential: node_pos is the last block handed out */
        blockno = (BlockNumber) (scan->node_pos + 1);
        if (blockno >= nblocks)
            blockno = InvalidBlockNumber;
    }
    if (blockno == InvalidBlockNumber || blockno >= nblocks)
        return false;
    scan->node_pos = (int32) blockno;
    owner = blockno < (BlockNumber) scan->node_count
            ? graph_store_node_id_at((int32) blockno)
            : scan->extra[blockno - scan->node_count];
    scan->cur_owner = owner;

    old = MemoryContextSwitchTo(GetMemoryChunkContext(scan));
    if (scan->rows)
        pfree(scan->rows);
    scan->rows = NULL;
    n = graph_store_rows_for_node(owner, scan->view, &scan->rows);
    MemoryContextSwitchTo(old);
    /* forward rows only: the tuples of this block */
    for (i = 0, w = 0; i < n; i++)
        if (scan->rows[i].dir == 0)
            scan->rows[w++] = scan->rows[i];
    scan->row_count = w;
    scan->row_pos = 0;
    return true;
}

static bool
pdb_tam_scan_sample_next_tuple(TableScanDesc sscan, SampleScanState *scanstate,
                               TupleTableSlot *slot)
{
    PdbGraphScanDesc *scan = (PdbGraphScanDesc *) sscan;
    TsmRoutine *tsm = scanstate->tsmroutine;
    OffsetNumber off;

    if (scan->nodes_kind)
    {
        /* The block's one tuple: the node, when the sampler picks it and
         * it lives under the view. */
        off = tsm->NextSampleTuple(scanstate, (BlockNumber) scan->node_pos, 1);
        if (off != 1 || scan->cur_owner == 0 ||
            !pdb_tam_node_row(scan->view, scan->cur_owner, slot, true,
                              scan->want_source ? PDB_SOURCE_EXECUTION : PDB_SOURCE_NO))
            return false;
        pdb_tam_finish_heap(slot);
        return true;
    }

    for (;;)
    {
        off = tsm->NextSampleTuple(scanstate, (BlockNumber) scan->node_pos,
                                   (OffsetNumber) scan->row_count);
        if (off == InvalidOffsetNumber)
            return false;
        if (off >= 1 && off <= scan->row_count)
        {
            const GsRow *r = &scan->rows[off - 1];

            if (!pdb_tam_edge_row(&scan->judge, sscan->rs_snapshot, slot, scan->cur_owner,
                                  r->nbr, r->edge_type, r->edge_id, 0, r->graph_id,
                                  r->in_default != 0))
                continue;
            pdb_tid_for_row(&slot->tts_tid, r);
            pdb_tam_finish_heap(slot);
            return true;
        }
    }
}

/* ---- planner: no bitmap heap scans over this AM --------------------------- */

/*
 * A bitmap heap scan prefetches the blocks its bitmap names through the
 * buffer manager, which resolves them against the relation's file segments
 * and fails ("could not open file ... previous segment is only 0 blocks")
 * for any block past the first segment.  This access method's blocks are
 * an addressing fiction over the store: a base index past ~38M entries, or
 * any id address, names such a block.  The scan cannot opt out of the
 * prefetch, so the plan is never built: when the planner collects a
 * pdb_graph_am table's indexes, each is marked as having no bitmap
 * support, which is what PG18 already says for pdb_graph_idx (amgetbitmap
 * is NULL there).  Removing the paths afterwards would be wrong -- add_path
 * has by then pruned the index and sequential paths a bitmap dominated.
 */
static get_relation_info_hook_type pdb_tam_prev_get_relation_info_hook = NULL;

/*
 * The column a table of this AM holds unique, or InvalidAttrNumber: a
 * node's id in pdb_nodes, a relationship's in the topology and the
 * payload.  For a node and a topology row the AM enforces the key as a
 * unique index would: the insert takes the key's lock and checks it
 * against every committed and in-progress write, so a second insert of a
 * key waits for the first and fails (pdb_tam_tuple_insert,
 * graph_store_edge_id_held).  The payload holds one current version per
 * relationship, so a snapshot sees at most one row for an id; its insert
 * checks only the statement's snapshot.  pdb_graph_idx cannot say any of
 * this (amcanunique is false).  The planner, told, estimates an equality on the
 * key as one row with or without statistics; untold, a table not yet
 * analyzed (a fresh database's first minute) estimates hundreds a probe,
 * and a join over a statement's rows to the nodes by id plans for
 * billions.
 */
static AttrNumber
pdb_tam_unique_key(Oid relid)
{
    const char *name = get_rel_name(relid);
    const char *col;

    if (name == NULL || get_rel_namespace(relid) != pdb_extension_namespace())
        return InvalidAttrNumber;
    if (strcmp(name, "pdb_nodes") == 0)
        col = "node_id";
    else if (strcmp(name, "pdb_edges_topology") == 0 ||
             strcmp(name, "pdb_edge_payload") == 0)
        col = "edge_id";
    else
        return InvalidAttrNumber;
    return get_attnum(relid, col);
}

/*
 * A second description of the key's index that the planner can use to
 * prove a join returns at most one row of this table, and for nothing else.
 *
 * Marking the key's index unique is not enough for that proof.  The planner
 * accepts a unique index for a join clause only when the index's operator
 * family is one of the clause's merge-join families, which are B-tree
 * families, and pdb_graph_idx has its own (pdb_graph_bigint_ops).  So a
 * LEFT JOIN to pdb_edge_payload on edge_id, which the pdb_edges view makes,
 * was never removed when a query read no payload column, and a join to the
 * nodes by id was never marked as matching at most one row.
 *
 * The copy names the B-tree integer family, which holds the bigint
 * equality, and supports no scan: without gettuple, bitmap, sort order or
 * parallel support the planner builds no path from it, so no plan ever
 * opens an index through it.  The uniqueness it states is the one
 * pdb_tam_unique_key describes: at most one visible row for each key.
 */
static IndexOptInfo *
pdb_tam_uniqueness_proof(const IndexOptInfo *info)
{
    IndexOptInfo *proof = makeNode(IndexOptInfo);

    memcpy(proof, info, sizeof(IndexOptInfo));
    proof->opfamily = palloc(sizeof(Oid));
    proof->opfamily[0] = INTEGER_BTREE_FAM_OID;
    proof->opcintype = palloc(sizeof(Oid));
    proof->opcintype[0] = info->opcintype[0];
    /* No column can be returned; an index has at most INDEX_MAX_KEYS. */
    proof->canreturn = palloc0(sizeof(bool) * INDEX_MAX_KEYS);
    proof->sortopfamily = NULL;
    proof->reverse_sort = NULL;
    proof->nulls_first = NULL;
    proof->amcanorderbyop = false;
    proof->amhasgettuple = false;
    proof->amhasgetbitmap = false;
    proof->amcanparallel = false;
    proof->amcanmarkpos = false;
    proof->unique = true;
    proof->immediate = true;
    return proof;
}

static void
pdb_tam_get_relation_info(PlannerInfo *root, Oid relationObjectId,
                          bool inhparent, RelOptInfo *rel)
{
    static Oid  our_am = InvalidOid;
    HeapTuple   tp;
    Oid         relam = InvalidOid;
    AttrNumber  key;
    ListCell   *lc;
    IndexOptInfo *proof = NULL;

    if (pdb_tam_prev_get_relation_info_hook)
        pdb_tam_prev_get_relation_info_hook(root, relationObjectId, inhparent, rel);

    if (!OidIsValid(relationObjectId) || rel->indexlist == NIL)
        return;
    if (!OidIsValid(our_am))
        our_am = get_table_am_oid("pdb_graph_am", true);
    if (!OidIsValid(our_am))
        return;
    tp = SearchSysCache1(RELOID, ObjectIdGetDatum(relationObjectId));
    if (HeapTupleIsValid(tp))
    {
        relam = ((Form_pg_class) GETSTRUCT(tp))->relam;
        ReleaseSysCache(tp);
    }
    if (relam != our_am)
        return;

    key = pdb_tam_unique_key(relationObjectId);
    foreach(lc, rel->indexlist)
    {
        IndexOptInfo *info = (IndexOptInfo *) lfirst(lc);

#if PG_VERSION_NUM < 180000
        info->amhasgetbitmap = false;
#endif
        /* The key's own index, whole: one column, no predicate. */
        if (key != InvalidAttrNumber && info->nkeycolumns == 1 &&
            info->indexkeys[0] == key && info->indpred == NIL)
        {
            info->unique = true;
            info->immediate = true;
            if (proof == NULL)
                proof = pdb_tam_uniqueness_proof(info);
        }
    }
    if (proof != NULL)
        rel->indexlist = lappend(rel->indexlist, proof);
}

/* Installed once from _PG_init (the library is preloaded). */
void
pdb_graph_am_install_planner_hook(void)
{
    pdb_tam_prev_get_relation_info_hook = get_relation_info_hook;
    get_relation_info_hook = pdb_tam_get_relation_info;
}

/* ---- the routine --------------------------------------------------------- */

static const TableAmRoutine pdb_graph_am_methods = {
    .type = T_TableAmRoutine,

    .slot_callbacks = pdb_tam_slot_callbacks,

    .scan_begin = pdb_tam_scan_begin,
    .scan_end = pdb_tam_scan_end,
    .scan_rescan = pdb_tam_scan_rescan,
    .scan_getnextslot = pdb_tam_scan_getnextslot,
    .scan_set_tidrange = pdb_tam_scan_set_tidrange,
    .scan_getnextslot_tidrange = pdb_tam_scan_getnextslot_tidrange,

    .parallelscan_estimate = pdb_tam_parallelscan_estimate,
    .parallelscan_initialize = pdb_tam_parallelscan_initialize,
    .parallelscan_reinitialize = pdb_tam_parallelscan_reinitialize,

    .index_fetch_begin = pdb_tam_index_fetch_begin,
    .index_fetch_reset = pdb_tam_index_fetch_reset,
    .index_fetch_end = pdb_tam_index_fetch_end,
    .index_fetch_tuple = pdb_tam_index_fetch_tuple,

    .tuple_fetch_row_version = pdb_tam_tuple_fetch_row_version,
    .tuple_tid_valid = pdb_tam_tuple_tid_valid,
    .tuple_get_latest_tid = pdb_tam_tuple_get_latest_tid,
    .tuple_satisfies_snapshot = pdb_tam_tuple_satisfies_snapshot,
    .index_delete_tuples = pdb_tam_index_delete_tuples,

    .tuple_insert = pdb_tam_tuple_insert,
    .tuple_insert_speculative = pdb_tam_tuple_insert_speculative,
    .tuple_complete_speculative = pdb_tam_tuple_complete_speculative,
    .multi_insert = pdb_tam_multi_insert,
    .tuple_delete = pdb_tam_tuple_delete,
    .tuple_update = pdb_tam_tuple_update,
    .tuple_lock = pdb_tam_tuple_lock,
    .finish_bulk_insert = pdb_tam_finish_bulk_insert,

#if PG_VERSION_NUM >= 160000
    .relation_set_new_filelocator = pdb_tam_relation_set_new_filelocator,
#else
    .relation_set_new_filenode = pdb_tam_relation_set_new_filelocator,
#endif
    .relation_nontransactional_truncate = pdb_tam_relation_nontransactional_truncate,
    .relation_copy_data = pdb_tam_relation_copy_data,
    .relation_copy_for_cluster = pdb_tam_relation_copy_for_cluster,
    .relation_vacuum = pdb_tam_relation_vacuum,
    .scan_analyze_next_block = pdb_tam_scan_analyze_next_block,
    .scan_analyze_next_tuple = pdb_tam_scan_analyze_next_tuple,
    .index_build_range_scan = pdb_tam_index_build_range_scan,
    .index_validate_scan = pdb_tam_index_validate_scan,

    .relation_size = pdb_tam_relation_size,
    .relation_needs_toast_table = pdb_tam_relation_needs_toast_table,
    .relation_estimate_size = pdb_tam_relation_estimate_size,

#if PG_VERSION_NUM < 180000
    .scan_bitmap_next_block = pdb_tam_scan_bitmap_next_block,
#endif
    .scan_bitmap_next_tuple = pdb_tam_scan_bitmap_next_tuple,
    .scan_sample_next_block = pdb_tam_scan_sample_next_block,
    .scan_sample_next_tuple = pdb_tam_scan_sample_next_tuple,
};

/* ---- foreign keys for tables that name a node ---------------------------- */

/*
 * What a foreign key into the node table does, done by triggers because
 * that table is on this access method.  PostgreSQL 15 to 17 let a key
 * reference only a b-tree index, and none can be built over the access
 * method, so these two triggers stand in for the keys into pdb_nodes.
 *
 * pdb_node_ref_check -- AFTER INSERT OR UPDATE OF the node column, FOR
 * EACH ROW, on a table that names a node.  Its arguments are the column
 * and the name the key had, for the key's own message.  AFTER ROW, as a
 * foreign key's check is: it runs once the statement's writes are done,
 * so a node the same statement writes counts -- even one written by a CTE
 * the main query does not read, which PostgreSQL runs after the main
 * query.  A row the statement has already deleted or replaced is not
 * checked, as a key's check skips it.  The node must exist in the latest
 * committed state or among this transaction's writes, the question the
 * node insert's duplicate check asks; and its lock is taken at KEY SHARE,
 * as a key's probe locks the row, so a delete of the node waits for
 * this transaction.  It probes the store directly, not through the
 * per-row SPI query a key's check runs.
 */
/* Session-local: how many table scans this backend opened on a node-kind
 * relation (pdb_tam_node_scans).  A statement that should probe the node
 * table by key opens none; a plan that walks it opens one per statement.
 * Tests read the count to check that a statement probes rather than
 * scans. */
PG_FUNCTION_INFO_V1(pdb_tam_node_scans);
Datum
pdb_tam_node_scans(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT64(pdb_tam_node_scan_count);
}

/* Session-local: how many node rows this backend built with their
 * properties (pdb_tam_node_props_reads) -- the rows of a statement that
 * reads the properties column, whether the store assembled them from its
 * columns or the delta held them whole.  A traversal that carries a node's
 * id to a limit and fetches the survivors builds one per survivor. */
PG_FUNCTION_INFO_V1(pdb_tam_node_props_reads);
Datum
pdb_tam_node_props_reads(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT64(pdb_tam_node_props_read_count);
}

/* Session-local: how many table scans this backend opened on the topology
 * (pdb_tam_topology_scans).  A per-row probe by an endpoint opens none; a
 * query the indexes cannot serve scans every edge, once per row it runs
 * for.  Tests read the count to check that a per-row probe uses an
 * index. */
PG_FUNCTION_INFO_V1(pdb_tam_topology_scans);
Datum
pdb_tam_topology_scans(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT64(pdb_tam_topology_scan_count);
}

PG_FUNCTION_INFO_V1(pdb_node_ref_check);
Datum
pdb_node_ref_check(PG_FUNCTION_ARGS)
{
    TriggerData *td = (TriggerData *) fcinfo->context;
    Trigger    *trig;
    HeapTuple   tup;
    TupleTableSlot *slot;
    TupleDesc   desc;
    int         attno;
    bool        isnull;
    Datum       d;
    int64       nid;

    if (!CALLED_AS_TRIGGER(fcinfo) || !TRIGGER_FIRED_AFTER(td->tg_event) ||
        !TRIGGER_FIRED_FOR_ROW(td->tg_event) ||
        !(TRIGGER_FIRED_BY_INSERT(td->tg_event) || TRIGGER_FIRED_BY_UPDATE(td->tg_event)))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_node_ref_check must fire AFTER INSERT OR UPDATE, FOR EACH ROW")));
    trig = td->tg_trigger;
    if (trig->tgnargs < 1)
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_node_ref_check needs the node column as its first argument")));
    if (TRIGGER_FIRED_BY_UPDATE(td->tg_event))
    {
        tup = td->tg_newtuple;
        slot = td->tg_newslot;
    }
    else
    {
        tup = td->tg_trigtuple;
        slot = td->tg_trigslot;
    }
    desc = RelationGetDescr(td->tg_relation);
    attno = SPI_fnumber(desc, trig->tgargs[0]);
    if (attno <= 0 || TupleDescAttr(desc, attno - 1)->atttypid != INT8OID)
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_node_ref_check: \"%s\" is not a bigint column of \"%s\"",
                        trig->tgargs[0], RelationGetRelationName(td->tg_relation))));
    d = heap_getattr(tup, attno, desc, &isnull);
    if (isnull)
        return PointerGetDatum(NULL);   /* a NULL names no node, as under a key */
    if (slot != NULL &&
        !table_tuple_satisfies_snapshot(td->tg_relation, slot, SnapshotSelf))
        return PointerGetDatum(NULL);   /* deleted or replaced since: not checked */
    nid = DatumGetInt64(d);

    if (!pdb_tam_node_named_exists(td->tg_relation, nid))
        ereport(ERROR,
                (errcode(ERRCODE_FOREIGN_KEY_VIOLATION),
                 errmsg("insert or update on table \"%s\" violates foreign key constraint \"%s\"",
                        RelationGetRelationName(td->tg_relation),
                        trig->tgnargs > 1 ? trig->tgargs[1] : trig->tgname),
                 errdetail("Key (%s)=(%lld) is not present in table \"pdb_nodes\".",
                           trig->tgargs[0], (long long) nid)));
    return PointerGetDatum(NULL);
}

/* Whether a row's bigint column holds v (a NULL holds nothing). */
static bool
pdb_tam_attr_is(HeapTuple tup, int attno, TupleDesc desc, int64 v)
{
    bool    isnull;
    Datum   d = heap_getattr(tup, attno, desc, &isnull);

    return !isnull && DatumGetInt64(d) == v;
}

/*
 * Whether the topology row version an AFTER trigger fires on is still the
 * edge's row: the version this transaction last wrote for the edge, not
 * since replaced or deleted.  A write addresses the version it staged
 * (pdb_tid_for_staged) and the trigger reads it back by that address, so
 * this is the question SnapshotSelf answers for a heap row.
 */
static bool
pdb_tam_edge_version_current(ItemPointer tid, int64 edge_id)
{
    int64   last;

    if (!pdb_tid_is_staged(tid))
        return pdb_tam_edge_live(edge_id);
    return graph_store_edge_staged_last(NULL, edge_id, &last) &&
           last == pdb_tid_staged_handle(tid);
}

/*
 * pdb_edge_endpoint_check -- the endpoint keys' insert half, on a topology
 * table.  A constraint trigger: AFTER INSERT OR UPDATE OF
 * from_node, to_node, FOR EACH ROW, DEFERRABLE INITIALLY IMMEDIATE.  So it
 * runs where a foreign key's check runs -- once the statement is done, or
 * at commit when a loader defers it -- and DISABLE TRIGGER ALL turns it
 * off, as it turns a foreign key off.  Each endpoint an insert names, and each one
 * an update changes, must name a node: the node's lock at KEY SHARE, then
 * the latest committed state and this transaction's own writes
 * (pdb_tam_node_named_exists), or the key's own error.  As under a key, a
 * version the transaction has since replaced or deleted is not checked;
 * the version that replaced it is, and an update of a version this
 * transaction wrote checks every endpoint, since the check of the version
 * it replaces is skipped.  A delete from the node table refuses a node an
 * edge still names, as a foreign key's ON DELETE RESTRICT does, and that
 * check is never deferred.
 */
PG_FUNCTION_INFO_V1(pdb_edge_endpoint_check);
Datum
pdb_edge_endpoint_check(PG_FUNCTION_ARGS)
{
    TriggerData *td = (TriggerData *) fcinfo->context;
    TupleDesc   desc;
    HeapTuple   newtup;
    HeapTuple   oldtup = NULL;
    ItemPointerData newtid;
    int         eid_att, from_att, to_att;
    bool        enull, fnull, tnull;
    bool        all, check_from, check_to;
    int64       edge_id, from_node, to_node;

    if (!CALLED_AS_TRIGGER(fcinfo) || !TRIGGER_FIRED_AFTER(td->tg_event) ||
        !TRIGGER_FIRED_FOR_ROW(td->tg_event) ||
        !(TRIGGER_FIRED_BY_INSERT(td->tg_event) || TRIGGER_FIRED_BY_UPDATE(td->tg_event)))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_edge_endpoint_check must fire AFTER INSERT OR UPDATE, FOR EACH ROW")));
    /* The extension's topology only, by identity (on the access method or,
     * while a loader holds it there, on a heap): attached elsewhere it
     * would answer whether a node exists to a table of anyone's. */
    if (pdb_store_relid_identity(RelationGetRelid(td->tg_relation)) != PDB_TAM_KIND_TOPOLOGY)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("pdb_edge_endpoint_check fires only on the extension's pdb_edges_topology, not on \"%s\"",
                        RelationGetRelationName(td->tg_relation))));
    desc = RelationGetDescr(td->tg_relation);
    eid_att = SPI_fnumber(desc, "edge_id");
    from_att = SPI_fnumber(desc, "from_node");
    to_att = SPI_fnumber(desc, "to_node");
    if (eid_att <= 0 || from_att <= 0 || to_att <= 0)
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_edge_endpoint_check: \"%s\" has no edge_id, from_node and to_node columns",
                        RelationGetRelationName(td->tg_relation))));
    if (TRIGGER_FIRED_BY_UPDATE(td->tg_event))
    {
        newtup = td->tg_newtuple;
        newtid = td->tg_newslot->tts_tid;
        oldtup = td->tg_trigtuple;
        /* the replaced version's address is staged if this transaction
         * wrote it */
        all = pdb_tid_is_staged(&td->tg_trigslot->tts_tid);
    }
    else
    {
        newtup = td->tg_trigtuple;
        newtid = td->tg_trigslot->tts_tid;
        all = true;
    }
    edge_id = DatumGetInt64(heap_getattr(newtup, eid_att, desc, &enull));
    from_node = DatumGetInt64(heap_getattr(newtup, from_att, desc, &fnull));
    to_node = DatumGetInt64(heap_getattr(newtup, to_att, desc, &tnull));
    if (!enull && !pdb_tam_edge_version_current(&newtid, edge_id))
        return PointerGetDatum(NULL);   /* replaced or deleted since */
    check_from = !fnull && (all || !pdb_tam_attr_is(oldtup, from_att, desc, from_node));
    check_to = !tnull && (all || !pdb_tam_attr_is(oldtup, to_att, desc, to_node));
    if (check_from)
        pdb_tam_endpoint_check(td->tg_relation, from_node, "from_node", "pdb_edges_from_node_fk");
    if (check_to && !(check_from && to_node == from_node))
        pdb_tam_endpoint_check(td->tg_relation, to_node, "to_node", "pdb_edges_to_node_fk");
    return PointerGetDatum(NULL);
}

/*
 * pdb_node_ref_action -- on the node table, AFTER DELETE with the old rows
 * as a transition table, and AFTER TRUNCATE, both FOR EACH STATEMENT.  Its
 * arguments are the (table, column) pairs that name a node.  A delete
 * takes the rows that named the deleted nodes with it, as ON DELETE
 * CASCADE would.  A truncate empties the tables, as TRUNCATE ... CASCADE
 * would; a plain TRUNCATE of the node table does not refuse for want of
 * CASCADE, since there is no foreign key to ask.
 *
 * Each statement runs as the referencing table's owner with row security
 * not forced, as a key's own cascade runs: a policy that follows the node,
 * which is gone by now, must not hide the rows the cascade removes.
 */
PG_FUNCTION_INFO_V1(pdb_node_ref_action);
Datum
pdb_node_ref_action(PG_FUNCTION_ARGS)
{
    TriggerData *td = (TriggerData *) fcinfo->context;
    Trigger    *trig;
    bool        truncate;
    int         i;
    Oid         save_userid;
    int         save_sec;
    bool        node_table;

    if (!CALLED_AS_TRIGGER(fcinfo) || !TRIGGER_FIRED_AFTER(td->tg_event) ||
        !TRIGGER_FIRED_FOR_STATEMENT(td->tg_event))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_node_ref_action must fire AFTER DELETE or TRUNCATE, FOR EACH STATEMENT")));
    trig = td->tg_trigger;
    truncate = TRIGGER_FIRED_BY_TRUNCATE(td->tg_event);
    /* The statements below run as the named table's owner.  A trigger needs
     * EXECUTE to be created and PUBLIC has none; and fired on anything but
     * the extension's node table (by identity: a table of the node's
     * columns is not the node set), each named table must belong to the
     * owner of the table the trigger is on, so a table of one's own cannot
     * be made to empty another owner's. */
    node_table = (pdb_store_relid_identity(RelationGetRelid(td->tg_relation)) == PDB_TAM_KIND_NODE);
    if (!truncate && !(TRIGGER_FIRED_BY_DELETE(td->tg_event) && trig->tgoldtable != NULL))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_node_ref_action on DELETE needs REFERENCING OLD TABLE")));
    if (trig->tgnargs < 2 || trig->tgnargs % 2 != 0)
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_node_ref_action needs (table, column) pairs as its arguments")));

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "pdb_node_ref_action: SPI_connect failed");
    if (!truncate && SPI_register_trigger_data(td) != SPI_OK_TD_REGISTER)
        elog(ERROR, "pdb_node_ref_action: the transition table could not be registered");
    GetUserIdAndSecContext(&save_userid, &save_sec);
    for (i = 0; i < trig->tgnargs; i += 2)
    {
        RangeVar   *rv = makeRangeVarFromNameList(
                             textToQualifiedNameList(cstring_to_text(trig->tgargs[i])));
        Relation    r = table_openrv(rv, truncate ? AccessExclusiveLock : RowExclusiveLock);
        char       *qrel;
        int         nest;
        Oid         owner = r->rd_rel->relowner;
        StringInfoData sql;

        if (!node_table && owner != td->tg_relation->rd_rel->relowner)
            ereport(ERROR,
                    (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                     errmsg("pdb_node_ref_action on \"%s\" may not act on \"%s\": the tables have different owners",
                            RelationGetRelationName(td->tg_relation),
                            RelationGetRelationName(r))));
        if (truncate && PDB_REL_NEW_FILE_SUBID(r) != InvalidSubTransactionId)
        {
            /* Truncated in this transaction already -- as when the
             * statement that truncates pdb_nodes names the table too, which
             * then holds it open, and a second TRUNCATE of it fails.  There
             * is nothing left to empty. */
            table_close(r, NoLock);
            continue;
        }
        qrel = quote_qualified_identifier(get_namespace_name(RelationGetNamespace(r)),
                                          RelationGetRelationName(r));
        table_close(r, NoLock);
        initStringInfo(&sql);
        if (truncate)
            appendStringInfo(&sql, "TRUNCATE %s", qrel);
        else
            appendStringInfo(&sql,
                             "WITH gone AS MATERIALIZED (SELECT node_id FROM %s) "
                             "DELETE FROM ONLY %s WHERE %s IN (SELECT node_id FROM gone)",
                             quote_identifier(trig->tgoldtable), qrel,
                             quote_identifier(trig->tgargs[i + 1]));
        nest = pdb_owner_search_path_pin();
        SetUserIdAndSecContext(owner, save_sec | SECURITY_LOCAL_USERID_CHANGE |
                               SECURITY_NOFORCE_RLS);
        if (truncate)
        {
            if (SPI_execute(sql.data, false, 0) < 0)
                elog(ERROR, "pdb_node_ref_action: \"%s\" failed", sql.data);
        }
        else
        {
            /* A key's cascade deletes under the latest snapshot and cross-checks
             * the transaction's: a row committed after a REPEATABLE READ
             * snapshot is taken out rather than orphaned, and the transaction
             * fails with the serialization error a key raises. */
            SPIPlanPtr plan = SPI_prepare(sql.data, 0, NULL);

            if (plan == NULL ||
                SPI_execute_snapshot(plan, NULL, NULL, GetLatestSnapshot(),
                                     IsolationUsesXactSnapshot() ? GetTransactionSnapshot()
                                                                 : InvalidSnapshot,
                                     false, false, 0) < 0)
                elog(ERROR, "pdb_node_ref_action: \"%s\" failed", sql.data);
            SPI_freeplan(plan);
        }
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
        pfree(sql.data);
    }
    SPI_finish();
    return PointerGetDatum(NULL);
}

PG_FUNCTION_INFO_V1(pdb_graph_am_handler);
Datum
pdb_graph_am_handler(PG_FUNCTION_ARGS)
{
    PG_RETURN_POINTER(&pdb_graph_am_methods);
}
