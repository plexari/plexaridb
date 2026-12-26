/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_exec.h - Shared types for Cypher query execution
 *
 * Defines the row, result set, and context types shared between
 * cypher_expr.c, cypher_func.c, cypher_exec.c, and cypher_query.c.
 */

#ifndef CYPHER_EXEC_H
#define CYPHER_EXEC_H

#include "postgres.h"
#include "lib/stringinfo.h"
#include "utils/jsonb.h"
#include "cypher_ast.h"
#include "cypher_plan.h"

/* ============================================================================
 * Cypher plan cache API version
 *
 * Stamped into every CypherPlanCacheEntry on insert; checked on lookup.
 * Mismatch → entry is treated as a miss and evicted; the next call rebuilds
 * the operator tree against the current code path.
 *
 * Bump this constant whenever a code change makes already-cached operator
 * trees incompatible with the new execution path — most importantly when:
 *   - The CypherPlanNode struct layout changes (new fields, reordered).
 *   - Operator execution semantics change in a way the planner needs to
 *     know about (e.g. a new pushdown invariant).
 *   - The GraphReader vtable contract changes: cached operator trees
 *     bind to the executor's dispatch shape, so a vtable change makes
 *     prior trees incompatible.
 *
 * Bumping is a single-line change.  Backend restart (or natural cache
 * eviction) picks up the new version; first query rebuilds the tree.
 * Operators do not need to take any action — invalidation is automatic.
 * The commit that bumps the value says why.
 * ============================================================================ */
#define CYPHER_PLAN_CACHE_API_VERSION 4

/* ============================================================================
 * Row and Result Set Types
 *
 * All values flow through the executor as JSONB Datums:
 *   Nodes: {"_id": N, "_labels": ["Type"], "prop1": "val1", ...}
 *   Edges: {"_id": N, "_type": "TYPE", "_start": N, "_end": N, ...}
 *   Scalars: JSONB scalar (number, string, bool, null)
 * ============================================================================ */

/* ACL (access control list) traversal mode, set by
 * plexaridb.acl_traversal_mode: what a pattern's steps do about the rows a
 * predicate
 * (acl_node_predicate, the tenant's, acl_edge_predicate) hides from them.
 * The audit runs from the nodes a pattern starts at, before any search
 * (var_expand_acl_audit for a variable-length walk, cypher_acl_audit_pattern
 * for fixed steps): the relationships a step would take from what the
 * statement can see, that a predicate hides, matched by structure only.
 * filter: exclude them silently (default)
 * block:  exclude them and report their count in a NOTICE
 * error:  refuse the statement at the shallowest such step
 * The modes differ only in what they report: in each of them the
 * filtering is what keeps hidden rows out of the answer. */
typedef enum AclTraversalMode
{
    ACL_TRAVERSAL_FILTER = 0,   /* silent exclusion (default) */
    ACL_TRAVERSAL_BLOCK,        /* exclude + NOTICE */
    ACL_TRAVERSAL_ERROR         /* raise ERROR */
} AclTraversalMode;

typedef struct CypherExecRow
{
    Datum  *values;     /* JSONB datums indexed by variable slot */
    bool   *nulls;
    int     slot_count;
    /* Aggregate output range — set by exec_aggregate when its output
     * needs to live in slots distinct from var-table positions (so that
     * group-key var_slots and agg-item sequential slots don't collide).
     * Slots [agg_output_base, agg_output_base + agg_output_count) hold
     * the positional output values that row_to_jsonb should read for
     * the renderer's group_keys + agg_items columns; the conventional
     * lower slots still hold var-table values for downstream IDENT
     * lookup.  Zero/zero means "no aggregate-style output partition;
     * read from sequential slots starting at 0" (the default layout). */
    int     agg_output_base;
    int     agg_output_count;
} CypherExecRow;

/*
 * How a pattern variable stands in one input row.
 *
 * A pattern that names a variable bound before it -- by an earlier clause,
 * an import into a subquery, or an earlier element of the same pattern --
 * matches that node, that relationship, that relationship list.  Bound to
 * null it is still bound, and the row matches nothing.  `bound_before` is
 * the planner's word (dst_already_bound, edge_already_bound, a bound list):
 * without it the slot's content is a binding a projection has scoped away,
 * never a constraint.  Null is every form a row holds it in: the flag, a
 * zero Datum, and a JSON null (an UNWIND or FOREACH element, an
 * aggregate's null key).  Every executor test of a bound pattern variable,
 * and of a write's bound node, decides through this helper
 * (scripts/check-bound-binding.sh).
 */
bool    cypher_jsonb_is_null_value(Datum jb);

typedef enum CypherBinding
{
    CYPHER_BINDING_FREE,        /* the pattern binds the variable */
    CYPHER_BINDING_NULL,        /* bound to null: the row matches nothing */
    CYPHER_BINDING_VALUE        /* bound to the value in the slot */
} CypherBinding;

static inline CypherBinding
cypher_row_binding(const CypherExecRow *row, int slot, bool bound_before)
{
    if (!bound_before || slot < 0)
        return CYPHER_BINDING_FREE;
    if (slot >= row->slot_count || row->nulls[slot] ||
        DatumGetPointer(row->values[slot]) == NULL ||
        cypher_jsonb_is_null_value(row->values[slot]))
        return CYPHER_BINDING_NULL;
    return CYPHER_BINDING_VALUE;
}

typedef struct CypherResultSet
{
    CypherExecRow  *rows;
    int             row_count;
    int             row_capacity;
    bool            pre_sorted;     /* true when SQL pushdown included ORDER BY,
                                     * so parent Sort can skip redundant qsort */
    /* Window function values, computed by exec_sort after qsort */
    int64          *window_row_numbers;   /* 1-based sequential */
    int64          *window_ranks;         /* 1,1,3 for ties */
    int64          *window_dense_ranks;   /* 1,1,2 for ties */
    bool            has_window_values;
} CypherResultSet;

/* Profiling data for a single plan node */
typedef struct CypherPlanProfile
{
    CypherPlanTag   tag;
    double          elapsed_ms;
    int             row_count;
    struct CypherPlanProfile *child;
    struct CypherPlanProfile *right_child;
    struct CypherPlanProfile *next;   /* sibling for multiple children */
    struct CypherPlanProfile *tail;   /* last child — O(1) sibling append;
                                       * walking ->next per insert is
                                       * quadratic when a child executes
                                       * once per row */
} CypherPlanProfile;

/* ============================================================================
 * Deleted-Entity Tracking
 *
 * Tracks node and edge IDs deleted within the current statement so that
 * subsequent SET/REMOVE/MERGE operations can raise an error instead of
 * silently operating on a deleted entity (matching Neo4j semantics).
 * ============================================================================ */

