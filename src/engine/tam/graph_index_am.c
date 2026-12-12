/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 *
 * graph_index_am.c — pdb_graph_idx, an index access method that answers
 * from the graph store's CSR (compressed sparse row) adjacency.
 *
 * WHY AN INDEX ACCESS METHOD (AM) AND NOT MORE TABLE AM
 *
 * A TABLE access method cannot make adjacency indexes redundant:
 * scan_begin receives nkeys = 0, because PostgreSQL evaluates quals ABOVE
 * the access method, so an indexless table scan can only stream rows and
 * let the executor filter "edges from node N".
 *
 * An index AM is told what is being asked -- that is what an index scan IS.
 * amrescan receives the ScanKeys that scan_begin never sees, so
 * "from_node = X" arrives as data rather than as a filter applied later.
 * The adjacency question -- (from|to, type) -- is exactly what the CSR
 * answers in O(log n) + O(degree), so an amgettuple that walks an
 * adjacency run replaces a B-tree copy of the data with a pointer into
 * the CSR.
 *
 * WHAT IT SERVES
 *
 * The index stores nothing: ambuild writes one empty page for the planner,
 * aminsert is a no-op, and every probe resolves through the store at scan
 * time.  On a pdb_graph_am table a key names an adjacency run (from_node,
 * to_node), a row by id (edge_id, node_id) or a label containment
 * (node_labels), and the scan emits the TIDs the table AM (access method)
 * resolves -- a position in the base, or an id for a row outside it --
 * with the delta applied under the scan's snapshot.  On a plain heap table
 * (heap-TID mode) it emits the heap TIDs the store records for each entry,
 * and only while the store is fresh for that heap.
 */

#include "postgres.h"

#include <math.h>

#include "access/amapi.h"
#include "access/genam.h"
#include "nodes/tidbitmap.h"
#include "storage/bufmgr.h"
#include "storage/bufpage.h"
#include "storage/itemptr.h"
#include "plexaridb.h"
#include "access/relscan.h"
#include "access/tableam.h"
#include "catalog/index.h"
#include "commands/vacuum.h"
#include "fmgr.h"
#include "nodes/pathnodes.h"
#include "utils/array.h"
#include "catalog/pg_type_d.h"
#include "utils/rel.h"
#include "optimizer/cost.h"
#include "optimizer/optimizer.h"
#include "utils/selfuncs.h"
#include "utils/lsyscache.h"      /* get_attname — heap-TID mode */
#include "utils/memutils.h"       /* GetMemoryChunkContext — scan-lifetime copies */
#include "miscadmin.h"            /* CHECK_FOR_INTERRUPTS — the label scan's walk */
#include "parser/parsetree.h"     /* rt_fetch, behind planner_rt_fetch */
#include "utils/syscache.h"       /* pg_class lookups: relam/relfilenode
                                   * have no lsyscache helpers in PG16 */
#include "catalog/pg_class.h"
#include "catalog/pg_am_d.h"      /* HEAP_TABLE_AM_OID */
#include "commands/defrem.h"      /* get_am_oid: the definition check */

/* pg_class accessors lsyscache does not provide (checked against PG16). */
static Oid
pdb_idx_rel_am(Oid relid)
{
    HeapTuple tp = SearchSysCache1(RELOID, ObjectIdGetDatum(relid));
    Oid       am = InvalidOid;

    if (HeapTupleIsValid(tp))
    {
        am = ((Form_pg_class) GETSTRUCT(tp))->relam;
        ReleaseSysCache(tp);
    }
    return am;
}

/* The kind of the extension's own table an index is on, judged by the
 * table's identity.  The table is on the graph access method or, in
 * heap-TID mode while a loader holds it there, a heap.  Any other table
 * gets PDB_TAM_KIND_NONE: the index serves the store, which is the
 * extension's graph, and only through the extension's own tables. */
static int
pdb_idx_table_kind(Oid relid)
{
    int         kind = pdb_store_relid_identity(relid);
    Oid         am;

    if (kind == PDB_TAM_KIND_NONE)
        return kind;
    am = pdb_idx_rel_am(relid);
    if (am == HEAP_TABLE_AM_OID || am == get_am_oid("pdb_graph_am", true))
        return kind;
    return PDB_TAM_KIND_NONE;
}

static uint32
pdb_idx_rel_filenumber(Oid relid)
{
    HeapTuple tp = SearchSysCache1(RELOID, ObjectIdGetDatum(relid));
    uint32    rfn = 0;

    if (HeapTupleIsValid(tp))
    {
        rfn = (uint32) ((Form_pg_class) GETSTRUCT(tp))->relfilenode;
        ReleaseSysCache(tp);
    }
    return rfn;
}

/* The refusing callbacks, and several others, leave interface parameters
 * unused. */
#pragma GCC diagnostic ignored "-Wunused-parameter"

#if PG_VERSION_NUM >= 180000
/* PG18 removed pg_attribute_noreturn() in favour of the C11-style prefix. */
pg_noreturn static void pdb_idx_unimplemented(const char *cb);
#else
static void pdb_idx_unimplemented(const char *cb) pg_attribute_noreturn();
#endif

static void
pdb_idx_unimplemented(const char *cb)
{
    ereport(ERROR,
            (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
             errmsg("pdb_graph_idx: %s is not implemented", cb),
             errdetail("pdb_graph_idx reads the graph store, which reclaims "
                       "deleted entries when it is rebuilt; the index keeps no "
                       "entries of its own to remove."),
             errhint("Rebuild the store with pdb_graph_store_build().")));
}

#define PDB_IDX_STUB(name) pdb_idx_unimplemented(#name)

typedef struct PdbGraphIdxScan PdbGraphIdxScan;

/*
 * PdbGraphIdxScan — per-scan state for an adjacency probe.
 *
 * The whole point of an index AM here: amrescan is handed "from_node = N" as
 * a ScanKey, so the scan resolves N ONCE and then walks that node's
 * contiguous adjacency run.  That is O(log n) + O(degree) against a B-tree's
 * O(log n) per entry, and it reads the CSR rather than a B-tree's copy of
 * the edges.
 */
struct PdbGraphIdxScan
{
    int64   node_id;        /* the probed node, from the ScanKey */
    bool    have_key;
    bool    recheck;        /* the scan carries more keys than the one it
                             * resolves: the executor rechecks them all */

    int64  *nbrs;           /* zero-copy into the mmap'd CSR */
    int16  *types;
    int64  *edge_ids;
    int8   *dirs;
    int32   count;
    int32   pos;

    int64   base_index;     /* CSR global index of this run's first entry */

    /* ---- heap-TID mode -------------------------------------------------- */
    bool    heap_mode;      /* the indexed table is a plain heap: emit the
                             * heap TIDs the store recorded at its build
                             * instead of the table AM's TIDs */
    bool    node_key;       /* the indexed column is node_id: one node row by
                             * id (the node relation kind) */
    bool    edge_key;       /* the indexed column is edge_id: one row by id
                             * through the base's edge-id section, the view
                             * deciding whether it is still the row */
    int8    want_dir;       /* 0 = from_node index, 1 = to_node index.
                             * Each edge appears twice in the CSR (once per
                             * endpoint); only the matching-direction entry
                             * satisfies the indexed column's equality, and
                             * both map to the same heap row. */
    const ItemPointerData *tids;  /* the store's heap TID array, resolved
                                   * at rescan */

    /* Heap mode COPIES the run's dirs and TIDs at rescan.  The zero-copy
     * pointers above die whenever the store remaps under this backend
     * (gs_refresh_if_stale at any store API entry — and the scanned
     * query's own triggers can cause one), and an index scan holds its
     * state across arbitrary interleaved store calls.  A DELETE whose
     * per-row work reloads the store mid-scan would otherwise make the
     * next amgettuple read an unmapped file. */
    int8            *dirs_copy;
    ItemPointerData *tids_copy;

