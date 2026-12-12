/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_exec_helpers.h - Shared SQL-building helpers for Cypher execution
 *
 * Declares filter, ACL, label, and WHERE clause building functions
 * used across cypher_exec.c, cypher_exec_traverse.c, and cypher_exec_mutate.c.
 */

#ifndef CYPHER_EXEC_HELPERS_H
#define CYPHER_EXEC_HELPERS_H

#include "cypher_exec.h"
#include "utils/numeric.h"

/* ============================================================================
 * Array literals built from keys
 * ============================================================================ */

char *jsonb_path_literal(const char *const *keys, int nkeys);

/* A float literal as SQL: '<the stored text>'::numeric. */
void cypher_append_sql_float(StringInfo sql, double v);
/* An integer literal, or a float literal holding an integer in int64's
 * range, as that integer: the literals `=` finds equal to an int64. */
bool cypher_literal_exact_int64(const CypherAstNode *n, int64 *out);
bool cypher_numeric_exact_int64(Numeric num, int64 *out);

/* ============================================================================
 * Edge Type Filter Helpers
 * ============================================================================ */

void append_edge_type_filter(StringInfo sql, const char *alias,
                             char **edge_types, int edge_type_count);
void append_edge_type_cond(StringInfo sql, const char *alias,
                           char **edge_types, int edge_type_count);

/* ============================================================================
 * Node Label Filter Helpers
 * ============================================================================ */

bool csv_contains_label(const char *csv, const char *label);
void append_label_filter(StringInfo sql, const char *col_expr,
                         char **labels, int label_count);

/* The label predicate's bytes are decided in these, and nowhere else: array
 * containment on the node's column, which pdb_nodes_labels serves from the
 * store's label-keyed section.  Containment (@>) is ALL-of and overlap (&&)
 * is ANY-of: they stay separate deliberately.  The block comment above
 * append_label_filter_sql in cypher_exec_helpers.c says more. */
void append_label_cont_and(StringInfo sql, const char *col_expr,
                           const char *quoted_label);
void append_label_cont_and_alias(StringInfo sql, const char *alias,
                                 const char *quoted_label);
void append_label_cont_bare_q(StringInfo sql, const char *col_expr,
                              const char *quoted_label);
void append_label_cont_and_nocast(StringInfo sql, const char *col_expr,
                                  const char *quoted_label);
void append_label_cont_bare(StringInfo sql, const char *col_expr,
                            char **labels, int label_count);
void append_label_cont_and_list(StringInfo sql, const char *col_expr,
                                char **labels, int label_count);
void append_label_cont_not(StringInfo sql, const char *col_expr,
                           const char *quoted_label);
void append_label_overlap(StringInfo sql, const char *col_expr,
                          char **labels, int label_count);
void append_node_pattern_labels_sql(StringInfo sql, const char *alias,
                                    const CypherAstNodePattern *np);

/* ============================================================================
 * The statement's scope as SQL (cypher_exec_helpers.c has the contract)
 * ============================================================================ */

/* A read whose values are all parameters, run by a plan kept for the
 * session under the statement's text. */
int cypher_kept_point_read(const char *sql, int nargs, Oid *types, Datum *vals);
int64 cypher_kept_point_read_count(void);

/* The graph membership and the statement's scope on a whole pdb_nodes or
 * pdb_edges row under `alias`. */
void cypher_scope_clause(StringInfo buf, const char *alias,
                         PdbScopeKind kind, CypherExecContext *ctx);
/* The same on an alias that exposes the id and the membership column
 * only (a derived table): a primary-key probe of the base row. */
void cypher_scope_clause_by_id(StringInfo buf, const char *alias,
                               PdbScopeKind kind, CypherExecContext *ctx);
/* Must a hop's SQL join the relationship's far end for its membership
 * even when nothing else names that end?  True unless the junction fast
 * path proves every row is in the default graph (cypher_exec_helpers.c). */
bool cypher_hop_end_join_required(void);
/* cypher_scope_clause with the membership of `graph_id` in place of the
 * statement's graph: a catalog listing asks which graphs hold a row the
 * statement sees. */