/* A growable list of ids. */
typedef struct CypherIdLog
{
    int64  *ids;
    int     count;
    int     capacity;
} CypherIdLog;

static inline void
cypher_id_log_push(CypherIdLog *log, int64 id)
{
    if (log->count >= log->capacity)
    {
        int newcap = log->capacity == 0 ? 16 : log->capacity * 2;
        int64 *tmp = palloc(sizeof(int64) * newcap);

        if (log->ids)
        {
            memcpy(tmp, log->ids, sizeof(int64) * log->count);
            pfree(log->ids);
        }
        log->ids = tmp;
        log->capacity = newcap;
    }
    log->ids[log->count++] = id;
}

typedef struct CypherDeletedSet
{
    int64  *node_ids;
    int     node_count;
    int     node_capacity;
    bool    nodes_sorted;
    int64  *edge_ids;
    int     edge_count;
    int     edge_capacity;
    bool    edges_sorted;
    /* While work that may roll back is open (a CALL IN TRANSACTIONS
     * batch, cypher_deleted_set_begin), the ids it adds, so a failed one
     * takes them out again (cypher_deleted_set_rollback). */
    int     open;
    CypherIdLog node_log;
    CypherIdLog edge_log;
} CypherDeletedSet;

/* Where the logs stood when the work began. */
typedef struct CypherDeletedMark
{
    int     node_log;
    int     edge_log;
} CypherDeletedMark;

static inline void
cypher_deleted_set_init(CypherDeletedSet *ds)
{
    ds->node_ids = NULL;
    ds->node_count = 0;
    ds->node_capacity = 0;
    ds->nodes_sorted = true;
    ds->edge_ids = NULL;
    ds->edge_count = 0;
    ds->edge_capacity = 0;
    ds->edges_sorted = true;
    ds->open = 0;
    memset(&ds->node_log, 0, sizeof(ds->node_log));
    memset(&ds->edge_log, 0, sizeof(ds->edge_log));
}

/* Work that may roll back begins: the ids added from here are logged. */
static inline CypherDeletedMark
cypher_deleted_set_begin(CypherDeletedSet *ds)
{
    CypherDeletedMark m;

    m.node_log = ds->node_log.count;
    m.edge_log = ds->edge_log.count;
    ds->open++;
    return m;
}

/* The work committed: its ids stay.  The logs empty once no work that
 * may roll back is open. */
static inline void
cypher_deleted_set_keep(CypherDeletedSet *ds, CypherDeletedMark m)
{
    (void) m;
    if (ds->open > 0 && --ds->open == 0)
    {
        ds->node_log.count = 0;
        ds->edge_log.count = 0;
    }
}

/* The work rolled back: the ids it added go (cypher_exec.c). */
extern void cypher_deleted_set_rollback(CypherDeletedSet *ds, CypherDeletedMark m);

static inline void
cypher_deleted_set_add_node(CypherDeletedSet *ds, int64 id)
{
    if (ds->node_count >= ds->node_capacity)
    {
        int newcap = ds->node_capacity == 0 ? 16 : ds->node_capacity * 2;
        int64 *tmp = palloc(sizeof(int64) * newcap);
        if (ds->node_ids)
        {
            memcpy(tmp, ds->node_ids, sizeof(int64) * ds->node_count);
            pfree(ds->node_ids);
        }
        ds->node_ids = tmp;
        ds->node_capacity = newcap;
    }
    ds->node_ids[ds->node_count++] = id;
    ds->nodes_sorted = false;
    if (ds->open > 0)
        cypher_id_log_push(&ds->node_log, id);
}

static inline void
cypher_deleted_set_add_edge(CypherDeletedSet *ds, int64 id)
{
    if (ds->edge_count >= ds->edge_capacity)
    {
        int newcap = ds->edge_capacity == 0 ? 16 : ds->edge_capacity * 2;
        int64 *tmp = palloc(sizeof(int64) * newcap);
        if (ds->edge_ids)
        {
            memcpy(tmp, ds->edge_ids, sizeof(int64) * ds->edge_count);
            pfree(ds->edge_ids);
        }
        ds->edge_ids = tmp;
        ds->edge_capacity = newcap;
    }
    ds->edge_ids[ds->edge_count++] = id;
    ds->edges_sorted = false;
    if (ds->open > 0)
        cypher_id_log_push(&ds->edge_log, id);
}

static inline int
cypher_deleted_set_int64_cmp(const void *a, const void *b)
{
    int64 va = *(const int64 *) a;
    int64 vb = *(const int64 *) b;
    return (va > vb) - (va < vb);
}

static inline bool
cypher_deleted_set_contains_node(CypherDeletedSet *ds, int64 id)
{
    if (ds->node_count == 0)
        return false;
    /* Sort on first lookup for O(log N) binary search */
    if (!ds->nodes_sorted)
    {
        qsort(ds->node_ids, ds->node_count, sizeof(int64),
              cypher_deleted_set_int64_cmp);
        ds->nodes_sorted = true;
    }
    return bsearch(&id, ds->node_ids, ds->node_count, sizeof(int64),
                   cypher_deleted_set_int64_cmp) != NULL;
}

static inline bool
cypher_deleted_set_contains_edge(CypherDeletedSet *ds, int64 id)
{
    if (ds->edge_count == 0)
        return false;
    /* Sort on first lookup for O(log N) binary search */
    if (!ds->edges_sorted)
    {
        qsort(ds->edge_ids, ds->edge_count, sizeof(int64),
              cypher_deleted_set_int64_cmp);
        ds->edges_sorted = true;
    }
    return bsearch(&id, ds->edge_ids, ds->edge_count, sizeof(int64),
                   cypher_deleted_set_int64_cmp) != NULL;
}

/* ============================================================================
 * Mutation Counters
 *
 * Tracks the number of nodes/edges created, deleted, and modified during
 * a Cypher write operation. Returned as metadata for write-only queries
 * and included in Bolt protocol SUCCESS responses.
 * ============================================================================ */

typedef struct CypherMutationCounters
{
    int64   nodes_created;
    int64   nodes_deleted;
    int64   relationships_created;
    int64   relationships_deleted;
    int64   properties_set;
    int64   labels_added;
    int64   labels_removed;
} CypherMutationCounters;

static inline void
cypher_mutation_counters_init(CypherMutationCounters *mc)
{
    mc->nodes_created = 0;
    mc->nodes_deleted = 0;
    mc->relationships_created = 0;
    mc->relationships_deleted = 0;
    mc->properties_set = 0;
    mc->labels_added = 0;
    mc->labels_removed = 0;
}