    /* ---- table-AM mode with a non-empty view -------------------------- */
    /* The delta view under the scan's snapshot, opened at the first rescan
     * and kept across rescans.  When it carries anything (or a segment is
     * mapped) the key's rows are materialized with it applied and emitted
     * from `rows`; otherwise the zero-copy run above is exact. */
    GsDeltaView *view;
    Snapshot     view_snap;
    GsRow       *rows;
    int32        row_count;
    bool         rows_mode;
    /* An array key (= ANY(...)): the elements, de-duplicated, resolved one
     * at a time; key_pos is the element the current run belongs to. */
    int64       *key_arr;
    int          key_n;
    int          key_pos;

    /* ---- the label key: node_labels @> ARRAY[...] --------------------- */
    /* The store's label-keyed section lists, per label, the base nodes whose
     * node_labels carry it.  The scan emits that list minus the view's
     * touched nodes, then the touched nodes at their current address, and
     * ALWAYS sets recheck: the index yields a superset and the row's own
     * array decides, so a stale or absent section costs only time.
     * lbl_all walks every base node instead of a list: for an empty-array
     * key (contained by every row), an array-of-arrays key, or a base
     * written without a label section. */
    bool         label_key;     /* the indexed column is node_labels */
    bool         lbl_active;    /* a containment key is resolved */
    bool         lbl_all;
    bool         lbl_range;     /* the list is a (lo, hi) range */
    const int32 *lbl_data;      /* into the mapping, pinned for the txn */
    int64        lbl_n;         /* list entries, or base nodes for lbl_all */
    int64        lbl_pos;
    int64       *touched;       /* the view's touched nodes, sorted */
    int32        ntouched;
    int32        touched_pos;
};

/* ---- TID encoding: MUST match graph_tam.c ------------------------------- */
/*
 * The table AM (pdb_graph_am) and this index AM address the same storage, so
 * they must agree byte-for-byte on what a TID means.  Duplicated here rather
 * than exported because the two AMs are independently registerable -- but the
 * duplication is a hazard, and the test asserts a round trip THROUGH BOTH to
 * catch a divergence rather than trusting the comment.
 *
 *   BlockNumber bit 31        0 = a position in the base, 1 = a row
 *                             outside the base, addressed by its id
 *   bits 30..0 + OffsetNumber the position or id, offsets 1-based
 */
#define PDB_IDX_TIER_BIT   0x80000000u

static inline void
pdb_tid_encode_idx(ItemPointer tid, int64 index)
{
    BlockNumber  blk = (BlockNumber) (index / PDB_TID_PER_BLOCK);
    OffsetNumber off = (OffsetNumber) (index % PDB_TID_PER_BLOCK) + 1;

    ItemPointerSet(tid, blk, off);      /* a base position: bit 31 clear */
}

/* A row outside the base is addressed by its edge id, with bit 31 set; the
 * table AM refuses ids beyond the address space the same way. */
#define PDB_IDX_EDGE_MAX  (((int64) 0x7FFFFFFF) * PDB_TID_PER_BLOCK + (PDB_TID_PER_BLOCK - 1))

static inline void
pdb_tid_encode_row(ItemPointer tid, const GsRow *row)
{
    if (row->base_index >= 0)
        pdb_tid_encode_idx(tid, row->base_index);
    else
    {
        BlockNumber  blk;
        OffsetNumber off;

        if (row->edge_id <= 0 || row->edge_id > PDB_IDX_EDGE_MAX)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("pdb_graph_idx: edge id %lld is outside the TID address space",
                            (long long) row->edge_id)));
        blk = (BlockNumber) (row->edge_id / PDB_TID_PER_BLOCK) | PDB_IDX_TIER_BIT;
        off = (OffsetNumber) (row->edge_id % PDB_TID_PER_BLOCK) + 1;
        ItemPointerSet(tid, blk, off);
    }
}

/* ---- build / modify ------------------------------------------------------ */

/*
 * The index resolves one of the table's keys, read from the first key
 * column's name (pdb_idx_beginscan): a row by edge_id or node_id, an
 * adjacency run by from_node or to_node.  An expression, a predicate, or a
 * column the table cannot resolve would have its value read as a key and
 * answer wrongly, so the build refuses them.  A further key column is left
 * to the executor's recheck (pdb_idx_rescan).
 */
static void
pdb_idx_check_definition(Relation heap, Relation index, IndexInfo *indexInfo)
{
    Oid         relam = heap->rd_rel->relam;
    const char *keys;
    char       *attname;
    bool        ok;

    /* An index on a heap is in heap-TID mode.  Its scan refuses a key it
     * cannot serve, and only the heap the store captured its TIDs from
     * matches them, so the index that a CREATE TABLE ... (LIKE ...
     * INCLUDING ALL) copy carries builds but never answers. */
    if (relam == HEAP_TABLE_AM_OID)
        return;
    if (relam != get_am_oid("pdb_graph_am", true))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("pdb_graph_idx cannot index \"%s\": it indexes only pdb_graph_am tables and heaps",
                        RelationGetRelationName(heap))));
    if (pdb_store_relation_kind(heap) == PDB_TAM_KIND_NONE)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("pdb_graph_idx cannot index \"%s\": it is not one of the extension's own tables",
                        RelationGetRelationName(heap))));
    if (indexInfo->ii_Expressions != NIL || indexInfo->ii_IndexAttrNumbers[0] == 0)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("pdb_graph_idx cannot index an expression (\"%s\" on \"%s\")",
                        RelationGetRelationName(index), RelationGetRelationName(heap)),
                 errdetail("The index resolves rows by one of the table's key columns, so an expression's value would be read as a key.")));
    if (indexInfo->ii_Predicate != NIL)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("pdb_graph_idx cannot build a partial index (\"%s\" on \"%s\")",
                        RelationGetRelationName(index), RelationGetRelationName(heap)),
                 errdetail("The index does not apply a predicate, so it would serve rows outside it.")));

    attname = get_attname(RelationGetRelid(heap), indexInfo->ii_IndexAttrNumbers[0], false);
    if (pdb_tam_relation_kind(heap) == PDB_TAM_KIND_NODE)
    {
        keys = "node_id or node_labels";
        ok = strcmp(attname, "node_id") == 0 || strcmp(attname, "node_labels") == 0;
    }
    else if (pdb_tam_relation_kind(heap) == PDB_TAM_KIND_PAYLOAD)
    {
        keys = "edge_id";
        ok = strcmp(attname, "edge_id") == 0;
    }
    else
    {
        /* The topology. */
        keys = "from_node, to_node or edge_id";
        ok = strcmp(attname, "from_node") == 0 || strcmp(attname, "to_node") == 0 ||
             strcmp(attname, "edge_id") == 0;
    }
    if (!ok)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("pdb_graph_idx cannot resolve column \"%s\" of \"%s\"",
                        attname, RelationGetRelationName(heap)),
                 errdetail("On this table it resolves only %s.", keys)));
    pfree(attname);
}

static IndexBuildResult *
pdb_idx_build(Relation heap, Relation index, IndexInfo *indexInfo)
{
    IndexBuildResult *result = palloc0(sizeof(IndexBuildResult));
    Buffer            buf;
    Page              page;
    double            n = heap->rd_rel->reltuples > 0
                          ? heap->rd_rel->reltuples : 0;

    pdb_idx_check_definition(heap, index, indexInfo);

    /*
     * Writes ONE real page, and nothing into it.
     *
     * That is the minimum the planner requires to consider the index at all.
     * An index with relpages = 0 is never chosen -- not with enable_seqscan
     * = off, enable_bitmapscan = off, and a near-zero amcostestimate.
     * Reporting reltuples correctly is not sufficient; relpages must be
     * non-zero.  amapi.h does not say so: an index AM is not called at all
     * until the planner believes the index has content.
     *
     * This is the only page the extension writes through the buffer
     * manager: the store persists through raw POSIX file I/O outside
     * PostgreSQL's storage manager.  The page stays empty -- every probe
     * resolves through the store at scan time.
     */
    buf = ReadBufferExtended(index, MAIN_FORKNUM, P_NEW, RBM_NORMAL, NULL);
    LockBuffer(buf, BUFFER_LOCK_EXCLUSIVE);

    page = BufferGetPage(buf);
    PageInit(page, BufferGetPageSize(buf), 0);

    MarkBufferDirty(buf);
    UnlockReleaseBuffer(buf);

    /*
     * Report the heap's tuple count: every edge is reachable through the
     * adjacency structure, so a CSR-backed index covers the table.
     */
    result->heap_tuples = n;
    result->index_tuples = n;
    return result;
}