void cypher_scope_clause_in_graph(StringInfo buf, const char *alias,
                                  PdbScopeKind kind, int graph_id,
                                  CypherExecContext *ctx);
/* The statement's scope alone on a whole row, for a statement that handles
 * the graph membership itself. */
void cypher_scope_filter(StringInfo buf, const char *alias,
                         PdbScopeKind kind, CypherExecContext *ctx);
/* " AND EXISTS (...)": the node an id expression names is visible. */
void cypher_scope_node_id_visible(StringInfo buf, const char *id_expr,
                                  CypherExecContext *ctx);
/* For the audit of an audited walk: the step's relationship has an
 * allowed type and its far end an allowed label (cypher_scope_lists_admit);
 * a predicate hides the step (cypher_scope_predicates_fail). */
void cypher_scope_lists_admit(StringInfo buf, const char *edge_alias,
                              const char *node_alias, CypherExecContext *ctx);
void cypher_scope_predicates_fail(StringInfo buf, const char *edge_alias,
                                  const char *node_alias, CypherExecContext *ctx);
/* One fixed step of a pattern, for the traversal audit: from the node named
 * src_var to the one named dst_var (NULL: a far end no other step leaves),
 * in `direction`, of the listed types (none: any). */
typedef struct CypherAuditHop
{
    CypherRelDir direction;
    char      **edge_types;
    int         edge_type_count;
    const char *src_var;
    const char *dst_var;
} CypherAuditHop;
/* The audit of a pattern's fixed steps under an audited scope
 * (cypher_exec_scope_audited), outward from the nodes each start variable
 * names (cypher_exec_traverse.c). */
void cypher_acl_audit_pattern(CypherExecContext *ctx,
                              const CypherAuditHop *hops, int nhops,
                              const char *const *start_vars,
                              const int64 *const *start_ids,
                              const int *start_counts, int nstart_vars);
/* Do a node's labels satisfy the label list?  A boolean SQL expression. */
void cypher_scope_labels_admit_sql(StringInfo buf, const char *col,
                                   CypherExecContext *ctx);
/* The membership alone under any scope, for a statement that must see the
 * rows the scope hides (a lock before a scoped read; a check refusing a
 * write). */
void cypher_scope_membership(StringInfo buf, const char *alias,
                             PdbScopeKind kind, CypherExecContext *ctx);
/* The membership only, for a tier that declines under any scope, and for
 * a prepared plan; each raises if a scope is in force. */
void cypher_scope_clause_declined_at(StringInfo buf, const char *alias,
                                     PdbScopeKind kind, CypherExecContext *ctx,
                                     const char *caller);
void cypher_scope_clause_param_at(StringInfo buf, const char *alias,
                                  PdbScopeKind kind, const char *gid_expr,
                                  CypherExecContext *ctx, const char *caller);
#define cypher_scope_clause_declined(buf, alias, kind, ctx) \
    cypher_scope_clause_declined_at((buf), (alias), (kind), (ctx), __func__)
#define cypher_scope_clause_param(buf, alias, kind, gid_expr, ctx) \
    cypher_scope_clause_param_at((buf), (alias), (kind), (gid_expr), (ctx), __func__)

/* ============================================================================
 * Row slot management
 * ============================================================================ */

void row_ensure_slots(CypherExecRow *row, int needed);

/* ============================================================================
 * Inline property and WHERE clause SQL builders
 * ============================================================================ */

void append_inline_props_sql(StringInfo sql, const char *node_alias,
                             CypherAstNode *inline_props,
                             int slot_count, CypherExecContext *ctx);
/* The inline-props filter evaluated on a given row (a pattern
 * comprehension's outer row); a null value matches nothing. */
void append_inline_props_sql_row(StringInfo sql, const char *node_alias,
                                 CypherAstNode *inline_props,
                                 CypherExecRow *row, CypherExecContext *ctx);
void append_inline_props_containment(StringInfo sql, const char *node_alias,
                                     CypherAstNode *inline_props, int slot_count,
                                     CypherExecContext *ctx);
/* Emit SQL for a JSONB inline-prop literal on a node alias.
 * Special-cases integer "id" keys to alias.node_id = N for primary-key pushdown.
 * Other keys go through the standard properties @> jsonb containment path. */