static inline bool
cypher_mutation_counters_any(CypherMutationCounters *mc)
{
    return mc->nodes_created > 0 || mc->nodes_deleted > 0 ||
           mc->relationships_created > 0 || mc->relationships_deleted > 0 ||
           mc->properties_set > 0 || mc->labels_added > 0 ||
           mc->labels_removed > 0;
}

/*
 * Every field is annotated SCOPE (a scoping input of the session: written
 * only by cypher_exec_context_init, from the settings) or NOT_SCOPE;
 * scripts/check-exec-context-scope.sh fails on a field with neither.
 */
typedef struct CypherExecContext
{
    CypherVarTable *vars;               /* NOT_SCOPE: the plan's variable table */
    Datum           params;         /* NOT_SCOPE: JSONB params, the literal values included */
    bool            params_null;    /* NOT_SCOPE: no params */
    MemoryContext   exec_ctx;       /* NOT_SCOPE: main execution context */
    CypherResultSet *foreach_feed_rs;  /* NOT_SCOPE: feed row for FOREACH inner plans */
    bool            profiling;         /* NOT_SCOPE: collecting timing data */
    CypherPlanProfile *profile_root;   /* NOT_SCOPE: root of profile tree */
    CypherPlanProfile *profile_current; /* NOT_SCOPE: node being profiled */
    int             graph_id;          /* SCOPE: the session's graph (USE switches it) */
    CypherDeletedSet deleted;          /* NOT_SCOPE: entities deleted in this statement */
    CypherMutationCounters counters;   /* NOT_SCOPE: mutation counters */
    CypherAstNode  *agg_override_node;    /* NOT_SCOPE: single aggregate override */
    Datum           agg_override_result;  /* NOT_SCOPE: its result */
    CypherAstNode **agg_override_nodes;   /* NOT_SCOPE: multi-agg CASE overrides */
    Datum          *agg_override_results; /* NOT_SCOPE: their results */
    int             agg_override_count;   /* NOT_SCOPE: active overrides */
    /* Pre-evaluation for SKIP/LIMIT with variable expressions:
     * exec_skip/exec_limit set pending_*_expr before calling child plan.
     * exec_project evaluates them on pre-projection rows and stores result. */
    CypherAstNode  *pending_skip_expr;     /* NOT_SCOPE: SKIP pre-evaluation */
    int             precomputed_skip;      /* NOT_SCOPE */
    bool            has_precomputed_skip;  /* NOT_SCOPE */
    CypherAstNode  *pending_limit_expr;    /* NOT_SCOPE: LIMIT pre-evaluation */
    int             precomputed_limit;     /* NOT_SCOPE */
    bool            has_precomputed_limit; /* NOT_SCOPE */
    /* Bumped once per Filter scan (exec_filter).  Binary-op operand
     * memoization (CypherAstBinaryOp.*_inv_cache) is keyed by this so a
     * row-invariant predicate operand is evaluated once per scan, not once
     * per row, while still re-evaluating across distinct scans / scopes. */
    uint64          filter_scan_gen;    /* NOT_SCOPE: operand memo generation */
    /* Set by exec_var_expand when EVERY row it emitted was decided by
     * the edge predicate pushed into its variable-length relationship;
     * exec_filter passes its input through when this names its child,
     * and clears it.  Never a correctness dependency: unset means the
     * Filter evaluates every row. */
    void           *edge_quant_applied_child; /* NOT_SCOPE: executor hand-off */
    /* count(DISTINCT dst) counted while the VarExpand walks: the
     * Aggregate's tier names the VarExpand and hands it a set of node
     * ids; the walk's path emitter adds each destination's id to the set
     * instead of building a row for it.  Rows the expansion still emits
     * are folded into the same set by the tier.  NULL when no Aggregate
     * asks for this. */
    void           *count_dst_vexp;     /* NOT_SCOPE: executor hand-off */
    HTAB           *count_dst_set;      /* NOT_SCOPE: executor hand-off */
    int             plan_depth;         /* NOT_SCOPE: recursion depth guard */
    /* Label-based traversal visibility.
     * When set, only nodes with at least one allowed label and edges with
     * an allowed type are visible during MATCH traversal.  Configured via
     * session variables: SET plexaridb.allowed_labels = 'User,Product';
     *                    SET plexaridb.allowed_edge_types = 'KNOWS,OWNS'; */
    char          **allowed_labels;          /* SCOPE: plexaridb.allowed_labels */
    int             allowed_label_count;     /* SCOPE */
    char          **allowed_edge_types;      /* SCOPE: plexaridb.allowed_edge_types */
    int             allowed_edge_type_count; /* SCOPE */
    /* Row predicates set per session (an access control list, ACL, in
     * SQL form).
     * acl_node_predicate / acl_edge_predicate: raw SQL WHERE fragments
     * injected into node/edge scans (e.g., "properties->>'tenant_id' = 'A'").
     * tenant_id: shorthand for a predicate on properties->'tenant_id',
     * ANDed with acl_node_predicate when both are set. */
    char           *acl_node_predicate; /* SCOPE: tenant_id and acl_node_predicate */
    bool            scope_tenant;        /* SCOPE: plexaridb.tenant_id is set */
    const char     *scope_tenant_id;     /* SCOPE: that tenant, or NULL */
    bool            scope_custom_node_predicate; /* SCOPE: plexaridb.acl_node_predicate is set */
    char           *acl_edge_predicate; /* SCOPE: plexaridb.acl_edge_predicate */
    /* ACL traversal mode */
    AclTraversalMode acl_traversal_mode; /* SCOPE: plexaridb.acl_traversal_mode */
    int64           acl_filtered_count;     /* NOT_SCOPE: hidden relationships the audit counted */
    /* The audit's hidden relationship ids this statement, so each counts
     * once whichever walk meets it; created in exec_ctx on first use.
     * Not saved or restored with a batch. */
    HTAB           *acl_hidden_edges;       /* NOT_SCOPE: the audit's id set */
    bool            acl_count_capped;       /* NOT_SCOPE: the count is a lower bound */
    /* Under an audited scope, the last hop of the fixed chain now running:
     * set by the chain's outermost exec_expand, read by the hop the plan
     * runs first, which audits the whole chain (expand_chain_acl_audit). */
    const struct CypherPlanExpand *acl_audit_top; /* NOT_SCOPE: audit chain */
    /* The rows the current write clause wrote, re-read at its flush
     * (cypher_scope_check_written): node and relationship ids while a
     * predicate could hide them, relationships created while a graph's
     * membership must be checked.  Registered only when a check will run;
     * the counts are saved and restored with a batch and cleared at each
     * flush.  The buffers live in exec_ctx for the statement. */
    int64          *written_node_ids;   /* NOT_SCOPE: buffer */
    int             written_node_alloc; /* NOT_SCOPE: buffer */
    int             written_node_count; /* NOT_SCOPE: saved and restored */
    int64          *written_edge_ids;   /* NOT_SCOPE: buffer */
    int             written_edge_alloc; /* NOT_SCOPE: buffer */
    int             written_edge_count; /* NOT_SCOPE: saved and restored */
    int64          *created_edge_ids;   /* NOT_SCOPE: buffer */
    int             created_edge_alloc; /* NOT_SCOPE: buffer */
    int             created_edge_count; /* NOT_SCOPE: saved and restored */
    /* The node or relationship a MERGE just created, while its ON CREATE
     * actions run: an action on it reads it by membership alone, and the
     * flush checks what the actions leave (0: none). */
    int64           scope_exempt_node;  /* NOT_SCOPE */
    int64           scope_exempt_edge;  /* NOT_SCOPE */
    /* SCOPE: every scoping input above and the effective role as text
     * (cypher_exec_scope_key), which every cache whose contents depend on
     * the scope stores with an entry and compares on a hit, and its hash,
     * the quick test before that comparison */
    char           *scope_key;          /* SCOPE */
    uint64          scope_fingerprint;  /* SCOPE */
    /* The rows of the store this statement may see, for the store tiers
     * that judge each row (cypher_exec_visibility): worked out from the
     * scope above and the caller's policies on first use, for one
     * execution of a statement that only reads, and never copied to
     * another context. */
    struct GsVisibility *visibility;    /* NOT_SCOPE: derived, per execution */
    bool            visibility_tried;   /* NOT_SCOPE: derived, per execution */
    bool            reads_only;         /* NOT_SCOPE: the plan holds no write */
    /* Window function state — computed after Sort, read by functions */
    int64           window_row_number;  /* NOT_SCOPE: window state */
    int64           window_rank;        /* NOT_SCOPE */
    int64           window_dense_rank;  /* NOT_SCOPE */
    bool            window_active;     /* NOT_SCOPE: during post-sort output */
    /* Error context stack for query stack traces.
     * Tracks the plan node chain so errors include a breadcrumb trail
     * like "at CallSubquery > Filter > ScanNodes". */
#define CYPHER_ERROR_STACK_MAX 32
    CypherPlanTag   error_stack[CYPHER_ERROR_STACK_MAX]; /* NOT_SCOPE: error breadcrumbs */
    int             error_stack_depth;  /* NOT_SCOPE */
    /* When true, post-DELETE access to entity properties/labels raises
     * EntityNotFound (the openCypher TCK's DeletedEntityAccess error, as
     * in its scenario Return2 [16]). Set by exec_delete; checked in
     * func_labels/properties/keys via ctx->deleted set. */
    bool            check_deleted_access; /* NOT_SCOPE: post-DELETE access check */
    /* An Expand whose parent Expand will fill in its destination's
     * properties later (stub_dst_props) emits stubs, node values that
     * hold only the id, only while that parent's own exec_expand runs
     * it: expand_stub_child is the child the running Expand pairs with,
     * expand_stub_self the Expand now executing under that pairing.  Any
     * other executor of the child -- an aggregate tier that runs an
     * Expand's child and does the Expand's work itself -- finds neither
     * set and gets whole nodes.  expand_stub_ran is the child's report
     * back: the parent fills in properties only when its child ran under
     * the pairing (a fast path that served the whole chain itself built
     * every node whole). */
    const struct CypherPlanExpand *expand_stub_child; /* NOT_SCOPE: stub pairing */
    const struct CypherPlanExpand *expand_stub_self;  /* NOT_SCOPE */
    const struct CypherPlanExpand *expand_stub_ran;   /* NOT_SCOPE */
    /* Late materialization (building a node's whole value only for the
     * rows that survive a Sort and LIMIT): the marker this statement's
     * stand-in node values carry under PDB_KEY_LM_STUB, drawn at random
     * on the first one; zero until then.  A value holding the key with
     * another number is an ordinary map, not a stand-in. */
    int64           lm_marker;          /* NOT_SCOPE: late-materialization marker */
    /* An OPTIONAL MATCH's input, run once and lent to its right branch,
     * which reaches the same plan node: the dispatcher answers that node
     * with a copy of the rows (NULL: nothing lent). */
    const struct CypherPlanNode *lent_node; /* NOT_SCOPE: OPTIONAL MATCH lending */
    struct CypherResultSet *lent_rs;    /* NOT_SCOPE */
    /* What the statement wrote, for the rows that still hold the entities
     * it wrote (cypher_written_publish), in the statement's memory (NULL:
     * nothing written). */
    struct CypherWritten *written;      /* NOT_SCOPE: the written set */
    /* A correlated product that batches its right side's key probes sets
     * this while it runs that side for a chunk of rows: the scan it names
     * records the text and ids of its key lookup here instead of running
     * the query, and the product runs one query for the chunk (NULL: every
     * scan runs its own). */
    struct ScanAnchorBatch *anchor_batch; /* NOT_SCOPE: batched key probes */
    /* A MERGE that creates writes the SET items chained directly above it
     * into its insert (cypher_exec_mutate.c, merge_fold_*): the outermost
     * of those SETs offers them here while its input runs, the MERGE takes
     * the offer when it starts, and when it creates with the items it
     * names the node it created, which each of those SETs then counts
     * instead of updating (NULL, 0: none). */
    const struct CypherPlanSetProp *merge_fold_top; /* NOT_SCOPE: executor hand-off */
    int64           merge_folded_node;  /* NOT_SCOPE: executor hand-off */
    /* A MERGE batch that wrote the offered SET items into its creates
     * (merge_defer_*): per row of its answer, whether that row's node was
     * created with them; each SET of the chain counts a marked row instead
     * of updating it (NULL: none). */
    bool           *merge_folded_rows;  /* NOT_SCOPE: executor hand-off */
    int             merge_folded_nrows; /* NOT_SCOPE: executor hand-off */
} CypherExecContext;