static void
pdb_idx_buildempty(Relation index)
{
    /* Nothing to initialise: there is no index storage. */
}

static bool
pdb_idx_insert(Relation index, Datum *values, bool *isnull,
               ItemPointer heap_tid, Relation heapRel,
               IndexUniqueCheck checkUnique, bool indexUnchanged,
               IndexInfo *indexInfo)
{
    /*
     * Deliberately a no-op, not a refusal. This index stores nothing: every
     * probe resolves through the store at scan time (pdb_idx_resolve_key),
     * so there is no index entry to insert.  The executor calls aminsert
     * after every table-AM tuple_insert on an indexed table, so a refusal
     * here would make every INSERT into an indexed pdb_graph_am table fail.
     *
     * A row inserted through the table AM is staged in the delta, which a
     * table-AM-mode scan applies under its snapshot, as the table AM's own
     * scans do.
     */
    (void) index; (void) values; (void) isnull; (void) heap_tid;
    (void) heapRel; (void) checkUnique; (void) indexUnchanged;
    (void) indexInfo;
    return false;
}

static IndexBulkDeleteResult *
pdb_idx_bulkdelete(IndexVacuumInfo *info, IndexBulkDeleteResult *stats,
                   IndexBulkDeleteCallback callback, void *callback_state)
{ PDB_IDX_STUB(ambulkdelete); }

static IndexBulkDeleteResult *
pdb_idx_vacuumcleanup(IndexVacuumInfo *info, IndexBulkDeleteResult *stats)
{
    /*
     * Reached by ANALYZE, not only by VACUUM.  Refusing here makes the
     * table un-ANALYZE-able, so the planner never gets statistics and
     * never considers the index, which looks like "the AM does not work"
     * rather than "the AM refused".
     *
     * Returns zeros: there is no index storage to report on.
     */
    if (stats == NULL)
        stats = palloc0(sizeof(IndexBulkDeleteResult));
    return stats;
}

/* ---- planner ------------------------------------------------------------- */