void append_jsonb_inline_filter(StringInfo sql, const char *node_alias,
                                Jsonb *jb);
char *escape_like_meta(const char *val);
/* The exact comparison of a property with a literal: kind 'n' numeric
 * (valtxt the numeric text), 's' string, 'b' boolean ("true"/"false");
 * op EQ, NEQ, LT, GT, LTE or GTE.  Cross-type values never compare. */
/* The canonical key of a value -- grouping's, DISTINCT's and every
 * row-set operator's equivalence: the string '9' and the number 9 apart,
 * 9 and 9.0 one value (at any depth of a list or map), a node or
 * relationship by identity.  Appends nothing for a null. */
void cypher_value_canonical_key(StringInfo key_str, Datum v);

/* Appends " AND <range>" for a geospatial pre-filter (cypher_plan.h,
 * CypherSpatialBox), reading the node's properties through alias: the alias
 * the caller's SQL gives that node's pdb_nodes row. */
struct CypherSpatialBox;
void cypher_append_spatial_box_sql(StringInfo sql, const char *alias,
                                   const struct CypherSpatialBox *box);

void append_exact_prop_cmp_sql(StringInfo sql, const char *alias,
                               const char *prop, CypherBinOp op, char kind,
                               const char *valtxt);
/* The same comparator's equality with the value a parameter: $paramno, a
 * text cast as the literal is (kind 'n', 's' or 'b'). */
void append_exact_prop_eq_param_sql(StringInfo sql, const char *alias,
                                    const char *prop, char kind, int paramno);
void append_pushed_where_sql(StringInfo sql, const char *alias,
                             CypherAstNode *expr);
/* Resolve a `pdb_sql($param)` argument to its SQL text, read from the
 * statement's parameters (the caller's own and those the literal
 * normalizer extracted).  Raises an error when the parameter is missing
 * or not a string, so the caller sees why instead of getting a silently
 * unfiltered result. */
const char *resolve_pdb_sql_param(const char *param_name);
/* A pdb_sql(...) marker's text to inline, checked in the session's mode
 * (cypher_sql_text.c); the caller places it inside parentheses. */
const char *cypher_raw_sql_text(const char *literal, const char *param_name);
/* How a pdb_sql() text is checked: OPEN -- one SELECT that stays inside
 * its parentheses; SCOPED (a restricted session, plexaridb.allowed_operations
 * among its settings) -- also writes nothing and reads nothing past the
 * session's scope. */
typedef enum CypherSqlTextMode
{
    CYPHER_SQL_TEXT_OPEN,
    CYPHER_SQL_TEXT_SCOPED
} CypherSqlTextMode;
const char *cypher_sql_text_checked(const char *text, CypherSqlTextMode mode);
bool resolve_param_value(CypherAstNode *node, JsonbValue *out_v);

/* An inline map's list and map values compare by equality, never by
 * containment (cypher_exec_helpers.c). */
bool jsonb_value_holds_null(const JsonbValue *v);
void append_inline_container_eq_sql(StringInfo sql, const char *prefix,
                                    Jsonb *map);
bool inline_containers_equal(Jsonb *map, JsonbContainer *props);
void append_or_branch_gin(StringInfo sql, const char *alias,
                          CypherAstNode *expr);
/* CompositeEqEntry for collect_eq_conditions */
typedef struct CompositeEqEntry
{
    const char *prop_name;
    CypherAstNode *value_node;
} CompositeEqEntry;
int  collect_eq_conditions(CypherAstNode *expr,
                           CompositeEqEntry *eq_out, int max_eq,
                           CypherAstNode **remaining, int max_rem, int *rem_count);
void append_composite_where_sql(StringInfo sql, const char *alias,
                                CypherAstNode *expr);
/* ctx-carrying variants -- resolve UNWIND/WITH-bound RHS values
 * against the current feed row at SQL-build time (NULL ctx == the
 * plain forms). */
void append_pushed_where_sql_ex(StringInfo sql, const char *alias,
                                CypherAstNode *expr,
                                CypherExecContext *ctx);
void append_composite_where_sql_ex(StringInfo sql, const char *alias,
                                   CypherAstNode *expr,
                                   CypherExecContext *ctx);