/* ============================================================================
 * Error Context Stack
 * ============================================================================ */

/* Build a human-readable stack trace from the error context stack.
 * Returns a palloc'd string like "at CallSubquery > Filter > ScanNodes" */
char *cypher_error_stack_trace(CypherExecContext *ctx);

/* Error context callback for PostgreSQL's error system.
 * Appends the Cypher query stack trace to any error that occurs during execution. */
void cypher_error_context_callback(void *arg);

/* ============================================================================
 * Expression Evaluator (cypher_expr.c)
 * ============================================================================ */

Datum   cypher_eval_expr(CypherAstNode *expr, CypherExecRow *row,
                         CypherExecContext *ctx);
uint64  cypher_filter_scan_gen_next(void);
bool    cypher_eval_expr_bool(CypherAstNode *expr, CypherExecRow *row,
                              CypherExecContext *ctx);
double  cypher_eval_expr_float(CypherAstNode *expr, CypherExecRow *row,
                               CypherExecContext *ctx);

/* ============================================================================
 * JSONB Construction Helpers (cypher_expr.c)
 * ============================================================================ */

Datum   cypher_make_jsonb_int(int64 val);
/* A scalar JsonbValue as jsonb, written directly in the raw-scalar layout. */
Jsonb  *cypher_jsonb_from_scalar(const JsonbValue *v);
Datum   cypher_make_jsonb_float(double val);
Datum   cypher_make_jsonb_float4(float4 val);
/* A double as the numeric a Cypher float is held as: shortest digits with
 * at least one fraction digit, so it reads back a float at any magnitude. */