static void
pdb_idx_costestimate(PlannerInfo *root, IndexPath *path, double loop_count,
                     Cost *indexStartupCost, Cost *indexTotalCost,
                     Selectivity *indexSelectivity, double *indexCorrelation,
                     double *indexPages)
{
    /*
     * NOT a refusal.  The planner calls this while CHOOSING a plan, so
     * raising here would abort any query that merely considers the index --
     * including queries that would not have used it.  Some callbacks are
     * asked "what would it cost", not "do it".
     *
     * The cost is modelled, not fixed.  A fixed low cost means the planner
     * is not making a decision -- it is being told the answer.  Selectivity
     * 1.0 would claim every row in the table matched, which for an
     * adjacency lookup is wrong by a factor of node_count and corrupts the
     * cost of everything ABOVE the scan: join order, whether to hash or
     * nest, whether to sort.
     *
     * The model, from the CSR's own header:
     *
     *   selectivity  = 1 / node_count       one node's run out of all runs
     *   rows         = total_neighbors / node_count      = average degree
     *   startup      = O(log n) binary search over offsets[]
     *   per-row      = a sequential read from an mmap'd array
     *
     * The store is memory-mapped, so there is no per-page random I/O to
     * charge: pages is 0 and the work is CPU plus page-cache residency.  That
     * is the honest shape even though it flatters this AM -- and it is why
     * the numbers below are cpu_operator_cost multiples rather than
     * random_page_cost ones.
     */
    int32       node_count;
    int64       total_neighbors;
    double      avg_degree;
    double      num_index_tuples;
    bool        heap_mode = false;

    /* On a table that is not the extension's own the index serves nothing,
     * and its estimate must not read the store either: the counts and the
     * labels' sizes are the graph's. */
    {
        RangeTblEntry *rte = planner_rt_fetch(path->indexinfo->rel->relid, root);

        if (rte == NULL || !OidIsValid(rte->relid) ||
            pdb_idx_table_kind(rte->relid) == PDB_TAM_KIND_NONE)
        {
            *indexStartupCost = disable_cost;
            *indexTotalCost = disable_cost;
            *indexSelectivity = 1.0e-6;
            *indexCorrelation = 0.0;
            *indexPages = 0.0;
            return;
        }
    }

    /* Heap-TID mode: when the indexed table is a plain heap, this index
     * can serve only while the store holds heap TIDs, they were captured
     * from this table's relfilenumber, and the store is fresh (an empty
     * delta, no pending segments, no edge UPDATEs since the build).
     * Otherwise return disable_cost so the planner chooses another path.
     * amrescan refuses under the same conditions; deciding here keeps that
     * error for a cached plan that outlived the check. */
    {
        RangeTblEntry *rte = planner_rt_fetch(path->indexinfo->rel->relid, root);

        if (rte != NULL && OidIsValid(rte->relid) &&
            pdb_idx_rel_am(rte->relid) == HEAP_TABLE_AM_OID)
        {
            heap_mode = true;
            /*
             * PASSIVE checks only — never graph_store_ensure_loaded()
             * here.  amcostestimate runs inside create_index_paths, and
             * loading the store mid-planning (or reloading it for another
             * graph) swaps mmaps and processes invalidations under
             * planner structures built from the relcache, which crashes
             * the planner's semijoin costing
             * (adjust_rowcount_for_semijoins).  A backend that has never
             * mapped the store doesn't get this index until it does;
             * execution-time paths (amrescan) may still load. */
            if (!graph_store_loaded_raw() ||
                graph_store_neighbor_tids_base() == NULL ||
                graph_store_heap_tid_relfilenumber() !=
                    pdb_idx_rel_filenumber(rte->relid) ||
                graph_store_delta_count() != 0 ||
                graph_store_segments_pending() != 0 ||
                graph_store_heap_update_count() != 0)
            {
                *indexStartupCost = disable_cost;
                *indexTotalCost = disable_cost;
                *indexSelectivity = 1.0e-6;
                *indexCorrelation = 0.0;
                *indexPages = 0.0;
                return;
            }
        }
    }

    /* Not is_loaded(), for the reason the table AM's
     * relation_estimate_size records: a planning backend may not have the
     * store mapped yet, and is_loaded() would send every fresh connection
     * down the unknown branch. */
    {
        int64   hn = 0, ht = 0;

        /* Passive in both modes: a planner-time load processes
         * invalidations under the planner's structures and crashes
         * create_index_paths; the header is read, not mapped. */
        if (heap_mode ? graph_store_loaded_raw() : graph_store_header_counts(&hn, &ht))
        {
            node_count = heap_mode ? graph_store_node_count() : (int32) hn;
            total_neighbors = heap_mode ? graph_store_total_neighbors() : ht;
        }
        else
        {
            node_count = 0;
            total_neighbors = 0;
        }
    }

    /* A key on node_labels, node_id or edge_id has its own estimate: a
     * label's list, or one row by id. */
    if (path->indexinfo->indexkeys[0] > 0)
    {
        RangeTblEntry *rte = planner_rt_fetch(path->indexinfo->rel->relid, root);

        if (rte != NULL && OidIsValid(rte->relid))
        {
            char *attname = get_attname(rte->relid, path->indexinfo->indexkeys[0], true);

            if (attname != NULL && strcmp(attname, "node_labels") == 0)
            {
                /* A containment key selects a label's list.  Its length is
                 * read from the section when the clause carries a constant
                 * and this backend has the store mapped (passively: never a
                 * load at plan time); otherwise the containment default. */
                double      nodes = (double) Max(node_count, 1);
                double      rows = -1.0;
                ListCell   *lc;

                foreach(lc, path->indexclauses)
                {
                    IndexClause *ic = (IndexClause *) lfirst(lc);
                    Expr       *clause = ic->rinfo->clause;
                    Node       *rarg;

                    if (!IsA(clause, OpExpr) ||
                        list_length(((OpExpr *) clause)->args) != 2)
                        break;
                    rarg = (Node *) lsecond(((OpExpr *) clause)->args);
                    if (IsA(rarg, Const) && !((Const *) rarg)->constisnull &&
                        !heap_mode && graph_store_loaded_raw() &&
                        graph_store_has_label_section())
                    {
                        ArrayType  *arr = DatumGetArrayTypeP(((Const *) rarg)->constvalue);

                        if (ARR_ELEMTYPE(arr) == TEXTOID)
                        {
                            int16       elemlen;
                            bool        elembyval;
                            char        elemalign;
                            Datum      *elems;
                            bool       *nulls;
                            int         n, i;
                            int64       ln = 0;
                            bool        lr;
                            const int32 *ld;

                            get_typlenbyvalalign(TEXTOID, &elemlen, &elembyval, &elemalign);
                            deconstruct_array(arr, TEXTOID, elemlen, elembyval, elemalign,
                                              &elems, &nulls, &n);
                            for (i = 0; i < n; i++)
                                if (!nulls[i])
                                {
                                    char *lbl = TextDatumGetCString(elems[i]);

                                    rows = graph_store_label_section(lbl, &ln, &lr, &ld)
                                        ? (double) ln : 1.0;
                                    pfree(lbl);
                                    break;
                                }
                            if (rows < 0.0)
                                rows = nodes;       /* the empty array: every node */
                        }
                    }
                    break;
                }
                if (rows < 0.0)
                    rows = Max(1.0, nodes * 0.005);
                if (rows > nodes)
                    rows = nodes;
                *indexSelectivity = rows / nodes;
                /* Startup is the walk of the section, a compare per label
                 * in the build; each row costs an id read and the TID
                 * encode. */
                *indexStartupCost = 16.0 * cpu_operator_cost;
                *indexTotalCost = *indexStartupCost
                                  + rows * (cpu_index_tuple_cost + cpu_operator_cost);
                *indexCorrelation = 1.0;    /* index order is id order */
                *indexPages = 0.0;
                pfree(attname);
                return;
            }
            if (attname != NULL && strcmp(attname, "node_id") == 0)
            {
                double nodes = (double) Max(node_count, 1);

                *indexSelectivity = 1.0 / nodes;
                *indexStartupCost = ceil(log(nodes + 1.0) / log(2.0)) * cpu_operator_cost;
                *indexTotalCost = *indexStartupCost + cpu_index_tuple_cost + cpu_operator_cost;
                *indexCorrelation = 0.0;
                *indexPages = 1.0;
                pfree(attname);
                return;
            }
            if (attname != NULL && strcmp(attname, "edge_id") == 0)
            {
                double  edges = (double) Max(total_neighbors / 2, 1);   /* 1 with no base: still one row */

                *indexSelectivity = 1.0 / edges;
                *indexStartupCost = ceil(log(edges + 1.0) / log(2.0)) * cpu_operator_cost;
                *indexTotalCost = *indexStartupCost + cpu_index_tuple_cost + cpu_operator_cost;
                *indexCorrelation = 0.0;
                *indexPages = 1.0;
                pfree(attname);
                return;
            }
            if (attname)
                pfree(attname);
        }
    }

    if (node_count <= 0 || total_neighbors <= 0)
    {
        /* No base (yet): the rows are the delta's.  A probe still selects
         * one node's run out of them; price it as a small index scan so
         * the planner prefers it to rescanning the whole table. */
        double  rows = Max(1.0, ((double) graph_store_delta_count()
                                 + (double) graph_store_staged_count()) / 2.0);

        *indexSelectivity = 1.0 / rows;
        *indexStartupCost = cpu_operator_cost * 4.0;
        *indexTotalCost = *indexStartupCost + cpu_index_tuple_cost * 4.0;
        *indexCorrelation = 0.0;
        *indexPages = 1.0;
        return;
    }

    avg_degree = (double) total_neighbors / (double) node_count;



    /* Heap mode serves one direction of each run: the bidirectional store
     * holds two entries per edge, and the direction filter halves what a
     * probe emits. */
    if (heap_mode)
        avg_degree = avg_degree / 2.0;

    /*
     * One equality key selects one node's adjacency run.  Selectivity is
     * expressed against the TABLE's row count (total_neighbors), and a run
     * holds avg_degree of them, so it reduces to 1/node_count.
     */
    *indexSelectivity = 1.0 / (double) node_count;

    num_index_tuples = avg_degree;

    /*
     * Startup: the binary search over offsets[].  log2(node_count) compares,
     * each a cpu_operator_cost -- small, and correctly small: resolution is
     * a binary search, not a walk of the runs.
     */
    *indexStartupCost = ceil(log((double) node_count + 1.0) / log(2.0))
                        * cpu_operator_cost;

    /*
     * Per row: one sequential array read plus the TID encode.  cpu_index_
     * tuple_cost is the planner's own name for exactly this -- walking an
     * index entry -- so use it rather than a hand-picked constant.
     */
    *indexTotalCost = *indexStartupCost
                      + num_index_tuples * (cpu_index_tuple_cost
                                            + cpu_operator_cost);

    /*
     * Adjacency runs are contiguous in the CSR and emitted in order, and the
     * TID encoding is monotonic in the global index, so the TIDs this AM
     * produces are perfectly ordered.  That is what correlation 1.0 means,
     * and here it is a fact about the layout rather than a statistic.
     */
    *indexCorrelation = 1.0;

    /* mmap'd: no index pages to fetch. */
    *indexPages = 0.0;
}

static bytea *
pdb_idx_options(Datum reloptions, bool validate) { return NULL; }

static bool
pdb_idx_validate(Oid opclassoid) { return true; }

/* ---- scan ---------------------------------------------------------------- */

static IndexScanDesc
pdb_idx_beginscan(Relation r, int nkeys, int norderbys)
{
    IndexScanDesc scan = RelationGetIndexScan(r, nkeys, norderbys);
    PdbGraphIdxScan *st = palloc0(sizeof(PdbGraphIdxScan));
    Oid         indrelid = r->rd_index->indrelid;

    /* Heap-TID mode: over a plain heap table this index emits the heap
     * TIDs the store recorded; over a pdb_graph_am table it emits the
     * table AM's TID encoding (see pdb_tid_encode_row).
     * The indexed column decides what a key names -- an adjacency run and
     * its direction filter for from_node/to_node, a row by id for edge_id
     * or node_id, a label containment for node_labels -- and any other
     * name refuses here. */
    if (pdb_idx_table_kind(indrelid) == PDB_TAM_KIND_NONE)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("pdb_graph_idx serves only the extension's own tables: \"%s\" is not on one of them",
                        RelationGetRelationName(r))));
    st->want_dir = -1;
    st->heap_mode = (pdb_idx_rel_am(indrelid) == HEAP_TABLE_AM_OID);
    if (r->rd_index->indkey.values[0] > 0)
    {
        char *attname = get_attname(indrelid,
                                    r->rd_index->indkey.values[0], false);

        if (strcmp(attname, "from_node") == 0)
            st->want_dir = 0;
        else if (strcmp(attname, "to_node") == 0)
            st->want_dir = 1;
        else if (strcmp(attname, "edge_id") == 0)
        {
            st->edge_key = true;
            st->want_dir = 0;       /* the forward entry is the row */
        }
        else if (strcmp(attname, "node_id") == 0)
        {
            /* The node relation's key: the id names one node row, not the
             * adjacency of a node (which from_node/to_node name). */
            st->node_key = true;
            st->want_dir = 0;
        }
        else if (strcmp(attname, "node_labels") == 0)
        {
            /* The node relation's label key: a containment names the nodes
             * whose array carries a label, through the store's section. */
            st->label_key = true;
            st->want_dir = 0;
        }
        else
            /* The build checked the name; a rename since would make the
             * scan read the key as an adjacency owner and emit the wrong
             * rows, so refuse here as well. */
            ereport(ERROR,
                    (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                     errmsg("pdb_graph_idx: cannot scan a key named \"%s\"", attname),
                     errhint("The key column must be from_node, to_node, edge_id, node_id or node_labels.")));
        pfree(attname);
    }

    scan->opaque = st;
    return scan;
}