extern void append_composite_where_sql_row(StringInfo sql, const char *alias,
                                           CypherAstNode *expr, CypherExecContext *ctx,
                                           CypherExecRow *row);
/* Label-filter variant: the same predicates without the GIN containment
 * (*neq = equality count); and the inline map's scalar values as ->>
 * conjuncts (false when a value cannot be rendered that way). */
void append_composite_where_sql_lf(StringInfo sql, const char *alias,
                                   CypherAstNode *expr, CypherExecContext *ctx,
                                   int *neq);
bool append_jsonb_inline_extract_filter(StringInfo sql, const char *alias,
                                        Jsonb *jb, int *neq);

/* Anti-join NOT EXISTS SQL generation */
void append_anti_join_sql(StringInfo sql, const char *node_col,
                          CypherExecContext *ctx,
                          char **edge_types, int edge_type_count,
                          CypherRelDir direction,
                          char **dst_labels, int dst_label_count);
void append_scan_anti_joins(StringInfo sql, CypherPlanScanNodes *scan,
                            const char *node_col, CypherExecContext *ctx);
void append_expand_anti_joins(StringInfo sql, CypherPlanExpand *exp,
                              const char *node_col, CypherExecContext *ctx);
bool cypher_scan_keeps_label(const CypherPlanScanNodes *scan);
void append_scan_id_subquery(StringInfo sql, const CypherPlanScanNodes *scan,
                             const char *id_col);

/* ============================================================================
 * Split-file executor declarations
 *
 * These exec_ functions are defined in their respective split files
 * and called from the main dispatcher in cypher_exec.c.
 * ============================================================================ */

/* cypher_exec_traverse.c */
bool fused_csr_topology_eligible(void);
/* The prepared plans kept for the SQL that the store-reading Expand forms
 * run, with their source node ids bound as $1 (an int8[]). */
SPIPlanPtr csr_topo_plan(const char *text, int nsources, bool uncacheable);
Datum id_list_to_array(const char *list, int *count_out);
bool fused_csr_edges_eligible(void);    /* a path that reads only edges */
/* The same two gates for a path that handles the touched nodes of the
 * delta view itself (the endpoints of every edge the delta adds or
 * deletes), reading them through the view or giving up before it reads
 * one's run from the base.  These pass while the delta holds edge
 * changes, but not while a build's segments are pending or the delta's
 * buffer was dropped. */
bool fused_csr_edges_overlayable(void);
bool fused_csr_topology_overlayable(void);
/* The delta view's touched nodes (written, relabelled, or a covered
 * property changed) as sorted positions in the base's node array.  A walk
 * that reads the base's arrays after a node write committed checks each
 * node it reaches against this set and gives up on a touched one.  False
 * when the set exceeds its cap (the caller declines); *idx_out is NULL
 * when nothing is touched.  Defined in cypher_exec_traverse.c. */
bool native_touched_load(int32 **idx_out, int32 *n_out);
/* The view's nodes touched by edge changes, the same way (both ends of
 * every visible edge insert or delete); empty when the delta holds no
 * edge change. */
bool native_etouched_load(int32 **idx_out, int32 *n_out);

/* Is the node at this base position in the sorted touched set? */
static inline bool
native_arr_touched(const int32 *idx, int32 n, int32 ni)
{
    int32 lo = 0, hi = n - 1;

    while (lo <= hi)
    {
        int32 mid = lo + (hi - lo) / 2;

        if (idx[mid] == ni)
            return true;
        if (idx[mid] < ni)
            lo = mid + 1;
        else
            hi = mid - 1;
    }
    return false;
}
/* True when a chain of Expands under a Sort and LIMIT can run as one walk
 * of the store that keeps only the top k rows by a key the store holds.
 * The Sort-and-LIMIT tier then declines that shape so the chain's own
 * store walk takes it.  Defined in cypher_exec_traverse.c. */
bool native_bounded_chain_precheck(CypherPlanExpand *exp,
                                   CypherExecContext *ctx);
/* A VarExpand's frontier (the nodes it reaches) as node ids, for a chain
 * of Expands above it to start from.  The chain's store walk and the
 * Sort-and-LIMIT tier share these.  Defined in cypher_exec_traverse.c. */