Numeric cypher_float_numeric(double val);
Numeric cypher_float4_numeric(float4 val);
/* The room a float's text needs: 1.7976931348623157e308 written out in
 * positional digits with ".0" is 311 characters. */
#define CYPHER_FLOAT_TEXT_LEN 400
/* A float as the text cypher_make_jsonb_float stores; NaN and the
 * infinities by their numeric names.  For SQL that compares with it.
 * buf holds CYPHER_FLOAT_TEXT_LEN bytes. */
void    cypher_float_sql_text(double val, char *buf, size_t size);
/* A Cypher float as toString writes it, as Neo4j does (Java's
 * Double.toString): positional for 1e-3 <= |x| < 1e7, otherwise a
 * mantissa with one digit before the point and an E exponent. */
char   *cypher_float_display_text(double val);
/* A scalar as toString and string concatenation write it: a float through
 * cypher_float_display_text, anything else as cypher_jsonb_to_cstring. */
char   *cypher_jsonb_to_display_cstring(Datum jb_datum);
/* numeric_float8's double for n, memoized by the numeric's bytes. */
double  cypher_numeric_to_float8(Numeric n);
/* The number reads the memo answered, the floats written from their
 * shortest digits, the calls made without the name walk (cypher_expr.c). */
void    cypher_expr_counters(int64 *memo_hits, int64 *floats_direct,
                             int64 *direct_calls);
Datum   cypher_make_jsonb_string(const char *str);
Datum   cypher_make_jsonb_bool(bool val);
Datum   cypher_make_jsonb_null(void);
Datum   cypher_make_jsonb_array(Datum *elems, int n);
Datum   cypher_jsonb_get_field(Datum jb, const char *key);
bool    cypher_jsonb_get_field_int64(Datum jb, const char *key, int64 *out);
bool    cypher_jsonb_is_numeric(Datum jb_datum);
/* The Cypher type name of a value for messages: NUMBER for any number,
 * NODE, RELATIONSHIP, PATH, MAP, LIST, STRING, BOOLEAN, NULL. */
const char *cypher_jsonb_type_name(Datum jb_datum);
double  cypher_jsonb_to_float8(Datum jb);
int64   cypher_jsonb_to_int64(Datum jb);
int64   cypher_numeric_to_int64(Numeric n);
int64   cypher_float8_to_int64(double d);
/* An integer conversion's outcome (toInteger, casts). */
typedef enum CypherIntConv
{
    CYPHER_INT_OK,
    CYPHER_INT_NOT_A_NUMBER,
    CYPHER_INT_RANGE
} CypherIntConv;
CypherIntConv cypher_cstring_to_int64(const char *s, int64 *out);
CypherIntConv cypher_numeric_to_int64_checked(Numeric n, int64 *out);
/* The int64 a JSONB value holds exactly: an integer number (no fraction
 * digits) in int64's range; false for a float, NaN, infinity, an integer
 * past int64, or not a number. */
bool    cypher_jsonb_exact_int64(Datum jb, int64 *out);
/* A Cypher INTEGER result that does not fit int64: the error Cypher names. */
void    cypher_integer_overflow(void);
char   *cypher_jsonb_to_cstring(Datum jb);
bool    cypher_jsonb_to_bool(Datum jb);
bool    cypher_predicate_bool(Datum jb);
bool    cypher_jsonb_is_null_value(Datum jb);
int     cypher_jsonb_compare(Datum a, Datum b);
/* One ORDER BY key, in Cypher's order, for a jsonb expression in SQL a
 * pushdown writes (see pdb_cypher_order_ops). */
void    cypher_append_sql_order_key(StringInfo sql, const char *expr, bool desc);

Datum   make_jsonb_list(Datum *elements, int count);
/* Direct container assembly: byte-identical to make_jsonb_list /
 * cypher_make_path_jsonb when every element is an object container,
 * without the token walk; falls back to them otherwise. */
Datum   cypher_jsonb_array_of_containers(Datum *elements, int count);
Datum   cypher_make_path_jsonb_direct(Datum *elements, int count);
Datum   cypher_jsonb_list_append2(Datum existing,
                                   Datum elem1, Datum elem2);
Datum   make_jsonb_map(const char **keys, Datum *values, int count);

Datum   cypher_build_node_jsonb(int64 node_id, const char *node_type,
                                Datum properties, bool props_null);
/* The same with the finished datum placed in result_cxt (NULL: the
 * current context); the direct arm allocates it there at its exact size. */
Datum   cypher_build_node_jsonb_n(int64 node_id, const char *node_type,
                                  Datum properties, bool props_null,
                                  MemoryContext result_cxt);
/* A late-materialized node's stand-in value (the node builder's object
 * plus the pair PDB_KEY_LM_STUB: marker), and its replacement by the whole
 * node in the rows a Sort with a LIMIT keeps (cypher_exec_traverse.c). */
Datum   cypher_build_node_stub_jsonb(int64 node_id, const char *node_type,
                                     Jsonb *props, int64 marker);
void    cypher_lm_rehydrate(CypherResultSet *rs, CypherExecContext *ctx);
Datum   cypher_build_edge_jsonb(int64 edge_id, int64 from_node, int64 to_node,
                                const char *edge_type,
                                Datum properties, bool props_null);