static int
pdb_idx_int64_cmp(const void *a, const void *b)
{
    int64 x = *(const int64 *) a, y = *(const int64 *) b;

    return x < y ? -1 : (x > y);
}

static void pdb_idx_resolve_key(IndexScanDesc scan, PdbGraphIdxScan *st);

/* Whether the id is among the view's touched nodes, which the caller
 * passes sorted. */
static bool
pdb_idx_touched_has(const int64 *ids, int32 n, int64 id)
{
    int32   lo = 0, hi = n;

    while (lo < hi)
    {
        int32   mid = lo + (hi - lo) / 2;

        if (ids[mid] < id)
            lo = mid + 1;
        else if (ids[mid] > id)
            hi = mid;
        else
            return true;
    }
    return false;
}

/*
 * A containment key on node_labels: the label is the array's first element,
 * and the candidates are the section's list for it.  The view's touched
 * nodes are collected here, once per rescan, so the base pass can skip them
 * and the touched pass can address each at its current version.
 */
static void
pdb_idx_rescan_label(IndexScanDesc scan, PdbGraphIdxScan *st,
                     ScanKey keys, int nkeys)
{
    MemoryContext scan_cxt = GetMemoryChunkContext(scan->opaque);
    MemoryContext old;
    char       *label = NULL;

    st->lbl_active = false;
    st->lbl_all = false;
    st->lbl_range = false;
    st->lbl_data = NULL;
    st->lbl_n = st->lbl_pos = 0;
    st->touched_pos = 0;
    if (st->touched)
    {
        pfree(st->touched);
        st->touched = NULL;
    }
    st->ntouched = 0;
    /* The row's own array always decides: the index yields a superset. */
    st->recheck = true;

    if (keys[0].sk_strategy != 2 || (keys[0].sk_flags & SK_ISNULL))
        return;                 /* containment only; a NULL array holds nothing */

    if (keys[0].sk_flags & SK_SEARCHARRAY)
        st->lbl_all = true;     /* @> ANY(array of arrays): every node, rechecked */
    else
    {
        ArrayType  *arr = DatumGetArrayTypeP(keys[0].sk_argument);
        Oid         elemtype = ARR_ELEMTYPE(arr);

        if (elemtype == TEXTOID)
        {
            int16       elemlen;
            bool        elembyval;
            char        elemalign;
            Datum      *elems;
            bool       *nulls;
            int         n, i;

            get_typlenbyvalalign(elemtype, &elemlen, &elembyval, &elemalign);
            deconstruct_array(arr, elemtype, elemlen, elembyval, elemalign,
                              &elems, &nulls, &n);
            for (i = 0; i < n && label == NULL; i++)
                if (!nulls[i])
                    label = TextDatumGetCString(elems[i]);
        }
        /* With no usable element, walk every node: the empty array is
         * contained by every row, and any other shape is left to the
         * recheck. */
        if (label == NULL)
            st->lbl_all = true;
    }

    /* The view and the section are read against this mapping: pin it for
     * the transaction, as the node key's scan does.  ensure_loaded rather
     * than a passive check, so a base without a label section (or no base,
     * before the first build) still serves the view's rows. */
    (void) graph_store_ensure_loaded();
    graph_store_pin();
    old = MemoryContextSwitchTo(scan_cxt);
    if (st->view == NULL || st->view_snap != scan->xs_snapshot)
    {
        graph_store_delta_view_close(st->view);
        st->view = graph_store_delta_view_open(scan->xs_snapshot);
        st->view_snap = scan->xs_snapshot;
    }
    st->touched = graph_store_view_touched_nodes(st->view, &st->ntouched);
    MemoryContextSwitchTo(old);

    if (!st->lbl_all && graph_store_has_label_section())
    {
        /* Read the section's list.  A label absent from the build has no
         * base node carrying it, and the pass over touched nodes alone
         * answers. */
        if (!graph_store_label_section(label, &st->lbl_n, &st->lbl_range,
                                       &st->lbl_data))
            st->lbl_n = 0;
    }
    else
    {
        /* Walk every base node, rechecked: the base has no label section
         * (until its next build), or every node was asked for. */
        st->lbl_all = true;
        st->lbl_n = graph_store_node_count();
    }
    if (label)
        pfree(label);
    st->lbl_active = true;
    st->have_key = true;
}

static void
pdb_idx_rescan(IndexScanDesc scan, ScanKey keys, int nkeys,
               ScanKey orderbys, int norderbys)
{
    PdbGraphIdxScan *st = (PdbGraphIdxScan *) scan->opaque;

    st->have_key = false;
    st->count = st->pos = 0;
    st->base_index = 0;
    /* The scan resolves its first key.  A further key on the column -- an
     * = ANY list beside an equality, a join key beside a constant -- is
     * left to the executor's recheck, which reads the row each TID names;
     * without the recheck the second key would be ignored. */
    st->recheck = (nkeys > 1);

    /*
     * THE PREDICATE ARRIVES HERE.  A table access method's scan_begin
     * receives nkeys = 0 -- PostgreSQL evaluates quals above it -- while
     * this receives attno = 1, strategy = 1 for "from_node = N".  That
     * difference is the entire reason this index access method exists.
     */
    if (nkeys < 1 || keys == NULL)
        return;                 /* no key: the scan yields nothing */

    if (st->label_key)
    {
        pdb_idx_rescan_label(scan, st, keys, nkeys);
        return;
    }

    if (keys[0].sk_strategy != 1 || (keys[0].sk_flags & SK_ISNULL))
        return;                 /* only equality on the leading column */

    if (keys[0].sk_flags & SK_SEARCHARRAY)
    {
        /* = ANY(array): the executor hands the whole array in one key when
         * amsearcharray is declared, and the planner offers this path only
         * then.  Without it "edge_id = ANY($1)", the shape Cypher's Expand
         * uses to fetch the properties of the edges it kept, would scan the
         * whole topology table.  The elements are de-duplicated and then
         * resolved one at a time, so a repeated element yields its row
         * once, as a filter would. */
        ArrayType  *arr = DatumGetArrayTypeP(keys[0].sk_argument);
        Oid         elemtype = ARR_ELEMTYPE(arr);
        int16       elemlen;
        bool        elembyval;
        char        elemalign;
        Datum      *elems;
        bool       *nulls;
        int         n, i, k = 0;
        MemoryContext scan_cxt = GetMemoryChunkContext(scan->opaque);

        /* The opclass compares bigint against integer and smallint too
         * (ARRAY[1] is integer[]), and the planner hands the array in the
         * type it was written in. */
        if (elemtype != INT8OID && elemtype != INT4OID && elemtype != INT2OID)
            ereport(ERROR,
                    (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                     errmsg("pdb_graph_idx: an array key must be an integer array")));
        get_typlenbyvalalign(elemtype, &elemlen, &elembyval, &elemalign);
        deconstruct_array(arr, elemtype, elemlen, elembyval, elemalign,
                          &elems, &nulls, &n);
        if (st->key_arr)
        {
            pfree(st->key_arr);
            st->key_arr = NULL;
        }
        if (n > 0)
        {
            st->key_arr = (int64 *) MemoryContextAllocExtended(scan_cxt, (size_t) n * sizeof(int64), MCXT_ALLOC_HUGE);
            for (i = 0; i < n; i++)
            {
                if (nulls[i])
                    continue;
                st->key_arr[k++] = elemtype == INT8OID ? DatumGetInt64(elems[i])
                                 : elemtype == INT4OID ? (int64) DatumGetInt32(elems[i])
                                                       : (int64) DatumGetInt16(elems[i]);
            }
            if (k > 1)
            {
                int64 *a = st->key_arr;
                int    w = 1;

                pg_qsort(a, k, sizeof(int64), pdb_idx_int64_cmp);
                for (i = 1; i < k; i++)
                    if (a[i] != a[w - 1])
                        a[w++] = a[i];
                k = w;
            }
        }
        st->key_n = k;
        st->key_pos = 0;
        if (k == 0)
            return;                 /* an empty array: nothing matches */
        st->node_id = st->key_arr[0];
    }
    else
    {
        st->key_n = 0;
        st->key_pos = 0;
        st->node_id = DatumGetInt64(keys[0].sk_argument);
    }
    st->have_key = true;
    pdb_idx_resolve_key(scan, st);
}

