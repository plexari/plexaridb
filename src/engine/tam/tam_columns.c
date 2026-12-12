/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * tam_columns.c - the columns a query needs from a store-backed node table
 *
 * A table access method returns whole tuples and the executor projects
 * afterwards: the access method is never told which columns the query
 * needs.  For the node kind that matters, because a row's properties are
 * assembled from the store's typed columns and payload record (the
 * costliest part of a row) while the other columns are reads of
 * fixed-width sections.  A hop that only checks a label, or a fetch that
 * reads one key through a typed column, pays the assembly for nothing.
 *
 * So the plan is asked, once per execution.  ExecutorStart walks the plan
 * tree top-down carrying, for each node, the set of its output positions
 * its parent uses (a join or a sort reads its children through OUTER_VAR /
 * INNER_VAR references whose varattno is a child output position); at a
 * scan of a node-kind relation, the attributes named by the used target
 * entries and by the quals are the needed set.  The walk exists because
 * the planner gives a scan under a join a physical target list (every
 * column, to save a projection), so the scan's own list would say
 * "everything".  A plan node the walk does not know marks its subtree as
 * needing everything, as do the InitPlans and SubPlans (their roots are
 * fully used): the answer is never "skip" without a proof.
 *
 * The answer -- per node relation, whether `properties` is needed -- is a
 * frame pushed at ExecutorStart and popped at ExecutorEnd, keyed by the
 * execution's snapshot, which the executor hands to every scan and index
 * fetch it starts: a scan finds its own execution's frame whatever else
 * is open (a nested executor inside a projection, a second cursor fetched
 * in turn).  A cached plan is walked again at every execution.  A frame
 * left by an execution that ended in error is dropped at the transaction's
 * end and by the next ExecutorEnd that finds it above its own.  A fetch
 * that finds no frame (a C caller's own table_tuple_fetch) gets the whole
 * row.
 */
#include "postgres.h"
#include "access/xact.h"
#include "access/table.h"
#include "executor/executor.h"
#include "nodes/bitmapset.h"
#include "nodes/nodeFuncs.h"
#include "nodes/plannodes.h"
#include "nodes/primnodes.h"
#include "parser/parsetree.h"
#include "catalog/pg_type.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"

#include "access/parallel.h"
#include "plexaridb.h"

/* One execution's answer: the node-kind relations the plan scans and,
 * for each, whether its properties column is read anywhere. */
typedef struct ColFrame
{
    QueryDesc  *qd;
    Snapshot    snap;       /* the execution's es_snapshot: what its scans carry */
    int         n;
    Oid        *relids;
    bool       *want_props;
    /* For a read of a topology graph's source.  A row a scan's own label test
     * drops needs no read, so what such a scan wants is its labels; a scan
     * with no such test wants any.  A statement writing the node table reads
     * no source: its rows are about to be replaced or gone. */
    bool        any_label;
    int         nlabels;
    char      **labels;
    bool        no_source;
    /* The graph every property-reading node scan is proven to reach the
     * output through a membership test of: 0 when the plan has no such
     * scan, -1 when one is unproven (col_scope_of). */
    int32       scope;
    SubTransactionId subid;     /* where it was pushed: an abort there pops it */
} ColFrame;

static List *col_frames = NIL;      /* the stack, top last; TopMemoryContext */
static bool  col_log = false;        /* plexaridb.log_node_columns */
/* plexaridb.parallel_leader_scope: the graph a parallel leader's execution is
 * proven scoped to, for its workers, whose plan is only a Gather's subtree and
 * may not hold the membership join (col_ExecutorRun).  0 when none.  Set from
 * C with PGC_SUSET like parallel_leader_base; it only ever narrows a worker's
 * reads: a scope withholds the values of nodes outside it, and grants none. */
static int   col_leader_scope = 0;
static ExecutorStart_hook_type prev_ExecutorStart = NULL;
static ExecutorRun_hook_type prev_ExecutorRun = NULL;
static ExecutorEnd_hook_type prev_ExecutorEnd = NULL;
static bool xact_callback_registered = false;

/* The walk's accumulator. */
typedef struct ColWalk
{
    PlannedStmt *stmt;
    int         n;
    int         cap;
    Oid        *relids;
    bool       *want_props;
    bool        any_label;
    List       *labels;     /* char *, palloc'd in the walk's context */
    List       *prop_scans; /* Plan *: the node scans that read properties */
    bool        unscoped;   /* a node relation read by a plan node no scope covers */
} ColWalk;

static void col_walk_plan(ColWalk *w, Plan *plan, Bitmapset *used, bool used_all);

/* Records that the plan scans relid and whether that scan reads its
 * properties.  label is the one label every row the scan keeps must carry,
 * or NULL when the scan has no such test. */
static void
col_mark(ColWalk *w, Oid relid, bool props, const char *label)
{
    int i;

    if (props)
    {
        if (label != NULL)
            w->labels = lappend(w->labels, pstrdup(label));
        else
            w->any_label = true;
    }
    for (i = 0; i < w->n; i++)
        if (w->relids[i] == relid)
        {
            w->want_props[i] = w->want_props[i] || props;
            return;
        }
    if (w->n == w->cap)
    {
        w->cap = w->cap ? w->cap * 2 : 4;
        w->relids = w->relids ? repalloc_huge(w->relids, sizeof(Oid) * w->cap)
                              : palloc_extended(sizeof(Oid) * w->cap, MCXT_ALLOC_HUGE);
        w->want_props = w->want_props ? repalloc_huge(w->want_props, sizeof(bool) * w->cap)
                                      : palloc_extended(sizeof(bool) * w->cap, MCXT_ALLOC_HUGE);
    }
    w->relids[w->n] = relid;
    w->want_props[w->n] = props;
    w->n++;
}

/* A label one conjunct of a scan's quals requires, or NULL.  Only a constant:
 * `node_labels @> ARRAY['L']` (any element serves, the row must hold them
 * all) and `node_type = 'L'`.  Under an OR the conjunct is the OR, which is
 * neither, so no row is ever skipped that the qual would keep. */
static const char *
col_conjunct_label(Node *n)
{
    OpExpr *op;
    Var    *v;
    Const  *c;

    if (n == NULL || !IsA(n, OpExpr))
        return NULL;
    op = (OpExpr *) n;
    if (list_length(op->args) != 2 || !IsA(linitial(op->args), Var) ||
        !IsA(lsecond(op->args), Const))
        return NULL;
    v = (Var *) linitial(op->args);
    c = (Const *) lsecond(op->args);
    if (c->constisnull)
        return NULL;
    if (op->opfuncid == F_TEXTEQ && v->varattno == PDB_TAM_NODE_TYPE_ATTNO)
        return TextDatumGetCString(c->constvalue);
    if (op->opfuncid == F_ARRAYCONTAINS && v->varattno == PDB_TAM_NODE_LABELS_ATTNO &&
        c->consttype == TEXTARRAYOID)
    {
        Datum  *elems;
        bool   *nulls;
        int     n_elems;

        deconstruct_array(DatumGetArrayTypeP(c->constvalue), TEXTOID, -1, false,
                          TYPALIGN_INT, &elems, &nulls, &n_elems);
        if (n_elems > 0 && !nulls[0])
            return TextDatumGetCString(elems[0]);
    }
    return NULL;
}

static const char *
col_quals_label(List *quals)
{
    ListCell   *lc;

    foreach(lc, quals)
    {
        const char *label = col_conjunct_label((Node *) lfirst(lc));

        if (label != NULL)
            return label;
    }
    return NULL;
}

/* Whether a range-table entry is the extension's node table on the graph
 * access method, by identity: a table of the node's columns is not. */
static bool
col_rte_is_node(ColWalk *w, Index scanrelid, Oid *relid_out)
{
    RangeTblEntry *rte;

    *relid_out = InvalidOid;
    if (scanrelid == 0 || scanrelid > (Index) list_length(w->stmt->rtable))
        return false;
    rte = rt_fetch(scanrelid, w->stmt->rtable);
    if (rte->rtekind != RTE_RELATION || !OidIsValid(rte->relid))
        return false;
    *relid_out = rte->relid;
    return pdb_store_relid_kind(rte->relid) == PDB_TAM_KIND_NODE;
}

/* The Var references an expression makes: the child output positions it
 * reads (outer, inner), the scan attributes it reads (scan), and whether
 * it reads through an index column or a whole row (all). */
typedef struct VarRefs
{
    Bitmapset  *outer;
    Bitmapset  *inner;
    Bitmapset  *scan;
    bool        all;
} VarRefs;

static bool
col_var_walker(Node *node, VarRefs *refs)
{
    if (node == NULL)
        return false;
    if (IsA(node, Var))
    {
        Var *v = (Var *) node;

        if (v->varattno == 0)
            refs->all = true;
        else if (v->varattno < 0)
            ;                       /* a system column: never the properties */
        else if (v->varno == OUTER_VAR)
            refs->outer = bms_add_member(refs->outer, v->varattno);
        else if (v->varno == INNER_VAR)
            refs->inner = bms_add_member(refs->inner, v->varattno);
        else if (v->varno == INDEX_VAR || v->varno == ROWID_VAR)
            refs->all = true;
        else
            refs->scan = bms_add_member(refs->scan, v->varattno);
        return false;
    }
    return expression_tree_walker(node, col_var_walker, refs);
}

static void
col_refs_add(VarRefs *refs, Node *expr)
{
    (void) col_var_walker(expr, refs);
}

/* Child positions named by an attribute-number array (a sort key, a
 * grouping column): each is an output position of the outer child. */
static void
col_refs_add_colidx(VarRefs *refs, int n, const AttrNumber *idx)
{
    int i;

    for (i = 0; i < n; i++)
        refs->outer = bms_add_member(refs->outer, idx[i]);
}

/* The target entries the parent uses, plus the quals, as Var references. */
static void
col_refs_of_node(Plan *plan, Bitmapset *used, bool used_all, VarRefs *refs)
{
    ListCell   *lc;

    foreach(lc, plan->targetlist)
    {
        TargetEntry *te = (TargetEntry *) lfirst(lc);

        if (used_all || bms_is_member(te->resno, used))
            col_refs_add(refs, (Node *) te->expr);
    }
    col_refs_add(refs, (Node *) plan->qual);
}

static void
col_walk_children(ColWalk *w, Plan *plan, const VarRefs *refs, bool all)
{
    if (plan->lefttree)
        col_walk_plan(w, plan->lefttree, refs->outer, all);
    if (plan->righttree)
        col_walk_plan(w, plan->righttree, refs->inner, all);
}

/* Everything below this node is read whole. */
static void
col_walk_all(ColWalk *w, Plan *plan)
{
    col_walk_plan(w, plan, NULL, true);
}

static void
col_walk_plan(ColWalk *w, Plan *plan, Bitmapset *used, bool used_all)
{
    VarRefs     refs = {NULL, NULL, NULL, false};
    ListCell   *lc;

    if (plan == NULL)
        return;
    col_refs_of_node(plan, used, used_all, &refs);

    switch (nodeTag(plan))
    {
        /* ---- scans of a relation: the answer for the node kind ---- */
        case T_SeqScan:
        case T_SampleScan:
        case T_IndexScan:
        case T_TidScan:
        case T_TidRangeScan:
        case T_BitmapHeapScan:
            {
                Oid     relid;
                bool    node = col_rte_is_node(w, ((Scan *) plan)->scanrelid, &relid);

                if (IsA(plan, IndexScan))
                {
                    IndexScan *is = (IndexScan *) plan;

                    col_refs_add(&refs, (Node *) is->indexqualorig);
                    col_refs_add(&refs, (Node *) is->indexorderbyorig);
                    /* indexqual / indexorderby name INDEX_VARs: the key's
                     * columns, which the scan reads through the index */
                }
                else if (IsA(plan, BitmapHeapScan))
                    col_refs_add(&refs, (Node *) ((BitmapHeapScan *) plan)->bitmapqualorig);
                else if (IsA(plan, TidScan))
                    col_refs_add(&refs, (Node *) ((TidScan *) plan)->tidquals);
                else if (IsA(plan, TidRangeScan))
                    col_refs_add(&refs, (Node *) ((TidRangeScan *) plan)->tidrangequals);
                else if (IsA(plan, SampleScan))
                    refs.all = true;
                if (node)
                {
                    const char *label = col_quals_label(plan->qual);

                    if (label == NULL && IsA(plan, IndexScan))
                        label = col_quals_label(((IndexScan *) plan)->indexqualorig);
                    if (label == NULL && IsA(plan, BitmapHeapScan))
                        label = col_quals_label(((BitmapHeapScan *) plan)->bitmapqualorig);
                    /* What the scan reads is its list's entries the parent
                     * uses and its quals, counted above: a parent that uses
                     * every entry (the plan's root, a SubPlan, a node the
                     * walk does not know) has had every entry counted, so
                     * that alone is no read of the properties.  A row
                     * leaves a scan only through its list, a physical list
                     * naming the properties itself. */
                    if (refs.all || bms_is_member(PDB_TAM_NODE_PROPS_ATTNO, refs.scan))
                    {
                        col_mark(w, relid, true, label);
                        w->prop_scans = lappend(w->prop_scans, plan);
                    }
                    else
                        col_mark(w, relid, false, label);
                }
                /* a bitmap heap scan's children are index scans of the same
                 * relation reading through the index: nothing more to mark */
                break;
            }
        case T_IndexOnlyScan:
            {
                Oid     relid;

                /* reads through the index's columns; the node kind's index
                 * returns no properties, but claim nothing */
                if (col_rte_is_node(w, ((Scan *) plan)->scanrelid, &relid))
                {
                    col_mark(w, relid, true, NULL);
                    w->prop_scans = lappend(w->prop_scans, plan);
                }
                break;
            }

        /* ---- a subquery: its outputs are the positions this scan uses ---- */
        case T_SubqueryScan:
            col_walk_plan(w, ((SubqueryScan *) plan)->subplan, refs.scan, refs.all || used_all);
            break;

        /* ---- unary nodes that read their child by position ---- */
        case T_Result:
            col_refs_add(&refs, ((Result *) plan)->resconstantqual);
            col_walk_children(w, plan, &refs, refs.all);
            break;
        case T_ProjectSet:
        case T_Material:
        case T_Hash:
        case T_Gather:
            col_walk_children(w, plan, &refs, refs.all);
            break;
        case T_LockRows:
            /* the row marks read junk columns of its own target list */
            col_walk_children(w, plan, &refs, true);
            break;
        case T_Sort:
            col_refs_add_colidx(&refs, ((Sort *) plan)->numCols, ((Sort *) plan)->sortColIdx);
            col_walk_children(w, plan, &refs, refs.all);
            break;
        case T_IncrementalSort:
            col_refs_add_colidx(&refs, ((IncrementalSort *) plan)->sort.numCols,
                                ((IncrementalSort *) plan)->sort.sortColIdx);
            col_walk_children(w, plan, &refs, refs.all);
            break;
        case T_GatherMerge:
            col_refs_add_colidx(&refs, ((GatherMerge *) plan)->numCols,
                                ((GatherMerge *) plan)->sortColIdx);
            col_walk_children(w, plan, &refs, refs.all);
            break;
        case T_Agg:
            col_refs_add_colidx(&refs, ((Agg *) plan)->numCols, ((Agg *) plan)->grpColIdx);
            col_walk_children(w, plan, &refs, refs.all);
            break;
        case T_Group:
            col_refs_add_colidx(&refs, ((Group *) plan)->numCols, ((Group *) plan)->grpColIdx);
            col_walk_children(w, plan, &refs, refs.all);
            break;
        case T_Unique:
            col_refs_add_colidx(&refs, ((Unique *) plan)->numCols, ((Unique *) plan)->uniqColIdx);
            col_walk_children(w, plan, &refs, refs.all);
            break;
        case T_WindowAgg:
            col_refs_add_colidx(&refs, ((WindowAgg *) plan)->partNumCols,
                                ((WindowAgg *) plan)->partColIdx);
            col_refs_add_colidx(&refs, ((WindowAgg *) plan)->ordNumCols,
                                ((WindowAgg *) plan)->ordColIdx);
            col_refs_add(&refs, (Node *) ((WindowAgg *) plan)->startOffset);
            col_refs_add(&refs, (Node *) ((WindowAgg *) plan)->endOffset);
            col_refs_add(&refs, (Node *) ((WindowAgg *) plan)->runCondition);
            col_walk_children(w, plan, &refs, refs.all);
            break;
        case T_Limit:
            col_refs_add(&refs, ((Limit *) plan)->limitOffset);
            col_refs_add(&refs, ((Limit *) plan)->limitCount);
            col_refs_add_colidx(&refs, ((Limit *) plan)->uniqNumCols,
                                ((Limit *) plan)->uniqColIdx);
            col_walk_children(w, plan, &refs, refs.all);
            break;
        case T_Memoize:
            col_refs_add(&refs, (Node *) ((Memoize *) plan)->param_exprs);
            col_walk_children(w, plan, &refs, refs.all);
            break;
        case T_SetOp:
#if PG_VERSION_NUM >= 180000
            col_refs_add_colidx(&refs, ((SetOp *) plan)->numCols, ((SetOp *) plan)->cmpColIdx);
#else
            col_refs_add_colidx(&refs, ((SetOp *) plan)->numCols, ((SetOp *) plan)->dupColIdx);
#endif
            col_walk_children(w, plan, &refs, refs.all);
            break;

        /* ---- joins: the quals name both children ---- */
        case T_NestLoop:
            col_refs_add(&refs, (Node *) ((Join *) plan)->joinqual);
            foreach(lc, ((NestLoop *) plan)->nestParams)
                col_refs_add(&refs, (Node *) ((NestLoopParam *) lfirst(lc))->paramval);
            col_walk_children(w, plan, &refs, refs.all);
            break;
        case T_HashJoin:
            col_refs_add(&refs, (Node *) ((Join *) plan)->joinqual);
            col_refs_add(&refs, (Node *) ((HashJoin *) plan)->hashclauses);
            col_walk_children(w, plan, &refs, refs.all);
            break;
        case T_MergeJoin:
            col_refs_add(&refs, (Node *) ((Join *) plan)->joinqual);
            col_refs_add(&refs, (Node *) ((MergeJoin *) plan)->mergeclauses);
            col_walk_children(w, plan, &refs, refs.all);
            break;

        /* ---- n-ary nodes: every child produces the same positions ---- */
        case T_Append:
            foreach(lc, ((Append *) plan)->appendplans)
                col_walk_plan(w, (Plan *) lfirst(lc), refs.outer, refs.all);
            break;
        case T_MergeAppend:
            col_refs_add_colidx(&refs, ((MergeAppend *) plan)->numCols,
                                ((MergeAppend *) plan)->sortColIdx);
            foreach(lc, ((MergeAppend *) plan)->mergeplans)
                col_walk_plan(w, (Plan *) lfirst(lc), refs.outer, refs.all);
            break;

        /* ---- scans that read no relation of ours directly ---- */
        case T_FunctionScan:
        case T_ValuesScan:
        case T_CteScan:
        case T_WorkTableScan:
        case T_NamedTuplestoreScan:
        case T_TableFuncScan:
            /* a CTE's plan is an InitPlan, walked whole below */
            col_walk_children(w, plan, &refs, true);
            break;

        /* ---- anything else reads everything beneath it ---- */
        default:
            col_walk_children(w, plan, &refs, true);
            if (IsA(plan, Append))
                foreach(lc, ((Append *) plan)->appendplans)
                    col_walk_all(w, (Plan *) lfirst(lc));
            if (IsA(plan, ModifyTable))
            {
                Oid relid;

                if (col_rte_is_node(w, ((ModifyTable *) plan)->nominalRelation, &relid))
                {
                    col_mark(w, relid, true, NULL);
                    w->unscoped = true;
                }
            }
            if (IsA(plan, ForeignScan) || IsA(plan, CustomScan))
            {
                Oid relid;

                if (col_rte_is_node(w, ((Scan *) plan)->scanrelid, &relid))
                {
                    col_mark(w, relid, true, NULL);
                    w->unscoped = true;
                }
            }
            if (IsA(plan, BitmapAnd))
                foreach(lc, ((BitmapAnd *) plan)->bitmapplans)
                    col_walk_all(w, (Plan *) lfirst(lc));
            if (IsA(plan, BitmapOr))
                foreach(lc, ((BitmapOr *) plan)->bitmapplans)
                    col_walk_all(w, (Plan *) lfirst(lc));
            break;
    }
    bms_free(refs.outer);
    bms_free(refs.inner);
    bms_free(refs.scan);
}

/*
 * The graph a node scan's rows are scoped to.  Graph membership is rendered
 * by pdb_scope_clause as the row's own bit (the default graph) or as a test
 * against the junction pdb_node_graphs (a named graph), and the planner makes
 * the junction test a join above the scan, so the access method assembles a
 * row before the test that drops it.  A topology node's values are a read of
 * its source table, which for another graph's node is a read the statement
 * discards and may not be allowed to make.  So the plan is asked here too:
 * for each node scan that reads properties, is there a proof that every row
 * it emits reaches the output only through a membership test for one graph?
 *
 *   - default graph: a conjunct of the scan's own quals that is its bare
 *     in_default column;
 *   - named graph G: the scan's nearest join, reached only through Hash,
 *     Material, Memoize, Sort, IncrementalSort, Gather or GatherMerge, is
 *     an inner or semi join
 *     (either side) whose other child is, through the same nodes, a scan of
 *     the junction with a constant `graph_id = G`, and the two are linked by
 *     `junction.node_id = node_id` as a join clause or as a nested loop's
 *     parameter one of them reads.
 *
 * A Gather passes its child's rows unchanged, so the leader's proof holds
 * across it.  A worker runs only the plan beneath the Gather, where the
 * membership join may be absent, so it takes the leader's proven graph from
 * plexaridb.parallel_leader_scope (col_ExecutorStart).  Anything
 * unrecognised is no proof, and the access method then reads values without
 * a scope.  The answer only ever withholds values (graph_tam.c); it never
 * removes a row.
 */
typedef struct ScopeCtx
{
    PlannedStmt *stmt;
    List       *kids;       /* Plan *, parallel to parents */
    List       *parents;
    Oid         junction;
    AttrNumber  j_node;
    AttrNumber  j_graph;
} ScopeCtx;

static void
col_scope_parents(ScopeCtx *c, Plan *plan, Plan *parent)
{
    ListCell   *lc;

    if (plan == NULL)
        return;
    c->kids = lappend(c->kids, plan);
    c->parents = lappend(c->parents, parent);
    col_scope_parents(c, plan->lefttree, plan);
    col_scope_parents(c, plan->righttree, plan);
    if (IsA(plan, Append))
        foreach(lc, ((Append *) plan)->appendplans)
            col_scope_parents(c, (Plan *) lfirst(lc), plan);
    else if (IsA(plan, MergeAppend))
        foreach(lc, ((MergeAppend *) plan)->mergeplans)
            col_scope_parents(c, (Plan *) lfirst(lc), plan);
    else if (IsA(plan, SubqueryScan))
        col_scope_parents(c, ((SubqueryScan *) plan)->subplan, plan);
}

static Plan *
col_scope_parent(ScopeCtx *c, Plan *plan)
{
    ListCell   *a, *b;

    forboth(a, c->kids, b, c->parents)
        if (lfirst(a) == plan)
            return (Plan *) lfirst(b);
    return NULL;
}

static bool
col_scope_passes(Plan *plan)
{
    switch (nodeTag(plan))
    {
        case T_Hash:
        case T_Material:
        case T_Memoize:
        case T_Sort:
        case T_IncrementalSort:
        /* A row a Gather returns is a row of its child, unchanged: the
         * workers run the child and the leader passes their rows on. */
        case T_Gather:
        case T_GatherMerge:
            return true;
        default:
            return false;
    }
}

static bool
col_scope_is_scan(Plan *plan)
{
    return IsA(plan, SeqScan) || IsA(plan, IndexScan) || IsA(plan, IndexOnlyScan) ||
        IsA(plan, BitmapHeapScan);
}

static Oid
col_scope_relid(ScopeCtx *c, Plan *scan)
{
    Index   r = ((Scan *) scan)->scanrelid;
    RangeTblEntry *rte;

    if (r == 0 || r > (Index) list_length(c->stmt->rtable))
        return InvalidOid;
    rte = rt_fetch(r, c->stmt->rtable);
    return rte->rtekind == RTE_RELATION ? rte->relid : InvalidOid;
}

/* The relation attribute a Var in a scan's own expressions names, or 0. */
static AttrNumber
col_scope_attno(Plan *scan, Node *n)
{
    Var    *v;
    int     r = (int) ((Scan *) scan)->scanrelid;

    if (n == NULL || !IsA(n, Var))
        return 0;
    v = (Var *) n;
    if (v->varlevelsup != 0)
        return 0;
    if (v->varno == INDEX_VAR && IsA(scan, IndexOnlyScan))
    {
        List   *itl = ((IndexOnlyScan *) scan)->indextlist;
        TargetEntry *te;

        if (v->varattno < 1 || v->varattno > list_length(itl))
            return 0;
        te = (TargetEntry *) list_nth(itl, v->varattno - 1);
        if (te->expr == NULL || !IsA(te->expr, Var) || ((Var *) te->expr)->varno != r)
            return 0;
        return ((Var *) te->expr)->varattno;
    }
    return (int) v->varno == r ? v->varattno : 0;
}

/* A scan's quals in the form its Vars name its relation (or, for an
 * index-only scan, its index). */
static List *
col_scope_quals(Plan *scan)
{
    List   *q = list_copy(scan->qual);

    if (IsA(scan, IndexScan))
        q = list_concat(q, ((IndexScan *) scan)->indexqualorig);
    else if (IsA(scan, IndexOnlyScan))
        q = list_concat(q, ((IndexOnlyScan *) scan)->indexqual);
    else if (IsA(scan, BitmapHeapScan))
        q = list_concat(q, ((BitmapHeapScan *) scan)->bitmapqualorig);
    return q;
}

/* Follow a child output position down through the passing nodes to the
 * scan that produces it: the scan, and its attribute in *attno; NULL when
 * it is not a plain column of one scan. */
static Plan *
col_scope_resolve(Plan *plan, AttrNumber pos, AttrNumber *attno)
{
    while (plan != NULL)
    {
        TargetEntry *te;
        Var        *v;

        if (pos < 1 || pos > list_length(plan->targetlist))
            return NULL;
        te = (TargetEntry *) list_nth(plan->targetlist, pos - 1);
        if (te->expr == NULL || !IsA(te->expr, Var))
            return NULL;
        v = (Var *) te->expr;
        if (col_scope_is_scan(plan))
        {
            *attno = col_scope_attno(plan, (Node *) v);
            return *attno > 0 ? plan : NULL;
        }
        if (!col_scope_passes(plan) || v->varno != OUTER_VAR)
            return NULL;
        pos = v->varattno;
        plan = plan->lefttree;
    }
    return NULL;
}

/* The two arguments of an equality by the given function, or false. */
static bool
col_scope_eq(Node *n, Oid fn, Node **a, Node **b)
{
    OpExpr *op;

    if (n == NULL || !IsA(n, OpExpr))
        return false;
    op = (OpExpr *) n;
    if (op->opfuncid != fn || list_length(op->args) != 2)
        return false;
    *a = (Node *) linitial(op->args);
    *b = (Node *) lsecond(op->args);
    return true;
}

/* The graph a junction scan's quals pin with a constant, or 0 (none, or
 * two different ones). */
static int32
col_scope_junction_graph(ScopeCtx *c, Plan *js)
{
    List       *q = col_scope_quals(js);
    ListCell   *lc;
    int32       g = 0;

    foreach(lc, q)
    {
        Node   *a, *b;
        Const  *k;

        if (!col_scope_eq((Node *) lfirst(lc), F_INT4EQ, &a, &b))
            continue;
        if (IsA(a, Const))
        {
            Node *t = a;

            a = b;
            b = t;
        }
        if (!IsA(b, Const) || col_scope_attno(js, a) != c->j_graph)
            continue;
        k = (Const *) b;
        if (k->constisnull || k->consttype != INT4OID)
            continue;
        if (g != 0 && g != DatumGetInt32(k->constvalue))
            return 0;
        g = DatumGetInt32(k->constvalue);
    }
    list_free(q);
    return g;
}

/* Is (x, xa) / (y, ya) the pair (scan, node_id) / (junction, node_id)? */
static bool
col_scope_pair(ScopeCtx *c, Plan *s, Plan *js, Plan *x, AttrNumber xa, Plan *y, AttrNumber ya)
{
    return (x == s && xa == PDB_TAM_NODE_ID_ATTNO && y == js && ya == c->j_node) ||
        (y == s && ya == PDB_TAM_NODE_ID_ATTNO && x == js && xa == c->j_node);
}

/* Does the join link the node scan s and the junction scan js by node_id? */
static bool
col_scope_linked(ScopeCtx *c, Join *j, Plan *s, Plan *js)
{
    Plan       *plan = (Plan *) j;
    List       *clauses = list_copy(j->joinqual);
    ListCell   *lc;
    bool        found = false;

    if (IsA(j, HashJoin))
        clauses = list_concat(clauses, ((HashJoin *) j)->hashclauses);
    else if (IsA(j, MergeJoin))
        clauses = list_concat(clauses, ((MergeJoin *) j)->mergeclauses);
    if (j->jointype == JOIN_INNER)
        clauses = list_concat(clauses, plan->qual);

    /* A clause comparing an outer column with an inner one. */
    foreach(lc, clauses)
    {
        Node       *a, *b;
        Var        *va, *vb;
        Plan       *x, *y;
        AttrNumber  xa = 0, ya = 0;

        if (!col_scope_eq((Node *) lfirst(lc), F_INT8EQ, &a, &b) ||
            !IsA(a, Var) || !IsA(b, Var))
            continue;
        va = (Var *) a;
        vb = (Var *) b;
        if (va->varno == INNER_VAR && vb->varno == OUTER_VAR)
        {
            Var *t = va;

            va = vb;
            vb = t;
        }
        if (va->varno != OUTER_VAR || vb->varno != INNER_VAR)
            continue;
        x = col_scope_resolve(plan->lefttree, va->varattno, &xa);
        y = col_scope_resolve(plan->righttree, vb->varattno, &ya);
        if (x && y && col_scope_pair(c, s, js, x, xa, y, ya))
        {
            found = true;
            break;
        }
    }
    list_free(clauses);
    if (found || !IsA(j, NestLoop))
        return found;

    /* A nested loop's parameter: the inner scan compares a column with a
     * parameter the loop sets from an outer column. */
    {
        Plan   *inner = plan->righttree;
        List   *q;

        while (inner != NULL && col_scope_passes(inner))
            inner = inner->lefttree;
        if (inner == NULL || !col_scope_is_scan(inner))
            return false;
        q = col_scope_quals(inner);
        foreach(lc, q)
        {
            Node       *a, *b;
            Param      *p;
            AttrNumber  xa, ya = 0;
            ListCell   *np;

            if (!col_scope_eq((Node *) lfirst(lc), F_INT8EQ, &a, &b))
                continue;
            if (IsA(a, Param))
            {
                Node *t = a;

                a = b;
                b = t;
            }
            if (!IsA(b, Param) || ((Param *) b)->paramkind != PARAM_EXEC)
                continue;
            p = (Param *) b;
            xa = col_scope_attno(inner, a);
            if (xa == 0)
                continue;
            foreach(np, ((NestLoop *) j)->nestParams)
            {
                NestLoopParam *nlp = (NestLoopParam *) lfirst(np);
                Plan       *y;

                if (nlp->paramno != p->paramid || nlp->paramval == NULL ||
                    nlp->paramval->varno != OUTER_VAR)
                    continue;
                y = col_scope_resolve(plan->lefttree, nlp->paramval->varattno, &ya);
                if (y && col_scope_pair(c, s, js, inner, xa, y, ya))
                    found = true;
            }
            if (found)
                break;
        }
        list_free(q);
    }
    return found;
}

/* The graph one property-reading node scan is proven scoped to, or -1. */
static int32
col_scope_of_scan(ScopeCtx *c, Plan *s)
{
    List       *q = col_scope_quals(s);
    ListCell   *lc;
    Plan       *child = s;
    Plan       *p;
    Plan       *other;
    Plan       *js;
    Join       *j;
    int32       g;
    bool        bit = false;

    foreach(lc, q)
        if (col_scope_attno(s, (Node *) lfirst(lc)) == PDB_TAM_NODE_INDEFAULT_ATTNO)
            bit = true;
    list_free(q);
    if (bit)
        return 1;

    p = col_scope_parent(c, s);
    while (p != NULL && col_scope_passes(p))
    {
        child = p;
        p = col_scope_parent(c, p);
    }
    if (p == NULL || !(IsA(p, NestLoop) || IsA(p, HashJoin) || IsA(p, MergeJoin)))
        return -1;
    j = (Join *) p;
    if (j->jointype != JOIN_INNER && j->jointype != JOIN_SEMI
#if PG_VERSION_NUM >= 180000
        && j->jointype != JOIN_RIGHT_SEMI
#endif
        )
        return -1;
    other = (child == p->lefttree) ? p->righttree : p->lefttree;
    js = other;
    while (js != NULL && col_scope_passes(js))
        js = js->lefttree;
    if (js == NULL || !col_scope_is_scan(js) || col_scope_relid(c, js) != c->junction)
        return -1;
    g = col_scope_junction_graph(c, js);
    if (g <= 1 || !col_scope_linked(c, j, s, js))
        return -1;
    return g;
}

/* The frame's scope: 0 with no property-reading node scan, the one graph
 * every such scan is proven scoped to, else -1. */
static int32
col_scope_of(ColWalk *w)
{
    ScopeCtx    c;
    ListCell   *lc;
    int32       scope = 0;
    Oid         nsp;

    if (w->unscoped)
        return -1;
    if (w->prop_scans == NIL)
        return 0;
    memset(&c, 0, sizeof(c));
    c.stmt = w->stmt;
    nsp = pdb_extension_namespace();
    c.junction = OidIsValid(nsp) ? get_relname_relid("pdb_node_graphs", nsp) : InvalidOid;
    if (!OidIsValid(c.junction))
        return -1;
    c.j_node = get_attnum(c.junction, "node_id");
    c.j_graph = get_attnum(c.junction, "graph_id");
    if (c.j_node == InvalidAttrNumber || c.j_graph == InvalidAttrNumber)
        return -1;
    col_scope_parents(&c, w->stmt->planTree, NULL);
    foreach(lc, w->stmt->subplans)
        col_scope_parents(&c, (Plan *) lfirst(lc), NULL);
    foreach(lc, w->prop_scans)
    {
        int32   g = col_scope_of_scan(&c, (Plan *) lfirst(lc));

        if (g < 0 || (scope > 0 && g != scope))
        {
            scope = -1;
            break;
        }
        scope = g;
    }
    list_free(c.kids);
    list_free(c.parents);
    return scope;
}

static int
col_frame_cmp_name(const void *a, const void *b)
{
    return strcmp(*(char *const *) a, *(char *const *) b);
}

static void
col_frame_log(const ColFrame *f)
{
    char  **lines;
    int     i;

    if (f->n == 0)
        return;
    lines = palloc_extended(sizeof(char *) * f->n, MCXT_ALLOC_HUGE);
    for (i = 0; i < f->n; i++)
    {
        char *nm = get_rel_name(f->relids[i]);

        lines[i] = psprintf("pdb_tam_columns[%s]: properties %s",
                            nm ? nm : "?", f->want_props[i] ? "read" : "skipped");
    }
    qsort(lines, f->n, sizeof(char *), col_frame_cmp_name);
    for (i = 0; i < f->n; i++)
        elog(LOG, "%s", lines[i]);
}

static void
col_frame_free(ColFrame *f)
{
    int     i;

    if (f->relids)
        pfree(f->relids);
    if (f->want_props)
        pfree(f->want_props);
    for (i = 0; i < f->nlabels; i++)
        pfree(f->labels[i]);
    if (f->labels)
        pfree(f->labels);
    pfree(f);
}

static void
col_frames_clear(void)
{
    ListCell *lc;

    foreach(lc, col_frames)
    {
        col_frame_free((ColFrame *) lfirst(lc));
    }
    list_free(col_frames);
    col_frames = NIL;
}

static void
col_xact_callback(XactEvent event, void *arg)
{
    (void) arg;
    if (event == XACT_EVENT_ABORT || event == XACT_EVENT_COMMIT ||
        event == XACT_EVENT_PARALLEL_ABORT || event == XACT_EVENT_PARALLEL_COMMIT ||
        event == XACT_EVENT_PREPARE)
        col_frames_clear();
}

/* A subtransaction's abort ends the executions it started without their
 * ExecutorEnd: pop their frames, so a later execution sharing the snapshot
 * (REPEATABLE READ hands every statement one) never reads their answer. */
static void
col_subxact_callback(SubXactEvent event, SubTransactionId mySubid,
                     SubTransactionId parentSubid, void *arg)
{
    ListCell   *lc;
    List       *keep = NIL;
    MemoryContext old;

    (void) parentSubid;
    (void) arg;
    if (event != SUBXACT_EVENT_ABORT_SUB || col_frames == NIL)
        return;
    old = MemoryContextSwitchTo(TopMemoryContext);
    foreach(lc, col_frames)
    {
        ColFrame *f = (ColFrame *) lfirst(lc);

        if (f->subid >= mySubid)
            col_frame_free(f);
        else
            keep = lappend(keep, f);
    }
    list_free(col_frames);
    col_frames = keep;
    MemoryContextSwitchTo(old);
}

/* As a plan runs, before a Gather launches its workers, the leader names
 * its base and its proven graph in settings the workers inherit, and puts
 * the previous values back once the run ends (graph_tam.c holds the base's
 * setting).  On an error, the end of the subtransaction or transaction
 * restores the settings. */
#if PG_VERSION_NUM >= 180000
#define COL_RUN_PARAMS QueryDesc *queryDesc, ScanDirection direction, uint64 count
#define COL_RUN_ARGS   queryDesc, direction, count
#else
#define COL_RUN_PARAMS QueryDesc *queryDesc, ScanDirection direction, uint64 count, bool execute_once
#define COL_RUN_ARGS   queryDesc, direction, count, execute_once
#endif
/* Sets the leader's proven graph for its workers as the run starts.
 * Returns the previous value, or -1 when this run sets none. */
static int
col_note_leader_scope(QueryDesc *qd)
{
    PlannedStmt *ps = qd ? qd->plannedstmt : NULL;
    ListCell   *lc;
    int         scope = 0;
    int         before = col_leader_scope;
    char        buf[16];

    if (ps == NULL || !ps->parallelModeNeeded || IsParallelWorker() || IsInParallelMode())
        return -1;
    foreach(lc, col_frames)
    {
        ColFrame *f = (ColFrame *) lfirst(lc);

        if (f->qd == qd)
            scope = (f->scope > 0 && !f->no_source) ? f->scope : 0;
    }
    if (scope != before)
    {
        snprintf(buf, sizeof(buf), "%d", scope);
        (void) set_config_option("plexaridb.parallel_leader_scope", buf,
                                 PGC_SUSET, PGC_S_SESSION, GUC_ACTION_LOCAL,
                                 true, 0, false);
    }
    return before;
}

static void
col_restore_leader_scope(int before)
{
    char        buf[16];

    if (before < 0 || before == col_leader_scope)
        return;
    snprintf(buf, sizeof(buf), "%d", before);
    (void) set_config_option("plexaridb.parallel_leader_scope", buf,
                             PGC_SUSET, PGC_S_SESSION, GUC_ACTION_LOCAL,
                             true, 0, false);
}

static void
col_ExecutorRun(COL_RUN_PARAMS)
{
    char       *before = pdb_tam_note_parallel_leader(queryDesc,
                                                      queryDesc->estate ? queryDesc->estate->es_top_eflags : 0);
    int         scope_before = col_note_leader_scope(queryDesc);

    if (prev_ExecutorRun)
        prev_ExecutorRun(COL_RUN_ARGS);
    else
        standard_ExecutorRun(COL_RUN_ARGS);
    col_restore_leader_scope(scope_before);
    pdb_tam_restore_parallel_leader(before);
}

static void
col_ExecutorStart(QueryDesc *queryDesc, int eflags)
{
    ColWalk     w = {NULL, 0, 0, NULL, NULL, false, NIL, NIL, false};
    ColFrame   *f;
    MemoryContext old;
    ListCell   *lc;
    int32       scope;

    if (prev_ExecutorStart)
        prev_ExecutorStart(queryDesc, eflags);
    else
        standard_ExecutorStart(queryDesc, eflags);

    /* Before the plan runs: a parallel plan that reads the store pins its
     * base now; the name its workers inherit is set as it runs
     * (col_ExecutorRun). */
    pdb_tam_pin_parallel_leader(queryDesc, eflags);

    if (queryDesc->plannedstmt == NULL || queryDesc->plannedstmt->planTree == NULL)
        return;
    w.stmt = queryDesc->plannedstmt;
    col_walk_plan(&w, w.stmt->planTree, NULL, true);
    foreach(lc, w.stmt->subplans)
        col_walk_all(&w, (Plan *) lfirst(lc));
    scope = col_scope_of(&w);
    /* A worker's own execution: its plan is a Gather's subtree, and the
     * membership join may sit above it, in the leader, which proved the
     * graph over the whole plan. */
    if (IsParallelWorker() && col_frames == NIL && col_leader_scope > 0)
        scope = (scope == 0) ? 0 :
            (scope < 0 || scope == col_leader_scope) ? col_leader_scope : -1;

    old = MemoryContextSwitchTo(TopMemoryContext);
    f = palloc0(sizeof(ColFrame));
    f->qd = queryDesc;
    f->snap = queryDesc->estate ? queryDesc->estate->es_snapshot : NULL;
    f->scope = scope;
    f->subid = GetCurrentSubTransactionId();
    f->n = w.n;
    if (w.n > 0)
    {
        f->relids = palloc_extended(sizeof(Oid) * w.n, MCXT_ALLOC_HUGE);
        f->want_props = palloc_extended(sizeof(bool) * w.n, MCXT_ALLOC_HUGE);
        memcpy(f->relids, w.relids, sizeof(Oid) * w.n);
        memcpy(f->want_props, w.want_props, sizeof(bool) * w.n);
    }
    f->any_label = w.any_label;
    if (w.labels != NIL)
    {
        f->labels = palloc_extended(sizeof(char *) * list_length(w.labels), MCXT_ALLOC_HUGE);
        foreach(lc, w.labels)
            f->labels[f->nlabels++] = pstrdup((char *) lfirst(lc));
    }
    foreach(lc, w.stmt->resultRelations)
    {
        Oid     relid;

        if (col_rte_is_node(&w, (Index) lfirst_int(lc), &relid))
            f->no_source = true;
    }
    col_frames = lappend(col_frames, f);
    MemoryContextSwitchTo(old);
    if (w.relids)
        pfree(w.relids);
    if (w.want_props)
        pfree(w.want_props);
    list_free(w.prop_scans);
    if (col_log)
        col_frame_log(f);
}

static void
col_ExecutorEnd(QueryDesc *queryDesc)
{
    /* Remove this execution's frame, wherever it lies: two cursors may
     * close in either order, and the frame of one still open stays.  The
     * frames of executions that ended in error go with their
     * (sub)transaction's abort (col_subxact_callback, col_xact_callback). */
    int     i;

    for (i = list_length(col_frames) - 1; i >= 0; i--)
    {
        ColFrame *f = (ColFrame *) list_nth(col_frames, i);

        if (f->qd == queryDesc)
        {
            col_frames = list_delete_nth_cell(col_frames, i);
            col_frame_free(f);
            break;
        }
    }
    if (prev_ExecutorEnd)
        prev_ExecutorEnd(queryDesc);
    else
        standard_ExecutorEnd(queryDesc);
}

/* Whether the execution a scan belongs to reads the properties of this
 * relation's rows.  The scan is matched to its execution by the snapshot
 * it carries (the executor's es_snapshot, handed to every scan and index
 * fetch it starts), not by the stack's top: two open cursors fetch
 * alternately, and each must read its own answer.  When several
 * executions share the snapshot (REPEATABLE READ hands one object to
 * every statement) the answer is the OR of theirs; with no match -- a
 * fetch outside any executor -- the row is whole. */
static bool
col_frames_answer(Oid relid, Snapshot snapshot, bool *matched_out)
{
    ListCell   *lc;
    bool        matched = false;
    bool        want = false;

    foreach(lc, col_frames)
    {
        ColFrame *f = (ColFrame *) lfirst(lc);
        int       i;

        if (f->snap != snapshot)
            continue;
        for (i = 0; i < f->n; i++)
            if (f->relids[i] == relid)
            {
                matched = true;
                want = want || f->want_props[i];
            }
    }
    *matched_out = matched;
    return want;
}

bool
pdb_tam_columns_want_props(Oid relid, Snapshot snapshot)
{
    bool    matched;
    bool    want;

    if (col_frames == NIL || snapshot == NULL)
        return true;
    want = col_frames_answer(relid, snapshot, &matched);
    return matched ? want : true;
}

/* A frame's execution owns a scan of this snapshot.  A parallel scan, in the
 * leader and in each worker, runs under a copy restored from shared memory,
 * which no frame's pointer matches: there the scan belongs to the execution
 * on top of the stack. */
static bool
col_frame_is_for(ColFrame *f, Snapshot snapshot)
{
    ListCell   *lc;

    if (f->snap == snapshot)
        return true;
    if (!IsInParallelMode() || f != (ColFrame *) llast(col_frames))
        return false;
    foreach(lc, col_frames)
        if (((ColFrame *) lfirst(lc))->snap == snapshot)
            return false;
    return true;
}

/* The stricter question a read of a topology graph's source table asks:
 * did a running execution over this relation, under this snapshot, ask for
 * properties?  A fetch outside any executor gets the whole row from
 * pdb_tam_columns_want_props, but false here. */
bool
pdb_tam_columns_execution_wants(Oid relid, Snapshot snapshot)
{
    ListCell   *lc;

    if (snapshot == NULL)
        return false;
    foreach(lc, col_frames)
    {
        ColFrame *f = (ColFrame *) lfirst(lc);
        int       i;

        if (!col_frame_is_for(f, snapshot) || f->no_source)
            continue;
        for (i = 0; i < f->n; i++)
            if (f->relids[i] == relid && f->want_props[i])
                return true;
    }
    return false;
}

/* Whether a row of this label may reach the execution that asked.  False
 * when every scan that reads properties has a label test the row fails. */
bool
pdb_tam_columns_label_wanted(Snapshot snapshot, const char *label)
{
    ListCell   *lc;

    foreach(lc, col_frames)
    {
        ColFrame *f = (ColFrame *) lfirst(lc);
        int       i;

        if (!col_frame_is_for(f, snapshot) || f->no_source)
            continue;
        if (f->any_label)
            return true;
        for (i = 0; i < f->nlabels; i++)
            if (strcmp(f->labels[i], label) == 0)
                return true;
    }
    return false;
}

/*
 * Whether a scan's snapshot is a frame's.  A parallel scan, in a worker or in
 * the leader taking part, carries a copy of the leader's es_snapshot restored
 * from the scan descriptor, not the pointer the frame holds: the copy has the
 * same horizon, command and in-progress lists.  Asked only in parallel mode,
 * when no frame holds the pointer; two executions whose snapshots agree so are
 * both asked, and must agree (pdb_tam_columns_scope_graph).
 */
static bool
col_snap_same(Snapshot a, Snapshot b)
{
    if (a == b)
        return true;
    if (a == NULL || b == NULL || a->snapshot_type != SNAPSHOT_MVCC ||
        b->snapshot_type != SNAPSHOT_MVCC)
        return false;
    return a->xmin == b->xmin && a->xmax == b->xmax && a->curcid == b->curcid &&
        a->xcnt == b->xcnt && a->subxcnt == b->subxcnt &&
        a->suboverflowed == b->suboverflowed && a->takenDuringRecovery == b->takenDuringRecovery &&
        (a->xcnt == 0 || memcmp(a->xip, b->xip, sizeof(TransactionId) * a->xcnt) == 0) &&
        (a->suboverflowed || a->subxcnt == 0 ||
         memcmp(a->subxip, b->subxip, sizeof(TransactionId) * a->subxcnt) == 0);
}

/* The graph a scan under this snapshot is scoped to, or -1 for none: the
 * frames of this snapshot that read a node's properties must all be proven
 * scoped to one graph. */
int32
pdb_tam_columns_scope_graph(Snapshot snapshot)
{
    ListCell   *lc;
    int32       g = -1;
    bool        by_content = false;

    if (snapshot == NULL)
        return -1;
    /* By the pointer, as every other lookup here: two cursors over two graphs
     * fetched in turn keep their own answers.  A parallel scan's restored copy
     * matches no pointer, and only then is matched by content. */
    if (IsParallelWorker() || IsInParallelMode())
    {
        by_content = true;
        foreach(lc, col_frames)
            if (((ColFrame *) lfirst(lc))->snap == snapshot)
                by_content = false;
    }
    foreach(lc, col_frames)
    {
        ColFrame *f = (ColFrame *) lfirst(lc);

        if (!(by_content ? col_snap_same(f->snap, snapshot) : f->snap == snapshot) ||
            f->no_source || f->scope == 0)
            continue;
        if (f->scope < 0 || (g > 0 && g != f->scope))
            return -1;
        g = f->scope;
    }
    return g;
}

void
pdb_tam_columns_install_hooks(void)
{
    DefineCustomBoolVariable("plexaridb.log_node_columns",
                             "Log, per execution, whether each store-backed node table's properties are read.",
                             NULL, &col_log, false, PGC_USERSET, 0, NULL, NULL, NULL);
    DefineCustomIntVariable("plexaridb.parallel_leader_scope",
                            "Internal: the graph a parallel leader's plan is proven scoped to, for its workers.",
                            "Set by the leader as a parallel plan runs, and inherited by its workers, "
                            "which withhold the topology values of nodes outside it. Not a tuning knob.",
                            &col_leader_scope, 0, 0, INT_MAX, PGC_SUSET,
                            GUC_NO_SHOW_ALL | GUC_NOT_IN_SAMPLE | GUC_DISALLOW_IN_FILE,
                            NULL, NULL, NULL);
    pdb_tam_define_parallel_leader_setting();
    prev_ExecutorStart = ExecutorStart_hook;
    ExecutorStart_hook = col_ExecutorStart;
    prev_ExecutorRun = ExecutorRun_hook;
    ExecutorRun_hook = col_ExecutorRun;
    prev_ExecutorEnd = ExecutorEnd_hook;
    ExecutorEnd_hook = col_ExecutorEnd;
    if (!xact_callback_registered)
    {
        RegisterXactCallback(col_xact_callback, NULL);
        RegisterSubXactCallback(col_subxact_callback, NULL);
        xact_callback_registered = true;
    }
}