bool native_frontier_fusable_chain(CypherPlanExpand **chain, int chain_len,
                                   CypherPlanVarExpand *vexp,
                                   CypherExecContext *ctx, void **handle_out);
bool native_frontier_collect(void *handle, CypherPlanVarExpand *vexp,
                             CypherResultSet *child_rs, CypherExecContext *ctx,
                             int64 **ids_out, int **rows_out, int *n_out, int32 **idx_out);
void graph_store_record_native_frontier(void);
void native_backfill_var_props(CypherResultSet *rs, CypherPlanExpand *exp,
                               CypherExecContext *ctx);
/* True when no committed change to a hot property (one whose values the
 * base keeps in a column, registered with pdb_store_register_hot_property)
 * has happened since the loaded base was built, so a fast path may read
 * property values from the base.  Costs one SPI read. */
bool native_hot_epoch_fresh(void);

/* Resolve an inline {id: N}, a test of the `id` property and not of the
 * node id, from the base's column for a hot property `id`.  On true,
 * *ids_out and *n_out hold every node id of the label's type whose id
 * property equals probe (possibly none).  False when the answer cannot be
 * proved: the property has no clean int64 column (the build met a value
 * that is not exactly an int64, or it is not registered), the label does
 * not map to one node type, too many nodes are touched, the probe is the
 * column's null marker, or plexaridb.scan_hot_id_probe is off.  The
 * caller then keeps the JSONB
 * containment test, which a GIN index serves. */
bool pdb_hot_id_probe_resolve(const char *label, int64 probe,
                              int64 **ids_out, int *n_out);
/* The same over the nodes of every graph when any_graph: for SQL that tests
 * a named graph's membership itself (pdb_ctx_store_narrows_named), never
 * for a reader that takes the ids as its answer. */
bool pdb_hot_id_probe_resolve_ex(const char *label, int64 probe, bool any_graph,
                                 int64 **ids_out, int *n_out);

/* append_jsonb_inline_filter with the map's `id` PROPERTY test optionally
 * answered by the probe: id_resolved makes it `node_id IN (resolved_ids)`
 * (the nodes the store found holding the property; no rows when none), the
 * rest of the map a containment.  The map's value is never a node id. */
void append_jsonb_inline_filter_ex(StringInfo sql, const char *node_alias,
                                   Jsonb *jb, const int64 *resolved_ids,
                                   int nresolved, bool id_resolved);

/* The integer an inline map holds under its `id` property (an integral
 * value only): the value pdb_hot_id_probe_resolve looks up. */
bool inline_map_id_value(Datum props, int64 *out);

/* True when the inline map is exactly {id: <integer>} (inline_map_id_value's
 * rule), the integer into *id. */
bool jsonb_inline_is_only_int_id(Jsonb *jb, int64 *id);

/* The one node a scan's inline {id: N} names by its `id` property,
 * resolved by pdb_hot_id_probe_resolve; false when it is not exactly one
 * node (the tier declines). */
bool scan_inline_id_node(CypherPlanScanNodes *scan, CypherExecContext *ctx,
                         int64 *node_id);

/* May this execution read the store UNSCOPED?  ctx->graph_id may be
 * unresolved (< 0) on paths that never needed it; resolve lazily the way
 * native_ctx_static_ok does.  The store-serving tiers gate on this, and
 * they emit no scope clause, so the answer is yes only where
 * pdb_scope_clause would emit nothing: the default graph of a
 * SINGLE-graph catalog.  The store is one all-edges file per database
 * (every graph's edges, per-entry membership), so `gid == 1` alone proves
 * nothing -- in a multi-graph catalog the default graph is a projection,
 * and these tiers must decline so the SQL emitters (scoped) serve the
 * query.  This is the same rule gs_read_scope applies to pick ALL mode;
 * keep the two in step.  The store applies none of the engine's scoping
 * settings either, so while one is set the answer is no as well. */
/* The graph this execution reads, resolved as pdb_ctx_default_graph does.  A
 * path that narrows SQL carrying its own scope clause (a constraint's keys)
 * needs only the default graph, not the single-graph catalog the store's
 * unscoped tiers need. */