/* Resolve the current key element into an adjacency run, or into one row
 * by id.  Rescan calls this for a single key, and the scan calls it once
 * per element of an array key. */
static void
pdb_idx_resolve_key(IndexScanDesc scan, PdbGraphIdxScan *st)
{
    st->count = st->pos = 0;
    st->base_index = 0;

    /* Heap mode: the raw refresh variant — remap on staleness but NEVER
     * resolve the current graph (that path runs SPI, forbidden inside an
     * AM callback; see graph_store_loaded_raw's comment).  Table-AM mode
     * keeps ensure_loaded: those scans are graph-contextual. */
    if (st->heap_mode
        ? !graph_store_refresh_and_loaded_raw()
        : !graph_store_ensure_loaded())
    {
        if (st->heap_mode)
            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                     errmsg("pdb_graph_idx: graph store not loaded"),
                     errhint("Run SELECT pdb_graph_store_build() first.")));
        /* Table-AM mode with no base (before the first build): the view still
         * holds the delta's rows, served below. */
    }

    /*
     * Heap-TID mode gate.  Refusal, not a wrong answer: a cached plan can
     * outlive planning-time freshness, and serving stale topology here
     * would silently diverge from the heap the way no btree ever could.
     * amcostestimate returns disable_cost under the same conditions, so
     * the planner normally avoids this index; these errors catch a cached
     * plan made while the store was fresh.
     */
    if (st->heap_mode)
    {
        if (st->want_dir < 0)
            ereport(ERROR,
                    (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                     errmsg("pdb_graph_idx: heap-table indexes are supported only on from_node or to_node")));
        st->tids = graph_store_neighbor_tids_base();
        if (st->tids == NULL ||
            graph_store_heap_tid_relfilenumber() !=
                pdb_idx_rel_filenumber(scan->indexRelation->rd_index->indrelid))
            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                     errmsg("pdb_graph_idx: store heap TIDs are absent or stale"),
                     errhint("Rebuild from the heap: SELECT pdb_graph_store_build().")));
        if (graph_store_delta_count() != 0 ||
            graph_store_segments_pending() != 0)
            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                     errmsg("pdb_graph_idx: graph store has pending delta or segments"),
                     errhint("Fold first: SELECT pdb_graph_store_minor_fold(), or rebuild.")));
        /* A non-HOT UPDATE moves a row to a TID the array does not hold;
         * the statement trigger counts every edge UPDATE and only a
         * rebuild recaptures the TIDs. */
        if (graph_store_heap_update_count() != 0)
            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                     errmsg("pdb_graph_idx: pdb_edges rows were updated since the store's heap TIDs were captured"),
                     errhint("Rebuild from the heap: SELECT pdb_graph_store_build().")));
        if (st->edge_key)
        {
            /* One row by id: the forward entry's heap TID. */
            MemoryContext scan_cxt = GetMemoryChunkContext(scan->opaque);
            int64   pos;

            if (st->dirs_copy == NULL)
                st->dirs_copy = (int8 *) MemoryContextAlloc(scan_cxt, sizeof(int8));
            if (st->tids_copy == NULL)
                st->tids_copy = (ItemPointerData *)
                    MemoryContextAlloc(scan_cxt, sizeof(ItemPointerData));
            st->count = 0;
            if (graph_store_edge_index_lookup(st->node_id, &pos))
            {
                st->dirs_copy[0] = 0;
                st->tids_copy[0] = st->tids[pos];
                st->count = 1;
            }
            return;
        }
    }

    /* Table-AM mode: the key's rows under the scan's snapshot.  The view
     * is opened once per scan; rows are materialized per rescan only when
     * the view has something to apply. */
    if (!st->heap_mode)
    {
        MemoryContext scan_cxt = GetMemoryChunkContext(scan->opaque);
        MemoryContext old = MemoryContextSwitchTo(scan_cxt);

        /* The view and the rows it yields are read against this mapping:
         * pin it for the transaction, as the table AM's scan does. */
        graph_store_pin();
        if (st->view == NULL || st->view_snap != scan->xs_snapshot)
        {
            graph_store_delta_view_close(st->view);
            st->view = graph_store_delta_view_open(scan->xs_snapshot);
            st->view_snap = scan->xs_snapshot;
        }
        if (st->rows)
            pfree(st->rows);
        st->rows = NULL;
        st->row_count = 0;
        if (st->edge_key || st->node_key)
        {
            /* One row by id: the base entry when the section has it and
             * the view has not removed or moved it, else the view's row
             * (an edge in the delta or a segment), else nothing.  A node
             * key resolves the node's own row instead. */
            GsRow   row;
            int64   owner, pos;
            bool    live = false;

            if (st->node_key)
            {
                /* The node relation: the key is a node id, and the row's
                 * address is its index in the base or the id itself for a
                 * node the delta added. */
                if (graph_store_node_exists(st->view, st->node_id))
                {
                    int32 nidx = graph_store_node_index(st->node_id);

                    memset(&row, 0, sizeof(row));
                    row.edge_id = st->node_id;
                    row.base_index = nidx;      /* -1: the delta's */
                    owner = 0;
                    live = true;
                }
            }
            else if (scan->heapRelation != NULL &&
                RelationGetDescr(scan->heapRelation)->natts == 3)
            {
                /* The payload relation: one row by id, addressed by the
                 * id itself, when the edge carries a container under the
                 * view. */
                char   *b;
                uint32  l;

                if (graph_store_edge_props(st->view, st->node_id, &b, &l))
                {
                    pfree(b);
                    memset(&row, 0, sizeof(row));
                    row.edge_id = st->node_id;
                    row.base_index = -1;
                    owner = 0;
                    live = true;
                }
            }
            else if (graph_store_edge_index_lookup(st->node_id, &pos) &&
                !graph_store_view_touches_edge(st->view, st->node_id))
            {
                int64   nbr, eid;
                int16   type;
                int8    dir;
                int32   gid = 1;
                bool    indef = true;

                if (graph_store_entry_at(pos, &owner, &nbr, &type, &eid, &dir))
                {
                    (void) graph_store_entry_membership_at(pos, &gid, &indef);
                    row.nbr = nbr;
                    row.edge_id = eid;
                    row.base_index = pos;
                    row.graph_id = gid;
                    row.edge_type = type;
                    row.dir = dir;
                    row.in_default = indef ? 1 : 0;
                    live = true;
                }
            }
            else
                live = graph_store_view_row_by_edge_id(st->view, st->node_id, &owner, &row);
            st->rows_mode = true;
            if (live)
            {
                st->rows = palloc(sizeof(GsRow));
                st->rows[0] = row;
                st->row_count = 1;
            }
        }
        else
        {
            st->rows_mode = !graph_store_delta_view_is_empty(st->view);
            if (st->rows_mode)
                st->row_count = graph_store_rows_for_node(st->node_id, st->view, &st->rows);
        }
        MemoryContextSwitchTo(old);
        if (st->rows_mode)
        {
            st->count = st->row_count;
            st->pos = 0;
            return;
        }
    }

    /*
     * Heap mode, and table-AM mode with an empty view, read the base run.
     * O(log n): the run lookup binary-searches node_ids and returns
     * offsets[idx] directly.  Walking every node's run to accumulate a
     * base index would be correct but O(n) per probe, and the index would
     * lose to the B-tree it replaces.
     *
     * The base index is what a base TID encodes, and the table AM resolves
     * the same value the same way, so the two agree by construction.
     * Table-AM mode uses the viewed variant, which does not refuse when the
     * delta's shared buffer was dropped: the view then reads the journal,
     * so the base run beside it is still exact.
     */
    if (st->heap_mode)
        (void) graph_store_get_neighbor_run(st->node_id, &st->nbrs, &st->types,
                                            &st->edge_ids, &st->dirs,
                                            &st->count, &st->base_index);
    else
        (void) graph_store_get_neighbor_run_viewed(st->node_id, &st->nbrs, &st->types,
                                                   &st->edge_ids, &st->dirs,
                                                   &st->count, &st->base_index);

    /* Heap mode: copy dirs + TIDs out of the mmap NOW (see the struct
     * comment — the pointers are only valid until the next store API
     * call, and the scan outlives that). */
    if (st->heap_mode && st->count > 0)
    {
        /*
         * The copies MUST live in the scan opaque's own memory context,
         * not CurrentMemoryContext: amrescan runs under short-lived
         * executor contexts that nested loops reset between rescans, so
         * a CurrentMemoryContext palloc here leaves st->*_copy dangling
         * after the reset and the next rescan's pfree corrupts the heap,
         * which surfaces as a crash queries later.
         */
        MemoryContext scan_cxt = GetMemoryChunkContext(scan->opaque);

        if (st->dirs == NULL)
            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                     errmsg("pdb_graph_idx: store lacks direction bits"),
                     errhint("Rebuild: SELECT pdb_graph_store_build().")));
        if (st->dirs_copy)
            pfree(st->dirs_copy);
        if (st->tids_copy)
            pfree(st->tids_copy);
        st->dirs_copy = (int8 *)
            MemoryContextAllocExtended(scan_cxt, (size_t) st->count * sizeof(int8), MCXT_ALLOC_HUGE);
        memcpy(st->dirs_copy, st->dirs, (size_t) st->count * sizeof(int8));
        st->tids_copy = (ItemPointerData *)
            MemoryContextAllocExtended(scan_cxt, (size_t) st->count * sizeof(ItemPointerData), MCXT_ALLOC_HUGE);
        memcpy(st->tids_copy, &st->tids[st->base_index],
               (size_t) st->count * sizeof(ItemPointerData));
    }
}