/*
 * A write is seen by every later read of what it wrote (cypher_exec.c).
 * cypher_written_publish records a written node or relationship's new
 * value; cypher_row_refresh_written gives each one a row holds -- in a
 * slot, or inside a path, a list or a map -- the value last published for
 * it (the row's arrays copied first; true when a slot changed);
 * cypher_rs_refresh_written does so for every row; cypher_row_reread_held,
 * after a write the engine cannot see (a procedure's), marks every value
 * the set holds stale, reads what the row holds again by id under the
 * statement's scope, publishes it, and refreshes the row.
 */
void    cypher_written_publish(CypherExecContext *ctx, Datum value);
bool    cypher_row_refresh_written(CypherExecContext *ctx, CypherExecRow *row);
void    cypher_rs_refresh_written(CypherExecContext *ctx, struct CypherResultSet *rs);
void    cypher_row_reread_held(CypherExecContext *ctx, CypherExecRow *row);

/* The scan's mapped probe (cypher_exec.c): the static conditions, and
 * the unlimited decision by a count over the label's first rows. */
bool    pdb_scan_probe_eligible(const CypherPlanScanNodes *scan);
bool    pdb_scan_probe_prefers_label_filter(const CypherPlanScanNodes *scan,
                                            const char *in_alias,
                                            const char *base, int base_len,
                                            const char *out_alias,
                                            const char *lf, int lf_len);

/* Direct JSONB assembly (cypher_expr.c): an object written in its binary
 * layout from pairs already in JSONB key order (shorter keys first, then
 * bytewise; pdb_jsonb_key_cmp) with no duplicates -- byte-identical to
 * the parse-state builder for canonical inputs. */
typedef struct JsonbDirectPair
{
    const char *key;
    int         klen;
    JsonbValue  val;            /* jbvString, jbvNumeric, jbvBool, jbvNull,
                                 * or jbvBinary (a nested container) */
} JsonbDirectPair;
int     pdb_jsonb_key_cmp(const char *a, int alen, const char *b, int blen);
Jsonb  *pdb_jsonb_write_object(const JsonbDirectPair *pairs, int n,
                               MemoryContext result_cxt);
void    pdb_jsonb_write_string_array(const char *const *strs, const int *lens,
                                     int n, JsonbValue *out);
void    pdb_jsonb_direct_verify(const char *what, int64 id, const Jsonb *general,
                                const Jsonb *direct);
/* A predicate on a variable-length relationship's edges that the store
 * can evaluate without building rows: an AND chain of `x.prop OP integer`
 * over hot edge properties (registered with
 * pdb_store_register_hot_edge_property) of one edge type, read from
 * (edge id, value) pairs sorted by edge id; an absent value or the null
 * marker reads as unknown.  Compiled in cypher_exec_agg.c, read by the
 * level-by-level walk and its path emitter. */
#define W126_TERMS_MAX 4
typedef struct W126NativePred
{
    int          n;
    const int64 *eids[W126_TERMS_MAX];
    const int64 *vals[W126_TERMS_MAX];
    int64        len[W126_TERMS_MAX];
    int          op[W126_TERMS_MAX];
    int64        cmp[W126_TERMS_MAX];
} W126NativePred;
bool    w126_compile_pred(CypherAstNode *expr, const char *xvar, int16 etype_id,
                          W126NativePred *np);

/* The same with the type as (ptr, len) -- no C string needed -- and the
 * finished datum placed in result_cxt (NULL: the current context). */
Datum   cypher_build_edge_jsonb_n(int64 edge_id, int64 from_node, int64 to_node,
                                  const char *edge_type, int type_len,
                                  Datum properties, bool props_null,
                                  MemoryContext result_cxt);
/* Wrap a list of [node, rel, node, ...] elements as a Cypher path JSONB.
 * Result is {"_path": [...]} so the runner / functions can distinguish
 * a path from a literal list of mixed nodes and relationships. */
Datum   cypher_make_path_jsonb(Datum *elements, int count);

/* ============================================================================
 * Built-in Functions (cypher_func.c)
 * ============================================================================ */

void    cypher_set_window_context(CypherExecContext *ctx);
CypherExecContext *cypher_get_window_context(void);
void    cypher_in_list_memo_reset(void);
void    cypher_pattern_comp_memo_reset(void);
void    cypher_set_current_func_context(CypherExecContext *ctx);
CypherExecContext *cypher_get_current_func_context(void);
/* A function cypher_call_func reaches by a branch that only calls it, or
 * NULL: a call site may keep it and skip the name walk. */
typedef Datum (*CypherFuncImpl) (Datum *args, bool *arg_nulls, int nargs);
CypherFuncImpl cypher_func_direct(const char *func_name);
/* How many datetime({epochMillis | epochSeconds}) values were built
 * without SQL. */
int64   cypher_epoch_datetimes_direct(void);
/* How many two-hop pattern predicates were answered from the store's runs
 * of one edge type (subq_evaluate). */
int64   cypher_subq_meet_probes(void);
/* How many OPTIONAL MATCH inputs were answered from the lent rows
 * (cypher_exec.c). */
int64   cypher_optional_inputs_reused(void);
Datum   cypher_call_func(const char *func_name, Datum *args, bool *arg_nulls,
                         int nargs, bool distinct);
bool    cypher_func_is_known(const char *name);
/* The CYP_PLAN_OP_* a function of the extension may perform (the function
 * policy, cypher_func.c); 0 for one that writes nothing. */
uint32  cypher_fn_policy_required_ops(Oid fnoid);
/* A procedure CALL's admission: the graph readers a CALL alone may run in a
 * session that only row security or an identity switch confines, then
 * cypher_scope_admit_function (cypher_func.c). */
void    cypher_scope_admit_call(const char *sqlname, const char *cypher_name);
/* Under a scoping setting, refuse a function a procedure CALL or the
 * APOC bridge resolved in the extension's schema, unless the scope admits
 * it (cypher_func.c): `sqlname` the SQL name, `fnoid` the function the
 * bridge resolved or InvalidOid for a CALL, `cypher_name` as written. */
void    cypher_scope_admit_function(const char *sqlname, Oid fnoid,
                                    const char *cypher_name);

/* Temporal arithmetic (cypher_func.c) */
bool    cypher_temporal_is_date(Datum d);
bool    cypher_temporal_is_duration(Datum d);
Datum   cypher_temporal_add(Datum date_val, Datum dur_val);
Datum   cypher_temporal_sub(Datum date_val, Datum dur_val);
Datum   cypher_temporal_duration_add(Datum d1, Datum d2);
Datum   cypher_temporal_duration_mul(Datum dur, Datum num);
Datum   cypher_temporal_duration_div(Datum dur, Datum num);
Datum   cypher_temporal_date_diff(Datum d1, Datum d2);
Datum   cypher_temporal_computed_accessor(Datum temporal, const char *prop);