static inline int
pdb_ctx_graph(CypherExecContext *ctx)
{
    return ctx->graph_id >= 0 ? ctx->graph_id : get_current_graph_id();
}

static inline bool
pdb_ctx_default_graph(CypherExecContext *ctx)
{
    int gid = ctx->graph_id;

    if (cypher_exec_scope_active(ctx))
        return false;
    if (gid < 0)
        gid = get_current_graph_id();
    return gid == 1 && pdb_use_junction_fastpath();
}

/* May the store's ids narrow SQL that carries its own scope clause and keeps
 * its predicate as the check?  The ids then need only be a superset of the
 * default graph's matching nodes under the snapshot, so a single-graph
 * catalog is not required, as it is of a tier that emits no scope clause
 * (pdb_ctx_default_graph).  What is required: the execution reads the
 * default graph, and no statement scope is active and row security does
 * not restrict the session, since the store applies neither.
 *
 * The ids are a superset whatever the catalog holds.  The base holds the
 * nodes of every graph, each with its default-graph bit; the store's reader
 * leaves out an untouched node whose bit was off when the build read it,
 * and a build folds in only the changes every live snapshot sees, so a
 * node whose membership or value some snapshot sees differently stays a
 * touched node; the reader returns a touched node that holds the value
 * without asking its membership.
 *
 * This is weaker than the test a tier needs, on purpose: it does not ask
 * for a single-graph catalog, a tenant or a restricted session, because
 * the SQL it narrows applies those itself.  It is not a test for a reader
 * that returns the store's rows as its answer. */
static inline bool
pdb_ctx_store_narrows(CypherExecContext *ctx)
{
    if (pdb_ctx_default_graph(ctx))
        return true;
    if (cypher_exec_scope_active(ctx) || pdb_ctx_graph(ctx) != 1)
        return false;
    return !pdb_row_security_restricts();
}

/* The same question inside a named graph.  The store keeps no named graph's
 * membership, so its reader is asked for the nodes holding the value in
 * every graph (its any_graph argument): a superset of the named graph's
 * matching nodes, which the SQL narrows by its own scope clause, a test of
 * the graph's membership rows under the statement's snapshot.  Not for an
 * external graph, whose nodes are not rows of the node table, nor beside
 * an external default graph, nor under a statement scope or row security.  The keys of a uniqueness constraint are
 * the default graph's and never answer here: where the store declines, the
 * statement runs its scoped SQL alone.  Like pdb_ctx_store_narrows, not a
 * test for a reader that returns the store's rows as its answer. */
static inline bool
pdb_ctx_store_narrows_named(CypherExecContext *ctx)
{
    if (pdb_ctx_graph(ctx) == 1 || cypher_exec_scope_active(ctx) ||
        pdb_external_graph(pdb_ctx_graph(ctx)) || pdb_external_graph(1))
        return false;
    return !pdb_row_security_restricts();
}

/* The store's value-sorted pairs: an equality on a registered key of the
 * label's type, in the inline properties or the WHERE, resolves to node
 * ids at emission and narrows the row set as " AND <id_expr> IN
 * (...)" (" AND false" for no match), and again on id_expr2 when given
 * (a join's other side); the predicate stays in the SQL as the check.
 * Where the store declines, a uniqueness constraint's keys of that one
 * property answer when they are known whole (pdb_graph_constraints_key_nodes).
 * Returns false when nothing resolved.  The _ex form asks the store only
 * when store_ok (pdb_ctx_store_narrows, or pdb_ctx_default_graph for a
 * caller whose SQL has no scope clause) and plexaridb.scan_key_pairs is on,
 * and keeps the inline map's keys off the constraint's keys when map_keys
 * is false; the keys need only the default graph, since the SQL they narrow
 * carries its own scope clause.  With any_graph (pdb_ctx_store_narrows_named
 * and nothing else) the store is asked for the nodes of every graph and the
 * constraint's keys are not asked at all. */
bool scan_pairs_resolve_append(StringInfo sql, const char *id_expr, const char *id_expr2,
                               const char *label, Datum inline_props, CypherAstNode *where);