/* Advance an array key to its next element; false when none is left. */
static bool
pdb_idx_next_key(IndexScanDesc scan, PdbGraphIdxScan *st)
{
    if (st->key_n == 0 || st->key_pos + 1 >= st->key_n)
        return false;
    st->key_pos++;
    st->node_id = st->key_arr[st->key_pos];
    pdb_idx_resolve_key(scan, st);
    return true;
}

static bool pdb_idx_gettuple_current(IndexScanDesc scan, PdbGraphIdxScan *st);

static bool
pdb_idx_gettuple(IndexScanDesc scan, ScanDirection direction)
{
    PdbGraphIdxScan *st = (PdbGraphIdxScan *) scan->opaque;

    if (direction != ForwardScanDirection)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("pdb_graph_idx: only forward scans are implemented"),
                 errdetail("amcanbackward is false; adjacency runs have no "
                           "reverse ordering to walk.")));

    for (;;)
    {
        if (pdb_idx_gettuple_current(scan, st))
            return true;
        if (!pdb_idx_next_key(scan, st))
            return false;
    }
}

/*
 * The next candidate of a label scan: the section's list (or every base
 * node) less the touched nodes, in index order, then the touched nodes that
 * still exist, each at the address the node key's scan gives it.  Recheck is
 * always set (see the struct).
 */
static bool
pdb_idx_gettuple_label(IndexScanDesc scan, PdbGraphIdxScan *st)
{
    if (!st->lbl_active)
        return false;
    while (st->lbl_pos < st->lbl_n)
    {
        int64   i = st->lbl_pos++;
        int32   idx = st->lbl_all ? (int32) i
                    : st->lbl_range ? st->lbl_data[0] + (int32) i
                                    : st->lbl_data[i];
        int64   id;

        if ((i & 0xFFFF) == 0)
            CHECK_FOR_INTERRUPTS();
        id = graph_store_node_id_at(idx);
        if (id <= 0 || pdb_idx_touched_has(st->touched, st->ntouched, id))
            continue;
        pdb_tam_node_tid(&scan->xs_heaptid, id, idx);
        scan->xs_recheck = true;
        return true;
    }
    while (st->touched_pos < st->ntouched)
    {
        int64   id = st->touched[st->touched_pos++];

        if (!graph_store_node_exists(st->view, id))
            continue;
        pdb_tam_node_tid(&scan->xs_heaptid, id, graph_store_node_index(id));
        scan->xs_recheck = true;
        return true;
    }
    return false;
}

static bool
pdb_idx_gettuple_current(IndexScanDesc scan, PdbGraphIdxScan *st)
{
    if (st->label_key)
        return pdb_idx_gettuple_label(scan, st);
    if (!st->have_key || st->pos >= st->count)
        return false;

    if (st->heap_mode)
    {
        /* Skip entries of the other direction: they are the same edges
         * seen from the other endpoint, and their heap rows do not
         * satisfy this index's column equality.  Reads the rescan-time
         * copies, never the mmap. */
        while (st->pos < st->count && st->dirs_copy[st->pos] != st->want_dir)
            st->pos++;
        if (st->pos >= st->count)
            return false;
        scan->xs_heaptid = st->tids_copy[st->pos];
        st->pos++;
        scan->xs_recheck = st->recheck;
        return true;
    }

    /*
     * Emit the TID of this adjacency entry, in the SAME encoding the table
     * access method resolves.  If these two ever disagree the planner
     * fetches a real row that is not the row the index pointed at -- a wrong
     * answer with no error, the one failure a storage engine must not have.
     */
    /* Table-AM mode: the table's row is the edge, so a key on from_node
     * names the run's outgoing entries and a key on to_node its incoming
     * ones; the other direction's entries are the same edges seen from the
     * far end. */
    if (st->rows_mode)
    {
        while (st->pos < st->count &&
               st->want_dir >= 0 && st->rows[st->pos].dir != st->want_dir)
            st->pos++;
        if (st->pos >= st->count)
            return false;
        if (st->node_key)
            /* A node row is addressed as the table's own scan addresses
             * it: by base index, by id, or through the registry for an id
             * too large for the id address space. */
            pdb_tam_node_tid(&scan->xs_heaptid, st->rows[st->pos].edge_id,
                             (int32) st->rows[st->pos].base_index);
        else
            pdb_tid_encode_row(&scan->xs_heaptid, &st->rows[st->pos]);
        st->pos++;
        scan->xs_recheck = st->recheck;
        return true;
    }
    if (st->want_dir >= 0 && st->dirs)
    {
        while (st->pos < st->count && st->dirs[st->pos] != st->want_dir)
            st->pos++;
        if (st->pos >= st->count)
            return false;
    }
    pdb_tid_encode_idx(&scan->xs_heaptid, st->base_index + st->pos);
    st->pos++;

    scan->xs_recheck = st->recheck;
    return true;
}