/* The spatial reference identifiers of the coordinate reference systems
 * Cypher has. */
#define POINT_SRID_CARTESIAN 7203
#define POINT_SRID_CARTESIAN_3D 9157
#define POINT_SRID_WGS84 4326
#define POINT_SRID_WGS84_3D 4979
int cypher_point_srid_by_name(const char *name, int len);
Datum cypher_point_computed_accessor(Datum map, const char *prop);
int     cypher_temporal_int_field(Datum map, const char *field,
                                   int default_val);
int64   cypher_temporal_ymd_to_jdn(int y, int m, int d);
bool    cypher_call_udf(const char *func_name, Datum *args, bool *arg_nulls,
                         int nargs, Datum *result);

/* Pre-computed aggregate kind: dispatch tag set once in cypher_agg_init
 * so the hot per-row cypher_agg_accumulate loop can switch on an int
 * instead of doing 6+ strcmp() calls per row.  The order matches the
 * name tests in cypher_agg_init. */
typedef enum CypherAggKind
{
    CYPHER_AGG_UNKNOWN = 0,
    CYPHER_AGG_COUNT,
    CYPHER_AGG_SUM,
    CYPHER_AGG_AVG,
    CYPHER_AGG_MIN,
    CYPHER_AGG_MAX,
    CYPHER_AGG_STDEV,
    CYPHER_AGG_STDEVP,
    CYPHER_AGG_PERCENTILE_CONT,
    CYPHER_AGG_PERCENTILE_DISC,
    CYPHER_AGG_COLLECT,
    /* apoc.agg.* (APOC parity) */
    CYPHER_AGG_APOC_FIRST,
    CYPHER_AGG_APOC_LAST,
    CYPHER_AGG_APOC_NTH,
    CYPHER_AGG_APOC_SLICE,
    CYPHER_AGG_APOC_MEDIAN,
    CYPHER_AGG_APOC_PRODUCT,
    CYPHER_AGG_APOC_PERCENTILES,
    CYPHER_AGG_APOC_STATISTICS,
    CYPHER_AGG_APOC_MAXITEMS,
    CYPHER_AGG_APOC_MINITEMS
} CypherAggKind;

/* Aggregation state */
typedef struct CypherAggState
{
    const char *func_name;
    CypherAggKind kind;         /* dispatch tag, set in cypher_agg_init */
    int64       count;
    double      sum;
    int64       sum_int;        /* integer sum when all_int is true */
    bool        all_int;        /* true while every accumulated value is int */
    double      min_val;
    double      max_val;
    bool        has_min;
    bool        has_max;
    Datum       min_datum;      /* original JSONB datum for min (type-aware) */
    Datum       max_datum;      /* original JSONB datum for max (type-aware) */
    double      sum_sq;         /* sum of squares for stdev/stdevp */
    double      percentile;     /* percentile value (0.0-1.0) for percentileCont/Disc */
    bool        percentile_set; /* true once percentile param has been captured */
    double     *pct_values;     /* collected doubles for percentile computation */
    int         pct_count;
    int         pct_cap;
    Datum      *collected;
    int         collected_count;
    int         collected_cap;
    /* apoc.agg.* state */
    Datum       first_val;      /* apoc.agg.first */
    bool        has_first;
    Datum       last_val;       /* apoc.agg.last */
    bool        has_last;
    double      prod;           /* apoc.agg.product (float path) */
    int64       prod_int;       /* apoc.agg.product while all_int */
    int64       agg_p1;         /* nth offset / slice from / *Items groupLimit */
    int64       agg_p2;         /* slice length */
    Datum       pct_list;       /* percentiles/statistics percentile list */
    bool        pct_list_set;
    Datum       best_val;       /* maxItems/minItems current best value */
    bool        has_best;
} CypherAggState;

void    cypher_agg_init(CypherAggState *state, const char *func_name);
void    cypher_agg_set_percentile(CypherAggState *state, double pct);
void    cypher_agg_accumulate(CypherAggState *state, Datum val, bool is_null);
Datum   cypher_agg_finalize(CypherAggState *state);

/* ============================================================================
 * Result Set Operations (cypher_exec.c)
 * ============================================================================ */

void            cypher_rs_init(CypherResultSet *rs);
void            cypher_rs_add_row(CypherResultSet *rs, CypherExecRow *row);
void            cypher_rs_reserve(CypherResultSet *rs, uint64 n);
void            cypher_rs_shrink(CypherResultSet *rs, int n);
CypherExecRow   cypher_row_copy(CypherExecRow *src);
/* Copy src to a new row but skip deep-copying slots whose index is in
 * `skip_slots[]` (caller will overwrite those slots immediately).
 * skip_count <= 4 (small fixed array — typical: edge_slot + dst_slot).
 * Slots in skip_slots are left NULL/zero; caller must write them. */
CypherExecRow   cypher_row_copy_skip(CypherExecRow *src,
                                     const int *skip_slots, int skip_count);
void            cypher_row_init(CypherExecRow *row, int slot_count);

/* ============================================================================
 * Hash entry for Expand: maps src_id -> array of input row indices.
 * Used by exec_expand in cypher_exec_traverse.c and try_multihop_collapse.
 * ============================================================================ */

typedef struct SrcIdHashEntry {
    int64   src_id;         /* hash key - must be first field */
    int    *row_indices;
    int     count;
    int     capacity;
    int32   csr_idx;        /* The source's position in the base's node
                             * array, when the entry was seeded from a
                             * VarExpand's frontier (the level-by-level
                             * walk already holds it); read only by a chain
                             * of Expands run as one store walk -- other
                             * seeding sites leave it unset. */
    int     sample_emitted; /* Number of neighbors emitted for this source.
                             * Used by per-source sample_limit. */
} SrcIdHashEntry;

/* ============================================================================
 * Utility functions shared between exec files
 * ============================================================================ */

void    validate_no_null_properties(Datum props_datum, const char *operation);
Datum   strip_null_properties(Datum props_datum);
Datum   strip_null_properties_keys(Datum props_datum, List **null_keys);

/* ============================================================================
 * Plan Executor (cypher_exec.c)
 * ============================================================================ */

CypherResultSet *cypher_exec_plan(CypherPlanNode *plan,
                                  CypherExecContext *ctx);

/* The reserved namespace of the parameters the literal normalizer puts in
 * place of a statement's literals (`$_pdb_lit_N`). */
#define PDB_LIT_PARAM_PREFIX  "_pdb_lit_"