bool scan_pairs_resolve_append_ex(StringInfo sql, const char *id_expr, const char *id_expr2,
                                  const char *label, Datum inline_props, CypherAstNode *where,
                                  bool store_ok, bool map_keys, bool any_graph);
/* The inline map's answer of scan_pairs_resolve_append_ex (map_keys true,
 * no WHERE) as a list: the first key that resolves, *ids palloc'd (NULL and
 * *n 0 for no node).  False when nothing resolved. */
bool scan_pairs_resolve_ids(const char *label, Datum inline_props, bool store_ok,
                            bool any_graph, int64 **ids, int *n);

/* count(DISTINCT dst) over a VarExpand that a level-by-level walk of the
 * store serves: the answer is the size of the walk's frontier, with no
 * rows built.  False when the shape does not qualify and the rows must be
 * built and counted. */
bool native_frontier_count(CypherPlanVarExpand *vexp, CypherResultSet *child_rs,
                           CypherExecContext *ctx, int64 *count_out);
CypherResultSet *exec_expand(CypherPlanExpand *exp, CypherExecContext *ctx);
CypherResultSet *exec_var_expand(CypherPlanVarExpand *vexp, CypherExecContext *ctx);

/* cypher_exec_agg.c */
CypherResultSet *exec_aggregate(CypherPlanAggregate *agg, CypherExecContext *ctx);
CypherResultSet *try_count_call_pushdown(CypherPlanAggregate *agg, CypherExecContext *ctx);
bool exec_is_agg_func_name(const char *name);
/* Every aggregate call inside expr (expr itself when it is one), in walk
 * order, up to cap, through the shared expression walk
 * (cypher_ast_expr_children); *count counts them, capped at cap. */
void cypher_find_aggregates(CypherAstNode *expr, CypherAstFuncCall **out,
                            int *count, int cap);

/* cypher_exec_mutate.c */
CypherResultSet *exec_create_node(CypherPlanCreateNode *cn, CypherExecContext *ctx);
CypherResultSet *exec_create_edge(CypherPlanCreateEdge *ce, CypherExecContext *ctx);
CypherResultSet *apply_create_node_to_rs(CypherPlanCreateNode *cn,
                                          CypherExecContext *ctx,
                                          CypherResultSet *child_rs);
CypherResultSet *apply_create_edge_to_rs(CypherPlanCreateEdge *ce,
                                          CypherExecContext *ctx,
                                          CypherResultSet *child_rs);
CypherResultSet *exec_delete(CypherPlanDelete *del, CypherExecContext *ctx);
CypherResultSet *exec_set_property(CypherPlanSetProp *sp, CypherExecContext *ctx);
CypherResultSet *exec_set_labels(CypherPlanSetLabels *sl, CypherExecContext *ctx);
CypherResultSet *exec_remove_property(CypherPlanRemoveProp *rp, CypherExecContext *ctx);
CypherResultSet *exec_remove_labels(CypherPlanRemoveLabels *rl, CypherExecContext *ctx);
CypherResultSet *exec_merge_node(CypherPlanMergeNode *mn, CypherExecContext *ctx);


/* The top-k shape of the Expand tier that reads the store's topology:
 * which sort keys the store can serve and what bound a WHERE or a value
 * gives (cypher_exec_helpers.c). */
extern bool topk_key_servable(const char *type_name, int dir, const char *key);
extern bool topk_bound_value(CypherAstNode *n, CypherExecContext *ctx, int64 *v);
extern bool topk_bound_from_where(CypherAstNode *w, const char *dst_var, const char *key,
                                  bool descending, CypherExecContext *ctx, int64 *bound);

/* Relationship uniqueness against the hops below a fast path's hop
 * (cypher_exec_helpers.c). */
extern int clause_hops_below(CypherPlanNode *below, int pattern_seq,
                             CypherPlanNode **out, int cap);
extern bool hops_below_may_share_edge(CypherPlanNode *below, int pattern_seq,
                                      char **types, int ntypes);

/* Refuse a YIELD name no function by the procedure's name returns
 * (cypher_exec.c, through call_function_sql). */
extern void cypher_call_check_yield(const char *procedure_name, const char *shown,
                                    char **items, int count);

#endif /* CYPHER_EXEC_HELPERS_H */