static int64 pdb_idx_getbitmap_current(IndexScanDesc scan, PdbGraphIdxScan *st, TIDBitmap *tbm);

static int64
pdb_idx_getbitmap(IndexScanDesc scan, TIDBitmap *tbm)
{
    PdbGraphIdxScan *st = (PdbGraphIdxScan *) scan->opaque;
    int64       total = 0;

    for (;;)
    {
        total += pdb_idx_getbitmap_current(scan, st, tbm);
        if (!pdb_idx_next_key(scan, st))
            return total;
    }
}

static int64
pdb_idx_getbitmap_current(IndexScanDesc scan, PdbGraphIdxScan *st, TIDBitmap *tbm)
{
    ItemPointerData *tids;
    int32       i;

    /*
     * The same adjacency run amgettuple walks one entry at a time, handed to
     * the bitmap in a single call.  amrescan has already done the O(log n)
     * lookup, so this is O(degree) and nothing more.
     *
     * Without this callback the planner cannot use the index for anything
     * that needs a bitmap -- an OR of adjacency predicates, or a BitmapAnd
     * with another index -- because BitmapOr and BitmapAnd have no other
     * way to combine index outputs.  An IN list arrives as one array key
     * (amsearcharray is true), resolved element by element.
     */
    if (st->label_key)
    {
        /* The label scan's candidates, batched into the bitmap with the
         * recheck the scan always carries; a BitmapOr of label scans is how
         * an OR of labels can use the index at all. */
        ItemPointerData batch[1024];
        int32       n = 0;
        int64       total = 0;

        while (pdb_idx_gettuple_label(scan, st))
        {
            batch[n++] = scan->xs_heaptid;
            if (n == lengthof(batch))
            {
                tbm_add_tuples(tbm, batch, n, true);
                total += n;
                n = 0;
            }
        }
        if (n > 0)
        {
            tbm_add_tuples(tbm, batch, n, true);
            total += n;
        }
        return total;
    }

    if (!st->have_key || st->count <= 0)
        return 0;

    /*
     * tbm_add_tuples takes an array, and building one is worth it over
     * per-entry calls: a high-degree node can have thousands of
     * neighbours, and this is one palloc against thousands of calls.
     */
    tids = (ItemPointerData *) palloc_extended(sizeof(ItemPointerData) * st->count, MCXT_ALLOC_HUGE);

    if (st->heap_mode)
    {
        int32 n = 0;

        /* Same direction filter and same heap TIDs as amgettuple, from
         * the rescan-time copies. */
        for (i = 0; i < st->count; i++)
            if (st->dirs_copy[i] == st->want_dir)
                tids[n++] = st->tids_copy[i];
        tbm_add_tuples(tbm, tids, n, st->recheck);
        pfree(tids);
        return (int64) n;
    }

    {
        int32 n = 0;

        for (i = 0; i < st->count; i++)
        {
            if (st->rows_mode)
            {
                if (st->want_dir >= 0 && st->rows[i].dir != st->want_dir)
                    continue;
                pdb_tid_encode_row(&tids[n++], &st->rows[i]);
                continue;
            }
            if (st->want_dir >= 0 && st->dirs && st->dirs[i] != st->want_dir)
                continue;           /* the same edge, seen from the far end */
            pdb_tid_encode_idx(&tids[n++], st->base_index + i);
        }
        /*
         * No recheck for the key itself: the run IS the exact set of edges
         * with this key, not a superset needing a filter.  A further key on
         * the column is the executor's recheck, as in amgettuple.  st->pos
         * is left alone: a bitmap scan does not interleave with amgettuple
         * on the same descriptor, and rescan resets it.
         */
        tbm_add_tuples(tbm, tids, n, st->recheck);
        pfree(tids);
        return (int64) n;
    }
}

static void
pdb_idx_endscan(IndexScanDesc scan)
{
    PdbGraphIdxScan *st = (PdbGraphIdxScan *) scan->opaque;

    if (st)
    {
        if (st->dirs_copy)
            pfree(st->dirs_copy);
        if (st->tids_copy)
            pfree(st->tids_copy);
        graph_store_delta_view_close(st->view);
        if (st->rows)
            pfree(st->rows);
        if (st->touched)
            pfree(st->touched);
        pfree(st);
    }
}

/* ---- the routine --------------------------------------------------------- */

PG_FUNCTION_INFO_V1(pdb_graph_idx_handler);
Datum
pdb_graph_idx_handler(PG_FUNCTION_ARGS)
{
    IndexAmRoutine *amroutine = makeNode(IndexAmRoutine);

    /*
     * Capability flags.  These are claims the planner believes without
     * checking, so each is chosen to describe what a CSR-backed index can
     * honestly do rather than what would make it look capable.
     */
    amroutine->amstrategies = 2;        /* 1 equality; 2 containment, the
                                         * label key */
    amroutine->amsupport = 0;
    amroutine->amoptsprocnum = 0;
    amroutine->amcanorder = false;      /* adjacency runs are NOT sorted */
    amroutine->amcanorderbyop = false;
    amroutine->amcanbackward = false;
    amroutine->amcanunique = false;
    amroutine->amcanmulticol = true;    /* (from_node, edge_type) */
    amroutine->amoptionalkey = false;   /* a scan without a key is a seq scan */
    amroutine->amsearcharray = true;     /* = ANY(array): one probe per element */
    amroutine->amsearchnulls = false;
    amroutine->amstorage = false;
    amroutine->amclusterable = false;
    amroutine->ampredlocks = false;
    amroutine->amcanparallel = false;
    amroutine->amcaninclude = false;
    amroutine->amusemaintenanceworkmem = false;
#if PG_VERSION_NUM >= 160000
    amroutine->amsummarizing = false;
#endif
    amroutine->amparallelvacuumoptions = VACUUM_OPTION_NO_PARALLEL;
    amroutine->amkeytype = InvalidOid;

    amroutine->ambuild = pdb_idx_build;
    amroutine->ambuildempty = pdb_idx_buildempty;
    amroutine->aminsert = pdb_idx_insert;
    amroutine->ambulkdelete = pdb_idx_bulkdelete;
    amroutine->amvacuumcleanup = pdb_idx_vacuumcleanup;
    amroutine->amcanreturn = NULL;
    amroutine->amcostestimate = pdb_idx_costestimate;
    amroutine->amoptions = pdb_idx_options;
    amroutine->amproperty = NULL;
    amroutine->ambuildphasename = NULL;
    amroutine->amvalidate = pdb_idx_validate;
    amroutine->amadjustmembers = NULL;
    amroutine->ambeginscan = pdb_idx_beginscan;
    amroutine->amrescan = pdb_idx_rescan;
    amroutine->amgettuple = pdb_idx_gettuple;
#if PG_VERSION_NUM >= 180000
    /* PG18's bitmap-scan table AM interface (read-stream form) is not
     * ported; publishing no amgetbitmap keeps the planner from building
     * bitmap plans on this index.  An IN list still uses the index through
     * its array key; an OR of keys takes another path. */
    amroutine->amgetbitmap = NULL;
#else
    amroutine->amgetbitmap = pdb_idx_getbitmap;
#endif
    amroutine->amendscan = pdb_idx_endscan;
    amroutine->ammarkpos = NULL;
    amroutine->amrestrpos = NULL;
    amroutine->amestimateparallelscan = NULL;
    amroutine->aminitparallelscan = NULL;
    amroutine->amparallelrescan = NULL;

    PG_RETURN_POINTER(amroutine);
}