/* Run a statement's plan: refuse it when plexaridb.allowed_operations
 * does not allow its writes, then execute it with its parameters (the
 * literal values included) installed for the SQL emitters, restoring
 * what was installed before, on error too.  Every entry point that
 * builds a context for a plan executes it through this, never through
 * cypher_exec_plan directly. */
CypherResultSet *cypher_exec_statement(CypherPlanNode *plan,
                                       CypherExecContext *ctx);

/* The graph the running Cypher statement reads and writes: its USE, or the
 * session's plexaridb.current_graph; outside a statement, the session's.
 * pdb_statement_graph_id() for SQL. */
int cypher_statement_graph_id(void);

/* Build an execution context: every field zeroed, the given ones set,
 * and the session's scope read from the settings into the SCOPE fields
 * (raising on a setting it cannot parse).  The only way a context is
 * made. */
void cypher_exec_context_init(CypherExecContext *ctx, CypherVarTable *vars,
                              MemoryContext exec_ctx, Datum params,
                              bool params_null, bool profiling);

/*
 * What running a plan changes in the context and in the executor's
 * statics, each of which the plan's normal exit leaves as it found it.
 * Code that catches an error and carries on (a CALL IN TRANSACTIONS
 * batch) saves it first and, after the error, restores it: the unwound
 * frames never reached their restores.  cypher_exec_keep closes a save
 * whose work completed.  scripts/check-exec-restore.sh holds every
 * NOT_SCOPE field of CypherExecContext to this record or to the list of
 * fields that live for the whole statement.
 */
typedef struct CypherExecSaved
{
    CypherVarTable *vars;
    CypherResultSet *foreach_feed_rs;
    CypherPlanProfile *profile_current;
    int             graph_id;               /* a USE in the work */
    CypherMutationCounters counters;
    CypherDeletedMark deleted;
    CypherAstNode  *agg_override_node;
    Datum           agg_override_result;
    CypherAstNode **agg_override_nodes;
    Datum          *agg_override_results;
    int             agg_override_count;
    CypherAstNode  *pending_skip_expr;
    int             precomputed_skip;
    bool            has_precomputed_skip;
    CypherAstNode  *pending_limit_expr;
    int             precomputed_limit;
    bool            has_precomputed_limit;
    void           *edge_quant_applied_child;
    void           *count_dst_vexp;
    HTAB           *count_dst_set;
    int             plan_depth;
    int64           acl_filtered_count;
    const struct CypherPlanExpand *acl_audit_top;
    int             written_node_count;
    int             written_edge_count;
    int             created_edge_count;
    struct GsVisibility *visibility;
    bool            visibility_tried;
    int64           scope_exempt_node;
    int64           scope_exempt_edge;
    int64           window_row_number;
    int64           window_rank;
    int64           window_dense_rank;
    bool            window_active;
    int             error_stack_depth;
    bool            check_deleted_access;
    const struct CypherPlanExpand *expand_stub_child;
    const struct CypherPlanExpand *expand_stub_self;
    const struct CypherPlanExpand *expand_stub_ran;
    const struct CypherPlanNode *lent_node;
    struct CypherResultSet *lent_rs;
    struct ScanAnchorBatch *anchor_batch;
    const struct CypherPlanSetProp *merge_fold_top;
    int64           merge_folded_node;
    bool           *merge_folded_rows;
    int             merge_folded_nrows;
    int             written_mark;           /* the written set's journal */
    /* the executor's statics */
    CypherExecContext *window_ctx;
    CypherExecContext *func_ctx;
} CypherExecSaved;

void cypher_exec_save(CypherExecContext *ctx, CypherExecSaved *s);
void cypher_exec_restore(CypherExecContext *ctx, const CypherExecSaved *s);
void cypher_exec_keep(CypherExecContext *ctx, const CypherExecSaved *s);

/* The session's scope as text, and its hash, as cypher_exec_context_init
 * stores them, for keying a cache before a context exists.  A cache
 * compares the text on a hit; the hash is only a quick test. */
char *cypher_exec_scope_key(uint64 *hash);
uint64 cypher_exec_scope_fingerprint(void);
struct GsVisibility *cypher_exec_visibility(CypherExecContext *ctx);

/* Refuse a plan whose operations plexaridb.allowed_operations does not
 * allow.  cypher_exec_statement runs it for every statement; a subquery
 * body planned while its statement runs is checked with it before it
 * executes. */
void cypher_check_allowed_operations(CypherPlanNode *plan);

/* plexaridb.allowed_operations parsed: false when unset (nothing is
 * restricted), else true with the CYP_PLAN_OP_* bits it allows. */
bool cypher_allowed_operations(uint32 *allowed);
bool cypher_parse_allowed_operations(const char *setting, const char *value,
                                     uint32 *allowed_out);

/* The statement's scope, read from the SCOPE fields: whether any scoping
 * setting is set (a tier that reads the store, or composes SQL without
 * the scope builder, declines then), and whether every tier but the
 * row-at-a-time SQL path must decline (the block and error traversal
 * modes with a predicate set). */
bool cypher_exec_scope_active(const CypherExecContext *ctx);
const struct CypherPlanNode *cypher_exec_running_plan(void);
bool cypher_exec_scope_row_path_only(const CypherExecContext *ctx);
bool cypher_exec_scope_tenant_only(const CypherExecContext *ctx);
const char *cypher_exec_scope_tenant_now(void);
bool cypher_exec_scope_labels_admit(const CypherExecContext *ctx,
                                    const char *const *labels, int n);
bool cypher_exec_scope_type_admits(const CypherExecContext *ctx, const char *type);
bool cypher_exec_scope_custom_predicate(const CypherExecContext *ctx);
bool cypher_exec_scope_edge_predicate(const CypherExecContext *ctx);
void cypher_scope_written_node(CypherExecContext *ctx, int64 id);
void cypher_scope_written_edge(CypherExecContext *ctx, int64 id, bool created);
void cypher_scope_check_written(CypherExecContext *ctx);
bool cypher_exec_scope_audited(const CypherExecContext *ctx);

/* Whether any scoping setting is set, read from the settings: for a
 * function that runs without a statement's context. */
bool cypher_exec_scope_settings_set(void);

/* The scope in force for the Cypher statement running now, for
 * the graph store's gates (defined in graph_store.c): cypher_exec_statement
 * sets it from the statement's context and restores it. */
extern bool pdb_cypher_scope_in_force;

/* Raise if a scope is set: for a tier reached only behind a gate that
 * declines under one. */
void cypher_scope_assert_declined_at(const CypherExecContext *ctx,
                                     const char *caller);
#define cypher_scope_assert_declined(ctx) \
    cypher_scope_assert_declined_at((ctx), __func__)

#endif /* CYPHER_EXEC_H */
