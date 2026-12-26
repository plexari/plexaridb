/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_planner.c - Query planner for openCypher queries
 *
 * Converts an analyzed AST into a plan tree, then rewrites the tree with
 * the optimizer passes in cypher_optimize_plan and the passes after it.
 * cypher_exec.c executes the tree: each node runs its child to a complete
 * result set and returns its own.
 *
 * Planning strategy:
 *   MATCH (n:Person)-[:KNOWS]->(m) WHERE n.age > 30 RETURN n.name, m.name
 *   becomes:
 *     ProduceResults [n.name, m.name]
 *       Filter [n.age > 30]
 *         Expand [->:KNOWS m]
 *           ScanNodes [n:Person]
 */

#include "postgres.h"

#include "common/int.h"
#include "fmgr.h"
#include "funcapi.h"
#include "miscadmin.h"
#include "executor/spi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "utils/array.h"
#include "catalog/pg_type.h"
#include "lib/stringinfo.h"

#include "cypher_ast.h"
#include "cypher_exec_helpers.h"   /* cypher_find_aggregates */
#include "cypher_plan.h"
#include "plexaridb.h"

#include <math.h>
#include <string.h>
#include <limits.h>
#include <float.h>
#include <math.h>

/* ============================================================================
 * External Declarations
 * ============================================================================ */

/* From cypher_analyze.c */
extern CypherAstNode *cypher_where_projected_to_aliases(CypherAstNode *expr,
                                                        CypherAstReturn *w);
extern bool cypher_analyze(CypherAstNode *ast, CypherVarTable *out_vars,
                           MemoryContext ctx, char **error_msg);
extern void cypher_analyze_set_base_layer(int count);
extern bool expr_is_aggregate(CypherAstNode *expr);

/* From cypher_parser.c */
extern CypherAstNode *cypher_parse(const char *query, int query_len,
                                   MemoryContext ctx, char **error_msg);

/* The settings (GUC variables) that switch optimizer rules on and off,
 * defined in plexaridb_guc.c. */
extern bool plexaridb_opt_predicate_pushdown;
extern bool plexaridb_opt_limit_pushdown;
extern bool plexaridb_opt_sort_pushdown;
extern bool plexaridb_opt_vector_search;
extern bool plexaridb_opt_distinct_pushdown;
extern bool plexaridb_opt_skip_dst_props;
extern bool plexaridb_opt_filter_through_project;
extern bool plexaridb_opt_column_pruning;
extern bool plexaridb_opt_index_aware;
extern bool plexaridb_opt_selectivity_aware;
extern bool plexaridb_opt_dead_variable_elim;
extern bool plexaridb_opt_cartesian_reorder;
extern bool plexaridb_opt_path_inversion;      /* plan a path from its anchored end */
static bool is_pushable_literal_or_param(CypherAstNode *expr);
extern bool plexaridb_opt_index_filter_pushdown;
extern bool plexaridb_opt_cross_project_pruning;
extern bool plexaridb_opt_predicate_simplification;
extern bool plexaridb_opt_lazy_or_filter;
extern bool plexaridb_opt_sort_predicate_preservation;
extern bool plexaridb_opt_literal_structural_lookups;
extern bool plexaridb_opt_or_index_utilization;

/* Global variable table from last plan */
static CypherVarTable g_plan_vars;

/*
 * Per-edge-type cardinality cache.
 *
 * Loaded lazily from pg_stats.most_common_vals/most_common_freqs and
 * pg_class.reltuples for pdb_edges, then cached for the lifetime of the
 * backend (invalidated by schema_generation bumps).
 *
 * Used during cartesian-product reorder to prefer the more-selective
 * pattern (one whose declared edge types have fewer total edges).
 */
typedef struct EdgeTypeStat
{
    char    *type_name;       /* palloc'd in TopMemoryContext */
    double   freq;            /* fraction of pdb_edges of this type */
    double   abs_count;       /* freq * total_edge_count */
} EdgeTypeStat;

static EdgeTypeStat *g_edge_type_stats = NULL;
static int           g_edge_type_stat_count = 0;
static double        g_edge_type_total = 0;
static double        g_edge_type_default = 0;
static uint64        g_edge_type_stats_gen = 0;   /* 0: never loaded */

static void
load_edge_type_stats(void)
{
    int ret;
    int i;
    bool isnull;
    Datum vals_datum, freqs_datum;
    ArrayType *vals_arr, *freqs_arr;
    Datum *val_elems, *freq_elems;
    int val_count = 0, freq_count = 0;
    bool *val_nulls, *freq_nulls;
    MemoryContext old_ctx;

    if (g_edge_type_stats != NULL &&
        g_edge_type_stats_gen == cypher_schema_generation)
        return;

    if (g_edge_type_stats != NULL)
    {
        for (i = 0; i < g_edge_type_stat_count; i++)
            if (g_edge_type_stats[i].type_name)
                pfree(g_edge_type_stats[i].type_name);
        pfree(g_edge_type_stats);
        g_edge_type_stats = NULL;
        g_edge_type_stat_count = 0;
    }

    g_edge_type_total = 0;
    g_edge_type_default = 0;
    g_edge_type_stats_gen = cypher_schema_generation;

    if (SPI_connect() != SPI_OK_CONNECT)
        return;

    ret = SPI_execute(
        "SELECT reltuples FROM pg_class WHERE relname = 'pdb_edges_topology' "
        "AND relnamespace = 'plexaridb'::regnamespace",
        true, 1);
    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        float4 v = DatumGetFloat4(
            SPI_getbinval(SPI_tuptable->vals[0],
                          SPI_tuptable->tupdesc, 1, &isnull));
        if (!isnull && v > 0)
            g_edge_type_total = v;
    }

    /* The type is an id on the topology row (edge_type_id): read the id
     * histogram and map it to names through the type catalog, as a
     * names array beside a frequencies array. */
    ret = SPI_execute(
        "SELECT array_agg(c.edge_type ORDER BY s.o)::text[], "
        "       array_agg(s.f ORDER BY s.o)::real[] "
        "FROM (SELECT unnest(most_common_vals::text::smallint[]) AS tid, "
        "             unnest(most_common_freqs) AS f, "
        "             generate_subscripts(most_common_freqs, 1) AS o "
        "      FROM pg_stats "
        "      WHERE schemaname = 'plexaridb' "
        "        AND tablename = 'pdb_edges_topology' AND attname = 'edge_type_id') s "
        "JOIN pdb_edge_type_counts c ON c.type_id = s.tid",
        true, 1);
    if (ret != SPI_OK_SELECT || SPI_processed == 0)
    {
        SPI_finish();
        return;
    }

    vals_datum = SPI_getbinval(SPI_tuptable->vals[0],
                               SPI_tuptable->tupdesc, 1, &isnull);
    if (isnull)
    {
        SPI_finish();
        return;
    }
    freqs_datum = SPI_getbinval(SPI_tuptable->vals[0],
                                SPI_tuptable->tupdesc, 2, &isnull);
    if (isnull)
    {
        SPI_finish();
        return;
    }

    vals_arr = DatumGetArrayTypeP(vals_datum);
    freqs_arr = DatumGetArrayTypeP(freqs_datum);

    deconstruct_array(vals_arr, TEXTOID, -1, false, 'i',
                      &val_elems, &val_nulls, &val_count);
    deconstruct_array(freqs_arr, FLOAT4OID, 4, true, 'i',
                      &freq_elems, &freq_nulls, &freq_count);

    if (val_count != freq_count || val_count == 0)
    {
        SPI_finish();
        return;
    }

    old_ctx = MemoryContextSwitchTo(TopMemoryContext);
    g_edge_type_stats = palloc0(val_count * sizeof(EdgeTypeStat));

    for (i = 0; i < val_count; i++)
    {
        if (val_nulls[i] || freq_nulls[i])
            continue;
        {
            char *name = TextDatumGetCString(val_elems[i]);
            float4 freq = DatumGetFloat4(freq_elems[i]);
            g_edge_type_stats[g_edge_type_stat_count].type_name = pstrdup(name);
            g_edge_type_stats[g_edge_type_stat_count].freq = freq;
            g_edge_type_stats[g_edge_type_stat_count].abs_count =
                freq * g_edge_type_total;
            g_edge_type_stat_count++;
        }
    }

    {
        double covered_freq = 0;
        for (i = 0; i < g_edge_type_stat_count; i++)
            covered_freq += g_edge_type_stats[i].freq;
        g_edge_type_default =
            (1.0 - covered_freq) * g_edge_type_total /
            (val_count > 0 ? val_count : 1);
        if (g_edge_type_default < 1)
            g_edge_type_default = 1;
    }

    MemoryContextSwitchTo(old_ctx);
    SPI_finish();
}

static double
edge_type_cardinality(const char *type_name)
{
    int i;
    if (g_edge_type_stats == NULL || type_name == NULL)
        return g_edge_type_default;
    for (i = 0; i < g_edge_type_stat_count; i++)
    {
        if (strcmp(g_edge_type_stats[i].type_name, type_name) == 0)
            return g_edge_type_stats[i].abs_count;
    }
    return g_edge_type_default;
}

/*
 * Import context for correlated CALL {} subqueries.
 * When set, cypher_plan_query() pre-seeds the inner var table with these
 * variables before analysis, allowing the inner query to reference outer vars.
 */
static CypherVarTable *g_import_context = NULL;
static int g_import_count = 0;  /* number of pre-seeded vars to mark as bound */
static bool g_import_base_layer = false;

/*
 * Set import context for the next cypher_plan_query() call.
 * Used by the EXISTS, COUNT and COLLECT subquery expression evaluator to
 * make the outer names in scope visible inside the inner query.  One-shot:
 * consumed by cypher_plan_query().  base_layer: the imports are a fixed
 * base layer no clause of the body drops (a subquery expression's outer
 * scope), not a correlated CALL's imports, which a WITH in its body
 * drops as it drops any name.
 */
void
cypher_plan_set_import_context(CypherVarTable *ctx, bool base_layer)
{
    g_import_context = ctx;
    g_import_base_layer = base_layer;
}

/* ============================================================================
 * Planner State
 * ============================================================================ */

typedef struct CypherPlanner
{
    CypherVarTable *vars;
    MemoryContext    ctx;
    char           *error_msg;
    bool            had_error;
    bool           *var_bound;   /* Track which variable slots are actually
                                  * bound in the plan chain (vs just declared
                                  * in the var table by the analyzer) */
    int             var_bound_n; /* the number of slots var_bound holds;
                                  * planner_var_add() keeps it equal to the
                                  * variable table's count */
    int             anon_counter; /* Counter for generating synthetic variable
                                   * names for anonymous nodes that serve as
                                   * edge pattern sources */
    int             import_count; /* Number of imported outer-scope vars (slots
                                   * 0..import_count-1).  Used to distinguish
                                   * import-bound vars from plan-bound vars
                                   * when deciding ForeachInput vs ScanNodes. */
    bool            import_base_layer; /* the imports are a subquery
                                        * expression's outer scope: no WITH
                                        * in the body drops them */
    int             shortest_mode; /* GQL SHORTEST quantifier for current MATCH.
                                    * Propagated to VarExpand. */
    int             shortest_k;    /* k value for SHORTEST k. */
    bool            shortest_legacy; /* the selection is shortestPath()'s
                                      * or allShortestPaths()'s */
    bool            legacy_single_hop; /* planning the one fixed relationship
                                        * of a shortestPath() pattern: a
                                        * walk of exactly one hop, which the
                                        * selection driver selects among */
    int             foreach_depth; /* Number of FOREACH clauses currently
                                    * nested inside.  When > 0, MATCH planning skips
                                    * the inline-prop outer-ref peel because
                                    * the SQL emitter already handles foreach
                                    * iteration variables via foreach_feed_rs. */
    int             match_seq;     /* MATCH clauses planned so far: each
                                    * hop records its clause (pattern_seq),
                                    * the scope of relationship uniqueness */
    CypherAstNode  *match_where;   /* the WHERE of the MATCH whose
                                    * pattern is being planned (NULL outside
                                    * plan_pattern), read by the path
                                    * inversion's anchor test. */
    CypherPlanNode **seals;        /* every node a WITH sealed its scope on
                                    * (with_scope_seal); after the passes,
                                    * each is still in the plan or released
                                    * (check_scope_seals) */
    int             seal_count;
} CypherPlanner;

/*
 * var_bound holds one flag per variable in the table, and every loop over
 * it runs to the table's count.  The planner adds variables of its own
 * while it plans (the far end of an anonymous pattern, a WITH alias, a
 * subquery's outputs), so the array grows with the table: a variable added
 * without growing it left the loops reading and writing past its end.
 * Flags of new variables start false.
 */
static void
planner_var_bound_fit(CypherPlanner *p)
{
    int         n = p->vars->count;
    bool       *grown;

    if (n == 0 || (p->var_bound != NULL && p->var_bound_n >= n))
        return;
    grown = palloc0(n * sizeof(bool));
    if (p->var_bound != NULL)
    {
        memcpy(grown, p->var_bound, p->var_bound_n * sizeof(bool));
        pfree(p->var_bound);
    }
    p->var_bound = grown;
    p->var_bound_n = n;
}

/* The one way the planner adds a variable to its table: the slot, with a
 * flag for it in var_bound (scripts/check-planner-var-add.sh). */
static int
planner_var_add(CypherPlanner *p, const char *name, CypherVarKind kind)
{
    int         slot = cypher_var_table_add(p->vars, name, kind);

    planner_var_bound_fit(p);
    return slot;
}

/* ============================================================================
 * Forward Declarations
 * ============================================================================ */

static CypherPlanNode *plan_single_query(CypherPlanner *p,
                                         CypherAstSingleQuery *sq);
static CypherPlanNode *plan_match(CypherPlanner *p, CypherAstMatch *m,
                                  CypherPlanNode *input);
static CypherPlanNode *plan_pattern(CypherPlanner *p, CypherAstNode *pattern,
                                    CypherPlanNode *input);
static CypherPlanNode *plan_pattern_path(CypherPlanner *p,
                                         CypherAstPatternPath *path,
                                         CypherPlanNode *input);
static void walk_merge_siblings(CypherPlanVarExpand *v, const int *slots,
                                int ns);
static CypherPlanNode *plan_return(CypherPlanner *p, CypherAstReturn *r,
                                   CypherPlanNode *input);
static CypherPlanNode *plan_with(CypherPlanner *p, CypherAstReturn *w,
                                 CypherPlanNode *input);
bool ast_expr_references_var(CypherAstNode *expr, const char *var_name);
static CypherPlanNode *plan_let(CypherPlanner *p, CypherAstReturn *let,
                                CypherPlanNode *input);
static void planner_mark_bound(CypherPlanner *p, const char *name);
static CypherPlanNode *plan_create(CypherPlanner *p, CypherAstCreate *c,
                                   CypherPlanNode *input);
static CypherPlanNode *plan_delete(CypherPlanner *p, CypherAstDelete *d,
                                   CypherPlanNode *input);
static CypherPlanNode *plan_set(CypherPlanner *p, CypherAstSet *s,
                                CypherPlanNode *input);
static CypherPlanNode *plan_remove(CypherPlanner *p, CypherAstRemove *r,
                                   CypherPlanNode *input);
static CypherPlanNode *plan_merge(CypherPlanner *p, CypherAstMerge *m,
                                  CypherPlanNode *input);
static CypherPlanNode *plan_unwind(CypherPlanner *p, CypherAstUnwind *u,
                                   CypherPlanNode *input);
static CypherPlanNode *plan_call(CypherPlanner *p, CypherAstCall *c,
                                 CypherPlanNode *input, bool in_query);
static CypherPlanNode *plan_foreach(CypherPlanner *p, CypherAstForeach *fe,
                                    CypherPlanNode *input);
static CypherExprPlan *make_expr_plan(CypherPlanner *p, CypherAstNode *expr);
static bool plan_references_var_above(CypherPlanNode *node,
                                      CypherPlanNode *stop_at,
                                      const char *var_name);
static bool plan_mentions_var(CypherPlanNode *node, CypherPlanNode *stop_at,
                              const char *var_name);
static void release_scope_seals(CypherPlanNode *subtree);
char *cypher_ast_expr_to_text(CypherAstNode *expr);
static CypherAstNode *substitute_aliases_in_expr(CypherPlanner *p,
                                                  CypherAstNode *expr,
                                                  CypherAstReturn *r);
static CypherAstNode *substitute_grouping_keys_with_aliases(
                                                  CypherAstNode *expr,
                                                  CypherAstReturn *r);
static void *planner_ast_copy(const void *ast_node, size_t size);
static void planner_add_synthetic_var(CypherPlanner *p, const char *name,
                                      CypherVarKind kind);

/* ============================================================================
 * Planner Helpers
 * ============================================================================ */

/*
 * is_trivially_true - detect WHERE predicates that always evaluate to true
 *
 * Eliminates unnecessary Filter plan nodes for predicates like:
 *   WHERE true
 *   WHERE 1 = 1
 *   WHERE "x" = "x"
 *   WHERE true AND true
 *
 * This avoids per-row predicate evaluation overhead for redundant conditions.
 */
static bool
is_trivially_true(CypherAstNode *expr)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL)
        return false;

    /* WHERE true */
    if (expr->tag == CYP_AST_LITERAL_BOOL)
    {
        CypherAstLiteralBool *b = (CypherAstLiteralBool *) expr;
        return b->value;
    }

    /* WHERE <literal> = <same_literal> (e.g. 1 = 1, "x" = "x") */
    if (expr->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bin = (CypherAstBinaryOp *) expr;

        if (bin->op == CYP_OP_EQ &&
            bin->left != NULL && bin->right != NULL &&
            bin->left->tag == bin->right->tag)
        {
            if (bin->left->tag == CYP_AST_LITERAL_INT)
            {
                CypherAstLiteralInt *l = (CypherAstLiteralInt *) bin->left;
                CypherAstLiteralInt *r = (CypherAstLiteralInt *) bin->right;
                return l->value == r->value;
            }
            if (bin->left->tag == CYP_AST_LITERAL_STRING)
            {
                CypherAstLiteralString *l = (CypherAstLiteralString *) bin->left;
                CypherAstLiteralString *r = (CypherAstLiteralString *) bin->right;
                return l->value != NULL && r->value != NULL &&
                       strcmp(l->value, r->value) == 0;
            }
            if (bin->left->tag == CYP_AST_LITERAL_BOOL)
            {
                CypherAstLiteralBool *l = (CypherAstLiteralBool *) bin->left;
                CypherAstLiteralBool *r = (CypherAstLiteralBool *) bin->right;
                return l->value == r->value;
            }
        }

        /* WHERE <true_expr> AND <true_expr> */
        if (bin->op == CYP_OP_AND)
            return is_trivially_true(bin->left) && is_trivially_true(bin->right);

        /* WHERE <anything> OR true */
        if (bin->op == CYP_OP_OR)
            return is_trivially_true(bin->left) || is_trivially_true(bin->right);
    }

    return false;
}

/*
 * is_trivially_false - detect WHERE predicates that always evaluate to false
 *
 * Enables dead-predicate elimination for predicates like:
 *   WHERE false
 *   WHERE 1 = 0
 *   WHERE false AND anything
 *   WHERE false OR false
 *
 * When detected, the planner can short-circuit to an empty result set
 * without executing any SPI calls or node scans.
 */
static bool
is_trivially_false(CypherAstNode *expr)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL)
        return false;

    /* WHERE false */
    if (expr->tag == CYP_AST_LITERAL_BOOL)
    {
        CypherAstLiteralBool *b = (CypherAstLiteralBool *) expr;
        return !b->value;
    }

    if (expr->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bin = (CypherAstBinaryOp *) expr;

        /* WHERE <literal> = <different_literal> (e.g. 1 = 0, "a" = "b") */
        if (bin->op == CYP_OP_EQ &&
            bin->left != NULL && bin->right != NULL &&
            bin->left->tag == bin->right->tag)
        {
            if (bin->left->tag == CYP_AST_LITERAL_INT)
            {
                CypherAstLiteralInt *l = (CypherAstLiteralInt *) bin->left;
                CypherAstLiteralInt *r = (CypherAstLiteralInt *) bin->right;
                return l->value != r->value;
            }
            if (bin->left->tag == CYP_AST_LITERAL_STRING)
            {
                CypherAstLiteralString *l = (CypherAstLiteralString *) bin->left;
                CypherAstLiteralString *r = (CypherAstLiteralString *) bin->right;
                if (l->value == NULL || r->value == NULL)
                    return false;
                return strcmp(l->value, r->value) != 0;
            }
            if (bin->left->tag == CYP_AST_LITERAL_BOOL)
            {
                CypherAstLiteralBool *l = (CypherAstLiteralBool *) bin->left;
                CypherAstLiteralBool *r = (CypherAstLiteralBool *) bin->right;
                return l->value != r->value;
            }
        }

        /* WHERE <literal> <> <same_literal> (e.g. 1 <> 1) */
        if (bin->op == CYP_OP_NEQ &&
            bin->left != NULL && bin->right != NULL &&
            bin->left->tag == bin->right->tag)
        {
            if (bin->left->tag == CYP_AST_LITERAL_INT)
            {
                CypherAstLiteralInt *l = (CypherAstLiteralInt *) bin->left;
                CypherAstLiteralInt *r = (CypherAstLiteralInt *) bin->right;
                return l->value == r->value;
            }
            if (bin->left->tag == CYP_AST_LITERAL_STRING)
            {
                CypherAstLiteralString *l = (CypherAstLiteralString *) bin->left;
                CypherAstLiteralString *r = (CypherAstLiteralString *) bin->right;
                if (l->value == NULL || r->value == NULL)
                    return false;
                return strcmp(l->value, r->value) == 0;
            }
        }

        /* WHERE false AND <anything> — always false */
        if (bin->op == CYP_OP_AND)
            return is_trivially_false(bin->left) || is_trivially_false(bin->right);

        /* WHERE false OR false — both sides must be false */
        if (bin->op == CYP_OP_OR)
            return is_trivially_false(bin->left) && is_trivially_false(bin->right);
    }

    /* NOT <trivially_true> is trivially false */
    if (expr->tag == CYP_AST_UNARY_OP)
    {
        CypherAstUnaryOp *un = (CypherAstUnaryOp *) expr;
        if (un->op == CYP_UNARY_NOT)
            return is_trivially_true(un->operand);
    }

    return false;
}

static void
planner_error(CypherPlanner *p, const char *msg)
{
    if (p->had_error)
        return;
    p->had_error = true;
    p->error_msg = pstrdup(msg);
}

/* The question a walk over the plan graph is answering, stamped into each
 * node it reads (walk_mark) so that a node reached by two paths is read
 * once.  Each question takes a new number, so no mark is ever cleared. */
static uint64 plan_walk_gen = 0;

/* Whether the walk numbered gen has not yet read the node; marks it read.
 * A walk that returns at its first yes (or its first find) reads a node a
 * second time only after the first read answered no, so a repeat answers
 * no without reading it. */
static bool
plan_walk_first(const CypherPlanNode *node, uint64 gen)
{
    CypherPlanNode *n = (CypherPlanNode *) node;

    if (n->walk_mark == gen)
        return false;
    n->walk_mark = gen;
    return true;
}

/*
 * The pass over the plan that is running, stamped into each node it visits
 * (pass_mark).  An OPTIONAL MATCH's pattern is planned on the same input
 * node as the Optional's left child, so the plan is a graph: a pass that
 * follows child and right_child reaches that input once per path, and a
 * chain of k OPTIONAL MATCHes 2^k times.  Each pass visits a node once.
 * That gives the result of visiting it twice only for a pass whose work at
 * a node depends on the node and what lies below it, or on walks from the
 * root that see every consumer; a pass that decides by its parent
 * (optimize_dead_variables) gathers the node's parents first.  PLAN_PASS
 * runs a pass under a new number and puts back the number of a pass it
 * interrupts; with no pass running (0) every visit is a first one.
 */
static uint64 plan_pass_gen = 0;
static uint64 plan_pass_count = 0;

#define PLAN_PASS(call) \
    do { \
        uint64      saved_pass_gen_ = plan_pass_gen; \
        plan_pass_gen = ++plan_pass_count; \
        call; \
        plan_pass_gen = saved_pass_gen_; \
    } while (0)

/* Whether the running pass has not yet visited the node; marks it visited. */
static bool
plan_pass_first_visit(CypherPlanNode *node)
{
    if (plan_pass_gen == 0)
        return true;
    if (node->pass_mark == plan_pass_gen)
        return false;
    node->pass_mark = plan_pass_gen;
    return true;
}

static CypherPlanNode *
make_plan_node(CypherPlanTag tag, Size size)
{
    CypherPlanNode *node = (CypherPlanNode *) palloc0(size);

    node->tag = tag;
    node->child = NULL;
    node->right_child = NULL;
    node->estimated_rows = -1;
    node->limit_hint = -1;

    return node;
}

#define MAKE_PLAN(type, tag) \
    ((type *) make_plan_node(tag, sizeof(type)))

/* ============================================================================
 * AST Expression → Text
 *
 * Reconstructs the original Cypher expression text from the AST for use as
 * column names when no explicit alias is given.  Produces output like:
 *   n.age + 1       count(DISTINCT x)       CASE WHEN ...
 *
 * Uses a StringInfo buffer and recursion.  Falls back to NULL for unknown
 * node types so the caller can use "col_N" naming.
 * ============================================================================ */

static void
ast_expr_append(StringInfo buf, CypherAstNode *expr)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL)
        return;

    switch (expr->tag)
    {
        case CYP_AST_IDENT:
            appendStringInfoString(buf, ((CypherAstIdent *) expr)->name);
            break;

        case CYP_AST_PROP_ACCESS:
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *) expr;
            ast_expr_append(buf, pa->expr);
            appendStringInfoChar(buf, '.');
            appendStringInfoString(buf, pa->prop_name);
            break;
        }

        case CYP_AST_LITERAL_INT:
            appendStringInfo(buf, INT64_FORMAT,
                             ((CypherAstLiteralInt *) expr)->value);
            break;

        case CYP_AST_LITERAL_FLOAT:
        {
            CypherAstLiteralFloat *flit = (CypherAstLiteralFloat *) expr;
            char tmp[CYPHER_FLOAT_TEXT_LEN];

            /* As the query wrote it (1e20, 1.0, .5), as Neo4j names an
             * unaliased column.  A float the planner made has no text:
             * the shortest digits that read back as the value, written
             * as a float (1.0, not 1). */
            if (flit->source_text != NULL)
            {
                appendBinaryStringInfo(buf, flit->source_text, flit->source_len);
                break;
            }
            cypher_float_sql_text(flit->value, tmp, sizeof(tmp));
            appendStringInfoString(buf, tmp);
            break;
        }

        case CYP_AST_LITERAL_STRING:
            appendStringInfoChar(buf, '\'');
            appendStringInfoString(buf,
                                   ((CypherAstLiteralString *) expr)->value);
            appendStringInfoChar(buf, '\'');
            break;

        case CYP_AST_LITERAL_BOOL:
            appendStringInfoString(buf,
                ((CypherAstLiteralBool *) expr)->value ? "true" : "false");
            break;

        case CYP_AST_LITERAL_NULL:
            appendStringInfoString(buf, "null");
            break;

        case CYP_AST_LITERAL_LIST:
        {
            CypherAstLiteralList *ll = (CypherAstLiteralList *) expr;
            int i;
            appendStringInfoChar(buf, '[');
            for (i = 0; i < ll->elements.count; i++)
            {
                if (i > 0)
                    appendStringInfoString(buf, ", ");
                ast_expr_append(buf, ll->elements.items[i]);
            }
            appendStringInfoChar(buf, ']');
            break;
        }

        case CYP_AST_LITERAL_MAP:
        {
            CypherAstLiteralMap *lm = (CypherAstLiteralMap *) expr;
            int i;
            appendStringInfoChar(buf, '{');
            for (i = 0; i < lm->entries.count; i++)
            {
                CypherAstMapEntry *me = (CypherAstMapEntry *) lm->entries.items[i];
                if (i > 0)
                    appendStringInfoString(buf, ", ");
                if (me->key)
                {
                    appendStringInfoString(buf, me->key);
                    appendStringInfoString(buf, ": ");
                }
                ast_expr_append(buf, me->value);
            }
            appendStringInfoChar(buf, '}');
            break;
        }

        case CYP_AST_PARAM:
            appendStringInfoChar(buf, '$');
            appendStringInfoString(buf, ((CypherAstParam *) expr)->name);
            break;

        case CYP_AST_BINARY_OP:
        {
            CypherAstBinaryOp *bop = (CypherAstBinaryOp *) expr;
            const char *op_str;

            switch (bop->op)
            {
                case CYP_OP_ADD: op_str = " + "; break;
                case CYP_OP_SUB: op_str = " - "; break;
                case CYP_OP_MUL: op_str = " * "; break;
                case CYP_OP_DIV: op_str = " / "; break;
                case CYP_OP_MOD: op_str = " % "; break;
                case CYP_OP_POW: op_str = " ^ "; break;
                case CYP_OP_AND: op_str = " AND "; break;
                case CYP_OP_OR:  op_str = " OR "; break;
                case CYP_OP_XOR: op_str = " XOR "; break;
                case CYP_OP_EQ:  op_str = " = "; break;
                case CYP_OP_NEQ: op_str = " <> "; break;
                case CYP_OP_LT:  op_str = " < "; break;
                case CYP_OP_GT:  op_str = " > "; break;
                case CYP_OP_LTE: op_str = " <= "; break;
                case CYP_OP_GTE: op_str = " >= "; break;
                case CYP_OP_IN:  op_str = " IN "; break;
                case CYP_OP_STARTS_WITH: op_str = " STARTS WITH "; break;
                case CYP_OP_ENDS_WITH:   op_str = " ENDS WITH "; break;
                case CYP_OP_CONTAINS:    op_str = " CONTAINS "; break;
                case CYP_OP_REGEX_MATCH: op_str = " =~ "; break;
                default: op_str = " ? "; break;
            }

            ast_expr_append(buf, bop->left);
            appendStringInfoString(buf, op_str);
            ast_expr_append(buf, bop->right);
            break;
        }

        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *uop = (CypherAstUnaryOp *) expr;

            switch (uop->op)
            {
                case CYP_UNARY_NOT:
                    appendStringInfoString(buf, "NOT ");
                    ast_expr_append(buf, uop->operand);
                    break;
                case CYP_UNARY_MINUS:
                    appendStringInfoChar(buf, '-');
                    ast_expr_append(buf, uop->operand);
                    break;
                case CYP_UNARY_PLUS:
                    appendStringInfoChar(buf, '+');
                    ast_expr_append(buf, uop->operand);
                    break;
                case CYP_UNARY_IS_NULL:
                    ast_expr_append(buf, uop->operand);
                    appendStringInfoString(buf, " IS NULL");
                    break;
                case CYP_UNARY_IS_NOT_NULL:
                    ast_expr_append(buf, uop->operand);
                    appendStringInfoString(buf, " IS NOT NULL");
                    break;
                case CYP_UNARY_IS_TYPE:
                    ast_expr_append(buf, uop->operand);
                    appendStringInfo(buf, " IS :: %s", uop->type_name);
                    break;
                case CYP_UNARY_IS_NOT_TYPE:
                    ast_expr_append(buf, uop->operand);
                    appendStringInfo(buf, " IS NOT :: %s", uop->type_name);
                    break;
                case CYP_UNARY_IS_NORMALIZED:
                    ast_expr_append(buf, uop->operand);
                    appendStringInfoString(buf, " IS NORMALIZED");
                    break;
                case CYP_UNARY_IS_NOT_NORMALIZED:
                    ast_expr_append(buf, uop->operand);
                    appendStringInfoString(buf, " IS NOT NORMALIZED");
                    break;
            }
            break;
        }

        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) expr;
            int i;

            appendStringInfoString(buf, fc->func_name);
            appendStringInfoChar(buf, '(');
            if (fc->distinct)
                appendStringInfoString(buf, "DISTINCT ");
            for (i = 0; i < fc->args.count; i++)
            {
                if (i > 0)
                    appendStringInfoString(buf, ", ");
                ast_expr_append(buf, fc->args.items[i]);
            }
            appendStringInfoChar(buf, ')');
            break;
        }

        case CYP_AST_SUBSCRIPT:
        {
            CypherAstSubscript *sub = (CypherAstSubscript *) expr;
            ast_expr_append(buf, sub->expr);
            appendStringInfoChar(buf, '[');
            ast_expr_append(buf, sub->index);
            appendStringInfoChar(buf, ']');
            break;
        }

        case CYP_AST_SLICE:
        {
            CypherAstSlice *sl = (CypherAstSlice *) expr;
            ast_expr_append(buf, sl->expr);
            appendStringInfoChar(buf, '[');
            if (sl->start) ast_expr_append(buf, sl->start);
            appendStringInfoString(buf, "..");
            if (sl->end) ast_expr_append(buf, sl->end);
            appendStringInfoChar(buf, ']');
            break;
        }

        case CYP_AST_CASE:
            appendStringInfoString(buf, "CASE");
            break;

        case CYP_AST_TYPE_CAST:
        {
            CypherAstTypeCast *tc = (CypherAstTypeCast *) expr;
            appendStringInfoString(buf, "to");
            appendStringInfoString(buf, tc->target_type);
            appendStringInfoChar(buf, '(');
            ast_expr_append(buf, tc->expr);
            appendStringInfoChar(buf, ')');
            break;
        }

        case CYP_AST_LIST_COMP:
            appendStringInfoString(buf, "[...]");
            break;

        case CYP_AST_PATTERN_COMP:
            appendStringInfoString(buf, "[pattern]");
            break;

        case CYP_AST_EXISTS_SUBQUERY:
            appendStringInfoString(buf, "exists(...)");
            break;

        case CYP_AST_COUNT_SUBQUERY:
            appendStringInfoString(buf, "count(...)");
            break;

        case CYP_AST_COLLECT_SUBQUERY:
            appendStringInfoString(buf, "collect(...)");
            break;

        case CYP_AST_REDUCE:
            appendStringInfoString(buf, "reduce(...)");
            break;

        case CYP_AST_ALLREDUCE:
            appendStringInfoString(buf, "allReduce(...)");
            break;

        default:
            /* Unknown expression type — return nothing so caller uses col_N */
            break;
    }
}

/* Convert an AST expression to its textual Cypher representation.
 * Returns palloc'd string, or NULL if the expression cannot be represented.
 * The analyzer matches a WHERE's projected expressions with it. */
char *
cypher_ast_expr_to_text(CypherAstNode *expr)
{
    StringInfoData buf;

    if (expr == NULL)
        return NULL;

    initStringInfo(&buf);
    ast_expr_append(&buf, expr);

    if (buf.len == 0)
    {
        pfree(buf.data);
        return NULL;
    }

    return buf.data;
}

static CypherExprPlan *
make_expr_plan(CypherPlanner *p, CypherAstNode *expr)
{
    CypherExprPlan *ep;

    (void) p;
    ep = palloc0(sizeof(CypherExprPlan));
    ep->ast_expr = expr;
    ep->is_aggregate = expr_is_aggregate(expr);

    return ep;
}

/*
 * substitute_grouping_keys_with_aliases - the sort key of an aggregating
 * RETURN or WITH, read against the Aggregate's output rows.  Those rows
 * hold the projected items, not the variables they were computed from, so
 * each sub-expression equal to a projected item (`a.name` with `RETURN
 * a.name AS name, count(*)`, at any depth: inside a comprehension, a map,
 * a CASE) becomes the item's alias (cypher_ast_items_to_aliases).
 */
static CypherAstNode *
substitute_grouping_keys_with_aliases(CypherAstNode *expr, CypherAstReturn *r)
{
    if (r == NULL || r->return_star)
        return expr;
    return cypher_ast_items_to_aliases(expr, r, true);
}

typedef struct AliasDefs
{
    CypherPlanner *p;
    CypherAstReturn *r;
} AliasDefs;

/* The projected item named `name` whose definition is not that same name,
 * or NULL. */
static CypherAstReturnItem *
alias_item(CypherAstReturn *r, const char *name)
{
    int         j;

    for (j = 0; j < r->items.count; j++)
    {
        CypherAstReturnItem *ri = (CypherAstReturnItem *) r->items.items[j];

        if (ri->alias == NULL || ri->expr == NULL || strcmp(ri->alias, name) != 0)
            continue;
        if (ri->expr->tag == CYP_AST_IDENT &&
            strcmp(((CypherAstIdent *) ri->expr)->name, name) == 0)
            return NULL;
        return ri;
    }
    return NULL;
}

/* `[alias IN [def] | body][0]`: body evaluated with alias bound to def's
 * value, def evaluated outside the binding. */
static CypherAstNode *
alias_bind_one(const char *alias, CypherAstNode *def, CypherAstNode *body)
{
    CypherAstListComp *lc = MAKE_AST(CypherAstListComp, CYP_AST_LIST_COMP,
                                     body->line, body->column);
    CypherAstLiteralList *one = MAKE_AST(CypherAstLiteralList, CYP_AST_LITERAL_LIST,
                                         body->line, body->column);
    CypherAstLiteralInt *zero = MAKE_AST(CypherAstLiteralInt, CYP_AST_LITERAL_INT,
                                         body->line, body->column);
    CypherAstSubscript *first = MAKE_AST(CypherAstSubscript, CYP_AST_SUBSCRIPT,
                                         body->line, body->column);

    one->elements.items = palloc(sizeof(CypherAstNode *));
    one->elements.items[0] = def;
    one->elements.count = 1;
    one->elements.capacity = 1;
    lc->variable = pstrdup(alias);
    lc->list_expr = (CypherAstNode *) one;
    lc->map_expr = body;
    zero->value = 0;
    first->expr = (CypherAstNode *) lc;
    first->index = (CypherAstNode *) zero;
    return (CypherAstNode *) first;
}

/*
 * A subquery or pattern comprehension in a sort key that imports aliases:
 * its body is clauses the rewrite does not enter, so each alias it may read
 * is bound around it instead, to its definition, outermost first.  An
 * alias needs a slot to be bound in, of the kind a WITH would give it.  A
 * definition is evaluated under the aliases bound outside it and the names
 * a comprehension binds around the subquery; one that reads any of them
 * would read the wrong value, and is refused.
 */
static CypherAstNode *
alias_bind_around(AliasDefs *d, CypherAstNode *node, const CypherAstBound *bound)
{
    char      **scope = NULL;
    int         nscope = 0;
    bool        recorded = false;
    CypherAstReturnItem **items;
    CypherAstBound *chain;
    int         n = 0;
    int         j;
    CypherAstNode *out = node;

    switch (node->tag)
    {
        case CYP_AST_EXISTS_SUBQUERY:
        case CYP_AST_COUNT_SUBQUERY:
            scope = ((CypherAstExistsSubquery *) node)->scope_names;
            nscope = ((CypherAstExistsSubquery *) node)->scope_name_count;
            recorded = ((CypherAstExistsSubquery *) node)->scope_recorded;
            break;
        case CYP_AST_COLLECT_SUBQUERY:
            scope = ((CypherAstCollectSubquery *) node)->scope_names;
            nscope = ((CypherAstCollectSubquery *) node)->scope_name_count;
            recorded = ((CypherAstCollectSubquery *) node)->scope_recorded;
            break;
        case CYP_AST_PATTERN_COMP:
            scope = ((CypherAstPatternComp *) node)->scope_names;
            nscope = ((CypherAstPatternComp *) node)->scope_name_count;
            recorded = ((CypherAstPatternComp *) node)->scope_recorded;
            break;
        default:
            return node;
    }

    items = palloc(Max(d->r->items.count, 1) * sizeof(CypherAstReturnItem *));
    chain = palloc(Max(d->r->items.count, 1) * sizeof(CypherAstBound));
    for (j = 0; j < d->r->items.count; j++)
    {
        CypherAstReturnItem *ri = (CypherAstReturnItem *) d->r->items.items[j];
        bool        imported = !recorded;
        int         k;

        if (ri->alias == NULL || alias_item(d->r, ri->alias) != ri ||
            cypher_ast_bound_has(bound, ri->alias))
            continue;
        for (k = 0; k < nscope && !imported; k++)
            imported = strcmp(scope[k], ri->alias) == 0;
        if (!imported)
            continue;
        if (cypher_ast_expr_reads_any(ri->expr, n > 0 ? &chain[n - 1] : bound))
            ereport(ERROR,
                    (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                     errmsg("ORDER BY cannot read the alias \"%s\" inside this subquery",
                            ri->alias),
                     errdetail("The alias's definition reads a name bound around the subquery."),
                     errhint("Project the value with WITH before ORDER BY.")));
        chain[n].name = ri->alias;
        chain[n].next = n > 0 ? &chain[n - 1] : bound;
        items[n++] = ri;
    }
    for (j = n - 1; j >= 0; j--)
    {
        CypherAstReturnItem *ri = items[j];

        if (cypher_var_table_lookup(d->p->vars, ri->alias) < 0)
        {
            CypherVarKind kind = CYP_VAR_SCALAR;

            if (ri->expr->tag == CYP_AST_IDENT)
            {
                int         at = cypher_var_table_lookup(d->p->vars,
                                                         ((CypherAstIdent *) ri->expr)->name);

                if (at >= 0)
                    kind = d->p->vars->entries[at].kind;
            }
            planner_var_add(d->p, ri->alias, kind);
        }
        out = alias_bind_one(ri->alias, ri->expr, out);
    }
    return out;
}

static CypherAstNode *
alias_to_definition(CypherAstNode *node, const CypherAstBound *bound, void *arg)
{
    AliasDefs  *d = (AliasDefs *) arg;

    switch (node->tag)
    {
        case CYP_AST_IDENT:
        {
            const char *name = ((CypherAstIdent *) node)->name;
            CypherAstReturnItem *ri;

            if (cypher_ast_bound_has(bound, name))
                return node;
            ri = alias_item(d->r, name);
            return ri != NULL ? ri->expr : node;
        }
        case CYP_AST_EXISTS_SUBQUERY:
        case CYP_AST_COUNT_SUBQUERY:
        case CYP_AST_COLLECT_SUBQUERY:
        case CYP_AST_PATTERN_COMP:
            return alias_bind_around(d, node, bound);
        default:
            return node;
    }
}

static void planner_generated_name(CypherVarTable *vt, int *counter, const char *kind,
                                   char *buf, size_t len);

/* Functions whose value depends on their arguments alone (lower-case
 * names).  A temporal constructor qualifies only from a string: called
 * bare, or with a map that may lack the date or time fields
 * (datetime({timezone: 'UTC'})), it reads a clock. */
static const char *const sort_stable_funcs[] = {
    "abs", "acos", "asin", "atan", "atan2", "ceil", "char_length",
    "character_length", "coalesce", "cos", "cot", "degrees", "e",
    "elementid", "endnode", "exp", "floor", "haversin", "head", "id",
    "isempty", "keys", "labels", "last", "left", "length", "log", "log10",
    "ltrim", "nodes", "normalize", "pi", "properties", "radians", "range",
    "relationships", "replace", "reverse", "right", "round", "rtrim",
    "sign", "sin", "size", "split", "sqrt", "startnode", "substring", "tail",
    "tan", "toboolean", "tobooleanornull", "tofloat", "tofloatornull",
    "tointeger", "tointegerornull", "tolower", "tostring", "tostringornull",
    "toupper", "trim", "type", "valuetype", "duration",
};
static const char *const sort_temporal_funcs[] = {
    "date", "datetime", "localdatetime", "localtime", "time",
};

static bool
sort_func_listed(const char *name, const char *const *list, int n)
{
    int         i;

    for (i = 0; i < n; i++)
        if (pg_strcasecmp(name, list[i]) == 0)
            return true;
    return false;
}

static void
expr_draws_walk(CypherAstNode *child, char **bound, int nbound, void *arg)
{
    bool       *draws = (bool *) arg;

    (void) bound;
    (void) nbound;
    if (*draws || child == NULL)
        return;
    switch (child->tag)
    {
        /* A body of clauses may call anything: evaluated once. */
        case CYP_AST_EXISTS_SUBQUERY:
        case CYP_AST_COUNT_SUBQUERY:
        case CYP_AST_COLLECT_SUBQUERY:
        case CYP_AST_PATTERN_COMP:
            *draws = true;
            return;
        default:
            break;
    }
    if (child->tag == CYP_AST_FUNC_CALL)
    {
        CypherAstFuncCall *fc = (CypherAstFuncCall *) child;

        if (fc->func_name == NULL ||
            !(sort_func_listed(fc->func_name, sort_stable_funcs,
                               lengthof(sort_stable_funcs)) ||
              (fc->args.count > 0 &&
               fc->args.items[0] != NULL &&
               fc->args.items[0]->tag == CYP_AST_LITERAL_STRING &&
               sort_func_listed(fc->func_name, sort_temporal_funcs,
                                lengthof(sort_temporal_funcs)))))
        {
            *draws = true;
            return;
        }
    }
    cypher_ast_expr_children(child, expr_draws_walk, arg);
}

/* Whether expr calls a window function (row_number, rank, dense_rank),
 * whose value is the row's place in the sorted rows. */
static void
expr_window_walk(CypherAstNode *child, char **bound, int nbound, void *arg)
{
    bool       *found = (bool *) arg;

    (void) bound;
    (void) nbound;
    if (*found || child == NULL)
        return;
    if (child->tag == CYP_AST_FUNC_CALL &&
        ((CypherAstFuncCall *) child)->func_name != NULL)
    {
        const char *f = ((CypherAstFuncCall *) child)->func_name;

        if (pg_strcasecmp(f, "row_number") == 0 || pg_strcasecmp(f, "rownumber") == 0 ||
            pg_strcasecmp(f, "rank") == 0 || pg_strcasecmp(f, "dense_rank") == 0 ||
            pg_strcasecmp(f, "denserank") == 0)
        {
            *found = true;
            return;
        }
    }
    cypher_ast_expr_children(child, expr_window_walk, arg);
}

/* Whether evaluating expr twice on one row may give two values: it calls
 * a function not known to depend on its arguments alone (rand(),
 * randomUUID(), timestamp(), a clock, a user function), or holds a
 * subquery or a pattern comprehension, whose body is not read here.  An
 * expression calling a window function is not: it can only be computed
 * above the sort, which gives its value. */
static bool
expr_may_draw_anew(CypherAstNode *expr)
{
    bool        draws = false;
    bool        window = false;

    expr_draws_walk(expr, NULL, 0, &draws);
    if (draws)
        expr_window_walk(expr, NULL, 0, &window);
    return draws && !window;
}

/* Whether expr holds target, compared as cypher_ast_expr_equal compares. */
typedef struct
{
    const CypherAstNode *target;
    bool        found;
} HoldsCtx;

static void
expr_holds_walk(CypherAstNode *child, char **bound, int nbound, void *arg)
{
    HoldsCtx   *h = (HoldsCtx *) arg;

    (void) bound;
    (void) nbound;
    if (h->found || child == NULL)
        return;
    if (cypher_ast_expr_equal(child, h->target))
    {
        h->found = true;
        return;
    }
    cypher_ast_expr_children(child, expr_holds_walk, arg);
}

/* Whether an ORDER BY key of r reads the item ri: names its alias, or
 * holds its definition.  An item no key reads is computed once, by the
 * projection above the sort, and needs no earlier copy. */
static bool
sort_reads_item(CypherAstReturn *r, CypherAstReturnItem *ri)
{
    int         i;

    for (i = 0; i < r->sort_items.count; i++)
    {
        CypherAstSortItem *si = (CypherAstSortItem *) r->sort_items.items[i];
        HoldsCtx    h = {ri->expr, false};

        if (si == NULL || si->expr == NULL)
            continue;
        if (ast_expr_references_var(si->expr, ri->alias))
            return true;
        expr_holds_walk(si->expr, NULL, 0, &h);
        if (h.found)
            return true;
    }
    return false;
}

/*
 * The ORDER BY of a non-aggregating RETURN or WITH is planned before the
 * projection, reading an alias as its definition (substitute_aliases_in_expr).
 * A definition that may give another value when evaluated again (rand())
 * would then sort by one draw and return another.  Each such aliased item
 * that an ORDER BY key reads is computed once, below the sort, by a
 * projection that keeps every variable and adds the value under a planner
 * name; the sort and the projection both read that name.  Returns r itself when no item needs
 * it, else a copy whose items read the computed values.
 */
static CypherAstReturn *
plan_sort_draws_once(CypherPlanner *p, CypherAstReturn *r,
                     CypherPlanNode **current)
{
    CypherAstReturn *copy;
    CypherPlanProject *proj;
    char      **names;
    int        *pick;
    int         existing = p->vars->count;
    int         n = 0;
    int         idx;
    int         j;

    if (r->return_star || r->sort_items.count == 0)
        return r;
    pick = palloc0(Max(r->items.count, 1) * sizeof(int));
    for (j = 0; j < r->items.count; j++)
    {
        CypherAstReturnItem *ri = (CypherAstReturnItem *) r->items.items[j];

        if (ri->alias != NULL && alias_item(r, ri->alias) == ri &&
            expr_may_draw_anew(ri->expr) && sort_reads_item(r, ri))
        {
            pick[j] = 1;
            n++;
        }
    }
    if (n == 0)
        return r;

    proj = MAKE_PLAN(CypherPlanProject, CYP_PLAN_PROJECT);
    proj->return_star = false;
    proj->is_final_return = false;
    proj->items = palloc0((existing + n) * sizeof(CypherProjectItem));
    proj->item_count = existing + n;
    for (idx = 0; idx < existing; idx++)
    {
        CypherAstIdent *ident = MAKE_AST(CypherAstIdent, CYP_AST_IDENT, 0, 0);

        ident->name = pstrdup(p->vars->entries[idx].name);
        proj->items[idx].expr = make_expr_plan(p, (CypherAstNode *) ident);
        proj->items[idx].alias = pstrdup(p->vars->entries[idx].name);
    }
    names = palloc(r->items.count * sizeof(char *));
    for (j = 0; j < r->items.count; j++)
    {
        CypherAstReturnItem *ri = (CypherAstReturnItem *) r->items.items[j];
        char        buf[NAMEDATALEN];

        if (!pick[j])
            continue;
        proj->items[idx].expr = make_expr_plan(p, ri->expr);
        planner_generated_name(p->vars, &p->anon_counter, "", buf, sizeof(buf));
        names[j] = pstrdup(buf);
        proj->items[idx].alias = names[j];
        idx++;
        planner_var_add(p, names[j], CYP_VAR_SCALAR);
    }
    proj->base.child = *current;
    *current = (CypherPlanNode *) proj;

    copy = palloc(sizeof(CypherAstReturn));
    *copy = *r;
    copy->items.items = palloc(r->items.count * sizeof(CypherAstNode *));
    for (j = 0; j < r->items.count; j++)
    {
        CypherAstReturnItem *ri = (CypherAstReturnItem *) r->items.items[j];

        if (pick[j])
        {
            CypherAstReturnItem *nri = palloc(sizeof(CypherAstReturnItem));
            CypherAstIdent *ident = MAKE_AST(CypherAstIdent, CYP_AST_IDENT,
                                             ri->expr->line, ri->expr->column);

            *nri = *ri;
            ident->name = names[j];
            nri->expr = (CypherAstNode *) ident;
            ri = nri;
        }
        copy->items.items[j] = (CypherAstNode *) ri;
    }
    return copy;
}

/*
 * substitute_aliases_in_expr - the sort key of a non-aggregating RETURN or
 * WITH, read against the rows before the projection: every alias it names
 * reads as the alias's definition (`ORDER BY n + 2` with `RETURN n.num AS
 * n` sorts by n.num + 2), at any depth, except where a comprehension,
 * quantifier or reduce binds the name again.  A subquery reading an alias
 * is evaluated with the alias bound around it (alias_bind_around).
 * Returns expr itself when nothing names an alias, else a copy; the
 * statement's own tree is never changed.
 */
static CypherAstNode *
substitute_aliases_in_expr(CypherPlanner *p, CypherAstNode *expr,
                           CypherAstReturn *r)
{
    AliasDefs   d;

    if (expr == NULL || r == NULL || r->return_star)
        return expr;
    d.p = p;
    d.r = r;
    return cypher_ast_expr_rewrite(expr, alias_to_definition, &d, NULL);
}

/* ============================================================================
 * Bound pattern variables
 *
 * A pattern that names a variable bound before it -- by an earlier clause,
 * an import into a subquery, or an earlier element of the pattern --
 * matches that node, that relationship, that relationship list; bound to
 * null, it matches nothing.  The rows whose binding is null are filtered
 * from the input of the operator that reads the binding
 * (plan_binding_gate), so no execution path of that operator sees one:
 * every path's own test of a bound slot then reads a value.  Inside an
 * OPTIONAL MATCH the gate
 * sits in the optional branch, and the row survives null-extended.  A
 * binding the plan below proves non-null needs no gate.
 * ============================================================================ */

static CypherAstNode *make_eq_propaccess_value(const char *var_name,
                                               const char *key,
                                               CypherAstNode *value);
static CypherAstNode *make_and_node(CypherAstNode *left, CypherAstNode *right);

/* Whether every row the plan below yields holds `var` non-null: bound by a
 * node scan, a hop or a walk outside any OPTIONAL MATCH branch, and carried
 * up only as itself.  An OPTIONAL MATCH's binding, a value a WITH computes,
 * an UNWIND element, a procedure's column, a subquery's import -- and
 * anything this walk does not know -- may be null. */
static bool
plan_binding_nonnull_walk(const CypherPlanNode *node, const char *var, uint64 gen)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    if (node != NULL && !plan_walk_first(node, gen))
        return false;

    while (node != NULL && var != NULL)
    {
        switch (node->tag)
        {
            case CYP_PLAN_SCAN_NODES:
            {
                const CypherPlanScanNodes *s = (const CypherPlanScanNodes *) node;

                return s->variable != NULL && strcmp(s->variable, var) == 0;
            }
            case CYP_PLAN_EXPAND:
            {
                const CypherPlanExpand *e = (const CypherPlanExpand *) node;

                /* a hop drops a row whose source is null */
                if ((e->src_var && strcmp(e->src_var, var) == 0) ||
                    (e->dst_var && strcmp(e->dst_var, var) == 0) ||
                    (e->edge_var && strcmp(e->edge_var, var) == 0) ||
                    (e->path_var && strcmp(e->path_var, var) == 0))
                    return true;
                node = node->child;
                break;
            }
            case CYP_PLAN_VAR_EXPAND:
            {
                const CypherPlanVarExpand *v = (const CypherPlanVarExpand *) node;

                if ((v->src_var && strcmp(v->src_var, var) == 0) ||
                    (v->dst_var && strcmp(v->dst_var, var) == 0) ||
                    (v->edge_var && strcmp(v->edge_var, var) == 0) ||
                    (v->path_var && strcmp(v->path_var, var) == 0))
                    return true;
                node = node->child;
                break;
            }
            case CYP_PLAN_FILTER:
            case CYP_PLAN_SORT:
            case CYP_PLAN_SKIP:
            case CYP_PLAN_LIMIT:
            case CYP_PLAN_DISTINCT:
                node = node->child;
                break;
            case CYP_PLAN_CARTESIAN:
                return plan_binding_nonnull_walk(node->child, var, gen) ||
                       plan_binding_nonnull_walk(node->right_child, var, gen);
            case CYP_PLAN_OPTIONAL:
                /* bound before the OPTIONAL MATCH, or by it (nullable) */
                node = node->child;
                break;
            case CYP_PLAN_PROJECT:
            {
                const CypherPlanProject *pr = (const CypherPlanProject *) node;
                const char *carried = NULL;
                int         i;

                for (i = 0; i < pr->item_count; i++)
                {
                    const CypherAstNode *e = pr->items[i].expr
                        ? pr->items[i].expr->ast_expr : NULL;

                    if (pr->items[i].alias == NULL ||
                        strcmp(pr->items[i].alias, var) != 0)
                        continue;
                    if (e == NULL || e->tag != CYP_AST_IDENT)
                        return false;
                    carried = ((const CypherAstIdent *) e)->name;
                    break;
                }
                if (carried == NULL && !pr->return_star)
                    return false;
                if (carried != NULL)
                    var = carried;
                node = node->child;
                break;
            }
            case CYP_PLAN_AGGREGATE:
            {
                const CypherPlanAggregate *ag = (const CypherPlanAggregate *) node;
                const char *carried = NULL;
                int         i;

                for (i = 0; i < ag->group_count; i++)
                {
                    const CypherAstNode *e = ag->group_keys[i].expr
                        ? ag->group_keys[i].expr->ast_expr : NULL;

                    if (ag->group_keys[i].alias == NULL ||
                        strcmp(ag->group_keys[i].alias, var) != 0)
                        continue;
                    if (e != NULL && e->tag == CYP_AST_IDENT)
                        carried = ((const CypherAstIdent *) e)->name;
                    break;
                }
                if (carried == NULL)
                    return false;
                var = carried;
                node = node->child;
                break;
            }
            default:
                return false;
        }
    }
    return false;
}

static bool
plan_binding_nonnull(const CypherPlanNode *node, const char *var)
{
    return plan_binding_nonnull_walk(node, var, ++plan_walk_gen);
}

static CypherAstNode *
make_var_ident(const char *name)
{
    CypherAstIdent *id = MAKE_AST(CypherAstIdent, CYP_AST_IDENT, 0, 0);

    id->name = pstrdup(name);
    return (CypherAstNode *) id;
}

/* `var IS NOT NULL` */
static CypherAstNode *
make_not_null_node(const char *var)
{
    CypherAstUnaryOp *nn = MAKE_AST(CypherAstUnaryOp, CYP_AST_UNARY_OP, 0, 0);

    nn->op = CYP_UNARY_IS_NOT_NULL;
    nn->operand = make_var_ident(var);
    return (CypherAstNode *) nn;
}

/* `var:L1:L2...` over one AND-group of label names (CypherAstLiteralString) */
static CypherAstNode *
make_label_group_check(const char *var, const CypherAstList *labels)
{
    CypherAstLabelCheck *lc = MAKE_AST(CypherAstLabelCheck,
                                       CYP_AST_LABEL_CHECK, 0, 0);
    int         li;

    lc->expr = make_var_ident(var);
    lc->label = pstrdup(((CypherAstLiteralString *) labels->items[0])->value);
    lc->or_labels = NULL;
    lc->or_label_count = 0;
    lc->and_label_count = labels->count - 1;
    lc->and_labels = lc->and_label_count > 0
        ? palloc(lc->and_label_count * sizeof(char *)) : NULL;
    for (li = 1; li < labels->count; li++)
        lc->and_labels[li - 1] =
            pstrdup(((CypherAstLiteralString *) labels->items[li])->value);
    return (CypherAstNode *) lc;
}

/* Whether a label list holds a name. */
static bool
labels_hold(char *const *labels, int count, const char *one, const char *name)
{
    int         i;

    if (count == 0)
        return one != NULL && strcmp(one, name) == 0;
    for (i = 0; i < count; i++)
        if (labels[i] != NULL && strcmp(labels[i], name) == 0)
            return true;
    return false;
}

/* Whether the plan below binds `var` to a node that carries every label of
 * `labels` (an AND list of CypherAstLiteralString): the node scan that
 * binds it asks for each one.  The walk follows the name as
 * plan_binding_nonnull does; a hop's or a walk's end, an OPTIONAL MATCH's
 * binding, a label expression with OR, and anything else this walk does
 * not know prove nothing. */
static bool
plan_binding_has_labels_walk(const CypherPlanNode *node, const char *var,
                        const CypherAstList *labels, uint64 gen)
{
    int         li;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    if (node != NULL && !plan_walk_first(node, gen))
        return false;

    while (node != NULL && var != NULL)
    {
        switch (node->tag)
        {
            case CYP_PLAN_SCAN_NODES:
            {
                const CypherPlanScanNodes *sc = (const CypherPlanScanNodes *) node;

                if (sc->variable == NULL || strcmp(sc->variable, var) != 0 ||
                    sc->label_or_group_count > 1)
                    return false;
                for (li = 0; li < labels->count; li++)
                    if (!labels_hold(sc->labels, sc->label_count, sc->label,
                                     ((CypherAstLiteralString *) labels->items[li])->value))
                        return false;
                return true;
            }
            case CYP_PLAN_EXPAND:
            {
                const CypherPlanExpand *e = (const CypherPlanExpand *) node;

                /* a hop's end keeps the first group of an OR label
                 * expression only: it proves nothing */
                if ((e->dst_var && strcmp(e->dst_var, var) == 0) ||
                    (e->edge_var && strcmp(e->edge_var, var) == 0) ||
                    (e->path_var && strcmp(e->path_var, var) == 0))
                    return false;
                node = node->child;
                break;
            }
            case CYP_PLAN_VAR_EXPAND:
            {
                const CypherPlanVarExpand *v = (const CypherPlanVarExpand *) node;

                if ((v->dst_var && strcmp(v->dst_var, var) == 0) ||
                    (v->edge_var && strcmp(v->edge_var, var) == 0) ||
                    (v->path_var && strcmp(v->path_var, var) == 0))
                    return false;
                node = node->child;
                break;
            }
            case CYP_PLAN_FILTER:
            case CYP_PLAN_SORT:
            case CYP_PLAN_SKIP:
            case CYP_PLAN_LIMIT:
            case CYP_PLAN_DISTINCT:
            case CYP_PLAN_OPTIONAL:
                node = node->child;
                break;
            case CYP_PLAN_CARTESIAN:
                return plan_binding_has_labels_walk(node->child, var, labels, gen) ||
                       plan_binding_has_labels_walk(node->right_child, var, labels, gen);
            case CYP_PLAN_PROJECT:
            {
                const CypherPlanProject *pr = (const CypherPlanProject *) node;
                const char *carried = NULL;
                int         i;

                for (i = 0; i < pr->item_count; i++)
                {
                    const CypherAstNode *e = pr->items[i].expr
                        ? pr->items[i].expr->ast_expr : NULL;

                    if (pr->items[i].alias == NULL ||
                        strcmp(pr->items[i].alias, var) != 0)
                        continue;
                    if (e == NULL || e->tag != CYP_AST_IDENT)
                        return false;
                    carried = ((const CypherAstIdent *) e)->name;
                    break;
                }
                if (carried == NULL && !pr->return_star)
                    return false;
                if (carried != NULL)
                    var = carried;
                node = node->child;
                break;
            }
            default:
                return false;
        }
    }
    return false;
}

static bool
plan_binding_has_labels(const CypherPlanNode *node, const char *var,
                        const CypherAstList *labels)
{
    return plan_binding_has_labels_walk(node, var, labels, ++plan_walk_gen);
}

/* A node pattern's label expression as a predicate over its variable:
 * its AND-groups OR'd, or its one AND-group; NULL when it names no label.
 * The labels keep the pattern's "!" and "%" forms, which the label check
 * evaluates as the scan SQL does. */
static CypherAstNode *
node_pattern_label_pred(const CypherAstNodePattern *np)
{
    CypherAstNode *any = NULL;
    int         i;

    if (np->label_or_groups.count == 0)
        return np->labels.count > 0
            ? make_label_group_check(np->variable, &np->labels) : NULL;
    for (i = 0; i < np->label_or_groups.count; i++)
    {
        const CypherAstLiteralList *grp =
            (const CypherAstLiteralList *) np->label_or_groups.items[i];
        CypherAstNode *one;

        if (grp->elements.count == 0)
            continue;
        one = make_label_group_check(np->variable, &grp->elements);
        if (any == NULL)
            any = one;
        else
        {
            CypherAstBinaryOp *or_op = MAKE_AST(CypherAstBinaryOp,
                                                CYP_AST_BINARY_OP, 0, 0);

            or_op->op = CYP_OP_OR;
            or_op->left = any;
            or_op->right = one;
            any = (CypherAstNode *) or_op;
        }
    }
    return any;
}

/* The label disjunctions (:A|B) on the nodes a hop reaches in a MATCH's
 * pattern, ANDed; NULL when there are none.  plan_pattern_path applies
 * each above its path. */
static CypherAstNode *
pattern_hop_disjunctions(const CypherAstNode *pattern)
{
    const CypherAstPattern *pat = (const CypherAstPattern *) pattern;
    CypherAstNode *pred = NULL;
    int         pi;

    if (pattern == NULL || pattern->tag != CYP_AST_PATTERN)
        return NULL;
    for (pi = 0; pi < pat->paths.count; pi++)
    {
        const CypherAstPatternPath *path =
            (const CypherAstPatternPath *) pat->paths.items[pi];
        int         i;

        if (path->base.tag != CYP_AST_PATTERN_PATH)
            continue;
        for (i = 2; i < path->elements.count; i += 2)
        {
            const CypherAstNodePattern *np =
                (const CypherAstNodePattern *) path->elements.items[i];
            CypherAstNode *one;

            if (np->base.tag != CYP_AST_NODE_PATTERN ||
                np->label_or_groups.count == 0 || np->variable == NULL)
                continue;
            one = node_pattern_label_pred(np);
            if (one != NULL)
                pred = pred ? make_and_node(pred, one) : one;
        }
    }
    return pred;
}

/* What a node pattern says of a node bound before it, as a predicate over
 * the row: its label expression (AND-groups, OR'd) -- unless the plan
 * below proves the labels (labels_proven) -- and each entry of its map as
 * an equality.  NULL when the pattern says nothing more. */
static CypherAstNode *
bound_node_pattern_pred(const CypherAstNodePattern *np, bool labels_proven)
{
    CypherAstNode *pred = NULL;
    int         i;

    if (!labels_proven)
        pred = node_pattern_label_pred(np);

    if (np->properties != NULL && np->properties->tag == CYP_AST_LITERAL_MAP)
    {
        const CypherAstLiteralMap *m = (const CypherAstLiteralMap *) np->properties;

        for (i = 0; i < m->entries.count; i++)
        {
            const CypherAstMapEntry *me =
                (const CypherAstMapEntry *) m->entries.items[i];
            CypherAstNode *eq;

            if (me->is_spread || me->key == NULL || me->value == NULL)
                continue;
            eq = make_eq_propaccess_value(np->variable, me->key, me->value);
            pred = pred ? make_and_node(pred, eq) : eq;
        }
    }
    return pred;
}

/* The input, under a Filter on `pred` when there is one. */
static CypherPlanNode *
plan_binding_gate(CypherPlanner *p, CypherPlanNode *input, CypherAstNode *pred)
{
    CypherPlanFilter *f;

    if (pred == NULL)
        return input;
    f = MAKE_PLAN(CypherPlanFilter, CYP_PLAN_FILTER);
    f->limit_hint = -1;
    f->predicate = make_expr_plan(p, pred);
    f->base.child = input;
    return (CypherPlanNode *) f;
}

/* `var IS NOT NULL` for a variable bound before this element of the
 * pattern, unless the plan below proves it non-null; NULL otherwise. */
static CypherAstNode *
bound_var_not_null_pred(CypherPlanNode *input, const char *var, bool bound)
{
    if (var == NULL || !bound || plan_binding_nonnull(input, var))
        return NULL;
    return make_not_null_node(var);
}

/* Whether a relationship variable names a binding made before this
 * pattern: a relationship an earlier pattern bound, or a value an earlier
 * clause computed (`WITH [r1, r2] AS rs` -- the analyzer refuses a
 * reference to a later name, so a value here came from before). */
static bool
rel_var_bound_before(CypherPlanner *p, const char *name, int slot)
{
    int         i;

    if (name == NULL || slot < 0 || p->vars == NULL)
        return false;
    if (p->var_bound != NULL && slot < p->vars->count && p->var_bound[slot])
        return true;
    for (i = 0; i < p->vars->count; i++)
        if (p->vars->entries[i].slot == slot)
            return p->vars->entries[i].kind == CYP_VAR_SCALAR;
    return false;
}

/* A node pattern naming a variable bound before it.  Its labels and map
 * constrain the node it holds; standing alone it must hold one.  At the
 * start of a hop the hop itself drops a row whose source is null, so a
 * bare `(a)` there adds nothing. */
static CypherPlanNode *
plan_bound_node(CypherPlanner *p, CypherAstNodePattern *np,
                CypherPlanNode *input, bool starts_hop)
{
    CypherAstNode *pred = bound_node_pattern_pred(
        np, np->label_or_groups.count == 0 && np->labels.count > 0 &&
            plan_binding_has_labels(input, np->variable, &np->labels));

    if (pred == NULL &&
        (starts_hop || plan_binding_nonnull(input, np->variable)))
        return input;
    if (!plan_binding_nonnull(input, np->variable))
        pred = pred ? make_and_node(make_not_null_node(np->variable), pred)
                    : make_not_null_node(np->variable);
    return plan_binding_gate(p, input, pred);
}

/* ============================================================================
 * Pattern Planning
 * ============================================================================ */

static CypherPlanNode *
plan_node_pattern(CypherPlanner *p, CypherAstNodePattern *np,
                  CypherPlanNode *input, bool starts_hop)
{
    CypherPlanScanNodes *scan;
    char *label;

    /* If input rows already exist and this is a reference to an existing
     * variable that was ACTUALLY bound by a previous plan node, no new
     * scan is needed.  Checks var_bound[] (set when a plan node actually
     * produces the variable), not just the var table (which the analyzer
     * populates for all declared variables). */
    if (np->variable != NULL)
    {
        int slot = cypher_var_table_lookup(p->vars, np->variable);

        if (slot >= 0 && p->var_bound != NULL && p->var_bound[slot])
        {
            if (input != NULL)
            {
                /* This is a reference to an already-bound node variable.
                 * No new scan needed - the variable is already in the
                 * row; what the pattern says of it is checked there. */
                return plan_bound_node(p, np, input, starts_hop);
            }

            /*
             * input == NULL but variable is IMPORTED from outer scope
             * (correlated COLLECT/CALL subquery, slot < import_count).
             * Create a ForeachInput anchor so the executor reads the
             * imported value from foreach_feed_rs instead of scanning
             * all nodes.
             *
             * Only applies to imported vars — plan-bound vars (from
             * earlier MATCH/ScanNodes in the same query, e.g. UNION
             * branches) must still get their own ScanNodes.
             */
            if (p->import_count > 0 && slot < p->import_count)
                return plan_bound_node(p, np,
                                       make_plan_node(CYP_PLAN_FOREACH_INPUT,
                                                      sizeof(CypherPlanNode)),
                                       starts_hop);
        }
    }

    /* Create a new node scan */
    scan = MAKE_PLAN(CypherPlanScanNodes, CYP_PLAN_SCAN_NODES);
    scan->node_id_filter = -1;  /* no _id filter by default */
    scan->id_list_filter = NULL; /* no multi-ID filter by default */
    scan->id_list_count = 0;
    scan->skip_hint = -1;       /* no SKIP/OFFSET pushdown by default */
    scan->sort_hints = NULL;
    scan->sort_hint_count = 0;
    scan->index_hint_property = NULL;
    scan->index_hint_label = NULL;
    scan->scan_hint = false;
    scan->path_slot = -1;

    label = NULL;
    scan->label_or_group_count = 0;
    scan->label_or_groups = NULL;
    scan->label_or_group_sizes = NULL;

    if (np->label_or_groups.count > 0)
    {
        /* DNF label expression: OR of AND-groups */
        int gi;
        scan->label_or_group_count = np->label_or_groups.count;
        scan->label_or_groups = palloc(np->label_or_groups.count * sizeof(char **));
        scan->label_or_group_sizes = palloc(np->label_or_groups.count * sizeof(int));

        for (gi = 0; gi < np->label_or_groups.count; gi++)
        {
            CypherAstLiteralList *grp =
                (CypherAstLiteralList *) np->label_or_groups.items[gi];
            int li;

            scan->label_or_group_sizes[gi] = grp->elements.count;
            scan->label_or_groups[gi] = palloc(grp->elements.count * sizeof(char *));
            for (li = 0; li < grp->elements.count; li++)
            {
                CypherAstLiteralString *ll =
                    (CypherAstLiteralString *) grp->elements.items[li];
                scan->label_or_groups[gi][li] = pstrdup(ll->value);
            }
        }

        /* The single-label field and the flat label list hold the first
         * AND-group, for the code that reads those fields rather than the
         * groups. */
        if (scan->label_or_group_sizes[0] > 0)
            label = pstrdup(scan->label_or_groups[0][0]);

        {
            int li;
            scan->label_count = scan->label_or_group_sizes[0];
            scan->labels = palloc(scan->label_count * sizeof(char *));
            for (li = 0; li < scan->label_count; li++)
                scan->labels[li] = pstrdup(scan->label_or_groups[0][li]);
        }
    }
    else if (np->labels.count > 0)
    {
        int li;
        CypherAstLiteralString *lbl =
            (CypherAstLiteralString *) np->labels.items[0];
        label = pstrdup(lbl->value);

        scan->label_count = np->labels.count;
        scan->labels = palloc(np->labels.count * sizeof(char *));
        for (li = 0; li < np->labels.count; li++)
        {
            CypherAstLiteralString *ll =
                (CypherAstLiteralString *) np->labels.items[li];
            scan->labels[li] = pstrdup(ll->value);
        }
    }
    else
    {
        scan->labels = NULL;
        scan->label_count = 0;
    }
    scan->label = label;
    scan->variable = np->variable ? pstrdup(np->variable) : NULL;
    scan->var_slot = np->variable
        ? cypher_var_table_lookup(p->vars, np->variable)
        : -1;
    scan->inline_props = np->properties;  /* NULL if no inline properties */

    /* Mark this variable as bound in the plan */
    if (scan->var_slot >= 0 && p->var_bound != NULL)
        p->var_bound[scan->var_slot] = true;

    if (input != NULL)
    {
        /* Cartesian product: this scan is independent of the input.
         * Allocate as CypherPlanCartesian so the executor's
         * correlated_nl member is initialized to false (independent
         * shape).  mark_correlated_anchors sets correlated_nl when the
         * scan reads a variable bound before the MATCH. */
        CypherPlanCartesian *cart = (CypherPlanCartesian *)
            make_plan_node(CYP_PLAN_CARTESIAN, sizeof(CypherPlanCartesian));
        cart->base.child = input;
        cart->base.right_child = (CypherPlanNode *) scan;
        cart->correlated_nl = false;
        return (CypherPlanNode *) cart;
    }

    return (CypherPlanNode *) scan;
}

static void planner_generated_name(CypherVarTable *vt, int *counter, const char *kind,
                                   char *buf, size_t len);

static CypherPlanNode *
plan_rel_and_target(CypherPlanner *p, CypherAstRelPattern *rp,
                    CypherAstNodePattern *target_np,
                    CypherPlanNode *input,
                    const char *src_var_name,
                    const char *src_label_name)
{
    if (rp->var_length || p->legacy_single_hop)
    {
        CypherPlanVarExpand *vexp;
        int min_hops = 1;
        int max_hops = rp->var_length ? -1 : 1;

        vexp = MAKE_PLAN(CypherPlanVarExpand, CYP_PLAN_VAR_EXPAND);
        vexp->pattern_seq = p->match_seq;

        if (rp->types.count > 0)
        {
            int t;
            vexp->edge_type_count = rp->types.count;
            vexp->edge_types = palloc(rp->types.count * sizeof(char *));
            for (t = 0; t < rp->types.count; t++)
            {
                CypherAstLiteralString *ts =
                    (CypherAstLiteralString *) rp->types.items[t];
                vexp->edge_types[t] = pstrdup(ts->value);
            }
        }
        else
        {
            vexp->edge_types = NULL;
            vexp->edge_type_count = 0;
        }

        vexp->direction = rp->direction;

        if (rp->min_hops && rp->min_hops->tag == CYP_AST_LITERAL_INT)
            min_hops = (int)((CypherAstLiteralInt *) rp->min_hops)->value;
        if (rp->max_hops && rp->max_hops->tag == CYP_AST_LITERAL_INT)
            max_hops = (int)((CypherAstLiteralInt *) rp->max_hops)->value;

        /* `*N` (no `..` separator) means exactly N hops in Cypher.
         * The parser only fills max_hops when the user wrote `..max`,
         * so detect "min set, no `..`" and clamp max = min. */
        if (rp->min_hops && rp->max_hops == NULL && !rp->has_dotdot)
            max_hops = min_hops;

        vexp->min_hops = min_hops;
        vexp->max_hops = max_hops;
        vexp->src_var = src_var_name ? pstrdup(src_var_name) : NULL;
        vexp->src_slot = src_var_name
            ? cypher_var_table_lookup(p->vars, src_var_name) : -1;
        vexp->dst_var = target_np->variable ? pstrdup(target_np->variable) : NULL;
        vexp->dst_slot = target_np->variable
            ? cypher_var_table_lookup(p->vars, target_np->variable) : -1;
        /* A selection by length counts its paths per end node, and its
         * search must not be handed the end as a target (the target
         * searches stop at the first path): every length writes its end
         * into a hidden slot no input row binds.  Every selector gets the
         * slot, since any of them may select by length (a lower bound, a
         * WHERE on the walk, ties no node-visited search keeps).  The
         * name lives in the plan and the variable table only (synthetic
         * "_anon_" names stay out of RETURN *); the pattern is not
         * touched. */
        vexp->shortest_end_slot = -1;
        if (p->shortest_mode != CYP_SHORTEST_NONE)
        {
            char end_name[32];

            planner_generated_name(p->vars, &p->anon_counter, "sk_",
                                   end_name, sizeof(end_name));
            vexp->shortest_end_slot = planner_var_add(p, end_name,
                                                           CYP_VAR_NODE);
        }
        {
            /* The walk tests the end's labels when they are one AND-group.
             * A disjunction (:A|B) has no form here: plan_pattern_path
             * applies it above the path. */
            CypherAstList *src_labels = &target_np->labels;

            if (src_labels->count > 0)
            {
                int li;
                CypherAstLiteralString *l =
                    (CypherAstLiteralString *) src_labels->items[0];
                vexp->dst_label = pstrdup(l->value);

                vexp->dst_label_count = src_labels->count;
                vexp->dst_labels = palloc(src_labels->count * sizeof(char *));
                for (li = 0; li < src_labels->count; li++)
                {
                    CypherAstLiteralString *ll =
                        (CypherAstLiteralString *) src_labels->items[li];
                    vexp->dst_labels[li] = pstrdup(ll->value);
                }
            }
            else
            {
                vexp->dst_label = NULL;
                vexp->dst_labels = NULL;
                vexp->dst_label_count = 0;
            }
        }
        vexp->target_node_id = -1;
        vexp->limit_hint = -1;
        vexp->path_var = NULL;
        vexp->path_slot = -1;
        vexp->edge_var = rp->variable ? pstrdup(rp->variable) : NULL;
        vexp->edge_slot = rp->variable
            ? cypher_var_table_lookup(p->vars, rp->variable) : -1;
        vexp->dst_inline_props = target_np->properties;
        vexp->dst_where_expr = NULL;
        vexp->edge_where_expr = NULL;
        vexp->edge_inline_props = rp->properties;  /* inline props on edges
                                                     * e.g. [r:TYPE*1..3 {weight: 1}] */
        vexp->use_dfs = rp->use_dfs;
        vexp->path_semantics = (int) rp->path_semantics;
        vexp->shortest_mode = p->shortest_mode;
        vexp->shortest_k = p->shortest_k;
        vexp->shortest_legacy = p->shortest_mode != CYP_SHORTEST_NONE &&
                                p->shortest_legacy;
        vexp->select_filter = NULL;     /* set in plan_match */
        vexp->select_row_filter = NULL; /* set in plan_match */
        vexp->same_src_dst = (vexp->src_var && vexp->dst_var &&
                              strcmp(vexp->src_var, vexp->dst_var) == 0);
        vexp->dedup_dst_global = false;  /* set in optimize_column_pruning */
        vexp->list_read_above = false;   /* set in attach_clause_siblings */
        vexp->node_filter_expr = NULL;
        vexp->sibling_rel_slots = NULL;      /* set in plan_pattern_path */
        vexp->sibling_rel_slot_count = 0;
        vexp->base.child = input;

        /* Bound before this pattern?  Without a var_bound table the
         * planner cannot prove the name fresh, so the executor keeps
         * its data-driven test (conservative). */
        vexp->dst_already_bound =
            (vexp->dst_slot >= 0 &&
             (p->var_bound == NULL || p->var_bound[vexp->dst_slot]));
        /* A relationship list bound before the walk: the walk is that
         * list (exec_var_expand_bound_list). */
        vexp->edge_already_bound =
            rel_var_bound_before(p, vexp->edge_var, vexp->edge_slot);
        if (vexp->edge_already_bound && vexp->shortest_legacy)
        {
            planner_error(p, "SyntaxError: bound relationships are not "
                             "allowed in shortestPath(...) or "
                             "allShortestPaths(...)");
            return NULL;
        }

        /* A list or destination bound before the walk that may be null: a
         * row where it is null matches nothing, and the walk never sees
         * it. */
        {
            CypherAstNode *gate = bound_var_not_null_pred(input,
                                                          vexp->edge_var,
                                                          vexp->edge_already_bound);
            CypherAstNode *dgate = bound_var_not_null_pred(input,
                                                           vexp->dst_var,
                                                           vexp->dst_slot >= 0 &&
                                                           p->var_bound != NULL &&
                                                           p->var_bound[vexp->dst_slot]);

            if (dgate != NULL)
                gate = gate ? make_and_node(gate, dgate) : dgate;
            vexp->base.child = plan_binding_gate(p, input, gate);
        }

        /* Mark the destination and the relationship list as bound in the
         * plan: a later pattern naming either names this binding. */
        if (vexp->dst_slot >= 0 && p->var_bound != NULL)
            p->var_bound[vexp->dst_slot] = true;
        if (vexp->edge_slot >= 0 && p->var_bound != NULL)
            p->var_bound[vexp->edge_slot] = true;

        return (CypherPlanNode *) vexp;
    }
    else
    {
        CypherPlanExpand *exp;

        exp = MAKE_PLAN(CypherPlanExpand, CYP_PLAN_EXPAND);
        exp->pattern_seq = p->match_seq;

        if (rp->types.count > 0)
        {
            int t;
            exp->edge_type_count = rp->types.count;
            exp->edge_types = palloc(rp->types.count * sizeof(char *));
            for (t = 0; t < rp->types.count; t++)
            {
                CypherAstLiteralString *ts =
                    (CypherAstLiteralString *) rp->types.items[t];
                exp->edge_types[t] = pstrdup(ts->value);
            }
        }
        else
        {
            exp->edge_types = NULL;
            exp->edge_type_count = 0;
        }

        exp->direction = rp->direction;
        exp->src_var = src_var_name ? pstrdup(src_var_name) : NULL;
        exp->src_slot = src_var_name
            ? cypher_var_table_lookup(p->vars, src_var_name) : -1;
        exp->edge_var = rp->variable ? pstrdup(rp->variable) : NULL;
        exp->edge_slot = rp->variable
            ? cypher_var_table_lookup(p->vars, rp->variable) : -1;
        exp->dst_var = target_np->variable ? pstrdup(target_np->variable) : NULL;
        exp->dst_slot = target_np->variable
            ? cypher_var_table_lookup(p->vars, target_np->variable) : -1;
        exp->same_src_dst = (exp->src_var && exp->dst_var &&
                             strcmp(exp->src_var, exp->dst_var) == 0);
        exp->src_label = src_label_name ? pstrdup(src_label_name) : NULL;
        {
            /* The hop tests the end's labels when they are one AND-group.
             * A disjunction (:A|B) has no form here: plan_pattern_path
             * applies it above the path. */
            CypherAstList *src_labels = &target_np->labels;

            if (src_labels->count > 0)
            {
                int li;
                CypherAstLiteralString *l =
                    (CypherAstLiteralString *) src_labels->items[0];
                exp->dst_label = pstrdup(l->value);

                exp->dst_label_count = src_labels->count;
                exp->dst_labels = palloc(src_labels->count * sizeof(char *));
                for (li = 0; li < src_labels->count; li++)
                {
                    CypherAstLiteralString *ll =
                        (CypherAstLiteralString *) src_labels->items[li];
                    exp->dst_labels[li] = pstrdup(ll->value);
                }
            }
            else
            {
                exp->dst_label = NULL;
                exp->dst_labels = NULL;
                exp->dst_label_count = 0;
            }
        }
        exp->path_var = NULL;
        exp->path_slot = -1;
        exp->limit_hint = -1;  /* no LIMIT hint by default */
        exp->key_prune_var = NULL;
        exp->key_prune_prop = NULL;
        exp->key_prune_desc = false;
        exp->key_prune_k = 0;
        exp->sample_limit = rp->sample_limit; /* the per-source LIMIT */
        exp->sort_hints = NULL;
        exp->sort_hint_count = 0;
        exp->dedup_hint = false;
        exp->skip_dst_props = false;
        exp->dst_inline_props = target_np->properties;  /* NULL if none */
        exp->edge_inline_props = rp->properties;       /* inline props on edge
                                                         * e.g. -[:R {weight: 1}]-> */
        exp->base.child = input;

        /* If the edge variable was bound by an earlier clause
         * (e.g. WITH r1 AS r2 ; MATCH (a)-[r2]->(b)), the executor
         * pins this Expand to the bound edge ID at runtime. */
        exp->edge_already_bound =
            rel_var_bound_before(p, exp->edge_var, exp->edge_slot);
        /* The destination likewise; see CypherPlanExpand.dst_already_bound.
         * A reused name after a WITH that projected it away is a fresh
         * variable here, whatever its slot still holds at run time. */
        exp->dst_already_bound =
            (exp->dst_slot >= 0 &&
             (p->var_bound == NULL || p->var_bound[exp->dst_slot]));

        /* A relationship or destination bound before the hop that may be
         * null: a row where it is null matches nothing, and the hop never
         * sees it. */
        {
            CypherAstNode *gate = bound_var_not_null_pred(input,
                                                          exp->edge_var,
                                                          exp->edge_already_bound);
            CypherAstNode *dgate = bound_var_not_null_pred(input,
                                                           exp->dst_var,
                                                           exp->dst_slot >= 0 &&
                                                           p->var_bound != NULL &&
                                                           p->var_bound[exp->dst_slot]);

            if (dgate != NULL)
                gate = gate ? make_and_node(gate, dgate) : dgate;
            exp->base.child = plan_binding_gate(p, input, gate);
        }

        /* Mark edge and destination variables as bound in the plan */
        if (exp->edge_slot >= 0 && p->var_bound != NULL)
            p->var_bound[exp->edge_slot] = true;
        if (exp->dst_slot >= 0 && p->var_bound != NULL)
            p->var_bound[exp->dst_slot] = true;

        return (CypherPlanNode *) exp;
    }
}


/* A string stored into the statement's tree, in the tree's own memory.
 * The tree outlives a planning: a subquery's inner query is planned again
 * for each evaluation, in memory deleted after it, so a string allocated
 * there would dangle at the next evaluation (a freed anonymous name read
 * back as another variable's). */
static char *
ast_strdup(void *ast_node, const char *s)
{
    return MemoryContextStrdup(GetMemoryChunkContext(ast_node), s);
}

/* A planner-owned copy of one node of the statement's tree, for a rewrite
 * the planning needs.  The tree itself is never written with planner
 * memory or rewritten for good: a subquery's body is planned again for
 * each evaluation, and the next planning must find the tree as it was
 * written (check-planner-ast-strings.sh). */
static void *
planner_ast_copy(const void *ast_node, size_t size)
{
    void       *c = palloc(size);

    memcpy(c, ast_node, size);
    return c;
}

/*
 * A name of the planner's own: "_anon_", then `kind` ("" for a node, "e_"
 * for a relationship, "sk_" for a SHORTEST k end, "import_" for an imported
 * one), then the next number
 * that makes a name the variable table does not hold yet.  Every name the
 * planner makes is drawn here, so none lands on a variable already in the
 * table -- an outer one imported into a subquery body among them.  RETURN *
 * and EXPLAIN hide names starting "_anon_", and cypher_plan_query imports
 * no generated name into a body under its own name.
 */
static void
planner_generated_name(CypherVarTable *vt, int *counter, const char *kind,
                       char *buf, size_t len)
{
    do
        snprintf(buf, len, "_anon_%s%d", kind, (*counter)++);
    while (cypher_var_table_lookup(vt, buf) >= 0);
}

/* Whether a name has the exact form planner_generated_name draws (the
 * analyzer's check of a subquery body imports as the planner does):
 * "_anon_", an optional "e_", "sk_" or "import_", then digits only.  A user's
 * own variable that merely starts "_anon_" is not one. */
bool
cypher_planner_name_is_generated(const char *name)
{
    if (strncmp(name, "_anon_", 6) != 0)
        return false;
    name += 6;
    if (strncmp(name, "e_", 2) == 0 || strncmp(name, "sk_", 3) == 0)
        name += (name[0] == 'e') ? 2 : 3;
    else if (strncmp(name, "import_", 7) == 0)
        name += 7;
    if (*name == '\0')
        return false;
    for (; *name != '\0'; name++)
        if (*name < '0' || *name > '9')
            return false;
    return true;
}

static CypherPlanNode *
plan_pattern_path(CypherPlanner *p, CypherAstPatternPath *path,
                  CypherPlanNode *input)
{
    CypherPlanNode *current = input;
    int i;

    if (path->elements.count == 0)
        return current;

    /* Pre-pass: assign synthetic variables to anonymous nodes that serve as
     * edge pattern sources, and to anonymous nodes a hop reaches that carry
     * a label disjunction.  Without a variable, the Expand operator has no
     * src_var to look up source node IDs from the input rows (MATCH
     * ()-[r]->() and MATCH (:L)-[r]->() would return 0 rows), and the
     * disjunction's Filter below has nothing to test. */
    for (i = 0; i < path->elements.count; i += 2)
    {
        CypherAstNodePattern *anon_np;
        bool is_edge_source;
        bool is_or_target;

        if (path->elements.items[i]->tag != CYP_AST_NODE_PATTERN)
            continue;

        anon_np = (CypherAstNodePattern *) path->elements.items[i];
        is_edge_source = (i + 1 < path->elements.count);
        is_or_target = (i > 0 && anon_np->label_or_groups.count > 0);

        if (anon_np->variable == NULL && (is_edge_source || is_or_target))
        {
            char anon_name[32];
            int slot;

            planner_generated_name(p->vars, &p->anon_counter, "",
                                   anon_name, sizeof(anon_name));
            anon_np->variable = ast_strdup(anon_np, anon_name);

            slot = planner_var_add(p, anon_name, CYP_VAR_NODE);

            (void) slot;  /* used implicitly via var table lookup */
        }
    }

    /* Pre-pass: assign synthetic variables to anonymous fixed-length edges.
     * Without a slot, the executor's trail check (expand_trail_dup in
     * cypher_exec_traverse.c) cannot look up the prior hop's edge_id on
     * the current row, so the same
     * relationship can be matched twice along a chain.  openCypher TRAIL
     * semantics forbid this.  Synthetic names carry the "_anon_" prefix and
     * are filtered from RETURN * output (see cypher_query.c). */
    for (i = 1; i < path->elements.count; i += 2)
    {
        CypherAstRelPattern *anon_rp;
        char anon_name[32];
        int slot;

        if (path->elements.items[i]->tag != CYP_AST_REL_PATTERN)
            continue;

        anon_rp = (CypherAstRelPattern *) path->elements.items[i];

        /* Skip variable-length patterns — VarExpand handles trail tracking
         * internally via path_edges[] (cypher_exec_traverse.c MAX_VAREXPAND_TRAIL). */
        if (anon_rp->var_length)
            continue;

        if (anon_rp->variable != NULL)
            continue;  /* user named it */

        planner_generated_name(p->vars, &p->anon_counter, "e_",
                               anon_name, sizeof(anon_name));
        anon_rp->variable = ast_strdup(anon_rp, anon_name);

        slot = planner_var_add(p, anon_name, CYP_VAR_EDGE);

        (void) slot;
    }

    /* First element is always a node pattern */
    if (path->elements.items[0]->tag == CYP_AST_NODE_PATTERN)
    {
        current = plan_node_pattern(p,
                    (CypherAstNodePattern *) path->elements.items[0],
                    current, path->elements.count > 1);
        if (p->had_error)
            return NULL;
    }

    /* Remaining elements alternate: rel, node, rel, node, ... */
    for (i = 1; i + 1 < path->elements.count; i += 2)
    {
        CypherAstRelPattern *rp;
        CypherAstNodePattern *np;
        CypherAstNodePattern *src_np;
        const char *src_var_name;

        if (path->elements.items[i]->tag != CYP_AST_REL_PATTERN ||
            path->elements.items[i + 1]->tag != CYP_AST_NODE_PATTERN)
        {
            planner_error(p, "Invalid pattern path structure");
            return NULL;
        }

        /* Source node is the element before this relationship */
        src_np = (CypherAstNodePattern *) path->elements.items[i - 1];
        src_var_name = src_np->variable;

        rp = (CypherAstRelPattern *) path->elements.items[i];
        np = (CypherAstNodePattern *) path->elements.items[i + 1];

        /* The source's first label: a cardinality hint, and the label
         * the hop requires of a source bound before it.  Only a plain
         * label of a single AND-group holds of every source: a
         * disjunction's first group, a !Label or a %Prefix does not. */
        {
            const char *src_label = NULL;
            CypherAstList *sl = &src_np->labels;

            if (src_np->label_or_groups.count == 0 && sl->count > 0)
            {
                CypherAstLiteralString *l =
                    (CypherAstLiteralString *) sl->items[0];

                if (l->value[0] != '!' && l->value[0] != '%')
                    src_label = l->value;
            }
            /* shortestPath() and allShortestPaths() over one fixed
             * relationship select among the paths of exactly one hop, as
             * over -[*1..1]- (Neo4j reads the form so): a walk the
             * selection driver serves, not an Expand that keeps every
             * parallel relationship and searches from a node to itself */
            p->legacy_single_hop = !rp->var_length &&
                path->shortest_wrapper != CYP_SHORTEST_NONE &&
                path->elements.count == 3 &&
                p->shortest_mode != CYP_SHORTEST_NONE && p->shortest_legacy;
            current = plan_rel_and_target(p, rp, np, current, src_var_name,
                                           src_label);
            p->legacy_single_hop = false;
        }
        if (p->had_error)
            return NULL;
    }

    /* TRAIL across pattern elements: a var-length segment must not
     * re-traverse a relationship bound by ANOTHER element of this same
     * path (e.g. the bound [r] in (n)-[*0..1]-()-[r]-()-[*0..1]-(m),
     * TCK Match4 [7]).  Collect the named relationship slots of the
     * path, then merge into every walk of this clause the slots of its
     * sibling rels; the executor reads the ids bound in the input row and
     * excludes them from expansion.  (Fixed-length Expands enforce this
     * among themselves via the trail_slots walk in exec_expand; this gives
     * variable-length segments the same.)  The walks are the clause's
     * (clause_hops_below): the chain runs on into earlier clauses' hops,
     * and a merge keeps what another path or clause attached. */
    if (current)
    {
        int        *rel_slots = palloc((path->elements.count / 2 + 1) * sizeof(int));
        int         n_rel = 0;

        for (i = 1; i < path->elements.count; i += 2)
        {
            CypherAstRelPattern *rp2;
            int s2;

            if (path->elements.items[i]->tag != CYP_AST_REL_PATTERN)
                continue;
            rp2 = (CypherAstRelPattern *) path->elements.items[i];
            if (rp2->variable == NULL)
                continue;
            s2 = cypher_var_table_lookup(p->vars, rp2->variable);
            if (s2 >= 0)
                rel_slots[n_rel++] = s2;
        }

        if (n_rel > 0)
        {
            int         nh = clause_hops_below(current, p->match_seq, NULL, 0);

            if (nh > 0)
            {
                CypherPlanNode **hops = palloc(nh * sizeof(CypherPlanNode *));
                int         h;

                (void) clause_hops_below(current, p->match_seq, hops, nh);
                for (h = 0; h < nh; h++)
                    if (hops[h]->tag == CYP_PLAN_VAR_EXPAND)
                        walk_merge_siblings((CypherPlanVarExpand *) hops[h],
                                            rel_slots, n_rel);
                pfree(hops);
            }
        }
        pfree(rel_slots);
    }

    /* If this path has a named variable, propagate path_slot to ALL
     * Expand/VarExpand nodes in the chain so each hop can extend the
     * accumulated path.  Without this, only the last hop wrote to the
     * path slot and `MATCH p = (a)-[]->(b)-[]->(c) RETURN p` would
     * lose the (a)-[]->(b) prefix. */
    if (path->variable && current)
    {
        int path_slot = cypher_var_table_lookup(p->vars, path->variable);

        if (path_slot >= 0)
        {
            CypherPlanNode *walk;
            bool any_expand = false;
            for (walk = current; walk != NULL; walk = walk->child)
            {
                if (walk->tag == CYP_PLAN_EXPAND)
                {
                    CypherPlanExpand *exp = (CypherPlanExpand *) walk;
                    if (exp->path_slot >= 0)
                        break;  /* outer pattern's path; stop walking */
                    exp->path_var = pstrdup(path->variable);
                    exp->path_slot = path_slot;
                    any_expand = true;
                }
                else if (walk->tag == CYP_PLAN_VAR_EXPAND)
                {
                    CypherPlanVarExpand *vexp = (CypherPlanVarExpand *) walk;
                    if (vexp->path_slot >= 0)
                        break;
                    vexp->path_var = pstrdup(path->variable);
                    vexp->path_slot = path_slot;
                    any_expand = true;
                }
                else
                {
                    /* Hit a non-expand node (Scan, Filter, etc.) —
                     * stop; further parents aren't part of THIS path. */
                    break;
                }
            }

            /* Single-node path: `MATCH p = (a) RETURN p` has no
             * Expand/VarExpand to write the path slot.  Mark the
             * ScanNodes so it writes a length-1 path JSONB.
             * (Match6 [1] zero-length named path) */
            if (!any_expand && current &&
                current->tag == CYP_PLAN_SCAN_NODES)
            {
                CypherPlanScanNodes *sn = (CypherPlanScanNodes *) current;
                if (sn->path_slot < 0)
                    sn->path_slot = path_slot;
            }

            if (p->var_bound != NULL)
                p->var_bound[path_slot] = true;
        }
    }

    /* A label disjunction (:A|B) on a node a hop reaches has no form in
     * the hop (plan_rel_and_target): it filters the path's rows here,
     * after the walks above that follow the path's chain of hops.  The
     * first node's is its scan's, or its binding's (plan_bound_node). */
    if (current)
    {
        CypherAstNode *pred = NULL;

        for (i = 2; i < path->elements.count; i += 2)
        {
            CypherAstNodePattern *np;
            CypherAstNode *one;

            if (path->elements.items[i]->tag != CYP_AST_NODE_PATTERN)
                continue;
            np = (CypherAstNodePattern *) path->elements.items[i];
            if (np->label_or_groups.count == 0)
                continue;
            one = node_pattern_label_pred(np);
            if (one != NULL)
                pred = pred ? make_and_node(pred, one) : one;
        }
        current = plan_binding_gate(p, current, pred);
    }

    return current;
}


/* ---- Path inversion ----------------------------------------------------
 *
 * A pattern path is planned from its first node.  When that node is a
 * bare label scan and the LAST node carries the anchor (inline
 * properties, or a `var.key = literal` conjunct of the WHERE), a
 * variable-length hop between them is walked from every node of the
 * first label and the anchor filters the arrivals afterwards:
 * `(tag:Tag)-[:HAS_TYPE|IS_SUBCLASS_OF*0..]->(b:TagClass)` with the
 * class named walks from every tag, where the same pattern spelled from
 * the class walks from the one class node.  A path is symmetric under
 * reversal -- the same node and relationship variables bind the same
 * way whichever end the walk starts from -- so such a path is planned
 * as its mirror image: the elements in reverse order, each
 * relationship's direction flipped.  Only an unnamed path (a named
 * one exposes its node order through nodes(p)), with no SHORTEST
 * wrapper, at least one variable-length hop (a fixed chain's batched
 * expansion does not pay the per-source walk), and no node or
 * relationship already bound.
 */

/* Every identifier in expr is `var`.  A construct the walker does not
 * know counts as another variable, which declines the rewrite. */
static bool
expr_names_only_var(CypherAstNode *expr, const char *var)
{
    int i;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL)
        return true;
    switch (expr->tag)
    {
        case CYP_AST_IDENT:
            return ((CypherAstIdent *) expr)->name != NULL &&
                   strcmp(((CypherAstIdent *) expr)->name, var) == 0;
        case CYP_AST_PROP_ACCESS:
            return expr_names_only_var(((CypherAstPropAccess *) expr)->expr,
                                       var);
        case CYP_AST_BINARY_OP:
        case CYP_AST_COMPARISON:
            return expr_names_only_var(((CypherAstBinaryOp *) expr)->left,
                                       var) &&
                   expr_names_only_var(((CypherAstBinaryOp *) expr)->right,
                                       var);
        case CYP_AST_UNARY_OP:
            return expr_names_only_var(((CypherAstUnaryOp *) expr)->operand,
                                       var);
        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) expr;

            for (i = 0; i < fc->args.count; i++)
                if (!expr_names_only_var(fc->args.items[i], var))
                    return false;
            return true;
        }
        case CYP_AST_LITERAL_LIST:
        {
            CypherAstLiteralList *l = (CypherAstLiteralList *) expr;

            for (i = 0; i < l->elements.count; i++)
                if (!expr_names_only_var(l->elements.items[i], var))
                    return false;
            return true;
        }
        case CYP_AST_LITERAL_STRING:
        case CYP_AST_LITERAL_INT:
        case CYP_AST_LITERAL_FLOAT:
        case CYP_AST_LITERAL_BOOL:
        case CYP_AST_LITERAL_NULL:
        case CYP_AST_PARAM:
            return true;
        default:
            return false;
    }
}

/* A top-level conjunct of `where` of the form `var.key = <literal or
 * parameter>` (either side): the scan of `var` takes it as its key.  With
 * key non-NULL, only a conjunct on that key counts. */
static bool
where_anchors_var_key(CypherAstNode *where, const char *var, const char *key)
{
    CypherAstBinaryOp *b;
    CypherAstNode *pa;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (where == NULL || var == NULL || where->tag != CYP_AST_BINARY_OP)
        return false;
    b = (CypherAstBinaryOp *) where;
    if (b->op == CYP_OP_AND)
        return where_anchors_var_key(b->left, var, key) ||
               where_anchors_var_key(b->right, var, key);
    if (b->op != CYP_OP_EQ || b->left == NULL || b->right == NULL)
        return false;
    if (b->left->tag == CYP_AST_PROP_ACCESS &&
        is_pushable_literal_or_param(b->right))
        pa = b->left;
    else if (b->right->tag == CYP_AST_PROP_ACCESS &&
             is_pushable_literal_or_param(b->left))
        pa = b->right;
    else
        return false;
    if (key != NULL &&
        (((CypherAstPropAccess *) pa)->prop_name == NULL ||
         strcmp(((CypherAstPropAccess *) pa)->prop_name, key) != 0))
        return false;
    pa = ((CypherAstPropAccess *) pa)->expr;
    return pa != NULL && pa->tag == CYP_AST_IDENT &&
           ((CypherAstIdent *) pa)->name != NULL &&
           strcmp(((CypherAstIdent *) pa)->name, var) == 0;
}

static bool
where_anchors_var(CypherAstNode *where, const char *var)
{
    return where_anchors_var_key(where, var, NULL);
}

static bool
planner_var_is_bound(CypherPlanner *p, const char *name)
{
    int slot;

    if (name == NULL || p->var_bound == NULL || p->vars == NULL)
        return false;
    slot = cypher_var_table_lookup(p->vars, name);
    return slot >= 0 && slot < p->vars->count && p->var_bound[slot];
}

static bool
node_pattern_anchored(CypherAstNodePattern *np, CypherAstNode *where)
{
    return np->properties != NULL || where_anchors_var(where, np->variable);
}

/* The node is named by its `id` property: a map entry `id: <literal or
 * parameter>`, or a `var.id = <literal or parameter>` conjunct of the
 * WHERE.  The store's pairs and a uniqueness constraint's keys answer
 * either form with the few nodes holding the value. */
static bool
node_pattern_id_anchored(CypherAstNodePattern *np, CypherAstNode *where)
{
    if (np->properties != NULL && np->properties->tag == CYP_AST_LITERAL_MAP)
    {
        CypherAstLiteralMap *m = (CypherAstLiteralMap *) np->properties;
        int i;

        for (i = 0; i < m->entries.count; i++)
        {
            CypherAstMapEntry *e = (CypherAstMapEntry *) m->entries.items[i];

            if (!e->is_spread && e->key != NULL && strcmp(e->key, "id") == 0 &&
                is_pushable_literal_or_param(e->value))
                return true;
        }
    }
    return where_anchors_var_key(where, np->variable, "id");
}

/* The shape the inversion (and the endpoint OR split) may rewrite. */
static bool
path_invertible_ex(CypherPlanner *p, CypherAstPatternPath *path,
                   bool need_var_length)
{
    int  i;
    bool any_var_length = false;

    if (path == NULL || path->variable != NULL ||
        path->shortest_wrapper != CYP_SHORTEST_NONE || p->shortest_mode != 0)
        return false;
    if (path->elements.count < 3 || (path->elements.count % 2) == 0)
        return false;
    for (i = 0; i < path->elements.count; i++)
    {
        CypherAstNode *el = path->elements.items[i];

        if ((i % 2) == 0)
        {
            CypherAstNodePattern *np;

            if (el->tag != CYP_AST_NODE_PATTERN)
                return false;
            np = (CypherAstNodePattern *) el;
            if (planner_var_is_bound(p, np->variable))
                return false;
        }
        else
        {
            CypherAstRelPattern *rp;

            if (el->tag != CYP_AST_REL_PATTERN)
                return false;
            rp = (CypherAstRelPattern *) el;
            if (planner_var_is_bound(p, rp->variable))
                return false;
            if (rp->var_length)
                any_var_length = true;
        }
    }
    return any_var_length || !need_var_length;
}

static bool
path_invertible(CypherPlanner *p, CypherAstPatternPath *path)
{
    return path_invertible_ex(p, path, true);
}

/* The mirror image: the same node patterns in reverse order, each
 * relationship copied with its direction flipped. */
static CypherAstPatternPath *
path_reversed(CypherAstPatternPath *path)
{
    CypherAstPatternPath *r = MAKE_AST(CypherAstPatternPath,
                                       CYP_AST_PATTERN_PATH,
                                       path->base.line, path->base.column);
    int i;

    r->variable = NULL;
    r->shortest_wrapper = path->shortest_wrapper;
    cypher_ast_list_init(&r->elements);
    for (i = path->elements.count - 1; i >= 0; i--)
    {
        CypherAstNode *el = path->elements.items[i];

        if (el->tag == CYP_AST_REL_PATTERN)
        {
            CypherAstRelPattern *rp = (CypherAstRelPattern *) el;
            CypherAstRelPattern *c = MAKE_AST(CypherAstRelPattern,
                                              CYP_AST_REL_PATTERN,
                                              rp->base.line, rp->base.column);

            *c = *rp;
            c->direction = (rp->direction == CYP_REL_RIGHT) ? CYP_REL_LEFT
                         : (rp->direction == CYP_REL_LEFT) ? CYP_REL_RIGHT
                         : CYP_REL_BOTH;
            el = (CypherAstNode *) c;
        }
        cypher_ast_list_append(&r->elements, el);
    }
    return r;
}

/* The path to plan: the mirror image when the first node is a bare
 * scan and the last node carries the anchor, else the path itself.  A
 * fixed chain is mirrored only when the last node is named by its `id`
 * (node_pattern_id_anchored): its batched expansion still starts from
 * every node of the first label, and the id names a node or a few. */
static CypherAstPatternPath *
path_invert_if_pays(CypherPlanner *p, CypherAstPatternPath *path)
{
    CypherAstNodePattern *first, *last;
    bool        var_length;

    if (!plexaridb_opt_path_inversion || !path_invertible_ex(p, path, false))
        return path;
    var_length = path_invertible(p, path);
    first = (CypherAstNodePattern *) path->elements.items[0];
    last = (CypherAstNodePattern *)
        path->elements.items[path->elements.count - 1];
    if (node_pattern_anchored(first, p->match_where))
        return path;
    if (var_length ? !node_pattern_anchored(last, p->match_where)
                   : !node_pattern_id_anchored(last, p->match_where))
        return path;
    return path_reversed(path);
}

static CypherPlanNode *
plan_pattern(CypherPlanner *p, CypherAstNode *pattern, CypherPlanNode *input)
{
    CypherAstPattern *pat;
    CypherPlanNode *current;
    int i;

    if (pattern == NULL || pattern->tag != CYP_AST_PATTERN)
    {
        planner_error(p, "Expected Pattern node");
        return NULL;
    }

    pat = (CypherAstPattern *) pattern;
    current = input;

    /* Reorder independent pattern paths by selectivity.
     * Paths with labels and inline properties on their start node are
     * more selective and should be planned first to reduce intermediate
     * result cardinality.  Connected paths (sharing variables with
     * already-planned paths) are prioritized over independent paths
     * to avoid unnecessary Cartesian products. */
    if (plexaridb_opt_cartesian_reorder && pat->paths.count > 1)
    {
        int n = pat->paths.count;
        bool *processed = palloc0(n * sizeof(bool));
        int *order = palloc(n * sizeof(int));
        int ordered = 0;
        bool *pseudo_bound = NULL;  /* scoring-only copy of var_bound */
        int var_count = p->vars ? p->vars->count : 0;

        /* Load per-edge-type stats for cardinality-aware scoring */
        load_edge_type_stats();

        /* Validate all paths first */
        for (i = 0; i < n; i++)
        {
            if (pat->paths.items[i]->tag != CYP_AST_PATTERN_PATH)
            {
                planner_error(p, "Expected PatternPath node");
                pfree(processed);
                pfree(order);
                return NULL;
            }
        }

        /* Create a scoring-only copy of var_bound so the planner's actual
         * binding state is not corrupted during greedy selection. */
        if (p->var_bound && var_count > 0)
        {
            pseudo_bound = palloc(var_count * sizeof(bool));
            memcpy(pseudo_bound, p->var_bound, var_count * sizeof(bool));
        }

        /* Greedy selection: pick paths by connectivity and selectivity */
        while (ordered < n)
        {
            int best = -1;
            int best_score = INT_MIN;  /* allow negative scores from
                                        * cardinality penalties */

            for (i = 0; i < n; i++)
            {
                CypherAstPatternPath *pp;
                int score = 0;
                int j;

                if (processed[i])
                    continue;

                pp = (CypherAstPatternPath *) pat->paths.items[i];

                /* Check all nodes in this path for connectivity and selectivity */
                for (j = 0; j < pp->elements.count; j += 2)
                {
                    CypherAstNodePattern *np;

                    if (j >= pp->elements.count ||
                        pp->elements.items[j]->tag != CYP_AST_NODE_PATTERN)
                        continue;

                    np = (CypherAstNodePattern *) pp->elements.items[j];

                    /* Connected to already-bound variable: strong preference */
                    if (np->variable && pseudo_bound)
                    {
                        int slot = cypher_var_table_lookup(p->vars, np->variable);
                        if (slot >= 0 && slot < var_count && pseudo_bound[slot])
                            score += 100;
                    }

                    /* Has label: more selective */
                    if (np->labels.count > 0 || np->label_or_groups.count > 0)
                        score += 10;

                    /* Has inline properties: much more selective */
                    if (np->properties != NULL)
                        score += 20;
                }

                /* Check edge types for selectivity */
                {
                    double path_card = 1.0;  /* product of edge cardinalities */
                    int    typed_edges = 0;

                    for (j = 1; j < pp->elements.count; j += 2)
                    {
                        CypherAstRelPattern *rp;

                        if (j >= pp->elements.count ||
                            pp->elements.items[j]->tag != CYP_AST_REL_PATTERN)
                            continue;

                        rp = (CypherAstRelPattern *) pp->elements.items[j];

                        /* Has edge type filter: more selective */
                        if (rp->types.count > 0)
                        {
                            score += 5;
                            {
                                int ti;
                                double type_total = 0;
                                for (ti = 0; ti < rp->types.count; ti++)
                                {
                                    CypherAstLiteralString *ls =
                                        (CypherAstLiteralString *) rp->types.items[ti];
                                    if (ls != NULL && ls->value != NULL)
                                        type_total += edge_type_cardinality(ls->value);
                                }
                                if (type_total > 0)
                                {
                                    path_card *= type_total;
                                    typed_edges++;
                                }
                            }
                        }
                    }

                    /* Cardinality penalty: prefer paths whose edge types
                     * are less common (smaller intermediate result).
                     * Penalty = path_card / total_edges, capped at 200.
                     * This dominates when one pattern has order-of-magnitude
                     * larger intermediate result than another. */
                    if (typed_edges > 0 && path_card > 1 && g_edge_type_total > 0)
                    {
                        double penalty = path_card / g_edge_type_total;
                        if (penalty > 200) penalty = 200;
                        score -= (int) penalty;
                    }
                }

                if (score > best_score)
                {
                    best_score = score;
                    best = i;
                }
            }

            if (best < 0)
                break;  /* shouldn't happen */

            order[ordered++] = best;
            processed[best] = true;

            /* Mark variables from this path as "will be bound" in
             * pseudo_bound for connectivity scoring of subsequent paths */
            if (pseudo_bound)
            {
                CypherAstPatternPath *pp;
                int j;

                pp = (CypherAstPatternPath *) pat->paths.items[best];
                for (j = 0; j < pp->elements.count; j += 2)
                {
                    CypherAstNodePattern *np;
                    int slot;

                    if (j >= pp->elements.count ||
                        pp->elements.items[j]->tag != CYP_AST_NODE_PATTERN)
                        continue;

                    np = (CypherAstNodePattern *) pp->elements.items[j];
                    if (np->variable == NULL)
                        continue;

                    slot = cypher_var_table_lookup(p->vars, np->variable);
                    if (slot >= 0 && slot < var_count)
                        pseudo_bound[slot] = true;
                }
                /* Also mark edge variables */
                for (j = 1; j < pp->elements.count; j += 2)
                {
                    CypherAstRelPattern *rp;
                    int slot;

                    if (j >= pp->elements.count ||
                        pp->elements.items[j]->tag != CYP_AST_REL_PATTERN)
                        continue;

                    rp = (CypherAstRelPattern *) pp->elements.items[j];
                    if (rp->variable == NULL)
                        continue;

                    slot = cypher_var_table_lookup(p->vars, rp->variable);
                    if (slot >= 0 && slot < var_count)
                        pseudo_bound[slot] = true;
                }
            }
        }

        /* Plan in the reordered sequence */
        for (i = 0; i < ordered; i++)
        {
            CypherAstPatternPath *path;

            path = (CypherAstPatternPath *) pat->paths.items[order[i]];
            path = path_invert_if_pays(p, path);
            current = plan_pattern_path(p, path, current);
            if (p->had_error)
            {
                pfree(processed);
                pfree(order);
                if (pseudo_bound)
                    pfree(pseudo_bound);
                return NULL;
            }
        }

        pfree(processed);
        pfree(order);
        if (pseudo_bound)
            pfree(pseudo_bound);
    }
    else
    {
        for (i = 0; i < pat->paths.count; i++)
        {
            CypherAstPatternPath *path;

            if (pat->paths.items[i]->tag != CYP_AST_PATTERN_PATH)
            {
                planner_error(p, "Expected PatternPath node");
                return NULL;
            }

            path = (CypherAstPatternPath *) pat->paths.items[i];
            path = path_invert_if_pays(p, path);
            current = plan_pattern_path(p, path, current);
            if (p->had_error)
                return NULL;
        }
    }

    return current;
}

/* Forward declarations for (used before definition) */
static bool is_literal_constant(CypherAstNode *expr);
static bool is_literal_list(CypherAstNode *expr);
static CypherAstNode *make_and_node(CypherAstNode *left, CypherAstNode *right);

/* ============================================================================
 * Predicate Simplification
 *
 * Simplifies redundant predicates within a WHERE conjunction:
 *   var.prop IN [a, b, c] AND var.prop = a   →  var.prop = a
 *   var.prop IN [a, b, c] AND var.prop = d   →  false (contradiction)
 *   var.prop IN [a, b] AND var.prop IN [b, c] →  var.prop IN [b] (intersection)
 *   var.prop IN [a, b] AND var.prop IN [c, d] →  false (empty intersection)
 *
 * This runs before predicate pushdown so the simplified predicate generates
 * tighter SQL WHERE clauses (index scans instead of full scans + filter).
 * ============================================================================ */

/*
 * Compare two literal AST nodes for equality.
 * Returns true if both represent the same constant value: `=` holds
 * between them.  An integer and a float holding the same integer (1 and
 * 1.0) are equal, as `=` finds them.
 */
static bool
literals_equal(CypherAstNode *a, CypherAstNode *b)
{
    if (a && b && a->tag != b->tag &&
        (a->tag == CYP_AST_LITERAL_INT || a->tag == CYP_AST_LITERAL_FLOAT) &&
        (b->tag == CYP_AST_LITERAL_INT || b->tag == CYP_AST_LITERAL_FLOAT))
    {
        int64       ia,
                    ib;

        return cypher_literal_exact_int64(a, &ia) &&
            cypher_literal_exact_int64(b, &ib) && ia == ib;
    }
    if (!a || !b || a->tag != b->tag)
        return false;

    switch (a->tag)
    {
        case CYP_AST_LITERAL_INT:
            return ((CypherAstLiteralInt *) a)->value ==
                   ((CypherAstLiteralInt *) b)->value;
        case CYP_AST_LITERAL_FLOAT:
            return ((CypherAstLiteralFloat *) a)->value ==
                   ((CypherAstLiteralFloat *) b)->value;
        case CYP_AST_LITERAL_STRING:
        {
            const char *sa = ((CypherAstLiteralString *) a)->value;
            const char *sb = ((CypherAstLiteralString *) b)->value;
            if (sa == NULL || sb == NULL)
                return sa == sb;
            return strcmp(sa, sb) == 0;
        }
        case CYP_AST_LITERAL_BOOL:
            return ((CypherAstLiteralBool *) a)->value ==
                   ((CypherAstLiteralBool *) b)->value;
        default:
            return false;
    }
}

/*
 * Check if a literal value exists in a literal list.
 */
static bool
literal_in_list(CypherAstNode *val, CypherAstLiteralList *list)
{
    int i;
    for (i = 0; i < list->elements.count; i++)
    {
        if (literals_equal(val, list->elements.items[i]))
            return true;
    }
    return false;
}

/*
 * Check if two predicates reference the same var.prop.
 * Returns the var name and prop name if both are var.prop comparisons.
 */
static bool
same_var_prop(CypherAstNode *a, CypherAstNode *b,
              const char **var_out, const char **prop_out)
{
    CypherAstPropAccess *pa_a, *pa_b;
    const char *var_a, *var_b;

    if (!a || !b)
        return false;

    /* Extract var.prop from a */
    if (a->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop_a = (CypherAstBinaryOp *) a;
        if (!bop_a->left || bop_a->left->tag != CYP_AST_PROP_ACCESS)
            return false;
        pa_a = (CypherAstPropAccess *) bop_a->left;
    }
    else
        return false;

    /* Extract var.prop from b */
    if (b->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop_b = (CypherAstBinaryOp *) b;
        if (!bop_b->left || bop_b->left->tag != CYP_AST_PROP_ACCESS)
            return false;
        pa_b = (CypherAstPropAccess *) bop_b->left;
    }
    else
        return false;

    if (!pa_a->expr || pa_a->expr->tag != CYP_AST_IDENT ||
        !pa_b->expr || pa_b->expr->tag != CYP_AST_IDENT)
        return false;

    var_a = ((CypherAstIdent *) pa_a->expr)->name;
    var_b = ((CypherAstIdent *) pa_b->expr)->name;

    if (!var_a || !var_b || strcmp(var_a, var_b) != 0)
        return false;
    if (!pa_a->prop_name || !pa_b->prop_name ||
        strcmp(pa_a->prop_name, pa_b->prop_name) != 0)
        return false;

    if (var_out) *var_out = var_a;
    if (prop_out) *prop_out = pa_a->prop_name;
    return true;
}

/*
 * Collect all top-level AND conjuncts into an array.
 * Returns count; fills conjuncts[] up to max_conjuncts.
 */
static int
collect_and_conjuncts(CypherAstNode *expr, CypherAstNode **conjuncts,
                      int max_conjuncts, int idx)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (!expr)
        return idx;

    if (expr->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop = (CypherAstBinaryOp *) expr;
        if (bop->op == CYP_OP_AND)
        {
            idx = collect_and_conjuncts(bop->left, conjuncts, max_conjuncts, idx);
            idx = collect_and_conjuncts(bop->right, conjuncts, max_conjuncts, idx);
            return idx;
        }
    }

    if (idx < max_conjuncts)
        conjuncts[idx++] = expr;
    return idx;
}

/*
 * Rebuild a conjunction from an array of conjuncts, skipping NULLs.
 * Returns NULL if all conjuncts are NULL (all eliminated).
 */
static CypherAstNode *
rebuild_conjunction(CypherAstNode **conjuncts, int count)
{
    CypherAstNode *result = NULL;
    int i;

    for (i = 0; i < count; i++)
    {
        if (conjuncts[i] == NULL)
            continue;
        if (result == NULL)
            result = conjuncts[i];
        else
            result = make_and_node(result, conjuncts[i]);
    }
    return result;
}

/*
 * Make a literal false node for contradiction results.
 */
static CypherAstNode *
make_literal_false(void)
{
    CypherAstLiteralBool *b = MAKE_AST(CypherAstLiteralBool,
                                        CYP_AST_LITERAL_BOOL, 0, 0);
    b->value = false;
    return (CypherAstNode *) b;
}

/*
 * Simplify redundant predicates in a WHERE conjunction.
 *
 * Handles three patterns:
 * 1. IN + EQ same prop: e.prop IN [a,b] AND e.prop = a → e.prop = a
 *    (contradiction if value not in list → false)
 * 2. IN + IN same prop: intersection of lists
 *    (empty intersection → false)
 * 3. EQ + EQ same prop: e.prop = a AND e.prop = b → false if a != b
 *    (redundant if same value → drop duplicate)
 *
 * Returns the simplified WHERE expression, or NULL if all eliminated.
 */
static CypherAstNode *
simplify_redundant_predicates(CypherAstNode *where)
{
    CypherAstNode *conjuncts[64];
    int count;
    int i, j;
    bool changed = false;

    if (!where)
        return NULL;

    /* Only handle conjunctions */
    if (where->tag != CYP_AST_BINARY_OP)
        return where;

    {
        CypherAstBinaryOp *top = (CypherAstBinaryOp *) where;
        if (top->op != CYP_OP_AND)
            return where;
    }

    count = collect_and_conjuncts(where, conjuncts, 64, 0);
    if (count < 2 || count >= 64)
        return where;  /* Nothing to simplify or too many conjuncts */

    /* Pairwise comparison for simplification */
    for (i = 0; i < count; i++)
    {
        if (!conjuncts[i])
            continue;

        for (j = i + 1; j < count; j++)
        {
            CypherAstBinaryOp *bop_i, *bop_j;
            const char *var_name, *prop_name;

            if (!conjuncts[j])
                continue;

            if (!same_var_prop(conjuncts[i], conjuncts[j], &var_name, &prop_name))
                continue;

            bop_i = (CypherAstBinaryOp *) conjuncts[i];
            bop_j = (CypherAstBinaryOp *) conjuncts[j];

            /* Case 1: IN + EQ on same var.prop */
            if (bop_i->op == CYP_OP_IN && bop_j->op == CYP_OP_EQ &&
                is_literal_list(bop_i->right) && is_literal_constant(bop_j->right))
            {
                CypherAstLiteralList *list = (CypherAstLiteralList *) bop_i->right;
                if (literal_in_list(bop_j->right, list))
                {
                    /* Value in list: IN is redundant, keep EQ */
                    conjuncts[i] = NULL;
                    changed = true;
                }
                else
                {
                    /* Contradiction: value not in list */
                    return make_literal_false();
                }
                break;  /* i is consumed */
            }

            /* Case 1 (reversed): EQ + IN on same var.prop */
            if (bop_i->op == CYP_OP_EQ && bop_j->op == CYP_OP_IN &&
                is_literal_constant(bop_i->right) && is_literal_list(bop_j->right))
            {
                CypherAstLiteralList *list = (CypherAstLiteralList *) bop_j->right;
                if (literal_in_list(bop_i->right, list))
                {
                    /* Value in list: IN is redundant, keep EQ */
                    conjuncts[j] = NULL;
                    changed = true;
                }
                else
                {
                    /* Contradiction */
                    return make_literal_false();
                }
                continue;
            }

            /* Case 2: IN + IN on same var.prop — intersect lists */
            if (bop_i->op == CYP_OP_IN && bop_j->op == CYP_OP_IN &&
                is_literal_list(bop_i->right) && is_literal_list(bop_j->right))
            {
                CypherAstLiteralList *list_i = (CypherAstLiteralList *) bop_i->right;
                CypherAstLiteralList *list_j = (CypherAstLiteralList *) bop_j->right;
                CypherAstNode **intersection;
                int int_count = 0;
                int k;

                intersection = palloc(sizeof(CypherAstNode *) * list_i->elements.count);

                for (k = 0; k < list_i->elements.count; k++)
                {
                    if (literal_in_list(list_i->elements.items[k], list_j))
                        intersection[int_count++] = list_i->elements.items[k];
                }

                if (int_count == 0)
                {
                    /* Empty intersection — contradiction */
                    pfree(intersection);
                    return make_literal_false();
                }

                if (int_count == 1)
                {
                    /* Single element — replace both with equality */
                    CypherAstBinaryOp *eq = MAKE_AST(CypherAstBinaryOp,
                                                      CYP_AST_BINARY_OP, 0, 0);
                    eq->op = CYP_OP_EQ;
                    eq->left = bop_i->left;
                    eq->right = intersection[0];
                    conjuncts[i] = (CypherAstNode *) eq;
                    conjuncts[j] = NULL;
                    changed = true;
                    pfree(intersection);
                }
                else if (int_count < list_i->elements.count ||
                         int_count < list_j->elements.count)
                {
                    /* Shrunk list — replace i with intersection, drop j */
                    CypherAstLiteralList *new_list =
                        MAKE_AST(CypherAstLiteralList, CYP_AST_LITERAL_LIST, 0, 0);
                    CypherAstBinaryOp *narrowed =
                        planner_ast_copy(bop_i, sizeof(CypherAstBinaryOp));

                    new_list->elements.items = intersection;
                    new_list->elements.count = int_count;
                    new_list->elements.capacity = list_i->elements.count;
                    narrowed->right = (CypherAstNode *) new_list;
                    conjuncts[i] = (CypherAstNode *) narrowed;
                    conjuncts[j] = NULL;
                    changed = true;
                }
                else
                {
                    /* Lists identical — just drop the duplicate */
                    conjuncts[j] = NULL;
                    changed = true;
                    pfree(intersection);
                }
                break;  /* i is consumed/modified */
            }

            /* Case 3: EQ + EQ on same var.prop */
            if (bop_i->op == CYP_OP_EQ && bop_j->op == CYP_OP_EQ &&
                is_literal_constant(bop_i->right) && is_literal_constant(bop_j->right))
            {
                if (literals_equal(bop_i->right, bop_j->right))
                {
                    /* Same value — drop duplicate */
                    conjuncts[j] = NULL;
                    changed = true;
                }
                else
                {
                    /* Different values — contradiction */
                    return make_literal_false();
                }
                continue;
            }

            /* Case 4: Range + IN on same var.prop — filter IN list by range */
            if ((bop_i->op == CYP_OP_LT || bop_i->op == CYP_OP_LTE ||
                 bop_i->op == CYP_OP_GT || bop_i->op == CYP_OP_GTE) &&
                bop_j->op == CYP_OP_IN &&
                is_literal_constant(bop_i->right) && is_literal_list(bop_j->right))
            {
                /* Keep both — range filtering of IN lists is complex and
                 * the SQL engine handles this well.  The simpler cases
                 * (EQ+IN, IN+IN) cover an IN list narrowed by another
                 * condition on the same property. */
            }
        }
    }

    if (!changed)
        return where;

    {
        CypherAstNode *result = rebuild_conjunction(conjuncts, count);
        /* All conjuncts eliminated (shouldn't happen, but be safe) */
        return result ? result : where;
    }
}

/* ============================================================================
 * WHERE Predicate Pushdown into Expand SQL
 *
 * Walks a WHERE conjunction, identifies predicates of the form
 *   var.prop = constant   |   var.prop IN [list]   |   var.prop <> constant
 * where var matches an Expand's dst_var or edge_var, and pushes them
 * into the Expand node's dst_where_expr / edge_where_expr fields.
 * The pushed predicates are also generated as SQL WHERE clauses in the
 * executor, reducing rows at the database level.
 *
 * The residual Filter keeps every predicate except those a strip pass
 * proves the SQL decides (strip_pushed_scalar_preds and its siblings,
 * run by plan_match).
 * ============================================================================ */

/*
 * A Limit, a Skip or a PathSelect bounds the rows: a predicate below one
 * filters the rows it chooses from, not the rows it keeps, so the finders
 * that pick a predicate's target stop at one.  A later clause's WHERE, a
 * WITH's own WHERE after its ORDER BY / SKIP / LIMIT, or a GQL selector's
 * MATCH WHERE on the path, stays a Filter above it.  (Sort and Distinct
 * pass every variable on unchanged, and a predicate on one commutes with
 * them.  An Aggregate passes on only its grouping keys, and a Project only
 * its items: see plan_ends_scope.)
 */
static bool
plan_bounds_rows(const CypherPlanNode *plan)
{
    return plan->tag == CYP_PLAN_LIMIT || plan->tag == CYP_PLAN_SKIP ||
           plan->tag == CYP_PLAN_PATH_SELECT;
}

/*
 * Does this node write -- its own operation, or a plan it holds (a
 * FOREACH's updates, a CALL subquery's body, a WHEN/ELSE arm) -- by the
 * classifier plexaridb.allowed_operations uses, an unclassified node
 * counting as a write?  The node alone, not its child.  A write is seen by
 * the rest of the statement, so nothing above one moves below it: a
 * predicate pushed past it would be tested before the write, and would
 * narrow the rows the write runs on.  The finders that pick a pushed
 * predicate's target stop at one, as at a node that bounds the rows.
 */
static bool
plan_node_writes(const CypherPlanNode *plan)
{
    int         i;

    if (cypher_plan_operation(plan) != 0)
        return true;
    switch (plan->tag)
    {
        case CYP_PLAN_FOREACH:
        {
            const CypherPlanForeach *pf = (const CypherPlanForeach *) plan;

            for (i = 0; i < pf->update_count; i++)
                if (pf->update_plans[i] != NULL &&
                    !cypher_plan_reads_only(pf->update_plans[i]))
                    return true;
            return false;
        }
        case CYP_PLAN_CALL_SUBQUERY:
            return !cypher_plan_reads_only(((const CypherPlanCallSubquery *) plan)->inner_plan);
        case CYP_PLAN_WHEN_ELSE:
        {
            const CypherPlanWhenElse *we = (const CypherPlanWhenElse *) plan;

            return !cypher_plan_reads_only(we->then_plan) ||
                   !cypher_plan_reads_only(we->else_plan);
        }
        default:
            return false;
    }
}

/*
 * Where a search for a predicate's target goes past `plan` on its right.
 * An Optional's right child is an OPTIONAL MATCH's pattern: its own WHERE
 * was placed there before the wrapper existed (plan_match), so a search
 * that reaches an Optional places a later clause's predicate, and one
 * placed in the pattern would decide which optional binds occur rather
 * than which rows survive -- a row whose optional variables are null
 * would pass it.  The search stops there; the predicate stays a Filter
 * above the Optional.  (Its left child is the input, which every row
 * keeps.)
 */
/*
 * The floor of a search that starts inside an Optional's right child.
 * That subtree is the OPTIONAL MATCH's pattern, and it ends at the same
 * node as the Optional's left child: the input, whose rows the executor
 * runs once and lends to the pattern.  A predicate the OPTIONAL MATCH's
 * WHERE holds decides which optional binds occur; placed on the input it
 * would drop the input rows themselves, which must survive with the
 * optional variables null.  While a predicate of the pattern is placed
 * (plan_match) or moved down (cypher_optimize_plan), this is the input,
 * and every search for a target stops there.  NULL elsewhere.
 */
static const CypherPlanNode *plan_push_floor = NULL;

static CypherPlanNode *
plan_search_right(const CypherPlanNode *plan)
{
    return plan->tag == CYP_PLAN_OPTIONAL ? NULL : plan->right_child;
}

/* ----------------------------------------------------------------
 * Where a name's scope ends
 *
 * A WITH hands on only what it projects.  Above it, a name it dropped
 * may be bound again by a later clause, and a name it renamed
 * (`WITH b AS a`) is another value.  The variable table has one entry per
 * name and plan nodes name their variables by text, so a search for a
 * predicate's target, or a sort key's, that walks down through the WITH
 * reaches the earlier binding: the predicate filtered the old rows, was
 * stripped from the Filter as pushed, and the new binding went
 * unfiltered.  A search stops at a node that ends the scope of the name
 * it looks for, or of any name the predicate reads (`n.k = x` reads x
 * where it is pushed).  Every search for a target by name goes through
 * plan_ends_scope_for: the finders below at each node, the walks in
 * cypher_optimize_plan through plan_chain_ends_scope.  The searches run
 * before optimize_dead_variables, which removes identity Projects.
 * ---------------------------------------------------------------- */

/* Does an item hand `name` on unchanged (`a`, `a AS a`)? */
static bool
items_hand_on(const CypherProjectItem *items, int count, const char *name)
{
    int         i;

    for (i = 0; i < count; i++)
    {
        const CypherAstNode *e = items[i].expr ? items[i].expr->ast_expr : NULL;

        if (items[i].alias != NULL && strcmp(items[i].alias, name) == 0 &&
            e != NULL && e->tag == CYP_AST_IDENT &&
            strcmp(((const CypherAstIdent *) e)->name, name) == 0)
            return true;
    }
    return false;
}

/*
 * Is `name` above this node not the binding it is below?  A Project with
 * items hands on only the names an item passes unchanged; an item-less
 * Project (the reset above a WITH's WHERE) ends the names it clears; an
 * Aggregate hands on only its grouping keys.  `*` hands on everything.
 */
static bool
plan_ends_scope(const CypherPlanNode *plan, const char *name)
{
    if (plan->tag == CYP_PLAN_PROJECT)
    {
        const CypherPlanProject *pj = (const CypherPlanProject *) plan;
        int         i;

        if (pj->return_star)
            return false;
        if (pj->clear_names != NULL)
            for (i = 0; i < pj->clear_slot_count; i++)
                if (pj->clear_names[i] != NULL &&
                    strcmp(pj->clear_names[i], name) == 0)
                    return true;
        return pj->item_count > 0 &&
            !items_hand_on(pj->items, pj->item_count, name);
    }
    if (plan->tag == CYP_PLAN_AGGREGATE)
    {
        const CypherPlanAggregate *ag = (const CypherPlanAggregate *) plan;

        return !items_hand_on(ag->group_keys, ag->group_count, name);
    }
    return false;
}

/* The names an enclosing expression binds for its body (a comprehension's
 * variable, a reduce accumulator): inside it they are not the outer
 * names. */
typedef struct ScopeLocal
{
    const char *name;
    const struct ScopeLocal *next;
} ScopeLocal;

static bool
scope_local_has(const ScopeLocal *l, const char *name)
{
    for (; l != NULL; l = l->next)
        if (l->name != NULL && strcmp(l->name, name) == 0)
            return true;
    return false;
}

static bool expr_reads_ended_name(const CypherAstNode *expr,
                                  const CypherPlanNode *plan,
                                  const ScopeLocal *locals);

static bool
list_reads_ended_name(const CypherAstList *list, const CypherPlanNode *plan,
                      const ScopeLocal *locals)
{
    int         i;

    for (i = 0; i < list->count; i++)
        if (expr_reads_ended_name(list->items[i], plan, locals))
            return true;
    return false;
}

static bool
name_ended(const char *name, const CypherPlanNode *plan,
           const ScopeLocal *locals)
{
    return name != NULL && !scope_local_has(locals, name) &&
        plan_ends_scope(plan, name);
}

/*
 * Does the expression read a name whose scope ends at `plan` (a Project
 * or an Aggregate)?  A pattern's names all count as reads -- which of them
 * the pattern introduces is not known here, and counting one only stops a
 * search.  A form not listed, and a subquery with a body of clauses,
 * answer yes: the safe direction.
 */
static bool
expr_reads_ended_name(const CypherAstNode *expr, const CypherPlanNode *plan,
                      const ScopeLocal *locals)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    if (expr == NULL)
        return false;

    switch (expr->tag)
    {
        case CYP_AST_IDENT:
            return name_ended(((const CypherAstIdent *) expr)->name, plan,
                              locals);
        case CYP_AST_LITERAL_INT:
        case CYP_AST_LITERAL_FLOAT:
        case CYP_AST_LITERAL_STRING:
        case CYP_AST_LITERAL_BOOL:
        case CYP_AST_LITERAL_NULL:
        case CYP_AST_PARAM:
            return false;
        case CYP_AST_LITERAL_LIST:
            return list_reads_ended_name(
                &((const CypherAstLiteralList *) expr)->elements, plan, locals);
        case CYP_AST_LITERAL_MAP:
            return list_reads_ended_name(
                &((const CypherAstLiteralMap *) expr)->entries, plan, locals);
        case CYP_AST_MAP_ENTRY:
            return expr_reads_ended_name(
                ((const CypherAstMapEntry *) expr)->value, plan, locals);
        case CYP_AST_PROP_ACCESS:
            return expr_reads_ended_name(
                ((const CypherAstPropAccess *) expr)->expr, plan, locals);
        case CYP_AST_BINARY_OP:
        case CYP_AST_COMPARISON:
            {
                const CypherAstBinaryOp *b = (const CypherAstBinaryOp *) expr;

                return expr_reads_ended_name(b->left, plan, locals) ||
                    expr_reads_ended_name(b->right, plan, locals);
            }
        case CYP_AST_UNARY_OP:
            return expr_reads_ended_name(
                ((const CypherAstUnaryOp *) expr)->operand, plan, locals);
        case CYP_AST_FUNC_CALL:
            return list_reads_ended_name(
                &((const CypherAstFuncCall *) expr)->args, plan, locals);
        case CYP_AST_CASE:
            {
                const CypherAstCase *c = (const CypherAstCase *) expr;

                return expr_reads_ended_name(c->test_expr, plan, locals) ||
                    list_reads_ended_name(&c->whens, plan, locals) ||
                    expr_reads_ended_name(c->else_expr, plan, locals);
            }
        case CYP_AST_CASE_WHEN:
            {
                const CypherAstCaseWhen *w = (const CypherAstCaseWhen *) expr;

                return expr_reads_ended_name(w->when_expr, plan, locals) ||
                    expr_reads_ended_name(w->then_expr, plan, locals);
            }
        case CYP_AST_SUBSCRIPT:
            {
                const CypherAstSubscript *s = (const CypherAstSubscript *) expr;

                return expr_reads_ended_name(s->expr, plan, locals) ||
                    expr_reads_ended_name(s->index, plan, locals);
            }
        case CYP_AST_SLICE:
            {
                const CypherAstSlice *s = (const CypherAstSlice *) expr;

                return expr_reads_ended_name(s->expr, plan, locals) ||
                    expr_reads_ended_name(s->start, plan, locals) ||
                    expr_reads_ended_name(s->end, plan, locals);
            }
        case CYP_AST_TYPE_CAST:
            return expr_reads_ended_name(
                ((const CypherAstTypeCast *) expr)->expr, plan, locals);
        case CYP_AST_LABEL_CHECK:
            return expr_reads_ended_name(
                ((const CypherAstLabelCheck *) expr)->expr, plan, locals);
        case CYP_AST_MAP_PROJECTION:
            {
                const CypherAstMapProjection *m =
                    (const CypherAstMapProjection *) expr;

                return expr_reads_ended_name(m->source, plan, locals) ||
                    list_reads_ended_name(&m->entries, plan, locals);
            }
        case CYP_AST_LIST_COMP:
            {
                const CypherAstListComp *lc = (const CypherAstListComp *) expr;
                ScopeLocal  inner = {lc->variable, locals};

                return expr_reads_ended_name(lc->list_expr, plan, locals) ||
                    expr_reads_ended_name(lc->where_expr, plan, &inner) ||
                    expr_reads_ended_name(lc->map_expr, plan, &inner);
            }
        case CYP_AST_QUANTIFIED_EXPR:
            {
                const CypherAstQuantifiedExpr *q =
                    (const CypherAstQuantifiedExpr *) expr;
                ScopeLocal  inner = {q->variable, locals};

                return expr_reads_ended_name(q->list_expr, plan, locals) ||
                    expr_reads_ended_name(q->where_expr, plan, &inner);
            }
        case CYP_AST_REDUCE:
            {
                const CypherAstReduce *r = (const CypherAstReduce *) expr;
                ScopeLocal  acc = {r->accumulator, locals};
                ScopeLocal  var = {r->variable, &acc};

                return expr_reads_ended_name(r->init_expr, plan, locals) ||
                    expr_reads_ended_name(r->list_expr, plan, locals) ||
                    expr_reads_ended_name(r->expr, plan, &var);
            }
        case CYP_AST_ALLREDUCE:
            {
                const CypherAstAllReduce *r = (const CypherAstAllReduce *) expr;
                ScopeLocal  acc = {r->accumulator, locals};
                ScopeLocal  var = {r->variable, &acc};

                return expr_reads_ended_name(r->init_expr, plan, locals) ||
                    expr_reads_ended_name(r->list_expr, plan, locals) ||
                    expr_reads_ended_name(r->expr, plan, &var) ||
                    expr_reads_ended_name(r->predicate, plan, &var);
            }
        case CYP_AST_PATTERN:
            return list_reads_ended_name(
                &((const CypherAstPattern *) expr)->paths, plan, locals);
        case CYP_AST_PATTERN_PATH:
            {
                const CypherAstPatternPath *pp =
                    (const CypherAstPatternPath *) expr;

                return name_ended(pp->variable, plan, locals) ||
                    list_reads_ended_name(&pp->elements, plan, locals);
            }
        case CYP_AST_NODE_PATTERN:
            {
                const CypherAstNodePattern *np =
                    (const CypherAstNodePattern *) expr;

                return name_ended(np->variable, plan, locals) ||
                    expr_reads_ended_name(np->properties, plan, locals);
            }
        case CYP_AST_REL_PATTERN:
            {
                const CypherAstRelPattern *rp =
                    (const CypherAstRelPattern *) expr;

                return name_ended(rp->variable, plan, locals) ||
                    expr_reads_ended_name(rp->properties, plan, locals) ||
                    expr_reads_ended_name(rp->min_hops, plan, locals) ||
                    expr_reads_ended_name(rp->max_hops, plan, locals);
            }
        case CYP_AST_MATCH:
            {
                const CypherAstMatch *m = (const CypherAstMatch *) expr;

                return expr_reads_ended_name(m->pattern, plan, locals) ||
                    expr_reads_ended_name(m->where, plan, locals);
            }
        case CYP_AST_PATTERN_COMP:
            {
                const CypherAstPatternComp *pc =
                    (const CypherAstPatternComp *) expr;

                return expr_reads_ended_name(pc->pattern, plan, locals) ||
                    expr_reads_ended_name(pc->where_expr, plan, locals) ||
                    expr_reads_ended_name(pc->map_expr, plan, locals);
            }
        case CYP_AST_EXISTS_SUBQUERY:
        case CYP_AST_COUNT_SUBQUERY:
            {
                const CypherAstExistsSubquery *es =
                    (const CypherAstExistsSubquery *) expr;

                if (es->inner_query != NULL)
                    return true;
                return expr_reads_ended_name(es->pattern, plan, locals) ||
                    expr_reads_ended_name(es->where, plan, locals) ||
                    list_reads_ended_name(&es->match_clauses, plan, locals);
            }
        default:
            return true;
    }
}

/*
 * Does `plan` end the scope of `name`, or of a name `reads` reads?  reads
 * is the predicate being placed (NULL: only the name, as for a hint).
 */
static bool
plan_ends_scope_for(const CypherPlanNode *plan, const char *name,
                    const CypherAstNode *reads)
{
    if (plan->tag != CYP_PLAN_PROJECT && plan->tag != CYP_PLAN_AGGREGATE)
        return false;
    return (name != NULL && plan_ends_scope(plan, name)) ||
        (reads != NULL && expr_reads_ended_name(reads, plan, NULL));
}

/*
 * Does a node on the child chain from `top` down to `bottom` (exclusive)
 * end the scope of a name `reads` reads?  For the walks in
 * cypher_optimize_plan that step past Projects to a target: a key or a
 * predicate read there must mean what it means where it was written.
 */
static bool
plan_chain_ends_scope(const CypherPlanNode *top, const CypherPlanNode *bottom,
                      const CypherAstNode *reads)
{
    const CypherPlanNode *walk;

    for (walk = top; walk != NULL && walk != bottom; walk = walk->child)
        if (plan_ends_scope_for(walk, NULL, reads))
            return true;
    return false;
}

/*
 * Find an Expand node in the plan tree whose dst_var matches var_name.
 */
static CypherPlanExpand *
find_expand_for_dst_var(CypherPlanNode *plan, const char *var_name,
                        const CypherAstNode *reads)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (plan == NULL || plan == plan_push_floor || var_name == NULL || plan_bounds_rows(plan) ||
        plan_node_writes(plan) ||
        plan_ends_scope_for(plan, var_name, reads))
        return NULL;

    if (plan->tag == CYP_PLAN_EXPAND)
    {
        CypherPlanExpand *exp = (CypherPlanExpand *) plan;
        if (exp->dst_var && strcmp(exp->dst_var, var_name) == 0)
            return exp;
    }

    {
        CypherPlanExpand *found = find_expand_for_dst_var(plan->child, var_name, reads);
        if (found)
            return found;
    }

    return find_expand_for_dst_var(plan_search_right(plan), var_name, reads);
}

/*
 * Find an Expand node in the plan tree whose edge_var matches var_name.
 */
static CypherPlanExpand *
find_expand_for_edge_var(CypherPlanNode *plan, const char *var_name,
                         const CypherAstNode *reads)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (plan == NULL || plan == plan_push_floor || var_name == NULL || plan_bounds_rows(plan) ||
        plan_node_writes(plan) ||
        plan_ends_scope_for(plan, var_name, reads))
        return NULL;

    if (plan->tag == CYP_PLAN_EXPAND)
    {
        CypherPlanExpand *exp = (CypherPlanExpand *) plan;
        if (exp->edge_var && strcmp(exp->edge_var, var_name) == 0)
            return exp;
    }

    {
        CypherPlanExpand *found = find_expand_for_edge_var(plan->child, var_name, reads);
        if (found)
            return found;
    }

    return find_expand_for_edge_var(plan_search_right(plan), var_name, reads);
}

/*
 * Find a ScanNodes node in the plan tree whose variable matches var_name.
 */
static CypherPlanScanNodes *
find_scan_for_var(CypherPlanNode *plan, const char *var_name,
                  const CypherAstNode *reads)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (plan == NULL || plan == plan_push_floor || var_name == NULL || plan_bounds_rows(plan) ||
        plan_node_writes(plan) ||
        plan_ends_scope_for(plan, var_name, reads))
        return NULL;

    if (plan->tag == CYP_PLAN_SCAN_NODES)
    {
        CypherPlanScanNodes *scan = (CypherPlanScanNodes *) plan;
        if (scan->variable && strcmp(scan->variable, var_name) == 0)
            return scan;
    }

    {
        CypherPlanScanNodes *found = find_scan_for_var(plan->child, var_name, reads);
        if (found)
            return found;
    }

    return find_scan_for_var(plan_search_right(plan), var_name, reads);
}

/*
 * Find a VarExpand node in the plan tree whose dst_var matches var_name.
 */
static CypherPlanVarExpand *
find_varexpand_for_dst_var(CypherPlanNode *plan, const char *var_name,
                           const CypherAstNode *reads)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (plan == NULL || plan == plan_push_floor || var_name == NULL || plan_bounds_rows(plan) ||
        plan_node_writes(plan) ||
        plan_ends_scope_for(plan, var_name, reads))
        return NULL;

    if (plan->tag == CYP_PLAN_VAR_EXPAND)
    {
        CypherPlanVarExpand *vexp = (CypherPlanVarExpand *) plan;
        if (vexp->dst_var && strcmp(vexp->dst_var, var_name) == 0)
            return vexp;
    }

    {
        CypherPlanVarExpand *found = find_varexpand_for_dst_var(plan->child, var_name, reads);
        if (found)
            return found;
    }

    return find_varexpand_for_dst_var(plan_search_right(plan), var_name, reads);
}

/*
 * Find a VarExpand node in the plan tree whose edge_var matches var_name.
 */
static CypherPlanVarExpand *
find_varexpand_for_edge_var(CypherPlanNode *plan, const char *var_name,
                            const CypherAstNode *reads)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (plan == NULL || plan == plan_push_floor || var_name == NULL || plan_bounds_rows(plan) ||
        plan_node_writes(plan) ||
        plan_ends_scope_for(plan, var_name, reads))
        return NULL;

    if (plan->tag == CYP_PLAN_VAR_EXPAND)
    {
        CypherPlanVarExpand *vexp = (CypherPlanVarExpand *) plan;
        if (vexp->edge_var && strcmp(vexp->edge_var, var_name) == 0)
            return vexp;
    }

    {
        CypherPlanVarExpand *found = find_varexpand_for_edge_var(plan->child, var_name, reads);
        if (found)
            return found;
    }

    return find_varexpand_for_edge_var(plan_search_right(plan), var_name, reads);
}

/*
 * Find a VarExpand node in the plan tree whose path_var matches var_name.
 * Used to detect ALL(x IN nodes(path_var) WHERE ...) patterns.
 */
static CypherPlanVarExpand *
find_varexpand_for_path_var(CypherPlanNode *plan, const char *var_name,
                            const CypherAstNode *reads)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (plan == NULL || plan == plan_push_floor || var_name == NULL || plan_bounds_rows(plan) ||
        plan_node_writes(plan) ||
        plan_ends_scope_for(plan, var_name, reads))
        return NULL;

    if (plan->tag == CYP_PLAN_VAR_EXPAND)
    {
        CypherPlanVarExpand *vexp = (CypherPlanVarExpand *) plan;
        if (vexp->path_var && strcmp(vexp->path_var, var_name) == 0)
            return vexp;
    }

    {
        CypherPlanVarExpand *found = find_varexpand_for_path_var(plan->child, var_name, reads);
        if (found)
            return found;
    }

    return find_varexpand_for_path_var(plan_search_right(plan), var_name, reads);
}

/*
 * Check if an expression is a literal constant (string, int, float, bool).
 */
static bool
is_literal_constant(CypherAstNode *expr)
{
    if (!expr)
        return false;
    return (expr->tag == CYP_AST_LITERAL_STRING ||
            expr->tag == CYP_AST_LITERAL_INT ||
            expr->tag == CYP_AST_LITERAL_FLOAT ||
            expr->tag == CYP_AST_LITERAL_BOOL);
}

/*
 * Pushdown-eligibility check that also accepts CYP_AST_PARAM nodes
 * generated by the plan-cache literal-normalization walker (the
 * `_pdb_lit_N` namespace).  These resolve to scalar literals at
 * SQL-emit time via the lit_params snapshot in cypher_exec_helpers.c —
 * emitters that consume this flag must have a PARAM case in their
 * literal switch.
 *
 * Use this in pushdown gates that route to PARAM-aware emitters
 * (append_pushed_where_sql, append_composite_where_sql).  Don't
 * use it in places that consume the AST literal directly without
 * SQL emission — those still need is_literal_constant.
 */
static bool
is_pushable_literal_or_param(CypherAstNode *expr)
{
    if (is_literal_constant(expr))
        return true;
    return (expr != NULL && expr->tag == CYP_AST_PARAM);
}

/*
 * Check if a list expression contains only literal constants.
 */
static bool
is_literal_list(CypherAstNode *expr)
{
    CypherAstLiteralList *list;
    int i;

    if (!expr || expr->tag != CYP_AST_LITERAL_LIST)
        return false;

    list = (CypherAstLiteralList *) expr;
    for (i = 0; i < list->elements.count; i++)
    {
        if (!is_literal_constant(list->elements.items[i]))
            return false;
    }
    return true;
}

/*
 * Create an AND node combining two expressions.
 */
static CypherAstNode *
make_and_node(CypherAstNode *left, CypherAstNode *right)
{
    CypherAstBinaryOp *bop = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP,
                                       0, 0);
    bop->op = CYP_OP_AND;
    bop->left = left;
    bop->right = right;
    return (CypherAstNode *) bop;
}

/*
 * Check if an AST expression contains an expensive pattern predicate
 * (EXISTS subquery, COUNT subquery, or pattern comprehension).
 *
 * Used by the filter-split optimization to separate cheap scalar predicates
 * from expensive pattern predicates so scalars evaluate first.
 */
static bool
contains_pattern_predicate(CypherAstNode *expr)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL)
        return false;

    switch (expr->tag)
    {
        case CYP_AST_EXISTS_SUBQUERY:
        case CYP_AST_COUNT_SUBQUERY:
        case CYP_AST_COLLECT_SUBQUERY:
        case CYP_AST_PATTERN_COMP:
            return true;

        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *uop = (CypherAstUnaryOp *) expr;
            return contains_pattern_predicate(uop->operand);
        }

        case CYP_AST_BINARY_OP:
        {
            CypherAstBinaryOp *bop = (CypherAstBinaryOp *) expr;
            return contains_pattern_predicate(bop->left) ||
                   contains_pattern_predicate(bop->right);
        }

        default:
            return false;
    }
}

/*
 * Collect AND-conjuncts from a WHERE expression into two groups:
 *   - scalar_parts: conjuncts without pattern predicates (cheap)
 *   - pattern_parts: conjuncts containing pattern predicates (expensive)
 *
 * Only splits on top-level AND. OR and nested AND inside non-AND ops stay
 * as a single conjunct.
 *
 * Returns true if a useful split was found (both groups non-empty).
 */
static bool
split_where_scalar_pattern(CypherAstNode *where,
                           CypherAstNode **scalar_out,
                           CypherAstNode **pattern_out)
{
    CypherAstNode *scalar_chain = NULL;
    CypherAstNode *pattern_chain = NULL;

    /* Collect all top-level AND-conjuncts into a flat list */
#define MAX_CONJUNCTS 64
    CypherAstNode *conjuncts[MAX_CONJUNCTS];
    int nconjuncts = 0;

    /* Stack-based flattening of AND tree */
    CypherAstNode *stack[MAX_CONJUNCTS];
    int stack_top = 0;
    stack[stack_top++] = where;

    while (stack_top > 0 && nconjuncts < MAX_CONJUNCTS)
    {
        CypherAstNode *cur = stack[--stack_top];
        if (cur == NULL)
            continue;
        if (cur->tag == CYP_AST_BINARY_OP)
        {
            CypherAstBinaryOp *bop = (CypherAstBinaryOp *) cur;
            if (bop->op == CYP_OP_AND)
            {
                if (stack_top + 2 <= MAX_CONJUNCTS)
                {
                    stack[stack_top++] = bop->right;
                    stack[stack_top++] = bop->left;
                }
                continue;
            }
        }
        conjuncts[nconjuncts++] = cur;
    }

    if (nconjuncts < 2)
        return false;

    /* Classify each conjunct */
    {
    int i;
    for (i = 0; i < nconjuncts; i++)
    {
        if (contains_pattern_predicate(conjuncts[i]))
        {
            if (pattern_chain == NULL)
                pattern_chain = conjuncts[i];
            else
                pattern_chain = make_and_node(pattern_chain, conjuncts[i]);
        }
        else
        {
            if (scalar_chain == NULL)
                scalar_chain = conjuncts[i];
            else
                scalar_chain = make_and_node(scalar_chain, conjuncts[i]);
        }
    }
    }

    /* Only useful if both groups have at least one predicate */
    if (scalar_chain == NULL || pattern_chain == NULL)
        return false;

    *scalar_out = scalar_chain;
    *pattern_out = pattern_chain;
    return true;
#undef MAX_CONJUNCTS
}

/*
 * Extract the variable name from a leaf predicate (var.prop op const,
 * IS NULL/IS NOT NULL, or reversed const = var.prop).
 *
 * Returns true if extraction succeeded and sets *var_out to the variable name.
 */
/* `var.prop IN <ident>` with a list bound by an earlier clause.  Pushable
 * to an Expand's destination on the conjunct path only: the renderer
 * inlines the list when the batch it renders for carries one value
 * (every row the same list) and emits nothing otherwise, and the
 * residual Filter keeps the predicate either way (the strip pass is
 * literal-only), so a declined render costs nothing but the pushdown.
 * Not offered to the OR pushdown, whose rendering cannot decline one
 * arm. */
static bool
extract_bound_list_in_var(CypherAstNode *expr, const char **var_out)
{
    CypherAstBinaryOp *bop;
    CypherAstPropAccess *pa;

    if (expr == NULL || expr->tag != CYP_AST_BINARY_OP)
        return false;
    bop = (CypherAstBinaryOp *) expr;
    if (bop->op != CYP_OP_IN || bop->left == NULL || bop->right == NULL ||
        bop->left->tag != CYP_AST_PROP_ACCESS ||
        bop->right->tag != CYP_AST_IDENT)
        return false;
    pa = (CypherAstPropAccess *) bop->left;
    if (pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT)
        return false;
    if (strcmp(((CypherAstIdent *) pa->expr)->name,
               ((CypherAstIdent *) bop->right)->name) == 0)
        return false;
    *var_out = ((CypherAstIdent *) pa->expr)->name;
    return true;
}

static bool
extract_leaf_predicate_var(CypherAstNode *expr, const char **var_out)
{
    if (!expr)
        return false;

    /* Binary op: var.prop op const */
    if (expr->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop = (CypherAstBinaryOp *) expr;
        CypherAstPropAccess *pa;

        /* Must be a pushable operator (ARRAY_CONTAINS: a reversed IN as
         * normalize_reversed_leaf leaves it) */
        if (bop->op != CYP_OP_EQ && bop->op != CYP_OP_NEQ &&
            bop->op != CYP_OP_LT && bop->op != CYP_OP_GT &&
            bop->op != CYP_OP_LTE && bop->op != CYP_OP_GTE &&
            bop->op != CYP_OP_IN && bop->op != CYP_OP_ARRAY_CONTAINS &&
            bop->op != CYP_OP_STARTS_WITH && bop->op != CYP_OP_ENDS_WITH &&
            bop->op != CYP_OP_CONTAINS && bop->op != CYP_OP_REGEX_MATCH)
            return false;

        /* Left side: var.prop */
        if (bop->left && bop->left->tag == CYP_AST_PROP_ACCESS)
            pa = (CypherAstPropAccess *) bop->left;
        /* Reversed: const = var.prop */
        else if ((bop->op == CYP_OP_EQ || bop->op == CYP_OP_NEQ) &&
                 bop->right && bop->right->tag == CYP_AST_PROP_ACCESS &&
                 is_literal_constant(bop->left))
            pa = (CypherAstPropAccess *) bop->right;
        /* Reversed IN: const IN var.prop → array containment */
        else if (bop->op == CYP_OP_IN &&
                 is_literal_constant(bop->left) &&
                 bop->right && bop->right->tag == CYP_AST_PROP_ACCESS)
        {
            pa = (CypherAstPropAccess *) bop->right;
            if (!pa->expr || pa->expr->tag != CYP_AST_IDENT)
                return false;
            *var_out = ((CypherAstIdent *) pa->expr)->name;
            return true;
        }
        else
            return false;

        if (!pa->expr || pa->expr->tag != CYP_AST_IDENT)
            return false;

        /* Right side must be constant, literal list, or PARAM.  The
         * PARAM case lets OR-pushdown consume normalized predicates
         * and emit them through the PARAM-aware path. */
        if (bop->left->tag == CYP_AST_PROP_ACCESS)
        {
            if (bop->op == CYP_OP_IN)
            {
                if (!is_literal_list(bop->right))
                    return false;
            }
            else if (bop->op == CYP_OP_STARTS_WITH || bop->op == CYP_OP_ENDS_WITH ||
                     bop->op == CYP_OP_CONTAINS || bop->op == CYP_OP_REGEX_MATCH)
            {
                if (!bop->right || bop->right->tag != CYP_AST_LITERAL_STRING)
                    return false;
            }
            else if (!is_pushable_literal_or_param(bop->right))
                return false;
        }

        *var_out = ((CypherAstIdent *) pa->expr)->name;
        return true;
    }

    /* Unary op: var.prop IS NULL / IS NOT NULL */
    if (expr->tag == CYP_AST_UNARY_OP)
    {
        CypherAstUnaryOp *uop = (CypherAstUnaryOp *) expr;
        CypherAstPropAccess *pa;

        if (uop->op != CYP_UNARY_IS_NULL && uop->op != CYP_UNARY_IS_NOT_NULL)
            return false;
        if (!uop->operand || uop->operand->tag != CYP_AST_PROP_ACCESS)
            return false;

        pa = (CypherAstPropAccess *) uop->operand;
        if (!pa->expr || pa->expr->tag != CYP_AST_IDENT)
            return false;

        *var_out = ((CypherAstIdent *) pa->expr)->name;
        return true;
    }

    return false;
}

/*
 * Check if an OR expression tree is pushable: all leaf predicates must
 * reference the same variable and be individually pushable patterns.
 * Handles nested OR and AND within OR branches.
 *
 * Returns true if pushable and sets *var_out to the common variable name.
 */
static bool
or_all_pushable_same_var(CypherAstNode *expr, const char **var_out)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (!expr)
        return false;

    if (expr->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop = (CypherAstBinaryOp *) expr;

        /* OR or AND: both sides must reference the same variable */
        if (bop->op == CYP_OP_OR || bop->op == CYP_OP_AND)
        {
            const char *left_var = NULL;
            const char *right_var = NULL;

            if (!or_all_pushable_same_var(bop->left, &left_var))
                return false;
            if (!or_all_pushable_same_var(bop->right, &right_var))
                return false;
            if (strcmp(left_var, right_var) != 0)
                return false;

            *var_out = left_var;
            return true;
        }
    }

    /* Leaf predicate: extract variable */
    return extract_leaf_predicate_var(expr, var_out);
}

/*
 * Check if an expression tree contains an OR with at least one
 * equality branch on a JSONB property.  Used for EXPLAIN [bitmap-or-hint]
 * annotation.  Returns true if any OR branch is prop = literal.
 */
static bool
has_or_eq_branch(CypherAstNode *expr)
{
    CypherAstBinaryOp *bop;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (!expr || expr->tag != CYP_AST_BINARY_OP)
        return false;

    bop = (CypherAstBinaryOp *) expr;

    if (bop->op == CYP_OP_OR)
    {
        /* Check if either child is an equality or contains nested OR equalities */
        if (has_or_eq_branch(bop->left) || has_or_eq_branch(bop->right))
            return true;

        /* Check if either direct child is an equality on a prop */
        if (bop->left && bop->left->tag == CYP_AST_BINARY_OP)
        {
            CypherAstBinaryOp *lbop = (CypherAstBinaryOp *) bop->left;
            if (lbop->op == CYP_OP_EQ && lbop->left &&
                lbop->left->tag == CYP_AST_PROP_ACCESS)
                return true;
        }
        if (bop->right && bop->right->tag == CYP_AST_BINARY_OP)
        {
            CypherAstBinaryOp *rbop = (CypherAstBinaryOp *) bop->right;
            if (rbop->op == CYP_OP_EQ && rbop->left &&
                rbop->left->tag == CYP_AST_PROP_ACCESS)
                return true;
        }
        return false;
    }

    /* AND: check both sides */
    if (bop->op == CYP_OP_AND)
        return has_or_eq_branch(bop->left) || has_or_eq_branch(bop->right);

    return false;
}

/*
 * The reversed leaf forms a pushed predicate may take -- `const = var.prop`,
 * `const <> var.prop` and `const IN var.prop` -- rewritten in place to the
 * forms the SQL renderer knows: `var.prop = const`, `var.prop <> const` and
 * `var.prop ARRAY_CONTAINS const`.  The evaluator gives ARRAY_CONTAINS
 * IN's semantics (nulls included), so a residual Filter sharing the nodes
 * answers as before.  Returns false, leaving the node alone, for any other
 * shape.  The single-predicate push and the OR push both go through it, so
 * every leaf the OR recognizer admits reaches the renderer in a form it
 * renders.
 */
static bool
normalize_reversed_leaf(CypherAstBinaryOp *bop)
{
    CypherAstNode *tmp;

    if (bop->left == NULL || bop->right == NULL ||
        bop->right->tag != CYP_AST_PROP_ACCESS ||
        !is_literal_constant(bop->left))
        return false;
    if (bop->op != CYP_OP_EQ && bop->op != CYP_OP_NEQ && bop->op != CYP_OP_IN)
        return false;
    tmp = bop->left;
    bop->left = bop->right;
    bop->right = tmp;
    if (bop->op == CYP_OP_IN)
        bop->op = CYP_OP_ARRAY_CONTAINS;
    return true;
}

/* Normalizes every leaf of an AND/OR tree (normalize_reversed_leaf). */
static void
normalize_or_leaves(CypherAstNode *expr)
{
    CypherAstBinaryOp *bop;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL || expr->tag != CYP_AST_BINARY_OP)
        return;
    bop = (CypherAstBinaryOp *) expr;
    if (bop->op == CYP_OP_OR || bop->op == CYP_OP_AND)
    {
        normalize_or_leaves(bop->left);
        normalize_or_leaves(bop->right);
        return;
    }
    if (bop->left != NULL && bop->left->tag != CYP_AST_PROP_ACCESS)
        (void) normalize_reversed_leaf(bop);
}

/*
 * Push a complete OR expression to the appropriate target node by variable name.
 * The OR expression has already been validated by or_all_pushable_same_var().
 *
 * Returns true if pushed successfully.
 */
static bool
push_or_expr_to_target(CypherAstNode *expr, CypherPlanNode *plan,
                       const char *var_name)
{
    CypherPlanExpand *target;

    /* Every branch in a form the renderer knows: a reversed leaf it does
     * not render would leave the OR rendering only its other branches. */
    normalize_or_leaves(expr);

    /* Try Expand dst_var */
    target = find_expand_for_dst_var(plan, var_name, expr);
    if (target)
    {
        if (target->dst_where_expr == NULL)
            target->dst_where_expr = expr;
        else
            target->dst_where_expr = make_and_node(target->dst_where_expr, expr);
        return true;
    }

    /* Try Expand edge_var */
    target = find_expand_for_edge_var(plan, var_name, expr);
    if (target)
    {
        if (target->edge_where_expr == NULL)
            target->edge_where_expr = expr;
        else
            target->edge_where_expr = make_and_node(target->edge_where_expr, expr);
        return true;
    }

    /* Try VarExpand edge_var */
    {
        CypherPlanVarExpand *vexp = find_varexpand_for_edge_var(plan, var_name, expr);
        if (vexp)
        {
            if (vexp->edge_where_expr == NULL)
                vexp->edge_where_expr = expr;
            else
                vexp->edge_where_expr = make_and_node(vexp->edge_where_expr, expr);
            return true;
        }
    }

    /* Try VarExpand dst_var */
    {
        CypherPlanVarExpand *vexp = find_varexpand_for_dst_var(plan, var_name, expr);
        if (vexp)
        {
            if (vexp->dst_where_expr == NULL)
                vexp->dst_where_expr = expr;
            else
                vexp->dst_where_expr = make_and_node(vexp->dst_where_expr, expr);
            return true;
        }
    }

    /* Try ScanNodes */
    {
        CypherPlanScanNodes *scan = find_scan_for_var(plan, var_name, expr);
        if (scan)
        {
            if (scan->scan_where_expr == NULL)
                scan->scan_where_expr = expr;
            else
                scan->scan_where_expr = make_and_node(scan->scan_where_expr, expr);
            return true;
        }
    }

    return false;
}

/*
 * Try to push a single WHERE predicate into a matching Expand node.
 *
 * Handles: var.prop = const, var.prop <> const, var.prop IN [list],
 *          var.prop < const, var.prop > const, var.prop <= const, var.prop >= const,
 *          var.prop STARTS WITH str, var.prop ENDS WITH str,
 *          var.prop CONTAINS str, var.prop =~ regex,
 *          const = var.prop (reversed operands)
 *
 * Returns true if the predicate was pushed.
 */
static bool
try_push_single_predicate(CypherAstNode *expr, CypherPlanNode *plan)
{
    CypherAstBinaryOp *bop;
    CypherAstPropAccess *pa;
    const char *var_name;
    CypherPlanExpand *target;
    CypherAstNode *original_expr = expr;
    bool bound_rhs = false;     /* IDENT RHS, resolved at emit time */

    if (!expr)
        return false;

    /* Peel a NOT wrapper only when the inner is exactly the
     * shape with NOT-emit support: `n.prop IN pdb_sql(...)`.
     * Other NOT-wrapped predicates stay in the residual Filter — the
     * SQL emitters for `properties->>'prop' OP val` don't have a
     * one-line "swap = with <>" pattern (string ops, IN-list etc.
     * each render different SQL), and most aren't worth the planner
     * complexity for the marginal win.
     *
     * When this peels successfully, the ORIGINAL (NOT-wrapped)
     * AST is attached to scan_where_expr / dst_where_expr — the SQL
     * emitter has a matching recognizer that emits
     * `properties->>'prop' NOT IN (<sql>)`. */
    if (expr->tag == CYP_AST_UNARY_OP)
    {
        CypherAstUnaryOp *u = (CypherAstUnaryOp *) expr;
        if (u->op != CYP_UNARY_NOT || !u->operand
            || u->operand->tag != CYP_AST_BINARY_OP)
            return false;
        {
            CypherAstBinaryOp *inner = (CypherAstBinaryOp *) u->operand;
            if (inner->op != CYP_OP_IN
                || !inner->left || inner->left->tag != CYP_AST_PROP_ACCESS
                || !inner->right || inner->right->tag != CYP_AST_FUNC_CALL)
                return false;
            {
                CypherAstFuncCall *fc = (CypherAstFuncCall *) inner->right;
                if (!fc->func_name
                    || pg_strcasecmp(fc->func_name, "pdb_sql") != 0
                    || fc->args.count != 1
                    || !fc->args.items[0]
                    || (fc->args.items[0]->tag != CYP_AST_LITERAL_STRING
                        && fc->args.items[0]->tag != CYP_AST_PARAM))
                    return false;
            }
        }
        expr = u->operand;     /* shape-check the inner below */
        /* original_expr still holds the NOT-wrapped node; that's what
         * gets attached so the SQL emitter can dispatch on the NOT. */
    }

    if (expr->tag != CYP_AST_BINARY_OP)
        return false;

    bop = (CypherAstBinaryOp *) expr;

    /* Handle comparison, string, and regex operators */
    if (bop->op != CYP_OP_EQ && bop->op != CYP_OP_NEQ &&
        bop->op != CYP_OP_LT && bop->op != CYP_OP_GT &&
        bop->op != CYP_OP_LTE && bop->op != CYP_OP_GTE &&
        bop->op != CYP_OP_IN &&
        bop->op != CYP_OP_STARTS_WITH && bop->op != CYP_OP_ENDS_WITH &&
        bop->op != CYP_OP_CONTAINS && bop->op != CYP_OP_REGEX_MATCH)
        return false;

    /* Left side must be var.prop (a reversed leaf is normalized to it) */
    if (!bop->left || bop->left->tag != CYP_AST_PROP_ACCESS)
    {
        if (!normalize_reversed_leaf(bop))
            return false;
    }

    pa = (CypherAstPropAccess *) bop->left;
    if (!pa->expr || pa->expr->tag != CYP_AST_IDENT)
        return false;

    var_name = ((CypherAstIdent *) pa->expr)->name;

    /* Right side must be a constant or literal list.  Equality and
     * comparison RHS may also be a PARAM in the reserved `_pdb_lit_N`
     * namespace; the SQL emitters resolve it at build time.  String
     * ops (STARTS_WITH/ENDS_WITH/CONTAINS/REGEX) still require a
     * literal string AST because their emitters use the literal value
     * to build LIKE patterns inline. */
    if (bop->op == CYP_OP_IN)
    {
        /* Cross-engine: `n.prop IN pdb_sql('SELECT ...')` or
         * `n.prop IN pdb_sql($param)`.  The RHS is a FUNC_CALL with a
         * literal-string OR PARAM arg; the scan-SQL emitter recognizes
         * the shape and renders
         *   AND alias.properties->>'prop' IN (<sql_text>)
         * directly (resolving the PARAM at emit time). */
        if (bop->right && bop->right->tag == CYP_AST_FUNC_CALL)
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) bop->right;
            if (fc->func_name && pg_strcasecmp(fc->func_name, "pdb_sql") == 0
                && fc->args.count == 1
                && fc->args.items[0]
                && (fc->args.items[0]->tag == CYP_AST_LITERAL_STRING
                    || fc->args.items[0]->tag == CYP_AST_PARAM))
            {
                /* OK — pdb_sql() RHS accepted; falls through to the
                 * generic prop-pred attachment below.  The strip pass
                 * (is_scalar_pred_pushed) has the same recognizer so
                 * the predicate gets removed from the residual Filter. */
            }
            else
            {
                return false;
            }
        }
        else if (bop->right && bop->right->tag == CYP_AST_IDENT &&
                 strcmp(((CypherAstIdent *) bop->right)->name, var_name) != 0)
            bound_rhs = true;   /* bound list, resolved per feed row */
        else if (!is_literal_list(bop->right))
            return false;
    }
    else
    {
        /* String ops and regex require string constant on right */
        if (bop->op == CYP_OP_STARTS_WITH || bop->op == CYP_OP_ENDS_WITH ||
            bop->op == CYP_OP_CONTAINS || bop->op == CYP_OP_REGEX_MATCH)
        {
            if (!bop->right || bop->right->tag != CYP_AST_LITERAL_STRING)
                return false;
        }
        else if (bop->op == CYP_OP_EQ && bop->right &&
                 bop->right->tag == CYP_AST_IDENT &&
                 strcmp(((CypherAstIdent *) bop->right)->name, var_name) != 0)
            bound_rhs = true;   /* bound value, resolved per feed row */
        else if (!is_pushable_literal_or_param(bop->right))
            return false;
    }

    /* Try to find a matching Expand by dst_var */
    target = find_expand_for_dst_var(plan, var_name, original_expr);
    if (target)
    {
        /* Bound-RHS predicates push to SCANS only -- the scan emitter
         * carries the feed context; expand emitters do not.  Declined
         * here they stay in the residual Filter: correct, just not
         * accelerated. */
        if (bound_rhs)
            return false;

        /* Closure pattern: when the matching Expand is BOTH-direction
         * AND a ScanNodes binds the same var (cycle anchor), prefer
         * the ScanNodes.  The BOTH-direction Expand's dst_where_expr
         * gets emitted as a SQL filter on `n`, but CASE picks the
         * wrong endpoint per-row when both sides are in the source
         * set, silently dropping valid cycles (MatchWhere2 [1]). */
        if (target->direction == CYP_REL_BOTH)
        {
            CypherPlanScanNodes *scan_anchor =
                find_scan_for_var(plan, var_name, original_expr);
            if (scan_anchor)
            {
                if (scan_anchor->scan_where_expr == NULL)
                    scan_anchor->scan_where_expr = original_expr;
                else
                    scan_anchor->scan_where_expr = make_and_node(
                        scan_anchor->scan_where_expr, original_expr);
                return true;
            }
        }
        if (target->dst_where_expr == NULL)
            target->dst_where_expr = original_expr;
        else
            target->dst_where_expr = make_and_node(target->dst_where_expr, original_expr);
        return true;
    }

    /* Try to find a matching Expand by edge_var */
    target = find_expand_for_edge_var(plan, var_name, original_expr);
    if (target)
    {
        if (bound_rhs)
            return false;       /* bound RHS: scans only */
        if (target->edge_where_expr == NULL)
            target->edge_where_expr = original_expr;
        else
            target->edge_where_expr = make_and_node(target->edge_where_expr, original_expr);
        return true;
    }

    /* Try to find a matching VarExpand by edge_var */
    {
        CypherPlanVarExpand *vexp_edge = find_varexpand_for_edge_var(plan, var_name, original_expr);
        if (vexp_edge)
        {
            if (bound_rhs)
                return false;   /* bound RHS: scans only */
            if (vexp_edge->edge_where_expr == NULL)
                vexp_edge->edge_where_expr = original_expr;
            else
                vexp_edge->edge_where_expr = make_and_node(
                    vexp_edge->edge_where_expr, original_expr);
            return true;
        }
    }

    /* Try to find a matching VarExpand by dst_var */
    {
        CypherPlanVarExpand *vexp_target = find_varexpand_for_dst_var(plan, var_name, original_expr);
        if (vexp_target)
        {
            if (bound_rhs)
                return false;   /* bound RHS: scans only */
            /* _id = <integer>: set target_node_id for early termination
             * (not pushed to dst_where_expr since _id is a column, not property) */
            if (bop->op == CYP_OP_EQ &&
                pa->prop_name && strcmp(pa->prop_name, PDB_KEY_SYS_ID) == 0 &&
                bop->right->tag == CYP_AST_LITERAL_INT)
            {
                vexp_target->target_node_id =
                    ((CypherAstLiteralInt *) bop->right)->value;
                return true;
            }

            /* Other predicates: push to dst_where_expr for SQL filtering */
            if (vexp_target->dst_where_expr == NULL)
                vexp_target->dst_where_expr = original_expr;
            else
                vexp_target->dst_where_expr = make_and_node(
                    vexp_target->dst_where_expr, original_expr);

            return true;
        }
    }

    /* Try to find a matching ScanNodes by variable */
    {
        CypherPlanScanNodes *scan_target = find_scan_for_var(plan, var_name, original_expr);
        if (scan_target)
        {
            /* Special case: _id = <integer> — push as node_id primary key
             * filter for O(1) index lookup instead of full table scan. */
            if (bop->op == CYP_OP_EQ &&
                pa->prop_name && strcmp(pa->prop_name, PDB_KEY_SYS_ID) == 0 &&
                bop->right->tag == CYP_AST_LITERAL_INT)
            {
                scan_target->node_id_filter =
                    ((CypherAstLiteralInt *) bop->right)->value;
                return true;
            }

            if (scan_target->scan_where_expr == NULL)
                scan_target->scan_where_expr = original_expr;
            else
                scan_target->scan_where_expr = make_and_node(
                    scan_target->scan_where_expr, original_expr);
            return true;
        }
    }

    return false;
}

/* ============================================================================
 * id() function predicate pushdown
 *
 * Detects patterns:
 *   id(n) = <integer>      → node_id_filter (single ID, O(1) PointGet)
 *   id(n) IN [int, int...] → id_list_filter (multi-ID, primary key IN)
 *
 * The id() function is special: it maps directly to the node_id column
 * (primary key), not to a JSONB property.  Without this optimization,
 * id(n) is evaluated as a C function after a full table scan.
 *
 * Also handles n._id IN [list] alongside the equality case
 * (n._id = X).
 *
 * Inspired by: memgraph#2234
 * ============================================================================ */

/*
 * Check if expr is id(var) — a function call named "id" with a single
 * identifier argument.  Returns the variable name, or NULL if not a match.
 */
static const char *
id_func_var_name(CypherAstNode *expr)
{
    CypherAstFuncCall *fc;

    if (!expr || expr->tag != CYP_AST_FUNC_CALL)
        return NULL;

    fc = (CypherAstFuncCall *) expr;
    if (pg_strcasecmp(fc->func_name, "id") != 0)
        return NULL;
    if (fc->args.count != 1 || !fc->args.items[0])
        return NULL;
    if (fc->args.items[0]->tag != CYP_AST_IDENT)
        return NULL;

    return ((CypherAstIdent *) fc->args.items[0])->name;
}

/*
 * Extract integer IDs from a literal list.  Returns a palloc'd array
 * of int64 values, or NULL if any element is not an integer literal.
 * Sets *count to the number of elements.
 */
static int64 *
extract_int_list(CypherAstNode *expr, int *count)
{
    CypherAstLiteralList *list;
    int64 *ids;
    int i;

    if (!expr || expr->tag != CYP_AST_LITERAL_LIST)
        return NULL;

    list = (CypherAstLiteralList *) expr;
    if (list->elements.count == 0)
        return NULL;

    ids = palloc(sizeof(int64) * list->elements.count);
    for (i = 0; i < list->elements.count; i++)
    {
        CypherAstNode *elem = list->elements.items[i];
        if (!elem || elem->tag != CYP_AST_LITERAL_INT)
        {
            pfree(ids);
            return NULL;
        }
        ids[i] = ((CypherAstLiteralInt *) elem)->value;
    }

    *count = list->elements.count;
    return ids;
}

/*
 * Try to push id()-based predicates into a ScanNodes node.
 *
 * Patterns handled:
 *   id(n) = <int>         → scan->node_id_filter
 *   id(n) IN [int, ...]   → scan->id_list_filter
 *   n._id IN [int, ...]   → scan->id_list_filter
 *
 * Returns true if the predicate was pushed.
 */
static bool try_push_id_predicate_inner(CypherAstNode *expr,
                                        CypherAstNode *original_expr,
                                        CypherPlanNode *plan,
                                        bool negated);

/* Wrapper: strip a leading NOT so `NOT (id(n) IN pdb_sql('...'))`
 * routes through the same recognizers as the positive form, with a
 * `negated` flag carried through.  Only the IN-pdb_sql shape uses
 * the flag; other id-pred shapes (= literal, IN [list]) ignore
 * it because there's no NOT-pushdown for them at the executor level.
 *
 * Passes the original (possibly NOT-wrapped) expression alongside
 * the unwrapped one so the multi-pdb_sql fallback path can attach
 * the original AST to scan_where_expr / dst_where_expr — the executor
 * needs the NOT to render `node_id NOT IN (...)` correctly. */
static bool
try_push_id_predicate(CypherAstNode *expr, CypherPlanNode *plan)
{
    if (expr && expr->tag == CYP_AST_UNARY_OP)
    {
        CypherAstUnaryOp *u = (CypherAstUnaryOp *) expr;
        if (u->op == CYP_UNARY_NOT && u->operand)
            return try_push_id_predicate_inner(u->operand, expr, plan, true);
    }
    return try_push_id_predicate_inner(expr, expr, plan, false);
}

static bool
try_push_id_predicate_inner(CypherAstNode *expr,
                            CypherAstNode *original_expr,
                            CypherPlanNode *plan,
                            bool negated)
{
    CypherAstBinaryOp *bop;
    const char *var_name = NULL;
    CypherPlanScanNodes *scan_target;

    if (!expr || expr->tag != CYP_AST_BINARY_OP)
        return false;

    bop = (CypherAstBinaryOp *) expr;

    /* Only handle = and IN operators */
    if (bop->op != CYP_OP_EQ && bop->op != CYP_OP_IN)
        return false;

    /* Case 1: id(n) on the left side */
    var_name = id_func_var_name(bop->left);

    /* Case 2: n._id on the left side (property access) */
    if (!var_name && bop->left && bop->left->tag == CYP_AST_PROP_ACCESS)
    {
        CypherAstPropAccess *pa = (CypherAstPropAccess *) bop->left;
        if (pa->prop_name && strcmp(pa->prop_name, PDB_KEY_SYS_ID) == 0 &&
            pa->expr && pa->expr->tag == CYP_AST_IDENT)
        {
            var_name = ((CypherAstIdent *) pa->expr)->name;
        }
    }

    if (!var_name)
        return false;

    /* The target may be either a ScanNodes (for the source variable
     * of the MATCH) or an Expand whose dst_var matches (for variables
     * bound by traversal — `MATCH (a)-[:R]->(b)` makes `b` an Expand
     * dst, not a ScanNodes).  Most filters resolve through ScanNodes;
     * the Expand-dst case is the cross-engine hybrid extension. */
    scan_target = find_scan_for_var(plan, var_name, expr);

    if (bop->op == CYP_OP_EQ)
    {
        if (!scan_target)
            return false;
        /* No negated form for `id(n) = X` — the executor's id_filter
         * path is positive-only.  NOT (id = N) stays in the residual
         * Filter (cypher_eval handles the negation correctly). */
        if (negated)
            return false;
        /* id(n) = <integer> → single node_id_filter, for id() as for
         * n._id.
         * Also accept id(n) = $param (lit_normalize=on rewrites the literal
         * to a PARAM for plan-cache reuse).  The planner stashes the param
         * name; the executor resolves to an int64 from ctx->params before
         * SQL emission and uses the same primary-key index path. */
        if (!bop->right)
            return false;
        if (bop->right->tag == CYP_AST_LITERAL_INT)
        {
            scan_target->node_id_filter =
                ((CypherAstLiteralInt *) bop->right)->value;
            return true;
        }
        if (bop->right->tag == CYP_AST_PARAM)
        {
            CypherAstParam *p = (CypherAstParam *) bop->right;
            if (!p->name)
                return false;
            scan_target->node_id_param_name = p->name;
            return true;
        }
        if (bop->right->tag == CYP_AST_IDENT &&
            strcmp(((CypherAstIdent *) bop->right)->name, var_name) != 0)
        {
            /* id(n) = <bound var>.  Attach the original expr to
             * the scan's WHERE; the emitter resolves the value per feed
             * row into the node_id arm.  The strip pass stays
             * literal-only, so the residual Filter remains the
             * correctness net. */
            if (scan_target->scan_where_expr == NULL)
                scan_target->scan_where_expr = original_expr;
            else
                scan_target->scan_where_expr = make_and_node(
                    scan_target->scan_where_expr, original_expr);
            return true;
        }
        return false;
    }

    /* Cross-engine planning:
     *   id(n) IN pdb_sql('<literal SQL returning bigint>')
     *
     * Stash the SQL text on the ScanNodes (or Expand dst, when n is
     * bound by traversal); executor emits
     *   AND node_id IN (<sql>)            -- ScanNodes case
     *   AND n_dst.node_id IN (<sql>)      -- Expand case
     * so Postgres treats the relational filter as part of the same
     * indexed query.  No app-side stitching, no Cypher-side row
     * materialization for non-matching nodes.
     *
     * The pdb_sql argument may be either a literal SQL string or a
     * $param resolving to one — typical use is callers building the
     * SQL filter dynamically and passing it via pdb_cypher's params
     * map without string-concatenating into the Cypher template.
     * Caller is responsible for the SQL text (no validation /
     * sanitization beyond Postgres's own parser).  Same trust posture
     * as embedding a SQL view in a Cypher view. */
    if (bop->right && bop->right->tag == CYP_AST_FUNC_CALL)
    {
        CypherAstFuncCall *fc = (CypherAstFuncCall *) bop->right;
        if (fc->func_name && pg_strcasecmp(fc->func_name, "pdb_sql") == 0
            && fc->args.count == 1
            && fc->args.items[0])
        {
            const char *sql_text = NULL;     /* literal-arg path */
            const char *sql_param_name = NULL; /* PARAM-arg path */

            if (fc->args.items[0]->tag == CYP_AST_LITERAL_STRING)
            {
                CypherAstLiteralString *ls =
                    (CypherAstLiteralString *) fc->args.items[0];
                if (!ls->value || ls->value[0] == '\0')
                    return false;
                sql_text = ls->value;
            }
            else if (fc->args.items[0]->tag == CYP_AST_PARAM)
            {
                CypherAstParam *p = (CypherAstParam *) fc->args.items[0];
                if (!p->name || p->name[0] == '\0')
                    return false;
                sql_param_name = p->name;
            }
            else
            {
                return false;
            }

            if (scan_target != NULL)
            {
                /* Dedicated id_subquery_sql slot already in use? Fall
                 * through to the generic scan_where_expr attach path,
                 * which AND-chains via make_and_node and ends up in
                 * append_pushed_where_sql's id-form branch.  This is
                 * how same-side multi-AND of pdb_sql() composes. */
                if (scan_target->id_subquery_sql != NULL
                    || scan_target->id_subquery_sql_param_name != NULL)
                {
                    if (scan_target->scan_where_expr == NULL)
                        scan_target->scan_where_expr = original_expr;
                    else
                        scan_target->scan_where_expr =
                            make_and_node(scan_target->scan_where_expr,
                                          original_expr);
                    return true;
                }
                if (sql_text)
                    scan_target->id_subquery_sql = pstrdup(sql_text);
                else
                    scan_target->id_subquery_sql_param_name = pstrdup(sql_param_name);
                scan_target->id_subquery_sql_negated = negated;
                return true;
            }

            /* No matching ScanNodes — try an Expand whose dst_var is n.
             * Same trick, but the SQL gets injected into the Expand's
             * JOIN-ON-pdb_nodes clause as `AND n_dst.node_id IN (<sql>)`
             * — pre-filters neighbors before they materialize. */
            {
                CypherPlanExpand *exp_target =
                    find_expand_for_dst_var(plan, var_name, expr);
                if (exp_target != NULL)
                {
                    /* Same fallback as the ScanNodes case: when the
                     * dedicated slot is taken, attach to dst_where_expr
                     * and let the AST-level emitter render it. */
                    if (exp_target->dst_id_subquery_sql != NULL
                        || exp_target->dst_id_subquery_sql_param_name != NULL)
                    {
                        if (exp_target->dst_where_expr == NULL)
                            exp_target->dst_where_expr = original_expr;
                        else
                            exp_target->dst_where_expr =
                                make_and_node(exp_target->dst_where_expr,
                                              original_expr);
                        return true;
                    }
                    if (sql_text)
                        exp_target->dst_id_subquery_sql = pstrdup(sql_text);
                    else
                        exp_target->dst_id_subquery_sql_param_name = pstrdup(sql_param_name);
                    exp_target->dst_id_subquery_sql_negated = negated;
                    return true;
                }
            }
            return false;
        }
    }

    /* Below this point handles the integer-list IN case, which only
     * applies to ScanNodes targets.  No NOT-IN-list pushdown today
     * (would need anti-array semantics in the executor); fall back
     * to the residual Filter for those. */
    if (negated)
        return false;
    if (!scan_target)
        return false;

    /* id(n) IN [int, int, ...] → id_list_filter */
    {
        int count = 0;
        int64 *ids = extract_int_list(bop->right, &count);
        if (!ids)
            return false;

        /* Special case: single element list → use node_id_filter */
        if (count == 1)
        {
            scan_target->node_id_filter = ids[0];
            pfree(ids);
            return true;
        }

        scan_target->id_list_filter = ids;
        scan_target->id_list_count = count;
        return true;
    }
}

/* ============================================================================
 * Function-wrapped predicate pushdown
 *
 * Detects patterns like func(var.prop) OP 'string' and copies them into
 * the SQL of a ScanNodes or Expand, to narrow the rows it returns.  The
 * Filter still evaluates the predicate (is_scalar_pred_pushed): the SQL
 * refuses a row without the property, or whose property is a string the
 * SQL form answers false for, and passes every other row on.
 *
 * Cypher functions with a SQL form, each applied to a string only:
 *   toUpper(n.prop) → upper(properties->>'prop')
 *   toLower(n.prop) → lower(properties->>'prop')
 *   reverse(n.prop) → reverse(properties->>'prop')
 *   toString(n.prop)→ (properties->>'prop')::text
 *   left(n.prop, N) → left(properties->>'prop', N)
 *   right(n.prop, N)→ right(properties->>'prop', N)
 *   replace(n.prop, from, to) → replace(properties->>'prop', from, to)
 *   substring(n.prop, start[, len]) → substring(properties->>'prop' FROM start+1 [FOR len])
 *
 * Inspired by nebula#5300: wrapping vertex fetches in optimizer-friendly plans.
 * ============================================================================ */

/*
 * Check if a function is pushable (has a SQL equivalent that operates
 * on JSONB properties).  Returns true if the function name is recognized.
 */
static bool
is_pushable_func(const char *func_name)
{
    /* Single-arg text functions */
    if (pg_strcasecmp(func_name, "toUpper") == 0 || pg_strcasecmp(func_name, "toLower") == 0 ||
        pg_strcasecmp(func_name, "reverse") == 0 || pg_strcasecmp(func_name, "toString") == 0)
        return true;

    /* trim, ltrim and rtrim are not here: the evaluator strips tabs and
     * newlines too (each byte C's isspace accepts), SQL's one-argument
     * forms only the space character, so their SQL would refuse rows the
     * Filter keeps.  That is the test for a name in this list: for every
     * string, the SQL form answers true wherever the evaluator does.  coalesce is not here
     * either: it hands back a value of any type unchanged, and SQL over
     * the property's text cannot say what that value compares as. */

    /* The numeric functions (toInteger, toFloat, abs, ceil, floor, round,
     * sign) are not here.  Their SQL form casts the property's text, and a
     * cast raises on text that is no number, with the text in the message:
     * where Cypher answers null, and for any row the scan reads, which
     * PostgreSQL may test before the terms that hide rows from the
     * session.  size and length are not here either: over a list they
     * count elements, which no SQL over the property's text does.  The
     * Filter evaluates all of these, on the rows the scan returns. */

    /* Two-arg functions */
    if (pg_strcasecmp(func_name, "left") == 0 || pg_strcasecmp(func_name, "right") == 0)
        return true;

    /* Two-or-three-arg functions */
    if (pg_strcasecmp(func_name, "replace") == 0 ||
        pg_strcasecmp(func_name, "substring") == 0)
        return true;

    return false;
}

/*
 * Extract the variable name from a function call's first argument
 * if it's a property access (var.prop).  Returns NULL if not a match.
 */
static const char *
func_prop_access_var(CypherAstFuncCall *fc)
{
    CypherAstPropAccess *pa;

    if (fc->args.count < 1 || !fc->args.items[0])
        return NULL;
    if (fc->args.items[0]->tag != CYP_AST_PROP_ACCESS)
        return NULL;

    pa = (CypherAstPropAccess *) fc->args.items[0];
    if (!pa->expr || pa->expr->tag != CYP_AST_IDENT)
        return NULL;

    return ((CypherAstIdent *) pa->expr)->name;
}

/*
 * Check if all extra arguments (beyond the first prop-access) are literals.
 */
static bool
func_extra_args_are_literals(CypherAstFuncCall *fc)
{
    int i;
    for (i = 1; i < fc->args.count; i++)
    {
        CypherAstNode *arg = fc->args.items[i];
        if (!arg)
            return false;
        if (arg->tag != CYP_AST_LITERAL_STRING &&
            arg->tag != CYP_AST_LITERAL_INT &&
            arg->tag != CYP_AST_LITERAL_FLOAT &&
            arg->tag != CYP_AST_LITERAL_BOOL &&
            arg->tag != CYP_AST_LITERAL_NULL)
            return false;
    }
    return true;
}

/*
 * Whether `func(var.prop, ...) OP right` is a shape the scan's SQL can
 * narrow rows by.  The predicate stays in the Filter whatever this answers
 * (is_scalar_pred_pushed): the SQL writer (append_pushed_where_leaf)
 * refuses a row without the property, or whose property is a string the
 * SQL form answers false for, and passes every other row on for the
 * Filter to decide.  This admits the
 * shapes the writer has a form for: a comparison operator it renders, a
 * string literal on the right, since every pushable function yields a
 * string, and extra arguments in counts that SQL and Cypher read alike.
 */
static bool
pushable_func_shape(CypherAstBinaryOp *bop)
{
    CypherAstFuncCall *fc = (CypherAstFuncCall *)bop->left;
    const char *name = fc->func_name;
    int n = fc->args.count;
    int i;

    if (!is_pushable_func(name))
        return false;
    if (bop->op != CYP_OP_EQ && bop->op != CYP_OP_NEQ && bop->op != CYP_OP_LT &&
        bop->op != CYP_OP_GT && bop->op != CYP_OP_LTE && bop->op != CYP_OP_GTE &&
        bop->op != CYP_OP_STARTS_WITH && bop->op != CYP_OP_ENDS_WITH && bop->op != CYP_OP_CONTAINS)
        return false;
    if (!bop->right || bop->right->tag != CYP_AST_LITERAL_STRING)
        return false;
    for (i = 1; i < n; i++)
        if (fc->args.items[i] == NULL)
            return false;

    if (pg_strcasecmp(name, "left") == 0 || pg_strcasecmp(name, "right") == 0)
        return n == 2 && fc->args.items[1]->tag == CYP_AST_LITERAL_INT &&
               ((CypherAstLiteralInt *)fc->args.items[1])->value >= 0 &&
               ((CypherAstLiteralInt *)fc->args.items[1])->value <= PG_INT32_MAX;
    if (pg_strcasecmp(name, "substring") == 0)
    {
        if (n != 2 && n != 3)
            return false;
        for (i = 1; i < n; i++)
            if (fc->args.items[i]->tag != CYP_AST_LITERAL_INT ||
                ((CypherAstLiteralInt *)fc->args.items[i])->value < 0 ||
                ((CypherAstLiteralInt *)fc->args.items[i])->value >= PG_INT32_MAX)
                return false;
        return true;
    }
    if (pg_strcasecmp(name, "replace") == 0)
        return n == 3 && fc->args.items[1]->tag == CYP_AST_LITERAL_STRING &&
               fc->args.items[2]->tag == CYP_AST_LITERAL_STRING;
    return n == 1;
}

/*
 * Try to push a function-wrapped predicate into a matching plan node.
 *
 * Handles: func(var.prop) OP const
 *          func(var.prop, extra_literal_args...) OP const
 *
 * Returns true if the predicate was pushed.
 */
static bool
try_push_func_predicate(CypherAstNode *expr, CypherPlanNode *plan)
{
    CypherAstBinaryOp *bop;
    CypherAstFuncCall *fc;
    const char *var_name;
    CypherPlanExpand *target;

    if (!expr || expr->tag != CYP_AST_BINARY_OP)
        return false;

    bop = (CypherAstBinaryOp *) expr;

    /* Only comparison and equality operators */
    if (bop->op != CYP_OP_EQ && bop->op != CYP_OP_NEQ &&
        bop->op != CYP_OP_LT && bop->op != CYP_OP_GT &&
        bop->op != CYP_OP_LTE && bop->op != CYP_OP_GTE &&
        bop->op != CYP_OP_STARTS_WITH && bop->op != CYP_OP_ENDS_WITH &&
        bop->op != CYP_OP_CONTAINS)
        return false;

    /* Left side must be a function call */
    if (!bop->left || bop->left->tag != CYP_AST_FUNC_CALL)
        return false;

    fc = (CypherAstFuncCall *) bop->left;

    /* The function, its arguments, the operator and the right-hand side
     * must be a shape the scan's SQL has a form for. */
    if (!pushable_func_shape(bop))
        return false;

    /* First arg must be var.prop */
    var_name = func_prop_access_var(fc);
    if (!var_name)
        return false;

    /* Extra args (if any) must be literals */
    if (!func_extra_args_are_literals(fc))
        return false;

    /* Right side must be a literal constant */
    if (!is_literal_constant(bop->right))
        return false;

    /* Try to push to Expand dst_var */
    target = find_expand_for_dst_var(plan, var_name, expr);
    if (target)
    {
        if (target->dst_where_expr == NULL)
            target->dst_where_expr = expr;
        else
            target->dst_where_expr = make_and_node(target->dst_where_expr, expr);
        return true;
    }

    /* Try to push to Expand edge_var */
    target = find_expand_for_edge_var(plan, var_name, expr);
    if (target)
    {
        if (target->edge_where_expr == NULL)
            target->edge_where_expr = expr;
        else
            target->edge_where_expr = make_and_node(target->edge_where_expr, expr);
        return true;
    }

    /* Try to push to ScanNodes */
    {
        CypherPlanScanNodes *scan_target = find_scan_for_var(plan, var_name, expr);
        if (scan_target)
        {
            if (scan_target->scan_where_expr == NULL)
                scan_target->scan_where_expr = expr;
            else
                scan_target->scan_where_expr = make_and_node(
                    scan_target->scan_where_expr, expr);
            return true;
        }
    }

    return false;
}

/* ============================================================================
 * Geospatial predicate pushdown
 *
 * Detects a geospatial test of one variable's point against constants in a
 * WHERE conjunct and records the coordinate range it implies on the
 * variable's ScanNodes or on the Expand that binds it as its destination.
 * The executor renders that range into its SQL under the alias it gives the
 * variable's pdb_nodes row (cypher_append_spatial_box_sql), so the plan
 * carries values, not SQL naming a table.
 *
 * Supported patterns, the point written as point({latitude: n.a,
 * longitude: n.b}) (WGS-84) or point({x: n.a, y: n.b}) (Cartesian, or WGS-84
 * with crs: 'wgs-84' or srid: 4326 beside them), the constants as point()
 * calls of the same system with literal numbers:
 *   distance(point, center) < N   (or <=, or N > distance(...))
 *   point.withinDistance(point, center, N)
 *   point.withinBBox(point, lowerLeft, upperRight)
 *
 * The range is a pre-filter: the predicate stays in the Filter above,
 * which decides each row exactly, so the range must keep every row the
 * predicate keeps.  Argument order is normalized: distance(A, B) and
 * distance(B, A) both work.
 * ============================================================================ */

/* The coordinate keys of a point() call, as func_point reads them (exactly,
 * case and all): latitude and longitude, or x and y.  A crs or srid may
 * stand beside them (point_entry_srid); any other key (lat, LATITUDE,
 * height) leaves the call to the evaluator. */
#define GEO_KEYS_NONE       0
#define GEO_KEYS_WGS84      1
#define GEO_KEYS_CARTESIAN  2

static int
point_key_system(const char *key, bool *is_first)
{
    if (strcmp(key, "latitude") == 0)  { *is_first = true;  return GEO_KEYS_WGS84; }
    if (strcmp(key, "longitude") == 0) { *is_first = false; return GEO_KEYS_WGS84; }
    if (strcmp(key, "y") == 0)         { *is_first = true;  return GEO_KEYS_CARTESIAN; }
    if (strcmp(key, "x") == 0)         { *is_first = false; return GEO_KEYS_CARTESIAN; }
    return GEO_KEYS_NONE;
}

/*
 * Whether a map entry of a point() call is crs or srid, in any case, as a
 * literal.  *srid is the identifier it gives, 0 for a system Cypher does
 * not have.
 */
static bool
point_entry_srid(CypherAstMapEntry *entry, int64 *srid)
{
    if (pg_strcasecmp(entry->key, "crs") == 0 && entry->value->tag == CYP_AST_LITERAL_STRING)
    {
        const char *name = ((CypherAstLiteralString *)entry->value)->value;

        *srid = name == NULL ? 0 : cypher_point_srid_by_name(name, (int)strlen(name));
        return true;
    }
    if (pg_strcasecmp(entry->key, "srid") == 0 && entry->value->tag == CYP_AST_LITERAL_INT)
    {
        *srid = ((CypherAstLiteralInt *)entry->value)->value;
        return true;
    }
    return false;
}

/*
 * The coordinate system of a point() call from its two coordinate keys and
 * the crs or srid beside them, as func_point decides it.  False where
 * func_point raises an error, so that the call reaches it.
 */
static bool
point_system_resolve(int *system, bool has_srid, int64 srid)
{
    if (!has_srid)
        return true;
    if (srid == POINT_SRID_WGS84)
    {
        *system = GEO_KEYS_WGS84;
        return true;
    }
    return srid == POINT_SRID_CARTESIAN && *system == GEO_KEYS_CARTESIAN;
}

/*
 * Whether expr is point() over a map of two property accesses of one
 * variable, keyed latitude/longitude or y/x, and at most a literal crs or
 * srid beside them.  Returns the variable, the property read as latitude (or
 * y), the one read as longitude (or x), and the coordinate system.
 */
static bool
point_references_var(CypherAstNode *expr, const char **var_name,
                     const char **lat_prop, const char **lon_prop,
                     int *system)
{
    CypherAstFuncCall *fc;
    CypherAstLiteralMap *map;
    int i;
    const char *vname = NULL;
    bool has_srid = false;
    int64 srid = 0;

    *lat_prop = NULL;
    *lon_prop = NULL;
    *system = GEO_KEYS_NONE;

    if (!expr || expr->tag != CYP_AST_FUNC_CALL)
        return false;
    fc = (CypherAstFuncCall *) expr;
    if (pg_strcasecmp(fc->func_name, "point") != 0)
        return false;
    if (fc->args.count != 1 || !fc->args.items[0] ||
        fc->args.items[0]->tag != CYP_AST_LITERAL_MAP)
        return false;

    map = (CypherAstLiteralMap *) fc->args.items[0];
    if (map->entries.count != 2 && map->entries.count != 3)
        return false;
    for (i = 0; i < map->entries.count; i++)
    {
        CypherAstMapEntry *entry = (CypherAstMapEntry *) map->entries.items[i];
        CypherAstPropAccess *pa;
        const char *entry_var;
        bool        first;
        int         sys;

        if (!entry->key || !entry->value)
            return false;
        if (!has_srid && point_entry_srid(entry, &srid))
        {
            has_srid = true;
            continue;
        }
        if (entry->value->tag != CYP_AST_PROP_ACCESS)
            return false;
        pa = (CypherAstPropAccess *) entry->value;
        if (!pa->expr || pa->expr->tag != CYP_AST_IDENT)
            return false;
        entry_var = ((CypherAstIdent *) pa->expr)->name;
        if (vname != NULL && strcmp(vname, entry_var) != 0)
            return false;
        vname = entry_var;

        sys = point_key_system(entry->key, &first);
        if (sys == GEO_KEYS_NONE || (*system != GEO_KEYS_NONE && sys != *system))
            return false;
        *system = sys;
        if (first)
            *lat_prop = pa->prop_name;
        else
            *lon_prop = pa->prop_name;
    }

    if (vname == NULL || *lat_prop == NULL || *lon_prop == NULL ||
        map->entries.count != (has_srid ? 3 : 2) || !point_system_resolve(system, has_srid, srid))
        return false;
    *var_name = vname;
    return true;
}

/*
 * Whether expr is point() over a map of two numeric literals keyed as above,
 * and at most a literal crs or srid beside them.  Returns the latitude (or
 * y), the longitude (or x) and the coordinate system.
 */
static bool
point_has_constants(CypherAstNode *expr, double *lat, double *lon, int *system)
{
    CypherAstFuncCall *fc;
    CypherAstLiteralMap *map;
    int i;
    bool got_lat = false, got_lon = false;
    bool has_srid = false;
    int64 srid = 0;

    *system = GEO_KEYS_NONE;
    if (!expr || expr->tag != CYP_AST_FUNC_CALL)
        return false;
    fc = (CypherAstFuncCall *) expr;
    if (pg_strcasecmp(fc->func_name, "point") != 0)
        return false;
    if (fc->args.count != 1 || !fc->args.items[0] ||
        fc->args.items[0]->tag != CYP_AST_LITERAL_MAP)
        return false;

    map = (CypherAstLiteralMap *) fc->args.items[0];
    if (map->entries.count != 2 && map->entries.count != 3)
        return false;
    for (i = 0; i < map->entries.count; i++)
    {
        CypherAstMapEntry *entry = (CypherAstMapEntry *) map->entries.items[i];
        double val;
        bool   first;
        int    sys;

        if (!entry->key || !entry->value)
            return false;
        if (!has_srid && point_entry_srid(entry, &srid))
        {
            has_srid = true;
            continue;
        }
        if (entry->value->tag == CYP_AST_LITERAL_FLOAT)
            val = ((CypherAstLiteralFloat *) entry->value)->value;
        else if (entry->value->tag == CYP_AST_LITERAL_INT)
            val = (double) ((CypherAstLiteralInt *) entry->value)->value;
        else
            return false;
        if (isnan(val) || isinf(val))
            return false;

        sys = point_key_system(entry->key, &first);
        if (sys == GEO_KEYS_NONE || (*system != GEO_KEYS_NONE && sys != *system))
            return false;
        *system = sys;
        if (first)
        {
            *lat = val;
            got_lat = true;
        }
        else
        {
            *lon = val;
            got_lon = true;
        }
    }
    if (!got_lat || !got_lon || map->entries.count != (has_srid ? 3 : 2) ||
        !point_system_resolve(system, has_srid, srid))
        return false;
    /* point() moves such a longitude and refuses such a latitude. */
    return *system != GEO_KEYS_WGS84 || (fabs(*lat) <= 90.0 && fabs(*lon) <= 180.0);
}

/*
 * Extract a numeric constant from an AST node.
 */
static bool
extract_numeric_constant(CypherAstNode *expr, double *val)
{
    if (!expr)
        return false;
    if (expr->tag == CYP_AST_LITERAL_FLOAT)
    {
        *val = ((CypherAstLiteralFloat *) expr)->value;
        return !isnan(*val);
    }
    if (expr->tag == CYP_AST_LITERAL_INT)
    {
        *val = (double) ((CypherAstLiteralInt *) expr)->value;
        return true;
    }
    return false;
}

/*
 * The range holding every WGS-84 point within threshold meters of the
 * center, on the sphere func_distance measures (haversine, radius
 * 6,371,000 m).  The latitude span is the angular distance itself; the
 * longitude span is the widest a spherical cap reaches,
 * asin(sin(d) / cos(center latitude)), and every longitude once the cap
 * holds a pole.  A span past the antimeridian wraps.  A point stored with
 * a coordinate off the globe (|latitude| > 90, |longitude| > 180) is kept
 * for the Filter to judge, since point() refuses the one and moves the
 * other.  The spans are widened by about a millionth of a degree so the
 * haversine's rounding cannot drop a point on the boundary; past a quarter of
 * the globe, where that rounding grows and a range narrows little, nothing is
 * pushed.
 * Returns false when no range is pushed.
 */
static bool
geo_distance_box(double center_lat, double center_lon, double threshold,
                 CypherSpatialBox *box)
{
    const double R = 6371000.0;
    double ang = threshold / R;                 /* radians */
    double dlat = ang * 180.0 / M_PI * (1.0 + 1e-9) + 1e-6;
    double clat = center_lat * M_PI / 180.0;

    if (threshold < 0 || ang > M_PI / 2.0 || fabs(center_lat) > 90.0 ||
        fabs(center_lon) > 180.0)
        return false;

    box->wgs84_offglobe = true;
    box->min_lat = center_lat - dlat;
    box->max_lat = center_lat + dlat;
    if (ang >= M_PI / 2.0 - fabs(clat) || box->min_lat <= -90.0 || box->max_lat >= 90.0)
    {
        box->lon_any = true;
        return true;
    }
    {
        double s = sin(ang) / cos(clat);
        double dlon;

        if (s >= 1.0 - 1e-6)
        {
            box->lon_any = true;
            return true;
        }
        dlon = asin(s) * 180.0 / M_PI * (1.0 + 1e-9) + 1e-6;
        box->min_lon = center_lon - dlon;
        box->max_lon = center_lon + dlon;
        if (box->max_lon - box->min_lon >= 360.0)
            box->lon_any = true;
        else if (box->min_lon < -180.0)
        {
            box->min_lon += 360.0;
            box->lon_wraps = true;
        }
        else if (box->max_lon > 180.0)
        {
            box->max_lon -= 360.0;
            box->lon_wraps = true;
        }
    }
    return true;
}

/*
 * Try to push a geospatial predicate as a coordinate-range pre-filter.
 * Returns true if the range was recorded on a plan node.  The original
 * predicate is NOT consumed -- it stays in the Filter for exact
 * evaluation.
 */
static bool
try_push_geo_predicate(CypherAstNode *expr, CypherPlanNode *plan)
{
    CypherAstFuncCall *fc = NULL;
    CypherAstNode *threshold_node = NULL;
    CypherAstNode *var_pt = NULL;
    CypherAstNode *center_pt = NULL;
    const char *var_name = NULL;
    const char *lat_prop = NULL;
    const char *lon_prop = NULL;
    int         var_sys;
    int         c_sys;
    double      center_lat, center_lon, threshold;
    CypherSpatialBox box;

    if (!expr)
        return false;
    memset(&box, 0, sizeof(box));

    /* distance(A, B) < N, <= N, or N > distance(A, B), N >= distance(A, B) */
    if (expr->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop = (CypherAstBinaryOp *) expr;
        CypherAstNode *call = NULL;

        if ((bop->op == CYP_OP_LT || bop->op == CYP_OP_LTE) && bop->left)
        {
            call = bop->left;
            threshold_node = bop->right;
        }
        else if ((bop->op == CYP_OP_GT || bop->op == CYP_OP_GTE) && bop->right)
        {
            call = bop->right;
            threshold_node = bop->left;
        }
        if (call == NULL || call->tag != CYP_AST_FUNC_CALL)
            return false;
        fc = (CypherAstFuncCall *) call;
        if (pg_strcasecmp(fc->func_name, "distance") != 0 || fc->args.count != 2 ||
            !extract_numeric_constant(threshold_node, &threshold))
            return false;
        var_pt = fc->args.items[0];
        center_pt = fc->args.items[1];
    }
    else if (expr->tag == CYP_AST_FUNC_CALL)
    {
        fc = (CypherAstFuncCall *) expr;

        if (pg_strcasecmp(fc->func_name, "point.withinDistance") == 0 &&
            fc->args.count == 3)
        {
            if (!extract_numeric_constant(fc->args.items[2], &threshold))
                return false;
            var_pt = fc->args.items[0];
            center_pt = fc->args.items[1];
        }
        else if (pg_strcasecmp(fc->func_name, "point.withinBBox") == 0 &&
                 fc->args.count == 3)
        {
            double ll_lat, ll_lon, ur_lat, ur_lon;
            int    ll_sys, ur_sys;

            if (!point_references_var(fc->args.items[0], &var_name,
                                      &lat_prop, &lon_prop, &var_sys) ||
                !point_has_constants(fc->args.items[1], &ll_lat, &ll_lon, &ll_sys) ||
                !point_has_constants(fc->args.items[2], &ur_lat, &ur_lon, &ur_sys) ||
                ll_sys != var_sys || ur_sys != var_sys)
                return false;
            /* As func_point_within_bbox compares: each coordinate between
             * the corners' values, and a WGS-84 longitude range whose lower
             * corner lies east of the upper one crossing the antimeridian.
             * The SQL compares the stored number exactly, the function
             * after rounding it to a double: each bound moves out by one
             * unit in the last place, so a stored value that rounds onto a
             * corner is kept. */
            box.min_lat = nextafter(ll_lat, -INFINITY);
            box.max_lat = nextafter(ur_lat, INFINITY);
            box.min_lon = nextafter(ll_lon, -INFINITY);
            box.max_lon = nextafter(ur_lon, INFINITY);
            box.lon_wraps = (var_sys == GEO_KEYS_WGS84 && ll_lon > ur_lon);
            /* point() moves a longitude past the antimeridian and refuses a
             * latitude past a pole, so such a row goes to the Filter. */
            box.wgs84_offglobe = (var_sys == GEO_KEYS_WGS84);
            goto push;
        }
        else
            return false;
    }
    else
        return false;

    /* distance and withinDistance: the variable's point against a center */
    if (!point_references_var(var_pt, &var_name, &lat_prop, &lon_prop, &var_sys))
    {
        CypherAstNode *t = var_pt;

        var_pt = center_pt;
        center_pt = t;
        if (!point_references_var(var_pt, &var_name, &lat_prop, &lon_prop, &var_sys))
            return false;
    }
    if (!point_has_constants(center_pt, &center_lat, &center_lon, &c_sys) ||
        c_sys != var_sys || isinf(threshold))
        return false;
    if (var_sys == GEO_KEYS_WGS84)
    {
        if (!geo_distance_box(center_lat, center_lon, threshold, &box))
            return false;
    }
    else
    {
        /* Euclidean: every point within threshold lies in the square,
         * widened by a billionth of the coordinates' size so neither the
         * rounding of the distance nor that of a stored coordinate to a
         * double drops a point on its edge. */
        double dy = threshold + 1e-9 * (threshold + fabs(center_lat)) + DBL_MIN;
        double dx = threshold + 1e-9 * (threshold + fabs(center_lon)) + DBL_MIN;

        /* func_distance squares the differences: below about 1e-140 a
         * square loses its precision or underflows to 0, so a point past
         * the threshold can measure within it.  Push nothing there. */
        if (threshold < 0 || threshold < 1e-140)
            return false;
        box.min_lat = center_lat - dy;
        box.max_lat = center_lat + dy;
        box.min_lon = center_lon - dx;
        box.max_lon = center_lon + dx;
    }

push:
    box.lat_prop = pstrdup(lat_prop);
    box.lon_prop = pstrdup(lon_prop);
    {
        CypherPlanScanNodes *scan = find_scan_for_var(plan, var_name, expr);

        if (scan)
        {
            scan->spatial_box = palloc(sizeof(CypherSpatialBox));
            *scan->spatial_box = box;
            return true;
        }
    }
    {
        CypherPlanExpand *expand = find_expand_for_dst_var(plan, var_name, expr);

        if (expand)
        {
            expand->spatial_box = palloc(sizeof(CypherSpatialBox));
            *expand->spatial_box = box;
            return true;
        }
    }
    return false;
}

/*
 * Try to push a unary predicate (IS NULL / IS NOT NULL) into a matching
 * Expand or ScanNodes node.
 *
 * Handles: var.prop IS NULL, var.prop IS NOT NULL
 *
 * Returns true if the predicate was pushed.
 */
static bool
try_push_unary_predicate(CypherAstNode *expr, CypherPlanNode *plan)
{
    CypherAstUnaryOp *uop;
    CypherAstPropAccess *pa;
    const char *var_name;
    CypherPlanExpand *target;

    if (!expr || expr->tag != CYP_AST_UNARY_OP)
        return false;

    uop = (CypherAstUnaryOp *) expr;

    /* Only handle IS NULL and IS NOT NULL */
    if (uop->op != CYP_UNARY_IS_NULL && uop->op != CYP_UNARY_IS_NOT_NULL)
        return false;

    /* Operand must be var.prop */
    if (!uop->operand || uop->operand->tag != CYP_AST_PROP_ACCESS)
        return false;

    pa = (CypherAstPropAccess *) uop->operand;
    if (!pa->expr || pa->expr->tag != CYP_AST_IDENT)
        return false;

    var_name = ((CypherAstIdent *) pa->expr)->name;

    /* Try to find a matching Expand by dst_var */
    target = find_expand_for_dst_var(plan, var_name, expr);
    if (target)
    {
        if (target->dst_where_expr == NULL)
            target->dst_where_expr = expr;
        else
            target->dst_where_expr = make_and_node(target->dst_where_expr, expr);
        return true;
    }

    /* Try to find a matching Expand by edge_var */
    target = find_expand_for_edge_var(plan, var_name, expr);
    if (target)
    {
        if (target->edge_where_expr == NULL)
            target->edge_where_expr = expr;
        else
            target->edge_where_expr = make_and_node(target->edge_where_expr, expr);
        return true;
    }

    /* Try to find a matching ScanNodes by variable */
    {
        CypherPlanScanNodes *scan_target = find_scan_for_var(plan, var_name, expr);
        if (scan_target)
        {
            if (scan_target->scan_where_expr == NULL)
                scan_target->scan_where_expr = expr;
            else
                scan_target->scan_where_expr = make_and_node(
                    scan_target->scan_where_expr, expr);
            return true;
        }
    }

    return false;
}

/*
 * Try to push a label predicate (n:Label or r:TYPE) into a matching
 * ScanNodes or Expand node.
 *
 * When WHERE contains n:Label where n is bound by a ScanNodes, the
 * label is added to the scan's labels array so it becomes part of the
 * SQL query: AND node_labels @> ARRAY['Label']::text[].
 *
 * Similarly for Expand dst_var labels and edge_var type checks.
 *
 * Returns true if the predicate was pushed.
 */
static bool
try_push_label_predicate(CypherAstNode *expr, CypherPlanNode *plan)
{
    CypherAstLabelCheck *lc;
    const char *var_name;

    if (!expr || expr->tag != CYP_AST_LABEL_CHECK)
        return false;

    lc = (CypherAstLabelCheck *) expr;

    /* The expression must be a simple identifier (variable reference) */
    if (!lc->expr || lc->expr->tag != CYP_AST_IDENT)
        return false;

    /* Don't push OR-label predicates (n:A|B) into scan — let the
     * expression evaluator handle the disjunction at runtime. */
    if (lc->or_label_count > 0)
        return false;

    var_name = ((CypherAstIdent *) lc->expr)->name;

    /* Try ScanNodes: push primary + AND labels into the scan's filter */
    {
        CypherPlanScanNodes *scan = find_scan_for_var(plan, var_name, expr);
        if (scan)
        {
            int extra = 1 + lc->and_label_count;
            int new_count = scan->label_count + extra;
            char **new_labels = palloc(new_count * sizeof(char *));
            int li;

            if (scan->labels && scan->label_count > 0)
                memcpy(new_labels, scan->labels,
                       scan->label_count * sizeof(char *));

            new_labels[scan->label_count] = pstrdup(lc->label);
            for (li = 0; li < lc->and_label_count; li++)
                new_labels[scan->label_count + 1 + li] =
                    pstrdup(lc->and_labels[li]);
            scan->labels = new_labels;
            scan->label_count = new_count;

            /* The single-label field holds the first label, for the code
             * that reads it rather than the list. */
            if (scan->label == NULL)
                scan->label = pstrdup(lc->label);

            return true;
        }
    }

    /* Try Expand dst_var: push primary + AND labels into dst filter */
    {
        CypherPlanExpand *target = find_expand_for_dst_var(plan, var_name, expr);
        if (target)
        {
            int extra = 1 + lc->and_label_count;
            int new_count = target->dst_label_count + extra;
            char **new_labels = palloc(new_count * sizeof(char *));
            int li;

            if (target->dst_labels && target->dst_label_count > 0)
                memcpy(new_labels, target->dst_labels,
                       target->dst_label_count * sizeof(char *));

            new_labels[target->dst_label_count] = pstrdup(lc->label);
            for (li = 0; li < lc->and_label_count; li++)
                new_labels[target->dst_label_count + 1 + li] =
                    pstrdup(lc->and_labels[li]);
            target->dst_labels = new_labels;
            target->dst_label_count = new_count;

            if (target->dst_label == NULL)
                target->dst_label = pstrdup(lc->label);

            return true;
        }
    }

    /* Try VarExpand dst_var */
    {
        CypherPlanVarExpand *vexp = find_varexpand_for_dst_var(plan, var_name, expr);
        if (vexp)
        {
            int extra = 1 + lc->and_label_count;
            int new_count = vexp->dst_label_count + extra;
            char **new_labels = palloc(new_count * sizeof(char *));
            int li;

            if (vexp->dst_labels && vexp->dst_label_count > 0)
                memcpy(new_labels, vexp->dst_labels,
                       vexp->dst_label_count * sizeof(char *));

            new_labels[vexp->dst_label_count] = pstrdup(lc->label);
            for (li = 0; li < lc->and_label_count; li++)
                new_labels[vexp->dst_label_count + 1 + li] =
                    pstrdup(lc->and_labels[li]);
            vexp->dst_labels = new_labels;
            vexp->dst_label_count = new_count;

            if (vexp->dst_label == NULL)
                vexp->dst_label = pstrdup(lc->label);

            return true;
        }
    }

    return false;
}

/*
 * Check if a label predicate was pushed into a plan node.
 * Used by strip_label_preds to remove consumed label predicates
 * from the residual WHERE.
 */
static bool
is_label_pushed(CypherAstNode *expr, CypherPlanNode *plan)
{
    CypherAstLabelCheck *lc;
    const char *var_name;

    if (!expr || expr->tag != CYP_AST_LABEL_CHECK)
        return false;

    lc = (CypherAstLabelCheck *) expr;
    if (!lc->expr || lc->expr->tag != CYP_AST_IDENT)
        return false;

    var_name = ((CypherAstIdent *) lc->expr)->name;

    /* Check ScanNodes */
    {
        CypherPlanScanNodes *scan = find_scan_for_var(plan, var_name, expr);
        if (scan && scan->label_count > 0)
        {
            int i;
            for (i = 0; i < scan->label_count; i++)
            {
                if (strcmp(scan->labels[i], lc->label) == 0)
                    return true;
            }
        }
    }

    /* Check Expand dst_var */
    {
        CypherPlanExpand *target = find_expand_for_dst_var(plan, var_name, expr);
        if (target && target->dst_label_count > 0)
        {
            int i;
            for (i = 0; i < target->dst_label_count; i++)
            {
                if (strcmp(target->dst_labels[i], lc->label) == 0)
                    return true;
            }
        }
    }

    /* Check VarExpand dst_var */
    {
        CypherPlanVarExpand *vexp = find_varexpand_for_dst_var(plan, var_name, expr);
        if (vexp && vexp->dst_label_count > 0)
        {
            int i;
            for (i = 0; i < vexp->dst_label_count; i++)
            {
                if (strcmp(vexp->dst_labels[i], lc->label) == 0)
                    return true;
            }
        }
    }

    return false;
}

/*
 * Strip label predicates that were pushed into plan nodes from the
 * residual WHERE expression.  Similar to strip_varexpand_edge_preds.
 *
 * Returns the residual WHERE (may be NULL if all predicates were consumed).
 */
static CypherAstNode *
strip_label_preds(CypherAstNode *where, CypherPlanNode *plan)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (!where)
        return NULL;

    /* AND node: recurse on both sides */
    if (where->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop = (CypherAstBinaryOp *) where;
        if (bop->op == CYP_OP_AND)
        {
            CypherAstNode *left = strip_label_preds(bop->left, plan);
            CypherAstNode *right = strip_label_preds(bop->right, plan);
            if (!left && !right) return NULL;
            if (!left) return right;
            if (!right) return left;
            /* A new AND, never the tree's own rewritten: the next
             * planning of the same tree must find it whole. */
            if (left == bop->left && right == bop->right)
                return where;
            return make_and_node(left, right);
        }
    }

    /* Single predicate: check if it was pushed */
    if (is_label_pushed(where, plan))
        return NULL;

    return where;
}

/*
 * The one-hop pattern a pushdown of a pattern predicate renders: the
 * anti-join (NOT (a)-[:T]->(:L)) and the triadic closure ((a)-[:T]->(c)
 * over a chain from a to c).  Both render the relationship's types and
 * direction and the start's binding; the anti-join also the end's labels.
 * Every other part of the pattern -- labels, a label expression or a map
 * written on a bound node, the end's map, the relationship's variable or
 * map, a path name, a selector, a body that is more than the pattern --
 * would be dropped from the SQL, so its presence declines and the Filter
 * keeps the predicate (check-pushed-pattern.sh).  An inline WHERE never
 * reaches here: the parser hoists it into the body's WHERE, which
 * declines.
 */
typedef enum HopPushKind
{
    HOP_ANTI_JOIN,              /* the end anonymous: labels rendered */
    HOP_CLOSURE                 /* the end a bound variable, no labels */
} HopPushKind;

/* Whether the body imports name from the outer scope (the analyzer's
 * record; an unrecorded scope imports every outer name). */
static bool
hop_name_imported(CypherAstExistsSubquery *exists, const char *name)
{
    int         i;

    if (!exists->scope_recorded)
        return true;
    for (i = 0; i < exists->scope_name_count; i++)
        if (exists->scope_names[i] != NULL &&
            strcmp(exists->scope_names[i], name) == 0)
            return true;
    return false;
}

static bool
pushable_hop_pattern(CypherAstExistsSubquery *exists, HopPushKind kind,
                     CypherAstNodePattern **start_out,
                     CypherAstRelPattern **rel_out,
                     CypherAstNodePattern **end_out)
{
    CypherAstPattern *pat;
    CypherAstPatternPath *path;
    CypherAstNodePattern *start,
               *end;
    CypherAstRelPattern *rel;

    /* the body: one bare pattern and nothing else */
    if (exists->pattern == NULL || exists->where != NULL ||
        exists->match_clauses.count > 0 || exists->inner_query != NULL)
        return false;
    pat = (CypherAstPattern *) exists->pattern;
    if (pat->paths.count != 1)
        return false;
    path = (CypherAstPatternPath *) pat->paths.items[0];

    /* one hop, unnamed, no selector */
    if (path->variable != NULL || path->elements.count != 3 ||
        path->shortest_wrapper != CYP_SHORTEST_NONE ||
        path->selector != CYP_SHORTEST_NONE)
        return false;
    start = (CypherAstNodePattern *) path->elements.items[0];
    rel = (CypherAstRelPattern *) path->elements.items[1];
    end = (CypherAstNodePattern *) path->elements.items[2];

    /* the start: the bound variable alone */
    if (start->variable == NULL || start->labels.count > 0 ||
        start->label_or_groups.count > 0 || start->properties != NULL ||
        !hop_name_imported(exists, start->variable))
        return false;

    /* the relationship: its types and direction alone */
    if (rel->variable != NULL || rel->var_length || rel->properties != NULL ||
        rel->sample_limit > 0 || rel->path_semantics != CYP_PATH_TRAIL)
        return false;

    /* the end: anonymous with labels (anti-join), or a bound variable
     * alone (closure) */
    if (end->label_or_groups.count > 0 || end->properties != NULL)
        return false;
    if (kind == HOP_ANTI_JOIN)
    {
        /* A named end may correlate both endpoints (NOT (x)-[:T]->(y)
         * with y bound, or a self-loop); the label-only anti-join cannot
         * express that and would test "no edge to ANY node with these
         * labels".  The general EXISTS evaluator pins bound endpoints. */
        if (end->variable != NULL)
            return false;
    }
    else if (end->variable == NULL || end->labels.count > 0 ||
             !hop_name_imported(exists, end->variable))
        return false;

    *start_out = start;
    *rel_out = rel;
    *end_out = end;
    return true;
}

/*
 * Triadic closure detection.
 *
 * Given a WHERE clause and a plan tree with an Expand chain like:
 *   Expand(b->c :KNOWS)  →  Expand(a->b :KNOWS)  →  ScanNodes(a)
 *
 * Detect EXISTS subqueries in the WHERE that form a triadic closure,
 * e.g. WHERE (a)-[:KNOWS]->(c), and mark the outermost Expand with the
 * closure info.  The executor's try_multihop_collapse will generate an
 * AND EXISTS(...) semi-join in SQL instead of per-row SPI evaluation.
 *
 * Returns: true if a triadic closure EXISTS was detected and consumed.
 */
static bool
is_triadic_exists(CypherPlanner *p, CypherAstNode *expr, CypherPlanNode *plan)
{
    CypherAstExistsSubquery *exists;
    CypherAstNodePattern *np_start, *np_end;
    CypherAstRelPattern *rp;
    const char *exist_src, *exist_dst;
    char **exist_edge_types;
    int exist_edge_type_count;
    CypherRelDir exist_dir;

    /* Collect the Expand chain variables */
    CypherPlanExpand *chain[16];
    int chain_len = 0;
    CypherPlanNode *walk;
    const char *chain_outermost_src;
    const char *chain_outermost_dst;

    if (expr == NULL || expr->tag != CYP_AST_EXISTS_SUBQUERY)
        return false;

    exists = (CypherAstExistsSubquery *) expr;

    /* (a)-[:T]->(c), both bound, nothing written on either (the closure
     * renders the types and the direction alone) */
    if (!pushable_hop_pattern(exists, HOP_CLOSURE, &np_start, &rp, &np_end))
        return false;

    exist_src = np_start->variable;
    exist_dst = np_end->variable;
    exist_dir = rp->direction;

    /* Extract edge types */
    if (rp->types.count > 0)
    {
        int t;
        exist_edge_type_count = rp->types.count;
        exist_edge_types = palloc(rp->types.count * sizeof(char *));
        for (t = 0; t < rp->types.count; t++)
        {
            CypherAstLiteralString *ts =
                (CypherAstLiteralString *) rp->types.items[t];
            exist_edge_types[t] = pstrdup(ts->value);
        }
    }
    else
    {
        exist_edge_types = NULL;
        exist_edge_type_count = 0;
    }

    /* Walk the plan tree to find the Expand chain.  The chain ends at an
     * OPTIONAL MATCH's shared input (plan_push_floor), which the semi-join
     * must not filter. */
    walk = plan;
    while (walk && walk != plan_push_floor &&
           walk->tag == CYP_PLAN_EXPAND && chain_len < 16)
    {
        CypherPlanExpand *e = (CypherPlanExpand *) walk;
        if (e->direction == CYP_REL_BOTH || e->sample_limit > 0)
            break;
        if (chain_len > 0)
        {
            CypherPlanExpand *prev = chain[chain_len - 1];
            if (prev->src_var == NULL || e->dst_var == NULL ||
                strcmp(e->dst_var, prev->src_var) != 0)
                break;
        }
        chain[chain_len++] = e;
        walk = walk->child;
    }

    if (chain_len < 2)
        return false;

    /* The outermost expand is chain[0], innermost is chain[chain_len-1].
     * For MATCH (a)->(b)->(c):
     *   chain[0] = Expand(b->c)  (outermost, executed last)
     *   chain[1] = Expand(a->b)  (innermost, executed first)
     *
     * chain_outermost_src = innermost expand's src_var (the chain's starting node)
     * chain_outermost_dst = outermost expand's dst_var (the chain's ending node) */
    chain_outermost_src = chain[chain_len - 1]->src_var;
    chain_outermost_dst = chain[0]->dst_var;

    if (chain_outermost_src == NULL || chain_outermost_dst == NULL)
        return false;

    /* Check if the EXISTS connects the chain's start and end variables.
     * Accept both orders: (a)->(c) and (c)->(a).  For reversed order,
     * flip the direction. */
    if (strcmp(exist_src, chain_outermost_src) == 0 &&
        strcmp(exist_dst, chain_outermost_dst) == 0)
    {
        /* Direct match: EXISTS connects src to dst */
    }
    else if (strcmp(exist_src, chain_outermost_dst) == 0 &&
             strcmp(exist_dst, chain_outermost_src) == 0)
    {
        /* Reversed: flip direction */
        if (exist_dir == CYP_REL_RIGHT)
            exist_dir = CYP_REL_LEFT;
        else if (exist_dir == CYP_REL_LEFT)
            exist_dir = CYP_REL_RIGHT;
        /* BOTH stays BOTH */
    }
    else
    {
        /* EXISTS doesn't connect the chain's endpoints — not triadic */
        return false;
    }

    /* Mark the outermost Expand with the triadic closure info */
    chain[0]->triadic_src_var = pstrdup(chain_outermost_src);
    chain[0]->triadic_dst_var = pstrdup(chain_outermost_dst);
    chain[0]->triadic_edge_types = exist_edge_types;
    chain[0]->triadic_edge_type_count = exist_edge_type_count;
    chain[0]->triadic_direction = exist_dir;
    /* The WHERE no longer holds it: a path that does not render the
     * closure tests this instead (exec_expand). */
    chain[0]->triadic_pred = make_expr_plan(p, expr);

    return true;
}

/*
 * Strip triadic EXISTS predicates from a WHERE clause.
 * Returns the residual WHERE (NULL if all were consumed).
 */
static CypherAstNode *
strip_triadic_exists(CypherPlanner *p, CypherAstNode *where, CypherPlanNode *plan)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (!where)
        return NULL;

    /* AND node: recurse on both sides */
    if (where->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop = (CypherAstBinaryOp *) where;
        if (bop->op == CYP_OP_AND)
        {
            CypherAstNode *left = strip_triadic_exists(p, bop->left, plan);
            CypherAstNode *right = strip_triadic_exists(p, bop->right, plan);
            if (!left && !right) return NULL;
            if (!left) return right;
            if (!right) return left;
            /* A new AND, never the tree's own rewritten: the next
             * planning of the same tree must find it whole. */
            if (left == bop->left && right == bop->right)
                return where;
            return make_and_node(left, right);
        }
    }

    /* Single predicate: check if it's a triadic EXISTS that was consumed */
    if (is_triadic_exists(p, where, plan))
        return NULL;

    return where;
}

/* ============================================================================
 * Anti-join pushdown for NOT EXISTS
 *
 * Detects NOT EXISTS { (var)-[:TYPE]->(:Label) } patterns in WHERE clauses
 * and pushes them as NOT EXISTS subqueries into the ScanNodes or Expand SQL.
 * This enables PostgreSQL to use anti-join (Hash Anti Join) instead of
 * per-row SPI SubPlan evaluation.
 *
 * Pattern:  WHERE NOT EXISTS { (n)-[:KNOWS]->(:City) }
 * Becomes:  AND NOT EXISTS (SELECT 1 FROM pdb_edges e WHERE e.from_node = _s.node_id
 *           AND e.edge_type = 'KNOWS' AND e.graph_id = X
 *           AND EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = e.to_node
 *                       AND node_labels @> ARRAY['City']::text[]))
 *
 * Returns true if the predicate was consumed.
 * ============================================================================ */

/*
 * Helper: add an anti-join hint to a ScanNodes plan node.
 */
static void
add_anti_join_to_scan(CypherPlanScanNodes *scan,
                      char **edge_types, int edge_type_count,
                      CypherRelDir direction,
                      char **dst_labels, int dst_label_count)
{
    int idx = scan->anti_join_count;
    scan->anti_join_count++;

    scan->anti_join_edge_types = repalloc(
        scan->anti_join_edge_types ? scan->anti_join_edge_types : palloc0(1),
        scan->anti_join_count * sizeof(char **));
    scan->anti_join_edge_type_counts = repalloc(
        scan->anti_join_edge_type_counts ? scan->anti_join_edge_type_counts : palloc0(1),
        scan->anti_join_count * sizeof(int));
    scan->anti_join_directions = repalloc(
        scan->anti_join_directions ? scan->anti_join_directions : palloc0(1),
        scan->anti_join_count * sizeof(CypherRelDir));
    scan->anti_join_dst_labels = repalloc(
        scan->anti_join_dst_labels ? scan->anti_join_dst_labels : palloc0(1),
        scan->anti_join_count * sizeof(char **));
    scan->anti_join_dst_label_counts = repalloc(
        scan->anti_join_dst_label_counts ? scan->anti_join_dst_label_counts : palloc0(1),
        scan->anti_join_count * sizeof(int));

    scan->anti_join_edge_types[idx] = edge_types;
    scan->anti_join_edge_type_counts[idx] = edge_type_count;
    scan->anti_join_directions[idx] = direction;
    scan->anti_join_dst_labels[idx] = dst_labels;
    scan->anti_join_dst_label_counts[idx] = dst_label_count;
}

/*
 * Helper: add an anti-join hint to an Expand plan node.
 */
static void
add_anti_join_to_expand(CypherPlanExpand *exp,
                        char **edge_types, int edge_type_count,
                        CypherRelDir direction,
                        char **dst_labels, int dst_label_count)
{
    int idx = exp->anti_join_count;
    exp->anti_join_count++;

    exp->anti_join_edge_types = repalloc(
        exp->anti_join_edge_types ? exp->anti_join_edge_types : palloc0(1),
        exp->anti_join_count * sizeof(char **));
    exp->anti_join_edge_type_counts = repalloc(
        exp->anti_join_edge_type_counts ? exp->anti_join_edge_type_counts : palloc0(1),
        exp->anti_join_count * sizeof(int));
    exp->anti_join_directions = repalloc(
        exp->anti_join_directions ? exp->anti_join_directions : palloc0(1),
        exp->anti_join_count * sizeof(CypherRelDir));
    exp->anti_join_dst_labels = repalloc(
        exp->anti_join_dst_labels ? exp->anti_join_dst_labels : palloc0(1),
        exp->anti_join_count * sizeof(char **));
    exp->anti_join_dst_label_counts = repalloc(
        exp->anti_join_dst_label_counts ? exp->anti_join_dst_label_counts : palloc0(1),
        exp->anti_join_count * sizeof(int));

    exp->anti_join_edge_types[idx] = edge_types;
    exp->anti_join_edge_type_counts[idx] = edge_type_count;
    exp->anti_join_directions[idx] = direction;
    exp->anti_join_dst_labels[idx] = dst_labels;
    exp->anti_join_dst_label_counts[idx] = dst_label_count;
}

/*
 * Try to detect and push NOT EXISTS { (var)-[:TYPE]->(:Label) } patterns.
 * The pattern must be: NOT(EXISTS_SUBQUERY) where the subquery is a simple
 * single-hop pattern referencing a bound variable.
 *
 * Returns true if the predicate was consumed.
 */
static bool
try_push_anti_join(CypherAstNode *expr, CypherPlanNode *plan)
{
    CypherAstUnaryOp *not_op;
    CypherAstExistsSubquery *exists;
    CypherAstNodePattern *np_start, *np_end;
    CypherAstRelPattern *rp;
    const char *bound_var;
    char **edge_types = NULL;
    int edge_type_count = 0;
    char **dst_labels = NULL;
    int dst_label_count = 0;
    CypherRelDir direction;

    /* Must be NOT(...) */
    if (expr == NULL || expr->tag != CYP_AST_UNARY_OP)
        return false;
    not_op = (CypherAstUnaryOp *) expr;
    if (not_op->op != CYP_UNARY_NOT)
        return false;

    /* Operand must be EXISTS subquery */
    if (not_op->operand == NULL ||
        not_op->operand->tag != CYP_AST_EXISTS_SUBQUERY)
        return false;

    exists = (CypherAstExistsSubquery *) not_op->operand;

    /* (a)-[:T]->(:L), a bound, the end anonymous: the anti-join renders
     * the types, the direction and the end's labels, nothing else */
    if (!pushable_hop_pattern(exists, HOP_ANTI_JOIN, &np_start, &rp, &np_end))
        return false;
    bound_var = np_start->variable;

    /* Extract edge types */
    if (rp->types.count > 0)
    {
        int t;
        edge_type_count = rp->types.count;
        edge_types = palloc(rp->types.count * sizeof(char *));
        for (t = 0; t < rp->types.count; t++)
        {
            CypherAstLiteralString *ts =
                (CypherAstLiteralString *) rp->types.items[t];
            edge_types[t] = pstrdup(ts->value);
        }
    }

    /* Extract destination labels */
    if (np_end->labels.count > 0)
    {
        int l;
        dst_label_count = np_end->labels.count;
        dst_labels = palloc(np_end->labels.count * sizeof(char *));
        for (l = 0; l < np_end->labels.count; l++)
        {
            CypherAstLiteralString *ls =
                (CypherAstLiteralString *) np_end->labels.items[l];
            dst_labels[l] = pstrdup(ls->value);
        }
    }

    direction = rp->direction;

    /* Try to push to ScanNodes for the bound variable */
    {
        CypherPlanScanNodes *scan = find_scan_for_var(plan, bound_var, expr);
        if (scan)
        {
            add_anti_join_to_scan(scan, edge_types, edge_type_count,
                                  direction, dst_labels, dst_label_count);
            return true;
        }
    }

    /* Try to push to Expand dst_var for the bound variable.  Not an
     * undirected one: its SQL names the far end `n` by the source set as
     * a whole, not per row, so an anti-join on `n` would test the source
     * of a row read the other way round; the Filter keeps the predicate. */
    {
        CypherPlanExpand *exp = find_expand_for_dst_var(plan, bound_var, expr);
        if (exp && exp->direction != CYP_REL_BOTH)
        {
            add_anti_join_to_expand(exp, edge_types, edge_type_count,
                                    direction, dst_labels, dst_label_count);
            return true;
        }
    }

    return false;
}

/*
 * Strip NOT EXISTS predicates that were pushed as anti-joins.
 * Returns the residual WHERE (NULL if all were consumed).
 */
static CypherAstNode *
strip_anti_join_exists(CypherAstNode *where, CypherPlanNode *plan)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (!where)
        return NULL;

    /* AND node: recurse on both sides */
    if (where->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop = (CypherAstBinaryOp *) where;
        if (bop->op == CYP_OP_AND)
        {
            CypherAstNode *left = strip_anti_join_exists(bop->left, plan);
            CypherAstNode *right = strip_anti_join_exists(bop->right, plan);
            if (!left && !right) return NULL;
            if (!left) return right;
            if (!right) return left;
            /* A new AND, never the tree's own rewritten: the next
             * planning of the same tree must find it whole. */
            if (left == bop->left && right == bop->right)
                return where;
            return make_and_node(left, right);
        }
    }

    /* Single predicate: check if it's a NOT EXISTS that was consumed */
    if (try_push_anti_join(where, plan))
        return NULL;

    return where;
}

/* ============================================================================
 * Path node filter pushdown
 *
 * Detects ALL(x IN nodes(path_var) WHERE x.prop = val) quantified predicates
 * and pushes the inner WHERE as a node_filter_expr into the VarExpand that
 * binds path_var.  This prunes intermediate nodes during BFS traversal,
 * preventing frontier expansion through non-matching nodes.
 *
 * Pattern:   ALL(x IN nodes(p) WHERE x.prop = 'val')
 * Becomes:   VarExpand.node_filter_expr = x.prop = 'val'
 * Effect:    Each BFS level query adds AND n.properties @> '{"prop":"val"}'
 *
 * Returns true if the predicate was consumed.
 * ============================================================================ */
/* The predicate of a pushed edge quantifier may mention nothing but
 * its iteration variable: property access on it, literals, parameters,
 * binary/unary operators and plain function calls over those.  Anything
 * else (another variable, a list literal, CASE, subqueries, pattern
 * expressions) declines -- the Filter then decides per row. */
static bool
edge_quant_pred_only_var(CypherAstNode *expr, const char *xvar)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL)
        return true;
    switch (expr->tag)
    {
        case CYP_AST_IDENT:
            return ((CypherAstIdent *) expr)->name != NULL &&
                   strcmp(((CypherAstIdent *) expr)->name, xvar) == 0;
        case CYP_AST_PROP_ACCESS:
            return edge_quant_pred_only_var(((CypherAstPropAccess *) expr)->expr, xvar);
        case CYP_AST_LITERAL_INT:
        case CYP_AST_LITERAL_FLOAT:
        case CYP_AST_LITERAL_STRING:
        case CYP_AST_LITERAL_BOOL:
        case CYP_AST_LITERAL_NULL:
        case CYP_AST_PARAM:
            return true;
        case CYP_AST_BINARY_OP:
            return edge_quant_pred_only_var(((CypherAstBinaryOp *) expr)->left, xvar) &&
                   edge_quant_pred_only_var(((CypherAstBinaryOp *) expr)->right, xvar);
        case CYP_AST_UNARY_OP:
            return edge_quant_pred_only_var(((CypherAstUnaryOp *) expr)->operand, xvar);
        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) expr;
            int i;

            if (fc->distinct)
                return false;
            for (i = 0; i < fc->args.count; i++)
                if (!edge_quant_pred_only_var(fc->args.items[i], xvar))
                    return false;
            return true;
        }
        default:
            return false;
    }
}

/* Whether pred, read for one relationship x of a walk, is a conjunction
 * of the per-edge shapes the walk's SQL renders (as the pushdown of a
 * WHERE on the walk's relationship takes them): x.prop compared with a
 * literal or parameter, IN a literal list, or a string operator on a
 * literal string. */
static bool
walk_edge_pred_pushable(CypherAstNode *pred, const char *x)
{
    CypherAstBinaryOp *bop;
    CypherAstPropAccess *pa;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (pred == NULL || pred->tag != CYP_AST_BINARY_OP)
        return false;
    bop = (CypherAstBinaryOp *) pred;
    if (bop->op == CYP_OP_AND)
        return walk_edge_pred_pushable(bop->left, x) &&
               walk_edge_pred_pushable(bop->right, x);
    if (bop->left == NULL || bop->left->tag != CYP_AST_PROP_ACCESS)
        return false;
    pa = (CypherAstPropAccess *) bop->left;
    if (pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT ||
        strcmp(((CypherAstIdent *) pa->expr)->name, x) != 0)
        return false;
    switch (bop->op)
    {
        case CYP_OP_EQ:
        case CYP_OP_NEQ:
        case CYP_OP_LT:
        case CYP_OP_GT:
        case CYP_OP_LTE:
        case CYP_OP_GTE:
            return is_pushable_literal_or_param(bop->right);
        case CYP_OP_IN:
            return is_literal_list(bop->right);
        case CYP_OP_STARTS_WITH:
        case CYP_OP_ENDS_WITH:
        case CYP_OP_CONTAINS:
        case CYP_OP_REGEX_MATCH:
            return bop->right != NULL &&
                   bop->right->tag == CYP_AST_LITERAL_STRING;
        default:
            return false;
    }
}

/*
 * all(x IN r WHERE pred) with r the relationship variable of a walk that
 * selects its paths, when the predicate applies before the selection: a
 * quantified relationship's inline WHERE (from_pattern, the form the
 * parser's hoist_pattern_wheres gives it), or any such conjunct under
 * shortestPath() / allShortestPaths(), whose search Neo4j runs for the
 * shortest path the WHERE keeps.  pred holds for each relationship, so it
 * belongs in the walk, decided per edge as the walk goes -- a selection
 * made before it would pick a path the predicate then drops, where a
 * longer path passes.  The MATCH's own WHERE under a GQL selector filters
 * the selected paths instead, and stays in the Filter
 * (mark_walk_select_filter).  Only a pred the walk's SQL renders whole is
 * pushed; the Filter keeps the conjunct as the exact check.  A walk with
 * no selector keeps its plan: there every path is enumerated, and the
 * Filter (with the edge quantifier) answers the same.
 */
static void
try_push_walk_edge_filter(CypherAstNode *expr, CypherPlanNode *plan)
{
    CypherAstQuantifiedExpr *qe;
    CypherPlanVarExpand *vexp;

    if (expr == NULL || expr->tag != CYP_AST_QUANTIFIED_EXPR)
        return;
    qe = (CypherAstQuantifiedExpr *) expr;
    if (qe->quantifier == NULL || pg_strcasecmp(qe->quantifier, "all") != 0 ||
        qe->variable == NULL || qe->where_expr == NULL ||
        qe->list_expr == NULL || qe->list_expr->tag != CYP_AST_IDENT)
        return;
    vexp = find_varexpand_for_edge_var(
        plan, ((CypherAstIdent *) qe->list_expr)->name, expr);
    if (vexp == NULL || vexp->shortest_mode == CYP_SHORTEST_NONE ||
        !(qe->from_pattern || vexp->shortest_legacy) ||
        !walk_edge_pred_pushable(qe->where_expr, qe->variable))
        return;
    vexp->edge_where_expr = vexp->edge_where_expr == NULL ? qe->where_expr :
        make_and_node(vexp->edge_where_expr, qe->where_expr);
}

/* Q(x IN r WHERE pred) with r the relationship variable of a VarExpand:
 * attach the quantifier to that VarExpand.  Returns true when attached;
 * never consumes the conjunct. */
static bool
try_push_edge_quantifier(CypherAstNode *expr, CypherPlanNode *plan)
{
    CypherAstQuantifiedExpr *qe;
    CypherPlanVarExpand *vexp;
    int kind;

    if (!plexaridb_push_edge_quantifier)
        return false;
    if (!expr || expr->tag != CYP_AST_QUANTIFIED_EXPR)
        return false;
    qe = (CypherAstQuantifiedExpr *) expr;
    if (!qe->quantifier || !qe->variable || !qe->where_expr ||
        !qe->list_expr || qe->list_expr->tag != CYP_AST_IDENT)
        return false;
    if (pg_strcasecmp(qe->quantifier, "any") == 0)
        kind = 1;
    else if (pg_strcasecmp(qe->quantifier, "all") == 0)
        kind = 2;
    else if (pg_strcasecmp(qe->quantifier, "none") == 0)
        kind = 3;
    else if (pg_strcasecmp(qe->quantifier, "single") == 0)
        kind = 4;
    else
        return false;
    vexp = find_varexpand_for_edge_var(plan, ((CypherAstIdent *) qe->list_expr)->name, expr);
    if (vexp == NULL || vexp->edge_quant != 0)
        return false;               /* one quantifier per expansion */
    if (!edge_quant_pred_only_var(qe->where_expr, qe->variable))
        return false;
    vexp->edge_quant = kind;
    vexp->edge_quant_var = qe->variable;
    vexp->edge_quant_pred = qe->where_expr;
    vexp->edge_quant_expr = expr;
    return true;
}

static bool
try_push_path_node_filter(CypherAstNode *expr, CypherPlanNode *plan)
{
    CypherAstQuantifiedExpr *qe;
    CypherAstFuncCall *fc;
    CypherAstIdent *path_ident;
    CypherPlanVarExpand *vexp;

    if (!expr || expr->tag != CYP_AST_QUANTIFIED_EXPR)
        return false;

    qe = (CypherAstQuantifiedExpr *) expr;

    /* Must be ALL(...) quantifier */
    if (!qe->quantifier || strcmp(qe->quantifier, "all") != 0)
        return false;

    /* list_expr must be nodes(path_var) */
    if (!qe->list_expr || qe->list_expr->tag != CYP_AST_FUNC_CALL)
        return false;

    fc = (CypherAstFuncCall *) qe->list_expr;
    if (!fc->func_name || pg_strcasecmp(fc->func_name, "nodes") != 0)
        return false;
    if (fc->args.count != 1 || !fc->args.items[0] ||
        fc->args.items[0]->tag != CYP_AST_IDENT)
        return false;

    path_ident = (CypherAstIdent *) fc->args.items[0];

    /* Find the VarExpand that binds this path variable */
    vexp = find_varexpand_for_path_var(plan, path_ident->name, expr);
    if (!vexp)
        return false;

    /* Under a GQL selector the MATCH's WHERE filters the paths the
     * selector chose (GQL places it after the selector, and Neo4j answers
     * so): pruning the walk by it would select among the paths it keeps.
     * shortestPath()'s search finds the shortest path the WHERE keeps, so
     * there it belongs in the walk. */
    if (vexp->shortest_mode != CYP_SHORTEST_NONE && !vexp->shortest_legacy)
        return false;

    /* Must have a WHERE predicate to push */
    if (!qe->where_expr)
        return false;

    /* Push the inner WHERE as node_filter_expr.
     * The predicate references qe->variable (e.g. "x") which will be
     * mapped to the "n" alias in BFS SQL via append_composite_where_sql.
     * Multiple ALL() predicates are ANDed together. */
    if (vexp->node_filter_expr == NULL)
        vexp->node_filter_expr = qe->where_expr;
    else
        vexp->node_filter_expr = make_and_node(vexp->node_filter_expr,
                                                qe->where_expr);

    return true;
}

/*
 * Quantified array predicate expansion.
 *
 * Rewrites quantified predicates over array properties into ARRAY_CONTAINS
 * binary ops that the SQL generator can push down as GIN-indexable @> checks.
 *
 * Patterns detected:
 *   any(x IN n.prop WHERE x = literal)     → n.prop ARRAY_CONTAINS literal
 *   any(x IN n.prop WHERE x IN [a, b, c])  → n.prop AC a OR n.prop AC b OR ...
 *   none(x IN n.prop WHERE x = literal)     → NOT (n.prop ARRAY_CONTAINS literal)
 *
 * Without this rule, these predicates are evaluated element-by-element in the
 * C executor layer (O(N) per row, no index).  After rewriting, the SQL
 * generator emits properties @> jsonb_build_object(prop, jsonb_build_array(val))
 * which uses the GIN index on properties.
 *
 * Returns the rewritten AST node, or NULL if the pattern doesn't match.
 */
static CypherAstNode *
rewrite_quantified_to_array_contains(CypherAstQuantifiedExpr *qe)
{
    CypherAstPropAccess *list_pa;
    CypherAstBinaryOp *where_bop;
    const char *iter_var;

    if (!qe || !qe->quantifier)
        return NULL;

    /* Only handle any() and none() — all()/single() don't map cleanly */
    bool is_any = (strcmp(qe->quantifier, "any") == 0);
    bool is_none = (strcmp(qe->quantifier, "none") == 0);
    if (!is_any && !is_none)
        return NULL;

    /* list_expr must be a property access: n.prop */
    if (!qe->list_expr || qe->list_expr->tag != CYP_AST_PROP_ACCESS)
        return NULL;
    list_pa = (CypherAstPropAccess *) qe->list_expr;

    /* The property must be on an identifier (not a nested expression) */
    if (!list_pa->expr || list_pa->expr->tag != CYP_AST_IDENT)
        return NULL;

    /* Must have a WHERE predicate */
    if (!qe->where_expr || qe->where_expr->tag != CYP_AST_BINARY_OP)
        return NULL;

    iter_var = qe->variable;
    where_bop = (CypherAstBinaryOp *) qe->where_expr;

    /* Pattern 1: any(x IN n.prop WHERE x = literal) */
    if (where_bop->op == CYP_OP_EQ)
    {
        CypherAstNode *literal_side = NULL;

        /* Check: x = literal or literal = x */
        if (where_bop->left && where_bop->left->tag == CYP_AST_IDENT &&
            strcmp(((CypherAstIdent *) where_bop->left)->name, iter_var) == 0)
        {
            literal_side = where_bop->right;
        }
        else if (where_bop->right && where_bop->right->tag == CYP_AST_IDENT &&
                 strcmp(((CypherAstIdent *) where_bop->right)->name, iter_var) == 0)
        {
            literal_side = where_bop->left;
        }

        if (!literal_side)
            return NULL;

        /* literal_side must be a literal (string, int, float, bool) */
        if (literal_side->tag != CYP_AST_LITERAL_STRING &&
            literal_side->tag != CYP_AST_LITERAL_INT &&
            literal_side->tag != CYP_AST_LITERAL_FLOAT &&
            literal_side->tag != CYP_AST_LITERAL_BOOL)
            return NULL;

        /* Rewrite: n.prop ARRAY_CONTAINS literal */
        CypherAstBinaryOp *ac = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP, 0, 0);
        ac->op = CYP_OP_ARRAY_CONTAINS;
        ac->left = qe->list_expr;    /* n.prop */
        ac->right = literal_side;

        CypherAstNode *result = (CypherAstNode *) ac;

        if (is_none)
        {
            /* none() → NOT (ARRAY_CONTAINS) */
            CypherAstUnaryOp *not_node = MAKE_AST(CypherAstUnaryOp, CYP_AST_UNARY_OP, 0, 0);
            not_node->op = CYP_UNARY_NOT;
            not_node->operand = result;
            result = (CypherAstNode *) not_node;
        }

        return result;
    }

    /* Pattern 2: any(x IN n.prop WHERE x IN [literal1, literal2, ...]) */
    if (where_bop->op == CYP_OP_IN &&
        where_bop->left && where_bop->left->tag == CYP_AST_IDENT &&
        strcmp(((CypherAstIdent *) where_bop->left)->name, iter_var) == 0 &&
        where_bop->right && where_bop->right->tag == CYP_AST_LITERAL_LIST)
    {
        CypherAstLiteralList *list = (CypherAstLiteralList *) where_bop->right;
        int i;

        if (list->elements.count == 0)
            return NULL;

        /* Verify all elements are literals */
        for (i = 0; i < list->elements.count; i++)
        {
            CypherAstNode *elem = list->elements.items[i];
            if (elem->tag != CYP_AST_LITERAL_STRING &&
                elem->tag != CYP_AST_LITERAL_INT &&
                elem->tag != CYP_AST_LITERAL_FLOAT &&
                elem->tag != CYP_AST_LITERAL_BOOL)
                return NULL;
        }

        /* Build: n.prop AC lit1 OR n.prop AC lit2 OR ... */
        CypherAstNode *result = NULL;

        for (i = 0; i < list->elements.count; i++)
        {
            CypherAstBinaryOp *ac = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP, 0, 0);
            ac->op = CYP_OP_ARRAY_CONTAINS;
            ac->left = qe->list_expr;             /* n.prop */
            ac->right = list->elements.items[i];   /* literal */

            if (result == NULL)
                result = (CypherAstNode *) ac;
            else
            {
                CypherAstBinaryOp *or_node = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP, 0, 0);
                or_node->op = CYP_OP_OR;
                or_node->left = result;
                or_node->right = (CypherAstNode *) ac;
                result = (CypherAstNode *) or_node;
            }
        }

        if (is_none)
        {
            CypherAstUnaryOp *not_node = MAKE_AST(CypherAstUnaryOp, CYP_AST_UNARY_OP, 0, 0);
            not_node->op = CYP_UNARY_NOT;
            not_node->operand = result;
            result = (CypherAstNode *) not_node;
        }

        return result;
    }

    return NULL;
}

/*
 * Try to rewrite a quantified array predicate and push it down.
 * Returns true if the predicate was consumed.
 */
static bool
try_push_quantified_array_predicate(CypherAstNode *expr, CypherPlanNode *plan)
{
    CypherAstQuantifiedExpr *qe;
    CypherAstNode *rewritten;

    if (!expr || expr->tag != CYP_AST_QUANTIFIED_EXPR)
        return false;

    qe = (CypherAstQuantifiedExpr *) expr;
    rewritten = rewrite_quantified_to_array_contains(qe);
    if (!rewritten)
        return false;

    /* Now push the rewritten predicate through the normal pushdown path.
     * The ARRAY_CONTAINS binary op will be handled by try_push_single_predicate
     * which recognizes CYP_OP_ARRAY_CONTAINS and pushes it into
     * ScanNodes/Expand where it generates GIN-indexable SQL. */
    if (try_push_single_predicate(rewritten, plan))
        return true;

    /* If single predicate push failed (e.g., OR tree from multi-element),
     * check if it's an OR of pushable predicates on the same variable. */
    if (rewritten->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop = (CypherAstBinaryOp *) rewritten;
        if (bop->op == CYP_OP_OR)
        {
            const char *var_name;
            if (or_all_pushable_same_var(rewritten, &var_name))
            {
                push_or_expr_to_target(rewritten, plan, var_name);
                return true;
            }
        }
    }

    /* If push failed for NOT-wrapped (none()), try pushing the whole thing */
    if (rewritten->tag == CYP_AST_UNARY_OP)
    {
        if (try_push_unary_predicate(rewritten, plan))
            return true;
    }

    return false;
}

/*
 * Intersection match pushdown.
 *
 * Detects the pattern: var.prop IN [list] where the Expand for var already
 * exists, and pushes the IN predicate as an ANY($1::text[]) filter into the
 * scan/expand SQL.  This turns "find nodes matching ALL items in a list"
 * into a single SQL query with array containment instead of per-item
 * iteration + intersection.
 *
 * The key insight: when a WHERE clause has var.prop IN [a, b, c] combined
 * with an Expand, the IN is pushed as a SQL-level ANY() filter.  The planner
 * rewrites this to a semi-join that intersects results for each list item,
 * avoiding the need for explicit INTERSECT set operations.
 *
 * Returns true if the predicate was consumed.
 */
static bool
try_push_intersection_match(CypherAstNode *expr, CypherPlanNode *plan)
{
    CypherAstBinaryOp *bop;
    CypherAstPropAccess *pa;
    const char *var_name;
    CypherPlanScanNodes *scan;

    if (!expr || expr->tag != CYP_AST_BINARY_OP)
        return false;

    bop = (CypherAstBinaryOp *) expr;

    /* Only handle IN operator with literal list on right */
    if (bop->op != CYP_OP_IN)
        return false;

    if (!bop->left || bop->left->tag != CYP_AST_PROP_ACCESS)
        return false;

    if (!is_literal_list(bop->right))
        return false;

    pa = (CypherAstPropAccess *) bop->left;
    if (!pa->expr || pa->expr->tag != CYP_AST_IDENT)
        return false;

    var_name = ((CypherAstIdent *) pa->expr)->name;

    /* Push INTO scan node for SQL-level ANY() filter.
     * This is the intersection optimization: instead of iterating over
     * each list item and intersecting results, the SQL engine handles
     * the containment check in a single scan with GIN index support. */
    scan = find_scan_for_var(plan, var_name, expr);
    if (scan)
    {
        if (scan->scan_where_expr == NULL)
            scan->scan_where_expr = expr;
        else
            scan->scan_where_expr = make_and_node(scan->scan_where_expr, expr);
        return true;
    }

    return false;
}

/*
 * Walk a WHERE expression (possibly a conjunction) and push pushable
 * predicates into matching Expand nodes in the plan tree.
 *
 * This is best-effort: predicates that can't be pushed are silently
 * ignored (the Filter node above still evaluates them).
 */
static void
push_where_to_expands(CypherAstNode *where, CypherPlanNode *plan)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (!where || !plan)
        return;

    /* AND: recurse on both sides */
    if (where->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop = (CypherAstBinaryOp *) where;
        if (bop->op == CYP_OP_AND)
        {
            push_where_to_expands(bop->left, plan);
            push_where_to_expands(bop->right, plan);
            return;
        }

        /* OR: push as a whole if all branches reference the same variable
         * and every leaf is a pushable pattern. */
        if (bop->op == CYP_OP_OR)
        {
            const char *var_name = NULL;

            if (or_all_pushable_same_var(where, &var_name))
                push_or_expr_to_target(where, plan, var_name);
            return;
        }
    }

    /* Try to push id() predicates first:
     * id(n) = X → PointGet, id(n) IN [list] → multi-ID primary key scan */
    if (try_push_id_predicate(where, plan))
        return;

    /* Try to push this single predicate (binary ops) */
    if (try_push_single_predicate(where, plan))
        return;

    /* Try to push function-wrapped predicates:
     * func(var.prop) OP const → SQL function on JSONB property */
    if (try_push_func_predicate(where, plan))
        return;

    /* Try intersection match pushdown: IN [list] → ANY() */
    if (try_push_intersection_match(where, plan))
        return;

    /* Try to push unary predicates (IS NULL / IS NOT NULL) */
    if (try_push_unary_predicate(where, plan))
        return;

    /* Try to rewrite quantified array predicates for GIN pushdown:
     * any(x IN n.prop WHERE x = val) → n.prop ARRAY_CONTAINS val
     * Enables GIN index scan instead of C-layer iteration. */
    if (try_push_quantified_array_predicate(where, plan))
        return;

    /* Try to push path node filter: ALL(x IN nodes(p) WHERE x.prop = val)
     * Pushes intermediate node filter into VarExpand BFS. */
    if (try_push_path_node_filter(where, plan))
        return;

    /* all(x IN r WHERE pred) over a walk that selects its paths: pred
     * decided per edge in the walk, before the selection.  NOT consumed
     * (try_push_walk_edge_filter). */
    try_push_walk_edge_filter(where, plan);

    /* Edge quantifier over a var-length relationship list:
     * Q(x IN r WHERE pred).  NOT consumed -- the Filter keeps the
     * predicate (the aggregate fast paths that count recognise the shape
     * above the Aggregate, and the Filter re-evaluates whenever the emitter
     * could not decide); the VarExpand gains the quantifier so the
     * trail emitter decides it once per distinct edge. */
    (void) try_push_edge_quantifier(where, plan);

    /* Try to push geospatial predicates as bounding-box pre-filters.
     * Does NOT consume the predicate — it stays in the Filter for exact
     * evaluation; the bbox is a conservative pre-filter. */
    try_push_geo_predicate(where, plan);

    /* Try to push label predicates (n:Label) into ScanNodes/Expand.
     * WHERE n:Person → ScanNodes(n:Person) pushdown. */
    try_push_label_predicate(where, plan);

    /* Bare property access: WHERE n.active (unary boolean predicate).
     * Push into ScanNodes/Expand so SQL can use indexes. */
    if (where->tag == CYP_AST_PROP_ACCESS)
    {
        CypherAstPropAccess *pa = (CypherAstPropAccess *) where;
        if (pa->expr && pa->expr->tag == CYP_AST_IDENT)
        {
            const char *var_name = ((CypherAstIdent *) pa->expr)->name;
            CypherPlanExpand *target = find_expand_for_dst_var(plan, var_name, where);
            if (target)
            {
                if (target->dst_where_expr == NULL)
                    target->dst_where_expr = where;
                else
                    target->dst_where_expr = make_and_node(target->dst_where_expr, where);
                return;
            }
            {
                CypherPlanScanNodes *scan_target = find_scan_for_var(plan, var_name, where);
                if (scan_target)
                {
                    if (scan_target->scan_where_expr == NULL)
                        scan_target->scan_where_expr = where;
                    else
                        scan_target->scan_where_expr = make_and_node(
                            scan_target->scan_where_expr, where);
                    return;
                }
            }
        }
    }

    /* NOT n.prop: push negated boolean predicate */
    if (where->tag == CYP_AST_UNARY_OP)
    {
        CypherAstUnaryOp *uop = (CypherAstUnaryOp *) where;
        if (uop->op == CYP_UNARY_NOT &&
            uop->operand && uop->operand->tag == CYP_AST_PROP_ACCESS)
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *) uop->operand;
            if (pa->expr && pa->expr->tag == CYP_AST_IDENT)
            {
                const char *var_name = ((CypherAstIdent *) pa->expr)->name;
                CypherPlanExpand *target = find_expand_for_dst_var(plan, var_name, where);
                if (target)
                {
                    if (target->dst_where_expr == NULL)
                        target->dst_where_expr = where;
                    else
                        target->dst_where_expr = make_and_node(
                            target->dst_where_expr, where);
                    return;
                }
                {
                    CypherPlanScanNodes *scan_target = find_scan_for_var(plan, var_name, where);
                    if (scan_target)
                    {
                        if (scan_target->scan_where_expr == NULL)
                            scan_target->scan_where_expr = where;
                        else
                            scan_target->scan_where_expr = make_and_node(
                                scan_target->scan_where_expr, where);
                        return;
                    }
                }
            }
        }
    }
}

/*
 * Check if a WHERE predicate references a VarExpand edge variable that
 * has been pushed into edge_where_expr.  If so, the predicate should be
 * removed from the residual Filter since the BFS already applies it
 * at each hop (and the edge variable is a list at Filter level, so
 * scalar property access would fail).
 */
static bool
is_varexpand_edge_pushed(CypherAstNode *expr, CypherPlanNode *plan)
{
    CypherAstBinaryOp *bop;
    CypherAstPropAccess *pa;
    const char *var_name;

    if (!expr || expr->tag != CYP_AST_BINARY_OP)
        return false;

    bop = (CypherAstBinaryOp *) expr;
    if (!bop->left || bop->left->tag != CYP_AST_PROP_ACCESS)
        return false;

    pa = (CypherAstPropAccess *) bop->left;
    if (!pa->expr || pa->expr->tag != CYP_AST_IDENT)
        return false;

    var_name = ((CypherAstIdent *) pa->expr)->name;

    /* Check if this variable matches a VarExpand with edge_where_expr set */
    {
        CypherPlanVarExpand *vexp = find_varexpand_for_edge_var(plan, var_name, expr);
        if (vexp && vexp->edge_where_expr)
            return true;
    }

    return false;
}

/*
 * Strip predicates from WHERE that were pushed into VarExpand edge_where_expr.
 * Returns the residual WHERE (may be NULL if all predicates were consumed).
 */
static CypherAstNode *
strip_varexpand_edge_preds(CypherAstNode *where, CypherPlanNode *plan)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (!where)
        return NULL;

    /* AND node: recurse on both sides */
    if (where->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop = (CypherAstBinaryOp *) where;
        if (bop->op == CYP_OP_AND)
        {
            CypherAstNode *left = strip_varexpand_edge_preds(bop->left, plan);
            CypherAstNode *right = strip_varexpand_edge_preds(bop->right, plan);
            if (!left && !right) return NULL;
            if (!left) return right;
            if (!right) return left;
            /* A new AND, never the tree's own rewritten: the next
             * planning of the same tree must find it whole. */
            if (left == bop->left && right == bop->right)
                return where;
            return make_and_node(left, right);
        }
    }

    /* Single predicate: check if it was pushed */
    if (is_varexpand_edge_pushed(where, plan))
        return NULL;

    return where;
}

/*
 * Index filter pushdown — strip pushed scalar predicates.
 *
 * After push_where_to_expands() copies scalar predicates into scan/expand
 * SQL, the originals remain in the residual WHERE and the Filter evaluates
 * them again on every row, through cypher_eval_expr_bool().  This pass
 * removes from the Filter the predicates whose pushed SQL is left to
 * decide a row alone, so those are evaluated once, in SQL.
 *
 * A predicate is removed only if both hold (is_scalar_pred_pushed):
 *  1. It is var.prop OP literal (not every operator and literal: the
 *     function names the ones it refuses), var.prop IS NULL or IS NOT
 *     NULL, var.prop IN pdb_sql(...) or id(var) IN pdb_sql(...), or NOT
 *     of either IN form.
 *  2. A matching target (ScanNodes/Expand/VarExpand) exists in the plan.
 *
 * Every other predicate that push_where_to_expands() copies stays in the
 * Filter, where its pushed SQL only narrows the rows the Filter then
 * decides: a bare var.prop and NOT var.prop (the SQL keeps a value that
 * is not a boolean, the Filter raises Cypher's type error for it), an OR
 * over one variable, a function predicate, func(var.prop) OP literal, and a
 * comparison with a parameter the caller named, var.prop OP $name (the SQL
 * leaves out a value that is a list or a map).
 *
 * strip_varexpand_edge_preds() and strip_label_preds() do the same for
 * edge predicates of a variable-length expand and for label predicates.
 */

/*
 * Extract the variable name from a predicate, or return NULL if
 * the predicate is not a simple var.prop reference.
 */
static const char *
extract_pred_var_name(CypherAstNode *expr)
{
    CypherAstPropAccess *pa;
    CypherAstBinaryOp *bop;
    CypherAstUnaryOp *uop;
    CypherAstFuncCall *fc;

    if (!expr)
        return NULL;

    /* Bare property access: n.active */
    if (expr->tag == CYP_AST_PROP_ACCESS)
    {
        pa = (CypherAstPropAccess *) expr;
        if (pa->expr && pa->expr->tag == CYP_AST_IDENT)
            return ((CypherAstIdent *) pa->expr)->name;
        return NULL;
    }

    /* Unary op: IS NULL, IS NOT NULL, NOT n.prop */
    if (expr->tag == CYP_AST_UNARY_OP)
    {
        uop = (CypherAstUnaryOp *) expr;
        if ((uop->op == CYP_UNARY_IS_NULL || uop->op == CYP_UNARY_IS_NOT_NULL) &&
            uop->operand && uop->operand->tag == CYP_AST_PROP_ACCESS)
        {
            pa = (CypherAstPropAccess *) uop->operand;
            if (pa->expr && pa->expr->tag == CYP_AST_IDENT)
                return ((CypherAstIdent *) pa->expr)->name;
        }
        if (uop->op == CYP_UNARY_NOT &&
            uop->operand && uop->operand->tag == CYP_AST_PROP_ACCESS)
        {
            pa = (CypherAstPropAccess *) uop->operand;
            if (pa->expr && pa->expr->tag == CYP_AST_IDENT)
                return ((CypherAstIdent *) pa->expr)->name;
        }
        return NULL;
    }

    if (expr->tag != CYP_AST_BINARY_OP)
        return NULL;

    bop = (CypherAstBinaryOp *) expr;

    /* Binary op: var.prop OP literal */
    if (bop->left && bop->left->tag == CYP_AST_PROP_ACCESS)
    {
        pa = (CypherAstPropAccess *) bop->left;
        if (pa->expr && pa->expr->tag == CYP_AST_IDENT)
            return ((CypherAstIdent *) pa->expr)->name;
    }

    /* Function-wrapped: func(var.prop) OP literal */
    if (bop->left && bop->left->tag == CYP_AST_FUNC_CALL)
    {
        fc = (CypherAstFuncCall *) bop->left;
        if (fc->args.count >= 1 && fc->args.items[0] &&
            fc->args.items[0]->tag == CYP_AST_PROP_ACCESS)
        {
            pa = (CypherAstPropAccess *) fc->args.items[0];
            if (pa->expr && pa->expr->tag == CYP_AST_IDENT)
                return ((CypherAstIdent *) pa->expr)->name;
        }
    }

    return NULL;
}

/*
 * Check if a predicate was pushed to a scan/expand target.
 * Returns true if the predicate matches push criteria AND a target exists.
 */
static bool
is_scalar_pred_pushed(CypherAstNode *expr, CypherPlanNode *plan)
{
    const char *var_name;
    CypherAstBinaryOp *bop;

    if (!expr || !plan)
        return false;

    /* A property read as a predicate (WHERE n.active, WHERE NOT n.active)
     * is never decided by its pushed SQL alone: that SQL keeps every row
     * whose value is not a boolean, and the Filter, which keeps the
     * predicate, raises Cypher's type error for it (cypher_predicate_bool). */
    if (expr->tag == CYP_AST_PROP_ACCESS)
        return false;

    /* Unary op: IS NULL / IS NOT NULL */
    if (expr->tag == CYP_AST_UNARY_OP)
    {
        CypherAstUnaryOp *uop = (CypherAstUnaryOp *) expr;
        if ((uop->op == CYP_UNARY_IS_NULL || uop->op == CYP_UNARY_IS_NOT_NULL) &&
            uop->operand && uop->operand->tag == CYP_AST_PROP_ACCESS)
        {
            var_name = extract_pred_var_name(expr);
            if (!var_name)
                return false;
            return (find_expand_for_dst_var(plan, var_name, expr) != NULL ||
                    find_scan_for_var(plan, var_name, expr) != NULL);
        }
        /* NOT (n.prop IN pdb_sql(<lit|$param>)) — try_push_single_predicate
         * accepts this shape and the SQL emitter renders it as
         *   alias.properties->>'prop' NOT IN (<sql>).
         *
         * NOT (id(n) IN pdb_sql(...)) — chained-attach
         * variant emits via the AST-level path as
         *   alias.node_id NOT IN (<sql>).
         *
         * Recognize both here so the residual Filter strips correctly. */
        if (uop->op == CYP_UNARY_NOT
            && uop->operand && uop->operand->tag == CYP_AST_BINARY_OP)
        {
            CypherAstBinaryOp *inner = (CypherAstBinaryOp *) uop->operand;
            if (inner->op == CYP_OP_IN
                && inner->left && inner->right
                && inner->right->tag == CYP_AST_FUNC_CALL)
            {
                CypherAstFuncCall *fc = (CypherAstFuncCall *) inner->right;
                bool good_arg = (fc->func_name
                    && pg_strcasecmp(fc->func_name, "pdb_sql") == 0
                    && fc->args.count == 1 && fc->args.items[0]
                    && (fc->args.items[0]->tag == CYP_AST_LITERAL_STRING
                        || fc->args.items[0]->tag == CYP_AST_PARAM));

                if (good_arg && inner->left->tag == CYP_AST_PROP_ACCESS)
                {
                    var_name = extract_pred_var_name(uop->operand);
                    if (!var_name)
                        return false;
                    return (find_expand_for_dst_var(plan, var_name, expr) != NULL
                            || find_scan_for_var(plan, var_name, expr) != NULL);
                }
                if (good_arg)
                {
                    var_name = id_func_var_name(inner->left);
                    if (var_name)
                        return (find_expand_for_dst_var(plan, var_name, expr) != NULL
                                || find_scan_for_var(plan, var_name, expr) != NULL);
                }
            }
        }
        return false;
    }

    if (expr->tag != CYP_AST_BINARY_OP)
        return false;

    bop = (CypherAstBinaryOp *) expr;

    /* id(n) IN pdb_sql(<lit|$param>) — when the
     * dedicated id_subquery_sql slot is taken, the planner attaches
     * this AST to scan_where_expr / dst_where_expr, and the executor
     * renders it as `alias.node_id IN (<sql>)` via append_pushed_where_sql.
     * Recognize the shape here so the residual Filter strips correctly. */
    if (bop->op == CYP_OP_IN
        && bop->left && bop->left->tag == CYP_AST_FUNC_CALL
        && bop->right && bop->right->tag == CYP_AST_FUNC_CALL)
    {
        CypherAstFuncCall *lhs = (CypherAstFuncCall *) bop->left;
        CypherAstFuncCall *rhs = (CypherAstFuncCall *) bop->right;
        if (lhs->func_name && pg_strcasecmp(lhs->func_name, "id") == 0
            && lhs->args.count == 1 && lhs->args.items[0]
            && lhs->args.items[0]->tag == CYP_AST_IDENT
            && rhs->func_name && pg_strcasecmp(rhs->func_name, "pdb_sql") == 0
            && rhs->args.count == 1 && rhs->args.items[0]
            && (rhs->args.items[0]->tag == CYP_AST_LITERAL_STRING
                || rhs->args.items[0]->tag == CYP_AST_PARAM))
        {
            var_name = ((CypherAstIdent *) lhs->args.items[0])->name;
            return (find_expand_for_dst_var(plan, var_name, expr) != NULL
                    || find_scan_for_var(plan, var_name, expr) != NULL);
        }
    }

    /* OR: kept in the residual Filter.  A pushed OR renders all its
     * branches or none (append_pushed_where_sql), so the SQL narrows
     * rows only by the whole OR or not at all, and the residual Filter
     * keeps it as the check that decides it: a branch the renderer
     * cannot write costs a C evaluation per surviving row, never rows. */
    if (bop->op == CYP_OP_OR)
        return false;

    /* Simple binary predicate: var.prop OP literal.
     *
     * Not when the left side is a function call: the Filter keeps every
     * function predicate (see the end of this function).  Without the
     * test, extract_pred_var_name() would read the call's first argument
     * and name its variable, and the predicate would be counted as
     * decided by SQL that at most narrows the rows for it. */
    if ((bop->op == CYP_OP_EQ || bop->op == CYP_OP_NEQ ||
         bop->op == CYP_OP_LT || bop->op == CYP_OP_GT ||
         bop->op == CYP_OP_LTE || bop->op == CYP_OP_GTE ||
         bop->op == CYP_OP_IN || bop->op == CYP_OP_ARRAY_CONTAINS ||
         bop->op == CYP_OP_STARTS_WITH || bop->op == CYP_OP_ENDS_WITH ||
         bop->op == CYP_OP_CONTAINS || bop->op == CYP_OP_REGEX_MATCH)
        && bop->left && bop->left->tag != CYP_AST_FUNC_CALL)
    {
        var_name = extract_pred_var_name(expr);
        if (!var_name)
            return false;

        /* Check RHS is literal constant or literal list (matching push criteria) */
        if (bop->op == CYP_OP_IN)
        {
            /* `n.prop IN pdb_sql('...')` or
             * `n.prop IN pdb_sql($param)` — the executor's
             * append_pushed_where_sql renders these as
             *   alias.properties->>'prop' IN (<sql>)
             * directly into the scan SQL, so they're "pushed" and
             * safe to strip from the residual Filter. */
            if (bop->right && bop->right->tag == CYP_AST_FUNC_CALL)
            {
                CypherAstFuncCall *fc = (CypherAstFuncCall *) bop->right;
                if (!(fc->func_name
                      && pg_strcasecmp(fc->func_name, "pdb_sql") == 0
                      && fc->args.count == 1
                      && fc->args.items[0]
                      && (fc->args.items[0]->tag == CYP_AST_LITERAL_STRING
                          || fc->args.items[0]->tag == CYP_AST_PARAM)))
                    return false;
                /* Fall through; pushability of the var-name is
                 * checked at the bottom of this branch. */
            }
            else if (!is_literal_list(bop->right))
                return false;
        }
        else if (bop->op == CYP_OP_STARTS_WITH || bop->op == CYP_OP_ENDS_WITH ||
                 bop->op == CYP_OP_CONTAINS || bop->op == CYP_OP_REGEX_MATCH)
        {
            if (!bop->right || bop->right->tag != CYP_AST_LITERAL_STRING)
                return false;
        }
        else if (bop->op == CYP_OP_ARRAY_CONTAINS)
        {
            if (!is_literal_constant(bop->right))
                return false;
        }
        else
        {
            /* Strip-pass: only remove the predicate from the residual
             * Filter when the SQL emitter is certain to have inlined
             * the value.  Pure literals are always safe.  PARAMs are
             * conditionally safe:
             *
             *   - `_pdb_lit_N` PARAMs (injected by the literal walker)
             *     ARE safe to strip: the walker puts them in the tree
             *     only when every eligible literal got a binding (past
             *     its cap it replaces none), and the bindings go into
             *     merged_params, so the SQL emitter always resolves
             *     them.  Stripping keeps the plan reuse that literal
             *     normalization exists for.
             *
             *   - User-typed `$name` PARAMs are NOT safe to strip:
             *     the SQL emitter declines a value that is not a
             *     scalar (a list, a map) and emits nothing, and a
             *     cached plan is reused across calls with different
             *     values.  Leave the predicate in the Filter, which
             *     answers it on every row.  A parameter the caller
             *     did not supply never reaches here: the entry
             *     refuses the statement before anything runs
             *     (cypher_require_params). */
            if (is_literal_constant(bop->right))
            {
                /* literal — safe to strip */
            }
            else if (bop->right && bop->right->tag == CYP_AST_PARAM)
            {
                CypherAstParam *p = (CypherAstParam *) bop->right;
                if (!p->name
                    || strncmp(p->name, "_pdb_lit_", 9) != 0)
                    return false;
                /* literal-walker-injected param — strip OK */
            }
            else
                return false;
        }

        /* Check if a target exists for this variable */
        if (find_expand_for_dst_var(plan, var_name, expr) ||
            find_expand_for_edge_var(plan, var_name, expr) ||
            find_scan_for_var(plan, var_name, expr))
            return true;

        /* Also check VarExpand targets */
        if (find_varexpand_for_edge_var(plan, var_name, expr) ||
            find_varexpand_for_dst_var(plan, var_name, expr))
            return true;
    }

    /* Function-wrapped predicate, func(var.prop) OP literal: kept in the
     * residual Filter, pushed or not.  The SQL a pushed one becomes
     * (try_push_func_predicate, pushable_func_shape) refuses a row
     * without the property, or whose property is a string that its SQL
     * form answers false for, and the Filter never sees a row the SQL
     * refused.  So the Filter covers one direction only: a row the SQL
     * passes and Cypher rejects, which includes every value that is not
     * a string.  A SQL form that answers false for a string where Cypher
     * answers true loses the row, and a function with such a form must
     * not be pushed (see is_pushable_func). */
    return false;
}

/*
 * Strip scalar predicates that were pushed into ScanNodes/Expand SQL
 * from the residual WHERE expression.  Returns NULL if all predicates
 * were consumed.
 */
static CypherAstNode *
strip_pushed_scalar_preds(CypherAstNode *where, CypherPlanNode *plan)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (!where)
        return NULL;

    /* AND: recurse on both sides */
    if (where->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop = (CypherAstBinaryOp *) where;
        if (bop->op == CYP_OP_AND)
        {
            CypherAstNode *left = strip_pushed_scalar_preds(bop->left, plan);
            CypherAstNode *right = strip_pushed_scalar_preds(bop->right, plan);
            if (!left && !right) return NULL;
            if (!left) return right;
            if (!right) return left;
            /* A new AND, never the tree's own rewritten: the next
             * planning of the same tree must find it whole. */
            if (left == bop->left && right == bop->right)
                return where;
            return make_and_node(left, right);
        }
    }

    /* Single predicate: strip if it was pushed */
    if (is_scalar_pred_pushed(where, plan))
        return NULL;

    return where;
}

/* ----------------------------------------------------------------
 * Strip `id(n) IN pdb_sql('...')` predicates the planner
 * already attached to ScanNodes via try_push_id_predicate.  Without
 * stripping, the residual Filter would re-evaluate the FUNC_CALL
 * `pdb_sql(...)` per row — and pdb_sql isn't registered as a
 * Cypher function (it's a planner-side syntax marker), so the
 * Filter would error.
 *
 * Recognizer: BINARY_OP IN, LHS = id(var) or var._id, RHS =
 * FUNC_CALL pdb_sql(<literal_string>), and the matching ScanNodes
 * actually has id_subquery_sql set (so the predicate WAS attached
 * — multiple `id(n) IN pdb_sql(...)` predicates on the same scan
 * are rejected by the planner; only the first attaches).
 * ---------------------------------------------------------------- */
static bool
is_consumed_id_sql_pred(CypherAstNode *expr, CypherPlanNode *plan)
{
    CypherAstBinaryOp *bop;
    const char *var_name = NULL;
    CypherPlanScanNodes *scan_target;
    CypherAstFuncCall *fc;
    bool negated = false;

    if (!expr)
        return false;

    /* Peel a leading NOT — the negated form is `NOT (id(n) IN pdb_sql(...))`
     * and was attached with id_subquery_sql_negated=true.  The match
     * has to agree on the negated direction so that a positive
     * predicate is not stripped against a negated attachment (or vice versa);
     * that would silently drop the safety check. */
    if (expr->tag == CYP_AST_UNARY_OP)
    {
        CypherAstUnaryOp *u = (CypherAstUnaryOp *) expr;
        if (u->op != CYP_UNARY_NOT || !u->operand)
            return false;
        expr = u->operand;
        negated = true;
    }

    if (expr->tag != CYP_AST_BINARY_OP)
        return false;
    bop = (CypherAstBinaryOp *) expr;
    if (bop->op != CYP_OP_IN)
        return false;

    /* LHS must resolve to a var name via id() or var._id, mirroring
     * try_push_id_predicate's two recognizers. */
    var_name = id_func_var_name(bop->left);
    if (!var_name && bop->left && bop->left->tag == CYP_AST_PROP_ACCESS)
    {
        CypherAstPropAccess *pa = (CypherAstPropAccess *) bop->left;
        if (pa->prop_name && strcmp(pa->prop_name, PDB_KEY_SYS_ID) == 0
            && pa->expr && pa->expr->tag == CYP_AST_IDENT)
            var_name = ((CypherAstIdent *) pa->expr)->name;
    }
    if (!var_name)
        return false;

    if (!bop->right || bop->right->tag != CYP_AST_FUNC_CALL)
        return false;
    fc = (CypherAstFuncCall *) bop->right;
    if (!fc->func_name || pg_strcasecmp(fc->func_name, "pdb_sql") != 0)
        return false;

    /* Predicate is "consumed" iff the matching ScanNodes OR the
     * matching Expand actually has the SQL text (or its param name)
     * attached AND the negated direction matches.  A positive
     * predicate is deliberately not stripped against a negated
     * attachment (or vice versa) — those are different conditions and the
     * residual Filter must keep evaluating the original expression. */
    scan_target = find_scan_for_var(plan, var_name, expr);
    if (scan_target
        && (scan_target->id_subquery_sql || scan_target->id_subquery_sql_param_name)
        && scan_target->id_subquery_sql_negated == negated)
        return true;
    {
        CypherPlanExpand *exp_target = find_expand_for_dst_var(plan, var_name, expr);
        if (exp_target
            && (exp_target->dst_id_subquery_sql || exp_target->dst_id_subquery_sql_param_name)
            && exp_target->dst_id_subquery_sql_negated == negated)
            return true;
    }
    return false;
}

static CypherAstNode *
strip_consumed_id_sql_preds(CypherAstNode *where, CypherPlanNode *plan)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (!where)
        return NULL;

    if (where->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop = (CypherAstBinaryOp *) where;
        if (bop->op == CYP_OP_AND)
        {
            CypherAstNode *left  = strip_consumed_id_sql_preds(bop->left,  plan);
            CypherAstNode *right = strip_consumed_id_sql_preds(bop->right, plan);
            if (!left && !right) return NULL;
            if (!left)  return right;
            if (!right) return left;
            /* A new AND, never the tree's own rewritten: the next
             * planning of the same tree must find it whole. */
            if (left == bop->left && right == bop->right)
                return where;
            return make_and_node(left, right);
        }
    }

    if (is_consumed_id_sql_pred(where, plan))
        return NULL;

    return where;
}

/* ============================================================================
 * Clause Planning
 * ============================================================================ */

/* Find the root variable name an expression depends on.  Walks
 * IDENT and PROP_ACCESS chains.  Returns NULL if the expression
 * references no variable (pure literals/params) or references
 * something unhandled. */
static const char *
inline_prop_root_var(CypherAstNode *v)
{
    while (v)
    {
        switch (v->tag)
        {
            case CYP_AST_IDENT:
                return ((CypherAstIdent *) v)->name;
            case CYP_AST_PROP_ACCESS:
                v = ((CypherAstPropAccess *) v)->expr;
                continue;
            default:
                return NULL;
        }
    }
    return NULL;
}

/*
 * Functions whose value is a function of their arguments alone: none
 * reads the graph, the clock or a random source, so a call gives the same
 * value however often it is evaluated.  (The relationship CREATE's batch
 * has a list of its own that admits rand() and the clock: it decides only
 * what the rows may read, not how often a value is computed.)
 */
static const char *const correlate_value_funcs[] = {
    "abs", "ceil", "coalesce", "exp", "floor", "head", "last", "left",
    "log", "log10", "ltrim", "replace", "reverse", "right", "round", "rtrim",
    "sign", "size", "split", "sqrt", "substring", "toboolean",
    "tobooleanornull", "tofloat", "tofloatornull", "tointeger",
    "tointegerornull", "tolower", "tostring", "tostringornull", "toupper",
    "trim",
};

/*
 * A key value the correlated anchor's map can carry beyond a bare
 * reference: built from literals, parameters, variables bound before the
 * MATCH, property access, subscripts, unary and binary operators and calls
 * of correlate_value_funcs.  *refs counts the variables it names; a value
 * naming none is a constant, which the map already keeps.  The anchor's
 * scan evaluates the map against the input row, once a row
 * (exec_scan_nodes); the filter it replaces evaluated the value once a
 * (row, node) pair, which for such a value is the same.
 */
static bool
correlatable_value(CypherAstNode *v, CypherPlanner *p,
                   const bool *keep_bound, int keep_bound_n, int *refs)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    if (v == NULL)
        return false;
    switch (v->tag)
    {
        case CYP_AST_LITERAL_INT:
        case CYP_AST_LITERAL_FLOAT:
        case CYP_AST_LITERAL_STRING:
        case CYP_AST_LITERAL_BOOL:
        case CYP_AST_LITERAL_NULL:
        case CYP_AST_PARAM:
            return true;
        case CYP_AST_IDENT:
        {
            int         slot = cypher_var_table_lookup(p->vars,
                                                       ((CypherAstIdent *) v)->name);

            if (slot < 0 || slot >= keep_bound_n || !keep_bound[slot])
                return false;
            (*refs)++;
            return true;
        }
        case CYP_AST_PROP_ACCESS:
            return correlatable_value(((CypherAstPropAccess *) v)->expr, p,
                                      keep_bound, keep_bound_n, refs);
        case CYP_AST_SUBSCRIPT:
            return correlatable_value(((CypherAstSubscript *) v)->expr, p,
                                      keep_bound, keep_bound_n, refs) &&
                   correlatable_value(((CypherAstSubscript *) v)->index, p,
                                      keep_bound, keep_bound_n, refs);
        case CYP_AST_UNARY_OP:
            return correlatable_value(((CypherAstUnaryOp *) v)->operand, p,
                                      keep_bound, keep_bound_n, refs);
        case CYP_AST_BINARY_OP:
            return correlatable_value(((CypherAstBinaryOp *) v)->left, p,
                                      keep_bound, keep_bound_n, refs) &&
                   correlatable_value(((CypherAstBinaryOp *) v)->right, p,
                                      keep_bound, keep_bound_n, refs);
        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) v;
            size_t      i;
            int         a;
            bool        known = false;

            if (fc->func_name == NULL || fc->distinct)
                return false;
            for (i = 0; i < lengthof(correlate_value_funcs); i++)
                if (pg_strcasecmp(fc->func_name, correlate_value_funcs[i]) == 0)
                {
                    known = true;
                    break;
                }
            if (!known)
                return false;
            for (a = 0; a < fc->args.count; a++)
                if (!correlatable_value(fc->args.items[a], p, keep_bound,
                                        keep_bound_n, refs))
                    return false;
            return true;
        }
        default:
            return false;
    }
}

/* Decide whether an inline-prop entry needs peeling into a WHERE
 * predicate.  Three cases stay in the inline path:
 *
 *  - Pure literals / params — evaluate correctly against an empty
 *    row.
 *  - References to an unknown identifier (not in p->vars) — leave
 *    for exec-time resolution.  (Inside a FOREACH the call site's
 *    foreach_depth guard skips the peel altogether: the SQL emitter
 *    resolves the iteration variable from the feed row.)
 *  - References to a variable the caller marks in keep_bound (bound
 *    before this MATCH): the scan becomes a correlated lookup fed the
 *    input row (see the body).
 *
 * Everything else gets peeled.  Specifically, references to ANY
 * known variable (including the same-MATCH ScanNodes source var
 * `a` for an edge pattern `-[r {prop: a.kind}]->`) are peeled
 * because the SQL emitter evaluates the inline map against an
 * empty row at SQL-build time and silently gets NULL.  The
 * synthesized WHERE predicate runs through cypher_eval_expr which
 * resolves any in-pattern variable correctly.
 *
 * Whether a variable is bound yet (`p->var_bound[slot]`) does not
 * decide the peel: for an edge pattern the source node `a` is not
 * bound when the rel pattern is walked at plan_match entry, even
 * though it WILL be bound by the time the synthesized WHERE filter
 * runs at exec time, so a bound test would keep a map the emitter
 * cannot evaluate. */
static bool
inline_prop_needs_peel(CypherAstNode *v, CypherPlanner *p,
                       const bool *keep_bound, int keep_bound_n)
{
    const char *root_var;
    int slot;

    if (!v)
        return false;
    switch (v->tag)
    {
        case CYP_AST_LITERAL_INT:
        case CYP_AST_LITERAL_FLOAT:
        case CYP_AST_LITERAL_STRING:
        case CYP_AST_LITERAL_BOOL:
        case CYP_AST_LITERAL_NULL:
        case CYP_AST_PARAM:
            return false;
        default:
            break;
    }
    root_var = inline_prop_root_var(v);
    if (!root_var)
    {
        int         refs = 0;

        /* An expression of variables bound before this MATCH, for the
         * correlated anchor (keep_bound set): kept, as a bare reference
         * is (correlatable_value). */
        if (plexaridb_plan_correlated_expressions && keep_bound != NULL &&
            p != NULL && p->vars != NULL &&
            correlatable_value(v, p, keep_bound, keep_bound_n, &refs) &&
            refs > 0)
            return false;
        /* Any other non-trivial expression (a pattern, a subquery, a
         * function this planner does not know to be one of its
         * arguments alone): peeled into the WHERE. */
        return true;
    }
    if (!p || !p->vars)
        return false;
    slot = cypher_var_table_lookup(p->vars, root_var);
    if (slot < 0)
        return false;     /* unknown var — let exec time resolve it */
    /* A reference to a variable bound BEFORE this MATCH stays in
     * the map when the caller says so -- the scan it belongs to will be
     * a correlated lookup fed the input row, where the intact map is the
     * indexed probe (the peeled form is a text compare over the label). */
    if (keep_bound != NULL && slot < keep_bound_n && keep_bound[slot])
        return false;
    return true;
}

/* Build `var.key = value` as a synthesized predicate AST. */
static CypherAstNode *
make_eq_propaccess_value(const char *var_name, const char *key,
                         CypherAstNode *value)
{
    CypherAstIdent *id = MAKE_AST(CypherAstIdent, CYP_AST_IDENT, 0, 0);
    CypherAstPropAccess *pa = MAKE_AST(CypherAstPropAccess,
                                        CYP_AST_PROP_ACCESS, 0, 0);
    CypherAstBinaryOp *eq = MAKE_AST(CypherAstBinaryOp,
                                      CYP_AST_BINARY_OP, 0, 0);
    id->name = pstrdup(var_name);
    pa->expr = (CypherAstNode *) id;
    pa->prop_name = pstrdup(key);
    eq->op = CYP_OP_EQ;
    eq->left = (CypherAstNode *) pa;
    eq->right = value;
    return (CypherAstNode *) eq;
}

/* Peel outer-ref inline-prop entries from a generic (variable,
 * properties) pair: node patterns and edge patterns share the same shape
 * (variable name + LITERAL_MAP).  References to already-plan-bound
 * variables become synthesized EQ predicates ANDed onto *where_acc.  Pure
 * literals/params stay in the map so the JSONB @>-containment fast path
 * still applies; references to NOT-yet-bound vars (FOREACH iteration vars)
 * also stay so append_inline_props_sql can resolve them via
 * foreach_feed_rs.
 *
 * Skipped when var_name is NULL (anonymous patterns) -- there's no
 * `var.key` to write predicates against.  Answers the properties to plan
 * with: the map itself when nothing is peeled, a planner-owned map of the
 * entries kept, or NULL when every entry is peeled.  The statement's map
 * is never edited: the next planning of the same tree must peel it
 * again. */
static CypherAstNode *
extract_outer_ref_inline_props_var(const char *var_name,
                                   CypherAstNode *properties,
                                   CypherAstNode **where_acc,
                                   CypherPlanner *p,
                                   const bool *keep_bound, int keep_bound_n)
{
    CypherAstLiteralMap *map;
    CypherAstLiteralMap *kept_map;
    CypherAstNode **kept;
    int n_kept = 0;
    int i;

    if (!var_name || !properties || properties->tag != CYP_AST_LITERAL_MAP)
        return properties;

    map = (CypherAstLiteralMap *) properties;
    kept = palloc(Max(map->entries.count, 1) * sizeof(CypherAstNode *));

    for (i = 0; i < map->entries.count; i++)
    {
        CypherAstMapEntry *e = (CypherAstMapEntry *) map->entries.items[i];
        if (!e || e->is_spread || !e->key || !e->value)
        {
            kept[n_kept++] = (CypherAstNode *) e;
            continue;
        }
        if (!inline_prop_needs_peel(e->value, p, keep_bound, keep_bound_n))
        {
            kept[n_kept++] = (CypherAstNode *) e;
            continue;
        }
        /* Outer-bound ref: peel into a WHERE predicate. */
        {
            CypherAstNode *eq = make_eq_propaccess_value(var_name,
                                                         e->key, e->value);
            *where_acc = *where_acc
                ? make_and_node(*where_acc, eq)
                : eq;
        }
    }
    if (n_kept == map->entries.count)
    {
        pfree(kept);
        return properties;
    }
    if (n_kept == 0)
    {
        pfree(kept);
        return NULL;
    }
    kept_map = planner_ast_copy(map, sizeof(CypherAstLiteralMap));
    kept_map->entries.items = kept;
    kept_map->entries.count = n_kept;
    kept_map->entries.capacity = Max(map->entries.count, 1);
    return (CypherAstNode *) kept_map;
}

/* Whether an inline map reads a variable: one of its values is not a
 * literal or parameter (inline_prop_needs_peel with nothing kept). */
static bool
map_reads_variable(CypherAstNode *properties, CypherPlanner *p)
{
    CypherAstLiteralMap *map;
    int         i;

    if (!properties || properties->tag != CYP_AST_LITERAL_MAP)
        return false;
    map = (CypherAstLiteralMap *) properties;
    for (i = 0; i < map->entries.count; i++)
    {
        CypherAstMapEntry *e = (CypherAstMapEntry *) map->entries.items[i];

        if (e && !e->is_spread && e->key && e->value &&
            inline_prop_needs_peel(e->value, p, NULL, 0))
            return true;
    }
    return false;
}

/* A planner-owned copy of an anonymous node or relationship carrying a
 * name of the planner's own, in the variable table: what an inline map
 * that reads a variable needs to be peeled onto the WHERE.  The
 * statement's own pattern stays anonymous; the next planning names its
 * copy again. */
static CypherAstNode *
planner_named_anonymous(CypherPlanner *p, CypherAstNode *el)
{
    char        name[32];

    if (el->tag == CYP_AST_NODE_PATTERN)
    {
        CypherAstNodePattern *c =
            planner_ast_copy(el, sizeof(CypherAstNodePattern));

        planner_generated_name(p->vars, &p->anon_counter, "",
                               name, sizeof(name));
        c->variable = ast_strdup(c, name);
        planner_add_synthetic_var(p, name, CYP_VAR_NODE);
        return (CypherAstNode *) c;
    }
    else
    {
        CypherAstRelPattern *c =
            planner_ast_copy(el, sizeof(CypherAstRelPattern));

        planner_generated_name(p->vars, &p->anon_counter, "e_",
                               name, sizeof(name));
        c->variable = ast_strdup(c, name);
        planner_add_synthetic_var(p, name, CYP_VAR_EDGE);
        return (CypherAstNode *) c;
    }
}

/* A planner-owned copy of a list's item array, for a copy of the node
 * that holds it. */
static CypherAstNode **
planner_items_copy(const CypherAstList *list)
{
    CypherAstNode **items = palloc(Max(list->count, 1) * sizeof(CypherAstNode *));

    if (list->count > 0)
        memcpy(items, list->items, list->count * sizeof(CypherAstNode *));
    return items;
}

/* Walk the pattern AST and peel outer-ref inline-props from every
 * NodePattern AND every RelPattern (edge pattern).  Same root
 * cause for both: append_inline_props_sql evaluates the LITERAL_MAP
 * against an empty row at SQL-build time, so any value referencing
 * an outer-bound variable (e.g. -[r {category: a.kind}]->) silently
 * becomes NULL and the predicate matches nothing.  WHERE-form
 * (`-[r:...]->(b) WHERE r.category = a.kind`) is the workaround;
 * this rewrite peels inline-prop entries to that form so users
 * don't have to.
 *
 * Answers the pattern to plan: the statement's own when nothing is
 * peeled, else a planner-owned copy of the path from the pattern down to
 * each element whose map lost entries. */
static CypherAstNode *
extract_outer_inline_in_pattern(CypherAstNode *pattern,
                                CypherAstNode **where_acc,
                                CypherPlanner *p,
                                const bool *bound_before, int bound_before_n)
{
    CypherAstPattern *pat;
    CypherAstPattern *pat_copy = NULL;
    int pi;

    if (!pattern || pattern->tag != CYP_AST_PATTERN)
        return pattern;
    pat = (CypherAstPattern *) pattern;
    for (pi = 0; pi < pat->paths.count; pi++)
    {
        CypherAstNode *path_node = pat->paths.items[pi];
        CypherAstPatternPath *path;
        CypherAstPatternPath *path_copy = NULL;
        int ei;

        if (!path_node || path_node->tag != CYP_AST_PATTERN_PATH)
            continue;
        path = (CypherAstPatternPath *) path_node;
        for (ei = 0; ei < path->elements.count; ei++)
        {
            CypherAstNode *el = path->elements.items[ei];
            CypherAstNode *el_planned = el;

            if (!el)
                continue;
            if (el->tag == CYP_AST_NODE_PATTERN)
            {
                CypherAstNodePattern *np = (CypherAstNodePattern *) el;
                CypherAstNode *props;
                const bool *keep = NULL;
                int keep_n = 0;

                /* An anonymous node whose map reads a variable is named
                 * for this planning, so its entries peel as a named
                 * node's do (or stay for its correlated lookup). */
                if (np->variable == NULL && map_reads_variable(np->properties, p))
                {
                    np = (CypherAstNodePattern *) planner_named_anonymous(p, el);
                    el_planned = (CypherAstNode *) np;
                }

                /* The path's FIRST node, when its own variable is
                 * not yet bound, becomes a scan -- with an input, a
                 * cartesian that mark_correlated_anchors will make a
                 * per-row lookup.  References to variables bound before
                 * this MATCH stay in its map (see inline_prop_needs_peel);
                 * every other position keeps the peel. */
                if (ei == 0 && bound_before != NULL &&
                    plexaridb_plan_correlated_anchor && np->variable != NULL)
                {
                    int vslot = cypher_var_table_lookup(p->vars, np->variable);

                    if (vslot < 0 || p->var_bound == NULL ||
                        !p->var_bound[vslot])
                    {
                        keep = bound_before;
                        keep_n = bound_before_n;
                    }
                }
                props = extract_outer_ref_inline_props_var(np->variable,
                                                           np->properties,
                                                           where_acc, p,
                                                           keep, keep_n);
                if (props != np->properties)
                {
                    CypherAstNodePattern *c =
                        planner_ast_copy(np, sizeof(CypherAstNodePattern));

                    c->properties = props;
                    el_planned = (CypherAstNode *) c;
                }
            }
            else if (el->tag == CYP_AST_REL_PATTERN)
            {
                CypherAstRelPattern *rp = (CypherAstRelPattern *) el;
                CypherAstNode *props;

                /* An anonymous fixed-length relationship likewise. */
                if (rp->variable == NULL && !rp->var_length &&
                    map_reads_variable(rp->properties, p))
                {
                    rp = (CypherAstRelPattern *) planner_named_anonymous(p, el);
                    el_planned = (CypherAstNode *) rp;
                }
                props = extract_outer_ref_inline_props_var(rp->variable,
                                                           rp->properties,
                                                           where_acc, p, NULL, 0);

                if (props != rp->properties)
                {
                    CypherAstRelPattern *c =
                        planner_ast_copy(rp, sizeof(CypherAstRelPattern));

                    c->properties = props;
                    el_planned = (CypherAstNode *) c;
                }
            }
            if (el_planned != el)
            {
                if (path_copy == NULL)
                {
                    path_copy = planner_ast_copy(path, sizeof(CypherAstPatternPath));
                    path_copy->elements.items = planner_items_copy(&path->elements);
                    path_copy->elements.capacity = Max(path->elements.count, 1);
                }
                path_copy->elements.items[ei] = el_planned;
            }
        }
        if (path_copy != NULL)
        {
            if (pat_copy == NULL)
            {
                pat_copy = planner_ast_copy(pat, sizeof(CypherAstPattern));
                pat_copy->paths.items = planner_items_copy(&pat->paths);
                pat_copy->paths.capacity = Max(pat->paths.count, 1);
            }
            pat_copy->paths.items[pi] = (CypherAstNode *) path_copy;
        }
    }
    return pat_copy != NULL ? (CypherAstNode *) pat_copy : pattern;
}

/* The top-level conjuncts of an AND tree, in order. */
static void
where_conjuncts(CypherAstNode *e, CypherAstList *out)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    if (e == NULL)
        return;
    if (e->tag == CYP_AST_BINARY_OP &&
        ((CypherAstBinaryOp *) e)->op == CYP_OP_AND)
    {
        where_conjuncts(((CypherAstBinaryOp *) e)->left, out);
        where_conjuncts(((CypherAstBinaryOp *) e)->right, out);
        return;
    }
    cypher_ast_list_append(out, e);
}

/* The path of pat that is one node named var, or -1. */
static int
lone_node_path(CypherAstPattern *pat, const char *var)
{
    int         pi;

    for (pi = 0; pi < pat->paths.count; pi++)
    {
        CypherAstNode *pn = pat->paths.items[pi];
        CypherAstPatternPath *path;
        CypherAstNodePattern *np;

        if (pn == NULL || pn->tag != CYP_AST_PATTERN_PATH)
            continue;
        path = (CypherAstPatternPath *) pn;
        if (path->elements.count != 1 || path->elements.items[0] == NULL ||
            path->elements.items[0]->tag != CYP_AST_NODE_PATTERN)
            continue;
        np = (CypherAstNodePattern *) path->elements.items[0];
        if (np->variable != NULL && strcmp(np->variable, var) == 0)
            return pi;
    }
    return -1;
}

/* Whether a map holds key, or a spread that could. */
static bool
map_may_hold_key(CypherAstNode *props, const char *key)
{
    CypherAstLiteralMap *map;
    int         i;

    if (props == NULL)
        return false;
    if (props->tag != CYP_AST_LITERAL_MAP)
        return true;
    map = (CypherAstLiteralMap *) props;
    for (i = 0; i < map->entries.count; i++)
    {
        CypherAstMapEntry *e = (CypherAstMapEntry *) map->entries.items[i];

        if (e == NULL || e->is_spread || e->key == NULL ||
            strcmp(e->key, key) == 0)
            return true;
    }
    return false;
}

/*
 * A WHERE conjunct `a.k = E` or `E = a.k` of a plain MATCH, where a is a
 * one-node path of the pattern not bound before the MATCH, its map holds no
 * k, and E is a value correlatable_value takes: k: E joins a's map and the
 * conjunct leaves the WHERE.  `MATCH (a {k: E})` is `MATCH (a) WHERE a.k =
 * E` by the language, and the map's comparison is that equality (a
 * containment, with list and map values compared whole).  In the map, a's
 * scan becomes the lookup the input row feeds (the entry is kept for the
 * correlated anchor); in the WHERE it filtered a product of the rows with
 * the whole label.  The pattern is the statement's: each move copies the
 * pattern's path list, the path, its node and the map, and the planned
 * pattern and the WHERE left come back through pattern_out and where_acc.
 * Answers whether anything moved.
 */
static bool
correlate_where_keys(CypherPlanner *p, CypherAstNode *pattern,
                     CypherAstNode *where,
                     const bool *bound_before, int bound_before_n,
                     CypherAstNode **pattern_out, CypherAstNode **where_acc)
{
    CypherAstPattern *pat;
    CypherAstPattern *pat_copy = NULL;
    CypherAstList conj;
    CypherAstNode *rest = NULL;
    bool        moved = false;
    int         ci;

    if (pattern == NULL || pattern->tag != CYP_AST_PATTERN ||
        where == NULL || p->vars == NULL)
        return false;
    pat = (CypherAstPattern *) pattern;
    cypher_ast_list_init(&conj);
    where_conjuncts(where, &conj);

    for (ci = 0; ci < conj.count; ci++)
    {
        CypherAstNode *c = conj.items[ci];
        CypherAstPattern *cur = pat_copy ? pat_copy : pat;
        CypherAstBinaryOp *eq;
        CypherAstPropAccess *pa = NULL;
        CypherAstNode *value = NULL;
        const char *var;
        int         vslot;
        int         pi;
        int         refs = 0;
        CypherAstPatternPath *cur_path;
        CypherAstNodePattern *cur_np;
        CypherAstPatternPath *path_new;
        CypherAstNodePattern *np_new;
        CypherAstLiteralMap *map_new;
        CypherAstMapEntry *entry;

        if (c->tag != CYP_AST_BINARY_OP ||
            ((CypherAstBinaryOp *) c)->op != CYP_OP_EQ)
            goto keep;
        eq = (CypherAstBinaryOp *) c;
        if (eq->left && eq->left->tag == CYP_AST_PROP_ACCESS &&
            ((CypherAstPropAccess *) eq->left)->expr &&
            ((CypherAstPropAccess *) eq->left)->expr->tag == CYP_AST_IDENT)
        {
            pa = (CypherAstPropAccess *) eq->left;
            value = eq->right;
        }
        if ((pa == NULL ||
             lone_node_path(cur, ((CypherAstIdent *) pa->expr)->name) < 0) &&
            eq->right && eq->right->tag == CYP_AST_PROP_ACCESS &&
            ((CypherAstPropAccess *) eq->right)->expr &&
            ((CypherAstPropAccess *) eq->right)->expr->tag == CYP_AST_IDENT)
        {
            pa = (CypherAstPropAccess *) eq->right;
            value = eq->left;
        }
        /* A reserved key reads a system field in a WHERE, and a pattern
         * map refuses it. */
        if (pa == NULL || pa->prop_name == NULL || value == NULL ||
            pdb_is_reserved_prop_key(pa->prop_name, (int) strlen(pa->prop_name)))
            goto keep;
        var = ((CypherAstIdent *) pa->expr)->name;
        vslot = cypher_var_table_lookup(p->vars, var);
        if (vslot >= 0 && p->var_bound != NULL && p->var_bound[vslot])
            goto keep;
        pi = lone_node_path(cur, var);
        if (pi < 0 ||
            !correlatable_value(value, p, bound_before, bound_before_n, &refs) ||
            refs == 0)
            goto keep;
        cur_path = (CypherAstPatternPath *) cur->paths.items[pi];
        cur_np = (CypherAstNodePattern *) cur_path->elements.items[0];
        if (map_may_hold_key(cur_np->properties, pa->prop_name))
            goto keep;

        /* The move, into copies: the map with the entry added, the node
         * holding it, the path holding the node, the path list. */
        if (cur_np->properties != NULL)
        {
            CypherAstLiteralMap *old = (CypherAstLiteralMap *) cur_np->properties;

            map_new = planner_ast_copy(old, sizeof(CypherAstLiteralMap));
            map_new->entries.items = planner_items_copy(&old->entries);
            map_new->entries.capacity = Max(old->entries.count, 1);
        }
        else
        {
            map_new = MAKE_AST(CypherAstLiteralMap, CYP_AST_LITERAL_MAP, 0, 0);
            cypher_ast_list_init(&map_new->entries);
        }
        entry = MAKE_AST(CypherAstMapEntry, CYP_AST_MAP_ENTRY, 0, 0);
        entry->key = pstrdup(pa->prop_name);
        entry->value = value;
        entry->is_spread = false;
        cypher_ast_list_append(&map_new->entries, (CypherAstNode *) entry);
        np_new = planner_ast_copy(cur_np, sizeof(CypherAstNodePattern));
        np_new->properties = (CypherAstNode *) map_new;
        path_new = planner_ast_copy(cur_path, sizeof(CypherAstPatternPath));
        path_new->elements.items = planner_items_copy(&cur_path->elements);
        path_new->elements.capacity = Max(cur_path->elements.count, 1);
        path_new->elements.items[0] = (CypherAstNode *) np_new;
        if (pat_copy == NULL)
        {
            pat_copy = planner_ast_copy(pat, sizeof(CypherAstPattern));
            pat_copy->paths.items = planner_items_copy(&pat->paths);
            pat_copy->paths.capacity = Max(pat->paths.count, 1);
        }
        pat_copy->paths.items[pi] = (CypherAstNode *) path_new;
        moved = true;
        continue;

keep:
        rest = rest ? make_and_node(rest, c) : c;
    }

    if (!moved)
        return false;
    *pattern_out = (CypherAstNode *) pat_copy;
    *where_acc = rest;
    return true;
}

/* Does expr reference any variable that was bound before the
 * current MATCH (per the snapshot taken at plan_match entry)? */
static bool
expr_references_bound_before(CypherAstNode *expr, CypherPlanner *p,
                             const bool *bound_before, int bound_before_n)
{
    int i;

    if (expr == NULL || bound_before == NULL || p->vars == NULL)
        return false;
    for (i = 0; i < p->vars->count; i++)
    {
        int slot = p->vars->entries[i].slot;

        if (slot >= 0 && slot < bound_before_n && bound_before[slot] &&
            ast_expr_references_var(expr, p->vars->entries[i].name))
            return true;
    }
    return false;
}

/* Walk the plan this MATCH produced (stopping at its input) and
 * flip every cartesian whose right-hand scan references a variable
 * bound before the MATCH to the correlated nested loop.  The executor
 * then re-runs the scan per input row with that row as its feed, so the
 * scan's inline map / pushed WHERE resolve against real values and the
 * SQL is an indexed probe instead of a label scan per row (or, for an
 * inline map with an unresolved reference, a label scan that matched
 * nothing). */
static void
mark_correlated_anchors(CypherPlanNode *node, CypherPlanNode *input,
                        CypherPlanner *p,
                        const bool *bound_before, int bound_before_n)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (node == NULL || node == input || bound_before == NULL)
        return;
    if (node->tag == CYP_PLAN_CARTESIAN && node->right_child != NULL &&
        node->right_child->tag == CYP_PLAN_SCAN_NODES)
    {
        CypherPlanCartesian *cart = (CypherPlanCartesian *) node;
        CypherPlanScanNodes *scan = (CypherPlanScanNodes *) node->right_child;

        if (!cart->correlated_nl &&
            (expr_references_bound_before(scan->inline_props, p,
                                          bound_before, bound_before_n) ||
             expr_references_bound_before(scan->scan_where_expr, p,
                                          bound_before, bound_before_n)))
            cart->correlated_nl = true;
    }
    mark_correlated_anchors(node->child, input, p, bound_before, bound_before_n);
    mark_correlated_anchors(node->right_child, input, p, bound_before, bound_before_n);
}

/* collect_bound_vars_below — the variable names a plan subtree binds
 * into its output rows.  Used by the cross-source dedup proof: global
 * dedup is sound only when nothing above the var-expand can tell its
 * input rows apart, so every name bound below (except the expansion's
 * own src) must be unreferenced above.  Returns false when the subtree
 * contains a node kind this walker does not understand (CALL, LOAD CSV,
 * ...): the caller then refuses the optimization rather than guessing. */
#define DEDUP_BELOW_MAX 32
static bool
collect_bound_vars_below_walk(CypherPlanNode *node, const char **names, int *n, uint64 gen)
{
    int i;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    if (node != NULL && !plan_walk_first(node, gen))
        return true;

    if (node == NULL)
        return true;
    if (*n >= DEDUP_BELOW_MAX)
        return false;

    switch (node->tag)
    {
        case CYP_PLAN_SCAN_NODES:
        {
            CypherPlanScanNodes *s = (CypherPlanScanNodes *) node;
            if (s->variable && *n < DEDUP_BELOW_MAX)
                names[(*n)++] = s->variable;
            break;
        }
        case CYP_PLAN_EXPAND:
        {
            CypherPlanExpand *e = (CypherPlanExpand *) node;
            if (e->dst_var && *n < DEDUP_BELOW_MAX)
                names[(*n)++] = e->dst_var;
            if (e->edge_var && *n < DEDUP_BELOW_MAX)
                names[(*n)++] = e->edge_var;
            break;
        }
        case CYP_PLAN_VAR_EXPAND:
        {
            CypherPlanVarExpand *v = (CypherPlanVarExpand *) node;
            if (v->dst_var && *n < DEDUP_BELOW_MAX)
                names[(*n)++] = v->dst_var;
            if (v->edge_var && *n < DEDUP_BELOW_MAX)
                names[(*n)++] = v->edge_var;
            if (v->path_var && *n < DEDUP_BELOW_MAX)
                names[(*n)++] = v->path_var;
            break;
        }
        case CYP_PLAN_UNWIND:
        {
            CypherPlanUnwind *u = (CypherPlanUnwind *) node;
            if (u->alias && *n < DEDUP_BELOW_MAX)
                names[(*n)++] = u->alias;
            break;
        }
        case CYP_PLAN_PROJECT:
        {
            CypherPlanProject *pr = (CypherPlanProject *) node;
            for (i = 0; i < pr->item_count; i++)
                if (pr->items[i].alias && *n < DEDUP_BELOW_MAX)
                    names[(*n)++] = pr->items[i].alias;
            break;
        }
        case CYP_PLAN_AGGREGATE:
        {
            CypherPlanAggregate *ag = (CypherPlanAggregate *) node;
            for (i = 0; i < ag->group_count; i++)
                if (ag->group_keys[i].alias && *n < DEDUP_BELOW_MAX)
                    names[(*n)++] = ag->group_keys[i].alias;
            for (i = 0; i < ag->agg_count; i++)
                if (ag->agg_items[i].alias && *n < DEDUP_BELOW_MAX)
                    names[(*n)++] = ag->agg_items[i].alias;
            break;
        }
        /* Row-shape-preserving operators: nothing bound here. */
        case CYP_PLAN_FILTER:
        case CYP_PLAN_SORT:
        case CYP_PLAN_SKIP:
        case CYP_PLAN_LIMIT:
        case CYP_PLAN_DISTINCT:
        case CYP_PLAN_PATH_SELECT:
        case CYP_PLAN_CARTESIAN:
        case CYP_PLAN_OPTIONAL:
            break;
        default:
            return false;   /* unknown binder — refuse */
    }
    if (!collect_bound_vars_below_walk(node->child, names, n, gen))
        return false;
    return collect_bound_vars_below_walk(node->right_child, names, n, gen);
}

static bool
collect_bound_vars_below(CypherPlanNode *node, const char **names, int *n)
{
    return collect_bound_vars_below_walk(node, names, n, ++plan_walk_gen);
}


/* ---- The endpoint OR split ----------------------------------------------
 *
 * `MATCH (a)-[...]-(b) WHERE P(a) OR Q(b)`, P naming only a and Q only
 * b, each an anchor form (`var.key = literal`), on a path the inversion
 * may rewrite: neither half can be pushed to a scan while the OR spans
 * both ends, so the plan walks the whole first label and filters.
 * Exactly:
 *
 *     rows(P OR Q) = rows(P)  UNION ALL  rows(Q AND NOT coalesce(P, false))
 *
 * (a row's P is true, or it is not; the halves are disjoint, and a null
 * P with a true Q lands in the second).  Each half is one anchored
 * MATCH: the first from a, the second from b through the inversion.
 * Only a MATCH with no input (a correlated one would run the input per
 * half) that is not OPTIONAL. */
static CypherAstNode *
make_not_true_node(CypherAstNode *pred)
{
    CypherAstFuncCall *fc = MAKE_AST(CypherAstFuncCall, CYP_AST_FUNC_CALL,
                                     0, 0);
    CypherAstLiteralBool *f = MAKE_AST(CypherAstLiteralBool,
                                       CYP_AST_LITERAL_BOOL, 0, 0);
    CypherAstUnaryOp *n = MAKE_AST(CypherAstUnaryOp, CYP_AST_UNARY_OP, 0, 0);

    f->value = false;
    fc->func_name = pstrdup("coalesce");
    cypher_ast_list_init(&fc->args);
    cypher_ast_list_append(&fc->args, pred);
    cypher_ast_list_append(&fc->args, (CypherAstNode *) f);
    n->op = CYP_UNARY_NOT;
    n->operand = (CypherAstNode *) fc;
    return (CypherAstNode *) n;
}

static CypherPlanNode *
plan_match_or_split(CypherPlanner *p, CypherAstMatch *m)
{
    CypherAstPattern *pat;
    CypherAstPatternPath *path;
    CypherAstNodePattern *first, *last;
    CypherAstBinaryOp *w;
    CypherAstNode *p_first, *p_last;
    CypherAstMatch *ma, *mb;
    CypherPlanNode *left, *right;
    CypherPlanUnion *un;
    bool *saved = NULL;
    int   saved_n = 0, i;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (!plexaridb_opt_path_inversion || m->optional || m->where == NULL ||
        m->pattern == NULL || m->pattern->tag != CYP_AST_PATTERN)
        return NULL;
    pat = (CypherAstPattern *) m->pattern;
    if (pat->paths.count != 1 ||
        pat->paths.items[0]->tag != CYP_AST_PATTERN_PATH)
        return NULL;
    path = (CypherAstPatternPath *) pat->paths.items[0];
    if (!path_invertible(p, path))
        return NULL;
    first = (CypherAstNodePattern *) path->elements.items[0];
    last = (CypherAstNodePattern *)
        path->elements.items[path->elements.count - 1];
    if (first->variable == NULL || last->variable == NULL ||
        first->properties != NULL || last->properties != NULL)
        return NULL;
    if (m->where->tag != CYP_AST_BINARY_OP)
        return NULL;
    w = (CypherAstBinaryOp *) m->where;
    if (w->op != CYP_OP_OR || w->left == NULL || w->right == NULL)
        return NULL;
    if (expr_names_only_var(w->left, first->variable) &&
        expr_names_only_var(w->right, last->variable))
    {
        p_first = w->left;
        p_last = w->right;
    }
    else if (expr_names_only_var(w->right, first->variable) &&
             expr_names_only_var(w->left, last->variable))
    {
        p_first = w->right;
        p_last = w->left;
    }
    else
        return NULL;
    if (!where_anchors_var(p_first, first->variable) ||
        !where_anchors_var(p_last, last->variable))
        return NULL;

    ma = palloc(sizeof(CypherAstMatch));
    *ma = *m;
    ma->where = p_first;
    mb = palloc(sizeof(CypherAstMatch));
    *mb = *m;
    mb->where = make_and_node(p_last, make_not_true_node(p_first));

    /* Both halves bind the same variables from nothing: the second is
     * planned under the binding state the first started from. */
    if (p->var_bound != NULL && p->vars != NULL)
    {
        saved_n = p->vars->count;
        saved = palloc(saved_n * sizeof(bool));
        memcpy(saved, p->var_bound, saved_n * sizeof(bool));
    }
    left = plan_match(p, ma, NULL);
    if (p->had_error || left == NULL)
        return NULL;
    if (saved != NULL && p->var_bound != NULL)
    {
        for (i = 0; i < saved_n; i++)
            p->var_bound[i] = saved[i];
        for (i = saved_n; i < p->vars->count; i++)
            p->var_bound[i] = false;
        pfree(saved);
    }
    right = plan_match(p, mb, NULL);
    if (p->had_error || right == NULL)
        return NULL;

    un = MAKE_PLAN(CypherPlanUnion, CYP_PLAN_UNION);
    un->union_all = true;
    un->set_op_kind = CYP_SETOP_UNION_ALL;
    un->base.child = left;
    un->base.right_child = right;
    return (CypherPlanNode *) un;
}

/* A synthetic variable in the table, with room for it in var_bound. */
static void
planner_add_synthetic_var(CypherPlanner *p, const char *name, CypherVarKind kind)
{
    (void) planner_var_add(p, name, kind);
}

/*
 * The path a GQL selector chooses among after its pattern is planned
 * (PathSelect), or NULL when nothing does that: no selector, a legacy
 * shortestPath() wrapper (its own semantics), a lone node (one path per
 * partition already), or a single variable-length relationship, whose
 * walk selects per pair of ends itself (VarExpand).  Fixed-length
 * relationships and paths of several relationships remain: the walk of
 * one relationship knows nothing of the path's ends.  The parser has left
 * a selector one path.
 */
static CypherAstPatternPath *
path_select_target(CypherAstMatch *m)
{
    CypherAstPattern *pat;
    CypherAstPatternPath *pp;
    int         i;
    int         nrels = 0;
    int         nvar = 0;

    if (m->shortest_mode == CYP_SHORTEST_NONE || m->pattern == NULL ||
        m->pattern->tag != CYP_AST_PATTERN)
        return NULL;
    pat = (CypherAstPattern *) m->pattern;
    if (pat->paths.count != 1 ||
        pat->paths.items[0]->tag != CYP_AST_PATTERN_PATH)
        return NULL;
    pp = (CypherAstPatternPath *) pat->paths.items[0];
    if (pp->shortest_wrapper != CYP_SHORTEST_NONE)
        return NULL;
    for (i = 1; i < pp->elements.count; i += 2)
    {
        CypherAstRelPattern *rp = (CypherAstRelPattern *) pp->elements.items[i];

        if (rp->base.tag != CYP_AST_REL_PATTERN)
            return NULL;
        nrels++;
        if (rp->var_length)
            nvar++;
    }
    if (nrels == 0 || (nrels == 1 && nvar == 1))
        return NULL;
    return pp;
}

/* PathSelect reads the path's last node and each variable-length
 * relationship's list: an anonymous one gets a synthetic name (hidden
 * from RETURN *, as the planner's other synthetic names are) so the walk
 * binds it.  The first node gets one in plan_pattern_path. */
static void
name_path_select_vars(CypherPlanner *p, CypherAstPatternPath *pp)
{
    CypherAstNodePattern *last =
        (CypherAstNodePattern *) pp->elements.items[pp->elements.count - 1];
    char        name[32];
    int         i;

    if (last->variable == NULL)
    {
        planner_generated_name(p->vars, &p->anon_counter, "",
                               name, sizeof(name));
        last->variable = ast_strdup(last, name);
        planner_add_synthetic_var(p, name, CYP_VAR_NODE);
    }
    for (i = 1; i < pp->elements.count; i += 2)
    {
        CypherAstRelPattern *rp = (CypherAstRelPattern *) pp->elements.items[i];

        if (!rp->var_length || rp->variable != NULL)
            continue;
        planner_generated_name(p->vars, &p->anon_counter, "e_",
                               name, sizeof(name));
        rp->variable = ast_strdup(rp, name);
        planner_add_synthetic_var(p, name, CYP_VAR_EDGE);
    }
}

/* Whether a MATCH selects with shortestPath() or allShortestPaths(). */
static bool
match_selector_is_legacy(CypherAstMatch *m)
{
    CypherAstPattern *pat;
    int         i;

    if (m->pattern == NULL || m->pattern->tag != CYP_AST_PATTERN)
        return false;
    pat = (CypherAstPattern *) m->pattern;
    for (i = 0; i < pat->paths.count; i++)
        if (pat->paths.items[i]->tag == CYP_AST_PATTERN_PATH &&
            ((CypherAstPatternPath *) pat->paths.items[i])->shortest_wrapper !=
            CYP_SHORTEST_NONE)
            return true;
    return false;
}

/* The walk of this MATCH that selects its paths, if one does. */
static CypherPlanVarExpand *
find_selecting_walk_walk(CypherPlanNode *plan, int match_seq, uint64 gen)
{
    CypherPlanVarExpand *found;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    if (plan != NULL && !plan_walk_first(plan, gen))
        return NULL;

    if (plan == NULL)
        return NULL;
    if (plan->tag == CYP_PLAN_VAR_EXPAND &&
        ((CypherPlanVarExpand *) plan)->shortest_mode != CYP_SHORTEST_NONE &&
        ((CypherPlanVarExpand *) plan)->pattern_seq == match_seq)
        return (CypherPlanVarExpand *) plan;
    found = find_selecting_walk_walk(plan->child, match_seq, gen);
    return found != NULL ? found : find_selecting_walk_walk(plan->right_child,
                                                       match_seq, gen);
}

static CypherPlanVarExpand *
find_selecting_walk(CypherPlanNode *plan, int match_seq)
{
    return find_selecting_walk_walk(plan, match_seq, ++plan_walk_gen);
}

/* Whether needle is one of the conjuncts of an AND tree. */
static bool
and_tree_holds(CypherAstNode *tree, CypherAstNode *needle)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (tree == NULL || needle == NULL)
        return false;
    if (tree == needle)
        return true;
    if (tree->tag == CYP_AST_BINARY_OP &&
        ((CypherAstBinaryOp *) tree)->op == CYP_OP_AND)
        return and_tree_holds(((CypherAstBinaryOp *) tree)->left, needle) ||
               and_tree_holds(((CypherAstBinaryOp *) tree)->right, needle);
    return false;
}

/*
 * The conjuncts of a selecting walk's WHERE that apply before its
 * selection and that the walk does not render, as one AND (NULL when
 * none).  Before the selection: under shortestPath() / allShortestPaths()
 * the whole WHERE (Neo4j's legacy search finds the shortest path the WHERE
 * keeps), under a GQL selector only a relationship's inline WHERE
 * (from_pattern) -- the MATCH's own WHERE filters the selected paths, as
 * GQL places a graph pattern's WHERE after its path patterns' selectors.
 * A conjunct reading neither the walk's relationships nor its path holds
 * for every path of a partition or for none, so it may run on either
 * side.  The walk renders all(x IN r WHERE pred) once pred is its
 * per-relationship predicate (try_push_walk_edge_filter) and
 * all(x IN nodes(p) WHERE pred) once pred is its node filter
 * (try_push_path_node_filter): each holds for a path exactly when every
 * step of the walk passed it.
 */
static CypherAstNode *
walk_pre_selection_where(CypherAstNode *expr, CypherPlanVarExpand *vexp)
{
    CypherAstQuantifiedExpr *qe = NULL;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL)
        return NULL;
    if (expr->tag == CYP_AST_BINARY_OP &&
        ((CypherAstBinaryOp *) expr)->op == CYP_OP_AND)
    {
        CypherAstBinaryOp *conj = (CypherAstBinaryOp *) expr;
        CypherAstNode *l = walk_pre_selection_where(conj->left, vexp);
        CypherAstNode *r = walk_pre_selection_where(conj->right, vexp);

        if (l == NULL || r == NULL)
            return l != NULL ? l : r;
        return make_and_node(l, r);
    }
    if (!(vexp->edge_var != NULL &&
          ast_expr_references_var(expr, vexp->edge_var)) &&
        !(vexp->path_var != NULL &&
          ast_expr_references_var(expr, vexp->path_var)))
        return NULL;
    if (expr->tag == CYP_AST_QUANTIFIED_EXPR)
        qe = (CypherAstQuantifiedExpr *) expr;
    if (!vexp->shortest_legacy && (qe == NULL || !qe->from_pattern))
        return NULL;
    if (qe != NULL && qe->quantifier != NULL &&
        pg_strcasecmp(qe->quantifier, "all") == 0 && qe->where_expr != NULL &&
        (and_tree_holds(vexp->edge_where_expr, qe->where_expr) ||
         and_tree_holds(vexp->node_filter_expr, qe->where_expr)))
        return NULL;
    return expr;
}

/*
 * The conjuncts of a selecting walk's WHERE that read neither its
 * relationships nor its path, as one AND (NULL when none): each holds for
 * every path of a row or for none, so it filters the row before the
 * row's search.  shortestPath() reads them with the end written as the
 * start to tell whether the start is one of the row's ends.
 */
static CypherAstNode *
walk_row_where(CypherAstNode *expr, CypherPlanVarExpand *vexp)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL)
        return NULL;
    if (expr->tag == CYP_AST_BINARY_OP &&
        ((CypherAstBinaryOp *) expr)->op == CYP_OP_AND)
    {
        CypherAstBinaryOp *conj = (CypherAstBinaryOp *) expr;
        CypherAstNode *l = walk_row_where(conj->left, vexp);
        CypherAstNode *r = walk_row_where(conj->right, vexp);

        if (l == NULL || r == NULL)
            return l != NULL ? l : r;
        return make_and_node(l, r);
    }
    if ((vexp->edge_var != NULL &&
         ast_expr_references_var(expr, vexp->edge_var)) ||
        (vexp->path_var != NULL &&
         ast_expr_references_var(expr, vexp->path_var)))
        return NULL;
    return expr;
}

/*
 * A selector over a single variable-length relationship selects as its
 * walk goes (VarExpand).  The part of the WHERE that applies before the
 * selection and that the walk cannot render (walk_pre_selection_where) is
 * handed to the walk, which passes each path through it before the
 * selection counts the path; the Filter above still applies the whole
 * WHERE, after.  Under shortestPath() the walk also gets the part that
 * reads neither its relationships nor its path (walk_row_where).
 */
static void
mark_walk_select_filter(CypherPlanner *p, CypherPlanNode *plan,
                        CypherAstNode *residual, int match_seq)
{
    CypherPlanVarExpand *vexp = find_selecting_walk(plan, match_seq);
    CypherAstNode *pre;

    if (vexp == NULL)
        return;
    pre = walk_pre_selection_where(residual, vexp);
    if (pre != NULL)
        vexp->select_filter = make_expr_plan(p, pre);
    if (vexp->shortest_legacy)
    {
        CypherAstNode *row = walk_row_where(residual, vexp);

        if (row != NULL)
            vexp->select_row_filter = make_expr_plan(p, row);
    }
}

/*
 * PathSelect over the pattern's paths, after the pattern's inline WHEREs
 * and before the rest of the MATCH's WHERE (split_selection_where).  The
 * partition is the path's ends and every value the rows carried into this
 * MATCH (was_bound: a node or relationship bound before it; an earlier
 * scalar or path), so each incoming row selects among its own paths.
 */
static CypherPlanNode *
plan_path_select(CypherPlanner *p, CypherAstMatch *m, CypherAstPatternPath *pp,
                 CypherPlanNode *child, const bool *was_bound, int n_was_bound,
                 bool has_input)
{
    CypherPlanPathSelect *ps = MAKE_PLAN(CypherPlanPathSelect,
                                         CYP_PLAN_PATH_SELECT);
    int         i;

    ps->select_mode = (int) m->shortest_mode;
    ps->select_k = (m->shortest_mode == CYP_SHORTEST_ANY) ? 1 : m->shortest_k;
    ps->start_var = pstrdup(((CypherAstNodePattern *) pp->elements.items[0])->variable);
    ps->end_var = pstrdup(((CypherAstNodePattern *)
                           pp->elements.items[pp->elements.count - 1])->variable);
    ps->varlen_vars = palloc0(sizeof(char *) * (pp->elements.count / 2 + 1));
    for (i = 1; i < pp->elements.count; i += 2)
    {
        CypherAstRelPattern *rp = (CypherAstRelPattern *) pp->elements.items[i];

        if (rp->var_length)
            ps->varlen_vars[ps->n_varlen++] = pstrdup(rp->variable);
        else
            ps->fixed_hops++;
    }
    ps->key_vars = palloc0(sizeof(char *) * (p->vars->count + 1));
    for (i = 0; has_input && i < p->vars->count; i++)
    {
        CypherVarEntry *v = &p->vars->entries[i];
        bool        carried;

        if (v->kind == CYP_VAR_NODE || v->kind == CYP_VAR_EDGE)
            carried = was_bound != NULL && v->slot >= 0 && v->slot < n_was_bound &&
                      was_bound[v->slot];
        else
            carried = pp->variable == NULL || strcmp(v->name, pp->variable) != 0;
        if (carried)
            ps->key_vars[ps->n_key++] = pstrdup(v->name);
    }
    ps->base.child = child;
    return (CypherPlanNode *) ps;
}

/* Whether expr reads one of the path's inner variables: a relationship,
 * a node between its ends, or the path itself. */
static bool
reads_path_inside(CypherAstNode *expr, CypherAstPatternPath *pp)
{
    const char *first = ((CypherAstNodePattern *)
                         pp->elements.items[0])->variable;
    const char *last = ((CypherAstNodePattern *)
                        pp->elements.items[pp->elements.count - 1])->variable;
    int         i;

    if (pp->variable != NULL && ast_expr_references_var(expr, pp->variable))
        return true;
    for (i = 1; i < pp->elements.count - 1; i++)
    {
        CypherAstNode *el = pp->elements.items[i];
        const char *v = NULL;

        if (el->tag == CYP_AST_REL_PATTERN)
            v = ((CypherAstRelPattern *) el)->variable;
        else if (el->tag == CYP_AST_NODE_PATTERN)
            v = ((CypherAstNodePattern *) el)->variable;
        if (v == NULL || (first != NULL && strcmp(v, first) == 0) ||
            (last != NULL && strcmp(v, last) == 0))
            continue;
        if (ast_expr_references_var(expr, v))
            return true;
    }
    return false;
}

/*
 * The part of a PathSelect MATCH's WHERE that applies before the
 * selection, as a new AND (the tree is not rewritten); the rest is ANDed
 * onto *where_acc, to filter the paths the selector chose.  Before: a
 * conjunct of the pattern's inline WHEREs (inline_part, the subtree the
 * parser hoisted into the WHERE), and a conjunct that reads none of the
 * path's inner variables -- it holds for every path of a partition (the
 * path's ends and the values carried in) or for none, so it may filter
 * first and be pushed into the scans.  After: every other conjunct, the
 * MATCH's own WHERE on the path, which GQL applies to the paths its
 * selector chose (Neo4j 5.26 answers so).
 */
static CypherAstNode *
split_selection_where(CypherAstNode *expr, CypherAstNode *inline_part,
                      CypherAstPatternPath *pp, CypherAstNode **where_acc)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL)
        return NULL;
    if (expr->tag == CYP_AST_BINARY_OP &&
        ((CypherAstBinaryOp *) expr)->op == CYP_OP_AND)
    {
        CypherAstBinaryOp *conj = (CypherAstBinaryOp *) expr;
        CypherAstNode *l = split_selection_where(conj->left, inline_part,
                                                 pp, where_acc);
        CypherAstNode *r = split_selection_where(conj->right, inline_part,
                                                 pp, where_acc);

        if (l == NULL || r == NULL)
            return l != NULL ? l : r;
        if (l == conj->left && r == conj->right)
            return expr;
        return make_and_node(l, r);
    }
    if (and_tree_holds(inline_part, expr) || !reads_path_inside(expr, pp))
        return expr;
    *where_acc = (*where_acc == NULL) ? expr : make_and_node(*where_acc, expr);
    return NULL;
}

/* ============================================================================
 * Relationship uniqueness across a MATCH clause
 *
 * One MATCH binds each relationship once, whichever path of the clause --
 * a comma-separated one included -- binds it, and a walk's relationships
 * are among them.  A fixed hop checks the relationships its input rows
 * already hold (exec_expand_inner, clause_hops_below); a walk excludes its
 * siblings' (sibling_rel_slots), which this attaches for every
 * relationship of the clause, not only its own path's.  An anonymous walk
 * keeps no list a later hop could read, so one that could share a type
 * with another relationship of the clause is named.
 * ============================================================================ */

static bool
rel_types_overlap(const CypherAstRelPattern *a, const CypherAstRelPattern *b)
{
    int         i, j;

    if (a->types.count == 0 || b->types.count == 0)
        return true;
    for (i = 0; i < a->types.count; i++)
        for (j = 0; j < b->types.count; j++)
            if (strcmp(((CypherAstLiteralString *) a->types.items[i])->value,
                       ((CypherAstLiteralString *) b->types.items[j])->value) == 0)
                return true;
    return false;
}

static void
name_shared_walks(CypherPlanner *p, CypherAstMatch *m)
{
    CypherAstRelPattern **rels;
    int         n = 0, cap = 0, i, j, k;
    CypherAstList *paths;

    if (m->pattern == NULL || m->pattern->tag != CYP_AST_PATTERN ||
        m->shortest_mode != CYP_SHORTEST_NONE)
        return;
    paths = &((CypherAstPattern *) m->pattern)->paths;
    for (i = 0; i < paths->count; i++)
    {
        CypherAstPatternPath *pp = (CypherAstPatternPath *) paths->items[i];

        if (pp->base.tag != CYP_AST_PATTERN_PATH ||
            pp->shortest_wrapper != CYP_SHORTEST_NONE)
            return;
        cap += pp->elements.count;
    }
    if (cap == 0)
        return;
    rels = palloc(cap * sizeof(CypherAstRelPattern *));
    for (i = 0; i < paths->count; i++)
    {
        CypherAstPatternPath *pp = (CypherAstPatternPath *) paths->items[i];

        for (k = 1; k < pp->elements.count; k += 2)
            if (pp->elements.items[k]->tag == CYP_AST_REL_PATTERN)
                rels[n++] = (CypherAstRelPattern *) pp->elements.items[k];
    }
    for (i = 0; i < n; i++)
    {
        bool        shared = false;

        if (!rels[i]->var_length || rels[i]->variable != NULL)
            continue;
        for (j = 0; j < n && !shared; j++)
            shared = (j != i && rel_types_overlap(rels[i], rels[j]));
        if (!shared)
            continue;
        {
            char        name[32];

            planner_generated_name(p->vars, &p->anon_counter, "e_",
                                   name, sizeof(name));
            rels[i]->variable = ast_strdup(rels[i], name);
            (void) planner_var_add(p, name, CYP_VAR_EDGE);
        }
    }
    pfree(rels);
}

static bool
plan_types_overlap(char **a, int na, char **b, int nb)
{
    int         i, j;

    if (na == 0 || nb == 0)
        return true;
    for (i = 0; i < na; i++)
        for (j = 0; j < nb; j++)
            if (strcmp(a[i], b[j]) == 0)
                return true;
    return false;
}

/* Merge slots into a walk's sibling relationships: keep each one it holds,
 * add each it lacks but its own.  Never a replacement: another path or
 * clause attached the ones it holds, and a walk that loses one traverses a
 * relationship its clause bound already. */
static void
walk_merge_siblings(CypherPlanVarExpand *v, const int *slots, int ns)
{
    int        *sl = palloc((v->sibling_rel_slot_count + ns) * sizeof(int));
    int         cnt = 0, k, t;

    for (k = 0; k < v->sibling_rel_slot_count; k++)
        sl[cnt++] = v->sibling_rel_slots[k];
    for (k = 0; k < ns; k++)
    {
        bool        have = (slots[k] == v->edge_slot);

        for (t = 0; t < cnt && !have; t++)
            have = (sl[t] == slots[k]);
        if (!have)
            sl[cnt++] = slots[k];
    }
    if (cnt > 0)
    {
        v->sibling_rel_slots = sl;
        v->sibling_rel_slot_count = cnt;
    }
    else
        pfree(sl);
}

/* Every walk of the clause excludes every other relationship of it, and a
 * walk a hop above it could share a relationship with is marked: that hop
 * reads the walk's list to keep off it, so each trail to an end matters. */
static void
attach_clause_siblings(CypherPlanNode *plan, int pattern_seq)
{
    CypherPlanNode **hops;
    int        *slots;
    int         nh = clause_hops_below(plan, pattern_seq, NULL, 0);
    int         ns = 0, h, k;

    if (nh == 0)
        return;
    hops = palloc(nh * sizeof(CypherPlanNode *));
    slots = palloc(nh * sizeof(int));
    (void) clause_hops_below(plan, pattern_seq, hops, nh);
    for (h = 0; h < nh; h++)
    {
        int         es = (hops[h]->tag == CYP_PLAN_EXPAND)
            ? ((CypherPlanExpand *) hops[h])->edge_slot
            : ((CypherPlanVarExpand *) hops[h])->edge_slot;

        if (es >= 0)
            slots[ns++] = es;
    }
    for (h = 0; h < nh; h++)
        if (hops[h]->tag == CYP_PLAN_VAR_EXPAND)
            walk_merge_siblings((CypherPlanVarExpand *) hops[h], slots, ns);
    for (h = 0; h < nh; h++)
    {
        char      **ht;
        int         hn;
        int         nb = clause_hops_below(hops[h]->child, pattern_seq, NULL, 0);
        CypherPlanNode **below;

        if (nb == 0)
            continue;
        if (hops[h]->tag == CYP_PLAN_EXPAND)
        {
            ht = ((CypherPlanExpand *) hops[h])->edge_types;
            hn = ((CypherPlanExpand *) hops[h])->edge_type_count;
        }
        else
        {
            ht = ((CypherPlanVarExpand *) hops[h])->edge_types;
            hn = ((CypherPlanVarExpand *) hops[h])->edge_type_count;
        }
        below = palloc(nb * sizeof(CypherPlanNode *));
        (void) clause_hops_below(hops[h]->child, pattern_seq, below, nb);
        for (k = 0; k < nb; k++)
        {
            CypherPlanVarExpand *w;

            if (below[k]->tag != CYP_PLAN_VAR_EXPAND)
                continue;
            w = (CypherPlanVarExpand *) below[k];
            if (plan_types_overlap(w->edge_types, w->edge_type_count, ht, hn))
                w->list_read_above = true;
        }
        pfree(below);
    }
    pfree(slots);
    pfree(hops);
}

static CypherPlanNode *
plan_match(CypherPlanner *p, CypherAstMatch *m, CypherPlanNode *input)
{
    CypherPlanNode *result;
    bool defer_optional = false;
    CypherAstNode *outer_ref_where = NULL;
    bool *bound_before = NULL;      /* variables bound on entry */
    int   bound_before_n = 0;
    CypherAstPatternPath *select_path;  /* chosen among by PathSelect */
    bool *select_was_bound = NULL;
    int   select_was_bound_n = 0;
    CypherAstNode *select_post = NULL;  /* the WHERE after PathSelect */
    int   this_seq;

    /* Planned over a copy: the WHERE and the pattern are rewritten below
     * (outer inline properties peeled onto the WHERE, redundant
     * predicates folded), and a subquery's body is planned again from the
     * same tree for each evaluation. */
    m = planner_ast_copy(m, sizeof(CypherAstMatch));

    /* A new clause: the hops planned below share one scope of
     * relationship uniqueness (pattern_seq). */
    p->match_seq++;
    this_seq = p->match_seq;

    if (plexaridb_plan_correlated_anchor && input != NULL &&
        p->var_bound != NULL && p->vars != NULL && p->vars->count > 0)
    {
        int vi;

        bound_before_n = p->vars->count;
        bound_before = palloc(bound_before_n * sizeof(bool));
        memcpy(bound_before, p->var_bound, bound_before_n * sizeof(bool));
        /* var_bound tracks NODE/EDGE bindings (a WITH alias of an
         * expression -- `WITH f.id AS fid` -- is never marked).  For the
         * correlation question a scalar known at this point IS a value the
         * input row carries: the analyzer refuses a reference to a variable
         * defined later, so any scalar a pattern here can name came from an
         * earlier clause. */
        for (vi = 0; vi < p->vars->count; vi++)
        {
            int slot = p->vars->entries[vi].slot;

            if (slot >= 0 && slot < bound_before_n &&
                p->vars->entries[vi].kind == CYP_VAR_SCALAR)
                bound_before[slot] = true;
        }
    }

    /* SHORTEST 0 asks for no path; Neo4j refuses it, and so does this
     * planner, whatever path the selector selects over. */
    if (m->shortest_mode == CYP_SHORTEST_K && m->shortest_k < 1)
    {
        planner_error(p, "SyntaxError: the path count of SHORTEST k needs "
                         "to be greater than 0");
        p->shortest_mode = 0;
        p->shortest_k = 0;
        p->shortest_legacy = false;
        return NULL;
    }

    /* GQL path selector.  Over a single variable-length relationship
     * VarExpand selects as it walks (set on the planner context below);
     * over any other path the pattern is planned without it and
     * PathSelect chooses among the paths after the WHERE. */
    select_path = path_select_target(m);
    if (select_path != NULL)
    {
        name_path_select_vars(p, select_path);
        /* the pattern's inline WHEREs filter before the selection, the
         * MATCH's own WHERE on the path after it (split_selection_where);
         * before the outer inline properties below join the WHERE, as
         * pattern predicates */
        m->where = split_selection_where(m->where, m->pattern_where,
                                         select_path, &select_post);
        if (p->var_bound != NULL)
        {
            select_was_bound_n = p->vars->count;
            select_was_bound = palloc(select_was_bound_n * sizeof(bool));
            memcpy(select_was_bound, p->var_bound,
                   select_was_bound_n * sizeof(bool));
        }
    }
    p->shortest_mode = select_path ? 0 : (int) m->shortest_mode;
    p->shortest_k = select_path ? 0 : m->shortest_k;
    p->shortest_legacy = select_path == NULL && match_selector_is_legacy(m);

    /* Inline-prop patterns referencing outer-bound variables, e.g.
     *   MATCH (a) MATCH (b {age: a.age})
     * compile to a LITERAL_MAP whose value `a.age` is a PROP_ACCESS,
     * not a literal.  The SQL emitter (append_inline_props_sql) only
     * handles pure-literal values: it evaluates the map against an
     * empty row, so `a.age` becomes NULL and `b.properties->>'age'
     * = NULL` matches nothing.
     *
     * Rewrite at plan time: extract non-pure entries from
     * np->properties into synthesized `b.<key> = <expr>` predicates
     * and AND them onto the WHERE clause.  The WHERE machinery
     * already handles property-access expressions correctly via
     * cypher_eval_expr, including resolving outer-bound vars.
     *
     * Skip when inside FOREACH — there the SQL emitter
     * already binds the foreach iteration variable via
     * ctx->foreach_feed_rs and the inline path keeps the
     * JSONB containment fast path. */
    /* First a WHERE equality keyed by the input row's values joins the
     * map of the node it tests (correlate_where_keys), so the entry is
     * among those kept below for the correlated anchor.  A plain MATCH
     * only: an OPTIONAL MATCH's WHERE is part of its optional pattern, a
     * path selector splits the WHERE, and an inline WHERE is a subtree of
     * it. */
    if (p->foreach_depth == 0 && plexaridb_plan_correlated_expressions &&
        bound_before != NULL && !m->optional && select_path == NULL &&
        m->pattern_where == NULL && m->hint_count == 0)
    {
        CypherAstNode *keyed_pattern = NULL;
        CypherAstNode *keyed_where = NULL;

        if (correlate_where_keys(p, m->pattern, m->where, bound_before,
                                 bound_before_n, &keyed_pattern, &keyed_where))
        {
            m->pattern = keyed_pattern;
            m->where = keyed_where;
        }
    }
    if (p->foreach_depth == 0)
        m->pattern = extract_outer_inline_in_pattern(m->pattern,
                                                     &outer_ref_where, p,
                                                     bound_before,
                                                     bound_before_n);
    if (outer_ref_where)
    {
        m->where = m->where
            ? make_and_node(m->where, outer_ref_where)
            : outer_ref_where;
    }

    /* An OR over the path's two endpoints, as two anchored halves (not
     * under PathSelect, which chooses among the whole pattern's paths). */
    if (input == NULL && p->foreach_depth == 0 && select_path == NULL)
    {
        CypherPlanNode *split = plan_match_or_split(p, m);

        if (split != NULL)
        {
            p->shortest_mode = 0;
            p->shortest_k = 0;
            p->shortest_legacy = false;
            return split;
        }
        if (p->had_error)
            return NULL;
    }

    name_shared_walks(p, m);
    p->match_where = m->where;
    result = plan_pattern(p, m->pattern, input);
    p->match_where = NULL;

    p->shortest_mode = 0;  /* reset after pattern planning */
    p->shortest_k = 0;
    p->shortest_legacy = false;

    if (p->had_error)
        return NULL;
    attach_clause_siblings(result, this_seq);

    /* Apply USING INDEX/SCAN hints to matching scan nodes */
    if (m->hint_count > 0)
    {
        int hi;
        for (hi = 0; hi < m->hint_count; hi++)
        {
            CypherMatchHint *h = &m->hints[hi];
            CypherPlanScanNodes *scan = find_scan_for_var(result, h->variable, NULL);

            if (scan == NULL)
                continue;  /* hint is advisory — silently ignore if var not found */

            if (h->type == CYP_HINT_INDEX)
            {
                scan->index_hint_property = pstrdup(h->property);
                scan->index_hint_label = pstrdup(h->label);
            }
            else if (h->type == CYP_HINT_SCAN)
            {
                scan->scan_hint = true;
            }
        }
    }

    /* IN graph_name — wrap the pattern plan in a USE_GRAPH node so
     * the executor temporarily switches graph context during this MATCH. */
    if (m->graph_name)
    {
        CypherPlanUseGraph *pug =
            MAKE_PLAN(CypherPlanUseGraph, CYP_PLAN_USE_GRAPH);
        pug->graph_name = pstrdup(m->graph_name);
        pug->restore_after = true;  /* per-MATCH IN: restore graph context */
        pug->base.child = result;
        result = (CypherPlanNode *) pug;
    }

    /* For OPTIONAL MATCH, the WHERE clause is part of the optional
     * pattern — it filters which rows the optional binds, not which
     * rows survive overall.  Defer wrapping in the Optional node
     * until after the WHERE Filter is added, so the Filter ends up
     * INSIDE Optional.right_child.  Without this, a Filter outside
     * Optional drops the all-NULL fallback rows that Optional emits
     * for input rows with no match — incorrect Cypher semantics:
     *   MATCH (a) OPTIONAL MATCH (b) WHERE b.age = a.age
     * should still return one row per `a` (with b=NULL when no
     * same-age partner exists), not just rows where one exists.
     *
     * Predicates that push into Expand SQL (e.g. on a bound edge
     * variable) are part of the optional pattern either way; this
     * placement matters for the predicates that stay in the residual
     * Filter. */
    defer_optional = m->optional;

    /* Simplify redundant predicates (IN+EQ, IN+IN, EQ+EQ)
     * before pushdown so tighter SQL is generated. */
    if (m->where && plexaridb_opt_predicate_simplification)
        m->where = simplify_redundant_predicates(m->where);

    /* Dead-predicate elimination on an OPTIONAL MATCH: a WHERE known to be
     * false binds nothing, so the pattern is not run and every input row
     * goes on with the optional variables null -- the Optional over an
     * EmptyResult, its null-fill.  The input runs as the Optional's child,
     * so nothing is dropped and no seal is released. */
    if (m->optional && m->where && is_trivially_false(m->where))
    {
        CypherPlanNode *opt = make_plan_node(CYP_PLAN_OPTIONAL,
                                             sizeof(CypherPlanNode));

        opt->child = input;     /* NULL for a standalone OPTIONAL MATCH */
        opt->right_child = make_plan_node(CYP_PLAN_EMPTY, sizeof(CypherPlanNode));
        return opt;
    }

    /* Dead-predicate elimination: WHERE false, WHERE 1=0, etc.
     * Short-circuit to empty result without executing any pattern scans --
     * only for a MATCH (an OPTIONAL MATCH null-fills, above), and only
     * when the clauses before it read only: a write before it runs, and
     * the WHERE then passes no row. */
    if (!m->optional && m->where && is_trivially_false(m->where) &&
        cypher_plan_reads_only(input))
    {
        release_scope_seals(input);
        return make_plan_node(CYP_PLAN_EMPTY, sizeof(CypherPlanNode));
    }

    /* Add WHERE filter (skip trivially-true predicates like WHERE true, 1=1) */
    if (m->where && !is_trivially_true(m->where))
    {
        const CypherPlanNode *saved_floor = plan_push_floor;
        CypherAstNode *scalar_part = NULL;
        CypherAstNode *pattern_part = NULL;
        CypherAstNode *residual_where;

        /* An OPTIONAL MATCH's WHERE stays inside its pattern: no search
         * goes down into the input (plan_push_floor). */
        if (m->optional && input != NULL)
            plan_push_floor = input;

        /* Try to push simple predicates (var.prop = const, var.prop IN [list])
         * into Expand nodes' SQL for early filtering.  The strip passes
         * below then take out of the residual WHERE what the pushed SQL
         * decides; the Filter keeps the rest. */
        if (plexaridb_opt_predicate_pushdown)
            push_where_to_expands(m->where, result);

        /* Strip predicates that were pushed into VarExpand edge_where_expr.
         * These are already applied at each BFS hop in SQL, and would fail
         * at Filter level because the edge variable is a list, not scalar. */
        residual_where = strip_varexpand_edge_preds(m->where, result);

        /* Strip label predicates pushed into ScanNodes/Expand labels.
         * WHERE n:Label → ScanNodes(n:Label) pushdown. */
        residual_where = strip_label_preds(residual_where, result);

        /* Triadic closure pushdown: detect EXISTS subqueries
         * like WHERE (a)-[:KNOWS]->(c) that connect the endpoints of a
         * multi-hop Expand chain, and mark the chain for SQL semi-join.
         * Strip consumed EXISTS predicates from the residual WHERE. */
        if (plexaridb_opt_predicate_pushdown)
            residual_where = strip_triadic_exists(p, residual_where, result);

        /* Anti-join pushdown: detect NOT EXISTS { (var)-[:TYPE]->() }
         * patterns and push as NOT EXISTS subqueries into ScanNodes/Expand SQL.
         * This enables PostgreSQL to use anti-join instead of SubPlan. */
        if (plexaridb_opt_predicate_pushdown)
            residual_where = strip_anti_join_exists(residual_where, result);

        /* Strip scalar predicates that were pushed into
         * ScanNodes/Expand SQL.  These are already evaluated in the
         * generated SQL WHERE clause, so the Filter's per-row
         * cypher_eval_expr_bool() re-evaluation is redundant overhead.
         * Stripping them leaves the filtering to the SQL, where
         * PostgreSQL can use an index. */
        if (plexaridb_opt_predicate_pushdown && plexaridb_opt_index_filter_pushdown)
            residual_where = strip_pushed_scalar_preds(residual_where, result);

        /* Strip `id(n) IN pdb_sql('...')` predicates whose
         * SQL text was already pushed onto the matching ScanNodes.
         * Without stripping, the residual Filter would error trying
         * to evaluate the FUNC_CALL pdb_sql (it isn't a Cypher
         * function — it's a planner-side syntax marker). */
        residual_where = strip_consumed_id_sql_preds(residual_where, result);

        /* A walk that selects its paths passes them through the WHERE
         * first when the WHERE reads the walk (mark_walk_select_filter).
         * It reads the pattern's hop-end label disjunctions with it, as it
         * would read the same test written in the WHERE: shortestPath()
         * tells from them whether its start is one of its ends. */
        {
            CypherAstNode *walk_where = residual_where;
            CypherAstNode *disj = pattern_hop_disjunctions(m->pattern);

            if (disj != NULL)
                walk_where = walk_where ? make_and_node(walk_where, disj) : disj;
            if (walk_where != NULL)
                mark_walk_select_filter(p, result, walk_where, this_seq);
        }

        /* If all predicates were consumed by pushdown, skip the Filter */
        if (!residual_where)
        {
            /* No Filter needed — all predicates pushed to SQL */
        }
        /* Filter-split optimization: when WHERE has both cheap scalar
         * predicates and expensive pattern predicates (EXISTS, COUNT
         * subqueries), create two stacked Filter nodes so the scalar
         * filter runs first and reduces rows before the expensive
         * pattern predicate evaluates. */
        else if (split_where_scalar_pattern(residual_where, &scalar_part, &pattern_part))
        {
            /* Inner filter: cheap scalar predicates (evaluates first) */
            CypherPlanFilter *scalar_filter = MAKE_PLAN(CypherPlanFilter, CYP_PLAN_FILTER);
            scalar_filter->limit_hint = -1;
            scalar_filter->predicate = make_expr_plan(p, scalar_part);
            scalar_filter->base.child = result;

            /* Outer filter: expensive pattern predicates (evaluates on fewer rows) */
            CypherPlanFilter *pattern_filter = MAKE_PLAN(CypherPlanFilter, CYP_PLAN_FILTER);
            pattern_filter->limit_hint = -1;
            pattern_filter->predicate = make_expr_plan(p, pattern_part);
            pattern_filter->base.child = (CypherPlanNode *) scalar_filter;

            result = (CypherPlanNode *) pattern_filter;
        }
        else
        {
            /* No split possible — a single Filter */
            CypherPlanFilter *filter = MAKE_PLAN(CypherPlanFilter, CYP_PLAN_FILTER);
            filter->limit_hint = -1;
            filter->predicate = make_expr_plan(p, residual_where);
            filter->base.child = result;
            result = (CypherPlanNode *) filter;
        }
        plan_push_floor = saved_floor;
    }
    else
    {
        /* No WHERE: a selecting walk still reads the pattern's hop-end
         * label disjunctions, as above. */
        CypherAstNode *disj = pattern_hop_disjunctions(m->pattern);

        if (disj != NULL)
            mark_walk_select_filter(p, result, disj, this_seq);
    }

    /* A scan of this MATCH that references a variable bound
     * before it runs as a per-row lookup (after the WHERE pushdown, so
     * the pushed form is seen too; before the OPTIONAL wrapper, whose
     * child is the input the walk stops at). */
    if (bound_before != NULL)
        mark_correlated_anchors(result, input, p, bound_before, bound_before_n);

    /* The selector's choice, over the paths the pattern's inline WHEREs
     * kept, and then the MATCH's own WHERE on the path (inside the
     * OPTIONAL wrapper: both choose which optional binds occur). */
    if (select_path != NULL)
    {
        result = plan_path_select(p, m, select_path, result, select_was_bound,
                                  select_was_bound_n, input != NULL);
        if (select_post != NULL)
        {
            CypherPlanFilter *after = MAKE_PLAN(CypherPlanFilter,
                                                CYP_PLAN_FILTER);

            after->limit_hint = -1;
            after->predicate = make_expr_plan(p, select_post);
            after->base.child = result;
            result = (CypherPlanNode *) after;
        }
    }

    /* OPTIONAL MATCH wrapper goes LAST so the Filter built above ends
     * up inside Optional.right_child.  Cypher's optional-match
     * semantics: WHERE filters which optional binds occur, not which
     * input rows survive.  Done last so any Expand/ScanNodes pushdown
     * already happened against `result`'s pattern subtree. */
    if (defer_optional)
    {
        CypherPlanNode *opt = make_plan_node(CYP_PLAN_OPTIONAL,
                                             sizeof(CypherPlanNode));
        opt->child = input;       /* may be NULL for standalone OPTIONAL MATCH */
        opt->right_child = result;
        result = opt;
    }

    return result;
}

static CypherPlanNode *
plan_return(CypherPlanner *p, CypherAstReturn *r, CypherPlanNode *input)
{
    CypherPlanNode *current = input;
    bool has_aggregation = false;
    int i;

    /* Check for aggregation in return items */
    if (!r->return_star)
    {
        for (i = 0; i < r->items.count; i++)
        {
            CypherAstReturnItem *ri =
                (CypherAstReturnItem *) r->items.items[i];
            if (expr_is_aggregate(ri->expr))
            {
                has_aggregation = true;
                break;
            }
        }
    }

    /*
     * Plan construction order (bottom to top of plan tree):
     *   Without aggregation: input → Sort → Project → Distinct → Skip → Limit
     *   With aggregation:    input → Aggregate → Sort → Distinct → Skip → Limit
     *
     * Sort BEFORE Project (no-agg) so ORDER BY can access original variables.
     * Sort AFTER Aggregate (agg) so aggregate pushdown can fire (Aggregate
     * child must be Expand, not Sort) and Sort operates on compact output.
     */

    if (has_aggregation)
    {
        CypherPlanAggregate *agg = MAKE_PLAN(CypherPlanAggregate, CYP_PLAN_AGGREGATE);
        int group_cap = r->items.count;
        int agg_cap = r->items.count;
        int *return_item_slot;

        agg->group_keys = palloc0(group_cap * sizeof(CypherProjectItem));
        agg->agg_items = palloc0(agg_cap * sizeof(CypherProjectItem));
        agg->group_count = 0;
        agg->agg_count = 0;
        agg->sort_hints = NULL;
        agg->sort_hint_count = 0;
        agg->limit_hint = 0;   /* 0 = no limit; > 0 = push down LIMIT N */

        /* Track output slot for each RETURN item */
        return_item_slot = palloc(r->items.count * sizeof(int));

        for (i = 0; i < r->items.count; i++)
        {
            CypherAstReturnItem *ri =
                (CypherAstReturnItem *) r->items.items[i];
            CypherExprPlan *ep = make_expr_plan(p, ri->expr);

            if (ep->is_aggregate)
            {
                agg->agg_items[agg->agg_count].expr = ep;
                agg->agg_items[agg->agg_count].alias =
                    cypher_return_item_column(ri, true);
                agg->agg_items[agg->agg_count].is_aggregate = true;
                return_item_slot[i] = -(agg->agg_count + 1); /* negative = agg, fix later */
                agg->agg_count++;
            }
            else
            {
                agg->group_keys[agg->group_count].expr = ep;
                agg->group_keys[agg->group_count].alias =
                    cypher_return_item_column(ri, true);
                agg->group_keys[agg->group_count].is_aggregate = false;
                return_item_slot[i] = agg->group_count;
                agg->group_count++;
            }
        }

        /* Fix agg item slots: they come after all group keys */
        for (i = 0; i < r->items.count; i++)
        {
            if (return_item_slot[i] < 0)
                return_item_slot[i] = agg->group_count + (-(return_item_slot[i] + 1));
        }

        agg->base.child = current;
        current = (CypherPlanNode *) agg;

        /* ORDER BY — sort on compact aggregate output using slot_index */
        if (r->sort_items.count > 0)
        {
            CypherPlanSort *sort = MAKE_PLAN(CypherPlanSort, CYP_PLAN_SORT);
            sort->specs = palloc0(r->sort_items.count * sizeof(CypherSortSpec));
            sort->spec_count = r->sort_items.count;

            for (i = 0; i < r->sort_items.count; i++)
            {
                CypherAstSortItem *si =
                    (CypherAstSortItem *) r->sort_items.items[i];
                CypherAstNode *sort_expr = si->expr;
                int matched_slot = -1;

                /* Match sort key ident against RETURN aliases */
                if (sort_expr && sort_expr->tag == CYP_AST_IDENT &&
                    !r->return_star)
                {
                    CypherAstIdent *ident = (CypherAstIdent *) sort_expr;
                    int j;
                    for (j = 0; j < r->items.count; j++)
                    {
                        CypherAstReturnItem *ri =
                            (CypherAstReturnItem *) r->items.items[j];
                        if (ri->alias &&
                            strcmp(ri->alias, ident->name) == 0)
                        {
                            matched_slot = return_item_slot[j];
                            sort_expr = ri->expr;
                            break;
                        }
                    }
                }

                /* Match property access expressions (e.g., ORDER BY forum.id) */
                if (matched_slot < 0 && sort_expr &&
                    sort_expr->tag == CYP_AST_PROP_ACCESS)
                {
                    CypherAstPropAccess *sort_pa =
                        (CypherAstPropAccess *) sort_expr;
                    int j;
                    for (j = 0; j < r->items.count; j++)
                    {
                        CypherAstReturnItem *ri =
                            (CypherAstReturnItem *) r->items.items[j];
                        if (ri->expr && ri->expr->tag == CYP_AST_PROP_ACCESS)
                        {
                            CypherAstPropAccess *ri_pa =
                                (CypherAstPropAccess *) ri->expr;
                            if (sort_pa->expr && ri_pa->expr &&
                                sort_pa->expr->tag == CYP_AST_IDENT &&
                                ri_pa->expr->tag == CYP_AST_IDENT &&
                                strcmp(((CypherAstIdent *)sort_pa->expr)->name,
                                       ((CypherAstIdent *)ri_pa->expr)->name) == 0 &&
                                strcmp(sort_pa->prop_name, ri_pa->prop_name) == 0)
                            {
                                matched_slot = return_item_slot[j];
                                break;
                            }
                        }
                    }
                }

                /* An ORDER BY item equal to a projected item
                 * (cypher_ast_expr_equal) reads that item's slot.  An
                 * aggregate term is then not evaluated again in scalar
                 * context, where it raises an error; any other term
                 * would be evaluated against the Aggregate's output row,
                 * where the variables it was computed from (`d` in
                 * `ORDER BY id(d)` with `RETURN id(d), count(m)`) no
                 * longer exist and every key would read null.  Equality
                 * is by structure, never by text: the text drops
                 * parentheses and abbreviates comprehensions, so two
                 * different keys can read alike. */
                if (matched_slot < 0 && sort_expr)
                {
                    int j;

                    for (j = 0; j < r->items.count; j++)
                    {
                        CypherAstReturnItem *ri =
                            (CypherAstReturnItem *) r->items.items[j];

                        if (cypher_ast_expr_equal(sort_expr, ri->expr))
                        {
                            matched_slot = return_item_slot[j];
                            break;
                        }
                    }
                }

                /* When no slot matched, the sort expression may
                 * still reference pre-projection variables that
                 * Aggregate has erased.  Substitute matching
                 * sub-expressions with their projection alias
                 * idents so Sort evaluates against the aggregate
                 * output slots (WithOrderBy2 [23]). */
                if (matched_slot < 0 && sort_expr != NULL)
                    sort_expr = substitute_grouping_keys_with_aliases(
                                    sort_expr, r);

                sort->specs[i].expr = make_expr_plan(p, sort_expr);
                sort->specs[i].ascending = si->ascending;
                sort->specs[i].slot_index = matched_slot;

                /* An expression key over a RETURN alias (`ORDER BY
                 * toInteger(personId)` with `RETURN r.p AS personId`,
                 * or a key the substitution above rewrote to the
                 * alias) is evaluated against the aggregate's output
                 * row, where a name resolves only through the variable
                 * table.  A WITH alias is a variable; a RETURN alias
                 * was not, so the identifier read a null, every key
                 * was equal, and the rows kept their input order.
                 * Register each referenced alias as a scalar variable
                 * so the aggregate writes its slot and the key binds. */
                if (matched_slot < 0 && sort_expr != NULL && !r->return_star)
                {
                    int j;

                    for (j = 0; j < r->items.count; j++)
                    {
                        CypherAstReturnItem *ri =
                            (CypherAstReturnItem *) r->items.items[j];

                        if (ri->alias &&
                            cypher_var_table_lookup(p->vars, ri->alias) < 0 &&
                            ast_expr_references_var(sort_expr, ri->alias))
                            planner_var_add(p, ri->alias,
                                                 CYP_VAR_SCALAR);
                    }
                }
            }

            sort->base.child = current;
            current = (CypherPlanNode *) sort;

            /* Propagate sort hints into Aggregate for SQL ORDER BY pushdown.
             * When the aggregate pushdown generates SQL with GROUP BY, it can
             * also append ORDER BY, letting PostgreSQL use index-ordered scans
             * and top-N heapsort for dramatically better performance. */
            agg->sort_hints = sort->specs;
            agg->sort_hint_count = sort->spec_count;
        }

        pfree(return_item_slot);
    }
    else
    {
        /* Non-aggregation: Sort BEFORE Project so ORDER BY can access
         * original variables (e.g., n.age) before projection. */
        r = plan_sort_draws_once(p, r, &current);
        if (r->sort_items.count > 0)
        {
            CypherPlanSort *sort = MAKE_PLAN(CypherPlanSort, CYP_PLAN_SORT);
            sort->specs = palloc0(r->sort_items.count * sizeof(CypherSortSpec));
            sort->spec_count = r->sort_items.count;

            for (i = 0; i < r->sort_items.count; i++)
            {
                CypherAstSortItem *si =
                    (CypherAstSortItem *) r->sort_items.items[i];
                CypherAstNode *sort_expr = si->expr;

                /* Resolve alias references in ORDER BY: rewrite any
                 * IDENT that matches a RETURN alias to the alias's
                 * defining expression so the Sort (running before
                 * Project) evaluates against the input row.
                 * (ReturnOrderBy5 [1] for compound expressions like
                 * `ORDER BY n + 2` where n is an alias) */
                sort_expr = substitute_aliases_in_expr(p, sort_expr, r);

                sort->specs[i].expr = make_expr_plan(p, sort_expr);
                sort->specs[i].ascending = si->ascending;
                sort->specs[i].slot_index = -1;
            }

            sort->base.child = current;
            current = (CypherPlanNode *) sort;
        }

        /* Projection */
        CypherPlanProject *proj = MAKE_PLAN(CypherPlanProject, CYP_PLAN_PROJECT);

        proj->return_star = r->return_star;
        proj->is_final_return = false;  /* will be set to true for RETURN below */

        if (r->return_star)
        {
            proj->items = NULL;
            proj->item_count = 0;

            /* The analyzer's names out of scope at a RETURN *, as
             * slots: a cached plan serves statements whose variables
             * are named differently, and the slots stay put. */
            if (r->star_hidden_count > 0)
            {
                proj->star_hidden_slots =
                    palloc(r->star_hidden_count * sizeof(int));
                for (i = 0; i < r->star_hidden_count; i++)
                {
                    int slot = cypher_var_table_lookup(p->vars,
                                                       r->star_hidden[i]);

                    if (slot >= 0)
                        proj->star_hidden_slots[proj->star_hidden_count++] =
                            slot;
                }
            }
        }
        else
        {
            proj->items = palloc0(r->items.count * sizeof(CypherProjectItem));
            proj->item_count = r->items.count;

            for (i = 0; i < r->items.count; i++)
            {
                CypherAstReturnItem *ri =
                    (CypherAstReturnItem *) r->items.items[i];
                proj->items[i].expr = make_expr_plan(p, ri->expr);
                proj->items[i].alias = cypher_return_item_column(ri, false);

                proj->items[i].is_aggregate = false;
            }
        }

        proj->base.child = current;
        current = (CypherPlanNode *) proj;
    }

    /* DISTINCT */
    if (r->distinct)
    {
        CypherPlanNode *dist = make_plan_node(CYP_PLAN_DISTINCT,
                                              sizeof(CypherPlanNode));
        dist->child = current;
        current = dist;
    }

    /* SKIP */
    if (r->skip_expr)
    {
        CypherPlanSkip *skip = MAKE_PLAN(CypherPlanSkip, CYP_PLAN_SKIP);
        skip->count_expr = make_expr_plan(p, r->skip_expr);
        skip->base.child = current;
        current = (CypherPlanNode *) skip;
    }

    /* LIMIT */
    if (r->limit_expr)
    {
        CypherPlanLimit *lim = MAKE_PLAN(CypherPlanLimit, CYP_PLAN_LIMIT);
        lim->count_expr = make_expr_plan(p, r->limit_expr);
        lim->base.child = current;
        current = (CypherPlanNode *) lim;

        /* Propagate literal LIMIT into Aggregate for SQL pushdown.
         * Walk: Limit → [Skip] → [Distinct] → Sort → Aggregate.
         * Only propagate when LIMIT is a literal integer and no SKIP. */
        if (has_aggregation && r->limit_expr->tag == CYP_AST_LITERAL_INT &&
            r->skip_expr == NULL)
        {
            CypherAstLiteralInt *lint = (CypherAstLiteralInt *) r->limit_expr;
            CypherPlanNode *walk = lim->base.child;

            /* Skip past Skip and Distinct nodes to find Sort */
            while (walk != NULL &&
                   (walk->tag == CYP_PLAN_SKIP ||
                    walk->tag == CYP_PLAN_DISTINCT))
                walk = walk->child;

            /* Walk should now be Sort → Aggregate */
            if (walk != NULL && walk->tag == CYP_PLAN_SORT &&
                walk->child != NULL &&
                walk->child->tag == CYP_PLAN_AGGREGATE)
            {
                CypherPlanAggregate *agg2 =
                    (CypherPlanAggregate *) walk->child;
                /* A limit past the hint's int range is no hint: cast, it
                 * would wrap to a small one and cut the groups short. */
                if (lint->value > 0 && lint->value <= PG_INT32_MAX)
                    agg2->limit_hint = (int) lint->value;
            }
        }
    }

    return current;
}

/* ----------------------------------------------------------------
 * WITH ... WHERE
 *
 * The WHERE filters the WITH's output rows: after DISTINCT, after an
 * aggregate, after ORDER BY / SKIP / LIMIT.  It reads each alias as the
 * WITH projected it -- never a second evaluation, so an alias from
 * rand() is the value the row carries -- and a plain WITH's WHERE may
 * also read a variable declared before the WITH that the WITH does not
 * project.  (With DISTINCT or an aggregate the analyzer refuses that.)
 *
 * A conjunct is pushed below the WITH through a copy with each alias
 * rewritten to its defining expression; it leaves the residual only when
 * the pushdown consumes it whole.  The residual runs in a Filter over
 * the WITH's stack, unless it may read a variable the WITH drops: then
 * the WITH's Project carries each such variable under its own name
 * (the Project overwrites the low slots with its items, so a dropped
 * variable is not readable above it otherwise), the Filter runs over the
 * Project and its SKIP / LIMIT, and a scope-reset Project with no items
 * above the Filter clears what was carried.
 * ---------------------------------------------------------------- */

/* The item a name refers to after the WITH: its alias, or the variable
 * it projects unaliased.  NULL when the WITH does not project the name. */
static CypherAstReturnItem *
with_item_named(CypherAstReturn *w, const char *name)
{
    int i;

    for (i = 0; i < w->items.count; i++)
    {
        CypherAstReturnItem *ri = (CypherAstReturnItem *) w->items.items[i];
        const char *nm = ri->alias;

        if (nm == NULL && ri->expr && ri->expr->tag == CYP_AST_IDENT)
            nm = ((CypherAstIdent *) ri->expr)->name;
        if (nm != NULL && strcmp(nm, name) == 0)
            return ri;
    }
    return NULL;
}

/* An item that hands a variable on under its own name (WITH a, WITH a
 * AS a): the name means the same thing on both sides of the WITH. */
static bool
with_item_is_identity(CypherAstReturnItem *ri)
{
    const char *nm = ri->alias;

    if (ri->expr == NULL || ri->expr->tag != CYP_AST_IDENT)
        return false;
    return nm == NULL || strcmp(nm, ((CypherAstIdent *) ri->expr)->name) == 0;
}

/* Could evaluating the expression twice give two values?  Answers yes
 * for anything but literals, parameters, variables, property reads,
 * operators and calls of other functions over those. */
static bool
expr_may_vary(CypherAstNode *expr)
{
    int i;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    if (expr == NULL)
        return false;
    switch (expr->tag)
    {
        case CYP_AST_LITERAL_INT:
        case CYP_AST_LITERAL_FLOAT:
        case CYP_AST_LITERAL_STRING:
        case CYP_AST_LITERAL_BOOL:
        case CYP_AST_LITERAL_NULL:
        case CYP_AST_PARAM:
        case CYP_AST_IDENT:
            return false;
        case CYP_AST_PROP_ACCESS:
            return expr_may_vary(((CypherAstPropAccess *) expr)->expr);
        case CYP_AST_BINARY_OP:
            return expr_may_vary(((CypherAstBinaryOp *) expr)->left) ||
                   expr_may_vary(((CypherAstBinaryOp *) expr)->right);
        case CYP_AST_UNARY_OP:
            return expr_may_vary(((CypherAstUnaryOp *) expr)->operand);
        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) expr;

            if (fc->func_name == NULL ||
                pg_strcasecmp(fc->func_name, "rand") == 0 ||
                pg_strcasecmp(fc->func_name, "randomUUID") == 0)
                return true;
            for (i = 0; i < fc->args.count; i++)
                if (expr_may_vary(fc->args.items[i]))
                    return true;
            return false;
        }
        default:
            return true;
    }
}

/* A copy of a WHERE conjunct with each WITH alias rewritten to the
 * expression that defines it, for pushdown below the WITH.  Nodes on
 * the path to a rewritten alias are copied; the conjunct itself is left
 * as written, for the residual Filter.  Clears *ok when the conjunct
 * cannot be rewritten whole: it reads an aggregate, an alias whose
 * expression may vary between evaluations, or an alias inside an
 * expression the rewrite does not enter. */
static CypherAstNode *
with_alias_rewrite(CypherAstNode *expr, CypherAstReturn *w, bool *ok)
{
    int i;

    /* A WHERE of chained operators is as deep as it is long. */
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    if (expr == NULL || !*ok)
        return expr;

    switch (expr->tag)
    {
        case CYP_AST_IDENT:
        {
            CypherAstReturnItem *ri =
                with_item_named(w, ((CypherAstIdent *) expr)->name);

            if (ri == NULL || with_item_is_identity(ri))
                return expr;
            if (expr_is_aggregate(ri->expr) || expr_may_vary(ri->expr))
            {
                *ok = false;
                return expr;
            }
            return ri->expr;
        }
        case CYP_AST_PROP_ACCESS:
        {
            CypherAstPropAccess *pa = palloc(sizeof(CypherAstPropAccess));

            memcpy(pa, expr, sizeof(CypherAstPropAccess));
            pa->expr = with_alias_rewrite(pa->expr, w, ok);
            return (CypherAstNode *) pa;
        }
        case CYP_AST_BINARY_OP:
        {
            CypherAstBinaryOp *bop = palloc(sizeof(CypherAstBinaryOp));

            memcpy(bop, expr, sizeof(CypherAstBinaryOp));
            bop->left = with_alias_rewrite(bop->left, w, ok);
            bop->right = with_alias_rewrite(bop->right, w, ok);
            return (CypherAstNode *) bop;
        }
        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *uop = palloc(sizeof(CypherAstUnaryOp));

            memcpy(uop, expr, sizeof(CypherAstUnaryOp));
            uop->operand = with_alias_rewrite(uop->operand, w, ok);
            return (CypherAstNode *) uop;
        }
        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = palloc(sizeof(CypherAstFuncCall));

            memcpy(fc, expr, sizeof(CypherAstFuncCall));
            if (fc->args.count > 0)
            {
                fc->args.items = palloc(fc->args.count *
                                        sizeof(CypherAstNode *));
                fc->args.capacity = fc->args.count;
                for (i = 0; i < fc->args.count; i++)
                    fc->args.items[i] = with_alias_rewrite(
                        ((CypherAstFuncCall *) expr)->args.items[i], w, ok);
            }
            return (CypherAstNode *) fc;
        }
        case CYP_AST_LITERAL_INT:
        case CYP_AST_LITERAL_FLOAT:
        case CYP_AST_LITERAL_STRING:
        case CYP_AST_LITERAL_BOOL:
        case CYP_AST_LITERAL_NULL:
        case CYP_AST_PARAM:
            return expr;
        default:
            /* Not entered: usable only if it reads no rewritten alias. */
            for (i = 0; i < w->items.count; i++)
            {
                CypherAstReturnItem *ri =
                    (CypherAstReturnItem *) w->items.items[i];

                if (ri->alias != NULL && !with_item_is_identity(ri) &&
                    ast_expr_references_var(expr, ri->alias))
                {
                    *ok = false;
                    break;
                }
            }
            return expr;
    }
}

static void
with_where_conjuncts(CypherAstNode *expr, List **out)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    if (expr != NULL && expr->tag == CYP_AST_BINARY_OP &&
        ((CypherAstBinaryOp *) expr)->op == CYP_OP_AND)
    {
        with_where_conjuncts(((CypherAstBinaryOp *) expr)->left, out);
        with_where_conjuncts(((CypherAstBinaryOp *) expr)->right, out);
        return;
    }
    *out = lappend(*out, expr);
}

/* The names of a Project's clear_slots, one for one (plan_ends_scope
 * reads them; the variable table's entries are indexed by slot). */
static char **
clear_slot_names(CypherPlanner *p, const int *slots, int n)
{
    char      **names = palloc(Max(n, 1) * sizeof(char *));
    int         i;

    for (i = 0; i < n; i++)
        names[i] = (slots[i] >= 0 && slots[i] < p->vars->count)
            ? pstrdup(p->vars->entries[slots[i]].name) : NULL;
    return names;
}

/* The WITH's input, where a rewritten copy of its WHERE is read: the
 * copy names what the input binds, so the search for its target starts
 * below the WITH's own Project or Aggregate, which end those names'
 * scope above them.  Sort and Distinct between pass the rows on (the
 * copy reads projected values only); a SKIP or LIMIT sits above the
 * Project and bounds the rows, so nothing is pushed past one (NULL). */
static CypherPlanNode *
with_input_below(CypherPlanNode *stack)
{
    CypherPlanNode *walk;

    for (walk = stack; walk != NULL; walk = walk->child)
    {
        if (plan_bounds_rows(walk))
            return NULL;
        if (walk->tag == CYP_PLAN_PROJECT || walk->tag == CYP_PLAN_AGGREGATE)
            return walk->child;
        if (walk->tag != CYP_PLAN_SORT && walk->tag != CYP_PLAN_DISTINCT)
            return NULL;
    }
    return NULL;
}

/* Push what the WHERE can push below the WITH; return the residual, the
 * conjuncts as written that the pushdown did not consume whole.  Under
 * DISTINCT or an aggregate the WHERE reads the projected rows, so an
 * expression the WITH projects is read through its alias (the analyzer
 * checked the same rewrite; neither stores it into the statement). */
static CypherAstNode *
with_where_push(CypherAstReturn *w, CypherPlanNode *stack)
{
    List       *conjuncts = NIL;
    ListCell   *lc;
    CypherAstNode *residual = NULL;
    CypherAstNode *where = w->where;
    CypherPlanNode *below = with_input_below(stack);
    bool        narrows = false;
    int         i;

    for (i = 0; i < w->items.count; i++)
        if (expr_is_aggregate(((CypherAstReturnItem *) w->items.items[i])->expr))
            narrows = true;
    if (!w->return_star && (w->distinct || narrows))
        where = cypher_where_projected_to_aliases(w->where, w);

    with_where_conjuncts(where, &conjuncts);
    foreach(lc, conjuncts)
    {
        CypherAstNode *c = (CypherAstNode *) lfirst(lc);
        bool        consumed = false;

        if (plexaridb_opt_predicate_pushdown && below != NULL)
        {
            bool        ok = true;
            CypherAstNode *copy = with_alias_rewrite(c, w, &ok);

            /* An alias defined by a conjunction rewrites to an AND the
             * strip below would edit in place: the item's own tree. */
            if (ok && !(copy->tag == CYP_AST_BINARY_OP &&
                        ((CypherAstBinaryOp *) copy)->op == CYP_OP_AND))
            {
                CypherAstNode *rest = copy;

                push_where_to_expands(copy, below);
                if (plexaridb_opt_index_filter_pushdown)
                    rest = strip_pushed_scalar_preds(rest, below);
                if (rest != NULL)
                    rest = strip_consumed_id_sql_preds(rest, below);
                consumed = (rest == NULL);
            }
        }
        if (!consumed)
            residual = residual ? make_and_node(residual, c) : c;
    }
    return residual;
}

/* Filter(s) for a residual WHERE over child, split into a scalar and a
 * pattern Filter where it divides (as plan_match does). */
static CypherPlanNode *
with_where_filter(CypherPlanner *p, CypherAstNode *residual,
                  CypherPlanNode *child)
{
    CypherAstNode *scalar_part = NULL;
    CypherAstNode *pattern_part = NULL;
    CypherPlanFilter *filter;

    if (split_where_scalar_pattern(residual, &scalar_part, &pattern_part))
    {
        CypherPlanFilter *scalar_filter =
            MAKE_PLAN(CypherPlanFilter, CYP_PLAN_FILTER);

        scalar_filter->limit_hint = -1;
        scalar_filter->predicate = make_expr_plan(p, scalar_part);
        scalar_filter->base.child = child;
        child = (CypherPlanNode *) scalar_filter;
        residual = pattern_part;
    }
    filter = MAKE_PLAN(CypherPlanFilter, CYP_PLAN_FILTER);
    filter->limit_hint = -1;
    filter->predicate = make_expr_plan(p, residual);
    filter->base.child = child;
    return (CypherPlanNode *) filter;
}

/* Attach a WITH's WHERE to the WITH's plan stack (see above). */
static CypherPlanNode *
plan_with_where(CypherPlanner *p, CypherAstReturn *w, CypherPlanNode *stack)
{
    CypherAstNode *residual;
    CypherPlanNode *walk;
    CypherPlanProject *proj;
    CypherPlanProject *reset;
    int        *carried;
    int         carried_n = 0;
    int         s;
    int         k;

    if (w->where == NULL || is_trivially_true(w->where))
        return stack;

    residual = with_where_push(w, stack);
    if (residual == NULL)
        return stack;

    /* The Project of a WITH without DISTINCT or an aggregate, below its
     * SKIP / LIMIT.  Anything else reads only what it projects. */
    walk = stack;
    while (walk != NULL &&
           (walk->tag == CYP_PLAN_LIMIT || walk->tag == CYP_PLAN_SKIP))
        walk = walk->child;
    if (w->return_star || w->distinct || walk == NULL ||
        walk->tag != CYP_PLAN_PROJECT)
        return with_where_filter(p, residual, stack);
    proj = (CypherPlanProject *) walk;

    /* The variables the WITH drops that the residual may read. */
    carried = palloc(Max(p->vars->count, 1) * sizeof(int));
    for (s = 0; s < p->vars->count; s++)
    {
        const char *nm = p->vars->entries[s].name;

        if (nm == NULL || strncmp(nm, "_anon_", 6) == 0 ||
            with_item_named(w, nm) != NULL ||
            !ast_expr_references_var(residual, nm))
            continue;
        carried[carried_n++] = s;
    }
    if (carried_n == 0)
    {
        pfree(carried);
        return with_where_filter(p, residual, stack);
    }

    proj->items = repalloc(proj->items, (proj->item_count + carried_n) *
                                        sizeof(CypherProjectItem));
    for (k = 0; k < carried_n; k++)
    {
        CypherProjectItem *it = &proj->items[proj->item_count + k];
        CypherAstIdent *id = MAKE_AST(CypherAstIdent, CYP_AST_IDENT, 0, 0);

        id->name = pstrdup(p->vars->entries[carried[k]].name);
        memset(it, 0, sizeof(CypherProjectItem));
        it->expr = make_expr_plan(p, (CypherAstNode *) id);
        it->alias = pstrdup(id->name);
        it->is_aggregate = false;
    }
    proj->item_count += carried_n;

    reset = MAKE_PLAN(CypherPlanProject, CYP_PLAN_PROJECT);
    reset->items = NULL;
    reset->item_count = 0;
    reset->return_star = false;
    reset->is_final_return = false;
    reset->clear_slots = carried;
    reset->clear_slot_count = carried_n;
    reset->clear_names = clear_slot_names(p, carried, carried_n);
    reset->base.child = with_where_filter(p, residual, stack);
    return (CypherPlanNode *) reset;
}

/* WITH scope reset: a variable bound before the WITH that the WITH does
 * not project (directly or via alias) is out of scope after it.  Clear
 * its var_bound entry so a subsequent MATCH treats the name as fresh.
 * Without this, cross-rename patterns like `WITH a AS b, b AS tmp ...
 * MATCH (b)-->...` see a stale b binding from the original MATCH
 * (With7 [1]).
 *
 * The slots go on the WITH's topmost Project, which NULLs them on each
 * row -- otherwise the downstream `dst_bound` detection sees the stale
 * data and treats the var as still-bound.  stack NULL: reset var_bound
 * only. */
static void
with_scope_reset(CypherPlanner *p, CypherAstReturn *w, CypherPlanNode *stack)
{
    int         s;
    int        *clear_list = NULL;
    int         clear_n = 0;
    CypherPlanNode *walk;

    if (p->var_bound == NULL || w->return_star)
        return;

    clear_list = palloc(Max(p->vars->count, 1) * sizeof(int));
    for (s = 0; s < p->vars->count; s++)
    {
        if (!p->var_bound[s] ||
            with_item_named(w, p->vars->entries[s].name) != NULL ||
            (p->import_base_layer && s < p->import_count))
            continue;
        p->var_bound[s] = false;
        clear_list[clear_n++] = s;
    }

    /* Walk down to the Project (through what plan_return and the
     * WHERE put above it). */
    walk = stack;
    while (walk != NULL && walk->tag != CYP_PLAN_PROJECT &&
           (walk->tag == CYP_PLAN_SORT || walk->tag == CYP_PLAN_LIMIT ||
            walk->tag == CYP_PLAN_SKIP || walk->tag == CYP_PLAN_DISTINCT ||
            walk->tag == CYP_PLAN_FILTER))
        walk = walk->child;

    if (clear_n > 0 && walk != NULL && walk->tag == CYP_PLAN_PROJECT)
    {
        CypherPlanProject *proj = (CypherPlanProject *) walk;
        int         i;
        int         j;

        /* Keep what is already cleared there (the WHERE's carried
         * variables), adding the rest. */
        for (i = 0; i < proj->clear_slot_count; i++)
        {
            for (j = 0; j < clear_n; j++)
                if (clear_list[j] == proj->clear_slots[i])
                    break;
            if (j == clear_n)
            {
                clear_list = repalloc(clear_list,
                                      (clear_n + 1) * sizeof(int));
                clear_list[clear_n++] = proj->clear_slots[i];
            }
        }
        proj->clear_slots = clear_list;
        proj->clear_slot_count = clear_n;
        proj->clear_names = clear_slot_names(p, clear_list, clear_n);
    }
    else
        pfree(clear_list);
}

/* The plan nodes a walk has visited.  An OPTIONAL MATCH's input is also
 * the input under its right branch, so a plan is a DAG: without this a
 * walk revisits each shared subtree once per OPTIONAL above it. */
static HTAB *
plan_visit_set(void)
{
    HASHCTL     ctl;

    memset(&ctl, 0, sizeof(ctl));
    ctl.keysize = sizeof(CypherPlanNode *);
    ctl.entrysize = sizeof(CypherPlanNode *);
    ctl.hcxt = CurrentMemoryContext;
    return hash_create("plan_visit", 64, &ctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
}

static bool
plan_visit_first(HTAB *seen, CypherPlanNode *n)
{
    bool        found;

    hash_search(seen, &n, HASH_ENTER, &found);
    return !found;
}

/* A subtree planning discards (a WHERE that is always false answers no
 * rows without running its input): no row leaves its seals, so they are
 * released rather than looked for in the plan (check_scope_seals). */
static void
release_scope_seals(CypherPlanNode *subtree)
{
    List       *todo = list_make1(subtree);
    HTAB       *seen = plan_visit_set();

    while (todo != NIL)
    {
        CypherPlanNode *n = (CypherPlanNode *) linitial(todo);

        todo = list_delete_first(todo);
        if (n == NULL || !plan_visit_first(seen, n))
            continue;
        if (n->scope_sealed)
            n->scope_seal_released = true;
        if (n->child)
            todo = lappend(todo, n->child);
        if (n->right_child)
            todo = lappend(todo, n->right_child);
    }
    hash_destroy(seen);
}

/* The name a WITH item binds, by the analyzer's rule: its alias, else the
 * variable it projects, else the property it reads (an unaliased `a.id`
 * binds `id`).  NULL when it names nothing. */
static const char *
with_item_scope_name(CypherAstReturnItem *ri)
{
    if (ri->alias != NULL)
        return ri->alias;
    if (ri->expr != NULL && ri->expr->tag == CYP_AST_IDENT)
        return ((CypherAstIdent *) ri->expr)->name;
    if (ri->expr != NULL && ri->expr->tag == CYP_AST_PROP_ACCESS)
        return ((CypherAstPropAccess *) ri->expr)->prop_name;
    return NULL;
}

/*
 * Seal the scope a WITH ends on the WITH's topmost node (above its
 * DISTINCT, ORDER BY / SKIP / LIMIT, WHERE and reset Project): after that
 * node runs, the executor nulls every variable slot that is not a name
 * the WITH hands on.  A WITH's Project writes its items into the low
 * slots for the DISTINCT and the rows above it inside the WITH, an
 * aggregate's fast paths do the same, and a variable the WITH drops keeps
 * the value the clauses below gave it; a later clause that binds a dropped
 * name again would read one of those (an OPTIONAL MATCH that finds
 * nothing kept it, a Cartesian merge or a variable-length pattern took it
 * for a binding).  The names kept are the WITH's own items, named as the
 * analyzer names them -- not the Project's, which a WHERE that reads a
 * dropped variable extends with carried items.
 *
 * scope_drop lists the names the seal nulls.  The dead-variable pass may
 * bypass an identity WITH's Project only when none of them is both given
 * a value below it (mentioned there, or imported from an outer query) and
 * mentioned above it (scope_seal_needed_above).  Every seal is registered
 * for check_scope_seals.
 */
static void
with_scope_seal(CypherPlanner *p, CypherAstReturn *w, CypherPlanNode *top,
                CypherPlanNode *input)
{
    int         i;
    int         s;
    CypherPlanNode *n;
    int        *keep;
    int         n_keep = 0;
    char      **drop;
    int        *drop_slots;
    int         n_drop = 0;

    if (top == NULL || w->return_star || p->vars->count == 0)
        return;

    keep = palloc(Max(w->items.count, 1) * sizeof(int));
    for (i = 0; i < w->items.count; i++)
    {
        const char *nm = with_item_scope_name(
            (CypherAstReturnItem *) w->items.items[i]);
        int         slot = nm ? cypher_var_table_lookup(p->vars, nm) : -1;
        int         k;

        if (slot < 0)
            continue;
        for (k = 0; k < n_keep && keep[k] != slot; k++)
            ;
        if (k == n_keep)
            keep[n_keep++] = slot;
    }

    /* A subquery expression's outer scope stays in scope through every
     * WITH of its body. */
    if (p->import_base_layer)
    {
        keep = repalloc(keep, (n_keep + p->import_count + 1) * sizeof(int));
        for (s = 0; s < p->import_count && s < p->vars->count; s++)
        {
            int         k;

            for (k = 0; k < n_keep && keep[k] != s; k++)
                ;
            if (k == n_keep)
                keep[n_keep++] = s;
        }
    }

    drop = palloc(p->vars->count * sizeof(char *));
    drop_slots = palloc(p->vars->count * sizeof(int));
    for (s = 0; s < p->vars->count; s++)
    {
        const char *nm = p->vars->entries[s].name;
        int         k;

        for (k = 0; k < n_keep && keep[k] != s; k++)
            ;
        if (k < n_keep || nm == NULL)
            continue;
        drop_slots[n_drop] = s;
        drop[n_drop++] = pstrdup(nm);
    }

    if (top->scope_sealed)
    {
        /* A node that already seals a scope (not expected: each WITH
         * plans its own top): keep only what both keep. */
        int         m = 0;

        for (i = 0; i < top->scope_keep_count; i++)
        {
            int         k;

            for (k = 0; k < n_keep && keep[k] != top->scope_keep[i]; k++)
                ;
            if (k < n_keep)
                top->scope_keep[m++] = top->scope_keep[i];
        }
        top->scope_keep_count = m;
        top->scope_var_count = Max(top->scope_var_count, p->vars->count);
        if (n_drop > 0)
        {
            top->scope_drop = repalloc(top->scope_drop,
                                       (top->scope_drop_count + n_drop) *
                                       sizeof(char *));
            top->scope_drop_slots = repalloc(top->scope_drop_slots,
                                             (top->scope_drop_count + n_drop) *
                                             sizeof(int));
            memcpy(top->scope_drop + top->scope_drop_count, drop,
                   n_drop * sizeof(char *));
            memcpy(top->scope_drop_slots + top->scope_drop_count, drop_slots,
                   n_drop * sizeof(int));
            top->scope_drop_count += n_drop;
        }
        return;
    }

    top->scope_sealed = true;
    top->scope_keep = keep;
    top->scope_keep_count = n_keep;
    top->scope_var_count = p->vars->count;
    top->scope_drop = drop;
    top->scope_drop_slots = drop_slots;
    top->scope_drop_count = n_drop;
    top->scope_import_count = p->import_count;
    top->scope_import_base = p->import_base_layer;
    top->scope_seal_released = false;

    /* The WITH's own stack, from the top down to its Project or Aggregate
     * (past an item-less reset Project): the identity pass judges the
     * WITH's Project by this seal, and the rows the seal nulls in place
     * are the ones that Project or Aggregate built. */
    for (n = top; n != NULL && n != input && n->scope_seal_top == NULL;
         n = n->child)
    {
        n->scope_seal_top = top;
        if (n->tag == CYP_PLAN_AGGREGATE ||
            (n->tag == CYP_PLAN_PROJECT &&
             ((CypherPlanProject *) n)->item_count > 0))
            break;
    }

    p->seals = p->seals == NULL
        ? palloc(sizeof(CypherPlanNode *))
        : repalloc(p->seals, (p->seal_count + 1) * sizeof(CypherPlanNode *));
    p->seals[p->seal_count++] = top;
}

static CypherPlanNode *
plan_with(CypherPlanner *p, CypherAstReturn *w, CypherPlanNode *input)
{
    CypherPlanNode *result;
    int i;

    /* WITH uses the same planning as RETURN (projection + sort + limit) */
    result = plan_return(p, w, input);

    if (p->had_error)
        return NULL;

    /*
     * WITH introduces new variable aliases. Add them to the var table
     * (keeping original variables so the inner Project can still evaluate
     * expressions like n.name during execution).
     *
     * Also propagate var_bound status: if `WITH a AS src` and `a` is a
     * bound node/edge, mark `src` as bound so subsequent MATCH (src)
     * reuses the bound value instead of creating a new scan
     * (CREATE ... WITH a AS src MATCH (src) ... names the created node).
     */
    if (!w->return_star)
    {
        for (i = 0; i < w->items.count; i++)
        {
            CypherAstReturnItem *ri =
                (CypherAstReturnItem *) w->items.items[i];
            const char *alias = ri->alias;
            int alias_slot;

            if (alias == NULL)
            {
                /* No alias — try to derive name from expression */
                if (ri->expr && ri->expr->tag == CYP_AST_IDENT)
                    alias = ((CypherAstIdent *) ri->expr)->name;
                else
                    continue;
            }

            /* Only add if not already in the var table */
            if (cypher_var_table_lookup(p->vars, alias) < 0)
            {
                CypherVarKind kind = CYP_VAR_SCALAR;

                /* Preserve kind if alias references an existing variable */
                if (ri->expr && ri->expr->tag == CYP_AST_IDENT)
                {
                    CypherAstIdent *id = (CypherAstIdent *) ri->expr;
                    int orig_slot = cypher_var_table_lookup(p->vars, id->name);
                    if (orig_slot >= 0)
                        kind = p->vars->entries[orig_slot].kind;
                }

                planner_var_add(p, alias, kind);
            }

            /*
             * Propagate bound status: if the WITH item is a simple variable
             * reference (e.g., WITH a AS src) and the original variable is
             * a bound node or edge, mark the alias as bound too. This lets
             * subsequent MATCH clauses recognize the alias as already bound
             * rather than creating a redundant full scan.
             */
            alias_slot = cypher_var_table_lookup(p->vars, alias);
            if (alias_slot >= 0 && p->var_bound != NULL &&
                ri->expr && ri->expr->tag == CYP_AST_IDENT)
            {
                CypherAstIdent *id = (CypherAstIdent *) ri->expr;
                int orig_slot = cypher_var_table_lookup(p->vars, id->name);

                if (orig_slot >= 0 && orig_slot < p->vars->count &&
                    p->var_bound[orig_slot])
                {
                    CypherVarKind orig_kind = p->vars->entries[orig_slot].kind;
                    if (orig_kind == CYP_VAR_NODE || orig_kind == CYP_VAR_EDGE)
                        p->var_bound[alias_slot] = true;
                }
            }

            /*
             * Also propagate for FUNC_CALL sources whose result MAY be a
             * graph value (coalesce(a,b), head(list), last(list), etc.).
             * If a subsequent MATCH (alias) references it, treat as bound
             * so Expand short-circuits on null inputs instead of scanning
             * all nodes (Match7 [22]).  Safe because Expand reads _id and
             * yields no rows when the input is null or non-graph.
             */
            if (alias_slot >= 0 && p->var_bound != NULL &&
                ri->expr && ri->expr->tag == CYP_AST_FUNC_CALL &&
                !p->var_bound[alias_slot])
            {
                CypherAstFuncCall *fc =
                    (CypherAstFuncCall *) ri->expr;
                if (fc->func_name &&
                    (pg_strcasecmp(fc->func_name, "coalesce") == 0 ||
                     pg_strcasecmp(fc->func_name, "head") == 0 ||
                     pg_strcasecmp(fc->func_name, "last") == 0 ||
                     pg_strcasecmp(fc->func_name, "startNode") == 0 ||
                     pg_strcasecmp(fc->func_name, "endNode") == 0))
                    p->var_bound[alias_slot] = true;
            }
        }
    }

    /* Simplify redundant predicates before pushdown, into a copy of the
     * clause: a subquery's body is planned again from the WHERE as the
     * statement wrote it. */
    if (w->where && plexaridb_opt_predicate_simplification)
    {
        CypherAstNode *simplified = simplify_redundant_predicates(w->where);

        if (simplified != w->where)
        {
            w = planner_ast_copy(w, sizeof(CypherAstReturn));
            w->where = simplified;
        }
    }

    /* Dead-predicate elimination: WITH ... WHERE false → empty result.
     * Avoids pointless filter evaluation on all projected rows -- only
     * when the plan it projects reads only: a write in it runs, and the
     * WHERE then passes no row. */
    if (w->where && is_trivially_false(w->where) && cypher_plan_reads_only(result))
    {
        with_scope_reset(p, w, NULL);
        release_scope_seals(result);
        return make_plan_node(CYP_PLAN_EMPTY, sizeof(CypherPlanNode));
    }

    /* The WHERE is planned while the variables the WITH drops are still
     * bound: a pattern predicate over one anchors on its value. */
    result = plan_with_where(p, w, result);
    with_scope_reset(p, w, result);
    with_scope_seal(p, w, result, input);

    return result;
}

/*
 * plan_let -- LET clause: bind new variables while preserving all existing scope.
 *
 * Unlike WITH (which projects only the listed items), LET passes through all
 * existing variables and adds the new bindings. Implemented as a Project with
 * pass-through idents for each existing scope variable, plus items for the
 * LET bindings.
 */
static CypherPlanNode *
plan_let(CypherPlanner *p, CypherAstReturn *let, CypherPlanNode *input)
{
    CypherPlanProject *proj;
    int existing_count = p->vars->count;
    int let_count = let->items.count;
    int total = existing_count + let_count;
    int i, idx;

    proj = MAKE_PLAN(CypherPlanProject, CYP_PLAN_PROJECT);
    proj->return_star = false;
    proj->is_final_return = false;
    proj->items = palloc0(total * sizeof(CypherProjectItem));
    proj->item_count = total;

    /* Pass through all existing scope variables */
    idx = 0;
    for (i = 0; i < existing_count; i++)
    {
        CypherAstIdent *ident = MAKE_AST(CypherAstIdent, CYP_AST_IDENT, 0, 0);
        ident->name = pstrdup(p->vars->entries[i].name);

        proj->items[idx].expr = make_expr_plan(p, (CypherAstNode *) ident);
        proj->items[idx].alias = pstrdup(p->vars->entries[i].name);
        proj->items[idx].is_aggregate = false;
        idx++;
    }

    /* Add LET bindings */
    for (i = 0; i < let_count; i++)
    {
        CypherAstReturnItem *ri =
            (CypherAstReturnItem *) let->items.items[i];

        proj->items[idx].expr = make_expr_plan(p, ri->expr);
        proj->items[idx].alias = ri->alias ? pstrdup(ri->alias) : NULL;
        proj->items[idx].is_aggregate = false;
        idx++;
    }

    proj->base.child = input;

    /* Add LET variables to scope (existing vars already present) */
    for (i = 0; i < let_count; i++)
    {
        CypherAstReturnItem *ri =
            (CypherAstReturnItem *) let->items.items[i];
        if (ri->alias && cypher_var_table_lookup(p->vars, ri->alias) < 0)
            planner_var_add(p, ri->alias, CYP_VAR_SCALAR);
    }

    return (CypherPlanNode *) proj;
}

/* Record that a clause binds `name` (a node, relationship or path
 * variable) so a later pattern reusing it plans a closure, not a fresh
 * variable.  Every binding clause must call this: an expansion's
 * dst_already_bound is derived from the table, and a binding the table
 * misses turns that expansion's closure into a free walk. */
static void
planner_mark_bound(CypherPlanner *p, const char *name)
{
    int slot;

    if (name == NULL || p->var_bound == NULL)
        return;
    slot = cypher_var_table_lookup(p->vars, name);
    if (slot >= 0)
        p->var_bound[slot] = true;
}

static CypherPlanNode *
plan_create(CypherPlanner *p, CypherAstCreate *c, CypherPlanNode *input)
{
    CypherAstPattern *pat;
    int path_idx;
    char **elem_names;

    if (c->pattern == NULL || c->pattern->tag != CYP_AST_PATTERN)
    {
        planner_error(p, "CREATE requires a pattern");
        return NULL;
    }

    pat = (CypherAstPattern *) c->pattern;

    /*
     * Two-pass plan construction: create all nodes first, then all edges.
     * This ensures all nodes exist before edge INSERT references them.
     */
    for (path_idx = 0; path_idx < pat->paths.count; path_idx++)
    {
        CypherAstPatternPath *path;
        int elem_idx;

        if (pat->paths.items[path_idx]->tag != CYP_AST_PATTERN_PATH)
            continue;

        path = (CypherAstPatternPath *) pat->paths.items[path_idx];

        /* A named path (CREATE p = ...) is bound from its elements, so
         * each has a variable: an anonymous one gets a name of the
         * planner's own, on the plan node alone (the AST is not written:
         * a body planned again per row reads it). */
        /* An anonymous node a relationship joins is named too (a MERGE's
         * pattern reaches here with its anonymous nodes unnamed). */
        elem_names = palloc0(sizeof(char *) * path->elements.count);

        /* Pass 1: Plan all node creates.  Anonymous nodes with an
         * adjacent rel must already have been given a synthetic name
         * by the analyzer (see analyze_create_pattern) so pass 2 can
         * wire the edge through the var table. */
        for (elem_idx = 0; elem_idx < path->elements.count; elem_idx++)
        {
            CypherAstNode *elem = path->elements.items[elem_idx];

            if (elem->tag == CYP_AST_NODE_PATTERN)
            {
                CypherAstNodePattern *np = (CypherAstNodePattern *) elem;
                CypherPlanCreateNode *cn;
                int label_idx;

                cn = MAKE_PLAN(CypherPlanCreateNode, CYP_PLAN_CREATE_NODE);
                cn->variable = np->variable ? pstrdup(np->variable) : NULL;
                if (cn->variable == NULL &&
                    (path->variable != NULL || path->elements.count > 1))
                {
                    cn->variable = psprintf("  cpath_%d", p->vars->count);
                    (void) planner_var_add(p, cn->variable, CYP_VAR_NODE);
                }
                elem_names[elem_idx] = cn->variable;
                /* bound or free is the analyzer's scope test, not the
                 * planner's: a list subscript, CASE or LET alias is bound
                 * though planner_var_is_bound does not know it */
                cn->var_bound_before = np->bound_before;
                planner_mark_bound(p, np->variable);
                cn->properties = np->properties;

                if (np->label_or_groups.count > 0)
                {
                    /* CREATE with | labels: use all unique labels from all groups */
                    CypherAstLiteralList *grp =
                        (CypherAstLiteralList *) np->label_or_groups.items[0];
                    int total = 0, gi, li;

                    for (gi = 0; gi < np->label_or_groups.count; gi++)
                    {
                        CypherAstLiteralList *g =
                            (CypherAstLiteralList *) np->label_or_groups.items[gi];
                        total += g->elements.count;
                    }
                    cn->label_count = total;
                    cn->labels = palloc(total * sizeof(char *));
                    total = 0;
                    for (gi = 0; gi < np->label_or_groups.count; gi++)
                    {
                        grp = (CypherAstLiteralList *) np->label_or_groups.items[gi];
                        for (li = 0; li < grp->elements.count; li++)
                        {
                            CypherAstLiteralString *lbl =
                                (CypherAstLiteralString *) grp->elements.items[li];
                            cn->labels[total++] = pstrdup(lbl->value);
                        }
                    }
                }
                else if (np->labels.count > 0)
                {
                    cn->label_count = np->labels.count;
                    cn->labels = palloc(np->labels.count * sizeof(char *));
                    for (label_idx = 0; label_idx < np->labels.count; label_idx++)
                    {
                        CypherAstLiteralString *lbl =
                            (CypherAstLiteralString *) np->labels.items[label_idx];
                        cn->labels[label_idx] = pstrdup(lbl->value);
                    }
                }
                else
                {
                    cn->label_count = 0;
                    cn->labels = NULL;
                }

                cn->base.child = input;
                input = (CypherPlanNode *) cn;
            }
        }

        /* Pass 2: Plan all edge creates (all nodes now exist) */
        for (elem_idx = 0; elem_idx < path->elements.count; elem_idx++)
        {
            CypherAstNode *elem = path->elements.items[elem_idx];

            if (elem->tag == CYP_AST_REL_PATTERN)
            {
                CypherAstRelPattern *rp = (CypherAstRelPattern *) elem;
                CypherAstNodePattern *prev_np = NULL;
                CypherAstNodePattern *next_np = NULL;
                CypherPlanCreateEdge *ce;

                if (elem_idx > 0 &&
                    path->elements.items[elem_idx - 1]->tag == CYP_AST_NODE_PATTERN)
                    prev_np = (CypherAstNodePattern *) path->elements.items[elem_idx - 1];
                if (elem_idx + 1 < path->elements.count &&
                    path->elements.items[elem_idx + 1]->tag == CYP_AST_NODE_PATTERN)
                    next_np = (CypherAstNodePattern *) path->elements.items[elem_idx + 1];

                ce = MAKE_PLAN(CypherPlanCreateEdge, CYP_PLAN_CREATE_EDGE);
                ce->variable = rp->variable ? pstrdup(rp->variable) : NULL;
                if (ce->variable == NULL && path->variable != NULL)
                {
                    ce->variable = psprintf("  cpath_%d", p->vars->count);
                    (void) planner_var_add(p, ce->variable, CYP_VAR_EDGE);
                }
                elem_names[elem_idx] = ce->variable;
                planner_mark_bound(p, rp->variable);
                ce->direction = rp->direction;
                ce->properties = rp->properties;

                if (rp->types.count > 0)
                {
                    CypherAstLiteralString *t =
                        (CypherAstLiteralString *) rp->types.items[0];
                    ce->edge_type = pstrdup(t->value);
                }
                else
                    ce->edge_type = NULL;

                ce->src_var = prev_np && elem_names[elem_idx - 1]
                    ? pstrdup(elem_names[elem_idx - 1]) : NULL;
                ce->dst_var = next_np && elem_names[elem_idx + 1]
                    ? pstrdup(elem_names[elem_idx + 1]) : NULL;

                ce->base.child = input;
                input = (CypherPlanNode *) ce;
            }
        }

        /* The path, bound on its last create. */
        if (path->variable != NULL && input != NULL)
        {
            int         slot = cypher_var_table_lookup(p->vars, path->variable);

            if (slot < 0)
                slot = planner_var_add(p, path->variable, CYP_VAR_PATH);
            if (input->tag == CYP_PLAN_CREATE_EDGE)
            {
                CypherPlanCreateEdge *last = (CypherPlanCreateEdge *) input;

                last->path_var = pstrdup(path->variable);
                last->path_elems = elem_names;
                last->path_elem_count = path->elements.count;
            }
            else if (input->tag == CYP_PLAN_CREATE_NODE)
            {
                CypherPlanCreateNode *last = (CypherPlanCreateNode *) input;

                last->path_var = pstrdup(path->variable);
                last->path_elems = elem_names;
                last->path_elem_count = path->elements.count;
            }
            planner_mark_bound(p, path->variable);
        }
    }

    return input;
}

static CypherPlanNode *
plan_delete(CypherPlanner *p, CypherAstDelete *d, CypherPlanNode *input)
{
    CypherPlanDelete *del;
    int i;

    del = MAKE_PLAN(CypherPlanDelete,
                    d->detach ? CYP_PLAN_DETACH_DELETE : CYP_PLAN_DELETE_NODE);
    del->detach = d->detach;
    del->expr_count = d->exprs.count;
    del->exprs = palloc(d->exprs.count * sizeof(CypherExprPlan *));

    for (i = 0; i < d->exprs.count; i++)
        del->exprs[i] = make_expr_plan(p, d->exprs.items[i]);

    del->base.child = input;
    return (CypherPlanNode *) del;
}

/*
 * Extract the base variable name from a SET target expression.
 * For property access (n.prop), returns "n".
 * For bare identifier (n), returns "n".
 * Returns NULL for complex expressions (e.g., function calls).
 */
static const char *
extract_set_target_varname(CypherAstNode *expr)
{
    if (!expr)
        return NULL;

    if (expr->tag == CYP_AST_PROP_ACCESS)
    {
        CypherAstPropAccess *pa = (CypherAstPropAccess *) expr;
        if (pa->expr && pa->expr->tag == CYP_AST_IDENT)
            return ((CypherAstIdent *) pa->expr)->name;
    }
    else if (expr->tag == CYP_AST_SUBSCRIPT)
    {
        /* n['prop'] — base is the entity expression */
        CypherAstBinaryOp *sub = (CypherAstBinaryOp *) expr;
        if (sub->left && sub->left->tag == CYP_AST_IDENT)
            return ((CypherAstIdent *) sub->left)->name;
    }
    else if (expr->tag == CYP_AST_IDENT)
    {
        return ((CypherAstIdent *) expr)->name;
    }

    return NULL;
}

/*
 * Check if a SET target variable is a path — reject if so.
 * Per openCypher spec, SET targets must be nodes or relationships.
 * Returns true if OK (not a path), false if error was reported.
 */
static bool
check_set_target_not_path(CypherPlanner *p, const char *var_name,
                          const char *context)
{
    int slot;

    if (!var_name)
        return true;  /* Can't resolve variable — let execution handle it */

    slot = cypher_var_table_lookup(p->vars, var_name);
    if (slot >= 0 && p->vars->entries[slot].kind == CYP_VAR_PATH)
    {
        char msg[256];
        snprintf(msg, sizeof(msg),
                 "Type mismatch: cannot %s on path variable '%s' "
                 "(SET targets must be nodes or relationships)",
                 context, var_name);
        planner_error(p, msg);
        return false;
    }
    return true;
}

static CypherPlanNode *
plan_set(CypherPlanner *p, CypherAstSet *s, CypherPlanNode *input)
{
    CypherPlanNode *current = input;
    int i;

    for (i = 0; i < s->items.count; i++)
    {
        CypherAstNode *item = s->items.items[i];
        CypherPlanSetProp *plan_sp;

        if (item->tag == CYP_AST_SET_PROPERTY)
        {
            CypherAstSetProperty *sp = (CypherAstSetProperty *) item;
            const char *var_name = extract_set_target_varname(sp->target);

            if (!check_set_target_not_path(p, var_name, "SET property"))
                return current;

            plan_sp = MAKE_PLAN(CypherPlanSetProp, CYP_PLAN_SET_PROPERTY);
            plan_sp->target = make_expr_plan(p, sp->target);
            plan_sp->value = make_expr_plan(p, sp->value);
            plan_sp->is_merge = sp->is_merge;
            plan_sp->base.child = current;
            current = (CypherPlanNode *) plan_sp;
        }
        else if (item->tag == CYP_AST_SET_LABELS)
        {
            CypherAstSetLabels *sl = (CypherAstSetLabels *) item;
            int slot;
            int li;

            slot = cypher_var_table_lookup(p->vars, sl->variable);
            if (slot < 0)
            {
                planner_error(p, "SET label: variable not defined");
                return current;
            }

            /* Reject path variables for SET label (openCypher type check) */
            if (p->vars->entries[slot].kind == CYP_VAR_PATH)
            {
                char msg[256];
                snprintf(msg, sizeof(msg),
                         "Type mismatch: cannot SET label on path variable '%s' "
                         "(SET targets must be nodes or relationships)",
                         sl->variable);
                planner_error(p, msg);
                return current;
            }

            /* SET n:A:B  → stack one SET_LABELS plan node per label so
             * the executor's single-label hot path keeps working. */
            for (li = 0; li < sl->labels.count; li++)
            {
                CypherPlanSetLabels *plan_sl;
                CypherAstLiteralString *lstr =
                    (CypherAstLiteralString *) sl->labels.items[li];

                plan_sl = MAKE_PLAN(CypherPlanSetLabels, CYP_PLAN_SET_LABELS);
                plan_sl->variable = sl->variable;
                plan_sl->var_slot = slot;
                plan_sl->label = lstr->value;
                plan_sl->base.child = current;
                current = (CypherPlanNode *) plan_sl;
            }
        }
        else if (item->tag == CYP_AST_BINARY_OP)
        {
            /*
             * The parser's parse_expr() consumes '=' as a comparison
             * operator, so SET n.age = 31 ends up as BinOp(=, n.age, 31)
             * instead of SetProperty. Handle this case here.
             */
            CypherAstBinaryOp *bop = (CypherAstBinaryOp *) item;

            if (bop->left &&
                (bop->left->tag == CYP_AST_PROP_ACCESS ||
                 bop->left->tag == CYP_AST_SUBSCRIPT ||
                 bop->left->tag == CYP_AST_IDENT))
            {
                const char *var_name = extract_set_target_varname(bop->left);

                if (!check_set_target_not_path(p, var_name, "SET property"))
                    return current;

                plan_sp = MAKE_PLAN(CypherPlanSetProp, CYP_PLAN_SET_PROPERTY);
                plan_sp->target = make_expr_plan(p, bop->left);
                plan_sp->value = make_expr_plan(p, bop->right);
                plan_sp->base.child = current;
                current = (CypherPlanNode *) plan_sp;
            }
        }
    }

    return current;
}

static CypherPlanNode *
plan_remove(CypherPlanner *p, CypherAstRemove *r, CypherPlanNode *input)
{
    CypherPlanNode *current = input;
    int i;

    for (i = 0; i < r->items.count; i++)
    {
        CypherAstNode *item = r->items.items[i];

        if (item->tag == CYP_AST_REMOVE_PROPERTY)
        {
            CypherAstRemoveProperty *rp = (CypherAstRemoveProperty *) item;
            CypherPlanRemoveProp *plan_rp;
            const char *var_name = extract_set_target_varname(rp->target);

            if (!check_set_target_not_path(p, var_name, "REMOVE property"))
                return current;

            plan_rp = MAKE_PLAN(CypherPlanRemoveProp, CYP_PLAN_REMOVE_PROPERTY);
            plan_rp->target = make_expr_plan(p, rp->target);
            plan_rp->base.child = current;
            current = (CypherPlanNode *) plan_rp;
        }
        else if (item->tag == CYP_AST_REMOVE_LABELS)
        {
            CypherAstRemoveLabels *rl = (CypherAstRemoveLabels *) item;
            CypherPlanRemoveLabels *plan_rl;
            int slot;
            CypherAstLiteralString *lstr;

            slot = cypher_var_table_lookup(p->vars, rl->variable);
            if (slot < 0)
            {
                planner_error(p, "REMOVE label: variable not defined");
                return current;
            }

            /* Reject path variables for REMOVE label (openCypher type check) */
            if (p->vars->entries[slot].kind == CYP_VAR_PATH)
            {
                char msg[256];
                snprintf(msg, sizeof(msg),
                         "Type mismatch: cannot REMOVE label from path variable '%s' "
                         "(targets must be nodes or relationships)",
                         rl->variable);
                planner_error(p, msg);
                return current;
            }

            plan_rl = MAKE_PLAN(CypherPlanRemoveLabels, CYP_PLAN_REMOVE_LABELS);
            plan_rl->variable = rl->variable;
            plan_rl->var_slot = slot;
            lstr = (CypherAstLiteralString *) rl->labels.items[0];
            plan_rl->label = lstr->value;
            plan_rl->extra_labels = NULL;
            plan_rl->extra_label_count = 0;
            if (rl->labels.count > 1)
            {
                int li;
                plan_rl->extra_label_count = rl->labels.count - 1;
                plan_rl->extra_labels = palloc(
                    plan_rl->extra_label_count * sizeof(char *));
                for (li = 1; li < rl->labels.count; li++)
                {
                    CypherAstLiteralString *lx =
                        (CypherAstLiteralString *) rl->labels.items[li];
                    plan_rl->extra_labels[li - 1] = lx->value;
                }
            }
            plan_rl->base.child = current;
            current = (CypherPlanNode *) plan_rl;
        }
    }

    return current;
}

/*
 * Compile a list of SET/REMOVE items into standalone plan nodes for
 * MERGE ON CREATE/ON MATCH.  Handles CypherAstSetProperty,
 * CypherAstSetLabels, CypherAstRemoveProperty, CypherAstRemoveLabels,
 * and the CypherAstBinaryOp fallback from parse_expr.
 * These are executed inline, so child pointers are left NULL.
 */
static void
plan_merge_set_items(CypherPlanner *p, CypherAstList *items,
                     CypherPlanNode ***out_plans, int *out_count)
{
    int i, count = 0;
    CypherPlanNode **plans;

    if (items->count == 0)
    {
        *out_plans = NULL;
        *out_count = 0;
        return;
    }

    plans = palloc(items->count * sizeof(CypherPlanNode *));

    for (i = 0; i < items->count; i++)
    {
        CypherAstNode *item = items->items[i];

        if (item->tag == CYP_AST_SET_PROPERTY)
        {
            CypherAstSetProperty *sp = (CypherAstSetProperty *) item;
            CypherPlanSetProp *plan_sp;
            plan_sp = MAKE_PLAN(CypherPlanSetProp, CYP_PLAN_SET_PROPERTY);
            plan_sp->target = make_expr_plan(p, sp->target);
            plan_sp->value = make_expr_plan(p, sp->value);
            plan_sp->is_merge = sp->is_merge;
            plan_sp->base.child = NULL;
            plans[count++] = (CypherPlanNode *) plan_sp;
        }
        else if (item->tag == CYP_AST_SET_LABELS)
        {
            CypherAstSetLabels *sl = (CypherAstSetLabels *) item;
            CypherPlanSetLabels *plan_sl;
            CypherAstLiteralString *lstr;
            int slot;

            slot = cypher_var_table_lookup(p->vars, sl->variable);
            if (slot < 0)
            {
                planner_error(p, "SET label in MERGE: variable not defined");
                continue;
            }
            plan_sl = MAKE_PLAN(CypherPlanSetLabels, CYP_PLAN_SET_LABELS);
            plan_sl->variable = sl->variable;
            plan_sl->var_slot = slot;
            lstr = (CypherAstLiteralString *) sl->labels.items[0];
            plan_sl->label = lstr->value;
            plan_sl->base.child = NULL;
            plans[count++] = (CypherPlanNode *) plan_sl;
        }
        else if (item->tag == CYP_AST_REMOVE_PROPERTY)
        {
            CypherAstRemoveProperty *rp = (CypherAstRemoveProperty *) item;
            CypherPlanRemoveProp *plan_rp;
            plan_rp = MAKE_PLAN(CypherPlanRemoveProp, CYP_PLAN_REMOVE_PROPERTY);
            plan_rp->target = make_expr_plan(p, rp->target);
            plan_rp->base.child = NULL;
            plans[count++] = (CypherPlanNode *) plan_rp;
        }
        else if (item->tag == CYP_AST_REMOVE_LABELS)
        {
            CypherAstRemoveLabels *rl = (CypherAstRemoveLabels *) item;
            CypherPlanRemoveLabels *plan_rl;
            CypherAstLiteralString *lstr;
            int slot;

            slot = cypher_var_table_lookup(p->vars, rl->variable);
            if (slot < 0)
            {
                planner_error(p, "REMOVE label in MERGE: variable not defined");
                continue;
            }
            plan_rl = MAKE_PLAN(CypherPlanRemoveLabels, CYP_PLAN_REMOVE_LABELS);
            plan_rl->variable = rl->variable;
            plan_rl->var_slot = slot;
            lstr = (CypherAstLiteralString *) rl->labels.items[0];
            plan_rl->label = lstr->value;
            plan_rl->extra_labels = NULL;
            plan_rl->extra_label_count = 0;
            if (rl->labels.count > 1)
            {
                int li;
                plan_rl->extra_label_count = rl->labels.count - 1;
                plan_rl->extra_labels = palloc(
                    plan_rl->extra_label_count * sizeof(char *));
                for (li = 1; li < rl->labels.count; li++)
                {
                    CypherAstLiteralString *lx =
                        (CypherAstLiteralString *) rl->labels.items[li];
                    plan_rl->extra_labels[li - 1] = lx->value;
                }
            }
            plan_rl->base.child = NULL;
            plans[count++] = (CypherPlanNode *) plan_rl;
        }
        else if (item->tag == CYP_AST_BINARY_OP)
        {
            CypherAstBinaryOp *bop = (CypherAstBinaryOp *) item;
            if (bop->left &&
                (bop->left->tag == CYP_AST_PROP_ACCESS ||
                 bop->left->tag == CYP_AST_SUBSCRIPT ||
                 bop->left->tag == CYP_AST_IDENT))
            {
                CypherPlanSetProp *plan_sp;
                plan_sp = MAKE_PLAN(CypherPlanSetProp, CYP_PLAN_SET_PROPERTY);
                plan_sp->target = make_expr_plan(p, bop->left);
                plan_sp->value = make_expr_plan(p, bop->right);
                plan_sp->base.child = NULL;
                plans[count++] = (CypherPlanNode *) plan_sp;
            }
        }
    }

    *out_plans = plans;
    *out_count = count;
}

/* A node pattern MERGE can match and create as written: no OR of label
 * groups (MERGE creates one set of labels).  An inline WHERE never reaches
 * here: the parser hoists it and the analyzer refuses one in a MERGE. */
static bool
merge_node_pattern_supported(CypherPlanner *p, CypherAstNodePattern *np)
{
    if (np->label_or_groups.count > 1)
    {
        planner_error(p, "MERGE cannot match or create a node with alternative labels (:A|B)");
        return false;
    }
    return true;
}

/*
 * The MERGE shapes the executor runs: a single node pattern; (a)-[r:T]-(b)
 * with a and b both bound by an earlier clause; and any other path of
 * single-typed, fixed-length relationships, which is matched whole or
 * created whole (plan_merge_path).  More than one pattern, a path selector,
 * a variable-length or multi-type relationship, a relationship LIMIT or
 * path semantics keyword and alternative labels are refused
 * (scripts/check-merge-pattern.sh holds every pattern field to being
 * planned or refused here).  *is_path: the path form.
 */
static bool
merge_pattern_supported(CypherPlanner *p, CypherAstPattern *pat,
                        CypherAstPatternPath *path, bool *is_path)
{
    int         i;

    *is_path = false;
    if (pat->paths.count != 1)
    {
        planner_error(p, "MERGE takes a single pattern; merge each part in its own MERGE");
        return false;
    }
    if (path->shortest_wrapper != CYP_SHORTEST_NONE ||
        path->selector != CYP_SHORTEST_NONE)
    {
        planner_error(p, "MERGE cannot take a path selector");
        return false;
    }
    if (path->elements.count % 2 != 1)
    {
        planner_error(p, "MERGE requires a node, relationship, node pattern");
        return false;
    }
    for (i = 0; i < path->elements.count; i++)
    {
        CypherAstNode *el = path->elements.items[i];

        if (i % 2 == 0)
        {
            if (el->tag != CYP_AST_NODE_PATTERN)
            {
                planner_error(p, "MERGE requires a node, relationship, node pattern");
                return false;
            }
            if (!merge_node_pattern_supported(p, (CypherAstNodePattern *) el))
                return false;
        }
        else
        {
            CypherAstRelPattern *rp;

            if (el->tag != CYP_AST_REL_PATTERN)
            {
                planner_error(p, "MERGE requires a node, relationship, node pattern");
                return false;
            }
            rp = (CypherAstRelPattern *) el;
            if (rp->var_length || rp->types.count != 1)
            {
                planner_error(p, "MERGE of a relationship needs exactly one type and no variable length");
                return false;
            }
            if (rp->sample_limit != 0 || rp->path_semantics != CYP_PATH_TRAIL)
            {
                planner_error(p, "MERGE of a relationship cannot take a LIMIT or a path semantics keyword");
                return false;
            }
        }
    }
    if (path->elements.count > 3)
        *is_path = true;
    else if (path->elements.count == 3)
    {
        /* bound by the analyzer's scope test, the one CREATE uses: a list
         * subscript, CASE or LET alias is bound */
        CypherAstNodePattern *start_np = (CypherAstNodePattern *) path->elements.items[0];
        CypherAstNodePattern *end_np = (CypherAstNodePattern *) path->elements.items[2];

        *is_path = !start_np->bound_before || !end_np->bound_before;
    }
    return true;
}

/* A node pattern's labels: its label list, or its first label group. */
static void
merge_pattern_labels(CypherAstNodePattern *np, char ***labels, int *count)
{
    CypherAstList *src = &np->labels;
    int         i;

    if (np->label_or_groups.count > 0)
        src = &((CypherAstLiteralList *) np->label_or_groups.items[0])->elements;
    *count = src->count;
    *labels = NULL;
    if (src->count > 0)
    {
        *labels = palloc(src->count * sizeof(char *));
        for (i = 0; i < src->count; i++)
            (*labels)[i] = pstrdup(((CypherAstLiteralString *) src->items[i])->value);
    }
}

/*
 * MERGE of a path: the whole pattern, with the variables bound before
 * fixed, is matched over each input row, and when nothing matches every
 * element not bound before is created, once (Neo4j's MERGE: a partial
 * match does not count).  Both halves are the planner's own MATCH and
 * CREATE of the pattern, each over an anchor the executor feeds the row;
 * each sees the variables as they were bound before the MERGE, and the
 * two bind the pattern's variables to the same slots.
 */
static CypherPlanNode *
plan_merge_path(CypherPlanner *p, CypherAstMerge *m, CypherAstPatternPath *path,
                CypherPlanNode *input)
{
    CypherPlanMergeNode *mn;
    CypherAstMatch *am;
    CypherAstCreate *ac;
    CypherPlanNode *anchor;
    bool       *bound_before = NULL;
    int         bound_count = 0;
    int         nlocks = 0;
    int         i;

    mn = MAKE_PLAN(CypherPlanMergeNode, CYP_PLAN_MERGE_NODE);
    mn->rel_direction = CYP_REL_RIGHT;
    mn->path_slot = -1;

    /* The locks: each node pattern not bound before, each relationship
     * between two nodes bound before. */
    mn->path_locks = palloc0(sizeof(CypherMergePathLock) * path->elements.count);
    for (i = 0; i < path->elements.count; i++)
    {
        CypherMergePathLock *lk = &mn->path_locks[nlocks];

        if (i % 2 == 0)
        {
            CypherAstNodePattern *np = (CypherAstNodePattern *) path->elements.items[i];

            if (np->bound_before)
                continue;
            merge_pattern_labels(np, &lk->labels, &lk->label_count);
            lk->properties = np->properties;
            nlocks++;
        }
        else
        {
            CypherAstRelPattern *rp = (CypherAstRelPattern *) path->elements.items[i];
            CypherAstNodePattern *a = (CypherAstNodePattern *) path->elements.items[i - 1];
            CypherAstNodePattern *b = (CypherAstNodePattern *) path->elements.items[i + 1];

            if (!a->bound_before || !b->bound_before)
                continue;
            lk->is_rel = true;
            lk->rel_type = pstrdup(((CypherAstLiteralString *) rp->types.items[0])->value);
            lk->start_var = pstrdup(a->variable);
            lk->end_var = pstrdup(b->variable);
            lk->properties = rp->properties;
            nlocks++;
        }
    }
    mn->path_lock_count = nlocks;

    /* Whether nothing a row creates can be reached from another row's
     * creation, and two rows' patterns are equal where their property maps
     * are: every element new, each variable once, no relationship a match
     * may walk against its direction; and every property map a literal
     * one with its keys written out (a spread map's keys vary by row, and
     * a row with fewer keys matches a node another row made with more),
     * reading no variable of the pattern itself (unbound when the locks'
     * maps are evaluated, bound when the create's are). */
    mn->path_batch_shape = path->variable == NULL;
    mn->path_props = palloc0(sizeof(CypherAstNode *) * path->elements.count);
    mn->path_prop_count = path->elements.count;
    for (i = 0; i < path->elements.count; i++)
    {
        const char *var;
        int         j;

        if (i % 2 == 0)
        {
            CypherAstNodePattern *np = (CypherAstNodePattern *) path->elements.items[i];

            var = np->variable;
            mn->path_props[i] = np->properties;
            if (np->bound_before)
                mn->path_batch_shape = false;
        }
        else
        {
            CypherAstRelPattern *rp = (CypherAstRelPattern *) path->elements.items[i];

            var = rp->variable;
            mn->path_props[i] = rp->properties;
            if (rp->direction == CYP_REL_BOTH)
                mn->path_batch_shape = false;
        }
        if (mn->path_props[i] != NULL)
        {
            if (mn->path_props[i]->tag != CYP_AST_LITERAL_MAP)
                mn->path_batch_shape = false;
            else
            {
                CypherAstLiteralMap *map = (CypherAstLiteralMap *) mn->path_props[i];
                int         e;

                for (e = 0; e < map->entries.count; e++)
                    if (((CypherAstMapEntry *) map->entries.items[e])->is_spread)
                        mn->path_batch_shape = false;
            }
            for (j = 0; j < path->elements.count; j++)
            {
                const char *other = j % 2 == 0
                    ? ((CypherAstNodePattern *) path->elements.items[j])->variable
                    : ((CypherAstRelPattern *) path->elements.items[j])->variable;

                if (other != NULL && ast_expr_references_var(mn->path_props[i], other))
                    mn->path_batch_shape = false;
            }
        }
        for (j = 0; var != NULL && j < i; j++)
        {
            const char *other = j % 2 == 0
                ? ((CypherAstNodePattern *) path->elements.items[j])->variable
                : ((CypherAstRelPattern *) path->elements.items[j])->variable;

            if (other != NULL && strcmp(other, var) == 0)
                mn->path_batch_shape = false;
        }
    }

    am = MAKE_AST(CypherAstMatch, CYP_AST_MATCH, m->base.line, m->base.column);
    am->pattern = m->pattern;
    ac = MAKE_AST(CypherAstCreate, CYP_AST_CREATE, m->base.line, m->base.column);
    ac->pattern = m->pattern;

    if (p->var_bound != NULL)
    {
        bound_count = p->vars->count;
        bound_before = palloc(sizeof(bool) * Max(bound_count, 1));
        memcpy(bound_before, p->var_bound, sizeof(bool) * bound_count);
    }

    anchor = make_plan_node(CYP_PLAN_FOREACH_INPUT, sizeof(CypherPlanNode));
    anchor->child = NULL;       /* the input row, at execution time */
    mn->path_match = plan_match(p, am, anchor);
    if (p->had_error || mn->path_match == NULL)
        return NULL;

    /* The CREATE sees the variables bound before the MERGE, not the
     * MATCH's: it creates what the MATCH would have bound. */
    if (p->var_bound != NULL)
    {
        for (i = 0; i < p->vars->count; i++)
            p->var_bound[i] = i < bound_count && bound_before[i];
    }
    anchor = make_plan_node(CYP_PLAN_FOREACH_INPUT, sizeof(CypherPlanNode));
    anchor->child = NULL;
    mn->path_create = plan_create(p, ac, anchor);
    if (p->had_error || mn->path_create == NULL)
        return NULL;

    plan_merge_set_items(p, &m->on_create,
                         &mn->on_create_plans, &mn->on_create_count);
    plan_merge_set_items(p, &m->on_match,
                         &mn->on_match_plans, &mn->on_match_count);

    mn->base.child = input;
    return (CypherPlanNode *) mn;
}

static CypherPlanNode *
plan_merge(CypherPlanner *p, CypherAstMerge *m, CypherPlanNode *input)
{
    CypherAstPattern *pat;
    CypherAstPatternPath *path;
    CypherAstNodePattern *np;
    CypherPlanMergeNode *mn;
    int label_idx;
    bool is_path;

    if (m->pattern == NULL || m->pattern->tag != CYP_AST_PATTERN)
    {
        planner_error(p, "MERGE requires a pattern");
        return NULL;
    }

    pat = (CypherAstPattern *) m->pattern;
    if (pat->paths.count == 0 ||
        pat->paths.items[0]->tag != CYP_AST_PATTERN_PATH)
    {
        planner_error(p, "MERGE requires a pattern path");
        return NULL;
    }

    path = (CypherAstPatternPath *) pat->paths.items[0];
    if (path->elements.count == 0 ||
        path->elements.items[0]->tag != CYP_AST_NODE_PATTERN)
    {
        planner_error(p, "MERGE requires a node pattern");
        return NULL;
    }

    /* What MERGE runs: one node, or one relationship between two nodes
     * an earlier clause bound.  Every other part of a pattern is refused
     * here rather than dropped -- a dropped part made MERGE match or
     * create something other than what was written, and write nothing
     * where it had to create. */
    if (!merge_pattern_supported(p, pat, path, &is_path))
        return NULL;
    if (is_path)
        return plan_merge_path(p, m, path, input);

    /* Start node pattern (always element 0) */
    np = (CypherAstNodePattern *) path->elements.items[0];

    mn = MAKE_PLAN(CypherPlanMergeNode, CYP_PLAN_MERGE_NODE);
    mn->variable = np->variable ? pstrdup(np->variable) : NULL;
    planner_mark_bound(p, np->variable);
    mn->labels = NULL;
    mn->properties = np->properties;
    mn->rel_variable = NULL;
    mn->rel_type = NULL;
    mn->rel_direction = CYP_REL_RIGHT;
    mn->rel_properties = NULL;
    mn->end_variable = NULL;
    mn->end_labels = NULL;
    mn->end_label_count = 0;
    mn->end_properties = NULL;
    mn->path_var = NULL;
    mn->path_slot = -1;

    /* Named-path MERGE: bind path_slot so exec writes the path JSONB.
     * Single-node (count==1) uses the wrapped {"_path":[node]} form;
     * multi-element (count==3, a-rel-b) uses the bare [n, r, n] list
     * (Merge1 [13], Merge5 [10]). */
    if (path->variable &&
        (path->elements.count == 1 || path->elements.count == 3))
    {
        int psl = cypher_var_table_lookup(p->vars, path->variable);
        if (psl >= 0)
        {
            mn->path_var = pstrdup(path->variable);
            mn->path_slot = psl;
            if (p->var_bound != NULL)
                p->var_bound[psl] = true;
        }
    }

    {
        /* Extract labels from either labels or label_or_groups */
        CypherAstList *src_labels = &np->labels;
        CypherAstLiteralList *first_or_grp = NULL;

        if (np->label_or_groups.count > 0)
        {
            first_or_grp = (CypherAstLiteralList *) np->label_or_groups.items[0];
            src_labels = &first_or_grp->elements;
        }
        mn->label_count = src_labels->count;
        if (src_labels->count > 0)
        {
            mn->labels = palloc(src_labels->count * sizeof(char *));
            for (label_idx = 0; label_idx < src_labels->count; label_idx++)
            {
                CypherAstLiteralString *lbl =
                    (CypherAstLiteralString *) src_labels->items[label_idx];
                mn->labels[label_idx] = pstrdup(lbl->value);
            }
        }
    }

    /* 3-element pattern: (a)-[r:TYPE]->(b) */
    if (path->elements.count >= 3 &&
        path->elements.items[1]->tag == CYP_AST_REL_PATTERN &&
        path->elements.items[2]->tag == CYP_AST_NODE_PATTERN)
    {
        CypherAstRelPattern *rp = (CypherAstRelPattern *) path->elements.items[1];
        CypherAstNodePattern *end_np = (CypherAstNodePattern *) path->elements.items[2];

        mn->rel_variable = rp->variable ? pstrdup(rp->variable) : NULL;
        planner_mark_bound(p, rp->variable);
        mn->rel_properties = rp->properties;
        mn->rel_direction = rp->direction;

        if (rp->types.count > 0)
        {
            CypherAstLiteralString *t = (CypherAstLiteralString *) rp->types.items[0];
            mn->rel_type = pstrdup(t->value);
        }

        mn->end_variable = end_np->variable ? pstrdup(end_np->variable) : NULL;
        planner_mark_bound(p, end_np->variable);
        mn->end_properties = end_np->properties;
        {
            CypherAstList *src_labels = &end_np->labels;
            CypherAstLiteralList *first_grp = NULL;
            if (end_np->label_or_groups.count > 0)
            {
                first_grp = (CypherAstLiteralList *) end_np->label_or_groups.items[0];
                src_labels = &first_grp->elements;
            }
            mn->end_label_count = src_labels->count;
            if (src_labels->count > 0)
            {
                mn->end_labels = palloc(src_labels->count * sizeof(char *));
                for (label_idx = 0; label_idx < src_labels->count; label_idx++)
                {
                    CypherAstLiteralString *lbl =
                        (CypherAstLiteralString *) src_labels->items[label_idx];
                    mn->end_labels[label_idx] = pstrdup(lbl->value);
                }
            }
        }
    }

    /* Compile ON CREATE SET and ON MATCH SET items */
    plan_merge_set_items(p, &m->on_create,
                         &mn->on_create_plans, &mn->on_create_count);
    plan_merge_set_items(p, &m->on_match,
                         &mn->on_match_plans, &mn->on_match_count);

    mn->base.child = input;
    return (CypherPlanNode *) mn;
}

static CypherPlanNode *
plan_unwind(CypherPlanner *p, CypherAstUnwind *u, CypherPlanNode *input)
{
    CypherPlanUnwind *uw;

    uw = MAKE_PLAN(CypherPlanUnwind, CYP_PLAN_UNWIND);
    uw->list_expr = make_expr_plan(p, u->expr);
    uw->alias = pstrdup(u->alias);
    uw->var_slot = cypher_var_table_lookup(p->vars, u->alias);
    uw->base.child = input;

    /* Mark UNWIND variable as bound */
    if (uw->var_slot >= 0 && p->var_bound != NULL)
        p->var_bound[uw->var_slot] = true;

    return (CypherPlanNode *) uw;
}

static CypherPlanNode *
plan_load_csv(CypherPlanner *p, CypherAstLoadCsv *lc, CypherPlanNode *input)
{
    CypherPlanLoadCsv *plan;

    plan = MAKE_PLAN(CypherPlanLoadCsv, CYP_PLAN_LOAD_CSV);
    plan->url_expr = make_expr_plan(p, lc->url_expr);
    plan->alias = pstrdup(lc->alias);
    plan->var_slot = cypher_var_table_lookup(p->vars, lc->alias);
    plan->with_headers = lc->with_headers;
    plan->null_string = lc->null_string ? pstrdup(lc->null_string) : NULL;
    plan->base.child = input;

    /* Mark LOAD CSV variable as bound */
    if (plan->var_slot >= 0 && p->var_bound != NULL)
        p->var_bound[plan->var_slot] = true;

    return (CypherPlanNode *) plan;
}

static CypherPlanNode *
plan_load_jsonl(CypherPlanner *p, CypherAstLoadJsonl *lj, CypherPlanNode *input)
{
    CypherPlanLoadJsonl *plan;

    plan = MAKE_PLAN(CypherPlanLoadJsonl, CYP_PLAN_LOAD_JSONL);
    plan->path_expr = make_expr_plan(p, lj->path_expr);
    plan->alias = pstrdup(lj->alias);
    plan->var_slot = cypher_var_table_lookup(p->vars, lj->alias);
    plan->base.child = input;

    /* Mark LOAD JSONL variable as bound */
    if (plan->var_slot >= 0 && p->var_bound != NULL)
        p->var_bound[plan->var_slot] = true;

    return (CypherPlanNode *) plan;
}

static bool plan_call_reads_only(const CypherPlanCall *call);

static CypherPlanNode *
plan_call(CypherPlanner *p, CypherAstCall *c, CypherPlanNode *input,
          bool in_query)
{
    CypherPlanCall *call;
    int i;

    call = MAKE_PLAN(CypherPlanCall, CYP_PLAN_CALL);
    call->procedure_name = pstrdup(c->procedure_name);
    call->display_name = c->display_name ? pstrdup(c->display_name) : NULL;
    call->arg_count = c->args.count;
    call->yield_count = c->yield_count;
    call->yield_star = c->yield_star;
    call->in_query = in_query;
    call->base.child = input;

    /* Plan argument expressions */
    if (call->arg_count > 0)
    {
        call->arg_exprs = palloc(call->arg_count * sizeof(CypherExprPlan *));
        for (i = 0; i < call->arg_count; i++)
            call->arg_exprs[i] = make_expr_plan(p, c->args.items[i]);
    }
    else
        call->arg_exprs = NULL;

    /* Resolve YIELD column slots.  yield_items stays the source column
     * names (used at exec time to read from the procedure output).
     * yield_slots maps to the variable table slot for the *bound* name
     * (the alias if set, else the column itself). */
    if (call->yield_count > 0)
    {
        call->yield_items = palloc(call->yield_count * sizeof(char *));
        call->yield_slots = palloc(call->yield_count * sizeof(int));
        for (i = 0; i < call->yield_count; i++)
        {
            const char *bind_name = (c->yield_aliases && c->yield_aliases[i])
                                     ? c->yield_aliases[i]
                                     : c->yield_items[i];
            call->yield_items[i] = pstrdup(c->yield_items[i]);
            call->yield_slots[i] = cypher_var_table_lookup(p->vars,
                                                            bind_name);
            if (call->yield_slots[i] >= 0 && p->var_bound != NULL)
                p->var_bound[call->yield_slots[i]] = true;
        }
    }
    else
    {
        call->yield_items = NULL;
        call->yield_slots = NULL;
    }

    /* A YIELD name the procedure's SQL function does not return is refused
     * now, before any row is read (cypher_call_check_yield).  The
     * procedures exec_call answers itself are not SQL functions. */
    if (call->yield_count > 0 && !plan_call_reads_only(call))
        cypher_call_check_yield(call->procedure_name,
                                call->display_name ? call->display_name
                                                   : call->procedure_name,
                                call->yield_items, call->yield_count);

    return (CypherPlanNode *) call;
}

/*
 * The column a RETURN item answers under: its alias; unaliased, a
 * variable's name, `var.prop` for a property of a variable, a function
 * call's text (its name when there is none), else the expression's text
 * (NULL when there is none: the writer says col_N).  aggregate_layout: an
 * aggregating RETURN names every unaliased item by the expression's text.
 * A column's name is a function of the statement's own text: the planner
 * names a projection with this, and a plan-cache hit names the columns of
 * the cached plan with it from the new statement (cypher_statement_columns).
 */
char *
cypher_return_item_column(CypherAstReturnItem *ri, bool aggregate_layout)
{
    if (ri->alias)
        return pstrdup(ri->alias);
    if (aggregate_layout || ri->expr == NULL)
        return ri->expr ? cypher_ast_expr_to_text(ri->expr) : NULL;
    if (ri->expr->tag == CYP_AST_IDENT)
        return pstrdup(((CypherAstIdent *) ri->expr)->name);
    if (ri->expr->tag == CYP_AST_PROP_ACCESS)
    {
        CypherAstPropAccess *pa = (CypherAstPropAccess *) ri->expr;

        if (pa->expr && pa->expr->tag == CYP_AST_IDENT)
            return psprintf("%s.%s", ((CypherAstIdent *) pa->expr)->name,
                            pa->prop_name);
        return pstrdup(pa->prop_name);
    }
    if (ri->expr->tag == CYP_AST_FUNC_CALL)
    {
        char       *full = cypher_ast_expr_to_text(ri->expr);

        return full ? full :
            pstrdup(((CypherAstFuncCall *) ri->expr)->func_name);
    }
    return cypher_ast_expr_to_text(ri->expr);
}

/*
 * The column names a statement answers under, in the order its final
 * projection writes them, from the statement's own tree: the final
 * RETURN's items -- an aggregating RETURN (aggregate_layout) writes its
 * grouping items, then its aggregates -- or a standalone CALL's YIELD
 * names.  A UNION answers under its first part's names.  NULL (count 0)
 * when the statement ends otherwise, or in RETURN *, whose columns are
 * its variables.
 */
char **
cypher_statement_columns(CypherAstNode *ast, bool aggregate_layout,
                         int *count)
{
    CypherAstQuery *q;
    CypherAstSingleQuery *sq;
    CypherAstNode *last;
    char      **names;
    int         n = 0;
    int         i;

    *count = 0;
    if (ast == NULL || ast->tag != CYP_AST_QUERY)
        return NULL;
    q = (CypherAstQuery *) ast;
    if (q->parts.count == 0 || q->parts.items[0]->tag != CYP_AST_SINGLE_QUERY)
        return NULL;
    sq = (CypherAstSingleQuery *) q->parts.items[0];
    if (sq->clauses.count == 0)
        return NULL;
    last = sq->clauses.items[sq->clauses.count - 1];

    if (last->tag == CYP_AST_RETURN)
    {
        CypherAstReturn *r = (CypherAstReturn *) last;
        int         pass;

        if (r->return_star || r->items.count == 0)
            return NULL;
        names = palloc(r->items.count * sizeof(char *));
        for (pass = 0; pass < (aggregate_layout ? 2 : 1); pass++)
            for (i = 0; i < r->items.count; i++)
            {
                CypherAstReturnItem *ri =
                    (CypherAstReturnItem *) r->items.items[i];

                if (aggregate_layout &&
                    (ri->expr != NULL && expr_is_aggregate(ri->expr)) != (pass == 1))
                    continue;
                names[n++] = cypher_return_item_column(ri, aggregate_layout);
            }
        *count = n;
        return names;
    }

    if (last->tag == CYP_AST_CALL)
    {
        CypherAstCall *c = (CypherAstCall *) last;

        if (c->yield_count == 0)
            return NULL;
        names = palloc(c->yield_count * sizeof(char *));
        for (i = 0; i < c->yield_count; i++)
            names[i] = pstrdup((c->yield_aliases && c->yield_aliases[i])
                               ? c->yield_aliases[i] : c->yield_items[i]);
        *count = c->yield_count;
        return names;
    }
    return NULL;
}

static CypherPlanNode *
plan_foreach(CypherPlanner *p, CypherAstForeach *fe, CypherPlanNode *input)
{
    CypherPlanForeach *pf;
    CypherPlanNode *chain;
    bool       *bound_before = NULL;
    int         bound_count = p->vars->count;
    int i;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    /* What FOREACH binds stays inside it: its variable and every name its
     * clauses bind are unbound again after it, as they were before it, so
     * a later clause that names one binds it afresh.  The analyzer keeps
     * them out of scope (RETURN *, WITH *); this is the planner's side. */
    if (p->var_bound != NULL && bound_count > 0)
    {
        bound_before = palloc(bound_count * sizeof(bool));
        memcpy(bound_before, p->var_bound, bound_count * sizeof(bool));
    }

    pf = MAKE_PLAN(CypherPlanForeach, CYP_PLAN_FOREACH);
    pf->list_expr = make_expr_plan(p, fe->list_expr);
    pf->variable = pstrdup(fe->variable);
    pf->var_slot = cypher_var_table_lookup(p->vars, fe->variable);
    pf->base.child = input;

    /* Mark FOREACH variable as bound */
    if (pf->var_slot >= 0 && p->var_bound != NULL)
        p->var_bound[pf->var_slot] = true;

    /* Track that subsequent MATCH planning is inside a FOREACH so the
     * inline-prop outer-ref peel doesn't fire on foreach-iteration
     * variables (the SQL emitter already binds them via
     * ctx->foreach_feed_rs at exec time). */
    p->foreach_depth++;

    /*
     * Plan inner clauses as a chained pipeline.  An anchor node
     * (CYP_PLAN_FOREACH_INPUT) provides the foreach feed row as input.
     * When MATCH appears, the anchor causes a Cartesian product that
     * carries the FOREACH variable into scan result rows, making it
     * available to WHERE filters (e.g. WHERE n.name = x).
     *
     * Write-only clauses (CREATE, SET, etc.) receive the feed row
     * through the anchor too.
     */
    chain = make_plan_node(CYP_PLAN_FOREACH_INPUT, sizeof(CypherPlanNode));
    chain->child = NULL;  /* picks up foreach_feed_rs at execution time */

    for (i = 0; i < fe->clauses.count; i++)
    {
        CypherAstNode *clause = fe->clauses.items[i];

        switch (clause->tag)
        {
            case CYP_AST_MATCH:
                chain = plan_match(p, (CypherAstMatch *) clause, chain);
                break;
            case CYP_AST_CREATE:
                chain = plan_create(p, (CypherAstCreate *) clause, chain);
                break;
            case CYP_AST_SET:
                chain = plan_set(p, (CypherAstSet *) clause, chain);
                break;
            case CYP_AST_DELETE:
                chain = plan_delete(p, (CypherAstDelete *) clause, chain);
                break;
            case CYP_AST_REMOVE:
                chain = plan_remove(p, (CypherAstRemove *) clause, chain);
                break;
            case CYP_AST_MERGE:
                chain = plan_merge(p, (CypherAstMerge *) clause, chain);
                break;
            case CYP_AST_FOREACH:
                chain = plan_foreach(p, (CypherAstForeach *) clause, chain);
                break;
            case CYP_AST_WITH:
                chain = plan_with(p, (CypherAstReturn *) clause, chain);
                break;
            case CYP_AST_LET:
                chain = plan_let(p, (CypherAstReturn *) clause, chain);
                break;
            case CYP_AST_UNWIND:
                chain = plan_unwind(p, (CypherAstUnwind *) clause, chain);
                break;
            default:
                planner_error(p,
                    "Only MATCH, CREATE, SET, DELETE, MERGE, REMOVE, FOREACH, "
                    "WITH, LET, and UNWIND are allowed inside FOREACH");
                p->foreach_depth--;
                return NULL;
        }

        if (p->had_error)
        {
            p->foreach_depth--;
            return NULL;
        }
    }

    /* Store the single chained plan */
    pf->update_count = 1;
    pf->update_plans = palloc(sizeof(CypherPlanNode *));
    pf->update_plans[0] = chain;

    if (p->var_bound != NULL)
    {
        for (i = 0; i < p->vars->count; i++)
            p->var_bound[i] = bound_before != NULL && i < bound_count &&
                bound_before[i];
    }

    p->foreach_depth--;
    return (CypherPlanNode *) pf;
}

/* ============================================================================
 * Single Query Planning
 * ============================================================================ */

/*
 * A query body with imported variables (a COLLECT, EXISTS or COUNT body, a
 * correlated CALL) runs over the row its caller feeds (foreach_feed_rs).
 * The body starts from an anchor that yields that row, so its first
 * clause, whatever it is, is planned as a continuation of the imports
 * (as `WITH x <body>` is): an UNWIND, a CALL, a WITH or a MATCH whose
 * start is not an import all see them.  A body without imports starts
 * from nothing, as a top-level query does.
 */
static CypherPlanNode *
plan_body_input(CypherPlanner *p)
{
    CypherPlanNode *anchor;

    if (p->import_count <= 0)
        return NULL;
    anchor = make_plan_node(CYP_PLAN_FOREACH_INPUT, sizeof(CypherPlanNode));
    anchor->child = NULL;       /* the feed, at execution time */
    return anchor;
}

/*
 * Where a procedure CALL may stand, as Neo4j 5 checks it.  A CALL that is
 * a query's only clause is standalone: it may omit YIELD or use YIELD *,
 * and answers the procedure's columns.  Anywhere else (after another
 * clause, before one, or as a subquery body over its imports) it is an
 * in-query call: it must name what it yields (a built-in procedure has
 * columns, so no YIELD is refused), YIELD * is refused, and the query may
 * not end with it.  A standalone call takes no WHERE.  Answers the CALL
 * that stands alone, or NULL.
 */
static CypherAstCall *
check_procedure_calls(CypherPlanner *p, CypherAstSingleQuery *sq)
{
    CypherAstCall *alone = NULL;
    int         n_clauses = 0;
    int         last = -1;
    int         i;

    for (i = 0; i < sq->clauses.count; i++)
    {
        if (sq->clauses.items[i]->tag == CYP_AST_USE_GRAPH)
            continue;
        n_clauses++;
        last = i;
    }
    for (i = 0; i < sq->clauses.count; i++)
    {
        CypherAstCall *c;
        CypherAstNode *next = (i + 1 < sq->clauses.count)
            ? sq->clauses.items[i + 1] : NULL;

        if (sq->clauses.items[i]->tag != CYP_AST_CALL)
            continue;
        c = (CypherAstCall *) sq->clauses.items[i];
        if (p->import_count <= 0 && n_clauses == 1)
        {
            alone = c;
            continue;
        }
        if (p->import_count <= 0 && n_clauses == 2 && i + 1 == last &&
            next != NULL && next->tag == CYP_AST_WITH &&
            ((CypherAstReturn *) next)->return_star &&
            ((CypherAstReturn *) next)->where != NULL &&
            ((CypherAstReturn *) next)->items.count == 0)
        {
            planner_error(p, "SyntaxError: Cannot use standalone call with "
                             "WHERE (instead use: `CALL ... WITH * WHERE ... "
                             "RETURN *`)");
            return NULL;
        }
        if (c->yield_star)
        {
            planner_error(p, "SyntaxError: Cannot use `YIELD *` outside "
                             "standalone call");
            return NULL;
        }
        if (c->yield_count == 0 && cypher_builtin_procedure(c->procedure_name))
        {
            planner_error(p, "SyntaxError: Procedure call inside a query does "
                             "not support naming results implicitly (name "
                             "explicitly using `YIELD` instead)");
            return NULL;
        }
        if (i == last && c->yield_count > 0)
        {
            planner_error(p, "SyntaxError: Query cannot conclude with CALL "
                             "together with YIELD");
            return NULL;
        }
    }
    return alone;
}

/* A standalone CALL ... YIELD answers the names it yields, one column
 * each, as a RETURN of those names would. */
static CypherPlanNode *
plan_standalone_yield(CypherPlanner *p, CypherAstCall *c, CypherPlanNode *input)
{
    CypherAstReturn *ret;
    CypherPlanNode *plan;
    CypherPlanNode *walk;
    int         i;

    ret = MAKE_AST(CypherAstReturn, CYP_AST_RETURN, c->base.line, c->base.column);
    cypher_ast_list_init(&ret->items);
    cypher_ast_list_init(&ret->sort_items);
    for (i = 0; i < c->yield_count; i++)
    {
        const char *name = (c->yield_aliases && c->yield_aliases[i])
            ? c->yield_aliases[i] : c->yield_items[i];
        CypherAstReturnItem *ri;
        CypherAstIdent *id;

        ri = MAKE_AST(CypherAstReturnItem, CYP_AST_RETURN_ITEM,
                      c->base.line, c->base.column);
        id = MAKE_AST(CypherAstIdent, CYP_AST_IDENT, c->base.line, c->base.column);
        id->name = pstrdup(name);
        ri->expr = (CypherAstNode *) id;
        ri->alias = pstrdup(name);
        cypher_ast_list_append(&ret->items, (CypherAstNode *) ri);
    }
    plan = plan_return(p, ret, input);
    for (walk = plan; walk != NULL; walk = walk->child)
        if (walk->tag == CYP_PLAN_PROJECT)
        {
            ((CypherPlanProject *) walk)->is_final_return = true;
            break;
        }
    return plan;
}

static CypherPlanNode *
plan_single_query(CypherPlanner *p, CypherAstSingleQuery *sq)
{
    CypherPlanNode *current = plan_body_input(p);
    CypherPlanUseGraph *deferred_use = NULL;  /* USE clause deferred to wrap final plan */
    CypherAstCall *standalone_call;
    int i;

    standalone_call = check_procedure_calls(p, sq);
    if (p->had_error)
        return NULL;

    for (i = 0; i < sq->clauses.count; i++)
    {
        CypherAstNode *clause = sq->clauses.items[i];

        if (p->had_error)
            return NULL;

        switch (clause->tag)
        {
            case CYP_AST_MATCH:
                current = plan_match(p, (CypherAstMatch *) clause, current);
                break;

            case CYP_AST_RETURN:
                current = plan_return(p, (CypherAstReturn *) clause, current);
                /* Mark the Project node introduced by THIS RETURN as final
                 * (so its dual-write to var_table slots is skipped — the
                 * sequential slots ARE the output).
                 *
                 * Only descend through pagination/sort wrappers that
                 * plan_return itself stacks on top of its Project.  Stop
                 * at anything else — in particular, do not descend through
                 * Aggregate (which has no Project above it; the Aggregate
                 * IS the final operator) into an upstream WITH Project,
                 * or that Project's dual-writes get suppressed and its
                 * aliases come back null. */
                if (current)
                {
                    CypherPlanNode *walk_proj = current;
                    while (walk_proj)
                    {
                        if (walk_proj->tag == CYP_PLAN_PROJECT)
                        {
                            ((CypherPlanProject *) walk_proj)->is_final_return = true;
                            break;
                        }
                        if (walk_proj->tag != CYP_PLAN_SORT &&
                            walk_proj->tag != CYP_PLAN_DISTINCT &&
                            walk_proj->tag != CYP_PLAN_SKIP &&
                            walk_proj->tag != CYP_PLAN_LIMIT)
                            break;
                        walk_proj = walk_proj->child;
                    }
                }
                break;

            case CYP_AST_FINISH:
                /*
                 * FINISH: execute side effects but produce no result rows.
                 * No projection node — plan_has_projection() returns false,
                 * so the query engine outputs only mutation counters.
                 */
                break;

            case CYP_AST_WHEN_ELSE:
            {
                /*
                 * WHEN condition THEN { query } ELSE { query } END
                 * Evaluate condition per row, dispatch to THEN or ELSE branch.
                 */
                CypherAstWhenElse *we = (CypherAstWhenElse *) clause;
                CypherPlanWhenElse *plan_we;
                CypherPlanNode *then_plan;
                CypherPlanNode *else_plan = NULL;
                CypherVarTable saved_vars;
                int            saved_count;
                char *inner_err = NULL;

                /* Extract RETURN aliases from THEN branch */
                int return_alias_count = 0;
                int return_alias_cap = 8;
                char **return_alias_names = palloc(return_alias_cap * sizeof(char *));

                plan_we = (CypherPlanWhenElse *)
                    palloc0(sizeof(CypherPlanWhenElse));
                plan_we->base.tag = CYP_PLAN_WHEN_ELSE;
                plan_we->base.child = current;
                plan_we->base.estimated_rows = -1;

                /* Compile condition */
                plan_we->condition = make_expr_plan(p, we->condition);

                /* Extract RETURN aliases from THEN branch for column mapping */
                {
                    CypherAstNode *inner_ast = we->then_query;
                    CypherAstSingleQuery *inner_sq = NULL;
                    int ci;

                    if (inner_ast && inner_ast->tag == CYP_AST_QUERY)
                    {
                        CypherAstQuery *qw = (CypherAstQuery *) inner_ast;
                        if (qw->parts.count > 0)
                            inner_sq = (CypherAstSingleQuery *) qw->parts.items[0];
                    }
                    else if (inner_ast && inner_ast->tag == CYP_AST_SINGLE_QUERY)
                    {
                        inner_sq = (CypherAstSingleQuery *) inner_ast;
                    }

                    if (inner_sq)
                    {
                        for (ci = 0; ci < inner_sq->clauses.count; ci++)
                        {
                            CypherAstNode *ic = inner_sq->clauses.items[ci];
                            if (ic->tag == CYP_AST_RETURN)
                            {
                                CypherAstReturn *ret = (CypherAstReturn *) ic;
                                int ri;
                                for (ri = 0; ri < ret->items.count; ri++)
                                {
                                    CypherAstReturnItem *item =
                                        (CypherAstReturnItem *) ret->items.items[ri];
                                    const char *alias = item->alias;
                                    if (alias == NULL && item->expr &&
                                        item->expr->tag == CYP_AST_IDENT)
                                        alias = ((CypherAstIdent *) item->expr)->name;
                                    if (alias)
                                    {
                                        if (return_alias_count >= return_alias_cap)
                                        {
                                            if (return_alias_cap > INT_MAX / 2)
                                                ereport(ERROR,
                                                        (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                                         errmsg("too many RETURN aliases")));
                                            return_alias_cap *= 2;
                                            return_alias_names = repalloc(return_alias_names,
                                                return_alias_cap * sizeof(char *));
                                        }
                                        return_alias_names[return_alias_count++] = pstrdup(alias);
                                    }
                                }
                            }
                        }
                    }
                }

                /* Plan THEN branch and capture inner var table */
                cypher_var_table_move(&saved_vars, &g_plan_vars);
                saved_count = saved_vars.count;
                then_plan = cypher_plan_query(we->then_query, p->ctx, &inner_err);
                if (then_plan == NULL)
                {
                    cypher_var_table_move(&g_plan_vars, &saved_vars);
                    p->vars = &g_plan_vars;
                    planner_error(p, inner_err ? inner_err :
                                  "failed to plan WHEN THEN branch");
                    return NULL;
                }
                plan_we->then_plan = then_plan;

                /*
                 * Inner RETURN places values at sequential positions (0, 1, 2...)
                 * in the result rows (see exec_project's is_final_return path).
                 * Use positional mapping: RETURN alias k maps to inner slot k.
                 */

                /* Plan ELSE branch (cypher_plan_query starts its own table) */
                if (we->else_query)
                {
                    else_plan = cypher_plan_query(we->else_query, p->ctx, &inner_err);
                    if (else_plan == NULL)
                    {
                        cypher_var_table_move(&g_plan_vars, &saved_vars);
                        p->vars = &g_plan_vars;
                        planner_error(p, inner_err ? inner_err :
                                      "failed to plan WHEN ELSE branch");
                        return NULL;
                    }
                }
                plan_we->else_plan = else_plan;

                /* Restore outer variable table */
                cypher_var_table_move(&g_plan_vars, &saved_vars);
                p->vars = &g_plan_vars;

                /* Build return mapping — register RETURN aliases in outer scope */
                plan_we->return_count = return_alias_count;
                plan_we->return_aliases = palloc(return_alias_count * sizeof(char *));
                plan_we->return_slots = palloc(return_alias_count * sizeof(int));
                plan_we->return_inner_slots = palloc(return_alias_count * sizeof(int));
                {
                    int k;
                    for (k = 0; k < return_alias_count; k++)
                    {
                        int outer_slot;
                        plan_we->return_aliases[k] = return_alias_names[k];
                        plan_we->return_inner_slots[k] = k;  /* positional */

                        if (cypher_var_table_lookup(p->vars, return_alias_names[k]) < 0)
                            outer_slot = planner_var_add(p, return_alias_names[k], CYP_VAR_SCALAR);
                        else
                            outer_slot = cypher_var_table_lookup(p->vars,
                                             return_alias_names[k]);
                        plan_we->return_slots[k] = outer_slot;
                    }
                }

                /* Update var_bound */
                if (p->vars->count > 0)
                {
                    int k;
                    bool *new_bound = palloc0(p->vars->count * sizeof(bool));
                    if (p->var_bound)
                    {
                        memcpy(new_bound, p->var_bound,
                               (p->vars->count > saved_count
                                   ? saved_count : p->vars->count)
                               * sizeof(bool));
                        pfree(p->var_bound);
                    }
                    p->var_bound = new_bound;
                    p->var_bound_n = p->vars->count;
                    for (k = 0; k < return_alias_count; k++)
                    {
                        int slot = plan_we->return_slots[k];
                        if (slot >= 0 && slot < p->vars->count)
                            p->var_bound[slot] = true;
                    }
                }

                current = (CypherPlanNode *) plan_we;
                break;
            }

            case CYP_AST_WITH:
                current = plan_with(p, (CypherAstReturn *) clause, current);
                break;

            case CYP_AST_LET:
                current = plan_let(p, (CypherAstReturn *) clause, current);
                break;

            case CYP_AST_CREATE:
                current = plan_create(p, (CypherAstCreate *) clause, current);
                break;

            case CYP_AST_DELETE:
                current = plan_delete(p, (CypherAstDelete *) clause, current);
                break;

            case CYP_AST_SET:
                current = plan_set(p, (CypherAstSet *) clause, current);
                break;

            case CYP_AST_UNWIND:
                current = plan_unwind(p, (CypherAstUnwind *) clause, current);
                break;

            case CYP_AST_LOAD_CSV:
                current = plan_load_csv(p, (CypherAstLoadCsv *) clause, current);
                break;

            case CYP_AST_LOAD_JSONL:
                current = plan_load_jsonl(p, (CypherAstLoadJsonl *) clause, current);
                break;

            case CYP_AST_MERGE:
                current = plan_merge(p, (CypherAstMerge *) clause, current);
                break;

            case CYP_AST_REMOVE:
                current = plan_remove(p, (CypherAstRemove *) clause, current);
                break;

            case CYP_AST_CALL:
                current = plan_call(p, (CypherAstCall *) clause, current,
                                    (CypherAstCall *) clause != standalone_call);
                break;

            case CYP_AST_CALL_SUBQUERY:
            {
                /*
                 * CALL { inner_query }
                 * Supports both uncorrelated and correlated forms.
                 * Correlated: CALL { WITH a MATCH (a)-[:R]->(b) RETURN ... }
                 * The leading WITH imports outer variables into the inner scope.
                 */
                CypherAstCallSubquery *csq = (CypherAstCallSubquery *) clause;
                CypherPlanCallSubquery *plan_csq;
                CypherPlanNode *inner_plan;
                CypherVarTable saved_vars;
                int            saved_count;
                CypherVarTable *inner_vars;
                char *inner_err = NULL;
                int k;

                /* Arrays to collect RETURN aliases from the inner AST */
                int return_alias_count = 0;
                int return_alias_cap = 8;
                char **return_alias_names = palloc(return_alias_cap * sizeof(char *));

                /* Arrays for correlated import detection */
                int corr_import_count = 0;
                int corr_import_cap = 8;
                char **corr_import_names = palloc(corr_import_cap * sizeof(char *));
                int *corr_import_outer_slots = palloc(corr_import_cap * sizeof(int));
                CypherVarKind *corr_import_kinds = palloc(corr_import_cap * sizeof(CypherVarKind));

                plan_csq = (CypherPlanCallSubquery *)
                    palloc0(sizeof(CypherPlanCallSubquery));
                plan_csq->base.tag = CYP_PLAN_CALL_SUBQUERY;
                plan_csq->base.child = current;
                plan_csq->base.estimated_rows = -1;
                plan_csq->status_slot = -1;

                /* Navigate to inner SingleQuery */
                {
                    CypherAstNode *inner_ast = csq->inner_query;
                    CypherAstSingleQuery *inner_sq = NULL;

                    if (inner_ast && inner_ast->tag == CYP_AST_QUERY)
                    {
                        CypherAstQuery *qw = (CypherAstQuery *) inner_ast;
                        if (qw->parts.count > 0)
                            inner_sq = (CypherAstSingleQuery *) qw->parts.items[0];
                    }
                    else if (inner_ast && inner_ast->tag == CYP_AST_SINGLE_QUERY)
                    {
                        inner_sq = (CypherAstSingleQuery *) inner_ast;
                    }

                    /* A unit subquery: the body ends without RETURN, or
                     * with FINISH (a UNION's parts all return). */
                    plan_csq->unit = false;
                    if (inner_sq)
                    {
                        CypherAstNode *last = inner_sq->clauses.count > 0
                            ? inner_sq->clauses.items[inner_sq->clauses.count - 1] : NULL;

                        plan_csq->unit = last == NULL ||
                            last->tag != CYP_AST_RETURN ||
                            ((CypherAstReturn *) last)->is_finish;
                    }

                    if (inner_sq)
                    {
                        int ci;

                        /*
                         * Detect correlated form: if first clause is WITH,
                         * check each item — simple identifiers that reference
                         * outer variables are imports.
                         */
                        if (inner_sq->clauses.count > 0 &&
                            inner_sq->clauses.items[0]->tag == CYP_AST_WITH)
                        {
                            CypherAstReturn *with_clause =
                                (CypherAstReturn *) inner_sq->clauses.items[0];
                            int wi;

                            for (wi = 0; wi < with_clause->items.count; wi++)
                            {
                                CypherAstReturnItem *item =
                                    (CypherAstReturnItem *) with_clause->items.items[wi];
                                const char *var_name = NULL;

                                /* WITH a  or  WITH a AS a — simple ident reference */
                                if (item->expr && item->expr->tag == CYP_AST_IDENT)
                                    var_name = ((CypherAstIdent *) item->expr)->name;

                                if (var_name != NULL)
                                {
                                    int outer_slot = cypher_var_table_lookup(p->vars, var_name);

                                    if (outer_slot >= 0)
                                    {
                                        /* This is a correlated import */
                                        if (corr_import_count >= corr_import_cap)
                                        {
                                            if (corr_import_cap > INT_MAX / 2)
                                                ereport(ERROR,
                                                        (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                                         errmsg("too many correlated subquery imports")));
                                            corr_import_cap *= 2;
                                            corr_import_names = repalloc(corr_import_names,
                                                corr_import_cap * sizeof(char *));
                                            corr_import_outer_slots = repalloc(corr_import_outer_slots,
                                                corr_import_cap * sizeof(int));
                                            corr_import_kinds = repalloc(corr_import_kinds,
                                                corr_import_cap * sizeof(CypherVarKind));
                                        }
                                        corr_import_names[corr_import_count] = pstrdup(var_name);
                                        corr_import_outer_slots[corr_import_count] = outer_slot;
                                        corr_import_kinds[corr_import_count] =
                                            p->vars->entries[outer_slot].kind;
                                        corr_import_count++;
                                    }
                                }
                            }
                        }

                        /* Extract RETURN aliases */
                        for (ci = 0; ci < inner_sq->clauses.count; ci++)
                        {
                            CypherAstNode *ic = inner_sq->clauses.items[ci];
                            if (ic->tag == CYP_AST_RETURN)
                            {
                                CypherAstReturn *ret = (CypherAstReturn *) ic;
                                int ri;
                                for (ri = 0; ri < ret->items.count; ri++)
                                {
                                    CypherAstReturnItem *item =
                                        (CypherAstReturnItem *) ret->items.items[ri];
                                    const char *alias = item->alias;
                                    if (alias == NULL && item->expr &&
                                        item->expr->tag == CYP_AST_IDENT)
                                        alias = ((CypherAstIdent *) item->expr)->name;
                                    if (alias)
                                    {
                                        if (return_alias_count >= return_alias_cap)
                                        {
                                            if (return_alias_cap > INT_MAX / 2)
                                                ereport(ERROR,
                                                        (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                                         errmsg("too many RETURN aliases")));
                                            return_alias_cap *= 2;
                                            return_alias_names = repalloc(return_alias_names,
                                                return_alias_cap * sizeof(char *));
                                        }
                                        return_alias_names[return_alias_count++] = pstrdup(alias);
                                    }
                                }
                            }
                        }
                    }
                }

                /* Save outer variable table (cypher_plan_query will reset it) */
                cypher_var_table_move(&saved_vars, &g_plan_vars);
                saved_count = saved_vars.count;

                /*
                 * For correlated CALL {}, set import context so cypher_plan_query
                 * pre-seeds the inner var table with imported outer variables.
                 */
                if (corr_import_count > 0)
                {
                    CypherVarTable *import_ctx = palloc0(sizeof(CypherVarTable));
                    cypher_var_table_init(import_ctx);
                    for (k = 0; k < corr_import_count; k++)
                    {
                        cypher_var_table_add(import_ctx,
                                             corr_import_names[k],
                                             corr_import_kinds[k]);
                    }
                    g_import_context = import_ctx;
                }

                /* Plan inner query — this resets g_plan_vars */
                inner_plan = cypher_plan_query(csq->inner_query, p->ctx, &inner_err);
                if (inner_plan == NULL)
                {
                    cypher_var_table_move(&g_plan_vars, &saved_vars);
                    p->vars = &g_plan_vars;
                    g_import_context = NULL;
                    g_import_count = 0;
                    planner_error(p, inner_err ? inner_err : "failed to plan CALL subquery");
                    return NULL;
                }
                plan_csq->inner_plan = inner_plan;

                /* Capture inner var table: the plan node owns it now */
                cypher_var_table_move(&plan_csq->inner_vars,
                                      cypher_plan_get_vars());
                inner_vars = &plan_csq->inner_vars;

                /*
                 * Build import mapping: record outer→inner slot pairs so the
                 * executor can inject outer values into the inner feed row.
                 */
                plan_csq->import_count = corr_import_count;
                if (corr_import_count > 0)
                {
                    plan_csq->import_vars = palloc(corr_import_count * sizeof(char *));
                    plan_csq->import_outer_slots = palloc(corr_import_count * sizeof(int));
                    plan_csq->import_inner_slots = palloc(corr_import_count * sizeof(int));

                    for (k = 0; k < corr_import_count; k++)
                    {
                        plan_csq->import_vars[k] = corr_import_names[k];
                        plan_csq->import_outer_slots[k] = corr_import_outer_slots[k];
                        plan_csq->import_inner_slots[k] =
                            cypher_var_table_lookup(inner_vars, corr_import_names[k]);
                    }
                }
                else
                {
                    plan_csq->import_vars = NULL;
                    plan_csq->import_outer_slots = NULL;
                    plan_csq->import_inner_slots = NULL;
                }

                /* Build return mapping from RETURN aliases */
                plan_csq->return_count = return_alias_count;
                plan_csq->return_aliases = palloc(return_alias_count * sizeof(char *));
                plan_csq->return_slots = palloc(return_alias_count * sizeof(int));
                plan_csq->return_inner_slots = palloc(return_alias_count * sizeof(int));
                for (k = 0; k < return_alias_count; k++)
                {
                    plan_csq->return_aliases[k] = return_alias_names[k];
                    plan_csq->return_inner_slots[k] = cypher_var_table_lookup(inner_vars,
                                                                         return_alias_names[k]);
                    plan_csq->return_slots[k] = plan_csq->return_inner_slots[k];
                }

                /* Restore outer variable table */
                cypher_var_table_move(&g_plan_vars, &saved_vars);
                p->vars = &g_plan_vars;

                /* Import RETURN aliases into outer scope */
                for (k = 0; k < plan_csq->return_count; k++)
                {
                    const char *alias = plan_csq->return_aliases[k];
                    int outer_slot;

                    if (cypher_var_table_lookup(p->vars, alias) < 0)
                        outer_slot = planner_var_add(p, alias, CYP_VAR_SCALAR);
                    else
                        outer_slot = cypher_var_table_lookup(p->vars, alias);
                    plan_csq->return_slots[k] = outer_slot;
                }

                /* REPORT STATUS AS s: the status map's slot in the outer
                 * scope. */
                plan_csq->status_slot = -1;
                if (csq->status_var != NULL)
                {
                    plan_csq->status_slot = cypher_var_table_lookup(p->vars, csq->status_var);
                    if (plan_csq->status_slot < 0)
                        plan_csq->status_slot =
                            planner_var_add(p, csq->status_var, CYP_VAR_SCALAR);
                }

                /* Update var_bound array for the new slots */
                if (p->vars->count > 0)
                {
                    bool *new_bound = palloc0(p->vars->count * sizeof(bool));
                    if (p->var_bound)
                    {
                        memcpy(new_bound, p->var_bound,
                               (p->vars->count > saved_count ? saved_count : p->vars->count) * sizeof(bool));
                        pfree(p->var_bound);
                    }
                    p->var_bound = new_bound;
                    p->var_bound_n = p->vars->count;
                    for (k = 0; k < plan_csq->return_count; k++)
                    {
                        int slot = plan_csq->return_slots[k];
                        if (slot >= 0 && slot < p->vars->count)
                            p->var_bound[slot] = true;
                    }
                    if (plan_csq->status_slot >= 0 && plan_csq->status_slot < p->vars->count)
                        p->var_bound[plan_csq->status_slot] = true;
                }

                /* Pass through OPTIONAL and IN TRANSACTIONS fields */
                plan_csq->optional = csq->optional;
                plan_csq->in_transactions = csq->in_transactions;
                plan_csq->batch_size = csq->batch_size;
                plan_csq->on_error = csq->on_error;
                plan_csq->report_status = csq->report_status;

                current = (CypherPlanNode *) plan_csq;
                break;
            }

            case CYP_AST_FOREACH:
                current = plan_foreach(p, (CypherAstForeach *) clause, current);
                break;

            case CYP_AST_CREATE_CONSTRAINT:
            {
                CypherAstCreateConstraint *ast_cc =
                    (CypherAstCreateConstraint *) clause;
                CypherPlanCreateConstraint *pcc =
                    MAKE_PLAN(CypherPlanCreateConstraint,
                              CYP_PLAN_CREATE_CONSTRAINT);
                pcc->base.child = current;
                pcc->constraint_name = ast_cc->constraint_name;
                pcc->label = ast_cc->label;
                pcc->is_edge = ast_cc->is_edge;
                pcc->kind = ast_cc->kind;
                pcc->properties = ast_cc->properties;
                pcc->property_count = ast_cc->property_count;
                pcc->type_name = ast_cc->type_name;
                pcc->if_not_exists = ast_cc->if_not_exists;
                current = (CypherPlanNode *) pcc;
                break;
            }

            case CYP_AST_DROP_CONSTRAINT:
            {
                CypherAstDropConstraint *ast_dc =
                    (CypherAstDropConstraint *) clause;
                CypherPlanDropConstraint *pdc =
                    MAKE_PLAN(CypherPlanDropConstraint,
                              CYP_PLAN_DROP_CONSTRAINT);
                pdc->base.child = current;
                pdc->constraint_name = ast_dc->constraint_name;
                pdc->if_exists = ast_dc->if_exists;
                current = (CypherPlanNode *) pdc;
                break;
            }

            case CYP_AST_SHOW_CONSTRAINTS:
            {
                CypherPlanShowConstraints *psc =
                    MAKE_PLAN(CypherPlanShowConstraints,
                              CYP_PLAN_SHOW_CONSTRAINTS);
                psc->base.child = current;
                current = (CypherPlanNode *) psc;
                break;
            }

            case CYP_AST_SHOW_TRANSACTIONS:
            {
                CypherPlanShowTransactions *pst =
                    MAKE_PLAN(CypherPlanShowTransactions,
                              CYP_PLAN_SHOW_TRANSACTIONS);
                pst->base.child = current;
                current = (CypherPlanNode *) pst;
                break;
            }

            case CYP_AST_TERMINATE_TRANSACTIONS:
            {
                CypherAstTerminateTransactions *ast_tt =
                    (CypherAstTerminateTransactions *) clause;
                CypherPlanTerminateTransactions *ptt =
                    MAKE_PLAN(CypherPlanTerminateTransactions,
                              CYP_PLAN_TERMINATE_TRANSACTIONS);
                ptt->base.child = current;
                ptt->n_ids = ast_tt->tx_ids.count;
                ptt->id_text = palloc0(sizeof(char *) * ptt->n_ids);
                ptt->id_param = palloc0(sizeof(char *) * ptt->n_ids);
                /* The ids as written; the executor reads each one, and a
                 * parameter's value, as a process id or refuses it. */
                for (int j = 0; j < ptt->n_ids; j++)
                {
                    CypherAstNode *id_node = ast_tt->tx_ids.items[j];

                    if (id_node->tag == CYP_AST_LITERAL_INT)
                        ptt->id_text[j] = psprintf(INT64_FORMAT,
                                                   ((CypherAstLiteralInt *) id_node)->value);
                    else if (id_node->tag == CYP_AST_LITERAL_STRING)
                        ptt->id_text[j] = pstrdup(((CypherAstLiteralString *) id_node)->value);
                    else
                        ptt->id_param[j] = pstrdup(((CypherAstParam *) id_node)->name);
                }
                current = (CypherPlanNode *) ptt;
                break;
            }

            case CYP_AST_CREATE_INDEX:
            {
                CypherAstCreateIndex *ast_ci = (CypherAstCreateIndex *) clause;
                CypherPlanCreateIndex *pci =
                    MAKE_PLAN(CypherPlanCreateIndex, CYP_PLAN_CREATE_INDEX);
                pci->base.child = current;
                pci->index_name = ast_ci->index_name;
                pci->label = ast_ci->label;
                pci->property_name = ast_ci->property_name;
                pci->if_not_exists = ast_ci->if_not_exists;
                pci->index_type = ast_ci->index_type;
                current = (CypherPlanNode *) pci;
                break;
            }

            case CYP_AST_DROP_INDEX:
            {
                CypherAstDropIndex *ast_di = (CypherAstDropIndex *) clause;
                CypherPlanDropIndex *pdi =
                    MAKE_PLAN(CypherPlanDropIndex, CYP_PLAN_DROP_INDEX);
                pdi->base.child = current;
                pdi->index_name = ast_di->index_name;
                pdi->if_exists = ast_di->if_exists;
                current = (CypherPlanNode *) pdi;
                break;
            }

            case CYP_AST_SHOW_INDEXES:
            {
                CypherPlanShowIndexes *psi =
                    MAKE_PLAN(CypherPlanShowIndexes, CYP_PLAN_SHOW_INDEXES);
                psi->base.child = current;
                current = (CypherPlanNode *) psi;
                break;
            }

            case CYP_AST_SHOW_FUNCTIONS:
            {
                CypherPlanShowFunctions *psf =
                    MAKE_PLAN(CypherPlanShowFunctions, CYP_PLAN_SHOW_FUNCTIONS);
                psf->base.child = current;
                current = (CypherPlanNode *) psf;
                break;
            }

            case CYP_AST_SHOW_PROCEDURES:
            {
                CypherPlanShowProcedures *psp =
                    MAKE_PLAN(CypherPlanShowProcedures, CYP_PLAN_SHOW_PROCEDURES);
                psp->base.child = current;
                current = (CypherPlanNode *) psp;
                break;
            }

            case CYP_AST_SHOW_SETTINGS:
            {
                CypherPlanShowSettings *pss =
                    MAKE_PLAN(CypherPlanShowSettings, CYP_PLAN_SHOW_SETTINGS);
                pss->base.child = current;
                current = (CypherPlanNode *) pss;
                break;
            }

            case CYP_AST_CREATE_DATABASE:
            {
                CypherAstCreateDatabase *ast_cd = (CypherAstCreateDatabase *) clause;
                CypherPlanCreateDatabase *pcd =
                    MAKE_PLAN(CypherPlanCreateDatabase, CYP_PLAN_CREATE_DATABASE);
                pcd->db_name = ast_cd->db_name;
                pcd->if_not_exists = ast_cd->if_not_exists;
                pcd->base.child = current;
                current = (CypherPlanNode *) pcd;
                break;
            }

            case CYP_AST_DROP_DATABASE:
            {
                CypherAstDropDatabase *ast_dd = (CypherAstDropDatabase *) clause;
                CypherPlanDropDatabase *pdd =
                    MAKE_PLAN(CypherPlanDropDatabase, CYP_PLAN_DROP_DATABASE);
                pdd->db_name = ast_dd->db_name;
                pdd->if_exists = ast_dd->if_exists;
                pdd->base.child = current;
                current = (CypherPlanNode *) pdd;
                break;
            }

            case CYP_AST_SHOW_DATABASES:
            {
                CypherPlanShowDatabases *psd =
                    MAKE_PLAN(CypherPlanShowDatabases, CYP_PLAN_SHOW_DATABASES);
                psd->base.child = current;
                current = (CypherPlanNode *) psd;
                break;
            }

            case CYP_AST_CREATE_PROCEDURE:
            {
                CypherAstCreateProcedure *ast_cp =
                    (CypherAstCreateProcedure *) clause;
                CypherPlanCreateProcedure *pcp =
                    MAKE_PLAN(CypherPlanCreateProcedure,
                              CYP_PLAN_CREATE_PROCEDURE);
                pcp->procedure_name = ast_cp->procedure_name;
                pcp->arg_names = ast_cp->arg_names;
                pcp->arg_types = ast_cp->arg_types;
                pcp->arg_nullable = ast_cp->arg_nullable;
                pcp->arg_count = ast_cp->arg_count;
                pcp->yield_names = ast_cp->yield_names;
                pcp->yield_types = ast_cp->yield_types;
                pcp->yield_nullable = ast_cp->yield_nullable;
                pcp->yield_count = ast_cp->yield_count;
                pcp->base.child = current;
                current = (CypherPlanNode *) pcp;
                break;
            }

            case CYP_AST_DROP_PROCEDURE:
            {
                CypherAstDropProcedure *ast_dp =
                    (CypherAstDropProcedure *) clause;
                CypherPlanDropProcedure *pdp =
                    MAKE_PLAN(CypherPlanDropProcedure,
                              CYP_PLAN_DROP_PROCEDURE);
                pdp->procedure_name = ast_dp->procedure_name;
                pdp->if_exists = ast_dp->if_exists;
                pdp->base.child = current;
                current = (CypherPlanNode *) pdp;
                break;
            }

            case CYP_AST_ANALYZE_GRAPH:
            {
                CypherPlanAnalyzeGraph *pag =
                    MAKE_PLAN(CypherPlanAnalyzeGraph,
                              CYP_PLAN_ANALYZE_GRAPH);
                pag->base.child = current;
                current = (CypherPlanNode *) pag;
                break;
            }

            case CYP_AST_USE_GRAPH:
            {
                /*
                 * Standalone USE clause: defer wrapping until the full plan
                 * is built so that all subsequent clauses (MATCH, RETURN, etc.)
                 * run under the new graph context.  USE_GRAPH must be the
                 * outermost node: it sets the graph and then runs its
                 * child, the rest of the plan, under it.
                 */
                CypherAstUseGraph *ug = (CypherAstUseGraph *) clause;
                CypherPlanUseGraph *pug =
                    MAKE_PLAN(CypherPlanUseGraph, CYP_PLAN_USE_GRAPH);
                pug->graph_name = pstrdup(ug->graph_name);
                pug->restore_after = false;  /* standalone USE: permanent switch */
                deferred_use = pug;
                /* Don't modify current — later clauses chain normally */
                break;
            }

            default:
                planner_error(p, "Unsupported clause in planner");
                return NULL;
        }
    }

    if (standalone_call != NULL && standalone_call->yield_count > 0 &&
        current != NULL && !p->had_error)
        current = plan_standalone_yield(p, standalone_call, current);

    /* Wrap in deferred USE_GRAPH if present — must be outermost so it
     * sets ctx->graph_id before its child runs any scan or traversal. */
    if (deferred_use && current)
    {
        deferred_use->base.child = current;
        current = (CypherPlanNode *) deferred_use;
    }

    return current;
}

/* ============================================================================
 * Post-Planning Optimization
 *
 * Walk the plan tree and apply optimizations:
 * 1. LIMIT pushdown: when Limit → [Skip] → Project/Aggregate → ScanNodes
 *    with no intervening Filter, push limit hint to ScanNodes for SQL LIMIT.
 * 2. Cardinality estimation: set estimated_rows on scan/expand nodes.
 * ============================================================================ */

/* ============================================================================
 * Cardinality Estimation
 *
 * Walks the plan tree bottom-up, setting estimated_rows based on pg_class
 * statistics. Uses a short-lived SPI connection to query catalog stats.
 *
 * Compound selectivity — count leaf conditions in ANDed
 * WHERE trees and apply 0.33^min(N,4) instead of flat 0.33. This prevents
 * the optimizer from overestimating result sets when multiple selective
 * property filters are pushed down into the same scan.
 * ============================================================================ */

/* Count the number of leaf predicate conditions in an AND tree.
 * For a single condition returns 1, for AND(a, AND(b, c)) returns 3, etc.
 * Used to improve selectivity estimates for compound WHERE clauses. */
static int
count_and_predicates(CypherAstNode *expr)
{
    CypherAstBinaryOp *bop;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL)
        return 0;

    if (expr->tag == CYP_AST_BINARY_OP)
    {
        bop = (CypherAstBinaryOp *) expr;

        if (bop->op == CYP_OP_AND)
            return count_and_predicates(bop->left) +
                   count_and_predicates(bop->right);
    }

    /* Non-AND node = single predicate leaf */
    return 1;
}

/* Per-label/edge-type/triple count hash entry — stores an exact count
 * sourced from the count store (pdb_label_counts / pdb_edge_type_counts /
 * pdb_triple_counts).  Used by the cardinality estimator to skip the
 * uniform-distribution assumption inherent in "node_count /
 * distinct_labels". */
#define COUNT_KEY_LEN  192  /* enough for "src\x1Frel\x1Fdst" with 64-byte segments */

typedef struct CountKeyEntry
{
    char    key[COUNT_KEY_LEN];
    int64   count;
} CountKeyEntry;

typedef struct CardinalityStats
{
    double  node_count;       /* reltuples for pdb_nodes */
    double  edge_count;       /* reltuples for pdb_edges */
    double  avg_degree;       /* edge_count / node_count */
    int     distinct_labels;  /* approximate distinct node_type count */
    int     distinct_edge_types; /* approximate distinct edge_type count */
    bool    loaded;           /* stats have been loaded from catalog */
    MemoryContext cxt;        /* the count tables' parent: the planner's
                               * context, never the SPI connection's */

    /* Count-store-backed exact counts.  When count_store_loaded is true,
     * estimate_node() prefers these over the divide-by-distinct fallback.
     * When false (count store empty, table missing, or feature disabled
     * via GUC) the uniform estimates are used. */
    HTAB    *label_counts;       /* CountKeyEntry, key = label */
    HTAB    *edge_type_counts;   /* CountKeyEntry, key = edge_type */
    HTAB    *triple_counts;      /* CountKeyEntry, key = src\x1Frel\x1Fdst */
    bool    count_store_loaded;
} CardinalityStats;

/* Exact counts from the count store, inside load_cardinality_stats' SPI
 * connection.  Failures (missing tables, empty tables) leave
 * count_store_loaded false, and the uniform fallback applies. */
static void
load_count_store_stats(CardinalityStats *stats)
{
    int     ret;
    bool    any_loaded = false;
    HASHCTL ctl;

    MemSet(&ctl, 0, sizeof(ctl));
    ctl.keysize   = COUNT_KEY_LEN;
    ctl.entrysize = sizeof(CountKeyEntry);
    ctl.hcxt      = stats->cxt;

    ret = SPI_execute(
        psprintf("SELECT label, count FROM %s WHERE count > 0",
                 pdb_ext_qualified("pdb_label_count_estimates")),
        true, 0);
    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        int j;
        stats->label_counts = hash_create("PlannerLabelCounts",
                                           (int) SPI_processed + 16,
                                           &ctl, HASH_ELEM | HASH_STRINGS | HASH_CONTEXT);
        for (j = 0; j < (int) SPI_processed; j++)
        {
            bool n1, n2;
            Datum lbl_d = SPI_getbinval(SPI_tuptable->vals[j],
                                         SPI_tuptable->tupdesc, 1, &n1);
            Datum cnt_d = SPI_getbinval(SPI_tuptable->vals[j],
                                         SPI_tuptable->tupdesc, 2, &n2);
            if (!n1 && !n2)
            {
                char *lbl = TextDatumGetCString(lbl_d);
                bool found;
                CountKeyEntry *e;
                char k[COUNT_KEY_LEN];
                strncpy(k, lbl, COUNT_KEY_LEN - 1);
                k[COUNT_KEY_LEN - 1] = '\0';
                e = hash_search(stats->label_counts, k, HASH_ENTER, &found);
                e->count = DatumGetInt64(cnt_d);
                pfree(lbl);
            }
        }
        any_loaded = true;
    }

    ret = SPI_execute(
        psprintf("SELECT edge_type, count FROM %s WHERE count > 0",
                 pdb_ext_qualified("pdb_edge_type_counts")),
        true, 0);
    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        int j;
        stats->edge_type_counts = hash_create("PlannerEdgeTypeCounts",
                                               (int) SPI_processed + 16,
                                               &ctl, HASH_ELEM | HASH_STRINGS | HASH_CONTEXT);
        for (j = 0; j < (int) SPI_processed; j++)
        {
            bool n1, n2;
            Datum et_d = SPI_getbinval(SPI_tuptable->vals[j],
                                        SPI_tuptable->tupdesc, 1, &n1);
            Datum cnt_d = SPI_getbinval(SPI_tuptable->vals[j],
                                         SPI_tuptable->tupdesc, 2, &n2);
            if (!n1 && !n2)
            {
                char *et = TextDatumGetCString(et_d);
                bool found;
                CountKeyEntry *e;
                char k[COUNT_KEY_LEN];
                strncpy(k, et, COUNT_KEY_LEN - 1);
                k[COUNT_KEY_LEN - 1] = '\0';
                e = hash_search(stats->edge_type_counts, k, HASH_ENTER, &found);
                e->count = DatumGetInt64(cnt_d);
                pfree(et);
            }
        }
        any_loaded = true;
    }

    ret = SPI_execute(
        psprintf("SELECT src_label, rel_type, dst_label, count "
                 "FROM %s WHERE count > 0",
                 pdb_ext_qualified("pdb_triple_counts")),
        true, 0);
    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        int j;
        stats->triple_counts = hash_create("PlannerTripleCounts",
                                            (int) SPI_processed + 16,
                                            &ctl, HASH_ELEM | HASH_STRINGS | HASH_CONTEXT);
        for (j = 0; j < (int) SPI_processed; j++)
        {
            bool n1, n2, n3, n4;
            Datum src_d = SPI_getbinval(SPI_tuptable->vals[j],
                                         SPI_tuptable->tupdesc, 1, &n1);
            Datum rel_d = SPI_getbinval(SPI_tuptable->vals[j],
                                         SPI_tuptable->tupdesc, 2, &n2);
            Datum dst_d = SPI_getbinval(SPI_tuptable->vals[j],
                                         SPI_tuptable->tupdesc, 3, &n3);
            Datum cnt_d = SPI_getbinval(SPI_tuptable->vals[j],
                                         SPI_tuptable->tupdesc, 4, &n4);
            if (!n1 && !n2 && !n3 && !n4)
            {
                char *src = TextDatumGetCString(src_d);
                char *rel = TextDatumGetCString(rel_d);
                char *dst = TextDatumGetCString(dst_d);
                bool found;
                CountKeyEntry *e;
                char k[COUNT_KEY_LEN];
                /* Pack (src \x1F rel \x1F dst) into the key. */
                snprintf(k, COUNT_KEY_LEN, "%s\x1F%s\x1F%s", src, rel, dst);
                e = hash_search(stats->triple_counts, k, HASH_ENTER, &found);
                e->count = DatumGetInt64(cnt_d);
                pfree(src); pfree(rel); pfree(dst);
            }
        }
        any_loaded = true;
    }

    if (any_loaded)
        stats->count_store_loaded = true;

    /* When the count store is loaded, derive aggregate stats from it
     * rather than trusting pg_class.reltuples (which can be -1 on a
     * never-analyzed table or stale by orders of magnitude after a
     * bulk load).  Both numbers come from the same authoritative
     * source in this case. */
    if (stats->label_counts != NULL)
    {
        HASH_SEQ_STATUS scan;
        CountKeyEntry *entry;
        int64 total = 0;
        int distinct = 0;

        hash_seq_init(&scan, stats->label_counts);
        while ((entry = (CountKeyEntry *) hash_seq_search(&scan)) != NULL)
        {
            total += entry->count;
            distinct++;
        }
        if (total > 0)
            stats->node_count = (double) total;
        if (distinct > 0)
            stats->distinct_labels = distinct;
    }
    if (stats->edge_type_counts != NULL)
    {
        HASH_SEQ_STATUS scan;
        CountKeyEntry *entry;
        int64 total = 0;
        int distinct = 0;

        hash_seq_init(&scan, stats->edge_type_counts);
        while ((entry = (CountKeyEntry *) hash_seq_search(&scan)) != NULL)
        {
            total += entry->count;
            distinct++;
        }
        if (total > 0)
            stats->edge_count = (double) total;
        if (distinct > 0)
            stats->distinct_edge_types = distinct;
    }
}

static void
load_cardinality_stats(CardinalityStats *stats)
{
    int ret;
    bool isnull;

    if (stats->loaded)
        return;

    stats->node_count = 1000;   /* defaults */
    stats->edge_count = 5000;
    stats->avg_degree = 5.0;
    stats->distinct_labels = 5;
    stats->distinct_edge_types = 5;
    stats->loaded = true;
    stats->cxt = CurrentMemoryContext;

    ret = SPI_connect();
    if (ret != SPI_OK_CONNECT)
        return;

    /* Get node count */
    ret = SPI_execute(
        "SELECT reltuples FROM pg_class WHERE relname = 'pdb_nodes' "
        "AND relnamespace = 'plexaridb'::regnamespace",
        true, 1);
    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        float4 val = DatumGetFloat4(
            SPI_getbinval(SPI_tuptable->vals[0],
                          SPI_tuptable->tupdesc, 1, &isnull));
        if (!isnull && val > 0)
            stats->node_count = val;
    }

    /* Get edge count */
    ret = SPI_execute(
        "SELECT reltuples FROM pg_class WHERE relname = 'pdb_edges_topology' "
        "AND relnamespace = 'plexaridb'::regnamespace",
        true, 1);
    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        float4 val = DatumGetFloat4(
            SPI_getbinval(SPI_tuptable->vals[0],
                          SPI_tuptable->tupdesc, 1, &isnull));
        if (!isnull && val > 0)
            stats->edge_count = val;
    }

    /* Distinct labels */
    ret = SPI_execute(
        "SELECT n_distinct FROM pg_stats "
        "WHERE schemaname = 'plexaridb' "
        "AND tablename = 'pdb_nodes' AND attname = 'node_type'",
        true, 1);
    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        float4 val = DatumGetFloat4(
            SPI_getbinval(SPI_tuptable->vals[0],
                          SPI_tuptable->tupdesc, 1, &isnull));
        if (!isnull)
        {
            if (val < 0)  /* negative means fraction of rows */
                stats->distinct_labels = (int) (-val * stats->node_count);
            else if (val > 0)
                stats->distinct_labels = (int) val;
        }
    }

    /* Distinct edge types */
    ret = SPI_execute(
        "SELECT n_distinct FROM pg_stats "
        "WHERE schemaname = 'plexaridb' "
        "AND tablename = 'pdb_edges_topology' AND attname = 'edge_type_id'",
        true, 1);
    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        float4 val = DatumGetFloat4(
            SPI_getbinval(SPI_tuptable->vals[0],
                          SPI_tuptable->tupdesc, 1, &isnull));
        if (!isnull)
        {
            if (val < 0)
                stats->distinct_edge_types = (int) (-val * stats->edge_count);
            else if (val > 0)
                stats->distinct_edge_types = (int) val;
        }
    }

    /* Pull exact counts from the count store if it's populated.  This
     * runs inside the same SPI session — separate SPI_execute calls reuse
     * the existing connection.  Failures (missing tables, empty tables,
     * GUC off) leave count_store_loaded = false and the
     * uniform-distribution fallback applies. */
    if (plexaridb_opt_count_store_estimates)
    {
        /* The count store is withheld from tenants: it is structural
         * information across them.  Here it only shapes the plan, as
         * PostgreSQL's own statistics do, so it is read as its owner. */
        Oid     save_userid;
        int     save_sec;
        int     nest;
        Oid     owner = pdb_rel_owner("pdb_label_counts");

        GetUserIdAndSecContext(&save_userid, &save_sec);
        nest = pdb_owner_search_path_pin();
        if (OidIsValid(owner))
            SetUserIdAndSecContext(owner, save_sec | SECURITY_LOCAL_USERID_CHANGE |
                                   SECURITY_RESTRICTED_OPERATION);
        PG_TRY();
        {
            load_count_store_stats(stats);
        }
        PG_FINALLY();
        {
            SetUserIdAndSecContext(save_userid, save_sec);
            pdb_owner_search_path_restore(nest);
        }
        PG_END_TRY();
    }

    SPI_finish();

    /* Compute avg degree */
    if (stats->node_count > 0)
        stats->avg_degree = stats->edge_count / stats->node_count;
    if (stats->distinct_labels < 1)
        stats->distinct_labels = 1;
    if (stats->distinct_edge_types < 1)
        stats->distinct_edge_types = 1;
}

/* Lookup helpers — return -1 if no exact count is available, in which case
 * the caller falls back to the uniform estimate. */
static int64
count_store_label(CardinalityStats *stats, const char *label)
{
    bool found;
    CountKeyEntry *e;
    char k[COUNT_KEY_LEN];

    if (!stats->count_store_loaded || stats->label_counts == NULL ||
        label == NULL)
        return -1;
    strncpy(k, label, COUNT_KEY_LEN - 1);
    k[COUNT_KEY_LEN - 1] = '\0';
    e = hash_search(stats->label_counts, k, HASH_FIND, &found);
    return found ? e->count : -1;
}

static int64
count_store_edge_type(CardinalityStats *stats, const char *edge_type)
{
    bool found;
    CountKeyEntry *e;
    char k[COUNT_KEY_LEN];

    if (!stats->count_store_loaded || stats->edge_type_counts == NULL ||
        edge_type == NULL)
        return -1;
    strncpy(k, edge_type, COUNT_KEY_LEN - 1);
    k[COUNT_KEY_LEN - 1] = '\0';
    e = hash_search(stats->edge_type_counts, k, HASH_FIND, &found);
    return found ? e->count : -1;
}

static int64
count_store_triple(CardinalityStats *stats,
                   const char *src_label, const char *rel_type,
                   const char *dst_label)
{
    bool found;
    CountKeyEntry *e;
    char k[COUNT_KEY_LEN];

    if (!stats->count_store_loaded || stats->triple_counts == NULL ||
        src_label == NULL || rel_type == NULL || dst_label == NULL)
        return -1;
    snprintf(k, COUNT_KEY_LEN, "%s\x1F%s\x1F%s", src_label, rel_type, dst_label);
    e = hash_search(stats->triple_counts, k, HASH_FIND, &found);
    return found ? e->count : -1;
}

static int estimate_node(CypherPlanNode *node, CardinalityStats *stats);

/*
 * The estimated row count of one plan node, from its child's estimate.
 * It is kept out of line so that its locals do not enlarge the stack
 * frame of estimate_node, which recurses once per plan node and so as
 * deep as a statement has clauses.
 */
pg_noinline static int
estimate_node_rows(CypherPlanNode *node, CardinalityStats *stats, int child_est)
{
    switch (node->tag)
    {
        case CYP_PLAN_SCAN_NODES:
        {
            CypherPlanScanNodes *scan = (CypherPlanScanNodes *) node;
            double est;

            load_cardinality_stats(stats);
            est = stats->node_count;

            if (scan->label)
            {
                int64 exact = count_store_label(stats, scan->label);
                if (exact >= 0)
                    est = (double) exact;
                else
                    est = est / stats->distinct_labels;
                scan->label_rows = exact;
            }
            else if (scan->label_count == 1 && scan->label_or_group_count == 0)
                scan->label_rows = count_store_label(stats, scan->labels[0]);
            if (scan->inline_props)
                est = est * 0.1;
            if (scan->scan_where_expr)
            {
                if (plexaridb_opt_selectivity_aware)
                {
                    /* Compound selectivity — apply 0.33^N for N
                     * independent predicates instead of flat 0.33. Cap at 4
                     * to avoid underestimating (beyond 4 conditions the
                     * actual selectivity rarely drops linearly). */
                    int n = count_and_predicates(scan->scan_where_expr);
                    if (n < 1) n = 1;
                    if (n > 4) n = 4;
                    est = est * pow(0.33, n);
                }
                else
                    est = est * 0.33;
            }
            if (scan->limit_hint > 0 && scan->limit_hint < est)
                est = scan->limit_hint;
            if (est < 1) est = 1;
            node->estimated_rows = (int) est;
            return node->estimated_rows;
        }

        case CYP_PLAN_EXPAND:
        {
            CypherPlanExpand *exp = (CypherPlanExpand *) node;
            double est;
            bool used_count_store = false;

            load_cardinality_stats(stats);
            est = child_est * stats->avg_degree;

            /* Best case: the (src_label, rel_type, dst_label)
             * triple is known — look it up directly in pdb_triple_counts.
             * This gives the exact total number of edges of that shape,
             * divided by the src_label count to get average fanout
             * per source row.  Far more accurate than any uniform
             * approximation. */
            if (exp->edge_type_count == 1 && exp->edge_types &&
                exp->edge_types[0] &&
                exp->src_label && exp->dst_label)
            {
                int64 triple = count_store_triple(stats,
                    exp->src_label, exp->edge_types[0], exp->dst_label);
                if (triple >= 0)
                {
                    int64 src_total = count_store_label(stats,
                        exp->src_label);
                    double per_src = (src_total > 0)
                                     ? (double) triple / (double) src_total
                                     : (double) triple;
                    est = (double) child_est * per_src;
                    used_count_store = true;
                }
            }

            /* Next best: single edge_type known.  Use its total edges /
             * node_count as the per-source fanout.  Far better than
             * divide-by-distinct_edge_types. */
            if (!used_count_store && exp->edge_type_count == 1 &&
                exp->edge_types && exp->edge_types[0])
            {
                int64 et_total = count_store_edge_type(stats,
                    exp->edge_types[0]);
                if (et_total >= 0 && stats->node_count > 0)
                {
                    est = (double) child_est *
                          ((double) et_total / stats->node_count);
                    used_count_store = true;
                }
            }

            if (!used_count_store)
            {
                if (exp->edge_type_count > 0)
                    est = est / stats->distinct_edge_types;
            }

            /* Apply dst_label reduction.  When the triple lookup already
             * succeeded, est is already filtered by dst_label so don't
             * double-reduce. */
            if (exp->dst_label && !(used_count_store &&
                                     exp->src_label && exp->edge_type_count == 1))
            {
                int64 dst_count = count_store_label(stats, exp->dst_label);
                if (dst_count >= 0 && stats->node_count > 0)
                    est = est * ((double) dst_count / stats->node_count);
                else
                    est = est / stats->distinct_labels;
            }
            if (exp->dst_inline_props)
                est = est * 0.1;
            if (exp->edge_inline_props)
                est = est * 0.1;
            /* Compound selectivity for dst/edge WHERE */
            if (exp->dst_where_expr)
            {
                if (plexaridb_opt_selectivity_aware)
                {
                    int n = count_and_predicates(exp->dst_where_expr);
                    if (n < 1) n = 1;
                    if (n > 4) n = 4;
                    est = est * pow(0.33, n);
                }
                else
                    est = est * 0.33;
            }
            if (exp->edge_where_expr)
            {
                if (plexaridb_opt_selectivity_aware)
                {
                    int n = count_and_predicates(exp->edge_where_expr);
                    if (n < 1) n = 1;
                    if (n > 4) n = 4;
                    est = est * pow(0.33, n);
                }
                else
                    est = est * 0.33;
            }
            if (est < 1) est = 1;
            node->estimated_rows = (int) est;
            return node->estimated_rows;
        }

        case CYP_PLAN_VAR_EXPAND:
        {
            CypherPlanVarExpand *vexp = (CypherPlanVarExpand *) node;
            double est = child_est;
            int hops = vexp->max_hops > 0 ? vexp->max_hops : 3;
            double branching;

            load_cardinality_stats(stats);
            branching = stats->avg_degree;

            if (vexp->edge_type_count > 0)
                branching = branching / stats->distinct_edge_types;
            est = est * pow(branching, hops);
            if (est < 1) est = 1;
            if (est > 1000000) est = 1000000;
            node->estimated_rows = (int) est;
            return node->estimated_rows;
        }

        case CYP_PLAN_FILTER:
        {
            double est = child_est * 0.33;
            if (est < 1) est = 1;
            node->estimated_rows = (int) est;
            return node->estimated_rows;
        }

        case CYP_PLAN_AGGREGATE:
        {
            double est = sqrt((double) child_est);
            if (est < 1) est = 1;
            node->estimated_rows = (int) est;
            return node->estimated_rows;
        }

        case CYP_PLAN_LIMIT:
        {
            CypherPlanLimit *lim = (CypherPlanLimit *) node;
            int limit_val = child_est;

            if (lim->count_expr && lim->count_expr->ast_expr &&
                lim->count_expr->ast_expr->tag == CYP_AST_LITERAL_INT)
            {
                int64 lv = ((CypherAstLiteralInt *) lim->count_expr->ast_expr)->value;
                if (lv > 0 && lv < limit_val)
                    limit_val = (int) lv;
            }
            node->estimated_rows = limit_val;
            return node->estimated_rows;
        }

        case CYP_PLAN_SKIP:
        {
            CypherPlanSkip *sk = (CypherPlanSkip *) node;
            int skip_val = 0;

            if (sk->count_expr && sk->count_expr->ast_expr &&
                sk->count_expr->ast_expr->tag == CYP_AST_LITERAL_INT)
            {
                skip_val = (int) ((CypherAstLiteralInt *) sk->count_expr->ast_expr)->value;
            }
            node->estimated_rows = child_est > skip_val ? child_est - skip_val : 1;
            return node->estimated_rows;
        }

        case CYP_PLAN_UNION:
        {
            CypherPlanUnion *un = (CypherPlanUnion *) node;
            int right_est = node->right_child ?
                estimate_node(node->right_child, stats) : child_est;
            switch (un->set_op_kind)
            {
                case CYP_SETOP_EXCEPT:
                case CYP_SETOP_EXCEPT_ALL:
                    node->estimated_rows = child_est;
                    break;
                case CYP_SETOP_INTERSECT:
                case CYP_SETOP_INTERSECT_ALL:
                    node->estimated_rows = (child_est < right_est) ? child_est : right_est;
                    break;
                default:
                    node->estimated_rows = child_est + right_est;
                    break;
            }
            return node->estimated_rows;
        }

        case CYP_PLAN_CARTESIAN:
        {
            int right_est = node->right_child ? node->right_child->estimated_rows : 1;
            if (right_est < 1) right_est = 1;
            node->estimated_rows = child_est * right_est;
            return node->estimated_rows;
        }

        case CYP_PLAN_CALL_SUBQUERY:
        {
            CypherPlanCallSubquery *csq = (CypherPlanCallSubquery *) node;
            if (csq->inner_plan)
                estimate_node(csq->inner_plan, stats);
            node->estimated_rows = child_est;
            return node->estimated_rows;
        }

        /* Passthrough nodes: row count out tracks row count in.  None of
         * these is a CypherPlanAnnSearch, so none may read `ann->k`.
         * DISTINCT and OPTIONAL are the sharpest case — both are
         * allocated as a bare 32-byte CypherPlanNode
         * (make_plan_node(..., sizeof(CypherPlanNode))), so a read at
         * offset 56 lands 24 bytes past the allocation.
         *
         * UNWIND is the exception and is under-estimated: it
         * MULTIPLIES rows by the list length, and a root UNWIND has no
         * child, so child_est resolves to 1 no matter how long the list
         * is.  A changed estimate changes the Cartesian reorder's
         * choices, which the reorder's regression test depends on.  The
         * list length is available from CypherPlanUnwind.list_expr for a
         * literal list, the way LIMIT/SKIP already read literal ints. */
        case CYP_PLAN_PROJECT:
        case CYP_PLAN_SORT:
        case CYP_PLAN_DISTINCT:
        case CYP_PLAN_PATH_SELECT:
        case CYP_PLAN_PRODUCE_RESULTS:
        case CYP_PLAN_OPTIONAL:
        case CYP_PLAN_UNWIND:
        case CYP_PLAN_LOAD_CSV:
        case CYP_PLAN_LOAD_JSONL:
            node->estimated_rows = child_est;
            return node->estimated_rows;

        /* Write nodes pass their input through: one row in, one row
         * out.  They must NOT share the AnnSearch arm below — none of
         * them is a CypherPlanAnnSearch, and reading `ann->k` at offset
         * 56 from e.g. a 48-byte CypherPlanDelete reads past the end of
         * its MAKE_PLAN allocation, and would give every write node a
         * made-up estimate. */
        case CYP_PLAN_CREATE_NODE:
        case CYP_PLAN_CREATE_EDGE:
        case CYP_PLAN_MERGE_NODE:
        case CYP_PLAN_DELETE_NODE:
        case CYP_PLAN_DETACH_DELETE:
        case CYP_PLAN_SET_PROPERTY:
        case CYP_PLAN_REMOVE_PROPERTY:
            node->estimated_rows = child_est;
            return node->estimated_rows;

        case CYP_PLAN_ANN_SEARCH:
        {
            CypherPlanAnnSearch *ann = (CypherPlanAnnSearch *) node;
            node->estimated_rows = ann->k > 0 ? ann->k : 10;
            return node->estimated_rows;
        }

        case CYP_PLAN_CALL:
        case CYP_PLAN_FOREACH:
        case CYP_PLAN_FOREACH_INPUT:
        case CYP_PLAN_SCAN_ALL_NODES:
        case CYP_PLAN_NODE_BY_ID:
        default:
            node->estimated_rows = child_est;
            return node->estimated_rows;
    }
}

static int
estimate_node(CypherPlanNode *node, CardinalityStats *stats)
{
    int child_est;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (node == NULL)
        return 1;
    /* The estimate is a function of the subtree: a second path reads the
     * first one's. */
    if (!plan_pass_first_visit(node))
        return node->estimated_rows;

    /* Bottom-up: estimate children first */
    child_est = estimate_node(node->child, stats);
    if (node->right_child)
        estimate_node(node->right_child, stats);

    return estimate_node_rows(node, stats, child_est);
}

/*
 * cypher_estimate_cardinality - estimated_rows for every node of a plan.
 *
 * The statistics are read when the first node that uses them is reached
 * (a label scan, an expansion): a plan of writes alone, a CREATE or a
 * MERGE, reads none, and planning it runs no catalog query.  The count
 * tables live in the planner's context and go when the estimate is done;
 * a plan keeps the numbers it took, never the tables.
 */
static void
cypher_estimate_cardinality(CypherPlanNode *plan)
{
    CardinalityStats stats;
    memset(&stats, 0, sizeof(stats));
    stats.loaded = false;

    PLAN_PASS(estimate_node(plan, &stats));

    if (stats.label_counts != NULL)
        hash_destroy(stats.label_counts);
    if (stats.edge_type_counts != NULL)
        hash_destroy(stats.edge_type_counts);
    if (stats.triple_counts != NULL)
        hash_destroy(stats.triple_counts);
}

/* ----------------------------------------------------------------
 * Cartesian product join reordering.
 *
 * After cardinality estimation, walk the plan tree and for each
 * Cartesian node, swap children if the right child has fewer estimated
 * rows than the left child.  This ensures the smaller result set drives
 * the outer (left) loop, which benefits LIMIT pushdown:
 * with limit_hint active, terminating the outer loop early is more
 * effective when each outer row produces many inner rows.
 * ---------------------------------------------------------------- */
/*
 * plan_subtree_mutates - does this subtree write to the graph?
 *
 * Reordering a Cartesian product's children is only sound when both
 * sides are read-only: the product itself is commutative, but a MATCH
 * that must observe a CREATE from the same query is not free to run
 * before it.  Cardinality alone cannot see that dependency, so the
 * reorder below consults this predicate first.
 *
 * Walks both children, the CALL-subquery inner plan, and FOREACH
 * bodies — a mutation nested anywhere under the child makes the whole
 * subtree unsafe to move.
 */
static bool
plan_subtree_mutates_walk(CypherPlanNode *node, uint64 gen)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    if (node != NULL && !plan_walk_first(node, gen))
        return false;

    if (node == NULL)
        return false;

    switch (node->tag)
    {
        case CYP_PLAN_CREATE_NODE:
        case CYP_PLAN_CREATE_EDGE:
        case CYP_PLAN_MERGE_NODE:
        case CYP_PLAN_DELETE_NODE:
        case CYP_PLAN_DETACH_DELETE:
        case CYP_PLAN_SET_PROPERTY:
        case CYP_PLAN_SET_LABELS:
        case CYP_PLAN_REMOVE_PROPERTY:
        case CYP_PLAN_REMOVE_LABELS:
        case CYP_PLAN_FOREACH:
            return true;

        /* CALL is treated as mutating unconditionally.  A procedure body
         * is arbitrary — apoc.create.* and apoc.merge.* write the graph
         * (sql/extension/023_apoc_create_merge_procs.sql), and user
         * procedures execute whatever their catalog body says.  There is
         * no cheap way to prove a given CALL is read-only, and the cost
         * of assuming it writes is only a foregone reorder. */
        case CYP_PLAN_CALL:
            return true;
        default:
            break;
    }

    if (node->tag == CYP_PLAN_CALL_SUBQUERY)
    {
        CypherPlanCallSubquery *csq = (CypherPlanCallSubquery *) node;
        if (plan_subtree_mutates_walk(csq->inner_plan, gen))
            return true;
    }

    /* WHEN/THEN/ELSE holds its branches in dedicated fields, not in
     * child/right_child, so the generic walk below would miss a write
     * inside either arm. */
    if (node->tag == CYP_PLAN_WHEN_ELSE)
    {
        CypherPlanWhenElse *we = (CypherPlanWhenElse *) node;
        if (plan_subtree_mutates_walk(we->then_plan, gen) ||
            plan_subtree_mutates_walk(we->else_plan, gen))
            return true;
    }

    return plan_subtree_mutates_walk(node->child, gen) ||
           plan_subtree_mutates_walk(node->right_child, gen);
}

static bool
plan_subtree_mutates(CypherPlanNode *node)
{
    return plan_subtree_mutates_walk(node, ++plan_walk_gen);
}

static void
optimize_cartesian_order(CypherPlanNode *node)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (node == NULL)
        return;
    if (!plan_pass_first_visit(node))
        return;

    /* Recurse first so nested Cartesians are reordered bottom-up.
     * Skip over linear CREATE chains iteratively. */
    {
        CypherPlanNode *walk = node->child;
        while (walk &&
               (walk->tag == CYP_PLAN_CREATE_NODE ||
                walk->tag == CYP_PLAN_CREATE_EDGE) &&
               walk->right_child == NULL)
        {
            walk = walk->child;
        }
        optimize_cartesian_order(walk);
    }
    optimize_cartesian_order(node->right_child);

    /* Handle CALL subquery inner plans */
    if (node->tag == CYP_PLAN_CALL_SUBQUERY)
    {
        CypherPlanCallSubquery *csq = (CypherPlanCallSubquery *) node;
        if (csq->inner_plan)
            optimize_cartesian_order(csq->inner_plan);
    }

    if (node->tag == CYP_PLAN_CARTESIAN)
    {
        CypherPlanNode *left = node->child;
        CypherPlanNode *right = node->right_child;

        /* A correlated cartesian is DIRECTIONAL: the right side probes
         * per left row with the row as its feed.  Swapping puts the
         * dependent probe on the outer side, where its references
         * evaluate against nothing and match nothing (an OPTIONAL MATCH
         * on {age: a.age} answers no rows once its scan is hoisted above
         * its input). */
        if (((CypherPlanCartesian *) node)->correlated_nl)
            return;

        /* Cardinality decides the order only when BOTH sides are
         * read-only.  A write on either side must keep its position
         * relative to the other child: `CREATE (x) WITH x MATCH (f…)`
         * plans as a Cartesian, and hoisting the cheaper ScanNodes
         * ahead of the CreateNode makes the MATCH run before the row it
         * has to find exists.  Statistics cannot be relied on to prevent
         * the swap: on an empty pdb_nodes they happen to estimate the
         * scan high enough that none occurs. */
        if (left != NULL && right != NULL &&
            right->estimated_rows < left->estimated_rows &&
            !plan_subtree_mutates(left) && !plan_subtree_mutates(right))
        {
            /* Swap: put smaller result set on the left (outer loop) */
            node->child = right;
            node->right_child = left;
        }
    }
}

/* Does a pattern (a CYP_AST_PATTERN or one path of it) name var_name as
 * a node, relationship or path variable, or read it in a property map? */
static bool
pattern_names_var(CypherAstNode *pat, const char *var_name)
{
    int i;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (pat == NULL)
        return false;
    if (pat->tag == CYP_AST_PATTERN)
    {
        CypherAstPattern *pt = (CypherAstPattern *) pat;

        for (i = 0; i < pt->paths.count; i++)
            if (pattern_names_var(pt->paths.items[i], var_name))
                return true;
        return false;
    }
    if (pat->tag == CYP_AST_PATTERN_PATH)
    {
        CypherAstPatternPath *pp = (CypherAstPatternPath *) pat;

        if (pp->variable && strcmp(pp->variable, var_name) == 0)
            return true;
        for (i = 0; i < pp->elements.count; i++)
        {
            CypherAstNode *el = pp->elements.items[i];

            if (el->tag == CYP_AST_NODE_PATTERN)
            {
                CypherAstNodePattern *np = (CypherAstNodePattern *) el;

                if ((np->variable && strcmp(np->variable, var_name) == 0) ||
                    ast_expr_references_var(np->properties, var_name))
                    return true;
            }
            else if (el->tag == CYP_AST_REL_PATTERN)
            {
                CypherAstRelPattern *rp = (CypherAstRelPattern *) el;

                if ((rp->variable && strcmp(rp->variable, var_name) == 0) ||
                    ast_expr_references_var(rp->properties, var_name))
                    return true;
            }
        }
    }
    return false;
}

/* ----------------------------------------------------------------
 * ast_expr_references_var: recursively check if an AST expression tree
 * references a given variable name (as bare ident or property access).
 * Used by skip_dst_props optimization, and by exec_aggregate's
 * pushdown bail-out (to detect group keys that reference an
 * Expand's dst_var / edge_var anywhere in their AST).
 * ---------------------------------------------------------------- */
bool
ast_expr_references_var(CypherAstNode *expr, const char *var_name)
{
    int i;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL)
        return false;

    switch (expr->tag)
    {
        case CYP_AST_IDENT:
        {
            CypherAstIdent *id = (CypherAstIdent *) expr;
            return (strcmp(id->name, var_name) == 0);
        }

        case CYP_AST_PROP_ACCESS:
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *) expr;
            return ast_expr_references_var(pa->expr, var_name);
        }

        case CYP_AST_BINARY_OP:
        case CYP_AST_COMPARISON:
        {
            CypherAstBinaryOp *op = (CypherAstBinaryOp *) expr;
            return ast_expr_references_var(op->left, var_name) ||
                   ast_expr_references_var(op->right, var_name);
        }

        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *op = (CypherAstUnaryOp *) expr;
            return ast_expr_references_var(op->operand, var_name);
        }

        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) expr;
            for (i = 0; i < fc->args.count; i++)
            {
                if (ast_expr_references_var(fc->args.items[i], var_name))
                    return true;
            }
            return false;
        }

        case CYP_AST_CASE:
        {
            CypherAstCase *c = (CypherAstCase *) expr;
            if (ast_expr_references_var(c->test_expr, var_name))
                return true;
            for (i = 0; i < c->whens.count; i++)
            {
                if (ast_expr_references_var(c->whens.items[i], var_name))
                    return true;
            }
            return ast_expr_references_var(c->else_expr, var_name);
        }

        case CYP_AST_CASE_WHEN:
        {
            CypherAstCaseWhen *cw = (CypherAstCaseWhen *) expr;
            return ast_expr_references_var(cw->when_expr, var_name) ||
                   ast_expr_references_var(cw->then_expr, var_name);
        }

        case CYP_AST_LIST_COMP:
        {
            CypherAstListComp *lc = (CypherAstListComp *) expr;
            return ast_expr_references_var(lc->list_expr, var_name) ||
                   ast_expr_references_var(lc->where_expr, var_name) ||
                   ast_expr_references_var(lc->map_expr, var_name);
        }

        case CYP_AST_QUANTIFIED_EXPR:
        {
            CypherAstQuantifiedExpr *qe = (CypherAstQuantifiedExpr *) expr;
            return ast_expr_references_var(qe->list_expr, var_name) ||
                   ast_expr_references_var(qe->where_expr, var_name);
        }

        case CYP_AST_SUBSCRIPT:
        {
            CypherAstSubscript *sub = (CypherAstSubscript *) expr;
            return ast_expr_references_var(sub->expr, var_name) ||
                   ast_expr_references_var(sub->index, var_name);
        }

        case CYP_AST_SLICE:
        {
            CypherAstSlice *sl = (CypherAstSlice *) expr;
            return ast_expr_references_var(sl->expr, var_name) ||
                   (sl->start &&
                    ast_expr_references_var(sl->start, var_name)) ||
                   (sl->end &&
                    ast_expr_references_var(sl->end, var_name));
        }

        case CYP_AST_LITERAL_LIST:
        {
            CypherAstLiteralList *l = (CypherAstLiteralList *) expr;
            for (i = 0; i < l->elements.count; i++)
            {
                if (ast_expr_references_var(l->elements.items[i], var_name))
                    return true;
            }
            return false;
        }

        case CYP_AST_LITERAL_MAP:
        {
            CypherAstLiteralMap *m = (CypherAstLiteralMap *) expr;
            for (i = 0; i < m->entries.count; i++)
            {
                if (ast_expr_references_var(m->entries.items[i], var_name))
                    return true;
            }
            return false;
        }

        case CYP_AST_MAP_ENTRY:
        {
            CypherAstMapEntry *me = (CypherAstMapEntry *) expr;
            return ast_expr_references_var(me->value, var_name);
        }

        case CYP_AST_MAP_PROJECTION:
        {
            CypherAstMapProjection *mp = (CypherAstMapProjection *) expr;
            if (ast_expr_references_var(mp->source, var_name))
                return true;
            for (i = 0; i < mp->entries.count; i++)
            {
                if (ast_expr_references_var(mp->entries.items[i], var_name))
                    return true;
            }
            return false;
        }

        case CYP_AST_LABEL_CHECK:
        {
            CypherAstLabelCheck *lk = (CypherAstLabelCheck *) expr;
            return ast_expr_references_var(lk->expr, var_name);
        }

        case CYP_AST_REDUCE:
        {
            CypherAstReduce *r = (CypherAstReduce *) expr;
            return ast_expr_references_var(r->init_expr, var_name) ||
                   ast_expr_references_var(r->list_expr, var_name) ||
                   ast_expr_references_var(r->expr, var_name);
        }

        case CYP_AST_ALLREDUCE:
        {
            CypherAstAllReduce *ar = (CypherAstAllReduce *) expr;
            return ast_expr_references_var(ar->init_expr, var_name) ||
                   ast_expr_references_var(ar->list_expr, var_name) ||
                   ast_expr_references_var(ar->expr, var_name) ||
                   ast_expr_references_var(ar->predicate, var_name);
        }

        /* Subquery expressions reference outer variables in their bodies.
         * Without recursing into the body, an outer var only referenced
         * inside an EXISTS/COUNT/COLLECT subquery looks unused, gets
         * marked dead by optimize_dead_variables, and the upstream WITH
         * Project is eliminated as identity — the subquery then reads a
         * NULL slot for the supposed outer value.
         *
         * Walks the patterns (a pattern predicate (a)-->() anchors on
         * the outer a) and the WHERE expressions of match_clauses and the
         * legacy where.  An inner_query body is not walked: it answers
         * true, the safe direction. */
        case CYP_AST_EXISTS_SUBQUERY:
        case CYP_AST_COUNT_SUBQUERY:
        {
            CypherAstExistsSubquery *es = (CypherAstExistsSubquery *) expr;
            if (pattern_names_var(es->pattern, var_name))
                return true;
            for (i = 0; i < es->match_clauses.count; i++)
            {
                CypherAstMatch *m =
                    (CypherAstMatch *) es->match_clauses.items[i];
                if (pattern_names_var(m->pattern, var_name))
                    return true;
                if (m->where &&
                    ast_expr_references_var(m->where, var_name))
                    return true;
            }
            if (es->where &&
                ast_expr_references_var(es->where, var_name))
                return true;
            /* Be conservative: an inner_query body may reference outer
             * vars in projections / where / etc.  Returning true here
             * over-keeps WITH items rather than under-keeps them, which
             * is correctness-safe (worst case: one extra projection
             * column gets materialized).  This trades a missed
             * dead-code optimization for correctness. */
            if (es->inner_query)
                return true;
            return false;
        }

        case CYP_AST_COLLECT_SUBQUERY:
        {
            /* Same conservative stance: inner_query body may reference
             * outer vars in arbitrary positions. */
            CypherAstCollectSubquery *cs = (CypherAstCollectSubquery *) expr;
            if (cs->inner_query)
                return true;
            return false;
        }

        /* A pattern comprehension anchors on variables bound outside it
         * ((s)-->(e) with s and e from an earlier clause).  Answering
         * false here would mark such an outer variable dead: the WITH
         * that projected it would stop writing its slot, and the
         * comprehension would read a null anchor and answer an empty
         * list. */
        case CYP_AST_PATTERN_COMP:
        {
            CypherAstPatternComp *pc = (CypherAstPatternComp *) expr;

            if (pc->pattern && pc->pattern->tag == CYP_AST_PATTERN_PATH)
            {
                CypherAstPatternPath *pp = (CypherAstPatternPath *) pc->pattern;

                for (i = 0; i < pp->elements.count; i++)
                {
                    CypherAstNode *el = pp->elements.items[i];

                    if (el->tag == CYP_AST_NODE_PATTERN)
                    {
                        CypherAstNodePattern *np = (CypherAstNodePattern *) el;
                        if ((np->variable && strcmp(np->variable, var_name) == 0) ||
                            (np->properties &&
                             ast_expr_references_var(np->properties, var_name)))
                            return true;
                    }
                    else if (el->tag == CYP_AST_REL_PATTERN)
                    {
                        CypherAstRelPattern *rp = (CypherAstRelPattern *) el;
                        if ((rp->variable && strcmp(rp->variable, var_name) == 0) ||
                            (rp->properties &&
                             ast_expr_references_var(rp->properties, var_name)))
                            return true;
                    }
                }
            }
            return ast_expr_references_var(pc->where_expr, var_name) ||
                   ast_expr_references_var(pc->map_expr, var_name);
        }

        default:
            /* Literals, params, other subquery shapes — conservatively
             * return false. */
            return false;
    }
}

/* ----------------------------------------------------------------
 * ast_expr_needs_var_props: stricter than ast_expr_references_var.
 * Returns true only when the expression needs the variable's
 * destination JSONB properties or labels at evaluation time.
 *
 * Cheap-reference forms that DON'T need props/labels:
 *   - id(var), elementid(var)        — read _id from minimal JSONB
 *   - count(var), count(*)           — non-NULL check / row count
 *   - exists(var)                    — non-NULL check
 *   - var IS NULL, var IS NOT NULL   — non-NULL check
 *
 * Forms that DO need props/labels (treated as reference):
 *   - bare var ident                 — caller may serialize the full node
 *   - var.foo (property access)      — needs JSONB
 *   - labels(var), label(var)        — needs _labels
 *   - properties(var), keys(var),
 *     values(var)                    — needs full JSONB
 *   - all other functions / operators— assume they need the value
 *
 * This lets `optimize_skip_dst_props` set skip_dst_props=true for
 * Expand whose dst is only ever consumed via id(), so the fast paths
 * that build no properties serve `RETURN id(b)` queries.
 * ---------------------------------------------------------------- */
static bool ast_expr_needs_var_props(CypherAstNode *expr, const char *var_name);

/* The key collector for a destination's key projection
 * (optimize_column_pruning): while it is on, a property access var.k --
 * a literal key on the bare variable -- records k and is not a use, so a
 * walk that still finds no use proves the recorded keys are everything
 * read of the variable. */
static struct
{
    bool        active;
    const char *var;
    char      **keys;
    int         n;
    int         cap;
} prop_key_collector;

static void
prop_key_collect(const char *key)
{
    int i;

    for (i = 0; i < prop_key_collector.n; i++)
        if (strcmp(prop_key_collector.keys[i], key) == 0)
            return;
    if (prop_key_collector.n == prop_key_collector.cap)
    {
        prop_key_collector.cap = prop_key_collector.cap > 0 ? prop_key_collector.cap * 2 : 8;
        prop_key_collector.keys = prop_key_collector.keys
            ? repalloc(prop_key_collector.keys, sizeof(char *) * prop_key_collector.cap)
            : palloc(sizeof(char *) * prop_key_collector.cap);
    }
    prop_key_collector.keys[prop_key_collector.n++] = pstrdup(key);
}

/* A name cypher_temporal_computed_accessor answers (case-insensitively):
 * its answer can read the object's other keys, so a key list holding one
 * does not project. */
static bool
prop_key_is_temporal_accessor(const char *key)
{
    static const char *const names[] = {
        "day", "dayofquarter", "dayofweek", "days", "daysofweek",
        "epochmillis", "epochseconds", "hour", "hours", "hoursofday",
        "microsecond", "microseconds", "microsecondsofsecond",
        "millisecond", "milliseconds", "millisecondsofsecond",
        "minute", "minutes", "minutesofhour", "month", "months",
        "monthsofquarter", "monthsofyear", "nanosecond", "nanoseconds",
        "nanosecondsofsecond", "offset", "offsetminutes", "offsetseconds",
        "ordinalday", "quarter", "quarters", "quartersofyear", "second",
        "seconds", "secondsofminute", "timezone", "week", "weekday",
        "weeks", "weekyear", "year", "years"
    };
    int i;

    for (i = 0; i < (int) lengthof(names); i++)
        if (pg_strcasecmp(key, names[i]) == 0)
            return true;
    return false;
}

static bool
ast_expr_needs_var_props(CypherAstNode *expr, const char *var_name)
{
    int i;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL)
        return false;

    switch (expr->tag)
    {
        case CYP_AST_IDENT:
        {
            CypherAstIdent *id = (CypherAstIdent *) expr;
            return (strcmp(id->name, var_name) == 0);
        }

        case CYP_AST_PROP_ACCESS:
        {
            /* var.foo needs the JSONB to look up the property — even
             * `_id` style accesses go through the JSONB on this path
             * (the engine stores _id in the same map).  Treat as
             * needing props. */
            CypherAstPropAccess *pa = (CypherAstPropAccess *) expr;

            if (prop_key_collector.active && pa->prop_name != NULL &&
                pa->expr != NULL && pa->expr->tag == CYP_AST_IDENT &&
                strcmp(var_name, prop_key_collector.var) == 0 &&
                strcmp(((CypherAstIdent *) pa->expr)->name, var_name) == 0)
            {
                prop_key_collect(pa->prop_name);
                return false;
            }
            return ast_expr_needs_var_props(pa->expr, var_name);
        }

        case CYP_AST_BINARY_OP:
        case CYP_AST_COMPARISON:
        {
            CypherAstBinaryOp *op = (CypherAstBinaryOp *) expr;
            return ast_expr_needs_var_props(op->left, var_name) ||
                   ast_expr_needs_var_props(op->right, var_name);
        }

        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *op = (CypherAstUnaryOp *) expr;

            /* var IS [NOT] NULL tests presence, which the minimal JSONB
             * answers as well as the full one. */
            if ((op->op == CYP_UNARY_IS_NULL || op->op == CYP_UNARY_IS_NOT_NULL) &&
                op->operand != NULL && op->operand->tag == CYP_AST_IDENT &&
                strcmp(((CypherAstIdent *) op->operand)->name, var_name) == 0)
                return false;
            return ast_expr_needs_var_props(op->operand, var_name);
        }

        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) expr;

            /* Cheap functions that read only from the minimal JSONB
             * (which carries _id even when skip_dst_props is on).
             * For these, the argument can be a bare ident referring
             * to var without forcing dst_props. */
            if (fc->func_name)
            {
                bool is_cheap_id =
                    (pg_strcasecmp(fc->func_name, "id") == 0
                     || pg_strcasecmp(fc->func_name, "elementid") == 0);

                if (is_cheap_id
                    && fc->args.count == 1
                    && fc->args.items[0]
                    && fc->args.items[0]->tag == CYP_AST_IDENT
                    && strcmp(((CypherAstIdent *) fc->args.items[0])->name,
                              var_name) == 0)
                {
                    /* id(var) / elementid(var) — doesn't need props. */
                    return false;
                }

                /* count(var) / count(*) — touches presence not contents. */
                if (pg_strcasecmp(fc->func_name, "count") == 0)
                {
                    if (fc->args.count == 0)
                        return false;
                    if (fc->args.count == 1
                        && fc->args.items[0]
                        && fc->args.items[0]->tag == CYP_AST_IDENT
                        && strcmp(((CypherAstIdent *) fc->args.items[0])->name,
                                  var_name) == 0)
                        return false;
                }
            }

            /* Other functions: any argument referencing var (even via
             * property access) needs props. */
            for (i = 0; i < fc->args.count; i++)
            {
                if (ast_expr_needs_var_props(fc->args.items[i], var_name))
                    return true;
            }
            return false;
        }

        case CYP_AST_CASE:
        {
            CypherAstCase *c = (CypherAstCase *) expr;
            if (ast_expr_needs_var_props(c->test_expr, var_name))
                return true;
            for (i = 0; i < c->whens.count; i++)
            {
                if (ast_expr_needs_var_props(c->whens.items[i], var_name))
                    return true;
            }
            return ast_expr_needs_var_props(c->else_expr, var_name);
        }

        case CYP_AST_CASE_WHEN:
        {
            CypherAstCaseWhen *cw = (CypherAstCaseWhen *) expr;
            return ast_expr_needs_var_props(cw->when_expr, var_name) ||
                   ast_expr_needs_var_props(cw->then_expr, var_name);
        }

        case CYP_AST_LIST_COMP:
        {
            CypherAstListComp *lc = (CypherAstListComp *) expr;
            return ast_expr_needs_var_props(lc->list_expr, var_name) ||
                   ast_expr_needs_var_props(lc->where_expr, var_name) ||
                   ast_expr_needs_var_props(lc->map_expr, var_name);
        }

        case CYP_AST_QUANTIFIED_EXPR:
        {
            CypherAstQuantifiedExpr *qe = (CypherAstQuantifiedExpr *) expr;
            return ast_expr_needs_var_props(qe->list_expr, var_name) ||
                   ast_expr_needs_var_props(qe->where_expr, var_name);
        }

        case CYP_AST_SUBSCRIPT:
        {
            CypherAstSubscript *sub = (CypherAstSubscript *) expr;
            return ast_expr_needs_var_props(sub->expr, var_name) ||
                   ast_expr_needs_var_props(sub->index, var_name);
        }

        case CYP_AST_SLICE:
        {
            CypherAstSlice *sl = (CypherAstSlice *) expr;
            return ast_expr_needs_var_props(sl->expr, var_name) ||
                   (sl->start &&
                    ast_expr_needs_var_props(sl->start, var_name)) ||
                   (sl->end &&
                    ast_expr_needs_var_props(sl->end, var_name));
        }

        case CYP_AST_LITERAL_LIST:
        {
            CypherAstLiteralList *l = (CypherAstLiteralList *) expr;
            for (i = 0; i < l->elements.count; i++)
            {
                if (ast_expr_needs_var_props(l->elements.items[i], var_name))
                    return true;
            }
            return false;
        }

        default:
            /* Conservative default: fall back to the broad
             * references check.  Any new AST shape that is not
             * specially handled is treated as needing props. */
            return ast_expr_references_var(expr, var_name);
    }
}

/* plan_references_var_props_above — like plan_references_var_above,
 * but uses the props-aware predicate.  Only the property/label
 * references count; id(var) / elementid(var) / count(var) and
 * var IS [NOT] NULL don't.  The column pruning pass uses it for an
 * Expand's destination and its edge, so RETURN id(b) or
 * CASE WHEN r IS NULL doesn't block the fast paths. */
static bool plan_references_var_props_above(CypherPlanNode *node,
                                            CypherPlanNode *stop_at,
                                            const char *var_name);

/* ----------------------------------------------------------------
 * plan_node_references_var: check if any plan node above a given
 * point references a variable by walking the plan tree upward.
 * Since plan nodes don't have parent pointers, walks the
 * subtree starting from 'root' and checks all expression-bearing
 * nodes above 'stop_at'.
 * ---------------------------------------------------------------- */
/* plan_references_var_above_excl ignores one Filter conjunct, excl: the
 * sole-reader proof for a pushed edge quantifier asks whether anything BUT
 * that quantifier reads the relationship variable.  It is an argument, not
 * a static set around the call, so an error inside the walk leaves nothing
 * set for the next one. */
static bool plan_references_var_above_excl(CypherPlanNode *node,
                                           CypherPlanNode *stop_at,
                                           const char *var_name,
                                           CypherAstNode *excl);

static bool
ast_refs_var_excluding(CypherAstNode *expr, const char *var_name,
                       CypherAstNode *excl)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL)
        return false;
    if (excl == NULL)
        return ast_expr_references_var(expr, var_name);
    if (expr == excl)
        return false;
    if (expr->tag == CYP_AST_BINARY_OP &&
        ((CypherAstBinaryOp *) expr)->op == CYP_OP_AND)
        return ast_refs_var_excluding(((CypherAstBinaryOp *) expr)->left, var_name, excl) ||
               ast_refs_var_excluding(((CypherAstBinaryOp *) expr)->right, var_name, excl);
    return ast_expr_references_var(expr, var_name);
}

static bool
plan_find_filter_with_conjunct_in_expr(CypherAstNode *e, CypherAstNode *conjunct)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (e == NULL)
        return false;
    if (e == conjunct)
        return true;
    if (e->tag == CYP_AST_BINARY_OP &&
        ((CypherAstBinaryOp *) e)->op == CYP_OP_AND)
        return plan_find_filter_with_conjunct_in_expr(((CypherAstBinaryOp *) e)->left, conjunct) ||
               plan_find_filter_with_conjunct_in_expr(((CypherAstBinaryOp *) e)->right, conjunct);
    return false;
}

/* The Filter whose predicate carries `conjunct` as a top-level AND term. */
static CypherPlanFilter *
plan_find_filter_with_conjunct_walk(CypherPlanNode *node, CypherAstNode *conjunct, uint64 gen)
{
    CypherPlanFilter *f;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    if (node != NULL && !plan_walk_first(node, gen))
        return NULL;

    if (node == NULL)
        return NULL;
    if (node->tag == CYP_PLAN_FILTER)
    {
        CypherPlanFilter *flt = (CypherPlanFilter *) node;
        CypherAstNode *e = flt->predicate ? flt->predicate->ast_expr : NULL;

        while (e != NULL)
        {
            if (e == conjunct)
                return flt;
            if (e->tag == CYP_AST_BINARY_OP &&
                ((CypherAstBinaryOp *) e)->op == CYP_OP_AND)
            {
                if (plan_find_filter_with_conjunct_in_expr(((CypherAstBinaryOp *) e)->left, conjunct))
                    return flt;
                e = ((CypherAstBinaryOp *) e)->right;
            }
            else
                break;
        }
    }
    f = plan_find_filter_with_conjunct_walk(node->child, conjunct, gen);
    if (f != NULL)
        return f;
    return plan_find_filter_with_conjunct_walk(node->right_child, conjunct, gen);
}

static CypherPlanFilter *
plan_find_filter_with_conjunct(CypherPlanNode *node, CypherAstNode *conjunct)
{
    return plan_find_filter_with_conjunct_walk(node, conjunct, ++plan_walk_gen);
}

static bool
plan_references_var_above_walk(CypherPlanNode *node, CypherPlanNode *stop_at,
                               const char *var_name, CypherAstNode *excl,
                               uint64 gen)
{
    int i;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (node == NULL || node == stop_at)
        return false;
    /* Each node is read once per question: the plan is a graph, not a
     * tree (an OPTIONAL MATCH's right side ends at the same input as its
     * own child), and a node's answer rests on the node alone, so a
     * second path to it would only ask again what the first answered:
     * no, or the walk would have ended. */
    if (!plan_walk_first(node, gen))
        return false;

    switch (node->tag)
    {
        case CYP_PLAN_PROJECT:
        {
            CypherPlanProject *proj = (CypherPlanProject *) node;
            /* RETURN * references ALL variables — short-circuit */
            if (proj->return_star)
                return true;
            for (i = 0; i < proj->item_count; i++)
            {
                /* Skip dead items — they are never evaluated,
                 * so they don't constitute a live reference to the variable.
                 * item_dead is NULL before optimize_dead_variables runs,
                 * so the first column pruning pass sees all items as live. */
                if (proj->item_dead && proj->item_dead[i])
                    continue;

                if (proj->items[i].expr &&
                    ast_expr_references_var(proj->items[i].expr->ast_expr,
                                            var_name))
                    return true;
            }
            break;
        }

        case CYP_PLAN_FILTER:
        {
            CypherPlanFilter *flt = (CypherPlanFilter *) node;
            if (flt->predicate &&
                ast_refs_var_excluding(flt->predicate->ast_expr, var_name,
                                       excl))
                return true;
            break;
        }

        case CYP_PLAN_PATH_SELECT:
        {
            /* the partition (ends, carried values) and the length (each
             * variable-length relationship's list) */
            CypherPlanPathSelect *ps = (CypherPlanPathSelect *) node;

            if (strcmp(ps->start_var, var_name) == 0 ||
                strcmp(ps->end_var, var_name) == 0)
                return true;
            for (i = 0; i < ps->n_varlen; i++)
                if (strcmp(ps->varlen_vars[i], var_name) == 0)
                    return true;
            for (i = 0; i < ps->n_key; i++)
                if (strcmp(ps->key_vars[i], var_name) == 0)
                    return true;
            break;
        }

        case CYP_PLAN_SCAN_NODES:
        {
            /* A correlated anchor's inline map / pushed WHERE may
             * reference an input variable (the peel keeps such refs).
             * Without this case the referenced alias would be dead-pruned
             * out of the feeding Project and the probe would resolve it
             * to NULL. */
            CypherPlanScanNodes *scan = (CypherPlanScanNodes *) node;
            if (scan->inline_props &&
                ast_expr_references_var(scan->inline_props, var_name))
                return true;
            if (scan->scan_where_expr &&
                ast_expr_references_var(scan->scan_where_expr, var_name))
                return true;
            break;
        }

        case CYP_PLAN_SORT:
        {
            CypherPlanSort *srt = (CypherPlanSort *) node;
            for (i = 0; i < srt->spec_count; i++)
            {
                if (srt->specs[i].expr &&
                    ast_expr_references_var(srt->specs[i].expr->ast_expr,
                                            var_name))
                    return true;
            }
            break;
        }

        case CYP_PLAN_AGGREGATE:
        {
            CypherPlanAggregate *agg = (CypherPlanAggregate *) node;
            for (i = 0; i < agg->group_count; i++)
            {
                if (agg->group_keys[i].expr &&
                    ast_expr_references_var(agg->group_keys[i].expr->ast_expr,
                                            var_name))
                    return true;
            }
            for (i = 0; i < agg->agg_count; i++)
            {
                if (agg->agg_items[i].expr &&
                    ast_expr_references_var(agg->agg_items[i].expr->ast_expr,
                                            var_name))
                    return true;
            }
            break;
        }

        case CYP_PLAN_PRODUCE_RESULTS:
        {
            CypherPlanProduceResults *pr = (CypherPlanProduceResults *) node;
            for (i = 0; i < pr->column_count; i++)
            {
                if (pr->columns[i].expr &&
                    ast_expr_references_var(pr->columns[i].expr->ast_expr,
                                            var_name))
                    return true;
            }
            break;
        }

        /* Expand/VarExpand read src_var from the input row.
         * If an Expand above the WITH Project uses a variable as its
         * source, that variable is live and must not be pruned.
         * Also check pushed-down WHERE expressions for var references. */
        case CYP_PLAN_EXPAND:
        {
            CypherPlanExpand *exp = (CypherPlanExpand *) node;
            if (exp->src_var && strcmp(exp->src_var, var_name) == 0)
                return true;
            /* edge_var / dst_var are normally OUTPUTS of the Expand, but a
             * variable projected by an earlier WITH and reused in a later
             * pattern is an INPUT the executor reads from the row
             * (edge_already_bound; pre-bound dst).  Pruning such a
             * projection silently drops the binding constraint, so treat a
             * name match as a reference (conservative). */
            if (exp->edge_var && strcmp(exp->edge_var, var_name) == 0)
                return true;
            if (exp->dst_var && strcmp(exp->dst_var, var_name) == 0)
                return true;
            if (exp->dst_where_expr &&
                ast_expr_references_var(exp->dst_where_expr, var_name))
                return true;
            if (exp->edge_where_expr &&
                ast_expr_references_var(exp->edge_where_expr, var_name))
                return true;
            break;
        }

        case CYP_PLAN_VAR_EXPAND:
        {
            CypherPlanVarExpand *vexp = (CypherPlanVarExpand *) node;
            if (vexp->src_var && strcmp(vexp->src_var, var_name) == 0)
                return true;
            /* As for Expand: a bound relationship list reused as the
             * var-length edge variable (MATCH (a)-[rs*]->(b) with rs from
             * an earlier WITH) is read from the input row: pruning the
             * WITH's projection of rs as dead would turn the walk into a
             * free expansion (openCypher TCK Match4 [8]). */
            if (vexp->edge_var && strcmp(vexp->edge_var, var_name) == 0)
                return true;
            if (vexp->dst_var && strcmp(vexp->dst_var, var_name) == 0)
                return true;
            if (vexp->dst_where_expr &&
                ast_expr_references_var(vexp->dst_where_expr, var_name))
                return true;
            if (vexp->edge_where_expr &&
                ast_expr_references_var(vexp->edge_where_expr, var_name))
                return true;
            break;
        }

        /* OPTIONAL, CARTESIAN, UNION have binary children.
         * Must check both subtrees to detect variable references in
         * OPTIONAL MATCH patterns, preventing premature property pruning. */
        case CYP_PLAN_OPTIONAL:
        case CYP_PLAN_CARTESIAN:
        case CYP_PLAN_UNION:
        {
            if (node->right_child &&
                plan_references_var_above_walk(node->right_child, stop_at, var_name, excl, gen))
                return true;
            break;
        }

        /* CALL subquery inner plan may reference outer vars */
        case CYP_PLAN_CALL_SUBQUERY:
        {
            CypherPlanCallSubquery *csq = (CypherPlanCallSubquery *) node;
            if (csq->inner_plan &&
                plan_references_var_above_walk(csq->inner_plan, stop_at, var_name, excl, gen))
                return true;
            break;
        }

        /* SET n.prop = val / SET n[key] = val — target and value exprs
         * may reference variables that must remain live. */
        case CYP_PLAN_SET_PROPERTY:
        {
            CypherPlanSetProp *sp = (CypherPlanSetProp *) node;
            if (sp->target &&
                ast_expr_references_var(sp->target->ast_expr, var_name))
                return true;
            if (sp->value &&
                ast_expr_references_var(sp->value->ast_expr, var_name))
                return true;
            break;
        }

        /* UNWIND <list> AS x reads <list> from the input row.  Without
         * this case the list expression's vars look unreferenced, so
         * dead-variable pruning marks the WITH item as dead and the
         * UNWIND sees a NULL list at runtime. */
        case CYP_PLAN_UNWIND:
        {
            CypherPlanUnwind *uw = (CypherPlanUnwind *) node;
            if (uw->list_expr &&
                ast_expr_references_var(uw->list_expr->ast_expr, var_name))
                return true;
            break;
        }

        /* CREATE (var:Label {props}) — both the binding name and any
         * variables referenced in the property expression must be kept
         * alive in upstream WITH projections. Without this, a query
         * like `WITH x AS n1, y AS n2 CREATE (n1)-[:T]->(n2)` (no
         * RETURN) prunes n1/n2 from the upstream Project, the Project
         * gets eliminated as identity, and the CREATE reads stale slots. */
        case CYP_PLAN_CREATE_NODE:
        {
            CypherPlanCreateNode *cn = (CypherPlanCreateNode *) node;
            if (cn->variable && strcmp(cn->variable, var_name) == 0)
                return true;
            if (cn->properties &&
                ast_expr_references_var(cn->properties, var_name))
                return true;
            break;
        }

        case CYP_PLAN_CREATE_EDGE:
        {
            CypherPlanCreateEdge *ce = (CypherPlanCreateEdge *) node;
            if (ce->variable && strcmp(ce->variable, var_name) == 0)
                return true;
            if (ce->src_var && strcmp(ce->src_var, var_name) == 0)
                return true;
            if (ce->dst_var && strcmp(ce->dst_var, var_name) == 0)
                return true;
            if (ce->properties &&
                ast_expr_references_var(ce->properties, var_name))
                return true;
            break;
        }

        case CYP_PLAN_MERGE_NODE:
        {
            CypherPlanMergeNode *mn = (CypherPlanMergeNode *) node;
            if (mn->variable && strcmp(mn->variable, var_name) == 0)
                return true;
            if (mn->properties &&
                ast_expr_references_var(mn->properties, var_name))
                return true;
            if (mn->rel_variable && strcmp(mn->rel_variable, var_name) == 0)
                return true;
            if (mn->rel_properties &&
                ast_expr_references_var(mn->rel_properties, var_name))
                return true;
            if (mn->end_variable && strcmp(mn->end_variable, var_name) == 0)
                return true;
            if (mn->end_properties &&
                ast_expr_references_var(mn->end_properties, var_name))
                return true;
            /* a path MERGE's match and create read the input row */
            if (mn->path_match &&
                (plan_references_var_above_walk(mn->path_match, stop_at, var_name, excl, gen) ||
                 plan_references_var_above_walk(mn->path_create, stop_at, var_name, excl, gen)))
                return true;
            /* ON CREATE SET / ON MATCH SET read the input row too */
            for (i = 0; i < mn->on_create_count; i++)
                if (plan_references_var_above_walk(mn->on_create_plans[i], stop_at, var_name, excl, gen))
                    return true;
            for (i = 0; i < mn->on_match_count; i++)
                if (plan_references_var_above_walk(mn->on_match_plans[i], stop_at, var_name, excl, gen))
                    return true;
            break;
        }

        case CYP_PLAN_DELETE_NODE:
        case CYP_PLAN_DETACH_DELETE:
        {
            CypherPlanDelete *del = (CypherPlanDelete *) node;
            for (i = 0; i < del->expr_count; i++)
            {
                if (del->exprs[i] &&
                    ast_expr_references_var(del->exprs[i]->ast_expr, var_name))
                    return true;
            }
            break;
        }

        case CYP_PLAN_SET_LABELS:
        {
            CypherPlanSetLabels *sl = (CypherPlanSetLabels *) node;
            if (sl->variable && strcmp(sl->variable, var_name) == 0)
                return true;
            break;
        }

        case CYP_PLAN_REMOVE_PROPERTY:
        {
            CypherPlanRemoveProp *rp = (CypherPlanRemoveProp *) node;
            if (rp->target &&
                ast_expr_references_var(rp->target->ast_expr, var_name))
                return true;
            break;
        }

        case CYP_PLAN_REMOVE_LABELS:
        {
            CypherPlanRemoveLabels *rl = (CypherPlanRemoveLabels *) node;
            if (rl->variable && strcmp(rl->variable, var_name) == 0)
                return true;
            break;
        }

        /* CALL proc(r, ...): the arguments */
        case CYP_PLAN_CALL:
        {
            CypherPlanCall *call = (CypherPlanCall *) node;
            for (i = 0; i < call->arg_count; i++)
                if (call->arg_exprs[i] &&
                    ast_expr_references_var(call->arg_exprs[i]->ast_expr, var_name))
                    return true;
            break;
        }

        /* FOREACH (x IN list | updates): the list and every update */
        case CYP_PLAN_FOREACH:
        {
            CypherPlanForeach *fe = (CypherPlanForeach *) node;
            if (fe->list_expr &&
                ast_expr_references_var(fe->list_expr->ast_expr, var_name))
                return true;
            for (i = 0; i < fe->update_count; i++)
                if (plan_references_var_above_walk(fe->update_plans[i], stop_at, var_name, excl, gen))
                    return true;
            break;
        }

        /* WHEN cond THEN q ELSE q END: the condition and both branches */
        case CYP_PLAN_WHEN_ELSE:
        {
            CypherPlanWhenElse *we = (CypherPlanWhenElse *) node;
            if (we->condition &&
                ast_expr_references_var(we->condition->ast_expr, var_name))
                return true;
            if (plan_references_var_above_walk(we->then_plan, stop_at, var_name, excl, gen) ||
                plan_references_var_above_walk(we->else_plan, stop_at, var_name, excl, gen))
                return true;
            break;
        }

        case CYP_PLAN_ANN_SEARCH:
        {
            CypherPlanAnnSearch *ann = (CypherPlanAnnSearch *) node;
            if (ann->query_vec_expr &&
                ast_expr_references_var(ann->query_vec_expr, var_name))
                return true;
            break;
        }

        case CYP_PLAN_LOAD_CSV:
        {
            CypherPlanLoadCsv *lc = (CypherPlanLoadCsv *) node;
            if (lc->url_expr &&
                ast_expr_references_var(lc->url_expr->ast_expr, var_name))
                return true;
            break;
        }

        case CYP_PLAN_LOAD_JSONL:
        {
            CypherPlanLoadJsonl *lj = (CypherPlanLoadJsonl *) node;
            if (lj->path_expr &&
                ast_expr_references_var(lj->path_expr->ast_expr, var_name))
                return true;
            break;
        }

        default:
            break;
    }

    /* Recurse into child (toward stop_at) */
    return plan_references_var_above_walk(node->child, stop_at, var_name, excl, gen);
}

/* The walk's entry with a conjunct to ignore: a walk of its own, so its
 * visit marks are fresh. */
static bool
plan_references_var_above_excl(CypherPlanNode *node, CypherPlanNode *stop_at,
                               const char *var_name, CypherAstNode *excl)
{
    return plan_references_var_above_walk(node, stop_at, var_name, excl, ++plan_walk_gen);
}

static bool
plan_references_var_above(CypherPlanNode *node, CypherPlanNode *stop_at,
                          const char *var_name)
{
    return plan_references_var_above_excl(node, stop_at, var_name, NULL);
}

static bool
name_in(const char *var_name, const char *s)
{
    return s != NULL && strcmp(s, var_name) == 0;
}

static bool
name_in_list(const char *var_name, char **names, int n)
{
    int         i;

    for (i = 0; names != NULL && i < n; i++)
        if (name_in(var_name, names[i]))
            return true;
    return false;
}

/* Does the node bind var_name: write it into its rows' slot as a pattern
 * variable, a path, an UNWIND or LOAD row, a CREATE / MERGE variable, a
 * CALL column, a subquery's RETURN, or a projection's alias? */
static bool
plan_node_binds_var(CypherPlanNode *node, const char *var_name)
{
    int         i;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    switch (node->tag)
    {
        case CYP_PLAN_SCAN_NODES:
            return name_in(var_name, ((CypherPlanScanNodes *) node)->variable);
        case CYP_PLAN_ANN_SEARCH:
            return name_in(var_name, ((CypherPlanAnnSearch *) node)->variable);
        case CYP_PLAN_EXPAND:
            {
                CypherPlanExpand *e = (CypherPlanExpand *) node;

                return name_in(var_name, e->dst_var) ||
                    name_in(var_name, e->edge_var) ||
                    name_in(var_name, e->path_var);
            }
        case CYP_PLAN_VAR_EXPAND:
            {
                CypherPlanVarExpand *e = (CypherPlanVarExpand *) node;

                return name_in(var_name, e->dst_var) ||
                    name_in(var_name, e->edge_var) ||
                    name_in(var_name, e->path_var);
            }
        case CYP_PLAN_UNWIND:
            return name_in(var_name, ((CypherPlanUnwind *) node)->alias);
        case CYP_PLAN_LOAD_CSV:
            return name_in(var_name, ((CypherPlanLoadCsv *) node)->alias);
        case CYP_PLAN_LOAD_JSONL:
            return name_in(var_name, ((CypherPlanLoadJsonl *) node)->alias);
        case CYP_PLAN_CREATE_NODE:
            return name_in(var_name, ((CypherPlanCreateNode *) node)->variable);
        case CYP_PLAN_CREATE_EDGE:
            return name_in(var_name, ((CypherPlanCreateEdge *) node)->variable);
        case CYP_PLAN_MERGE_NODE:
            {
                CypherPlanMergeNode *m = (CypherPlanMergeNode *) node;
                CypherPlanNode *c;

                /* a path MERGE binds what its CREATE would */
                for (c = m->path_create; c != NULL; c = c->child)
                    if (plan_node_binds_var(c, var_name))
                        return true;
                return name_in(var_name, m->variable) ||
                    name_in(var_name, m->rel_variable) ||
                    name_in(var_name, m->end_variable) ||
                    name_in(var_name, m->path_var);
            }
        case CYP_PLAN_CALL:
            {
                CypherPlanCall *c = (CypherPlanCall *) node;

                return name_in_list(var_name, c->yield_items, c->yield_count) ||
                    name_in_list(var_name, c->declared_yield_names,
                                 c->declared_yield_count);
            }
        case CYP_PLAN_CALL_SUBQUERY:
            {
                CypherPlanCallSubquery *c = (CypherPlanCallSubquery *) node;

                return name_in_list(var_name, c->return_aliases, c->return_count);
            }
        case CYP_PLAN_WHEN_ELSE:
            {
                CypherPlanWhenElse *we = (CypherPlanWhenElse *) node;

                return name_in_list(var_name, we->return_aliases, we->return_count);
            }
        case CYP_PLAN_PROJECT:
            {
                CypherPlanProject *pj = (CypherPlanProject *) node;

                for (i = 0; i < pj->item_count; i++)
                    if (name_in(var_name, pj->items[i].alias))
                        return true;
                return false;
            }
        case CYP_PLAN_AGGREGATE:
            {
                CypherPlanAggregate *ag = (CypherPlanAggregate *) node;

                for (i = 0; i < ag->group_count; i++)
                    if (name_in(var_name, ag->group_keys[i].alias))
                        return true;
                for (i = 0; i < ag->agg_count; i++)
                    if (name_in(var_name, ag->agg_items[i].alias))
                        return true;
                return false;
            }
        default:
            return false;
    }
}

/*
 * Does the subtree under node (down to stop_at, exclusive) read or bind
 * var_name?  A name a WITH drops can hold a stale value in the WITH's rows
 * only if the plan below it mentions the name; it matters above only if
 * the plan above mentions it again.
 */
static bool
plan_mentions_var(CypherPlanNode *node, CypherPlanNode *stop_at,
                  const char *var_name)
{
    List       *todo;
    HTAB       *seen;
    bool        found = false;

    if (plan_references_var_above(node, stop_at, var_name))
        return true;
    todo = list_make1(node);
    seen = plan_visit_set();
    while (todo != NIL && !found)
    {
        CypherPlanNode *n = (CypherPlanNode *) linitial(todo);

        todo = list_delete_first(todo);
        if (n == NULL || n == stop_at || !plan_visit_first(seen, n))
            continue;
        if (plan_node_binds_var(n, var_name))
            found = true;
        if (n->child)
            todo = lappend(todo, n->child);
        if (n->right_child)
            todo = lappend(todo, n->right_child);
    }
    list_free(todo);
    hash_destroy(seen);
    return found;
}

/* Props-aware twin of plan_references_var_above.  Same plan-tree
 * walk, same stop_at semantics, but uses ast_expr_needs_var_props
 * at each AST-bearing node — so id(var), elementid(var), count(var)
 * and var IS [NOT] NULL don't count as references that would force the
 * upstream Expand to fetch the destination's or the edge's properties.
 *
 * Used only by the column pruning pass, for an Expand's destination
 * and edge; other call sites stay on the broad reference check.
 *
 * A node kind with no case here is answered by the reference walk for
 * that node alone, so any reference counts as a property read: a kind
 * that walk learns is never a place this one prunes a read it cannot
 * see. */
static bool
plan_references_var_props_above_walk(CypherPlanNode *node, CypherPlanNode *stop_at,
                                const char *var_name,
                                     uint64 gen)
{
    int i;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (node == NULL || node == stop_at)
        return false;
    /* Each node is read once per question: the plan is a graph, not a
     * tree (an OPTIONAL MATCH's right side ends at the same input as its
     * own child), and a node's answer rests on the node alone, so a
     * second path to it would only ask again what the first answered:
     * no, or the walk would have ended. */
    if (!plan_walk_first(node, gen))
        return false;

    switch (node->tag)
    {
        case CYP_PLAN_PROJECT:
        {
            CypherPlanProject *proj = (CypherPlanProject *) node;
            if (proj->return_star)
                return true;
            for (i = 0; i < proj->item_count; i++)
            {
                if (proj->item_dead && proj->item_dead[i])
                    continue;
                if (proj->items[i].expr &&
                    ast_expr_needs_var_props(proj->items[i].expr->ast_expr,
                                             var_name))
                    return true;
            }
            break;
        }

        case CYP_PLAN_FILTER:
        {
            CypherPlanFilter *flt = (CypherPlanFilter *) node;
            if (flt->predicate &&
                ast_expr_needs_var_props(flt->predicate->ast_expr, var_name))
                return true;
            break;
        }

        case CYP_PLAN_SORT:
        {
            CypherPlanSort *srt = (CypherPlanSort *) node;
            for (i = 0; i < srt->spec_count; i++)
            {
                if (srt->specs[i].expr &&
                    ast_expr_needs_var_props(srt->specs[i].expr->ast_expr,
                                             var_name))
                    return true;
            }
            break;
        }

        case CYP_PLAN_AGGREGATE:
        {
            CypherPlanAggregate *agg = (CypherPlanAggregate *) node;
            for (i = 0; i < agg->group_count; i++)
            {
                if (agg->group_keys[i].expr &&
                    ast_expr_needs_var_props(agg->group_keys[i].expr->ast_expr,
                                             var_name))
                    return true;
            }
            for (i = 0; i < agg->agg_count; i++)
            {
                /* collect(v) of a list only counted or probed above */
                if (agg->item_identity_only != NULL && agg->item_identity_only[i])
                    continue;
                if (agg->agg_items[i].expr &&
                    ast_expr_needs_var_props(agg->agg_items[i].expr->ast_expr,
                                             var_name))
                    return true;
            }
            break;
        }

        case CYP_PLAN_PRODUCE_RESULTS:
        {
            CypherPlanProduceResults *pr = (CypherPlanProduceResults *) node;
            for (i = 0; i < pr->column_count; i++)
            {
                if (pr->columns[i].expr &&
                    ast_expr_needs_var_props(pr->columns[i].expr->ast_expr,
                                             var_name))
                    return true;
            }
            break;
        }

        case CYP_PLAN_EXPAND:
        {
            CypherPlanExpand *exp = (CypherPlanExpand *) node;
            /* Reading the var as a downstream Expand src means its
             * full row including properties is needed — keep this as
             * a strict reference. */
            if (exp->src_var && strcmp(exp->src_var, var_name) == 0)
                return true;
            if (exp->dst_where_expr &&
                ast_expr_needs_var_props(exp->dst_where_expr, var_name))
                return true;
            if (exp->edge_where_expr &&
                ast_expr_needs_var_props(exp->edge_where_expr, var_name))
                return true;
            break;
        }

        case CYP_PLAN_VAR_EXPAND:
        {
            CypherPlanVarExpand *vexp = (CypherPlanVarExpand *) node;
            if (vexp->src_var && strcmp(vexp->src_var, var_name) == 0)
                return true;
            if (vexp->dst_where_expr &&
                ast_expr_needs_var_props(vexp->dst_where_expr, var_name))
                return true;
            if (vexp->edge_where_expr &&
                ast_expr_needs_var_props(vexp->edge_where_expr, var_name))
                return true;
            break;
        }

        case CYP_PLAN_OPTIONAL:
        case CYP_PLAN_CARTESIAN:
        case CYP_PLAN_UNION:
        {
            if (node->right_child &&
                plan_references_var_props_above_walk(node->right_child, stop_at,
                                                var_name, gen))
                return true;
            break;
        }

        case CYP_PLAN_CALL_SUBQUERY:
        {
            CypherPlanCallSubquery *csq = (CypherPlanCallSubquery *) node;
            if (csq->inner_plan &&
                plan_references_var_props_above_walk(csq->inner_plan, stop_at,
                                                var_name, gen))
                return true;
            break;
        }

        case CYP_PLAN_SET_PROPERTY:
        {
            CypherPlanSetProp *sp = (CypherPlanSetProp *) node;
            if (sp->target &&
                ast_expr_needs_var_props(sp->target->ast_expr, var_name))
                return true;
            if (sp->value &&
                ast_expr_needs_var_props(sp->value->ast_expr, var_name))
                return true;
            break;
        }

        /* CREATE (n:Label {props}) — properties expr may read var.prop
         * (or var itself).  Without this, optimize_skip_dst_props
         * strips intermediate node props that the CREATE map needs. */
        case CYP_PLAN_CREATE_NODE:
        {
            CypherPlanCreateNode *cn = (CypherPlanCreateNode *) node;
            if (cn->properties &&
                ast_expr_needs_var_props(cn->properties, var_name))
                return true;
            break;
        }

        case CYP_PLAN_CREATE_EDGE:
        {
            CypherPlanCreateEdge *ce = (CypherPlanCreateEdge *) node;
            if (ce->properties &&
                ast_expr_needs_var_props(ce->properties, var_name))
                return true;
            break;
        }

        case CYP_PLAN_MERGE_NODE:
        {
            CypherPlanMergeNode *mn = (CypherPlanMergeNode *) node;
            if (mn->properties &&
                ast_expr_needs_var_props(mn->properties, var_name))
                return true;
            if (mn->rel_properties &&
                ast_expr_needs_var_props(mn->rel_properties, var_name))
                return true;
            if (mn->end_properties &&
                ast_expr_needs_var_props(mn->end_properties, var_name))
                return true;
            if (mn->path_match &&
                (plan_references_var_props_above_walk(mn->path_match, stop_at, var_name, gen) ||
                 plan_references_var_props_above_walk(mn->path_create, stop_at, var_name, gen)))
                return true;
            for (i = 0; i < mn->on_create_count; i++)
                if (plan_references_var_props_above_walk(mn->on_create_plans[i], stop_at, var_name, gen))
                    return true;
            for (i = 0; i < mn->on_match_count; i++)
                if (plan_references_var_props_above_walk(mn->on_match_plans[i], stop_at, var_name, gen))
                    return true;
            break;
        }

        case CYP_PLAN_DELETE_NODE:
        case CYP_PLAN_DETACH_DELETE:
        {
            CypherPlanDelete *del = (CypherPlanDelete *) node;
            for (i = 0; i < del->expr_count; i++)
            {
                if (del->exprs[i] &&
                    ast_expr_needs_var_props(del->exprs[i]->ast_expr, var_name))
                    return true;
            }
            break;
        }

        case CYP_PLAN_REMOVE_PROPERTY:
        {
            CypherPlanRemoveProp *rp = (CypherPlanRemoveProp *) node;
            if (rp->target &&
                ast_expr_needs_var_props(rp->target->ast_expr, var_name))
                return true;
            break;
        }

        /* UNWIND keys(r) AS k, UNWIND [p] AS x: the list reads them */
        case CYP_PLAN_UNWIND:
        {
            CypherPlanUnwind *uw = (CypherPlanUnwind *) node;
            if (uw->list_expr &&
                ast_expr_needs_var_props(uw->list_expr->ast_expr, var_name))
                return true;
            break;
        }

        /* A correlated anchor's inline map or pushed WHERE,
         * MATCH (q {t: p.t}), reads the input variable's properties. */
        case CYP_PLAN_SCAN_NODES:
        {
            CypherPlanScanNodes *scan = (CypherPlanScanNodes *) node;
            if (scan->inline_props &&
                ast_expr_needs_var_props(scan->inline_props, var_name))
                return true;
            if (scan->scan_where_expr &&
                ast_expr_needs_var_props(scan->scan_where_expr, var_name))
                return true;
            break;
        }

        /* SET n:L and REMOVE n:L write the labels by identity, but the
         * value they publish as n's new one is the row's value with its
         * labels changed: every other slot holding that node takes it
         * (cypher_row_refresh_written), so a value built without
         * properties would strip them there too.  The node they write
         * keeps its properties; any other node is not read. */
        case CYP_PLAN_SET_LABELS:
        {
            CypherPlanSetLabels *sl = (CypherPlanSetLabels *) node;

            if (sl->variable != NULL && strcmp(sl->variable, var_name) == 0)
                return true;
            break;
        }
        case CYP_PLAN_REMOVE_LABELS:
        {
            CypherPlanRemoveLabels *rl = (CypherPlanRemoveLabels *) node;

            if (rl->variable != NULL && strcmp(rl->variable, var_name) == 0)
                return true;
            break;
        }

        default:
            if (plan_references_var_above(node, node->child, var_name))
                return true;
            break;
    }

    return plan_references_var_props_above_walk(node->child, stop_at, var_name, gen);
}

static bool
plan_references_var_props_above(CypherPlanNode *node, CypherPlanNode *stop_at, const char *var_name)
{
    return plan_references_var_props_above_walk(node, stop_at, var_name, ++plan_walk_gen);
}

/* ----------------------------------------------------------------
 * optimize_collect_identity: a node collected only to be counted or
 * probed by identity needs no properties.
 *
 * An Aggregate item collect(v) AS x whose x every node above reads only
 * as size(x), x IS [NOT] NULL, or size([e IN x WHERE pred]) with pred
 * using e only as a property-less pattern node, through id(e) or as
 * e IS [NOT] NULL -- passed on by Projects under its own name -- never
 * shows v's properties: the list's length and the elements' identities
 * are the same for the minimal node.  The item is marked, and the props
 * walk (plan_references_var_props_above) does not count it as a use of
 * v, so v's Expand may skip the properties.  Anything else above -- x
 * returned (passed by the RETURN projection, or no RETURN projection
 * above the Aggregate), sorted, compared, grouped, renamed, a node of
 * another kind -- leaves the item unmarked.
 * ---------------------------------------------------------------- */

/* pat's use of e: only as a node pattern without properties. */
static bool
lv_pattern_node_only(CypherAstNode *pat, const char *e)
{
    int         i;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (pat == NULL)
        return true;
    if (pat->tag == CYP_AST_PATTERN)
    {
        CypherAstPattern *pp = (CypherAstPattern *) pat;

        for (i = 0; i < pp->paths.count; i++)
            if (!lv_pattern_node_only(pp->paths.items[i], e))
                return false;
        return true;
    }
    if (pat->tag != CYP_AST_PATTERN_PATH)
        return !ast_expr_references_var(pat, e);
    {
        CypherAstPatternPath *path = (CypherAstPatternPath *) pat;

        if (path->variable != NULL && strcmp(path->variable, e) == 0)
            return false;
        for (i = 0; i < path->elements.count; i++)
        {
            CypherAstNode *el = path->elements.items[i];

            if (el->tag == CYP_AST_NODE_PATTERN)
            {
                CypherAstNodePattern *np = (CypherAstNodePattern *) el;

                if (np->properties != NULL &&
                    ((np->variable != NULL && strcmp(np->variable, e) == 0) ||
                     ast_expr_references_var(np->properties, e)))
                    return false;
            }
            else if (el->tag == CYP_AST_REL_PATTERN)
            {
                CypherAstRelPattern *rp = (CypherAstRelPattern *) el;

                if ((rp->variable != NULL && strcmp(rp->variable, e) == 0) ||
                    (rp->properties != NULL && ast_expr_references_var(rp->properties, e)) ||
                    (rp->min_hops != NULL && ast_expr_references_var(rp->min_hops, e)) ||
                    (rp->max_hops != NULL && ast_expr_references_var(rp->max_hops, e)))
                    return false;
            }
            else
                return false;
        }
        return true;
    }
}

/* expr's use of the element e: identity only. */
static bool
lv_elem_ok(CypherAstNode *expr, const char *e)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL)
        return true;
    switch (expr->tag)
    {
        case CYP_AST_EXISTS_SUBQUERY:
        {
            CypherAstExistsSubquery *sq = (CypherAstExistsSubquery *) expr;

            if (sq->inner_query != NULL || sq->match_clauses.count != 0 ||
                sq->where != NULL || sq->pattern == NULL)
                return !ast_expr_references_var(expr, e);
            return lv_pattern_node_only(sq->pattern, e);
        }
        case CYP_AST_BINARY_OP:
        case CYP_AST_COMPARISON:
        {
            CypherAstBinaryOp *op = (CypherAstBinaryOp *) expr;

            return lv_elem_ok(op->left, e) && lv_elem_ok(op->right, e);
        }
        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *op = (CypherAstUnaryOp *) expr;

            if (op->op == CYP_UNARY_IS_NULL || op->op == CYP_UNARY_IS_NOT_NULL)
                return !ast_expr_needs_var_props(expr, e);
            return lv_elem_ok(op->operand, e);
        }
        default:
            return !ast_expr_needs_var_props(expr, e);
    }
}

/* expr's use of the list x: counted, or probed element by element. */
static bool
lv_list_ok(CypherAstNode *expr, const char *x)
{
    int         i;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL || !ast_expr_references_var(expr, x))
        return true;
    switch (expr->tag)
    {
        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) expr;

            if (fc->func_name != NULL && pg_strcasecmp(fc->func_name, "size") == 0 &&
                fc->args.count == 1 && fc->args.items[0] != NULL)
            {
                CypherAstNode *a = fc->args.items[0];

                if (a->tag == CYP_AST_IDENT && strcmp(((CypherAstIdent *) a)->name, x) == 0)
                    return true;
                if (a->tag == CYP_AST_LIST_COMP)
                {
                    CypherAstListComp *lc = (CypherAstListComp *) a;

                    if (lc->list_expr != NULL && lc->list_expr->tag == CYP_AST_IDENT &&
                        strcmp(((CypherAstIdent *) lc->list_expr)->name, x) == 0 &&
                        lc->variable != NULL && strcmp(lc->variable, x) != 0)
                        return lc->map_expr == NULL &&
                               lv_elem_ok(lc->where_expr, lc->variable) &&
                               !ast_expr_references_var(lc->where_expr, x);
                }
            }
            /* any other function sees only what its arguments make of
             * x -- counts, when each of them is fine */
            for (i = 0; i < fc->args.count; i++)
                if (!lv_list_ok(fc->args.items[i], x))
                    return false;
            return true;
        }
        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *op = (CypherAstUnaryOp *) expr;

            if ((op->op == CYP_UNARY_IS_NULL || op->op == CYP_UNARY_IS_NOT_NULL) &&
                op->operand != NULL && op->operand->tag == CYP_AST_IDENT &&
                strcmp(((CypherAstIdent *) op->operand)->name, x) == 0)
                return true;
            return lv_list_ok(op->operand, x);
        }
        case CYP_AST_BINARY_OP:
        case CYP_AST_COMPARISON:
        {
            CypherAstBinaryOp *op = (CypherAstBinaryOp *) expr;

            return lv_list_ok(op->left, x) && lv_list_ok(op->right, x);
        }
        default:
            return false;
    }
}

/* Marks the collect items of Aggregate agg whose list the nodes above
 * it -- path[0..n), root first, a RETURN projection among them -- read
 * only as lv_list_ok allows. */
static void
lv_mark_aggregate(CypherPlanAggregate *agg, CypherPlanNode **path, int n)
{
    int         i, j, k;

    for (i = 0; i < agg->agg_count; i++)
    {
        CypherAstNode *e = agg->agg_items[i].expr ? agg->agg_items[i].expr->ast_expr : NULL;
        CypherAstFuncCall *fc = (CypherAstFuncCall *) e;
        const char *x = agg->agg_items[i].alias;
        bool        ok = true;
        bool        saw_return = false;

        if (e == NULL || e->tag != CYP_AST_FUNC_CALL || x == NULL ||
            fc->func_name == NULL || pg_strcasecmp(fc->func_name, "collect") != 0 ||
            fc->distinct || fc->args.count != 1 || fc->args.items[0] == NULL ||
            fc->args.items[0]->tag != CYP_AST_IDENT)
            continue;
        for (j = 0; ok && j < n; j++)
        {
            CypherPlanNode *nd = path[j];

            if (nd->right_child != NULL)
            {
                ok = false;
                break;
            }
            switch (nd->tag)
            {
                case CYP_PLAN_PRODUCE_RESULTS:
                {
                    CypherPlanProduceResults *pr = (CypherPlanProduceResults *) nd;

                    for (k = 0; ok && k < pr->column_count; k++)
                        ok = lv_list_ok(pr->columns[k].expr ? pr->columns[k].expr->ast_expr : NULL, x);
                    break;
                }
                case CYP_PLAN_LIMIT:
                case CYP_PLAN_SKIP:
                    break;
                case CYP_PLAN_FILTER:
                {
                    CypherPlanFilter *f = (CypherPlanFilter *) nd;

                    ok = lv_list_ok(f->predicate ? f->predicate->ast_expr : NULL, x);
                    break;
                }
                case CYP_PLAN_SORT:
                {
                    CypherPlanSort *st = (CypherPlanSort *) nd;

                    for (k = 0; ok && k < st->spec_count; k++)
                        ok = lv_list_ok(st->specs[k].expr ? st->specs[k].expr->ast_expr : NULL, x);
                    break;
                }
                case CYP_PLAN_PROJECT:
                {
                    CypherPlanProject *pj = (CypherPlanProject *) nd;

                    if (pj->return_star)
                    {
                        ok = false;
                        break;
                    }
                    if (pj->is_final_return)
                        saw_return = true;
                    for (k = 0; ok && k < pj->item_count; k++)
                    {
                        CypherAstNode *ie = pj->items[k].expr ? pj->items[k].expr->ast_expr : NULL;
                        const char *a = pj->items[k].alias;

                        /* a WITH passes x on; RETURN passing it returns it */
                        if (!pj->is_final_return && ie != NULL && ie->tag == CYP_AST_IDENT &&
                            strcmp(((CypherAstIdent *) ie)->name, x) == 0 &&
                            (a == NULL || strcmp(a, x) == 0))
                            continue;
                        if (a != NULL && strcmp(a, x) == 0)
                            ok = false;
                        else
                            ok = lv_list_ok(ie, x);
                    }
                    break;
                }
                case CYP_PLAN_AGGREGATE:
                {
                    CypherPlanAggregate *ag = (CypherPlanAggregate *) nd;

                    for (k = 0; ok && k < ag->group_count; k++)
                        ok = lv_list_ok(ag->group_keys[k].expr ? ag->group_keys[k].expr->ast_expr : NULL, x) &&
                             (ag->group_keys[k].alias == NULL || strcmp(ag->group_keys[k].alias, x) != 0);
                    for (k = 0; ok && k < ag->agg_count; k++)
                        ok = lv_list_ok(ag->agg_items[k].expr ? ag->agg_items[k].expr->ast_expr : NULL, x) &&
                             (ag->agg_items[k].alias == NULL || strcmp(ag->agg_items[k].alias, x) != 0);
                    break;
                }
                default:
                    ok = false;
                    break;
            }
        }
        /* ProduceResults names no columns: without a RETURN projection
         * above, the rows returned are this Aggregate's own */
        if (ok && saw_return)
        {
            if (agg->item_identity_only == NULL)
                agg->item_identity_only = palloc0(sizeof(bool) * agg->agg_count);
            agg->item_identity_only[i] = true;
        }
    }
}

static void
optimize_collect_identity(CypherPlanNode *root)
{
    CypherPlanNode *path[64];
    CypherPlanNode *walk;
    int         n = 0;

    for (walk = root; walk != NULL && n < (int) lengthof(path); walk = walk->child)
    {
        if (walk->tag == CYP_PLAN_AGGREGATE)
            lv_mark_aggregate((CypherPlanAggregate *) walk, path, n);
        path[n++] = walk;
    }
}

static CypherPlanNode *
find_bottom_scan(CypherPlanNode *node)
{
    /* Walk down through Project only to find ScanNodes: a LIMIT above
     * a Project bounds exactly the rows the scan returns, so the scan's
     * SQL LIMIT is the same answer.  Everything else blocks.  Aggregate
     * and Distinct: the LIMIT bounds groups or distinct values, not
     * input rows -- a scan LIMIT under them fed max(n.id) LIMIT 1 the
     * first row and DISTINCT ... LIMIT 5 five rows.  SKIP: the scan must
     * return skip+limit rows (the caller handles the literal case).
     * Sort: rows arrive in storage order, not sort order, so LIMIT at
     * the scan would discard rows that belong in the sorted top-N.
     * Filter: rows may be rejected above the scan. */
    while (node != NULL)
    {
        switch (node->tag)
        {
            case CYP_PLAN_SCAN_NODES:
                return node;
            case CYP_PLAN_PROJECT:
                node = node->child;
                break;
            default:
                return NULL;
        }
    }
    return NULL;
}

/*
 * push_filter_conjuncts_to_target: Push individual conjuncts of a Filter
 * predicate into Expand or ScanNodes targets.  Handles AND by recursing
 * into both sides.  Each pushable conjunct is appended to the target's
 * where expression (dst_where_expr, edge_where_expr, or scan_where_expr).
 *
 * The Filter node is kept for correctness — pushed predicates are
 * evaluated redundantly in SQL (early) and in the Filter (safety net).
 *
 * `from` is the Filter's child; the caller walked from it through
 * Projects and Distincts down to `target`.  A conjunct is pushed only
 * where every name it reads means what it means at the Filter: not past a
 * Project that ends the scope of one (plan_chain_ends_scope), nor, deeper,
 * past one the finders stop at.
 *
 * NebulaGraph calls this rule PushFilterDownAppendVerticesRule.
 */
static void
push_filter_conjuncts_to_target(CypherAstNode *pred, CypherPlanNode *target,
                                CypherPlanNode *from)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (!pred || !target)
        return;

    /* AND: recurse on both sides */
    if (pred->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop = (CypherAstBinaryOp *) pred;
        if (bop->op == CYP_OP_AND)
        {
            push_filter_conjuncts_to_target(bop->left, target, from);
            push_filter_conjuncts_to_target(bop->right, target, from);
            return;
        }
    }

    /* A conjunct reading a name whose scope ends between the Filter and
     * the target stays in the Filter. */
    if (plan_chain_ends_scope(from, target, pred))
        return;

    if (pred->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop = (CypherAstBinaryOp *) pred;

        /* OR — push as a whole unit if all branches
         * reference the same variable and every leaf is pushable, so an
         * OR in a Filter above a Project reaches the scan or Expand
         * below. */
        if (bop->op == CYP_OP_OR)
        {
            const char *var_name = NULL;
            if (or_all_pushable_same_var(pred, &var_name))
            {
                /* Push the complete OR expression to the matching target */
                if (target->tag == CYP_PLAN_EXPAND)
                {
                    CypherPlanExpand *exp = (CypherPlanExpand *) target;

                    if (exp->dst_var && strcmp(exp->dst_var, var_name) == 0)
                    {
                        if (exp->dst_where_expr == NULL)
                            exp->dst_where_expr = pred;
                        else
                            exp->dst_where_expr = make_and_node(
                                exp->dst_where_expr, pred);
                        return;
                    }
                    if (exp->edge_var && strcmp(exp->edge_var, var_name) == 0)
                    {
                        if (exp->edge_where_expr == NULL)
                            exp->edge_where_expr = pred;
                        else
                            exp->edge_where_expr = make_and_node(
                                exp->edge_where_expr, pred);
                        return;
                    }
                    if (exp->src_var && strcmp(exp->src_var, var_name) == 0)
                    {
                        CypherPlanScanNodes *scan = find_scan_for_var(target,
                                                                      var_name, pred);
                        if (scan)
                        {
                            if (scan->scan_where_expr == NULL)
                                scan->scan_where_expr = pred;
                            else
                                scan->scan_where_expr = make_and_node(
                                    scan->scan_where_expr, pred);
                        }
                        return;
                    }
                }
                else if (target->tag == CYP_PLAN_VAR_EXPAND)
                {
                    CypherPlanVarExpand *vexp = (CypherPlanVarExpand *) target;

                    if (vexp->dst_var && strcmp(vexp->dst_var, var_name) == 0)
                    {
                        if (vexp->dst_where_expr == NULL)
                            vexp->dst_where_expr = pred;
                        else
                            vexp->dst_where_expr = make_and_node(
                                vexp->dst_where_expr, pred);
                        return;
                    }
                }
                else if (target->tag == CYP_PLAN_SCAN_NODES)
                {
                    CypherPlanScanNodes *scan = (CypherPlanScanNodes *) target;

                    if (scan->variable && strcmp(scan->variable, var_name) == 0)
                    {
                        if (scan->scan_where_expr == NULL)
                            scan->scan_where_expr = pred;
                        else
                            scan->scan_where_expr = make_and_node(
                                scan->scan_where_expr, pred);
                        return;
                    }
                }

                /* Try deeper in the plan tree */
                {
                    CypherPlanExpand *deep_exp = find_expand_for_dst_var(target,
                                                                         var_name, pred);
                    if (deep_exp)
                    {
                        if (deep_exp->dst_where_expr == NULL)
                            deep_exp->dst_where_expr = pred;
                        else
                            deep_exp->dst_where_expr = make_and_node(
                                deep_exp->dst_where_expr, pred);
                        return;
                    }
                }

                /* Try ScanNodes deeper in tree */
                {
                    CypherPlanScanNodes *deep_scan = find_scan_for_var(target,
                                                                       var_name, pred);
                    if (deep_scan)
                    {
                        if (deep_scan->scan_where_expr == NULL)
                            deep_scan->scan_where_expr = pred;
                        else
                            deep_scan->scan_where_expr = make_and_node(
                                deep_scan->scan_where_expr, pred);
                        return;
                    }
                }
            }
            /* Cross-variable OR: can't push, leave as Filter */
            return;
        }
    }

    /* Extract the variable name from this predicate */
    {
        const char *var_name = NULL;

        if (!extract_leaf_predicate_var(pred, &var_name) &&
            !extract_bound_list_in_var(pred, &var_name))
            return;  /* not a pushable predicate pattern */

        /* Try to push into Expand dst_where_expr or edge_where_expr */
        if (target->tag == CYP_PLAN_EXPAND)
        {
            CypherPlanExpand *exp = (CypherPlanExpand *) target;

            if (exp->dst_var && strcmp(exp->dst_var, var_name) == 0)
            {
                if (exp->dst_where_expr == NULL)
                    exp->dst_where_expr = pred;
                else
                    exp->dst_where_expr = make_and_node(exp->dst_where_expr,
                                                        pred);
                return;
            }
            if (exp->edge_var && strcmp(exp->edge_var, var_name) == 0)
            {
                if (exp->edge_where_expr == NULL)
                    exp->edge_where_expr = pred;
                else
                    exp->edge_where_expr = make_and_node(exp->edge_where_expr,
                                                         pred);
                return;
            }
            /* Try source variable — push into child ScanNodes */
            if (exp->src_var && strcmp(exp->src_var, var_name) == 0)
            {
                CypherPlanScanNodes *scan = find_scan_for_var(target,
                                                              var_name, pred);
                if (scan)
                {
                    if (scan->scan_where_expr == NULL)
                        scan->scan_where_expr = pred;
                    else
                        scan->scan_where_expr = make_and_node(
                            scan->scan_where_expr, pred);
                }
                return;
            }
        }
        /* Try VarExpand */
        else if (target->tag == CYP_PLAN_VAR_EXPAND)
        {
            CypherPlanVarExpand *vexp = (CypherPlanVarExpand *) target;

            if (vexp->dst_var && strcmp(vexp->dst_var, var_name) == 0)
            {
                if (vexp->dst_where_expr == NULL)
                    vexp->dst_where_expr = pred;
                else
                    vexp->dst_where_expr = make_and_node(
                        vexp->dst_where_expr, pred);
                return;
            }
        }
        /* Try ScanNodes */
        else if (target->tag == CYP_PLAN_SCAN_NODES)
        {
            CypherPlanScanNodes *scan = (CypherPlanScanNodes *) target;

            if (scan->variable && strcmp(scan->variable, var_name) == 0)
            {
                if (scan->scan_where_expr == NULL)
                    scan->scan_where_expr = pred;
                else
                    scan->scan_where_expr = make_and_node(
                        scan->scan_where_expr, pred);
                return;
            }
        }

        /* Target doesn't match — try recursing into its child tree.
         * This handles chains like Expand → Expand → ScanNodes
         * where the predicate references a deeper node. */
        {
            CypherPlanExpand *deep_exp = find_expand_for_dst_var(target,
                                                                 var_name, pred);
            if (deep_exp)
            {
                if (deep_exp->dst_where_expr == NULL)
                    deep_exp->dst_where_expr = pred;
                else
                    deep_exp->dst_where_expr = make_and_node(
                        deep_exp->dst_where_expr, pred);
                return;
            }
        }
        /* Deep search for edge variable predicates.
         * When a predicate references an edge variable (r.since > 2020)
         * and the immediate target doesn't match, search deeper in the
         * plan tree for an Expand whose edge_var matches. This ensures
         * edge property indexes are utilized when predicates come from
         * nested WITH scopes or CALL {} subqueries. */
        {
            CypherPlanExpand *deep_edge = find_expand_for_edge_var(target,
                                                                    var_name, pred);
            if (deep_edge)
            {
                if (deep_edge->edge_where_expr == NULL)
                    deep_edge->edge_where_expr = pred;
                else
                    deep_edge->edge_where_expr = make_and_node(
                        deep_edge->edge_where_expr, pred);
                return;
            }
        }
        /* Deep search for VarExpand edge/dst predicates. */
        {
            CypherPlanVarExpand *deep_vexp = find_varexpand_for_edge_var(
                target, var_name, pred);
            if (deep_vexp)
            {
                if (deep_vexp->edge_where_expr == NULL)
                    deep_vexp->edge_where_expr = pred;
                else
                    deep_vexp->edge_where_expr = make_and_node(
                        deep_vexp->edge_where_expr, pred);
                return;
            }
        }
        {
            CypherPlanVarExpand *deep_vdst = find_varexpand_for_dst_var(
                target, var_name, pred);
            if (deep_vdst)
            {
                if (deep_vdst->dst_where_expr == NULL)
                    deep_vdst->dst_where_expr = pred;
                else
                    deep_vdst->dst_where_expr = make_and_node(
                        deep_vdst->dst_where_expr, pred);
                return;
            }
        }
        {
            CypherPlanScanNodes *deep_scan = find_scan_for_var(target,
                                                               var_name, pred);
            if (deep_scan)
            {
                if (deep_scan->scan_where_expr == NULL)
                    deep_scan->scan_where_expr = pred;
                else
                    deep_scan->scan_where_expr = make_and_node(
                        deep_scan->scan_where_expr, pred);
            }
        }
    }
}

/* True iff expr is the bare variable `var` or a (chained) property
 * access rooted at it — the only expression shapes whose value is a
 * pure function of that variable's node. */
static bool
expr_is_var_or_prop_chain(CypherAstNode *expr, const char *var)
{
    while (expr != NULL && expr->tag == CYP_AST_PROP_ACCESS)
        expr = ((CypherAstPropAccess *) expr)->expr;
    return expr != NULL && expr->tag == CYP_AST_IDENT &&
           strcmp(((CypherAstIdent *) expr)->name, var) == 0;
}

/* The same argument of a similarity call: one property of one variable,
 * or one query vector (the same parameter, the same identifier, or lists
 * of equal literals, signed or not).  Anything else counts as
 * different. */
static bool
ann_same_arg(CypherAstNode *a, CypherAstNode *b)
{
    int         i;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (a == NULL || b == NULL || a->tag != b->tag)
        return false;
    switch (a->tag)
    {
        case CYP_AST_PROP_ACCESS:
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *) a;
            CypherAstPropAccess *pb = (CypherAstPropAccess *) b;

            return pa->prop_name != NULL && pb->prop_name != NULL &&
                   strcmp(pa->prop_name, pb->prop_name) == 0 &&
                   ann_same_arg(pa->expr, pb->expr);
        }
        case CYP_AST_IDENT:
            return strcmp(((CypherAstIdent *) a)->name,
                          ((CypherAstIdent *) b)->name) == 0;
        case CYP_AST_PARAM:
            return ((CypherAstParam *) a)->name != NULL &&
                   ((CypherAstParam *) b)->name != NULL &&
                   strcmp(((CypherAstParam *) a)->name,
                          ((CypherAstParam *) b)->name) == 0;
        case CYP_AST_LITERAL_LIST:
        {
            CypherAstList *la = &((CypherAstLiteralList *) a)->elements;
            CypherAstList *lb = &((CypherAstLiteralList *) b)->elements;

            if (la->count != lb->count)
                return false;
            for (i = 0; i < la->count; i++)
                if (!ann_same_arg(la->items[i], lb->items[i]))
                    return false;
            return true;
        }
        case CYP_AST_UNARY_OP:
            return ((CypherAstUnaryOp *) a)->op == ((CypherAstUnaryOp *) b)->op &&
                   ann_same_arg(((CypherAstUnaryOp *) a)->operand,
                                ((CypherAstUnaryOp *) b)->operand);
        default:
            return literals_equal(a, b);
    }
}

/*
 * Can a vector search, which returns the k nearest whatever their score,
 * stand in for the scan under this Filter?  Only when the Filter keeps a
 * prefix of the Sort's order: the Sort's own call with the same
 * arguments, against a literal or a parameter, kept on the near side
 * (cosineSimilarity(...) > t or >= t; euclideanDistance(...) < t or <= t).
 * The Filter then stays above the search and trims its k rows to the
 * right answer.  Any other condition -- another vector, another call, a
 * far side, a per-row bound -- would be applied to the k rows after the
 * fact and lose rows that belong in the answer.
 */
static bool
ann_filter_keeps_prefix(CypherAstFuncCall *sort_fc, const char *fn_lower,
                        CypherAstNode *pred)
{
    CypherAstBinaryOp *bop;
    CypherAstFuncCall *ffc;
    CypherAstNode *bound;
    bool        near_side;
    int         i;

    if (pred == NULL || pred->tag != CYP_AST_BINARY_OP)
        return false;
    bop = (CypherAstBinaryOp *) pred;
    if (bop->left == NULL || bop->left->tag != CYP_AST_FUNC_CALL)
        return false;
    ffc = (CypherAstFuncCall *) bop->left;
    if (ffc->func_name == NULL || pg_strcasecmp(ffc->func_name, fn_lower) != 0 ||
        ffc->distinct || ffc->args.count != sort_fc->args.count)
        return false;
    for (i = 0; i < ffc->args.count; i++)
        if (!ann_same_arg(ffc->args.items[i], sort_fc->args.items[i]))
            return false;
    if (strcmp(fn_lower, "euclideandistance") == 0)
        near_side = (bop->op == CYP_OP_LT || bop->op == CYP_OP_LTE);
    else
        near_side = (bop->op == CYP_OP_GT || bop->op == CYP_OP_GTE);
    bound = bop->right;
    return near_side && bound != NULL &&
           (bound->tag == CYP_AST_LITERAL_INT ||
            bound->tag == CYP_AST_LITERAL_FLOAT ||
            bound->tag == CYP_AST_PARAM);
}

/* Whether a and b are one variable, or one property of one variable. */
static bool
same_var_or_prop(CypherAstNode *a, CypherAstNode *b)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (a == NULL || b == NULL || a->tag != b->tag)
        return false;
    if (a->tag == CYP_AST_IDENT)
        return ((CypherAstIdent *) a)->name != NULL &&
               ((CypherAstIdent *) b)->name != NULL &&
               strcmp(((CypherAstIdent *) a)->name,
                      ((CypherAstIdent *) b)->name) == 0;
    if (a->tag == CYP_AST_PROP_ACCESS)
    {
        CypherAstPropAccess *pa = (CypherAstPropAccess *) a;
        CypherAstPropAccess *pb = (CypherAstPropAccess *) b;

        return pa->prop_name != NULL && pb->prop_name != NULL &&
               strcmp(pa->prop_name, pb->prop_name) == 0 &&
               pa->expr != NULL && pa->expr->tag == CYP_AST_IDENT &&
               same_var_or_prop(pa->expr, pb->expr);
    }
    return false;
}

/* Whether every sort key is an item the projection keeps: a variable, or a
 * variable's property, written alike in both.  Rows a DISTINCT over the
 * projection folds together then hold one value for each key. */
static bool
sort_keys_projected(CypherPlanSort *srt, CypherPlanProject *proj)
{
    int         s, i;

    if (srt->spec_count == 0 || proj->return_star)
        return false;
    for (s = 0; s < srt->spec_count; s++)
    {
        CypherSortSpec *spec = &srt->specs[s];
        bool        held = false;

        if (spec->slot_index >= 0 || spec->expr == NULL)
            return false;
        for (i = 0; i < proj->item_count && !held; i++)
            held = (proj->item_dead == NULL || !proj->item_dead[i]) &&
                   !proj->items[i].is_aggregate &&
                   proj->items[i].expr != NULL &&
                   same_var_or_prop(spec->expr->ast_expr,
                                    proj->items[i].expr->ast_expr);
        if (!held)
            return false;
    }
    return true;
}

/* A LIMIT's row count as the int a plan node's hint holds, or 0, which
 * every hint reads as "no limit known", when the count does not fit: a
 * count cut to its low 32 bits would be another, smaller limit. */
static int
plan_limit_as_int(int64 rows)
{
    return (rows > 0 && rows <= PG_INT32_MAX) ? (int)rows : 0;
}

static void
cypher_optimize_plan(CypherPlanNode *node)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (node == NULL)
        return;
    if (!plan_pass_first_visit(node))
        return;

    /* LIMIT pushdown: Limit → child chain → ScanNodes or VarExpand */
    if (node->tag == CYP_PLAN_LIMIT && plexaridb_opt_limit_pushdown)
    {
        CypherPlanLimit *lim = (CypherPlanLimit *) node;

        if (lim->count_expr && lim->count_expr->ast_expr &&
            lim->count_expr->ast_expr->tag == CYP_AST_LITERAL_INT)
        {
            int64 limit_val = ((CypherAstLiteralInt *) lim->count_expr->ast_expr)->value;

            /* The exact chain -- Limit, at most one literal Skip, Project,
             * ScanNodes (a consumed filter lives in the scan's SQL) --
             * takes the SQL LIMIT (and the Skip as OFFSET) at any size:
             * the scan's rows in storage order are the answer, so its
             * first skip+limit rows are the page.  The 10,000 cap below
             * is for the operator hints only; here it would turn a
             * larger LIMIT on a large label into a fetch of every row. */
            if (limit_val > 0 && limit_val <= INT_MAX)
            {
                CypherPlanNode  *walk = lim->base.child;
                CypherPlanSkip  *skip_node = NULL;
                int64            skip_val = 0;
                CypherPlanNode  *scan_node = NULL;

                if (walk != NULL && walk->tag == CYP_PLAN_SKIP)
                {
                    CypherPlanSkip *sk = (CypherPlanSkip *) walk;

                    if (sk->count_expr && sk->count_expr->ast_expr &&
                        sk->count_expr->ast_expr->tag == CYP_AST_LITERAL_INT &&
                        ((CypherAstLiteralInt *) sk->count_expr->ast_expr)->value >= 0)
                    {
                        skip_node = sk;
                        skip_val = ((CypherAstLiteralInt *) sk->count_expr->ast_expr)->value;
                        walk = walk->child;
                    }
                    else
                        walk = NULL;
                }
                if (walk != NULL)
                    scan_node = find_bottom_scan(walk);

                if (scan_node != NULL && skip_val <= INT_MAX)
                {
                    CypherPlanScanNodes *scan = (CypherPlanScanNodes *) scan_node;

                    scan->limit_hint = (int) limit_val;
                    if (skip_node != NULL && skip_val > 0)
                    {
                        scan->skip_hint = (int) skip_val;
                        skip_node->pushed_down = true;  /* OFFSET is in the SQL */
                    }
                }
            }

            if (limit_val > 0 && limit_val <= 10000)
            {
                /* Push LIMIT hint into VarExpand for early BFS termination.
                 * Walk through Projects to the first hop or VarExpand.  Account for SKIP if present (need limit+skip
                 * rows).  A Filter ends the walk (a lazy one takes the
                 * hint): it may reject rows, so nothing below may stop at
                 * K.  A DISTINCT ends it too (default).
                 *
                 * IMPORTANT: Do NOT push limit_hint through Sort nodes.
                 * When Sort is present, BFS order != sort order, so
                 * limiting VarExpand output to N rows would miss the
                 * actual top-N results.  Instead, set Sort's top_k
                 * field for post-sort truncation (top-K optimization),
                 * and end the walk there.
                 *
                 * Also push SKIP as skip_hint (OFFSET) into
                 * ScanNodes for SQL OFFSET pushdown — avoids materializing
                 * skipped rows in the C layer. */
                {
                    CypherPlanNode *walk = lim->base.child;
                    int64 adjusted = limit_val;

                    while (walk != NULL)
                    {
                        switch (walk->tag)
                        {
                            case CYP_PLAN_PROJECT:
                                walk = walk->child;
                                break;
                            case CYP_PLAN_FILTER:
                            {
                                /* Lazy OR filter — push
                                 * limit_hint into Filter so it can stop
                                 * evaluating after enough matching rows.
                                 * Only when no Sort is between Limit and
                                 * Filter (sort order != filter order).
                                 *
                                 * Lazy-limit or not, nothing below the
                                 * Filter gets the limit: the Filter may
                                 * reject rows, so its child produces every
                                 * row for the Filter to select from, and a
                                 * Sort below it may not keep only K. */
                                if (plexaridb_opt_lazy_or_filter)
                                {
                                    CypherPlanFilter *flt =
                                        (CypherPlanFilter *) walk;
                                    flt->limit_hint = plan_limit_as_int(adjusted);
                                }
                                walk = NULL;
                                break;
                            }
                            case CYP_PLAN_SORT:
                            {
                                /* Top-K optimization: Sort truncates to
                                 * adjusted rows after sorting, avoiding
                                 * passing full result set to downstream.
                                 * The walk ends here: a Sort below this one
                                 * orders by other keys, and its first K rows
                                 * are not the ones this Limit keeps. */
                                CypherPlanSort *srt = (CypherPlanSort *) walk;
                                srt->top_k = plan_limit_as_int(adjusted);
                                if (srt->bound_k == 0)
                                    srt->bound_k = plan_limit_as_int(adjusted);
                                walk = NULL;
                                break;
                            }
                            case CYP_PLAN_SKIP:
                            {
                                CypherPlanSkip *sk = (CypherPlanSkip *) walk;
                                if (sk->count_expr &&
                                    sk->count_expr->ast_expr &&
                                    sk->count_expr->ast_expr->tag == CYP_AST_LITERAL_INT)
                                {
                                    int64 skip_val = ((CypherAstLiteralInt *)
                                                      sk->count_expr->ast_expr)->value;
                                    /* a sum past 64 bits is no hint */
                                    if (pg_add_s64_overflow(limit_val, skip_val, &adjusted))
                                        adjusted = 0;
                                }
                                else
                                {
                                    /* Non-literal SKIP, can't compute hint */
                                    walk = NULL;
                                    break;
                                }
                                walk = walk->child;
                                break;
                            }
                            case CYP_PLAN_VAR_EXPAND:
                            {
                                /* No Sort is between Limit and VarExpand:
                                 * the walk ends at a Sort. */
                                CypherPlanVarExpand *vexp =
                                    (CypherPlanVarExpand *) walk;

                                vexp->limit_hint = plan_limit_as_int(adjusted);
                                walk = NULL;  /* done */
                                break;
                            }
                            case CYP_PLAN_EXPAND:
                            {
                                /* The hop may stop once it has produced
                                 * this many rows (no Sort is between
                                 * Limit and Expand: the walk ends at a
                                 * Sort).  The walk ends here: a row of
                                 * the hop's input may have no
                                 * relationship to follow, so the input
                                 * must be whole for the hop to find its
                                 * rows in.  A hop or a variable-length
                                 * path below that stopped at the same
                                 * count would lose every path whose
                                 * start comes after that many dead
                                 * ends. */
                                CypherPlanExpand *exp =
                                    (CypherPlanExpand *) walk;

                                /* A closing pattern folded into the hop
                                 * is tested on the hop's rows after it
                                 * has produced them, as a Filter would:
                                 * the hop takes no limit. */
                                if (exp->triadic_pred == NULL)
                                    exp->limit_hint = plan_limit_as_int(adjusted);
                                walk = NULL;
                                break;
                            }
                            case CYP_PLAN_CARTESIAN:
                            {
                                /* Push limit_hint into
                                 * Cartesian product for early termination
                                 * (no Sort is between: the walk ends at a
                                 * Sort, whose order is not the product's). */
                                walk->limit_hint = plan_limit_as_int(adjusted);
                                walk = NULL;  /* done */
                                break;
                            }
                            default:
                                walk = NULL;  /* blocked by Aggregate/etc */
                                break;
                        }
                    }

                }
            }
        }
    }

    /* ----------------------------------------------------------------
     * Top-K optimization for Sort+Limit
     *
     * When Limit → ... → Sort is detected, set Sort.top_k so the executor
     * uses heap-based O(N log K) selection instead of full O(N log N) sort.
     * This is separate from the SQL pushdown block above (which is capped
     * at limit_val <= 10000) because top_k benefits ALL literal LIMIT
     * values regardless of whether SQL pushdown applies.
     * ---------------------------------------------------------------- */
    if (node->tag == CYP_PLAN_LIMIT)
    {
        CypherPlanLimit *lim = (CypherPlanLimit *) node;

        if (lim->count_expr && lim->count_expr->ast_expr &&
            lim->count_expr->ast_expr->tag == CYP_AST_LITERAL_INT)
        {
            int64 limit_val = ((CypherAstLiteralInt *) lim->count_expr->ast_expr)->value;

            if (limit_val > 0)
            {
                /* Walk through Projects and a literal Skip to find Sort.
                 * Both keep every row, so the Sort may keep only K.  A
                 * DISTINCT may fold any number of rows: past one the Sort
                 * gets only the bound (bound_k), never the cut -- unless its
                 * projection holds every sort key, when the Sort keeps the
                 * rows through the K-th distinct key (distinct_cut_k).  A
                 * Filter may drop any number of rows and ends the walk. */
                CypherPlanNode *walk = lim->base.child;
                int64 adjusted = limit_val;
                bool  past_distinct = false;
                CypherPlanNode *distinct = NULL;
                int   distinct_n = 0;

                while (walk != NULL)
                {
                    switch (walk->tag)
                    {
                        case CYP_PLAN_PROJECT:
                            walk = walk->child;
                            break;
                        case CYP_PLAN_DISTINCT:
                            past_distinct = true;
                            distinct = walk;
                            distinct_n++;
                            walk = walk->child;
                            break;
                        case CYP_PLAN_SKIP:
                        {
                            CypherPlanSkip *sk = (CypherPlanSkip *) walk;
                            if (sk->count_expr &&
                                sk->count_expr->ast_expr &&
                                sk->count_expr->ast_expr->tag == CYP_AST_LITERAL_INT)
                            {
                                int64 skip_val = ((CypherAstLiteralInt *)
                                                  sk->count_expr->ast_expr)->value;
                                if (pg_add_s64_overflow(limit_val, skip_val, &adjusted))
                                    adjusted = 0;
                            }
                            else
                            {
                                walk = NULL;
                                break;
                            }
                            walk = walk->child;
                            break;
                        }
                        case CYP_PLAN_SORT:
                        {
                            CypherPlanSort *srt = (CypherPlanSort *) walk;
                            /* Only set if not already set by limit pushdown
                             * block above (which sets it for <= 10000) */
                            if (srt->top_k == 0 && !past_distinct)
                                srt->top_k = plan_limit_as_int(adjusted);
                            if (srt->bound_k == 0)
                                srt->bound_k = plan_limit_as_int(adjusted);
                            if (distinct_n == 1 && distinct->child != NULL &&
                                distinct->child->tag == CYP_PLAN_PROJECT &&
                                distinct->child->child == walk &&
                                sort_keys_projected(srt,
                                                    (CypherPlanProject *) distinct->child))
                                srt->distinct_cut_k = plan_limit_as_int(adjusted);
                            walk = NULL;  /* done */
                            break;
                        }
                        default:
                            walk = NULL;
                            break;
                    }
                }
            }
        }
    }

    /* ----------------------------------------------------------------
     * DISTINCT pushdown into Expand
     *
     * When Distinct → [Project] → Expand, push dedup_hint into the Expand
     * so it uses DISTINCT ON (n.node_id) in SQL.  This eliminates duplicate
     * destination nodes early at the PostgreSQL level rather than
     * materializing all rows and deduplicating in C.
     * ---------------------------------------------------------------- */
    if (node->tag == CYP_PLAN_DISTINCT && plexaridb_opt_distinct_pushdown)
    {
        /* DISTINCT ON (dst.node_id) keeps ONE row per destination node
         * across ALL source rows, so the pushdown is only sound when
         * every column the DISTINCT sees is a pure function of the
         * Expand's destination.  Anything else in the projection — the
         * expand's source, an edge, a variable bound by an earlier
         * pattern element — varies independently per row and would be
         * silently dropped (e.g. RETURN DISTINCT friend.id over
         * (p)-[*1..2]-(friend)-[:IS_LOCATED_IN]->(country) collapsed
         * to one arbitrary friend per country).  A Filter below the
         * Distinct blocks the pushdown too: it may reference non-dst
         * variables, and deduping before it would keep an arbitrary
         * row that the filter then rejects even though a dropped row
         * would have passed.  Sort is order-only — safe to walk past. */
        CypherPlanNode *walk = node->child;
        CypherPlanProject *projs[8];
        int proj_count = 0;
        CypherPlanExpand *target = NULL;
        bool shape_ok = true;

        while (walk != NULL)
        {
            if (walk->tag == CYP_PLAN_PROJECT)
            {
                if (proj_count >= 8)
                {
                    shape_ok = false;
                    break;
                }
                projs[proj_count++] = (CypherPlanProject *) walk;
                walk = walk->child;
            }
            else if (walk->tag == CYP_PLAN_SORT)
                walk = walk->child;
            else if (walk->tag == CYP_PLAN_EXPAND)
            {
                target = (CypherPlanExpand *) walk;
                break;
            }
            else
                break;
        }

        if (shape_ok && target != NULL && target->dst_var != NULL &&
            proj_count > 0)
        {
            bool all_dst_only = true;
            int pi, ii;

            for (pi = 0; pi < proj_count && all_dst_only; pi++)
            {
                CypherPlanProject *pj = projs[pi];

                if (pj->return_star)
                {
                    all_dst_only = false;
                    break;
                }
                for (ii = 0; ii < pj->item_count && all_dst_only; ii++)
                {
                    if (pj->item_dead && pj->item_dead[ii])
                        continue;
                    if (pj->items[ii].expr == NULL ||
                        !expr_is_var_or_prop_chain(
                            pj->items[ii].expr->ast_expr,
                            target->dst_var))
                        all_dst_only = false;
                }
            }

            /* DISTINCT ON keeps one relationship per destination before
             * the row's trail check: when a hop of the clause below could
             * have bound the kept one, the row drops it and the
             * destination with it, though another would have served. */
            if (all_dst_only &&
                !hops_below_may_share_edge(target->base.child,
                                           target->pattern_seq,
                                           target->edge_types,
                                           target->edge_type_count))
                target->dedup_hint = true;
        }
    }

    /* ----------------------------------------------------------------
     * ANN Search optimization: detect pattern
     *   Limit(k) → Sort(cosineSimilarity/euclideanDistance DESC) →
     *     [Filter] → [Project] → ScanNodes(n)
     * and replace ScanNodes with AnnSearch.  The search has no
     * threshold: a Filter between stays above it, and only a Filter that
     * keeps a prefix of the Sort's order lets it stand in at all
     * (ann_filter_keeps_prefix).  The search keeps the scan it replaces
     * and runs it over its nearest candidates, so the scan's label and
     * conditions apply before the k are chosen (exec_ann_search).
     *
     * The search ranks the STORED embeddings whatever property the Sort
     * names, and nothing keeps a property equal to its node's stored
     * embedding, so the rewrite is off by default
     * (plexaridb.optimizer_vector_search) and classified exempt in the
     * fast-path manifest until a declared vector index serves the
     * property.
     * ---------------------------------------------------------------- */
    if (node->tag == CYP_PLAN_LIMIT && plexaridb_opt_vector_search)
    {
        CypherPlanLimit *lim = (CypherPlanLimit *) node;

        if (lim->count_expr && lim->count_expr->ast_expr &&
            lim->count_expr->ast_expr->tag == CYP_AST_LITERAL_INT)
        {
            int64 limit_val = ((CypherAstLiteralInt *) lim->count_expr->ast_expr)->value;

            if (limit_val > 0 && limit_val <= 10000)
            {
                /* Walk down from Limit looking for Sort with vector similarity.
                 * Plan tree may be: Limit → [Project] → Sort → ... → ScanNodes
                 * or: Limit → Sort → ... → ScanNodes */
                CypherPlanNode *walk = lim->base.child;
                CypherPlanSort *sort_node = NULL;
                CypherPlanFilter *filter_node = NULL;
                CypherPlanScanNodes *scan_node = NULL;
                CypherPlanNode *scan_parent = NULL;

                /* Step 1: Walk past Projects to find Sort.  Not past a
                 * DISTINCT: the k nearest rows may fold to fewer. */
                {
                    CypherPlanNode *sw = walk;
                    while (sw)
                    {
                        if (sw->tag == CYP_PLAN_SORT)
                        {
                            CypherPlanSort *srt = (CypherPlanSort *) sw;
                            if (srt->spec_count >= 1 &&
                                srt->specs[0].expr &&
                                srt->specs[0].expr->ast_expr)
                            {
                                CypherAstNode *sort_expr =
                                    srt->specs[0].expr->ast_expr;
                                if (sort_expr->tag == CYP_AST_FUNC_CALL)
                                {
                                    CypherAstFuncCall *fc =
                                        (CypherAstFuncCall *) sort_expr;
                                    char *fn_lower = pstrdup(fc->func_name);
                                    int ci;
                                    for (ci = 0; fn_lower[ci]; ci++)
                                        fn_lower[ci] = pg_tolower(
                                            (unsigned char) fn_lower[ci]);
                                    /* cosineSimilarity: higher = more similar,
                                     * so DESC = top-k most similar.
                                     * euclideanDistance: lower = closer,
                                     * so ASC = top-k nearest. */
                                    if (strcmp(fn_lower,
                                              "cosinesimilarity") == 0 &&
                                        !srt->specs[0].ascending)
                                    {
                                        sort_node = srt;
                                    }
                                    else if (strcmp(fn_lower,
                                              "euclideandistance") == 0 &&
                                        srt->specs[0].ascending)
                                    {
                                        sort_node = srt;
                                    }
                                    pfree(fn_lower);
                                }
                            }
                            break;
                        }
                        else if (sw->tag == CYP_PLAN_PROJECT)
                        {
                            sw = sw->child;
                        }
                        else
                            break;
                    }
                }

                /* Step 2: Walk past Sort → optional Filter → optional Project → ScanNodes */
                if (sort_node)
                {
                    CypherPlanNode *prev = (CypherPlanNode *) sort_node;
                    walk = sort_node->base.child;

                    while (walk)
                    {
                        if (walk->tag == CYP_PLAN_FILTER && !filter_node)
                        {
                            filter_node = (CypherPlanFilter *) walk;
                            prev = walk;
                            walk = walk->child;
                        }
                        else if (walk->tag == CYP_PLAN_PROJECT)
                        {
                            prev = walk;
                            walk = walk->child;
                        }
                        else if (walk->tag == CYP_PLAN_SCAN_NODES)
                        {
                            scan_node = (CypherPlanScanNodes *) walk;
                            scan_parent = prev;
                            break;
                        }
                        else
                            break;  /* unexpected node, bail */
                    }
                }

                /* Step 3: Extract query vector and metric from Sort expression */
                if (sort_node && scan_node)
                {
                    CypherAstFuncCall *fc = (CypherAstFuncCall *)
                        sort_node->specs[0].expr->ast_expr;
                    char *fn_lower = pstrdup(fc->func_name);
                    int ci;
                    for (ci = 0; fn_lower[ci]; ci++)
                        fn_lower[ci] = pg_tolower((unsigned char) fn_lower[ci]);

                    /* Verify: arg[0] is property access on the scan variable,
                     * arg[1] is the query vector (literal list or param) */
                    if (fc->args.count >= 2)
                    {
                        CypherAstNode *arg0 = fc->args.items[0];
                        CypherAstNode *arg1 = fc->args.items[1];
                        bool arg0_is_prop = false;

                        if (arg0->tag == CYP_AST_PROP_ACCESS)
                        {
                            CypherAstPropAccess *pa = (CypherAstPropAccess *) arg0;
                            if (pa->expr && pa->expr->tag == CYP_AST_IDENT)
                            {
                                CypherAstIdent *id = (CypherAstIdent *) pa->expr;
                                if (scan_node->variable &&
                                    strcmp(id->name, scan_node->variable) == 0)
                                    arg0_is_prop = true;
                            }
                        }

                        /* The scan is read under the Sort's names only if
                         * no Project walked past ends one the call reads
                         * (`WITH n AS d, {..} AS n` renames n). */
                        if (arg0_is_prop &&
                            plan_chain_ends_scope(sort_node->base.child,
                                                  (CypherPlanNode *) scan_node,
                                                  (CypherAstNode *) fc))
                            arg0_is_prop = false;

                        /* A Filter between: the search has no threshold,
                         * so it stands in only under a Filter that keeps
                         * a prefix of its order, and that Filter stays. */
                        if (arg0_is_prop && filter_node != NULL &&
                            !ann_filter_keeps_prefix(fc, fn_lower,
                                                     filter_node->predicate
                                                     ? filter_node->predicate->ast_expr
                                                     : NULL))
                            arg0_is_prop = false;

                        /* The search runs the scan over its candidates by
                         * id; a scan that narrows by id itself, or binds a
                         * path, keeps its own plan. */
                        if (arg0_is_prop &&
                            (scan_node->node_id_filter >= 0 ||
                             scan_node->node_id_param_name != NULL ||
                             scan_node->id_list_filter != NULL ||
                             scan_node->id_subquery_sql != NULL ||
                             scan_node->id_subquery_sql_param_name != NULL ||
                             scan_node->path_slot >= 0))
                            arg0_is_prop = false;

                        if (arg0_is_prop &&
                            (arg1->tag == CYP_AST_LITERAL_LIST ||
                             arg1->tag == CYP_AST_PARAM ||
                             arg1->tag == CYP_AST_IDENT))
                        {
                            /* Build AnnSearch node */
                            CypherPlanAnnSearch *ann = MAKE_PLAN(CypherPlanAnnSearch,
                                                                 CYP_PLAN_ANN_SEARCH);
                            ann->variable = scan_node->variable;
                            ann->var_slot = scan_node->var_slot;
                            ann->query_vec_expr = arg1;
                            ann->k = (int) limit_val;
                            ann->label = scan_node->label;
                            ann->graph_id = 0;  /* set at exec time */
                            ann->scan = scan_node;

                            if (strcmp(fn_lower, "euclideandistance") == 0)
                                ann->metric = pstrdup("euclidean");
                            else
                                ann->metric = pstrdup("cosine");

                            /* Replace ScanNodes with AnnSearch in the tree; a
                             * Filter above it stays (see above). */
                            if (scan_parent)
                                scan_parent->child = (CypherPlanNode *) ann;
                        }
                    }
                    pfree(fn_lower);
                }
            }
        }
    }

    /* ----------------------------------------------------------------
     * Sort pushdown into ScanNodes: detect pattern
     *   Sort → [Project] → [Filter] → ScanNodes
     * and propagate ORDER BY specs into ScanNodes SQL.  This lets
     * PostgreSQL use covering B-tree indexes for WHERE + ORDER BY
     * and top-N heapsort instead of materializing + qsort in C.
     *
     * When Limit → Sort (top_k set), also push limit_hint so the SQL
     * includes both ORDER BY and LIMIT for optimal index scans.
     * ---------------------------------------------------------------- */
    if (node->tag == CYP_PLAN_SORT && plexaridb_opt_sort_pushdown)
    {
        CypherPlanSort *srt = (CypherPlanSort *) node;

        if (srt->spec_count > 0)
        {
            CypherPlanNode *walk = srt->base.child;
            CypherPlanScanNodes *scan = NULL;
            bool all_prop_access = true;
            bool scan_filtered = false;     /* a Filter between Sort and scan */
            int i;

            /* Walk through optional Project/Filter to find ScanNodes */
            while (walk != NULL)
            {
                if (walk->tag == CYP_PLAN_SCAN_NODES)
                {
                    scan = (CypherPlanScanNodes *) walk;
                    break;
                }
                else if (walk->tag == CYP_PLAN_PROJECT ||
                         walk->tag == CYP_PLAN_FILTER)
                {
                    if (walk->tag == CYP_PLAN_FILTER)
                        scan_filtered = true;
                    walk = walk->child;
                }
                else
                    break;  /* Expand, Aggregate, etc. — not applicable */
            }

            if (scan != NULL && scan->variable != NULL)
            {
                /* Verify all sort keys are property access on scan variable */
                for (i = 0; i < srt->spec_count; i++)
                {
                    CypherAstNode *key_ast;
                    CypherAstPropAccess *pa;
                    CypherAstIdent *ident;

                    if (srt->specs[i].slot_index >= 0)
                    {
                        all_prop_access = false;
                        break;  /* post-aggregate slot, not applicable */
                    }

                    key_ast = srt->specs[i].expr
                        ? srt->specs[i].expr->ast_expr : NULL;
                    if (key_ast == NULL ||
                        key_ast->tag != CYP_AST_PROP_ACCESS)
                    {
                        all_prop_access = false;
                        break;
                    }

                    pa = (CypherAstPropAccess *) key_ast;
                    if (pa->expr == NULL ||
                        pa->expr->tag != CYP_AST_IDENT)
                    {
                        all_prop_access = false;
                        break;
                    }

                    ident = (CypherAstIdent *) pa->expr;
                    if (strcmp(ident->name, scan->variable) != 0)
                    {
                        all_prop_access = false;
                        break;
                    }

                    /* The key's name means the scan's variable only if no
                     * Project walked past ends its scope (a WITH that
                     * renames). */
                    if (plan_chain_ends_scope(srt->base.child,
                                              (CypherPlanNode *) scan, key_ast))
                    {
                        all_prop_access = false;
                        break;
                    }
                }

                if (all_prop_access)
                {
                    scan->sort_hints = srt->specs;
                    scan->sort_hint_count = srt->spec_count;
                    srt->sort_pushed_down = true;

                    /* Track when ORDER BY coexists with
                     * pushed WHERE predicates on the same ScanNodes,
                     * so EXPLAIN shows the ORDER BY kept beside the
                     * combined predicates. */
                    if (plexaridb_opt_sort_predicate_preservation &&
                        scan->scan_where_expr != NULL)
                        srt->sort_with_predicates = true;

                    /* When Limit set top_k on this Sort, also push it
                     * as limit_hint so SQL includes ORDER BY + LIMIT --
                     * unless a Filter sits between: it drops rows from
                     * what the scan returns, so the scan's first K are
                     * not the Sort's.  The ORDER BY alone stays. */
                    if (srt->top_k > 0 && !scan_filtered)
                        scan->limit_hint = srt->top_k;
                }
            }

            /* ----------------------------------------------------------------
             * Sort pushdown into Expand: detect pattern
             *   Sort → [Project] → [Filter] → Expand
             * and propagate ORDER BY specs into Expand SQL when sort keys
             * reference the destination variable.  This lets PostgreSQL
             * use B-tree indexes on JSONB properties for graph hop
             * queries, where it would otherwise sort every hop's rows.
             * ---------------------------------------------------------------- */
            if (scan == NULL)
            {
                CypherPlanExpand *exp_target = NULL;
                bool prune_ok = true;   /* no Filter between Sort and Expand */

                walk = srt->base.child;
                while (walk != NULL)
                {
                    if (walk->tag == CYP_PLAN_EXPAND)
                    {
                        exp_target = (CypherPlanExpand *) walk;
                        /* A closing pattern folded into the hop removes
                         * rows after the hop, as a Filter above it
                         * would. */
                        if (exp_target->triadic_pred != NULL)
                            prune_ok = false;
                        break;
                    }
                    else if (walk->tag == CYP_PLAN_PROJECT ||
                             walk->tag == CYP_PLAN_FILTER)
                    {
                        if (walk->tag == CYP_PLAN_FILTER)
                            prune_ok = false;
                        walk = walk->child;
                    }
                    else
                        break;
                }

                if (exp_target != NULL && exp_target->dst_var != NULL)
                {
                    bool exp_all_prop = true;

                    for (i = 0; i < srt->spec_count; i++)
                    {
                        CypherAstNode *key_ast;
                        CypherAstPropAccess *pa;
                        CypherAstIdent *ident;

                        if (srt->specs[i].slot_index >= 0)
                        {
                            exp_all_prop = false;
                            break;
                        }

                        key_ast = srt->specs[i].expr
                            ? srt->specs[i].expr->ast_expr : NULL;
                        if (key_ast == NULL ||
                            key_ast->tag != CYP_AST_PROP_ACCESS)
                        {
                            exp_all_prop = false;
                            break;
                        }

                        pa = (CypherAstPropAccess *) key_ast;
                        if (pa->expr == NULL ||
                            pa->expr->tag != CYP_AST_IDENT)
                        {
                            exp_all_prop = false;
                            break;
                        }

                        ident = (CypherAstIdent *) pa->expr;
                        if (strcmp(ident->name, exp_target->dst_var) != 0)
                        {
                            exp_all_prop = false;
                            break;
                        }

                        /* Not across a Project that ends the key's scope
                         * (`WITH b AS a, a AS b` swaps the names). */
                        if (plan_chain_ends_scope(srt->base.child,
                                                  (CypherPlanNode *) exp_target,
                                                  key_ast))
                        {
                            exp_all_prop = false;
                            break;
                        }
                    }

                    if (exp_all_prop)
                    {
                        exp_target->sort_hints = srt->specs;
                        exp_target->sort_hint_count = srt->spec_count;
                        srt->sort_pushed_down = true;

                        /* Track ORDER BY + predicate coexistence */
                        if (plexaridb_opt_sort_predicate_preservation &&
                            exp_target->dst_where_expr != NULL)
                            srt->sort_with_predicates = true;

                        /* Not across a Filter (prune_ok false): the
                         * Expand's first K rows would be cut before it.
                         * Nor with DISTINCT ON (dedup_hint, set by the
                         * Distinct pass above this Sort, which runs
                         * first): its SQL orders by the node id first. */
                        if (srt->top_k > 0 && prune_ok &&
                            !exp_target->dedup_hint &&
                            exp_target->limit_hint < 0)
                            exp_target->limit_hint = srt->top_k;
                    }
                }

                /* Key prune.  Sort -> Project* -> Expand
                 * with a literal LIMIT above: the FIRST key, a property of
                 * ANY variable, bounds which survivors the store-backed
                 * chain execution fetches -- rows whose key is among the
                 * K smallest distinct
                 * values are a superset of the answer whether or not a
                 * DISTINCT sits between Limit and Sort, because DISTINCT
                 * only removes rows: a row of the answer has at most K - 1
                 * distinct rows ahead of it, so at most K - 1 smaller first
                 * keys.  So K is bound_k, which the top-K walk carries
                 * through a DISTINCT where top_k (the cut) stays 0.  A
                 * Filter between Sort and Expand would remove rows after
                 * the prune, so it declines. */
                if (exp_target != NULL && prune_ok && srt->bound_k > 0 &&
                    srt->spec_count >= 1 && srt->specs[0].slot_index < 0 &&
                    srt->specs[0].expr != NULL &&
                    srt->specs[0].expr->ast_expr != NULL &&
                    srt->specs[0].expr->ast_expr->tag == CYP_AST_PROP_ACCESS &&
                    !plan_chain_ends_scope(srt->base.child,
                                           (CypherPlanNode *) exp_target,
                                           srt->specs[0].expr->ast_expr))
                {
                    CypherAstPropAccess *kpa =
                        (CypherAstPropAccess *) srt->specs[0].expr->ast_expr;

                    if (kpa->prop_name != NULL && kpa->expr != NULL &&
                        kpa->expr->tag == CYP_AST_IDENT)
                    {
                        exp_target->key_prune_var =
                            ((CypherAstIdent *) kpa->expr)->name;
                        exp_target->key_prune_prop = kpa->prop_name;
                        exp_target->key_prune_desc = !srt->specs[0].ascending;
                        exp_target->key_prune_k = srt->bound_k;
                    }
                }
            }
        }
    }

    /* ----------------------------------------------------------------
     * Filter pushdown through Project
     *
     * When Filter → [Project/Distinct] → Expand/ScanNodes, push simple
     * predicates (var.prop op const) into the Expand's dst_where_expr
     * or ScanNodes' scan_where_expr for early SQL filtering.
     *
     * This handles the common case of WITH ... WHERE clauses where a
     * Project node separates the Filter from the scan/expand target.
     * The Filter node is kept as a safety net for correctness.
     *
     * PushFilterDownAppendVerticesRule — "AppendVertices" in other graph
     * engines is analogous to the Project node that attaches vertex
     * properties to the result tuple.
     * ---------------------------------------------------------------- */
    if (node->tag == CYP_PLAN_FILTER && plexaridb_opt_filter_through_project)
    {
        CypherPlanFilter *filter = (CypherPlanFilter *) node;
        CypherAstNode *pred_ast = filter->predicate
            ? filter->predicate->ast_expr : NULL;

        if (pred_ast)
        {
            /* Walk through Project/Distinct to find Expand or ScanNodes */
            CypherPlanNode *walk = node->child;

            while (walk != NULL)
            {
                if (walk->tag == CYP_PLAN_PROJECT ||
                    walk->tag == CYP_PLAN_DISTINCT)
                {
                    walk = walk->child;
                }
                else
                    break;
            }

            if (walk != NULL)
            {
                /* Push individual conjuncts from AND expressions */
                push_filter_conjuncts_to_target(pred_ast, walk, node->child);
            }
        }
    }

    /* Recurse into children.  Long sequential CREATE chains are
     * walked iteratively to avoid blowing the stack on queries with
     * thousands of CREATE clauses. */
    {
        CypherPlanNode *walk = node->child;
        while (walk &&
               (walk->tag == CYP_PLAN_CREATE_NODE ||
                walk->tag == CYP_PLAN_CREATE_EDGE) &&
               walk->right_child == NULL)
        {
            walk = walk->child;
        }
        cypher_optimize_plan(walk);
    }
    if (node->right_child)
    {
        const CypherPlanNode *saved_floor = plan_push_floor;

        /* An Optional's pattern moves its predicates down no further than
         * the input it shares with the Optional (plan_push_floor). */
        if (node->tag == CYP_PLAN_OPTIONAL && node->child != NULL)
            plan_push_floor = node->child;
        cypher_optimize_plan(node->right_child);
        plan_push_floor = saved_floor;
    }

    /* Recurse into CALL_SUBQUERY inner plan */
    if (node->tag == CYP_PLAN_CALL_SUBQUERY)
    {
        CypherPlanCallSubquery *csq = (CypherPlanCallSubquery *) node;
        cypher_optimize_plan(csq->inner_plan);
    }

    /* ----------------------------------------------------------------
     * Post-recursion sort-predicate preservation check.
     *
     * After all child optimizations (including the Filter pushdown
     * through a Project above, which may add predicates to
     * ScanNodes/Expand that already have sort_hints), re-check the
     * sort_with_predicates flag.
     * This catches cases where:
     *   - Sort pushdown set sort_hints on target (pre-recursion)
     *   - Filter pushdown later added predicates to same target (during child recursion)
     * ---------------------------------------------------------------- */
    if (node->tag == CYP_PLAN_SORT &&
        plexaridb_opt_sort_predicate_preservation)
    {
        CypherPlanSort *srt = (CypherPlanSort *) node;

        if (srt->sort_pushed_down && !srt->sort_with_predicates)
        {
            /* Walk to find the target that received sort hints */
            CypherPlanNode *walk = srt->base.child;

            while (walk != NULL)
            {
                if (walk->tag == CYP_PLAN_SCAN_NODES)
                {
                    CypherPlanScanNodes *scan = (CypherPlanScanNodes *) walk;
                    if (scan->sort_hint_count > 0 && scan->scan_where_expr)
                        srt->sort_with_predicates = true;
                    break;
                }
                else if (walk->tag == CYP_PLAN_EXPAND)
                {
                    CypherPlanExpand *exp = (CypherPlanExpand *) walk;
                    if (exp->sort_hint_count > 0 && exp->dst_where_expr)
                        srt->sort_with_predicates = true;
                    break;
                }
                else if (walk->tag == CYP_PLAN_PROJECT ||
                         walk->tag == CYP_PLAN_FILTER)
                {
                    walk = walk->child;
                }
                else
                    break;
            }
        }
    }
}

/* ----------------------------------------------------------------
 * optimize_semi_expand: existence-witness semi-joins.
 *
 * An Expand whose destination and edge are referenced nowhere above
 * it, and whose rows reach the output only through a multiplicity-
 * collapsing boundary, is an existence test: emitting each input row
 * at most once preserves exactly the set the boundary computes.  The
 * walk carries the boundary state DOWN the tree: a DISTINCT stage
 * opens an unconditional boundary (it dedups the projected row, which
 * cannot contain the Expand's vars); an Aggregate opens a conditional
 * one (every aggregation must carry the DISTINCT flag -- a plain
 * count(x) counts rows -- and neither aggregations nor group keys may
 * reference the Expand's vars); Project/Filter are transparent (their
 * expressions are covered by the per-Expand reference checks); every
 * other node kind (Sort, Limit, Optional, Cartesian, other Expands)
 * closes the boundary.  A witness is a bare typed hop: any dst or
 * edge filtering declines, as does a dst/edge var bound below (a
 * closure binding the probe would ignore).
 * ---------------------------------------------------------------- */
#define SEMI_B_NONE     0
#define SEMI_B_DISTINCT 1
#define SEMI_B_AGG      2

static bool
semi_expand_agg_ok(CypherPlanAggregate *agg, CypherPlanExpand *exp)
{
    int i;

    for (i = 0; i < agg->group_count; i++)
    {
        CypherAstNode *e = agg->group_keys[i].expr
            ? agg->group_keys[i].expr->ast_expr : NULL;

        if (exp->dst_var && ast_expr_references_var(e, exp->dst_var))
            return false;
        if (exp->edge_var && ast_expr_references_var(e, exp->edge_var))
            return false;
    }
    for (i = 0; i < agg->agg_count; i++)
    {
        CypherAstNode *e = agg->agg_items[i].expr
            ? agg->agg_items[i].expr->ast_expr : NULL;
        CypherAstFuncCall *fc;

        /* one aggregate call, DISTINCT: a wrapper's DISTINCT or a
         * non-aggregate call says nothing about multiplicity */
        if (e == NULL || e->tag != CYP_AST_FUNC_CALL ||
            !exec_is_agg_func_name(((CypherAstFuncCall *) e)->func_name))
            return false;
        fc = (CypherAstFuncCall *) e;
        if (!fc->distinct)
            return false;   /* count(x)/collect(x): multiplicity-sensitive */
        if (exp->dst_var && ast_expr_references_var(e, exp->dst_var))
            return false;
        if (exp->edge_var && ast_expr_references_var(e, exp->edge_var))
            return false;
    }
    return true;
}

/*
 * Marks one Expand under a DISTINCT or an aggregate to answer by an
 * existence probe (exists_only) when nothing above reads what it binds and
 * nothing below binds it again.  It is kept out of line so that its
 * locals do not enlarge the stack frame of optimize_semi_expand, which
 * recurses once per plan node.
 */
pg_noinline static void
semi_expand_at(CypherPlanNode *root, CypherPlanNode *node,
               int btype, CypherPlanAggregate *bagg)
{
    CypherPlanExpand *exp = (CypherPlanExpand *) node;
    bool ok = !exp->exists_only &&
              exp->path_slot < 0 && !exp->same_src_dst &&
              exp->dst_label == NULL && exp->dst_label_count == 0 &&
              exp->dst_inline_props == NULL &&
              exp->dst_where_expr == NULL &&
              exp->dst_id_subquery_sql == NULL &&
              exp->dst_id_subquery_sql_param_name == NULL &&
              exp->edge_inline_props == NULL &&
              exp->edge_where_expr == NULL &&
              /* WHERE conjuncts folded into the hop, which the
               * existence probe does not render */
              exp->triadic_src_var == NULL &&
              exp->anti_join_count == 0 &&
              !exp->edge_already_bound;

    /* bagg is set whenever btype is SEMI_B_AGG (see the switch below);
     * the test states it for static analysis. */
    if (ok && btype == SEMI_B_AGG && bagg != NULL)
        ok = semi_expand_agg_ok(bagg, exp);
    if (ok && exp->dst_var != NULL &&
        plan_references_var_above(root, node, exp->dst_var))
        ok = false;
    if (ok && exp->edge_var != NULL &&
        plan_references_var_above(root, node, exp->edge_var))
        ok = false;
    /* A dst/edge var also bound BELOW (a closure like
     * (a)-[:K]-(f)<-[:C]-(a)) carries a binding the probe would
     * ignore: decline. */
    if (ok && (exp->dst_var != NULL || exp->edge_var != NULL))
    {
        const char *below[DEDUP_BELOW_MAX];
        int below_n = 0;

        if (!collect_bound_vars_below(node->child, &below[0], &below_n))
            ok = false;
        else
        {
            int bi;

            for (bi = 0; bi < below_n && ok; bi++)
            {
                if (exp->dst_var && strcmp(below[bi], exp->dst_var) == 0)
                    ok = false;
                if (exp->edge_var &&
                    strcmp(below[bi], exp->edge_var) == 0)
                    ok = false;
            }
        }
    }
    /* The probe asks whether the source has any such relationship,
     * with no trail: one a hop of the clause below bound would answer
     * for a match that does not exist. */
    if (ok && hops_below_may_share_edge(exp->base.child, exp->pattern_seq,
                                        exp->edge_types,
                                        exp->edge_type_count))
        ok = false;
    if (ok)
        exp->exists_only = true;
}

static void
optimize_semi_expand(CypherPlanNode *root, CypherPlanNode *node,
                     int btype, CypherPlanAggregate *bagg)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (node == NULL)
        return;
    /* Every path that reaches a shared input carries no binding type (an
     * Optional passes none to either child); a visit that carries one is
     * not collapsed, since another path may carry another. */
    if (btype == SEMI_B_NONE && !plan_pass_first_visit(node))
        return;

    if (node->tag == CYP_PLAN_EXPAND && btype != SEMI_B_NONE)
        semi_expand_at(root, node, btype, bagg);

    switch (node->tag)
    {
        case CYP_PLAN_DISTINCT:
            btype = SEMI_B_DISTINCT;
            bagg = NULL;
            break;
        case CYP_PLAN_AGGREGATE:
            btype = SEMI_B_AGG;
            bagg = (CypherPlanAggregate *) node;
            break;
        case CYP_PLAN_PROJECT:
        case CYP_PLAN_FILTER:
            break;              /* transparent */
        default:
            btype = SEMI_B_NONE;
            bagg = NULL;
            break;
    }
    optimize_semi_expand(root, node->child, btype, bagg);
    if (node->right_child != NULL)
        optimize_semi_expand(root, node->right_child, SEMI_B_NONE, NULL);
}

/* ----------------------------------------------------------------
 * The one pruning decision for a destination's properties.
 *
 * An Expand or VarExpand may build its destination without properties
 * (skip_dst_props) only when nothing reads them:
 *   - nothing above `above` in the plan (plan_references_var_props_above:
 *     `above` is the operator itself, or for an inner hop of a chain the
 *     outer Expand, which reads the destination only as the next source);
 *   - none of the operator's own predicates the executor evaluates in C
 *     over the rows it builds (dst_own_c_reads_props).
 * A row built without the properties reads them as null there, so a
 * WHERE drops rows and a write over the match changes too few.  Every
 * skip_dst_props assignment goes through prune_dst_props
 * (scripts/check-prune-decision.sh).
 * ---------------------------------------------------------------- */

/* The destination predicates an operator's executor evaluates in C:
 *   - an undirected Expand's WHERE and inline map: its SQL cannot say
 *     which endpoint is the destination, so the distribution loop decides
 *     per row and applies them there;
 *   - a VarExpand's WHERE and inline map: its post-filter re-checks them
 *     on every row it emits. */
static bool
dst_own_c_reads_props(CypherPlanNode *op)
{
    CypherAstNode *where = NULL;
    CypherAstNode *inline_map = NULL;
    const char    *var = NULL;

    if (op->tag == CYP_PLAN_EXPAND)
    {
        CypherPlanExpand *e = (CypherPlanExpand *) op;

        if (e->direction != CYP_REL_BOTH)
            return false;
        where = e->dst_where_expr;
        inline_map = e->dst_inline_props;
        var = e->dst_var;
    }
    else if (op->tag == CYP_PLAN_VAR_EXPAND)
    {
        CypherPlanVarExpand *v = (CypherPlanVarExpand *) op;

        where = v->dst_where_expr;
        inline_map = v->dst_inline_props;
        var = v->dst_var;
    }
    else
        return false;

    if (inline_map != NULL)
        return true;
    return where != NULL && var != NULL &&
           ast_expr_needs_var_props(where, var);
}

static bool
name_in_names(List *names, const char *name)
{
    ListCell   *lc;

    if (name == NULL)
        return false;
    foreach(lc, names)
        if (strcmp((const char *) lfirst(lc), name) == 0)
            return true;
    return false;
}

static bool
expr_reads_names(CypherAstNode *e, List *names, bool props_only)
{
    ListCell   *lc;

    if (e == NULL)
        return false;
    foreach(lc, names)
    {
        const char *nm = (const char *) lfirst(lc);

        if (props_only ? ast_expr_needs_var_props(e, nm)
                       : ast_expr_references_var(e, nm))
            return true;
    }
    return false;
}

/*
 * Does anything read a binding a pruning pass is about to strip, the
 * clauses the pass walked down across included?
 *
 * The pass stands at `from` and asks about `var`, bound by `binder` on
 * from's child spine.  What lies above `from` is not all that reads it:
 * a WITH between them that reads m.k needs m's properties, and one that
 * renames (`WITH m AS z`) hands the binding on under the name the readers
 * above use.  The nodes strictly between are read from the binder up:
 *   - a Project item that is one of the binding's names carries it on,
 *     under its alias; any other item that reads it is a use; an
 *     item-less Project (the reset above a WITH's WHERE) ends only the
 *     names in its clear_names; a WITH that hands it on under no name
 *     ends the question -- nothing above sees the binding;
 *   - a Filter's predicate and a crossed Expand's own predicates are
 *     uses, as are a path through it and an Expand that binds one of the
 *     names; an Expand reading it as its source reads only the id, unless
 *     its destination predicates run in C (dst_own_c_reads_props);
 *   - any other node kind between is a use: a gap in the proof is not a
 *     pass.
 * Then `from`'s own predicates and the plan above it are asked for every
 * name the binding goes by there.
 *
 * props_only asks for property reads (id(m) and count(m) read none),
 * otherwise for any reference.  *names_out, when given, receives the
 * names the binding goes by at `from` (NIL when a WITH dropped it), so the
 * caller can tell whether `from` itself reads it, and under which name.
 */
static bool
binding_read_across(CypherPlanNode *root, CypherPlanNode *from,
                    CypherPlanNode *binder, const char *var, bool props_only,
                    List **names_out)
{
    List       *path = NIL;
    List       *names;
    CypherPlanNode *n;
    ListCell   *lc;
    int         i;
    int         step;

    if (names_out)
        *names_out = NIL;
    if (var == NULL)
        return false;
    names = list_make1((char *) var);

    /* The nodes between, gathered from `from` down and read from the
     * binder up.  Appended and read from the end: a list is an array, and
     * putting each node in front would move every node already there. */
    if (from != binder)
    {
        for (n = from->child; n != NULL && n != binder; n = n->child)
            path = lappend(path, n);
        if (n == NULL)
            return true;
    }

    for (step = list_length(path) - 1; step >= 0; step--)
    {
        n = (CypherPlanNode *) list_nth(path, step);
        switch (n->tag)
        {
            case CYP_PLAN_PROJECT:
            {
                CypherPlanProject *pj = (CypherPlanProject *) n;
                List       *carried = NIL;

                if (pj->return_star)
                    break;
                if (pj->item_count == 0)
                {
                    for (i = 0; i < pj->clear_slot_count; i++)
                        if (pj->clear_names != NULL && pj->clear_names[i] != NULL)
                        {
                            ListCell   *nc;

                            foreach(nc, names)
                                if (strcmp((const char *) lfirst(nc),
                                           pj->clear_names[i]) == 0)
                                {
                                    names = foreach_delete_current(names, nc);
                                }
                        }
                    if (names == NIL)
                        return false;
                    break;
                }
                for (i = 0; i < pj->item_count; i++)
                {
                    CypherAstNode *e = pj->items[i].expr
                        ? pj->items[i].expr->ast_expr : NULL;
                    const char *alias = pj->items[i].alias;

                    if (pj->item_dead != NULL && pj->item_dead[i])
                        continue;
                    if (e != NULL && e->tag == CYP_AST_IDENT &&
                        name_in_names(names, ((CypherAstIdent *) e)->name))
                    {
                        carried = lappend(carried, (char *) (alias != NULL
                            ? alias : ((CypherAstIdent *) e)->name));
                        continue;
                    }
                    if (expr_reads_names(e, names, props_only))
                        return true;
                }
                names = carried;
                if (names == NIL)
                    return false;
                break;
            }
            case CYP_PLAN_FILTER:
            {
                CypherPlanFilter *f = (CypherPlanFilter *) n;

                if (f->predicate != NULL &&
                    expr_reads_names(f->predicate->ast_expr, names, props_only))
                    return true;
                break;
            }
            case CYP_PLAN_EXPAND:
            {
                CypherPlanExpand *e = (CypherPlanExpand *) n;

                if (e->path_slot >= 0 ||
                    name_in_names(names, e->dst_var) ||
                    name_in_names(names, e->edge_var) ||
                    expr_reads_names(e->dst_where_expr, names, props_only) ||
                    expr_reads_names(e->edge_where_expr, names, props_only) ||
                    (name_in_names(names, e->src_var) && dst_own_c_reads_props(n)))
                    return true;
                break;
            }
            default:
                return true;
        }
    }

    /* The node the pass stands at reads the binding too when its own
     * predicates name it (its source read is the caller's to judge). */
    if (from != binder && from->tag == CYP_PLAN_EXPAND &&
        (expr_reads_names(((CypherPlanExpand *) from)->dst_where_expr,
                          names, props_only) ||
         expr_reads_names(((CypherPlanExpand *) from)->edge_where_expr,
                          names, props_only)))
        return true;

    foreach(lc, names)
    {
        const char *nm = (const char *) lfirst(lc);

        if (props_only ? plan_references_var_props_above(root, from, nm)
                       : plan_references_var_above(root, from, nm))
            return true;
    }
    if (names_out)
        *names_out = names;
    return false;
}

/* Clears the property pruning on the operator below `walk` that binds
 * `var`: a scan of it, or an Expand or var-expand whose destination it
 * is.  The walk passes the operators that carry a variable through; across
 * a WITH's Project or an Aggregate the value goes by its item's source
 * name, so a bare item is followed under that name, and a computed one,
 * or a name no item hands on, ends the walk: no operator below binds it. */
static void
keep_bound_var_props(CypherPlanNode *walk, const char *var)
{
    if (var == NULL)
        return;
    for (; walk != NULL; walk = walk->child)
    {
        if (walk->tag == CYP_PLAN_PROJECT || walk->tag == CYP_PLAN_AGGREGATE)
        {
            CypherProjectItem *items;
            int         count;
            const char *src = NULL;
            bool        named = false;
            int         i;

            if (walk->tag == CYP_PLAN_PROJECT)
            {
                CypherPlanProject *pj = (CypherPlanProject *) walk;

                if (pj->return_star || pj->item_count == 0)
                    continue;
                items = pj->items;
                count = pj->item_count;
            }
            else
            {
                items = ((CypherPlanAggregate *) walk)->group_keys;
                count = ((CypherPlanAggregate *) walk)->group_count;
            }
            for (i = 0; i < count && !named; i++)
            {
                CypherAstNode *e = items[i].expr ? items[i].expr->ast_expr : NULL;
                const char *out = items[i].alias;

                if (out == NULL && e != NULL && e->tag == CYP_AST_IDENT)
                    out = ((CypherAstIdent *) e)->name;
                if (out == NULL || strcmp(out, var) != 0)
                    continue;
                named = true;
                if (e != NULL && e->tag == CYP_AST_IDENT)
                    src = ((CypherAstIdent *) e)->name;
            }
            if (src == NULL)
                return;
            var = src;
            continue;
        }
        if (walk->tag == CYP_PLAN_SCAN_NODES)
        {
            CypherPlanScanNodes *scan = (CypherPlanScanNodes *) walk;

            if (scan->variable != NULL && strcmp(scan->variable, var) == 0)
                scan->skip_node_props = false;
            return;
        }
        if (walk->tag == CYP_PLAN_EXPAND &&
            ((CypherPlanExpand *) walk)->dst_var != NULL &&
            strcmp(((CypherPlanExpand *) walk)->dst_var, var) == 0)
        {
            ((CypherPlanExpand *) walk)->skip_dst_props = false;
            return;
        }
        if (walk->tag == CYP_PLAN_VAR_EXPAND &&
            ((CypherPlanVarExpand *) walk)->dst_var != NULL &&
            strcmp(((CypherPlanVarExpand *) walk)->dst_var, var) == 0)
        {
            ((CypherPlanVarExpand *) walk)->skip_dst_props = false;
            return;
        }
    }
}

/* Sets op's skip_dst_props when its destination's properties are read
 * nowhere (see above).  `above` NULL: the caller has proved every reader
 * above is served otherwise (a parent that backfills the properties), and
 * only the operator's own C-evaluated predicates remain to ask. */
static void
prune_dst_props(CypherPlanNode *root, CypherPlanNode *above, CypherPlanNode *op)
{
    const char *var;

    if (op->tag == CYP_PLAN_EXPAND)
        var = ((CypherPlanExpand *) op)->dst_var;
    else if (op->tag == CYP_PLAN_VAR_EXPAND)
        var = ((CypherPlanVarExpand *) op)->dst_var;
    else
        return;

    if (dst_own_c_reads_props(op))
        return;
    if (above != NULL && var != NULL)
    {
        List       *names = NIL;

        /* Every reader: the clauses walked across, then the plan above. */
        if (binding_read_across(root, above, op, var, true, &names))
            return;
        /* A chain's outer Expand reads this destination as its source,
         * under the name a WITH between may have given it; if it is
         * undirected with C-evaluated destination predicates it may also
         * take that value AS a destination (keep_bound_var_props). */
        if (above != op && above->tag == CYP_PLAN_EXPAND &&
            name_in_names(names, ((CypherPlanExpand *) above)->src_var) &&
            dst_own_c_reads_props(above))
            return;
    }

    if (op->tag == CYP_PLAN_EXPAND)
        ((CypherPlanExpand *) op)->skip_dst_props = true;
    else
        ((CypherPlanVarExpand *) op)->skip_dst_props = true;
}

/* ----------------------------------------------------------------
 * optimize_skip_dst_props: second-pass optimization.
 *
 * Walk the plan tree looking for Expand chains. For each inner Expand
 * in a chain (Expand → ... → Expand), check if the inner Expand's
 * dst_var is referenced by any expression in plan nodes above the
 * outer Expand.  If not, the dst node's properties are only needed
 * as src_id for the next hop — skip fetching n.properties.
 *
 * This avoids transferring large JSONB blobs through SPI for
 * intermediate nodes in multi-hop traversals.
 * ---------------------------------------------------------------- */
/* The inner Expands of a chain one Expand asks about (above). */
#define SKIP_DST_CHAIN_MAX 32

static void
optimize_skip_dst_props(CypherPlanNode *root, CypherPlanNode *node)
{
    CypherPlanNode *walk;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (node == NULL)
        return;
    if (!plan_pass_first_visit(node))
        return;

    if (node->tag == CYP_PLAN_EXPAND)
    {
        CypherPlanExpand *outer_exp = (CypherPlanExpand *) node;

        int         asked = 0;

        /* Walk through the child chain to find inner Expand nodes.
         * Transparent nodes (Filter, etc.) don't block the chain.  Every
         * Expand above an inner one asks about it, the nearest included,
         * so each walks down at most SKIP_DST_CHAIN_MAX Expands: a longer
         * walk repeats the nearer ones' questions, each a walk of the
         * whole plan, and a chain of n hops would cost n^3.  Past the
         * bound the flag stays unset, which keeps the properties. */
        walk = outer_exp->base.child;
        while (walk != NULL && asked < SKIP_DST_CHAIN_MAX)
        {
            if (walk->tag == CYP_PLAN_EXPAND)
            {
                asked++;
                CypherPlanExpand *inner_exp = (CypherPlanExpand *) walk;

                /* Check if inner_exp's dst_var is referenced anywhere
                 * above outer_exp in the plan tree.  Use the
                 * props-aware predicate so id(b) / count(b) / count(*)
                 * don't block the skip.
                 *
                 * Skip the optimization when the inner Expand
                 * participates in a named-path projection — its dst
                 * gets serialized verbatim into the path, props and
                 * all, so it absolutely needs full props fetched. */
                if (inner_exp->path_slot >= 0)
                {
                    /* Path participant: keep props. */
                }
                else if (!inner_exp->skip_dst_props)
                {
                    /* Every Expand above on the chain asks again; one
                     * that found the properties unread has settled it,
                     * since this pass only ever sets the flag. */
                    prune_dst_props(root, (CypherPlanNode *) outer_exp,
                                    (CypherPlanNode *) inner_exp);
                }

                /* Continue walking to find deeper Expand chain members */
                walk = inner_exp->base.child;
            }
            else if (walk->tag == CYP_PLAN_FILTER)
            {
                /* Filters between Expands may reference the variable —
                 * the plan_references_var_above check handles this since
                 * Filter is between root and outer_exp's subtree. But
                 * the Filter's own predicate must also be checked. */
                CypherPlanFilter *flt = (CypherPlanFilter *) walk;
                CypherPlanNode *inner = walk->child;

                /* Find the inner Expand below this Filter */
                while (inner != NULL && inner->tag == CYP_PLAN_FILTER)
                    inner = inner->child;

                if (inner != NULL && inner->tag == CYP_PLAN_EXPAND)
                {
                    CypherPlanExpand *inner_exp = (CypherPlanExpand *) inner;

                    /* An anonymous destination has no variable to
                     * reference; prune_dst_props still asks its own
                     * C-evaluated predicates (an inline map). */
                    if (inner_exp->dst_var != NULL &&
                        flt->predicate != NULL &&
                        ast_expr_needs_var_props(flt->predicate->ast_expr,
                                                 inner_exp->dst_var))
                    {
                        /* Filter uses dst_var via prop access — keep props */
                        walk = inner->child;
                        continue;
                    }
                    if (!inner_exp->skip_dst_props)
                        prune_dst_props(root, (CypherPlanNode *) outer_exp,
                                        (CypherPlanNode *) inner_exp);
                }
                walk = NULL;  /* stop walking through non-Expand */
            }
            /* Walk through Project nodes to find inner
             * Expand chains separated by WITH clauses.  The dst_var
             * reference check uses plan_references_var_above(root,
             * outer_exp, ...) which correctly checks the entire plan
             * above the outer Expand, regardless of Projects in between. */
            else if (walk->tag == CYP_PLAN_PROJECT &&
                     plexaridb_opt_cross_project_pruning)
            {
                walk = walk->child;
            }
            else
                break;  /* ScanNodes, Cartesian, etc. — end of chain */
        }
    }

    /* Recurse into children */
    optimize_skip_dst_props(root, node->child);
    if (node->right_child)
        optimize_skip_dst_props(root, node->right_child);

    if (node->tag == CYP_PLAN_CALL_SUBQUERY)
    {
        CypherPlanCallSubquery *csq = (CypherPlanCallSubquery *) node;
        optimize_skip_dst_props(csq->inner_plan, csq->inner_plan);
    }
}

/* ----------------------------------------------------------------
 * optimize_column_pruning: column pruning pass.
 *
 * Walk the plan tree and prune unused columns from SPI queries:
 *
 * 1. Edge property pruning: For each Expand, if the edge variable is
 *    anonymous (NULL) or no expression above the Expand needs its
 *    properties (id(r), count(r) and r IS [NOT] NULL do not), set
 *    skip_edge_props = true to fetch NULL::jsonb instead of
 *    e.properties.  Edge metadata (_id, _type, _start, _end) is
 *    still materialized for path construction and trail semantics.
 *
 * 2. Source node property pruning: For each ScanNodes that feeds
 *    directly into an Expand chain (no intervening Project/Aggregate),
 *    if the scan variable is not referenced in any expression above
 *    the Expand, set skip_node_props = true to fetch NULL::jsonb
 *    instead of properties.  The node's _id and _labels are still
 *    materialized for join and label matching.
 *
 * 3. Identity-only node pruning: any other ScanNodes whose variable
 *    nothing in the plan reads past its identity -- the endpoints of a
 *    CREATE, id(n), count(n), n IS NULL -- fetches no properties
 *    either.  The judgement is plan_references_var_props_above from the
 *    root down to the scan, so the scan must lie on the links that walk
 *    descends (plan_reaches_by_walked_links).
 * ---------------------------------------------------------------- */

/* True when `target` lies under `node` through child links and the
 * right child of a Cartesian, Optional or Union alone -- the links
 * plan_references_var_props_above descends -- so a walk from `node`
 * that stops at `target` has passed every operator above it. */
static bool
plan_reaches_by_walked_links_walk(CypherPlanNode *node, CypherPlanNode *target,
                                  uint64 gen)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    for (; node != NULL; node = node->child)
    {
        if (node == target)
            return true;
        if (!plan_walk_first(node, gen))
            return false;
        if ((node->tag == CYP_PLAN_CARTESIAN ||
             node->tag == CYP_PLAN_OPTIONAL ||
             node->tag == CYP_PLAN_UNION) &&
            plan_reaches_by_walked_links_walk(node->right_child, target, gen))
            return true;
    }
    return false;
}

static bool
plan_reaches_by_walked_links(CypherPlanNode *node, CypherPlanNode *target)
{
    return plan_reaches_by_walked_links_walk(node, target, ++plan_walk_gen);
}

/*
 * The column pruning of one plan node: which properties its scan, hop or
 * variable-length walk may leave out, from what the operators above it
 * read.  It is kept out of line so that its many locals do not enlarge
 * the stack frame of optimize_column_pruning, which recurses once per
 * plan node and so as deep as a statement has clauses.
 */
pg_noinline static void
column_pruning_at(CypherPlanNode *root, CypherPlanNode *node)
{
    /* Identity-only node pruning (3 above).  A scan feeding an Expand is
     * rule 2's: the walk answers "read" for an Expand's source.  A scan
     * filling a path keeps the properties the path carries.  Sets the
     * flag, never clears it; keep_bound_var_props, after the children,
     * restores what an undirected Expand's C predicate reads. */
    if (node->tag == CYP_PLAN_SCAN_NODES)
    {
        CypherPlanScanNodes *scan = (CypherPlanScanNodes *) node;

        if (!scan->skip_node_props && scan->variable != NULL &&
            scan->path_slot < 0 &&
            plan_reaches_by_walked_links(root, node) &&
            !plan_references_var_props_above(root, node, scan->variable))
            scan->skip_node_props = true;
    }

    if (node->tag == CYP_PLAN_EXPAND)
    {
        CypherPlanExpand *exp = (CypherPlanExpand *) node;

        /* Edge property pruning: skip e.properties when the edge
         * variable is anonymous or nothing above this Expand needs its
         * properties -- `CASE WHEN r IS NULL ...` reads presence only.
         * Exception: path variables need full edge JSONB for path
         * construction, so skip pruning when path_slot is active. */
        if (exp->path_slot < 0)
        {
            if (exp->edge_var == NULL)
            {
                exp->skip_edge_props = true;
            }
            else if (!plan_references_var_props_above(root,
                                                       (CypherPlanNode *) exp,
                                                       exp->edge_var))
            {
                exp->skip_edge_props = true;
            }
        }

        /* Destination node property pruning: skip
         * n.properties when the destination variable is anonymous or
         * not referenced VIA-PROPS above this Expand.  Anonymous
         * vertices in patterns like (a)-[:R]->() never fetch
         * properties; nor do queries that only consume the dst via
         * id(b) / count(b) / count(*) — those run off the minimal
         * JSONB the skip path emits.
         * Exception: path variables need full node JSONB for path
         * construction, so skip pruning when path_slot is active. */
        if (exp->path_slot < 0)
            prune_dst_props(root, (CypherPlanNode *) exp, (CypherPlanNode *) exp);

        /* Destination key projection: the same walk with the key
         * collector on.  When the destination is read only as dst.k with
         * literal keys, none a temporal accessor's name, the Expand
         * records the keys (dst_prop_keys) and a store-served hop builds
         * the node from them alone. */
        if (exp->path_slot < 0 && exp->dst_var != NULL && !exp->skip_dst_props)
        {
            bool    needs = true;
            int     ki;

            prop_key_collector.active = true;
            prop_key_collector.var = exp->dst_var;
            prop_key_collector.keys = NULL;
            prop_key_collector.n = 0;
            prop_key_collector.cap = 0;
            PG_TRY();
            {
                needs = plan_references_var_props_above(root,
                                                        (CypherPlanNode *) exp,
                                                        exp->dst_var);
            }
            PG_FINALLY();
            {
                prop_key_collector.active = false;
            }
            PG_END_TRY();
            for (ki = 0; !needs && ki < prop_key_collector.n; ki++)
                if (prop_key_is_temporal_accessor(prop_key_collector.keys[ki]))
                    needs = true;
            if (!needs && prop_key_collector.n > 0)
            {
                exp->dst_prop_keys = prop_key_collector.keys;
                exp->dst_prop_key_count = prop_key_collector.n;
            }
        }

        /* Source node property pruning: if the Expand's child chain
         * bottoms out at a ScanNodes whose variable equals src_var,
         * and that variable is not referenced above this Expand,
         * skip fetching properties in the scan SQL.
         *
         * Caveat: when this Expand fills a path variable, the src
         * node gets materialized into the path list — and downstream
         * functions (nodes(p), p[0]) need its properties.  Don't
         * prune in that case. */
        {
            CypherPlanNode *walk = exp->base.child;

            /* Walk through transparent nodes to find ScanNodes */
            while (walk != NULL)
            {
                if (walk->tag == CYP_PLAN_SCAN_NODES)
                {
                    CypherPlanScanNodes *scan = (CypherPlanScanNodes *) walk;
                    List       *names = NIL;

                    /* The scan is this Expand's source only if its binding
                     * reaches the Expand under the source's name, through
                     * any WITH between; and nothing between or above may
                     * read it. */
                    if (scan->variable != NULL &&
                        exp->src_var != NULL &&
                        exp->path_slot < 0 &&
                        !binding_read_across(root, (CypherPlanNode *) exp,
                                             walk, scan->variable, false,
                                             &names) &&
                        name_in_names(names, exp->src_var))
                    {
                        scan->skip_node_props = true;
                    }
                    break;
                }
                else if (walk->tag == CYP_PLAN_FILTER ||
                         walk->tag == CYP_PLAN_EXPAND)
                {
                    /* Filter or another Expand between — keep walking.
                     * For chained Expands, the inner scan feeds
                     * multiple hops; the outermost Expand is checked
                     * to decide if the anchor is referenced above. */
                    walk = walk->child;
                }
                /* Walk through Project nodes so source
                 * ScanNodes below WITH boundaries can be pruned when
                 * the scan variable is unreferenced above the Expand. */
                else if (walk->tag == CYP_PLAN_PROJECT &&
                         plexaridb_opt_cross_project_pruning)
                {
                    walk = walk->child;
                }
                else
                    break;  /* Aggregate, etc. — stop */
            }
        }
    }

    /* VarExpand property pruning — skip JSONB deserialization
     * for edge and destination variables that are anonymous or unreferenced.
     * Path variables require full JSONB for path construction. */
    if (node->tag == CYP_PLAN_VAR_EXPAND)
    {
        CypherPlanVarExpand *vexp = (CypherPlanVarExpand *) node;

        if (vexp->path_slot < 0)
        {
            /* Edge property pruning */
            if (vexp->edge_var == NULL)
            {
                vexp->skip_edge_props = true;
            }
            else if (!plan_references_var_above(root,
                                                 (CypherPlanNode *) vexp,
                                                 vexp->edge_var))
            {
                vexp->skip_edge_props = true;
            }

            /* Sole-reader proof for a pushed edge quantifier: with that
             * conjunct excluded, does anything above still read the
             * relationship variable?  If not, the emitter may decide
             * the quantifier from the store and never build the edges
             * (the Filter passes through the rows the VarExpand has
             * already decided). */
            if (!vexp->skip_edge_props && vexp->edge_quant != 0 &&
                vexp->edge_quant_expr != NULL && vexp->edge_var != NULL)
            {
                /* The Filter carrying the quantifier must sit directly
                 * above this expansion: that is where the emitter's
                 * decision is honoured (the pass-through and the
                 * decided-conjunct evaluation); anywhere else the
                 * quantifier would be evaluated over the null slot. */
                CypherPlanFilter *holder =
                    plan_find_filter_with_conjunct(root, vexp->edge_quant_expr);

                if (holder != NULL && holder->base.child == (CypherPlanNode *) vexp)
                {
                    vexp->edge_quant_sole_reader =
                        !plan_references_var_above_excl(root, (CypherPlanNode *) vexp,
                                                        vexp->edge_var,
                                                        vexp->edge_quant_expr);
                }
            }

            /* Destination property pruning: the general walk over
             * everything above (count(b) and id(b) read no properties)
             * and the var-expand's own post-filter (prune_dst_props). */
            prune_dst_props(root, (CypherPlanNode *) vexp, (CypherPlanNode *) vexp);

            /* Cross-source dst dedup detection.
             * Safe to emit each (dst_id) at most once across all sources
             * ONLY when downstream applies DISTINCT or aggregates with
             * count(DISTINCT b) — otherwise duplicate (src,dst) paths
             * that the caller expects would be lost.
             *
             * Pattern: MATCH (a:X)-[:T*1..N]->(b) RETURN b.prop,
             *          count(DISTINCT b) AS reach
             *   - src_var (a) unreferenced downstream
             *   - dst_var only used in count(DISTINCT b) and b.prop
             *
             * Many sources reaching the same destinations then emit each
             * destination once instead of once per path. */
            if (vexp->path_slot < 0 &&
                vexp->skip_edge_props &&  /* edge identity not used */
                vexp->src_var != NULL &&
                vexp->dst_var != NULL &&
                !vexp->same_src_dst &&
                vexp->path_semantics == 0 &&  /* TRAIL only */
                !plan_references_var_above(root,
                                           (CypherPlanNode *) vexp,
                                           vexp->src_var))
            {
                /* Walk parents to find Aggregate or Distinct above.
                 * Only enable dedup when one is found AND every reference
                 * to dst_var is inside a DISTINCT context (count(DISTINCT b),
                 * group key, or DISTINCT projection). */
                CypherPlanNode *p_walk = root;
                bool dst_safe_for_dedup = false;
                while (p_walk != NULL && p_walk != (CypherPlanNode *) vexp)
                {
                    if (p_walk->tag == CYP_PLAN_DISTINCT)
                    {
                        /* Only if nothing between it and the walk writes:
                         * a write there runs once a row, and a walk that
                         * emits each end once would run it once an end. */
                        const CypherPlanNode *between;

                        dst_safe_for_dedup = true;
                        for (between = p_walk->child;
                             between != NULL && between != (CypherPlanNode *) vexp;
                             between = between->child)
                            if (plan_node_writes(between))
                                dst_safe_for_dedup = false;
                        break;
                    }
                    if (p_walk->tag == CYP_PLAN_AGGREGATE)
                    {
                        CypherPlanAggregate *agg =
                            (CypherPlanAggregate *) p_walk;
                        bool all_safe = true;
                        int ai;
                        const char *mid[DEDUP_BELOW_MAX];
                        int midn = 0;
                        bool mid_ok = true;
                        CypherPlanNode *m = p_walk->child;

                        /* A variable bound BETWEEN this aggregate and the
                         * var-expand (an Expand's node or edge var, a
                         * projection alias, an UNWIND value) carries the
                         * var-expand's row multiplicity into a NEW binding:
                         * count(c) over (f)<-[:H]-(c) is exactly as
                         * multiplicity-sensitive as count(f), though it
                         * never names f.  Collect those variables and hold
                         * them to the same rule as dst_var; a node kind
                         * this walker does not understand refuses the
                         * optimization: an unknown node is a gap in the
                         * proof, not a pass. */
                        while (m != NULL && m != (CypherPlanNode *) vexp &&
                               mid_ok)
                        {
                            if (m->right_child != NULL)
                            {
                                mid_ok = false;
                                break;
                            }
                            switch (m->tag)
                            {
                                case CYP_PLAN_EXPAND:
                                {
                                    CypherPlanExpand *e =
                                        (CypherPlanExpand *) m;
                                    if (e->dst_var && midn < DEDUP_BELOW_MAX)
                                        mid[midn++] = e->dst_var;
                                    if (e->edge_var && midn < DEDUP_BELOW_MAX)
                                        mid[midn++] = e->edge_var;
                                    break;
                                }
                                case CYP_PLAN_VAR_EXPAND:
                                {
                                    CypherPlanVarExpand *v2 =
                                        (CypherPlanVarExpand *) m;
                                    if (v2->dst_var && midn < DEDUP_BELOW_MAX)
                                        mid[midn++] = v2->dst_var;
                                    if (v2->edge_var && midn < DEDUP_BELOW_MAX)
                                        mid[midn++] = v2->edge_var;
                                    break;
                                }
                                case CYP_PLAN_PROJECT:
                                {
                                    CypherPlanProject *pj =
                                        (CypherPlanProject *) m;
                                    int pi;
                                    for (pi = 0; pi < pj->item_count; pi++)
                                        if (pj->items[pi].alias &&
                                            midn < DEDUP_BELOW_MAX)
                                            mid[midn++] = pj->items[pi].alias;
                                    break;
                                }
                                case CYP_PLAN_UNWIND:
                                {
                                    CypherPlanUnwind *u =
                                        (CypherPlanUnwind *) m;
                                    if (u->alias && midn < DEDUP_BELOW_MAX)
                                        mid[midn++] = u->alias;
                                    break;
                                }
                                case CYP_PLAN_FILTER:
                                case CYP_PLAN_DISTINCT:
                                case CYP_PLAN_SORT:
                                case CYP_PLAN_SKIP:
                                case CYP_PLAN_LIMIT:
                                    break;      /* binds nothing */
                                default:
                                    mid_ok = false;
                                    break;
                            }
                            if (midn >= DEDUP_BELOW_MAX)
                                mid_ok = false;
                            m = m->child;
                        }
                        if (m != (CypherPlanNode *) vexp)
                            mid_ok = false; /* var-expand not on this chain */
                        if (!mid_ok)
                            break;      /* refuse: dedup stays off */

                        /* Each reference to dst_var — or to a mid-chain
                         * variable collected above — must be inside either:
                         * - a group key (b or b.prop)
                         * - count(DISTINCT b)
                         * - an aggregate that's order-independent over dups
                         *
                         * Also count(*) needs every emission (Delete4 [2]):
                         * dedup would drop (src,dst) duplicate pairs that
                         * count(*) is supposed to count. */
                        for (ai = 0; ai < agg->agg_count && all_safe; ai++)
                        {
                            CypherExprPlan *ep = agg->agg_items[ai].expr;
                            CypherAstFuncCall *fc;
                            bool refs_marked;
                            int mi;

                            CypherAstFuncCall *calls[16];
                            int         ncalls = 0;
                            int         ci;

                            if (ep == NULL || ep->ast_expr == NULL)
                                continue;
                            refs_marked =
                                ast_expr_references_var(ep->ast_expr,
                                                        vexp->dst_var);
                            for (mi = 0; mi < midn && !refs_marked; mi++)
                                if (ast_expr_references_var(ep->ast_expr,
                                                            mid[mi]))
                                    refs_marked = true;
                            /* An item that is not one aggregate call and
                             * reads b: not proven safe. */
                            if (refs_marked &&
                                !(ep->ast_expr->tag == CYP_AST_FUNC_CALL &&
                                  exec_is_agg_func_name(((CypherAstFuncCall *)
                                                         ep->ast_expr)->func_name)))
                            {
                                all_safe = false;
                                break;
                            }
                            /* Each aggregate call anywhere in the item --
                             * toString(count(*)) holds one as count(*)
                             * does -- through the shared expression walk. */
                            cypher_find_aggregates(ep->ast_expr, calls, &ncalls, 16);
                            if (ncalls >= 16)
                            {
                                all_safe = false;   /* too many to prove */
                                break;
                            }
                            for (ci = 0; ci < ncalls && all_safe; ci++)
                            {
                                fc = calls[ci];
                                /* Dropping the duplicate (a,b) emissions
                                 * leaves only an aggregate that ignores
                                 * how often a row repeats: a DISTINCT one,
                                 * min, max.  count(*), count(1), count(a),
                                 * sum, collect ... count every emission
                                 * (Delete4 [2]), whatever they name. */
                                if (fc->distinct ||
                                    strcasecmp(fc->func_name, "min") == 0 ||
                                    strcasecmp(fc->func_name, "max") == 0)
                                    continue;
                                all_safe = false;
                            }
                        }

                        if (all_safe)
                            dst_safe_for_dedup = true;
                        break;  /* don't walk past Aggregate */
                    }
                    p_walk = p_walk->child;
                }

                /* Cross-source dedup is sound only when the input rows are
                 * INTERCHANGEABLE: any other variable the child subtree
                 * binds (an UNWIND value, a projected alias, another
                 * pattern's node) that is referenced above the var-expand
                 * distinguishes rows, and dropping a repeated dst under a
                 * different value of it changes answers: UNWIND [a, b] AS
                 * pid MATCH (p {id: pid})-[:T*1..2]-(f) RETURN pid,
                 * count(DISTINCT f) would lose pid=b's group.  A residual
                 * Filter between them can mask the gap; the correlated
                 * anchor plan has none. */
                if (dst_safe_for_dedup)
                {
                    const char *below[DEDUP_BELOW_MAX];
                    int below_n = 0;

                    if (!collect_bound_vars_below(vexp->base.child,
                                                  &below[0], &below_n))
                        dst_safe_for_dedup = false;
                    else
                    {
                        int bi;

                        for (bi = 0; bi < below_n && dst_safe_for_dedup; bi++)
                        {
                            if (vexp->src_var != NULL &&
                                strcmp(below[bi], vexp->src_var) == 0)
                                continue;
                            if (plan_references_var_above(root,
                                                          (CypherPlanNode *) vexp,
                                                          below[bi]))
                                dst_safe_for_dedup = false;
                        }
                    }
                }

                /* A hop of the clause above reads the walk's list to
                 * keep off its relationships: one trail per end would
                 * answer for that end's other trails. */
                if (vexp->list_read_above)
                    dst_safe_for_dedup = false;

                if (dst_safe_for_dedup)
                    vexp->dedup_dst_global = true;

                /* Stub emission (nodes built with their id and no
                 * properties) + survivor backfill for the
                 * trailing-hop chain.  When the dedup'd var-expand's dst
                 * feeds an IMMEDIATE parent Expand as its src, the
                 * frontier rows need only ids for that Expand's probe;
                 * every reference to the dst var's properties sits ABOVE
                 * the Expand and sees the backfilled (real) node.  The
                 * var-expand then emits _id-only stubs and the Expand
                 * batch-fetches properties for the DISTINCT src ids in
                 * its OUTPUT rows -- survivors only.
                 *
                 * src_label on the Expand must be NULL or the
                 * var-expand's one destination label: its bound-src
                 * label re-check reads _labels from the (stub) src
                 * JSONB, which carries that label alone (below).  A
                 * triadic closure on the source is refused for the same
                 * reason. */
                if (vexp->dedup_dst_global && !vexp->skip_dst_props)
                {
                    /* Immediate parent lookup: single-child spine walk
                     * from root (right_child branches never contain a
                     * MATCH-chain VarExpand's direct consumer). */
                    CypherPlanNode *pw = root;
                    CypherPlanExpand *pexp = NULL;

                    while (pw != NULL && pw->child != (CypherPlanNode *) vexp)
                        pw = pw->child;
                    if (pw != NULL && pw->tag == CYP_PLAN_EXPAND)
                        pexp = (CypherPlanExpand *) pw;

                    /* src_label on the Expand triggers an emission-time
                     * _labels re-check against the (stub) src JSONB.  The
                     * stub carries exactly the var-expand's single dst
                     * label (the walk's emitter checks that each node it
                     * emits carries it), so the check passes iff the two
                     * labels
                     * are the same one; any OTHER re-match label declines. */
                    if (pexp != NULL &&
                        pexp->src_var != NULL &&
                        strcmp(pexp->src_var, vexp->dst_var) == 0 &&
                        (pexp->triadic_src_var == NULL ||
                         strcmp(pexp->triadic_src_var,
                                vexp->dst_var) != 0))
                    {
                        const char *vdst_l =
                            (vexp->dst_label_count == 1)
                            ? vexp->dst_labels[0]
                            : (vexp->dst_label_count == 0
                               ? vexp->dst_label : NULL);

                        if (pexp->src_label == NULL ||
                            (vdst_l != NULL &&
                             strcmp(pexp->src_label, vdst_l) == 0))
                        {
                            /* The parent backfills the properties for
                             * every reader above; the var-expand's own
                             * post-filter still reads its rows. */
                            prune_dst_props(root, NULL, (CypherPlanNode *) vexp);
                            if (vexp->skip_dst_props)
                                pexp->backfill_src_props = true;
                        }
                    }
                }
            }
        }
    }
}

static void
optimize_column_pruning(CypherPlanNode *root, CypherPlanNode *node)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (node == NULL)
        return;
    if (!plan_pass_first_visit(node))
        return;

    column_pruning_at(root, node);

    /* Recurse into children */
    optimize_column_pruning(root, node->child);
    if (node->right_child)
        optimize_column_pruning(root, node->right_child);

    /* An undirected Expand whose destination predicates the executor
     * evaluates in C (dst_own_c_reads_props) may take a sibling row's
     * SOURCE value as the destination (the eff_dst override), so the
     * operator that binds its source -- a scan, an Expand, a var-expand
     * -- must carry properties too: a stripped value fails the predicate
     * and drops valid rows (MatchWhere2 [1]).  After the children's own
     * pruning, which may have stripped it. */
    if (node->tag == CYP_PLAN_EXPAND && dst_own_c_reads_props(node))
        keep_bound_var_props(node->child, ((CypherPlanExpand *) node)->src_var);

    if (node->tag == CYP_PLAN_CALL_SUBQUERY)
    {
        CypherPlanCallSubquery *csq = (CypherPlanCallSubquery *) node;
        optimize_column_pruning(csq->inner_plan, csq->inner_plan);
    }
}

/* ----------------------------------------------------------------
 * optimize_expand_stub_pairing: late materialization along an Expand
 * chain.
 *
 * An Expand whose destination feeds the Expand directly above it as that
 * Expand's source, and whose properties nothing reads below the parent's
 * output, needs only ids on the way: the parent probes by id, and every
 * reference to the properties sits above it.  The child then fetches no
 * properties and the parent backfills its output rows' distinct source
 * ids -- after a sort-limit, the survivors alone.  The executor honors
 * the child's flag only while the parent's own exec_expand runs it.
 *
 * The parent must read nothing of its source but the id and labels: no
 * path, no predicate or inline property map reading it, no key prune or
 * closure naming it, and no undirected hop, whose source-source edges
 * borrow a source value as a destination.
 * ---------------------------------------------------------------- */
static bool
expand_reads_src_props(CypherPlanExpand *pe, const char *var)
{
    int i;

    if (pe->path_slot >= 0 || pe->direction == CYP_REL_BOTH)
        return true;
    if ((pe->dst_where_expr && ast_expr_needs_var_props(pe->dst_where_expr, var)) ||
        (pe->edge_where_expr && ast_expr_needs_var_props(pe->edge_where_expr, var)) ||
        (pe->dst_inline_props && ast_expr_needs_var_props(pe->dst_inline_props, var)) ||
        (pe->edge_inline_props && ast_expr_needs_var_props(pe->edge_inline_props, var)))
        return true;
    for (i = 0; i < pe->sort_hint_count; i++)
    {
        if (pe->sort_hints[i].expr == NULL ||
            ast_expr_needs_var_props(pe->sort_hints[i].expr->ast_expr, var))
            return true;
    }
    if ((pe->key_prune_var && strcmp(pe->key_prune_var, var) == 0) ||
        (pe->triadic_src_var && strcmp(pe->triadic_src_var, var) == 0) ||
        (pe->triadic_dst_var && strcmp(pe->triadic_dst_var, var) == 0))
        return true;
    return false;
}

static void
optimize_expand_stub_pairing(CypherPlanNode *node)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (node == NULL)
        return;
    if (!plan_pass_first_visit(node))
        return;

    if (node->tag == CYP_PLAN_EXPAND && node->child != NULL &&
        node->child->tag == CYP_PLAN_EXPAND)
    {
        CypherPlanExpand *pe = (CypherPlanExpand *) node;
        CypherPlanExpand *c = (CypherPlanExpand *) node->child;

        if (c->dst_var != NULL && !c->skip_dst_props && c->path_slot < 0 &&
            pe->src_var != NULL && strcmp(pe->src_var, c->dst_var) == 0 &&
            !expand_reads_src_props(pe, c->dst_var))
        {
            c->stub_dst_props = true;
            pe->backfill_src_props = true;
        }
    }

    optimize_expand_stub_pairing(node->child);
    if (node->right_child)
        optimize_expand_stub_pairing(node->right_child);
    if (node->tag == CYP_PLAN_CALL_SUBQUERY)
        optimize_expand_stub_pairing(((CypherPlanCallSubquery *) node)->inner_plan);
}

/* ----------------------------------------------------------------
 * optimize_late_materialization: keyed node stubs below a bounded Sort.
 *
 * The point (M) is a Sort that keeps at most top_k rows.  Below it, down
 * to a chain of Expands, the segment holds Projects, Filters, Sorts and
 * at least one Aggregate.  A chain destination is stubbed -- the
 * store-backed chain execution builds it from its identity, its labels
 * and the keys the segment
 * reads, and M rebuilds it whole in the rows it keeps -- when every use
 * of it in the segment is one a stub answers as the whole node does:
 *   - a property v.k with a literal key, collected (a temporal accessor's
 *     name, a reserved key or the stub's marker key declines);
 *   - id(v), count(v), v IS [NOT] NULL;
 *   - v passed on under its own name by a Project, or as a grouping key
 *     (an Aggregate groups a node by its id);
 *   - v carried by an aggregate item: collect(v), or collect of a map
 *     literal holding v as an entry's value, optionally under head() or
 *     last().  Above, the item is read only as r.f for an entry f that
 *     holds no stub, or passed on under its own name.
 * Anything else -- a node compared, sorted, converted, renamed or handed
 * to any other function -- needs the whole node, and the variable is not
 * stubbed.  So no stub reaches anything that reads more of it than it
 * holds, and M replaces every stub, nested ones included, in the rows it
 * keeps.
 *
 * Where a grouping sits between the chain and the Sort, the chain's own
 * bounded modes (a top-K over a store column, the key prune) and the
 * sort-limit pushdown cannot bound the rows; that is the shape this pass
 * serves, and it requires the Aggregate.
 * ---------------------------------------------------------------- */
#define LM_MAX_VARS 16
#define LM_MAX_NODES 64

typedef struct LmVar
{
    const char *name;
    CypherPlanExpand *exp;      /* a candidate's producer; NULL: a carrier */
    int         pos;            /* the producer's or the Aggregate's index */
    bool        ok;
    char      **keys;           /* candidate: keys read; carrier: entries
                                 * holding stubs */
    int         nkeys;
    int         cap;
    bool        whole;          /* carrier: the value is the stub itself,
                                 * or a list of stubs */
    uint32      carries;        /* carrier: bit c = candidate c rides in it */
} LmVar;

static bool
lm_has_key(const LmVar *v, const char *k)
{
    int i;

    for (i = 0; i < v->nkeys; i++)
        if (strcmp(v->keys[i], k) == 0)
            return true;
    return false;
}

static void
lm_add_key(LmVar *v, const char *k)
{
    if (lm_has_key(v, k))
        return;
    if (v->nkeys == v->cap)
    {
        v->cap = v->cap > 0 ? v->cap * 2 : 4;
        v->keys = v->keys ? repalloc(v->keys, sizeof(char *) * v->cap)
                          : palloc(sizeof(char *) * v->cap);
    }
    v->keys[v->nkeys++] = pstrdup(k);
}

/* One expression's uses of v: a candidate collects the keys it reads; a
 * carrier may be read only at entries holding no stub. */
static void
lm_use(LmVar *v, CypherAstNode *e)
{
    bool    needs = true;
    int     i;

    if (!v->ok || e == NULL)
        return;
    prop_key_collector.active = true;
    prop_key_collector.var = v->name;
    prop_key_collector.keys = NULL;
    prop_key_collector.n = 0;
    prop_key_collector.cap = 0;
    PG_TRY();
    {
        needs = ast_expr_needs_var_props(e, v->name);
    }
    PG_FINALLY();
    {
        prop_key_collector.active = false;
    }
    PG_END_TRY();
    if (needs)
    {
        v->ok = false;
        return;
    }
    for (i = 0; i < prop_key_collector.n; i++)
    {
        const char *k = prop_key_collector.keys[i];

        if (prop_key_is_temporal_accessor(k))
        {
            v->ok = false;
            return;
        }
        if (v->exp != NULL)
        {
            if (pdb_is_reserved_prop_key(k, (int) strlen(k)) ||
                strcmp(k, PDB_KEY_LM_STUB) == 0)
            {
                v->ok = false;
                return;
            }
            lm_add_key(v, k);
        }
        else if (v->whole || lm_has_key(v, k))
        {
            v->ok = false;
            return;
        }
    }
}

/* Every variable live at segment index i: produced, or carried, below. */
static void
lm_use_all(LmVar *vars, int nv, int i, CypherAstNode *e)
{
    int j;

    for (j = 0; j < nv; j++)
        if (vars[j].pos > i)
            lm_use(&vars[j], e);
}

static int
lm_live_var(LmVar *vars, int nv, int i, const char *name, bool candidate)
{
    int j;

    for (j = 0; j < nv; j++)
        if (vars[j].pos > i && vars[j].ok &&
            (vars[j].exp != NULL) == candidate &&
            strcmp(vars[j].name, name) == 0)
            return j;
    return -1;
}

/* A Project item or grouping key: a variable passed on under its own
 * name is no use; an alias that rebinds a live variable's name ends it. */
static void
lm_item(LmVar *vars, int nv, int i, CypherAstNode *e, const char *alias)
{
    int j;

    if (e != NULL && e->tag == CYP_AST_IDENT &&
        (alias == NULL || strcmp(alias, ((CypherAstIdent *) e)->name) == 0))
        return;
    if (alias != NULL)
        for (j = 0; j < nv; j++)
            if (vars[j].pos > i && strcmp(vars[j].name, alias) == 0)
                vars[j].ok = false;
    lm_use_all(vars, nv, i, e);
}

/* An aggregate item that carries candidates: collect(v), or collect of a
 * map literal with candidates as entry values, optionally under head()
 * or last().  False: not that shape, the caller classifies the item. */
static bool
lm_carrier(LmVar *vars, int *nv, int i, CypherAstNode *e, const char *alias)
{
    CypherAstFuncCall *fc;
    CypherAstNode *x;
    LmVar  *c;
    int     j, k;

    if (alias == NULL || e == NULL || e->tag != CYP_AST_FUNC_CALL ||
        *nv >= LM_MAX_VARS)
        return false;
    fc = (CypherAstFuncCall *) e;
    if (fc->func_name != NULL && fc->args.count == 1 &&
        fc->args.items[0] != NULL && fc->args.items[0]->tag == CYP_AST_FUNC_CALL &&
        (pg_strcasecmp(fc->func_name, "head") == 0 ||
         pg_strcasecmp(fc->func_name, "last") == 0))
        fc = (CypherAstFuncCall *) fc->args.items[0];
    if (fc->func_name == NULL || pg_strcasecmp(fc->func_name, "collect") != 0 ||
        fc->distinct || fc->args.count != 1 || fc->args.items[0] == NULL)
        return false;
    x = fc->args.items[0];

    if (x->tag == CYP_AST_IDENT)
    {
        j = lm_live_var(vars, *nv, i, ((CypherAstIdent *) x)->name, true);
        if (j < 0)
            return false;
        c = &vars[*nv];
        memset(c, 0, sizeof(*c));
        c->whole = true;
        c->carries = (uint32) 1 << j;
    }
    else if (x->tag == CYP_AST_LITERAL_MAP)
    {
        CypherAstLiteralMap *m = (CypherAstLiteralMap *) x;
        bool    any = false;

        for (k = 0; k < m->entries.count; k++)
        {
            CypherAstMapEntry *me = (CypherAstMapEntry *) m->entries.items[k];

            if (me == NULL || me->is_spread || me->key == NULL)
                return false;
            if (me->value != NULL && me->value->tag == CYP_AST_IDENT &&
                lm_live_var(vars, *nv, i, ((CypherAstIdent *) me->value)->name, true) >= 0)
                any = true;
        }
        if (!any)
            return false;
        c = &vars[*nv];
        memset(c, 0, sizeof(*c));
        for (k = 0; k < m->entries.count; k++)
        {
            CypherAstMapEntry *me = (CypherAstMapEntry *) m->entries.items[k];

            j = (me->value != NULL && me->value->tag == CYP_AST_IDENT)
                ? lm_live_var(vars, *nv, i, ((CypherAstIdent *) me->value)->name, true)
                : -1;
            if (j >= 0)
            {
                lm_add_key(c, me->key);
                c->carries |= (uint32) 1 << j;
            }
            else
                lm_use_all(vars, *nv, i, me->value);
        }
    }
    else
        return false;

    for (j = 0; j < *nv; j++)
        if (vars[j].pos > i && strcmp(vars[j].name, alias) == 0)
            vars[j].ok = false;
    c->name = alias;
    c->pos = i;
    c->ok = true;
    (*nv)++;
    return true;
}

static bool
lm_segment(CypherPlanSort *m)
{
    CypherPlanNode *nodes[LM_MAX_NODES];
    LmVar   vars[LM_MAX_VARS];
    CypherPlanNode *walk;
    int     nn = 0, nv = 0, i, j, k;
    bool    in_chain = false, saw_agg = false, any = false;

    for (walk = m->base.child; walk != NULL; walk = walk->child)
    {
        bool chain_node = (walk->tag == CYP_PLAN_EXPAND ||
                           walk->tag == CYP_PLAN_FILTER);

        if (in_chain && !chain_node)
            break;
        if (walk->right_child != NULL || nn >= LM_MAX_NODES)
            return false;
        switch (walk->tag)
        {
            case CYP_PLAN_EXPAND:
                in_chain = true;
                break;
            case CYP_PLAN_AGGREGATE:
                saw_agg = true;
                break;
            case CYP_PLAN_FILTER:
            case CYP_PLAN_PROJECT:
            case CYP_PLAN_SORT:
                break;
            default:
                return false;
        }
        nodes[nn++] = walk;
    }
    if (!in_chain || !saw_agg)
        return false;

    /* The candidates: chain destinations a stub can stand for. */
    for (i = 0; i < nn && nv < LM_MAX_VARS; i++)
    {
        CypherPlanExpand *e;

        if (nodes[i]->tag != CYP_PLAN_EXPAND)
            continue;
        e = (CypherPlanExpand *) nodes[i];
        if (e->dst_var == NULL || e->dst_slot < 0 || e->path_slot >= 0 ||
            e->skip_dst_props || e->dst_already_bound || e->exists_only ||
            e->same_src_dst ||
            e->edge_type_count != 1 || e->triadic_src_var != NULL ||
            e->anti_join_count > 0)
            continue;
        memset(&vars[nv], 0, sizeof(LmVar));
        vars[nv].name = e->dst_var;
        vars[nv].exp = e;
        vars[nv].pos = i;
        vars[nv].ok = true;
        for (j = 0; j < nv; j++)
            if (strcmp(vars[j].name, e->dst_var) == 0)
                vars[j].ok = vars[nv].ok = false;
        nv++;
    }
    if (nv == 0)
        return false;

    /* Bottom-up: each node's uses of what is live below it. */
    for (i = nn - 1; i >= 0; i--)
    {
        CypherPlanNode *n = nodes[i];

        switch (n->tag)
        {
            case CYP_PLAN_EXPAND:
            {
                CypherPlanExpand *e = (CypherPlanExpand *) n;

                /* A hop above a candidate's reads only its id, unless a
                 * path, an undirected hop (whose source-source edges
                 * borrow the source's value) or a name it binds or
                 * prunes by says otherwise; its predicates and pushed
                 * sort keys are uses like any other. */
                for (j = 0; j < nv; j++)
                {
                    const char *vn = vars[j].name;

                    if (vars[j].pos <= i)
                        continue;
                    if (e->path_slot >= 0 || e->direction == CYP_REL_BOTH ||
                        (e->dst_var && strcmp(e->dst_var, vn) == 0) ||
                        (e->edge_var && strcmp(e->edge_var, vn) == 0) ||
                        (e->path_var && strcmp(e->path_var, vn) == 0) ||
                        (e->key_prune_var && strcmp(e->key_prune_var, vn) == 0) ||
                        (e->triadic_src_var && strcmp(e->triadic_src_var, vn) == 0) ||
                        (e->triadic_dst_var && strcmp(e->triadic_dst_var, vn) == 0))
                    {
                        vars[j].ok = false;
                        continue;
                    }
                    lm_use(&vars[j], e->dst_where_expr);
                    lm_use(&vars[j], e->edge_where_expr);
                    lm_use(&vars[j], e->dst_inline_props);
                    lm_use(&vars[j], e->edge_inline_props);
                    for (k = 0; k < e->sort_hint_count; k++)
                    {
                        if (e->sort_hints[k].expr == NULL)
                            vars[j].ok = false;
                        else
                            lm_use(&vars[j], e->sort_hints[k].expr->ast_expr);
                    }
                }
                break;
            }
            case CYP_PLAN_FILTER:
            {
                CypherPlanFilter *f = (CypherPlanFilter *) n;

                lm_use_all(vars, nv, i, f->predicate ? f->predicate->ast_expr : NULL);
                break;
            }
            case CYP_PLAN_SORT:
            {
                CypherPlanSort *st = (CypherPlanSort *) n;

                for (k = 0; k < st->spec_count; k++)
                    lm_use_all(vars, nv, i,
                               st->specs[k].expr ? st->specs[k].expr->ast_expr : NULL);
                break;
            }
            case CYP_PLAN_PROJECT:
            {
                CypherPlanProject *pj = (CypherPlanProject *) n;

                if (pj->return_star)
                    return false;
                for (k = 0; k < pj->item_count; k++)
                    lm_item(vars, nv, i,
                            pj->items[k].expr ? pj->items[k].expr->ast_expr : NULL,
                            pj->items[k].alias);
                break;
            }
            case CYP_PLAN_AGGREGATE:
            {
                CypherPlanAggregate *ag = (CypherPlanAggregate *) n;

                for (k = 0; k < ag->group_count; k++)
                    lm_item(vars, nv, i,
                            ag->group_keys[k].expr ? ag->group_keys[k].expr->ast_expr : NULL,
                            ag->group_keys[k].alias);
                for (k = 0; k < ag->agg_count; k++)
                {
                    CypherAstNode *e = ag->agg_items[k].expr
                        ? ag->agg_items[k].expr->ast_expr : NULL;

                    if (!lm_carrier(vars, &nv, i, e, ag->agg_items[k].alias))
                        lm_item(vars, nv, i, e, ag->agg_items[k].alias);
                }
                break;
            }
            default:
                return false;
        }
    }
    /* M's own keys are read before it rehydrates. */
    for (k = 0; k < m->spec_count; k++)
        lm_use_all(vars, nv, -1, m->specs[k].expr ? m->specs[k].expr->ast_expr : NULL);

    /* A carrier read whole ends what it carries. */
    for (j = 0; j < nv; j++)
        if (vars[j].exp == NULL && !vars[j].ok)
            for (k = 0; k < nv; k++)
                if (vars[j].carries & ((uint32) 1 << k))
                    vars[k].ok = false;

    for (j = 0; j < nv; j++)
    {
        if (vars[j].exp == NULL || !vars[j].ok)
            continue;
        vars[j].exp->lm_dst_stub = true;
        vars[j].exp->lm_dst_keys = vars[j].keys;
        vars[j].exp->lm_dst_key_count = vars[j].nkeys;
        vars[j].exp->lm_k = m->top_k;
        any = true;
    }
    if (any)
        m->lm_rehydrate = true;
    return any;
}

static void
optimize_late_materialization(CypherPlanNode *root)
{
    CypherPlanNode *walk;

    for (walk = root; walk != NULL; walk = walk->child)
        if (walk->tag == CYP_PLAN_SORT && ((CypherPlanSort *) walk)->top_k > 0 &&
            lm_segment((CypherPlanSort *) walk))
            return;
}

/* ----------------------------------------------------------------
 * optimize_latest_topk: "the latest per group, then the top K" over a
 * chain of Expands, such as each person's most recent like of a
 * message, then the K most recent:
 *
 *   Sort (top-K, S2)
 *     Aggregate (grouping keys: chain node variables; items: head(collect(x)))
 *       Projects passing variables on or aliasing keys, and one Sort (S1)
 *         Expand ... Expand (a linear chain)
 *
 * Every item is head(collect(x)), so a group's output is its first row
 * under S1, and the Sort keeps the K groups first under S2.  The chain's
 * emission may keep only those paths (native_latest_prune), and the
 * operators above give the rows they give over every path.  A key is a
 * literal property of a chain node or edge, under toInteger or not; x is
 * a chain node variable, an S1 key's alias, or a map of those; S2's keys
 * are properties of grouping variables or the head's values.  Any other
 * shape sets nothing.
 * ---------------------------------------------------------------- */
typedef struct LtAlias
{
    const char *name;
    CypherLatestKey src;
} LtAlias;

typedef struct LtCtx
{
    const char *node_var[CYPHER_LATEST_MAX + 1];    /* position -> name */
    const char *edge_var[CYPHER_LATEST_MAX + 1];    /* hop -> name */
    int         hops;
    LtAlias     alias[16];          /* a Project's alias of a key */
    int         nalias;
    LtAlias     head[16];           /* a head's value, by item and entry */
    const char *head_item[16];
    int         nhead;
} LtCtx;

static int
lt_node_pos(const LtCtx *c, const char *name)
{
    int p;

    for (p = 0; p <= c->hops; p++)
        if (c->node_var[p] != NULL && strcmp(c->node_var[p], name) == 0)
            return p;
    return -1;
}

/* The hop whose relationship variable is name, or -1. */
static int
lt_edge_pos(const LtCtx *c, const char *name)
{
    int h;

    for (h = 1; h <= c->hops; h++)
        if (c->edge_var[h] != NULL && strcmp(c->edge_var[h], name) == 0)
            return h;
    return -1;
}

static bool
lt_key_ok(const char *key)
{
    return key != NULL && !prop_key_is_temporal_accessor(key) &&
           !pdb_is_reserved_prop_key(key, (int) strlen(key));
}

static bool
lt_same_key(const CypherLatestKey *a, const CypherLatestKey *b)
{
    return a->edge == b->edge && a->pos == b->pos && strcmp(a->key, b->key) == 0;
}

/* A key: v.k on a chain variable, or a Project's alias of one, under
 * toInteger or not (a key's values are integers or the selection
 * declines, and toInteger keeps an integer). */
static bool
lt_resolve(const LtCtx *c, CypherAstNode *e, CypherLatestKey *out)
{
    int     i;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (e == NULL)
        return false;
    switch (e->tag)
    {
        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) e;

            return fc->func_name != NULL &&
                   pg_strcasecmp(fc->func_name, "toInteger") == 0 &&
                   !fc->distinct && fc->args.count == 1 &&
                   lt_resolve(c, fc->args.items[0], out);
        }
        case CYP_AST_IDENT:
            /* The latest alias of the name: a later WITH that aliases it
             * again shadows the earlier one. */
            for (i = c->nalias - 1; i >= 0; i--)
                if (strcmp(c->alias[i].name, ((CypherAstIdent *) e)->name) == 0)
                {
                    *out = c->alias[i].src;
                    return true;
                }
            return false;
        case CYP_AST_PROP_ACCESS:
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *) e;
            const char *v;
            int     p;

            if (!lt_key_ok(pa->prop_name) || pa->expr == NULL ||
                pa->expr->tag != CYP_AST_IDENT)
                return false;
            v = ((CypherAstIdent *) pa->expr)->name;
            if ((p = lt_node_pos(c, v)) >= 0)
                out->edge = false;
            else
            {
                for (p = 1; p <= c->hops; p++)
                    if (c->edge_var[p] != NULL && strcmp(c->edge_var[p], v) == 0)
                        break;
                if (p > c->hops)
                    return false;
                out->edge = true;
            }
            out->pos = (int8) p;
            out->key = pa->prop_name;
            return true;
        }
        default:
            return false;
    }
}

/* S2's key: a grouping variable's property, or a head's value (whole, or
 * a map entry), under toInteger or not. */
static bool
lt_resolve_s2(const LtCtx *c, const CypherLatestTopK *d, CypherAstNode *e,
              CypherLatestKey *out)
{
    const char *item = NULL;
    const char *entry = NULL;
    int     i;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (e == NULL)
        return false;
    if (e->tag == CYP_AST_FUNC_CALL)
    {
        CypherAstFuncCall *fc = (CypherAstFuncCall *) e;

        return fc->func_name != NULL &&
               pg_strcasecmp(fc->func_name, "toInteger") == 0 &&
               !fc->distinct && fc->args.count == 1 &&
               lt_resolve_s2(c, d, fc->args.items[0], out);
    }
    if (e->tag == CYP_AST_IDENT)
        item = ((CypherAstIdent *) e)->name;
    else if (e->tag == CYP_AST_PROP_ACCESS &&
             ((CypherAstPropAccess *) e)->expr != NULL &&
             ((CypherAstPropAccess *) e)->expr->tag == CYP_AST_IDENT)
    {
        CypherAstPropAccess *pa = (CypherAstPropAccess *) e;
        const char *v = ((CypherAstIdent *) pa->expr)->name;
        int     p = lt_node_pos(c, v);

        for (i = 0; p >= 0 && i < d->ngroup; i++)
            if (d->group_pos[i] == p)
            {
                if (!lt_key_ok(pa->prop_name))
                    return false;
                out->edge = false;
                out->pos = (int8) p;
                out->key = pa->prop_name;
                return true;
            }
        item = v;
        entry = pa->prop_name;
    }
    if (item == NULL)
        return false;
    for (i = 0; i < c->nhead; i++)
        if (strcmp(c->head_item[i], item) == 0 &&
            ((entry == NULL && c->head[i].name == NULL) ||
             (entry != NULL && c->head[i].name != NULL &&
              strcmp(c->head[i].name, entry) == 0)))
        {
            *out = c->head[i].src;
            return true;
        }
    return false;
}

/* x's value: a chain node variable (its identity a head holds), or a key
 * S1 orders by (equal across a tie). */
static bool
lt_head_value(LtCtx *c, CypherLatestTopK *d, CypherAstNode *v,
              const char *item, const char *entry)
{
    CypherLatestKey k;
    int     p, i;

    if (v != NULL && v->tag == CYP_AST_IDENT &&
        (p = lt_node_pos(c, ((CypherAstIdent *) v)->name)) >= 0)
    {
        if (d->nhead >= CYPHER_LATEST_MAX)
            return false;
        d->head_pos[d->nhead++] = (int8) p;
        return true;
    }
    if (!lt_resolve(c, v, &k) || c->nhead >= (int) lengthof(c->head))
        return false;
    for (i = 0; i < d->n1; i++)
        if (lt_same_key(&k, &d->s1[i]))
        {
            c->head_item[c->nhead] = item;
            c->head[c->nhead].name = entry;
            c->head[c->nhead].src = k;
            c->nhead++;
            return true;
        }
    return false;
}

static bool
lt_shape(CypherPlanSort *m)
{
    LtCtx  *c = palloc0(sizeof(LtCtx));
    CypherLatestTopK *d = palloc0(sizeof(CypherLatestTopK));
    CypherPlanAggregate *ag;
    CypherPlanSort *s1 = NULL;
    CypherPlanProject *proj[8];
    CypherPlanExpand *top[CYPHER_LATEST_MAX];
    CypherPlanNode *walk;
    int     nproj = 0, nh = 0, h, i, j;

    if (m->sort_pushed_down || m->spec_count > CYPHER_LATEST_MAX)
        return false;
    walk = m->base.child;
    if (walk == NULL || walk->tag != CYP_PLAN_AGGREGATE || walk->right_child != NULL)
        return false;
    ag = (CypherPlanAggregate *) walk;
    for (walk = ag->base.child; walk != NULL && walk->tag != CYP_PLAN_EXPAND;
         walk = walk->child)
    {
        if (walk->right_child != NULL)
            return false;
        if (walk->tag == CYP_PLAN_SORT && s1 == NULL)
            s1 = (CypherPlanSort *) walk;
        else if (walk->tag == CYP_PLAN_PROJECT && nproj < (int) lengthof(proj))
            proj[nproj++] = (CypherPlanProject *) walk;
        else
            return false;
    }
    if (s1 == NULL || s1->sort_pushed_down || s1->top_k > 0 ||
        s1->spec_count > CYPHER_LATEST_MAX)
        return false;
    for (; walk != NULL && walk->tag == CYP_PLAN_EXPAND; walk = walk->child)
    {
        if (nh >= CYPHER_LATEST_MAX || walk->right_child != NULL)
            return false;
        top[nh++] = (CypherPlanExpand *) walk;
    }

    /* A linear chain: hop h from position h-1 to position h. */
    c->hops = nh;
    for (h = 1; h <= nh; h++)
    {
        CypherPlanExpand *e = top[nh - h];

        if (e->path_slot >= 0 || e->edge_type_count != 1 || e->exists_only ||
            e->dst_already_bound || e->src_var == NULL || e->dst_var == NULL)
            return false;
        if (h == 1)
            c->node_var[0] = e->src_var;
        else if (strcmp(e->src_var, c->node_var[h - 1]) != 0)
            return false;
        c->node_var[h] = e->dst_var;
        c->edge_var[h] = e->edge_var;
        d->hop[h - 1] = e;
    }
    for (i = 0; i <= nh; i++)
        for (j = 0; j <= nh; j++)
            if ((i != j && strcmp(c->node_var[i], c->node_var[j]) == 0) ||
                (j >= 1 && c->edge_var[j] != NULL &&
                 strcmp(c->node_var[i], c->edge_var[j]) == 0))
                return false;

    /* The Projects, lowest first: names passed on, keys aliased.  A
     * Project's items read the names before it, so its own aliases join
     * the list only after all of them are resolved. */
    for (i = nproj - 1; i >= 0; i--)
    {
        CypherPlanProject *pj = proj[i];
        int         added = 0;

        if (pj->return_star)
            return false;
        for (j = 0; j < pj->item_count; j++)
        {
            CypherAstNode *e = pj->items[j].expr ? pj->items[j].expr->ast_expr : NULL;
            const char *a = pj->items[j].alias;
            CypherLatestKey k;

            if (e != NULL && e->tag == CYP_AST_IDENT &&
                (a == NULL || strcmp(a, ((CypherAstIdent *) e)->name) == 0))
                continue;
            if (a == NULL || c->nalias + added >= (int) lengthof(c->alias) ||
                lt_node_pos(c, a) >= 0 || lt_edge_pos(c, a) > 0 ||
                !lt_resolve(c, e, &k))
                return false;
            c->alias[c->nalias + added].name = a;
            c->alias[c->nalias + added].src = k;
            added++;
        }
        c->nalias += added;
    }

    /* S1: a group's first row. */
    for (i = 0; i < s1->spec_count; i++)
    {
        if (s1->specs[i].slot_index >= 0 || s1->specs[i].expr == NULL ||
            !lt_resolve(c, s1->specs[i].expr->ast_expr, &d->s1[i]))
            return false;
        d->s1[i].desc = !s1->specs[i].ascending;
    }
    d->n1 = s1->spec_count;

    /* The grouping keys: chain node variables under their own names. */
    if (ag->group_count < 1 || ag->group_count > CYPHER_LATEST_MAX || ag->agg_count < 1)
        return false;
    for (i = 0; i < ag->group_count; i++)
    {
        CypherAstNode *e = ag->group_keys[i].expr ? ag->group_keys[i].expr->ast_expr : NULL;
        const char *a = ag->group_keys[i].alias;
        int     p;

        if (e == NULL || e->tag != CYP_AST_IDENT ||
            (a != NULL && strcmp(a, ((CypherAstIdent *) e)->name) != 0) ||
            (p = lt_node_pos(c, ((CypherAstIdent *) e)->name)) < 0)
            return false;
        d->group_pos[d->ngroup++] = (int8) p;
    }

    /* Every item head(collect(x)). */
    for (i = 0; i < ag->agg_count; i++)
    {
        CypherAstNode *e = ag->agg_items[i].expr ? ag->agg_items[i].expr->ast_expr : NULL;
        const char *a = ag->agg_items[i].alias;
        CypherAstFuncCall *fc;
        CypherAstNode *x;

        if (a == NULL || e == NULL || e->tag != CYP_AST_FUNC_CALL)
            return false;
        fc = (CypherAstFuncCall *) e;
        if (fc->func_name == NULL || pg_strcasecmp(fc->func_name, "head") != 0 ||
            fc->args.count != 1 || fc->args.items[0] == NULL ||
            fc->args.items[0]->tag != CYP_AST_FUNC_CALL)
            return false;
        fc = (CypherAstFuncCall *) fc->args.items[0];
        if (fc->func_name == NULL || pg_strcasecmp(fc->func_name, "collect") != 0 ||
            fc->distinct || fc->args.count != 1 || fc->args.items[0] == NULL)
            return false;
        x = fc->args.items[0];
        if (x->tag == CYP_AST_LITERAL_MAP)
        {
            CypherAstLiteralMap *mp = (CypherAstLiteralMap *) x;

            for (j = 0; j < mp->entries.count; j++)
            {
                CypherAstMapEntry *me = (CypherAstMapEntry *) mp->entries.items[j];

                if (me == NULL || me->is_spread || me->key == NULL ||
                    !lt_head_value(c, d, me->value, a, me->key))
                    return false;
            }
        }
        else if (!lt_head_value(c, d, x, a, NULL))
            return false;
    }

    /* S2: the K groups. */
    for (i = 0; i < m->spec_count; i++)
    {
        if (m->specs[i].slot_index >= 0 || m->specs[i].expr == NULL ||
            !lt_resolve_s2(c, d, m->specs[i].expr->ast_expr, &d->s2[i]))
            return false;
        d->s2[i].desc = !m->specs[i].ascending;
    }
    d->n2 = m->spec_count;
    d->hops = nh;
    d->k = m->top_k;
    top[0]->latest = d;
    return true;
}

static void
optimize_latest_topk(CypherPlanNode *root)
{
    CypherPlanNode *walk;

    for (walk = root; walk != NULL; walk = walk->child)
        if (walk->tag == CYP_PLAN_SORT && ((CypherPlanSort *) walk)->top_k > 0 &&
            lt_shape((CypherPlanSort *) walk))
            return;
}

/* ============================================================================
 * Index-aware query generation
 *
 * When an Expand node has:
 *   - anonymous edge (edge_var == NULL, edge_slot < 0)
 *   - no named path variable (path_slot < 0)
 *   - skip_edge_props already set (from column pruning)
 * Then the executor can replace e.edge_id with 0::bigint in the SELECT,
 * making the edges portion fully answerable from the covering index
 * (from_node, edge_type) INCLUDE (to_node) — an index-only scan.
 * ============================================================================ */
static void
optimize_index_aware(CypherPlanNode *node)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (node == NULL)
        return;
    if (!plan_pass_first_visit(node))
        return;

    if (node->tag == CYP_PLAN_EXPAND)
    {
        CypherPlanExpand *exp = (CypherPlanExpand *) node;

        /* Conditions for index-only scan hint:
         * 1. Edge variable is anonymous (not referenced for JSONB or uniqueness)
         * 2. No named path (paths need real edge_id for path construction)
         * 3. Edge properties already pruned (skip_edge_props = true)
         * 4. No edge inline property filters (would need heap access anyway)
         * 5. No edge WHERE predicates on properties (would need heap access)
         * 6. Direction is RIGHT or LEFT (BOTH uses OR in WHERE which
         *    can't use a single directional covering index) */
        if (exp->edge_var == NULL &&
            exp->edge_slot < 0 &&
            exp->path_slot < 0 &&
            exp->skip_edge_props &&
            exp->edge_inline_props == NULL &&
            exp->edge_where_expr == NULL &&
            exp->direction != CYP_REL_BOTH)
        {
            exp->index_only_hint = true;
        }
    }

    /* Recurse into children.  Skip over linear CREATE chains to avoid
     * blowing the stack on queries with thousands of CREATE clauses. */
    {
        CypherPlanNode *walk = node->child;
        while (walk &&
               (walk->tag == CYP_PLAN_CREATE_NODE ||
                walk->tag == CYP_PLAN_CREATE_EDGE) &&
               walk->right_child == NULL)
        {
            walk = walk->child;
        }
        optimize_index_aware(walk);
    }
    if (node->right_child)
        optimize_index_aware(node->right_child);

    if (node->tag == CYP_PLAN_CALL_SUBQUERY)
    {
        CypherPlanCallSubquery *csq = (CypherPlanCallSubquery *) node;
        optimize_index_aware(csq->inner_plan);
    }
}

/* ----------------------------------------------------------------
 * optimize_dead_variables: dead variable elimination.
 *
 * Two optimizations for WITH projections:
 *
 * 1. Dead item pruning: For each WITH Project, check whether each
 *    projection item's alias is referenced by any expression in plan
 *    nodes above the Project. If not, mark item_dead[i] = true so
 *    the executor skips evaluating that expression per-row.
 *
 * 2. Identity WITH elimination: When a WITH Project is a pure
 *    passthrough (all items are simple variable references matching
 *    their alias) and has no Sort, Distinct, Skip, or Limit
 *    between the Project and its consumer, eliminate the Project
 *    node entirely by patching the parent's child pointer.
 *    Exception: never eliminate a Project whose parent is
 *    ProduceResults (that's the final RETURN).
 * ---------------------------------------------------------------- */

/*
 * The seal of the WITH whose stack node is in: the WITH's top, which may
 * be the node itself or a Filter, Sort, Distinct or reset Project above
 * the WITH's Project.  NULL when node is in no WITH's stack.
 */
static CypherPlanNode *
scope_seal_of(CypherPlanNode *node)
{
    CypherPlanNode *top = node->scope_seal_top ? node->scope_seal_top : node;

    return top->scope_sealed ? top : NULL;
}

/*
 * Does the seal of the WITH whose Project node is guard something above
 * it?  The seal nulls the names the WITH drops; a name the plan below the
 * Project gave a value (mentioned there, or imported) matters above only
 * if the plan above the WITH's top names it again -- binds it afresh or
 * reads it.  When none is named above, the Project may go and the seal
 * with it: its rows would reach the clauses above unchanged anyway.
 * Otherwise the Project stays, so the rows the seal nulls in place are
 * the ones it built.
 */
static bool
scope_seal_needed_above(CypherPlanNode *root, CypherPlanNode *node)
{
    CypherPlanNode *seal = scope_seal_of(node);
    int         i;

    if (seal == NULL)
        return false;
    /* A node an OPTIONAL MATCH's input shares with its right branch is
     * reached twice; once bypassed on the first path, the second path
     * must agree (its walk above would now see the first path's plan),
     * or the two sides of the join would read differently sealed rows. */
    if (seal->scope_seal_released)
        return false;
    for (i = 0; i < seal->scope_drop_count; i++)
    {
        const char *nm = seal->scope_drop[i];

        if ((seal->scope_drop_slots[i] < seal->scope_import_count ||
             plan_mentions_var(node->child, NULL, nm)) &&
            plan_mentions_var(root, seal, nm))
            return true;
    }
    return false;
}

/*
 * is_identity_project: return true if every projection item is a simple
 * variable reference (CYP_AST_IDENT) whose name matches the item alias.
 * These projects just copy values to the same slots — pure overhead.
 */
static bool
is_identity_project(CypherPlanProject *proj)
{
    int i;

    if (proj->return_star || proj->is_final_return)
        return false;

    if (proj->item_count == 0)
        return false;

    for (i = 0; i < proj->item_count; i++)
    {
        CypherProjectItem *item = &proj->items[i];

        if (item->expr == NULL || item->expr->ast_expr == NULL)
            return false;

        if (item->expr->ast_expr->tag != CYP_AST_IDENT)
            return false;

        if (item->alias == NULL)
            return false;

        /* Check if the ident name matches the alias — identity projection */
        {
            CypherAstIdent *id = (CypherAstIdent *) item->expr->ast_expr;
            if (strcmp(id->name, item->alias) != 0)
                return false;
        }
    }

    return true;
}

/*
 * is_identity_after_dead_pruning: return true if all LIVE (non-dead)
 * projection items are identity (variable reference matching alias).
 * Allows Project elimination even when some items are dead,
 * as long as the remaining live items are pure passthrough.
 */
static bool
is_identity_after_dead_pruning(CypherPlanProject *proj)
{
    int i;
    int live_count = 0;

    if (proj->return_star || proj->is_final_return)
        return false;

    if (proj->item_count == 0 || proj->item_dead == NULL)
        return false;

    for (i = 0; i < proj->item_count; i++)
    {
        CypherProjectItem *item = &proj->items[i];

        /* Skip dead items — they're never evaluated */
        if (proj->item_dead[i])
            continue;

        live_count++;

        if (item->expr == NULL || item->expr->ast_expr == NULL)
            return false;

        if (item->expr->ast_expr->tag != CYP_AST_IDENT)
            return false;

        if (item->alias == NULL)
            return false;

        {
            CypherAstIdent *id = (CypherAstIdent *) item->expr->ast_expr;
            if (strcmp(id->name, item->alias) != 0)
                return false;
        }
    }

    /* Must have at least one live identity item */
    return (live_count > 0);
}

/*
 * parent_has_pagination: is there a Distinct, Skip or Limit node on the
 * child chain from `parent` down to `target` (a Project)?  plan_return
 * builds input → Sort → Project → Distinct → Skip → Limit, so a Sort is
 * BELOW the Project (project_child_has_sort checks it) and
 * Distinct/Skip/Limit are ABOVE it, which this walk finds.
 */
static bool
parent_has_pagination(CypherPlanNode *parent, CypherPlanNode *target)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    /* Walk from parent down toward target, checking for pagination nodes */
    if (parent == NULL || parent == target)
        return false;

    switch (parent->tag)
    {
        case CYP_PLAN_DISTINCT:
        case CYP_PLAN_SKIP:
        case CYP_PLAN_LIMIT:
            return true;
        default:
            break;
    }

    /* Check if target is reachable through child */
    if (parent->child == target)
        return false;

    /* Keep walking through the chain */
    return parent_has_pagination(parent->child, target);
}

/*
 * The parents of every node of a plan, by node.  A node an OPTIONAL MATCH
 * shares between the Optional's input and its pattern has two; every other
 * node one (the root's is NULL).  A CALL subquery's plan is gathered with
 * the plan that holds it, its root under NULL.
 */
typedef struct PlanParentsEntry
{
    CypherPlanNode *node;           /* the key */
    List           *parents;        /* CypherPlanNode *, NULL for a root */
} PlanParentsEntry;

/* The map and the context that holds it and its lists, apart from the
 * plan's: a cached plan does not carry it, and it is deleted with
 * plan_parents_free once the pass ends. */
typedef struct PlanParents
{
    HTAB           *map;
    MemoryContext   cxt;
} PlanParents;

static void
plan_parents_gather(PlanParents *parents, CypherPlanNode *node,
                    CypherPlanNode *parent)
{
    PlanParentsEntry *e;
    bool        found;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (node == NULL)
        return;
    e = (PlanParentsEntry *) hash_search(parents->map, &node, HASH_ENTER, &found);
    if (!found)
        e->parents = NIL;
    e->parents = lappend(e->parents, parent);   /* in parents->cxt */
    if (found)
        return;                     /* its children are gathered */
    plan_parents_gather(parents, node->child, node);
    plan_parents_gather(parents, node->right_child, node);
    if (node->tag == CYP_PLAN_CALL_SUBQUERY)
        plan_parents_gather(parents,
                            ((CypherPlanCallSubquery *) node)->inner_plan, NULL);
}

static PlanParents *
plan_parents_build(CypherPlanNode *root)
{
    HASHCTL     ctl;
    PlanParents *parents;
    MemoryContext cxt;
    MemoryContext old;

    cxt = AllocSetContextCreate(CurrentMemoryContext, "plan parents",
                                ALLOCSET_SMALL_SIZES);
    old = MemoryContextSwitchTo(cxt);
    parents = (PlanParents *) palloc(sizeof(PlanParents));
    parents->cxt = cxt;
    memset(&ctl, 0, sizeof(ctl));
    ctl.keysize = sizeof(CypherPlanNode *);
    ctl.entrysize = sizeof(PlanParentsEntry);
    ctl.hcxt = cxt;
    parents->map = hash_create("plan parents", 64, &ctl,
                               HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    plan_parents_gather(parents, root, NULL);
    MemoryContextSwitchTo(old);
    return parents;
}

static void
plan_parents_free(PlanParents *parents)
{
    MemoryContextDelete(parents->cxt);
}

static List *
plan_parents_of(PlanParents *parents, CypherPlanNode *node)
{
    PlanParentsEntry *e;

    e = (PlanParentsEntry *) hash_search(parents->map, &node, HASH_FIND, NULL);
    return e != NULL ? e->parents : NIL;
}

/* A node bypassed: its child takes its parents in its place. */
static void
plan_parents_replace(PlanParents *parents, CypherPlanNode *below,
                     CypherPlanNode *bypassed, List *its_parents)
{
    PlanParentsEntry *e;
    ListCell   *lc;
    MemoryContext old;

    if (below == NULL)
        return;
    e = (PlanParentsEntry *) hash_search(parents->map, &below, HASH_FIND, NULL);
    if (e == NULL)
        return;
    old = MemoryContextSwitchTo(parents->cxt);
    e->parents = list_delete_ptr(e->parents, bypassed);
    foreach(lc, its_parents)
        e->parents = list_append_unique_ptr(e->parents, lfirst(lc));
    MemoryContextSwitchTo(old);
}

/*
 * project_child_has_sort: check if the Project's child is a Sort node.
 * Sort below a Project means the projection ordering matters.
 */
static bool
project_child_has_sort(CypherPlanProject *proj)
{
    return (proj->base.child != NULL &&
            proj->base.child->tag == CYP_PLAN_SORT);
}

static void
optimize_dead_variables(CypherPlanNode *root, CypherPlanNode *node,
                        PlanParents *parents)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (node == NULL || !plan_pass_first_visit(node))
        return;

    if (node->tag == CYP_PLAN_PROJECT)
    {
        CypherPlanProject *proj = (CypherPlanProject *) node;
        List       *ps = plan_parents_of(parents, node);
        bool        any_distinct = false;
        bool        bypassable = ps != NIL;
        ListCell   *lc;

        /* Decided over every parent at once: the input an OPTIONAL MATCH
         * shares with its pattern has two, and both read what this
         * Project hands on (plan_parents_of). */
        foreach(lc, ps)
        {
            CypherPlanNode *parent = (CypherPlanNode *) lfirst(lc);

            if (parent == NULL)
                bypassable = false;
            else
            {
                if (parent->tag == CYP_PLAN_DISTINCT)
                    any_distinct = true;
                if (parent->tag == CYP_PLAN_PRODUCE_RESULTS ||
                    parent_has_pagination(parent, node))
                    bypassable = false;
            }
        }

        /* Only optimize WITH projections, not final RETURN.
         * Also skip when a parent is Distinct — even if the projected
         * alias isn't referenced above, Distinct uses the projected
         * value to dedupe rows; marking it dead breaks dedup. */
        if (!proj->is_final_return && !proj->return_star &&
            proj->item_count > 0 && !any_distinct)
        {
            int i;
            int dead_count = 0;

            /* Allocate item_dead array */
            proj->item_dead = palloc0(proj->item_count * sizeof(bool));

            for (i = 0; i < proj->item_count; i++)
            {
                const char *alias = proj->items[i].alias;

                if (alias == NULL)
                    continue;

                /* Check if this alias is referenced anywhere above
                 * this Project node in the plan tree */
                if (!plan_references_var_above(root, node, alias))
                {
                    proj->item_dead[i] = true;
                    dead_count++;
                }
            }

            /* Identity WITH elimination: if the Project is a pure
             * passthrough and has no Sort child or Distinct/Skip/Limit
             * above it, eliminate it by re-pointing every parent's child.
             *
             * Also eliminate when dead items are pruned
             * and remaining live items are all identity — the dead items
             * are never evaluated, so the entire Project is overhead. */
            if ((dead_count == 0 ? is_identity_project(proj)
                                 : is_identity_after_dead_pruning(proj)) &&
                !project_child_has_sort(proj) &&
                bypassable &&
                !scope_seal_needed_above(root, node))
            {
                CypherPlanNode *below = proj->base.child;

                /* Bypass the Project: each parent → Project.child.  The
                 * seal of its WITH guards nothing above
                 * (scope_seal_needed_above) and goes with it, though the
                 * WITH's top may stay: the executor skips a released
                 * seal. */
                if (scope_seal_of(node) != NULL)
                    scope_seal_of(node)->scope_seal_released = true;
                foreach(lc, ps)
                {
                    CypherPlanNode *parent = (CypherPlanNode *) lfirst(lc);

                    if (parent->child == node)
                        parent->child = below;
                    if (parent->right_child == node)
                        parent->right_child = below;
                }
                plan_parents_replace(parents, below, node, ps);

                /* Continue optimizing from the replacement node */
                optimize_dead_variables(root, below, parents);
                return;
            }
        }
    }

    /* Recurse into children */
    optimize_dead_variables(root, node->child, parents);
    if (node->right_child)
        optimize_dead_variables(root, node->right_child, parents);

    if (node->tag == CYP_PLAN_CALL_SUBQUERY)
    {
        CypherPlanCallSubquery *csq = (CypherPlanCallSubquery *) node;
        optimize_dead_variables(csq->inner_plan, csq->inner_plan, parents);
    }
}

/*
 * A statement that ends in CREATE returns its counts, not its rows: the
 * ProduceResults over a CREATE node has no column, so the node value the
 * last create would bind for each row is never read.  Marked only for that
 * node -- the one applied last -- and only without a path, whose binding
 * reads the elements' slots.
 */
static void
optimize_create_unread(CypherPlanProduceResults *pr)
{
    CypherPlanCreateNode *cn;

    if (pr == NULL || pr->column_count != 0 || pr->base.child == NULL ||
        pr->base.child->tag != CYP_PLAN_CREATE_NODE)
        return;
    cn = (CypherPlanCreateNode *) pr->base.child;
    if (cn->variable != NULL && cn->path_var == NULL && cn->path_elem_count == 0 &&
        !cn->var_bound_before)
        cn->var_unread = true;
}

/* ============================================================================
 * Public Planner API
 * ============================================================================ */

/*
 * Every seal a WITH set (with_scope_seal) still sits on a node of the plan
 * after the optimizer passes, or a pass bypassed the WITH's Project after
 * proving the seal guards nothing above it (scope_seal_released).  The
 * executor applies a seal where a node's rows leave it
 * (cypher_exec_scope_seal), so a seal on a node no longer in the plan is a
 * WITH whose dropped names reach the clauses above.  The executor nulls
 * in place, which is safe only for rows the WITH built: a Project or
 * Aggregate of its own stack still lies under the seal, not the input's
 * rows (a correlated feed is another clause's row).  Either way, refuse
 * the plan rather than run it.
 */
static void
check_scope_seals(CypherPlanner *p, CypherPlanNode *root)
{
    int         i;

    for (i = 0; i < p->seal_count; i++)
    {
        CypherPlanNode *seal = p->seals[i];
        CypherPlanNode *st;
        List       *todo;
        HTAB       *seen;
        bool        found = false;

        if (seal->scope_seal_released)
            continue;
        todo = list_make1(root);
        seen = plan_visit_set();
        while (todo != NIL && !found)
        {
            CypherPlanNode *n = (CypherPlanNode *) linitial(todo);

            todo = list_delete_first(todo);
            if (n == NULL || !plan_visit_first(seen, n))
                continue;
            if (n == seal)
                found = true;
            else
            {
                if (n->child)
                    todo = lappend(todo, n->child);
                if (n->right_child)
                    todo = lappend(todo, n->right_child);
            }
        }
        list_free(todo);
        hash_destroy(seen);
        if (!found)
            ereport(ERROR,
                    (errcode(ERRCODE_INTERNAL_ERROR),
                     errmsg("internal error: an optimizer pass removed the "
                            "node a WITH sealed its scope on")));

        found = false;
        for (st = seal; st != NULL && st->scope_seal_top == seal;
             st = st->child)
            if (st->tag == CYP_PLAN_AGGREGATE || st->tag == CYP_PLAN_PROJECT)
            {
                found = true;
                break;
            }
        if (!found)
            ereport(ERROR,
                    (errcode(ERRCODE_INTERNAL_ERROR),
                     errmsg("internal error: an optimizer pass removed the "
                            "Project or Aggregate under a WITH's seal")));
    }
}

CypherPlanNode *
cypher_plan_query(CypherAstNode *ast, MemoryContext ctx, char **error_msg)
{
    CypherPlanner p;
    CypherAstQuery *query;
    CypherPlanNode *result = NULL;
    MemoryContext old_ctx;
    char *analyze_error = NULL;
    CypherVarTable *imports = g_import_context;
    bool import_base_layer = imports != NULL && g_import_base_layer;
    int i;

    /* The imports set for this call are taken before anything here can
     * raise: one left set by an error would be read by the next planning
     * in this session, after the memory it points into was freed with the
     * failed statement.  The count of imported names is this call's too. */
    g_import_context = NULL;
    g_import_base_layer = false;
    g_import_count = imports != NULL ? imports->count : 0;

    /* cypher_plan_query recurses through plan_when_else / plan_call_subquery
     * for nested queries.  Guard the recursion so a pathological deeply-
     * nested CALL {} or CASE chain doesn't blow the C stack. */
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    /* A floor or a pass number an error left set in an earlier statement
     * guards nothing here. */
    plan_push_floor = NULL;
    plan_pass_gen = 0;

    old_ctx = MemoryContextSwitchTo(ctx);

    /* First: semantic analysis */
    cypher_var_table_init(&g_plan_vars);

    /*
     * If import context is set (correlated CALL {}), pre-seed the var table
     * with imported outer variables so the analyzer accepts references to them.
     */
    if (imports != NULL)
    {
        int         imported_anon = 0;

        for (i = 0; i < imports->count; i++)
        {
            const char *name = imports->entries[i].name;
            char        renamed[48];

            /* A name the outer planning made for an anonymous element is
             * imported, in its slot, under a name of the planner's own
             * that the body cannot write: the body's own anonymous
             * elements, named in this planning or written into its tree
             * by an earlier one, never resolve to the outer ones.  A
             * user's variable keeps its name, whatever it starts with. */
            if (cypher_planner_name_is_generated(name))
            {
                planner_generated_name(&g_plan_vars, &imported_anon,
                                       "import_", renamed, sizeof(renamed));
                name = renamed;
            }
            cypher_var_table_add(&g_plan_vars, name,
                                 imports->entries[i].kind);
        }
    }

    /* A subquery expression's imports are its body's base layer. */
    if (import_base_layer)
        cypher_analyze_set_base_layer(g_import_count);
    if (!cypher_analyze(ast, &g_plan_vars, ctx, &analyze_error))
    {
        g_import_count = 0;
        MemoryContextSwitchTo(old_ctx);
        if (error_msg)
            *error_msg = analyze_error;
        return NULL;
    }

    /* Setup planner */
    p.vars = &g_plan_vars;
    p.ctx = ctx;
    p.error_msg = NULL;
    p.had_error = false;
    p.var_bound = NULL;
    p.var_bound_n = 0;
    p.anon_counter = 0;
    p.import_count = 0;
    p.import_base_layer = false;
    p.shortest_mode = 0;
    p.shortest_k = 0;
    p.shortest_legacy = false;
    p.legacy_single_hop = false;
    p.foreach_depth = 0;
    p.seals = NULL;
    p.seal_count = 0;
    if (g_plan_vars.count > 0)
    {
        p.var_bound = palloc0(g_plan_vars.count * sizeof(bool));
        p.var_bound_n = g_plan_vars.count;
    }

    /* Mark imported vars as bound (they come from outer scope).
     * Save the import count so UNION branches can re-mark them. */
    int saved_import_count = g_import_count;
    if (g_import_count > 0 && p.var_bound != NULL)
    {
        p.import_count = g_import_count;
        p.import_base_layer = import_base_layer;
        for (i = 0; i < g_import_count && i < g_plan_vars.count; i++)
            p.var_bound[i] = true;
        g_import_count = 0;
    }

    if (ast == NULL || ast->tag != CYP_AST_QUERY)
    {
        planner_error(&p, "Expected Query node");
        MemoryContextSwitchTo(old_ctx);
        if (error_msg)
            *error_msg = p.error_msg;
        return NULL;
    }

    query = (CypherAstQuery *) ast;

    /* Plan each single query part */
    for (i = 0; i < query->parts.count; i++)
    {
        CypherAstSingleQuery *sq;
        CypherPlanNode *part;

        if (query->parts.items[i]->tag != CYP_AST_SINGLE_QUERY)
        {
            planner_error(&p, "Expected SingleQuery node");
            break;
        }

        sq = (CypherAstSingleQuery *) query->parts.items[i];

        {
            /* A UNION branch after the first binds its own names: none
             * of an earlier branch's bindings carries into it, only the
             * imported ones (a subquery's outer variables), re-marked.
             * Left marked, the branch's (a)-->(b) read a and b as bound
             * by the branch before and matched nothing. */
            if (i > 0 && p.var_bound != NULL)
            {
                int vi;

                memset(p.var_bound, 0, p.var_bound_n * sizeof(bool));
                for (vi = 0; vi < saved_import_count && vi < p.var_bound_n; vi++)
                    p.var_bound[vi] = true;
            }

            part = plan_single_query(&p, sq);

            if (p.had_error)
                break;

            if (result == NULL)
            {
                result = part;
            }
            else
            {
                /* Set operation: UNION/EXCEPT/INTERSECT with previous */
                CypherPlanUnion *un = MAKE_PLAN(CypherPlanUnion, CYP_PLAN_UNION);
                bool is_all = false;
                CypherSetOpKind op_kind = CYP_SETOP_UNION;

                if (query->union_all && i > 0)
                    is_all = query->union_all[i - 1];
                if (query->set_ops && i > 0)
                    op_kind = query->set_ops[i - 1];

                un->union_all = is_all;
                un->set_op_kind = op_kind;
                un->base.child = result;
                un->base.right_child = part;
                result = (CypherPlanNode *) un;
            }
        }
    }

    /* Wrap in ProduceResults */
    if (result != NULL && !p.had_error)
    {
        CypherPlanProduceResults *pr;

        pr = MAKE_PLAN(CypherPlanProduceResults, CYP_PLAN_PRODUCE_RESULTS);
        pr->base.child = result;
        pr->columns = NULL;
        pr->column_count = 0;
        /* A statement whose every part ends in FINISH returns no row: a
         * WITH before the FINISH leaves its projection on top, which
         * would otherwise answer as a RETURN. */
        pr->finish = query->parts.count > 0;
        for (i = 0; i < query->parts.count && pr->finish; i++)
        {
            CypherAstSingleQuery *sq = (CypherAstSingleQuery *) query->parts.items[i];

            pr->finish = sq->clauses.count > 0 &&
                sq->clauses.items[sq->clauses.count - 1]->tag == CYP_AST_FINISH;
        }
        result = (CypherPlanNode *) pr;

        /* Post-planning optimization: LIMIT pushdown */
        PLAN_PASS(cypher_optimize_plan(result));

        /* A collected node only counted or probed needs no properties. */
        if (plexaridb_opt_skip_dst_props)
            optimize_collect_identity(result);

        /* Skip dst properties for intermediate Expand hops */
        if (plexaridb_opt_skip_dst_props)
            PLAN_PASS(optimize_skip_dst_props(result, result));

        /* Column pruning — skip unused edge/node properties */
        if (plexaridb_opt_column_pruning)
            PLAN_PASS(optimize_column_pruning(result, result));

        /* Index-aware query generation — enable index-only
         * scans by omitting e.edge_id for anonymous edge Expands.
         * Runs after column pruning so skip_edge_props is already set. */
        if (plexaridb_opt_index_aware)
            PLAN_PASS(optimize_index_aware(result));

        /* Dead variable elimination — prune unused WITH
         * projection items and eliminate identity passthrough Projects.
         * Runs after column pruning so property skip hints are set. */
        if (plexaridb_opt_dead_variable_elim)
        {
            PlanParents *parents = plan_parents_build(result);

            PLAN_PASS(optimize_dead_variables(result, result, parents));
            plan_parents_free(parents);
            optimize_create_unread(pr);
        }

        /* Second column pruning pass — now that dead
         * variable elimination has marked item_dead[] on Projects,
         * plan_references_var_above() will skip dead items, enabling
         * pruning of properties that were only kept alive by dead
         * Project items in the first pass. Also re-runs skip_dst_props
         * and index-aware passes to pick up new opportunities. */
        if (plexaridb_opt_cross_project_pruning &&
            plexaridb_opt_dead_variable_elim)
        {
            if (plexaridb_opt_skip_dst_props)
                PLAN_PASS(optimize_skip_dst_props(result, result));
            if (plexaridb_opt_column_pruning)
                PLAN_PASS(optimize_column_pruning(result, result));
            if (plexaridb_opt_index_aware)
                PLAN_PASS(optimize_index_aware(result));
        }

        /* Late materialization along Expand chains, once the pruning
         * passes have settled which destinations keep their properties. */
        if (plexaridb_opt_skip_dst_props)
            PLAN_PASS(optimize_expand_stub_pairing(result));

        /* Existence-witness semi-join proof.  Runs after the
         * pruning passes so the reference checks see final liveness. */
        if (plexaridb_plan_semi_expand)
            PLAN_PASS(optimize_semi_expand(result, result, SEMI_B_NONE, NULL));

        /* Keyed node stubs below a bounded Sort, once the Expands are in
         * their final form. */
        if (plexaridb_opt_late_materialization)
            optimize_late_materialization(result);

        /* The chain's selection for the latest per group, then the top K. */
        optimize_latest_topk(result);

        /* Cardinality estimation: populate estimated_rows on plan nodes */
        cypher_estimate_cardinality(result);

        /* Reorder Cartesian product children so the smaller
         * result set drives the outer loop.  Must run after cardinality
         * estimation so estimated_rows values are available. */
        if (plexaridb_opt_cartesian_reorder)
            PLAN_PASS(optimize_cartesian_order(result));

        check_scope_seals(&p, result);
    }

    MemoryContextSwitchTo(old_ctx);

    if (p.had_error)
    {
        if (error_msg)
            *error_msg = p.error_msg;
        return NULL;
    }

    if (error_msg)
        *error_msg = NULL;

    return result;
}

CypherVarTable *
cypher_plan_get_vars(void)
{
    return &g_plan_vars;
}

/* The entry array is copied too: the next planning reinitializes
 * g_plan_vars, and a table grown in place frees the array it outgrew.
 * The names are shared; nothing frees one alone.  The copy, built by
 * hand, takes a stamp of its own. */
CypherVarTable *
cypher_plan_take_vars(void)
{
    CypherVarTable *vt = palloc(sizeof(CypherVarTable));

    cypher_var_table_copy(vt, &g_plan_vars);
    return vt;
}

uint64
cypher_var_table_next_stamp(void)
{
    static uint64 stamp_counter = 0;

    return ++stamp_counter;
}

/* ============================================================================
 * Plan Node Tag Names
 * ============================================================================ */

const char *
cypher_plan_tag_name(CypherPlanTag tag)
{
    switch (tag)
    {
        case CYP_PLAN_SCAN_NODES:       return "ScanNodes";
        case CYP_PLAN_SCAN_ALL_NODES:   return "ScanAllNodes";
        case CYP_PLAN_EXPAND:           return "Expand";
        case CYP_PLAN_VAR_EXPAND:       return "VarExpand";
        case CYP_PLAN_NODE_BY_ID:       return "NodeById";
        case CYP_PLAN_FILTER:           return "Filter";
        case CYP_PLAN_PROJECT:          return "Project";
        case CYP_PLAN_AGGREGATE:        return "Aggregate";
        case CYP_PLAN_SORT:             return "Sort";
        case CYP_PLAN_SKIP:             return "Skip";
        case CYP_PLAN_LIMIT:            return "Limit";
        case CYP_PLAN_DISTINCT:         return "Distinct";
        case CYP_PLAN_PATH_SELECT:      return "PathSelect";
        case CYP_PLAN_OPTIONAL:         return "Optional";
        case CYP_PLAN_UNION:            return "Union";
        case CYP_PLAN_CARTESIAN:        return "CartesianProduct";
        case CYP_PLAN_CREATE_NODE:      return "CreateNode";
        case CYP_PLAN_CREATE_EDGE:      return "CreateEdge";
        case CYP_PLAN_MERGE_NODE:       return "MergeNode";
        case CYP_PLAN_DELETE_NODE:      return "Delete";
        case CYP_PLAN_DETACH_DELETE:    return "DetachDelete";
        case CYP_PLAN_SET_PROPERTY:     return "SetProperty";
        case CYP_PLAN_SET_LABELS:       return "SetLabels";
        case CYP_PLAN_REMOVE_PROPERTY:  return "RemoveProperty";
        case CYP_PLAN_REMOVE_LABELS:    return "RemoveLabels";
        case CYP_PLAN_UNWIND:           return "Unwind";
        case CYP_PLAN_LOAD_CSV:         return "LoadCsv";
        case CYP_PLAN_LOAD_JSONL:       return "LoadJsonl";
        case CYP_PLAN_PRODUCE_RESULTS:  return "ProduceResults";
        case CYP_PLAN_CALL:             return "Call";
        case CYP_PLAN_FOREACH:          return "Foreach";
        case CYP_PLAN_CALL_SUBQUERY:    return "CallSubquery";
        case CYP_PLAN_ANN_SEARCH:       return "AnnSearch";
        case CYP_PLAN_FOREACH_INPUT:    return "ForeachInput";
        case CYP_PLAN_EMPTY:            return "EmptyResult";
        case CYP_PLAN_CREATE_CONSTRAINT: return "CreateConstraint";
        case CYP_PLAN_DROP_CONSTRAINT:   return "DropConstraint";
        case CYP_PLAN_SHOW_CONSTRAINTS:  return "ShowConstraints";
        case CYP_PLAN_SHOW_TRANSACTIONS: return "ShowTransactions";
        case CYP_PLAN_TERMINATE_TRANSACTIONS: return "TerminateTransactions";
        case CYP_PLAN_CREATE_INDEX:      return "CreateIndex";
        case CYP_PLAN_DROP_INDEX:        return "DropIndex";
        case CYP_PLAN_SHOW_INDEXES:      return "ShowIndexes";
        case CYP_PLAN_SHOW_FUNCTIONS:    return "ShowFunctions";
        case CYP_PLAN_SHOW_PROCEDURES:   return "ShowProcedures";
        case CYP_PLAN_SHOW_SETTINGS:     return "ShowSettings";
        case CYP_PLAN_CREATE_DATABASE:   return "CreateDatabase";
        case CYP_PLAN_DROP_DATABASE:     return "DropDatabase";
        case CYP_PLAN_SHOW_DATABASES:    return "ShowDatabases";
        case CYP_PLAN_ANALYZE_GRAPH:     return "AnalyzeGraph";
        case CYP_PLAN_USE_GRAPH:         return "UseGraph";
        case CYP_PLAN_WHEN_ELSE:         return "WhenElse";
        case CYP_PLAN_CREATE_PROCEDURE:  return "CreateProcedure";
        case CYP_PLAN_DROP_PROCEDURE:    return "DropProcedure";
    }
    return "Unknown";
}

/* ============================================================================
 * Plan Pretty Printer
 * ============================================================================ */

/*
 * The plan is a graph, not a tree: an OPTIONAL MATCH's pattern is planned
 * on the same input as the Optional above it, so that input has two
 * readers, and a chain of n OPTIONAL MATCHes printed as a tree prints
 * about 2^n nodes.  EXPLAIN prints each node once.  A first walk finds the
 * nodes reached more than once; the printing walk gives each of them a
 * label, "#k", where it is printed, and prints "-> #k" at every later
 * reader in place of the node and its subtree.  Labels are numbered in
 * print order, so the same plan prints the same labels.
 */
typedef struct PlanPrintShared
{
    CypherPlanNode *node;           /* hash key */
    int             label;          /* 0 until the node is printed */
} PlanPrintShared;

typedef struct PlanPrintLabels
{
    HTAB       *map;                /* the nodes reached twice; NULL if none */
    int         next;               /* the last label given */
} PlanPrintLabels;

/* Records in labels->map every node the printer reaches more than once.
 * It follows exactly the links plan_print_walk follows. */
static void
plan_print_shared_walk(CypherPlanNode *node, uint64 gen, PlanPrintLabels *labels)
{
    if (node == NULL)
        return;
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    if (!plan_walk_first(node, gen))
    {
        if (labels->map == NULL)
        {
            HASHCTL     ctl;

            memset(&ctl, 0, sizeof(ctl));
            ctl.keysize = sizeof(CypherPlanNode *);
            ctl.entrysize = sizeof(PlanPrintShared);
            ctl.hcxt = CurrentMemoryContext;
            labels->map = hash_create("Cypher EXPLAIN shared nodes", 64, &ctl,
                                      HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        }
        (void) hash_search(labels->map, &node, HASH_ENTER, NULL);
        return;
    }
    plan_print_shared_walk(node->child, gen, labels);
    plan_print_shared_walk(node->right_child, gen, labels);
    if (node->tag == CYP_PLAN_FOREACH)
    {
        CypherPlanForeach *pf = (CypherPlanForeach *) node;
        int         fi;

        for (fi = 0; fi < pf->update_count; fi++)
            plan_print_shared_walk(pf->update_plans[fi], gen, labels);
    }
    if (node->tag == CYP_PLAN_CALL_SUBQUERY)
        plan_print_shared_walk(((CypherPlanCallSubquery *) node)->inner_plan, gen, labels);
}

static void
plan_print_walk(CypherPlanNode *node, StringInfo buf, int depth, uint64 gen,
                PlanPrintLabels *labels)
{
    int indent;
    PlanPrintShared *shared = NULL;

    if (node == NULL)
        return;

    /* Plan tree depth follows query nesting depth; guard the C stack
     * to be defensive against pathological inputs. */
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    for (indent = 0; indent < depth * 2; indent++)
        appendStringInfoChar(buf, ' ');

    if (labels->map != NULL)
        shared = (PlanPrintShared *) hash_search(labels->map, &node, HASH_FIND, NULL);
    if (!plan_walk_first(node, gen))
    {
        /* A later reader of a node printed above: its label only. */
        appendStringInfo(buf, "-> #%d\n", shared != NULL ? shared->label : 0);
        return;
    }
    if (shared != NULL)
    {
        shared->label = ++labels->next;
        appendStringInfo(buf, "#%d ", shared->label);
    }

    switch (node->tag)
    {
        case CYP_PLAN_SCAN_NODES:
        {
            CypherPlanScanNodes *scan = (CypherPlanScanNodes *) node;
            appendStringInfo(buf, "ScanNodes(%s",
                             scan->variable ? scan->variable : "_");
            if (scan->label_or_group_count > 0)
            {
                int gi;
                appendStringInfoChar(buf, ':');
                for (gi = 0; gi < scan->label_or_group_count; gi++)
                {
                    int li;
                    if (gi > 0)
                        appendStringInfoChar(buf, '|');
                    for (li = 0; li < scan->label_or_group_sizes[gi]; li++)
                    {
                        if (li > 0)
                            appendStringInfoChar(buf, '&');
                        appendStringInfoString(buf, scan->label_or_groups[gi][li]);
                    }
                }
            }
            else if (scan->label_count > 0)
            {
                int li;
                for (li = 0; li < scan->label_count; li++)
                    appendStringInfo(buf, ":%s", scan->labels[li]);
            }
            else if (scan->label)
                appendStringInfo(buf, ":%s", scan->label);
            if (scan->inline_props)
                appendStringInfoString(buf, " {props}");
            if (scan->node_id_filter >= 0)
                appendStringInfo(buf, " [id=%ld]", (long) scan->node_id_filter);
            else if (scan->node_id_param_name)
                appendStringInfo(buf, " [id=$%s]", scan->node_id_param_name);
            if (scan->id_subquery_sql)
                appendStringInfoString(buf,
                    scan->id_subquery_sql_negated
                        ? " [id-not-in-sql]" : " [id-in-sql]");
            if (scan->scan_where_expr)
            {
                appendStringInfoString(buf, " [pushdown]");
                /* Indicate GIN-indexable OR rewrite active */
                if (plexaridb_opt_or_index_utilization &&
                    has_or_eq_branch(scan->scan_where_expr))
                    appendStringInfoString(buf, " [bitmap-or-hint]");
            }
            if (scan->sort_hint_count > 0)
                appendStringInfo(buf, " [sort-pushdown=%d]", scan->sort_hint_count);
            if (scan->limit_hint > 0)
                appendStringInfo(buf, " [limit=%d]", scan->limit_hint);
            if (scan->skip_hint > 0)
                appendStringInfo(buf, " [offset=%d]", scan->skip_hint);
            if (scan->index_hint_property)
                appendStringInfo(buf, " [index-hint=%s(%s)]",
                                 scan->index_hint_label ? scan->index_hint_label : "?",
                                 scan->index_hint_property);
            if (scan->scan_hint)
                appendStringInfoString(buf, " [scan-hint]");
            if (scan->skip_node_props)
                appendStringInfoString(buf, " [skip-props]");
            /* Show estimated rows for cost diagnosis */
            if (node->estimated_rows > 0)
                appendStringInfo(buf, " [est-rows=%d]", node->estimated_rows);
            appendStringInfoString(buf, ")\n");
            break;
        }

        case CYP_PLAN_EXPAND:
        {
            CypherPlanExpand *exp = (CypherPlanExpand *) node;
            const char *dir = exp->direction == CYP_REL_RIGHT ? "->"
                            : exp->direction == CYP_REL_LEFT ? "<-"
                            : "--";
            {
                /* Hide planner-internal synthetic names from EXPLAIN output */
                bool show_var = (exp->edge_var != NULL &&
                                 strncmp(exp->edge_var, "_anon_", 6) != 0);
                appendStringInfo(buf, "Expand(%s%s%s%s",
                                 dir,
                                 show_var ? "[" : "",
                                 show_var ? exp->edge_var : "",
                                 show_var ? "]" : "");
            }
            if (exp->edge_type_count == 1)
                appendStringInfo(buf, " :%s", exp->edge_types[0]);
            else if (exp->edge_type_count > 1)
            {
                int ti;
                appendStringInfoString(buf, " :");
                for (ti = 0; ti < exp->edge_type_count; ti++)
                {
                    if (ti > 0) appendStringInfoChar(buf, '|');
                    appendStringInfoString(buf, exp->edge_types[ti]);
                }
            }
            else
                appendStringInfoString(buf, " *");
            if (exp->dst_where_expr || exp->edge_where_expr)
            {
                appendStringInfoString(buf, " [pushdown]");
                /* Indicate GIN-indexable OR rewrite on Expand */
                if (plexaridb_opt_or_index_utilization &&
                    (has_or_eq_branch(exp->dst_where_expr) ||
                     has_or_eq_branch(exp->edge_where_expr)))
                    appendStringInfoString(buf, " [bitmap-or-hint]");
            }
            if (exp->dst_id_subquery_sql)
                appendStringInfoString(buf,
                    exp->dst_id_subquery_sql_negated
                        ? " [dst-id-not-in-sql]" : " [dst-id-in-sql]");
            if (exp->sort_hint_count > 0)
                appendStringInfo(buf, " [sort-pushdown=%d]", exp->sort_hint_count);
            if (exp->limit_hint > 0)
                appendStringInfo(buf, " [limit=%d]", exp->limit_hint);
            if (exp->key_prune_k > 0)
                appendStringInfo(buf, " [key-prune=%s.%s%s k=%d]",
                                 exp->key_prune_var, exp->key_prune_prop,
                                 exp->key_prune_desc ? " desc" : "",
                                 exp->key_prune_k);
            if (exp->skip_dst_props)
                appendStringInfoString(buf, " [skip-dst-props]");
            if (exp->lm_dst_stub)
            {
                int ki;

                appendStringInfoString(buf, " [late-stub");
                for (ki = 0; ki < exp->lm_dst_key_count; ki++)
                    appendStringInfo(buf, "%s%s", ki > 0 ? "," : ": ",
                                     exp->lm_dst_keys[ki]);
                appendStringInfoChar(buf, ']');
            }
            if (exp->latest != NULL)
                appendStringInfo(buf, " [latest-per-group top-%d]", exp->latest->k);
            if (exp->exists_only)
                appendStringInfoString(buf, " [exists-only]");
            /* Indicate literal structural lookup active */
            if (plexaridb_opt_literal_structural_lookups && exp->edge_type_count == 1)
                appendStringInfoString(buf, " [literal-structural]");
            /* Show estimated rows for multi-hop diagnosis */
            if (node->estimated_rows > 0)
                appendStringInfo(buf, " [est-rows=%d]", node->estimated_rows);
            appendStringInfoString(buf, ")\n");
            break;
        }

        case CYP_PLAN_VAR_EXPAND:
        {
            CypherPlanVarExpand *vexp = (CypherPlanVarExpand *) node;
            appendStringInfo(buf, "VarExpand(%s*%d..%d",
                             vexp->direction == CYP_REL_RIGHT ? "->"
                             : vexp->direction == CYP_REL_LEFT ? "<-"
                             : "--",
                             vexp->min_hops,
                             vexp->max_hops);
            if (vexp->edge_type_count == 1)
                appendStringInfo(buf, " :%s", vexp->edge_types[0]);
            else if (vexp->edge_type_count > 1)
            {
                int ti;
                appendStringInfoString(buf, " :");
                for (ti = 0; ti < vexp->edge_type_count; ti++)
                {
                    if (ti > 0) appendStringInfoChar(buf, '|');
                    appendStringInfoString(buf, vexp->edge_types[ti]);
                }
            }
            else
                appendStringInfoString(buf, " *");
            if (vexp->target_node_id >= 0)
                appendStringInfo(buf, " [target=%ld]",
                                 (long) vexp->target_node_id);
            if (vexp->dst_where_expr || vexp->edge_where_expr)
                appendStringInfoString(buf, " [pushdown]");
            if (vexp->select_filter != NULL)
                appendStringInfoString(buf, " [select-after-where]");
            if (vexp->limit_hint > 0)
                appendStringInfo(buf, " [limit=%d]", vexp->limit_hint);
            if (vexp->dedup_dst_global)
                appendStringInfoString(buf, " [dedup-dst-global]");
            appendStringInfoString(buf, ")\n");
            break;
        }

        case CYP_PLAN_FILTER:
        {
            CypherPlanFilter *filt = (CypherPlanFilter *) node;

            if (filt->predicate && filt->predicate->ast_expr &&
                contains_pattern_predicate(filt->predicate->ast_expr))
                appendStringInfoString(buf, "Filter [pattern-predicate]");
            else
                appendStringInfoString(buf, "Filter [scalar]");
            if (filt->limit_hint > 0)
                appendStringInfo(buf, " [lazy-limit=%d]", filt->limit_hint);
            appendStringInfoChar(buf, '\n');
            break;
        }

        case CYP_PLAN_PROJECT:
        {
            CypherPlanProject *proj = (CypherPlanProject *) node;

            if (proj->return_star)
            {
                appendStringInfoString(buf, "Project(*)\n");
            }
            else
            {
                int i;

                appendStringInfoString(buf, "Project(");
                for (i = 0; i < proj->item_count; i++)
                {
                    if (i > 0)
                        appendStringInfoString(buf, ", ");
                    if (proj->item_dead != NULL && proj->item_dead[i])
                        appendStringInfoChar(buf, '~');  /* dead marker */
                    if (proj->items[i].alias)
                        appendStringInfo(buf, "%s", proj->items[i].alias);
                    else
                        appendStringInfoChar(buf, '_');
                }
                appendStringInfoString(buf, ")\n");
            }
            break;
        }

        case CYP_PLAN_AGGREGATE:
        {
            CypherPlanAggregate *agg = (CypherPlanAggregate *) node;
            appendStringInfo(buf, "Aggregate(keys=%d, aggs=%d",
                             agg->group_count, agg->agg_count);
            if (agg->sort_hint_count > 0)
                appendStringInfo(buf, ", sort-pushdown=%d", agg->sort_hint_count);
            if (agg->limit_hint > 0)
                appendStringInfo(buf, ", limit-pushdown=%d", agg->limit_hint);
            appendStringInfoString(buf, ")\n");
            break;
        }

        case CYP_PLAN_SORT:
        {
            CypherPlanSort *sort = (CypherPlanSort *) node;
            int i;

            appendStringInfoString(buf, "Sort(");
            for (i = 0; i < sort->spec_count; i++)
            {
                if (i > 0)
                    appendStringInfoString(buf, ", ");
                appendStringInfoString(buf, sort->specs[i].ascending ? "ASC" : "DESC");
            }
            if (sort->top_k > 0)
                appendStringInfo(buf, " [top-K: %d]", sort->top_k);
            if (sort->lm_rehydrate)
                appendStringInfoString(buf, " [rehydrate]");
            if (sort->distinct_cut_k > 0)
                appendStringInfo(buf, " [distinct-cut k=%d]", sort->distinct_cut_k);
            if (sort->sort_pushed_down)
            {
                appendStringInfoString(buf, " [pushed-to-sql]");
                if (sort->sort_with_predicates)
                    appendStringInfoString(buf, " [sort-predicate-combined]");
            }
            appendStringInfoString(buf, ")\n");
            break;
        }

        case CYP_PLAN_SKIP:
        {
            CypherPlanSkip *skip = (CypherPlanSkip *) node;
            if (skip->count_expr && skip->count_expr->ast_expr &&
                skip->count_expr->ast_expr->tag == CYP_AST_LITERAL_INT)
            {
                CypherAstLiteralInt *lit =
                    (CypherAstLiteralInt *) skip->count_expr->ast_expr;
                appendStringInfo(buf, "Skip(%lld)\n",
                                 (long long) lit->value);
            }
            else
                appendStringInfoString(buf, "Skip(?)\n");
            break;
        }

        case CYP_PLAN_LIMIT:
        {
            CypherPlanLimit *lim = (CypherPlanLimit *) node;
            if (lim->count_expr && lim->count_expr->ast_expr &&
                lim->count_expr->ast_expr->tag == CYP_AST_LITERAL_INT)
            {
                CypherAstLiteralInt *lit =
                    (CypherAstLiteralInt *) lim->count_expr->ast_expr;
                appendStringInfo(buf, "Limit(%lld)\n",
                                 (long long) lit->value);
            }
            else
                appendStringInfoString(buf, "Limit(?)\n");
            break;
        }

        case CYP_PLAN_DISTINCT:
            appendStringInfoString(buf, "Distinct\n");
            break;

        case CYP_PLAN_PATH_SELECT:
        {
            CypherPlanPathSelect *ps = (CypherPlanPathSelect *) node;

            if (ps->select_mode == CYP_SHORTEST_ALL)
                appendStringInfo(buf, "PathSelect(ALL SHORTEST, %s..%s)\n",
                                 ps->start_var, ps->end_var);
            else
                appendStringInfo(buf, "PathSelect(SHORTEST %d, %s..%s)\n",
                                 ps->select_k, ps->start_var, ps->end_var);
            break;
        }

        case CYP_PLAN_OPTIONAL:
            appendStringInfoString(buf, "Optional\n");
            break;

        case CYP_PLAN_UNION:
        {
            CypherPlanUnion *un = (CypherPlanUnion *) node;
            const char *op_name;
            switch (un->set_op_kind)
            {
                case CYP_SETOP_UNION:           op_name = "Union(DISTINCT)"; break;
                case CYP_SETOP_UNION_ALL:       op_name = "Union(ALL)"; break;
                case CYP_SETOP_EXCEPT:          op_name = "Except(DISTINCT)"; break;
                case CYP_SETOP_EXCEPT_ALL:      op_name = "Except(ALL)"; break;
                case CYP_SETOP_INTERSECT:       op_name = "Intersect(DISTINCT)"; break;
                case CYP_SETOP_INTERSECT_ALL:   op_name = "Intersect(ALL)"; break;
                default:                        op_name = "Union(DISTINCT)"; break;
            }
            appendStringInfo(buf, "%s\n", op_name);
            break;
        }

        case CYP_PLAN_CARTESIAN:
            appendStringInfoString(buf, "CartesianProduct");
            if (((CypherPlanCartesian *) node)->correlated_nl)
                appendStringInfoString(buf, " [correlated]");
            if (node->limit_hint > 0)
                appendStringInfo(buf, " [limit=%d]", node->limit_hint);
            appendStringInfoChar(buf, '\n');
            break;

        case CYP_PLAN_CREATE_NODE:
        {
            CypherPlanCreateNode *cn = (CypherPlanCreateNode *) node;
            int i;

            appendStringInfo(buf, "CreateNode(%s",
                             cn->variable ? cn->variable : "_");
            for (i = 0; i < cn->label_count; i++)
                appendStringInfo(buf, ":%s", cn->labels[i]);
            appendStringInfoString(buf, ")\n");
            break;
        }

        case CYP_PLAN_CREATE_EDGE:
        {
            CypherPlanCreateEdge *ce = (CypherPlanCreateEdge *) node;
            appendStringInfo(buf, "CreateEdge(%s-[%s:%s]->%s)\n",
                             ce->src_var ? ce->src_var : "_",
                             ce->variable ? ce->variable : "",
                             ce->edge_type ? ce->edge_type : "?",
                             ce->dst_var ? ce->dst_var : "_");
            break;
        }

        case CYP_PLAN_MERGE_NODE:
        {
            CypherPlanMergeNode *mmn = (CypherPlanMergeNode *) node;
            int mi;

            if (mmn->path_match != NULL)
            {
                appendStringInfo(buf, "MergePath(locks=%d", mmn->path_lock_count);
                if (mmn->path_batch_shape)
                    appendStringInfoString(buf, " batch_shape");
                if (mmn->on_create_count > 0)
                    appendStringInfo(buf, " ON_CREATE=%d", mmn->on_create_count);
                if (mmn->on_match_count > 0)
                    appendStringInfo(buf, " ON_MATCH=%d", mmn->on_match_count);
                appendStringInfoString(buf, ")\n");
                break;
            }
            appendStringInfo(buf, "MergeNode(%s",
                             mmn->variable ? mmn->variable : "_");
            for (mi = 0; mi < mmn->label_count; mi++)
                appendStringInfo(buf, ":%s", mmn->labels[mi]);
            if (mmn->on_create_count > 0)
                appendStringInfo(buf, " ON_CREATE=%d", mmn->on_create_count);
            if (mmn->on_match_count > 0)
                appendStringInfo(buf, " ON_MATCH=%d", mmn->on_match_count);
            appendStringInfoString(buf, ")\n");
            break;
        }

        case CYP_PLAN_DELETE_NODE:
        case CYP_PLAN_DETACH_DELETE:
        {
            CypherPlanDelete *del = (CypherPlanDelete *) node;
            appendStringInfo(buf, "%s(%d exprs)\n",
                             del->detach ? "DetachDelete" : "Delete",
                             del->expr_count);
            break;
        }

        case CYP_PLAN_SET_PROPERTY:
            appendStringInfoString(buf, "SetProperty\n");
            break;

        case CYP_PLAN_SET_LABELS:
        {
            CypherPlanSetLabels *sl = (CypherPlanSetLabels *) node;
            appendStringInfo(buf, "SetLabels(%s:%s)\n", sl->variable, sl->label);
            break;
        }

        case CYP_PLAN_REMOVE_PROPERTY:
            appendStringInfoString(buf, "RemoveProperty\n");
            break;

        case CYP_PLAN_REMOVE_LABELS:
        {
            CypherPlanRemoveLabels *rl = (CypherPlanRemoveLabels *) node;
            appendStringInfo(buf, "RemoveLabels(%s:%s)\n", rl->variable, rl->label);
            break;
        }

        case CYP_PLAN_UNWIND:
        {
            CypherPlanUnwind *uw = (CypherPlanUnwind *) node;
            appendStringInfo(buf, "Unwind(AS %s)\n", uw->alias);
            break;
        }

        case CYP_PLAN_LOAD_CSV:
        {
            CypherPlanLoadCsv *lc = (CypherPlanLoadCsv *) node;
            appendStringInfo(buf, "LoadCsv(%s%s)\n",
                             lc->with_headers ? "WITH HEADERS, " : "",
                             lc->alias);
            break;
        }

        case CYP_PLAN_LOAD_JSONL:
        {
            CypherPlanLoadJsonl *lj = (CypherPlanLoadJsonl *) node;
            appendStringInfo(buf, "LoadJsonl(%s)\n", lj->alias);
            break;
        }

        case CYP_PLAN_PRODUCE_RESULTS:
            appendStringInfoString(buf, "ProduceResults\n");
            break;

        case CYP_PLAN_CALL:
        {
            CypherPlanCall *call = (CypherPlanCall *) node;
            appendStringInfo(buf, "Call(%s)\n",
                             call->procedure_name ? call->procedure_name : "?");
            break;
        }

        case CYP_PLAN_FOREACH:
        {
            CypherPlanForeach *pf = (CypherPlanForeach *) node;
            appendStringInfo(buf, "Foreach(%s)\n",
                             pf->variable ? pf->variable : "_");
            break;
        }

        case CYP_PLAN_FOREACH_INPUT:
            appendStringInfoString(buf, "ForeachInput\n");
            break;

        case CYP_PLAN_CALL_SUBQUERY:
        {
            CypherPlanCallSubquery *csq_p = (CypherPlanCallSubquery *) node;
            if (csq_p->import_count > 0)
            {
                int ci;
                appendStringInfoString(buf, "CallSubquery(correlated: ");
                for (ci = 0; ci < csq_p->import_count; ci++)
                {
                    if (ci > 0)
                        appendStringInfoString(buf, ", ");
                    appendStringInfoString(buf, csq_p->import_vars[ci]);
                }
                appendStringInfoString(buf, ")\n");
            }
            else
                appendStringInfoString(buf, "CallSubquery\n");
            break;
        }

        case CYP_PLAN_ANN_SEARCH:
        {
            CypherPlanAnnSearch *ann = (CypherPlanAnnSearch *) node;
            appendStringInfo(buf, "AnnSearch(%s",
                             ann->variable ? ann->variable : "_");
            if (ann->label)
                appendStringInfo(buf, ":%s", ann->label);
            appendStringInfo(buf, ", k=%d, %s)\n",
                             ann->k, ann->metric ? ann->metric : "cosine");
            break;
        }

        case CYP_PLAN_USE_GRAPH:
        {
            CypherPlanUseGraph *pug = (CypherPlanUseGraph *) node;
            appendStringInfo(buf, "UseGraph(%s%s)\n",
                             pug->graph_name,
                             pug->restore_after ? ", scoped" : "");
            break;
        }

        default:
            appendStringInfo(buf, "%s\n", cypher_plan_tag_name(node->tag));
            break;
    }

    /* Print children */
    if (node->child)
        plan_print_walk(node->child, buf, depth + 1, gen, labels);
    if (node->right_child)
        plan_print_walk(node->right_child, buf, depth + 1, gen, labels);

    /* Print inner plan for FOREACH */
    if (node->tag == CYP_PLAN_FOREACH)
    {
        CypherPlanForeach *pf = (CypherPlanForeach *) node;
        int fi;
        for (fi = 0; fi < pf->update_count; fi++)
        {
            if (pf->update_plans[fi])
            {
                int indent2;
                for (indent2 = 0; indent2 < (depth + 1) * 2; indent2++)
                    appendStringInfoChar(buf, ' ');
                appendStringInfoString(buf, "[body]\n");
                plan_print_walk(pf->update_plans[fi], buf, depth + 2, gen, labels);
            }
        }
    }

    /* Print inner plan for CALL {} subquery */
    if (node->tag == CYP_PLAN_CALL_SUBQUERY)
    {
        CypherPlanCallSubquery *csq = (CypherPlanCallSubquery *) node;
        if (csq->inner_plan)
        {
            int indent;
            for (indent = 0; indent < (depth + 1) * 2; indent++)
                appendStringInfoChar(buf, ' ');
            appendStringInfoString(buf, "[inner]\n");
            plan_print_walk(csq->inner_plan, buf, depth + 2, gen, labels);
        }
    }
}

void
cypher_plan_print(CypherPlanNode *node, StringInfo buf, int depth)
{
    PlanPrintLabels labels = {NULL, 0};

    plan_print_shared_walk(node, ++plan_walk_gen, &labels);
    plan_print_walk(node, buf, depth, ++plan_walk_gen, &labels);
    if (labels.map != NULL)
        hash_destroy(labels.map);
}

/* ============================================================================
 * SQL-Callable Function: pdb_cypher_explain
 * ============================================================================ */

PG_FUNCTION_INFO_V1(pdb_cypher_explain);

Datum
pdb_cypher_explain(PG_FUNCTION_ARGS)
{
    text           *query_text;
    char           *query;
    int             query_len;
    MemoryContext   plan_ctx;
    CypherAstNode  *ast;
    CypherPlanNode *plan;
    char           *error_msg;
    StringInfoData  buf;

    query_text = PG_GETARG_TEXT_PP(0);
    query = text_to_cstring(query_text);
    query_len = strlen(query);

    plan_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                     "CypherExplainContext",
                                     ALLOCSET_DEFAULT_SIZES);

    /* Parse */
    error_msg = NULL;
    ast = cypher_parse(query, query_len, plan_ctx, &error_msg);
    if (ast == NULL)
    {
        text *result = cstring_to_text(
            psprintf("Parse error: %s", error_msg ? error_msg : "unknown"));
        MemoryContextDelete(plan_ctx);
        pfree(query);
        PG_RETURN_TEXT_P(result);
    }

    /* Plan */
    error_msg = NULL;
    plan = cypher_plan_query(ast, plan_ctx, &error_msg);
    if (plan == NULL)
    {
        text *result = cstring_to_text(
            psprintf("Plan error: %s", error_msg ? error_msg : "unknown"));
        MemoryContextDelete(plan_ctx);
        pfree(query);
        PG_RETURN_TEXT_P(result);
    }

    /* Print plan tree */
    initStringInfo(&buf);
    cypher_plan_print(plan, &buf, 0);

    {
        text *result = cstring_to_text(buf.data);
        pfree(buf.data);
        MemoryContextDelete(plan_ctx);
        pfree(query);
        PG_RETURN_TEXT_P(result);
    }
}

/* ============================================================================
 * The operation each plan node needs (plexaridb.allowed_operations)
 *
 * Default-deny: every plan tag is classified below, and a tag that is not
 * answers CYP_PLAN_OP_UNCLASSIFIED, which only 'all' allows.  The walk
 * reaches every field that holds a plan, so a write inside a FOREACH, a
 * MERGE's ON CREATE / ON MATCH, a CALL subquery or either arm of WHEN/ELSE
 * is checked like a write at the top.
 * ============================================================================ */

/* The procedures exec_call answers itself from the catalog: they read.
 * Every other procedure is a user procedure or a SQL function, which may
 * write (apoc.create.*, apoc.periodic.*). */
static const char *const cypher_read_only_procedures[] = {
    "pdb_procedures", "dbms_procedures", "pdb_functions", "dbms_functions",
    "pdb_indexes", "db_indexes", "pdb_constraints", "db_constraints",
    "db_labels", "db_relationshiptypes", "db_propertykeys", "db_info",
    "db_ping", "dbms_components", "dbms_info", "db_cdc_current",
    "db_cdc_earliest", "db_schema_visualization",
    "pdb_show_indexes", "pdb_show_constraints", "pdb_show_procedures",
    "pdb_show_functions", "pdb_show_transactions", "pdb_show_settings",
    "pdb_show_databases", NULL
};

static bool
plan_call_reads_only(const CypherPlanCall *call)
{
    int         i;

    if (call->procedure_name == NULL)
        return false;
    for (i = 0; cypher_read_only_procedures[i] != NULL; i++)
        if (pg_strcasecmp(call->procedure_name, cypher_read_only_procedures[i]) == 0)
            return true;
    return false;
}

/*
 * The operations a plan node needs, as a mask: 0 to read; one of
 * CREATE, DELETE, MERGE, SET, REMOVE for a data write; every write
 * operation for a schema or catalog statement, an administrative one, or
 * a procedure not known to only read; CYP_PLAN_OP_UNCLASSIFIED for a tag
 * this switch does not name.
 */
uint32
cypher_plan_operation(const CypherPlanNode *node)
{
    switch (node->tag)
    {
        /* Reading, and the containers whose sub-plans the walk checks. */
        case CYP_PLAN_SCAN_NODES:
        case CYP_PLAN_SCAN_ALL_NODES:
        case CYP_PLAN_EXPAND:
        case CYP_PLAN_VAR_EXPAND:
        case CYP_PLAN_NODE_BY_ID:
        case CYP_PLAN_FILTER:
        case CYP_PLAN_PROJECT:
        case CYP_PLAN_AGGREGATE:
        case CYP_PLAN_SORT:
        case CYP_PLAN_SKIP:
        case CYP_PLAN_LIMIT:
        case CYP_PLAN_DISTINCT:
        case CYP_PLAN_OPTIONAL:
        case CYP_PLAN_UNION:
        case CYP_PLAN_CARTESIAN:
        case CYP_PLAN_UNWIND:
        case CYP_PLAN_PRODUCE_RESULTS:
        case CYP_PLAN_FOREACH:
        case CYP_PLAN_CALL_SUBQUERY:
        case CYP_PLAN_WHEN_ELSE:
        case CYP_PLAN_ANN_SEARCH:
        case CYP_PLAN_FOREACH_INPUT:
        case CYP_PLAN_EMPTY:
        case CYP_PLAN_USE_GRAPH:
        case CYP_PLAN_SHOW_CONSTRAINTS:
        case CYP_PLAN_SHOW_TRANSACTIONS:
        case CYP_PLAN_SHOW_INDEXES:
        case CYP_PLAN_SHOW_FUNCTIONS:
        case CYP_PLAN_SHOW_PROCEDURES:
        case CYP_PLAN_SHOW_SETTINGS:
        case CYP_PLAN_SHOW_DATABASES:
        /* LOAD CSV / JSONL read a file into rows; what the statement then
         * writes is classified by its own nodes. */
        case CYP_PLAN_LOAD_CSV:
        case CYP_PLAN_LOAD_JSONL:
        /* A path selector keeps some of the paths its child matched. */
        case CYP_PLAN_PATH_SELECT:
            return 0;

        case CYP_PLAN_CREATE_NODE:
        case CYP_PLAN_CREATE_EDGE:
            return CYP_PLAN_OP_CREATE;
        case CYP_PLAN_MERGE_NODE:
            return CYP_PLAN_OP_MERGE;
        case CYP_PLAN_DELETE_NODE:
        case CYP_PLAN_DETACH_DELETE:
            return CYP_PLAN_OP_DELETE;
        case CYP_PLAN_SET_PROPERTY:
        case CYP_PLAN_SET_LABELS:
            return CYP_PLAN_OP_SET;
        case CYP_PLAN_REMOVE_PROPERTY:
        case CYP_PLAN_REMOVE_LABELS:
            return CYP_PLAN_OP_REMOVE;

        /* Schema, catalog and administration: every write operation. */
        case CYP_PLAN_CREATE_CONSTRAINT:
        case CYP_PLAN_DROP_CONSTRAINT:
        case CYP_PLAN_CREATE_INDEX:
        case CYP_PLAN_DROP_INDEX:
        case CYP_PLAN_CREATE_DATABASE:
        case CYP_PLAN_DROP_DATABASE:
        case CYP_PLAN_CREATE_PROCEDURE:
        case CYP_PLAN_DROP_PROCEDURE:
        case CYP_PLAN_TERMINATE_TRANSACTIONS:
        case CYP_PLAN_ANALYZE_GRAPH:
            return CYP_PLAN_OP_EVERY_WRITE;

        case CYP_PLAN_CALL:
            return plan_call_reads_only((const CypherPlanCall *) node)
                ? 0 : CYP_PLAN_OP_EVERY_WRITE;
    }
    return CYP_PLAN_OP_UNCLASSIFIED;
}

/* A test a plan walk asks of each node (plan_first_where). */
typedef bool (*PlanNodeTest) (const CypherPlanNode *node, const void *arg);

static const CypherPlanNode *plan_first_where(const CypherPlanNode *node,
                                              PlanNodeTest test, const void *arg);

static const CypherPlanNode *
plan_first_where_array(CypherPlanNode *const *plans, int count,
                       PlanNodeTest test, const void *arg)
{
    int         i;

    for (i = 0; plans != NULL && i < count; i++)
    {
        const CypherPlanNode *found = plan_first_where(plans[i], test, arg);

        if (found != NULL)
            return found;
    }
    return NULL;
}

/*
 * The first node of the plan that `test` holds for, or NULL.  Every field
 * that holds a plan is walked: child (iteratively, so a long chain of
 * CREATE clauses does not recurse), right_child, a FOREACH's update plans,
 * a MERGE's ON CREATE and ON MATCH plans, an ANN search's scan, a CALL
 * subquery's inner plan and both arms of WHEN/ELSE.  The one walk the
 * allowed_operations check and the restricted session's check share.
 */
static const CypherPlanNode *
plan_first_where_walk(const CypherPlanNode *node, PlanNodeTest test,
                      const void *arg, uint64 gen)
{
    const CypherPlanNode *walk;
    const CypherPlanNode *found;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    for (walk = node; walk != NULL; walk = walk->child)
    {
        if (!plan_walk_first(walk, gen))
            return NULL;
        if (test(walk, arg))
            return walk;

        found = plan_first_where_walk(walk->right_child, test, arg, gen);
        if (found != NULL)
            return found;

        switch (walk->tag)
        {
            case CYP_PLAN_FOREACH:
            {
                const CypherPlanForeach *pf = (const CypherPlanForeach *) walk;

                found = plan_first_where_array(pf->update_plans,
                                               pf->update_count, test, arg);
                break;
            }
            case CYP_PLAN_MERGE_NODE:
            {
                const CypherPlanMergeNode *mg = (const CypherPlanMergeNode *) walk;

                found = plan_first_where_array(mg->on_create_plans,
                                               mg->on_create_count, test, arg);
                if (found == NULL)
                    found = plan_first_where_array(mg->on_match_plans,
                                                   mg->on_match_count, test, arg);
                if (found == NULL && mg->path_match != NULL)
                    found = plan_first_where_walk(mg->path_match, test, arg, gen);
                if (found == NULL && mg->path_create != NULL)
                    found = plan_first_where_walk(mg->path_create, test, arg, gen);
                break;
            }
            case CYP_PLAN_ANN_SEARCH:
                /* The search runs the scan it replaced over its candidates. */
                found = plan_first_where(
                    (const CypherPlanNode *) ((const CypherPlanAnnSearch *) walk)->scan,
                    test, arg);
                break;
            case CYP_PLAN_CALL_SUBQUERY:
                found = plan_first_where_walk(
                    ((const CypherPlanCallSubquery *) walk)->inner_plan, test, arg, gen);
                break;
            case CYP_PLAN_WHEN_ELSE:
            {
                const CypherPlanWhenElse *we = (const CypherPlanWhenElse *) walk;

                found = plan_first_where_walk(we->then_plan, test, arg, gen);
                if (found == NULL)
                    found = plan_first_where_walk(we->else_plan, test, arg, gen);
                break;
            }
            default:
                found = NULL;
                break;
        }
        if (found != NULL)
            return found;
    }
    return NULL;
}
static const CypherPlanNode *
plan_first_where(const CypherPlanNode *node, PlanNodeTest test, const void *arg)
{
    return plan_first_where_walk(node, test, arg, ++plan_walk_gen);
}


/* A node whose operations the mask `arg` points to does not cover. */
static bool
plan_node_denied(const CypherPlanNode *node, const void *arg)
{
    return (cypher_plan_operation(node) & ~*(const uint32 *) arg) != 0;
}

/*
 * The first node of the plan whose operations `allowed` (a mask of
 * CYP_PLAN_OP_*) does not cover, or NULL, every sub-plan walked
 * (plan_first_where).
 */
const CypherPlanNode *
cypher_plan_first_denied(const CypherPlanNode *node, uint32 allowed)
{
    return plan_first_where(node, plan_node_denied, &allowed);
}

/*
 * What a restricted session (pdb_session_restricted) does with each kind
 * of node.  Refused: a command that writes a catalog every tenant shares
 * (graphs, procedures, declared constraints, indexes, statistics) or
 * reaches another session (TERMINATE).  Confined to the session: SHOW
 * TRANSACTIONS (its own backend) and SHOW DATABASES (the default graph and
 * the named graphs holding a node the session sees).  Every other node runs
 * as in any session: the reads, the writes to the graph (which the scope
 * and row security govern), a USE, the SHOWs of the shared schema.  Every
 * CypherPlanTag is named, and nothing defaults
 * (scripts/check-restricted-session.sh).
 */
CypherRestrictedUse
cypher_plan_restricted_use(CypherPlanTag tag)
{
    switch (tag)
    {
        case CYP_PLAN_CREATE_DATABASE:
        case CYP_PLAN_DROP_DATABASE:
        case CYP_PLAN_CREATE_PROCEDURE:
        case CYP_PLAN_DROP_PROCEDURE:
        case CYP_PLAN_CREATE_CONSTRAINT:
        case CYP_PLAN_DROP_CONSTRAINT:
        case CYP_PLAN_CREATE_INDEX:
        case CYP_PLAN_DROP_INDEX:
        case CYP_PLAN_TERMINATE_TRANSACTIONS:
        case CYP_PLAN_ANALYZE_GRAPH:
            return CYP_RESTRICTED_REFUSE;
        case CYP_PLAN_SHOW_TRANSACTIONS:
        case CYP_PLAN_SHOW_DATABASES:
            return CYP_RESTRICTED_CONFINE;
        case CYP_PLAN_SCAN_NODES:
        case CYP_PLAN_SCAN_ALL_NODES:
        case CYP_PLAN_EXPAND:
        case CYP_PLAN_VAR_EXPAND:
        case CYP_PLAN_NODE_BY_ID:
        case CYP_PLAN_FILTER:
        case CYP_PLAN_PROJECT:
        case CYP_PLAN_AGGREGATE:
        case CYP_PLAN_SORT:
        case CYP_PLAN_SKIP:
        case CYP_PLAN_LIMIT:
        case CYP_PLAN_DISTINCT:
        case CYP_PLAN_OPTIONAL:
        case CYP_PLAN_UNION:
        case CYP_PLAN_CARTESIAN:
        case CYP_PLAN_CREATE_NODE:
        case CYP_PLAN_CREATE_EDGE:
        case CYP_PLAN_MERGE_NODE:
        case CYP_PLAN_DELETE_NODE:
        case CYP_PLAN_DETACH_DELETE:
        case CYP_PLAN_SET_PROPERTY:
        case CYP_PLAN_SET_LABELS:
        case CYP_PLAN_REMOVE_PROPERTY:
        case CYP_PLAN_REMOVE_LABELS:
        case CYP_PLAN_UNWIND:
        case CYP_PLAN_LOAD_CSV:
        case CYP_PLAN_LOAD_JSONL:
        case CYP_PLAN_PRODUCE_RESULTS:
        case CYP_PLAN_CALL:
        case CYP_PLAN_FOREACH:
        case CYP_PLAN_CALL_SUBQUERY:
        case CYP_PLAN_WHEN_ELSE:
        case CYP_PLAN_ANN_SEARCH:
        case CYP_PLAN_FOREACH_INPUT:
        case CYP_PLAN_EMPTY:
        case CYP_PLAN_SHOW_CONSTRAINTS:
        case CYP_PLAN_SHOW_INDEXES:
        case CYP_PLAN_SHOW_FUNCTIONS:
        case CYP_PLAN_SHOW_PROCEDURES:
        case CYP_PLAN_SHOW_SETTINGS:
        case CYP_PLAN_USE_GRAPH:
        case CYP_PLAN_PATH_SELECT:
            return CYP_RESTRICTED_ALLOW;
    }
    /* A value outside the enum. */
    return CYP_RESTRICTED_REFUSE;
}

/* A node a restricted session refuses. */
static bool
plan_node_restricted(const CypherPlanNode *node, const void *arg)
{
    (void) arg;
    return cypher_plan_restricted_use(node->tag) == CYP_RESTRICTED_REFUSE;
}

/* The first node of the plan a restricted session refuses, or NULL, every
 * sub-plan walked (plan_first_where). */
const CypherPlanNode *
cypher_plan_first_restricted(const CypherPlanNode *node)
{
    return plan_first_where(node, plan_node_restricted, NULL);
}

/* The plan reads only: nothing beyond reading, every sub-plan included, as
 * plexaridb.allowed_operations = 'read' would admit it. */
bool
cypher_plan_reads_only(const CypherPlanNode *node)
{
    return cypher_plan_first_denied(node, 0) == NULL;
}

/* A node that is one data write: a single operation of the write mask,
 * not the whole mask a schema command or procedure call carries. */
static bool
plan_node_writes_data(const CypherPlanNode *node, const void *arg)
{
    uint32      op = cypher_plan_operation(node);

    (void) arg;
    return (op & CYP_PLAN_OP_EVERY_WRITE) != 0 &&
        op != CYP_PLAN_OP_EVERY_WRITE;
}

/* The plan holds a data write, every sub-plan walked (plan_first_where). */
bool
cypher_plan_writes_data(const CypherPlanNode *node)
{
    return plan_first_where(node, plan_node_writes_data, NULL) != NULL;
}
