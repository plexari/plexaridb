/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_analyze.c - Semantic analysis for openCypher queries
 *
 * Walks the AST after parsing to:
 *   1. Build variable scopes (which vars are bound where)
 *   2. Detect undefined variable references
 *   3. Classify expressions as aggregate vs non-aggregate
 *   4. Validate clause ordering and semantics
 *   5. Handle WITH scope boundaries
 *
 * A bracketed reference such as Match1 [11] names a scenario of the
 * openCypher TCK (Technology Compatibility Kit) that the check follows.
 */

#include "postgres.h"
#include "miscadmin.h"            /* check_stack_depth, CHECK_FOR_INTERRUPTS */
#include "utils/memutils.h"

#include "cypher_ast.h"
#include "cypher_plan.h"
#include "cypher_exec_helpers.h"   /* exec_is_agg_func_name */

extern bool cypher_func_is_known(const char *name);

#include <string.h>

/* ============================================================================
 * Analyzer State
 * ============================================================================ */

/* A growable list of variable names. */
typedef struct NameList
{
    char      **names;
    int         count;
    int         cap;
} NameList;

typedef struct CypherAnalyzer
{
    CypherVarTable  vars;       /* current variable scope */
    MemoryContext    ctx;
    char           *error_msg;
    bool            had_error;
    bool            in_aggregate;
    int             aggregate_depth;
    bool            allow_scalar_graph_rebind; /* OPTIONAL MATCH / pattern comp:
                                                 SCALAR↔NODE/EDGE/PATH ok */
    bool            in_create_pattern; /* true while analyzing CREATE pattern;
                                        node patterns must not re-bind */
    bool            in_merge_pattern;  /* true while analyzing MERGE pattern;
                                        rel-direction check is relaxed */
    bool            create_path_has_rel; /* current path has at least one rel */
    bool            scope_narrowed_by_with; /* true if the previous clause
                                              was a WITH (which narrows
                                              scope).  Used by the next
                                              WITH's ORDER BY scope check
                                              to know whether pre-WITH
                                              variables are valid. */
    /* Names projected by the immediately previous WITH (NULL-terminated
     * list of pstrdup'd strings).  ORDER BY of the *next* WITH may
     * reference these even when scope is narrowed (WithOrderBy4 [8]). */
    char          **prev_with_aliases;
    int             prev_with_alias_count;

    /* Nesting depth inside an expression.  A name bound at depth 0 is
     * bound by a clause; one first bound deeper is local to a
     * comprehension, a pattern expression or a subquery. */
    int             expr_depth;

    /* Names RETURN * leaves out: those a WITH did not project and no
     * later clause re-bound, and the locals of expressions. */
    NameList        scope_hidden;

    /* While the WHERE of a WITH with DISTINCT or an aggregate is
     * analyzed: the names declared before the WITH that it does not
     * project (the WHERE may not read them), and the names bound
     * locally inside the WHERE so far (which shadow them). */
    NameList        where_hidden;
    NameList        where_locals;

    /* Names first bound inside an expression (a comprehension's
     * variable, a pattern expression's own names) and not bound by a
     * clause since.  They sit in scope_hidden from the moment they are
     * bound; a subquery expression inside the expression that binds one
     * still sees it. */
    NameList        expr_locals;

    /* A subquery expression's body: the outer names it imports, a fixed
     * base layer that no WITH of the body hides. */
    NameList        base_layer;

    /* A subquery body checked where it stands (check_body_imports): the
     * names the enclosing aggregating or DISTINCT projection hides.  The
     * body may not name one it has not bound itself, as a body written
     * without clauses may not. */
    NameList        outer_hidden;
} CypherAnalyzer;

static void sort_key_scope_end(CypherAnalyzer *a, CypherAstNode *key,
                               int saved_count);
static void analyze_sort_key(CypherAnalyzer *a, CypherAstReturn *r,
                             CypherAstNode *key);
static bool with_has_aggregate(CypherAstReturn *w);
static bool with_projects_name(CypherAstReturn *w, const char *name);
static bool check_implicit_grouping(CypherAnalyzer *a, CypherAstList *items);

/* One-shot: the number of pre-seeded names the next cypher_analyze()
 * holds as a base layer (cypher_analyze_set_base_layer). */
static int g_analyze_base_layer = 0;

/* One-shot: the names the next cypher_analyze() holds as outer_hidden
 * (check_body_imports). */
static NameList *g_analyze_outer_hidden = NULL;

bool cypher_analyze(CypherAstNode *ast, CypherVarTable *out_vars,
                    MemoryContext ctx, char **error_msg);

void
cypher_analyze_set_base_layer(int count)
{
    g_analyze_base_layer = count;
}

/* ============================================================================
 * Forward Declarations
 * ============================================================================ */

static void analyze_single_query(CypherAnalyzer *a, CypherAstSingleQuery *sq);
static void analyze_clause(CypherAnalyzer *a, CypherAstNode *clause);
static void analyze_match(CypherAnalyzer *a, CypherAstMatch *m);
static void analyze_return(CypherAnalyzer *a, CypherAstReturn *r);
static void analyze_with(CypherAnalyzer *a, CypherAstReturn *w);
static void analyze_create(CypherAnalyzer *a, CypherAstCreate *c);
static void analyze_merge(CypherAnalyzer *a, CypherAstMerge *m);
static void analyze_delete(CypherAnalyzer *a, CypherAstDelete *d);
static void analyze_set(CypherAnalyzer *a, CypherAstSet *s);
static void analyze_remove(CypherAnalyzer *a, CypherAstRemove *r);
static void analyze_unwind(CypherAnalyzer *a, CypherAstUnwind *u);
static void analyze_call(CypherAnalyzer *a, CypherAstCall *c);
static void analyze_pattern(CypherAnalyzer *a, CypherAstNode *pat);
static void analyze_expr(CypherAnalyzer *a, CypherAstNode *expr);
static CypherExprType infer_func_return_type(const char *name);
static CypherExprType infer_binary_op_type(CypherBinOp op, CypherExprType left,
                                            CypherExprType right);
static const char *cypher_type_name(CypherExprType t);
static bool is_agg_func_name(const char *name);
bool expr_is_aggregate(CypherAstNode *expr);

/* True when the expression is a recursively pure literal — no
 * variable references, no function calls, no subscripts.  Lists
 * and maps qualify only if every element / value is itself a pure
 * literal.  Used by analyze_with to decide whether a WITH alias
 * should inherit "scalar_is_literal" so MATCH (alias) can be
 * rejected as VariableTypeConflict (Match1 [11], Match2 [13],
 * Match6 [25]) without rejecting WITH coalesce(...) AS x or
 * WITH [r1, r2] AS rs (Match4 [8]). */
static bool
expr_is_pure_literal(CypherAstNode *expr)
{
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
            return true;
        case CYP_AST_LITERAL_LIST:
        {
            CypherAstLiteralList *ll = (CypherAstLiteralList *) expr;
            int i;
            for (i = 0; i < ll->elements.count; i++)
            {
                if (!expr_is_pure_literal(ll->elements.items[i]))
                    return false;
            }
            return true;
        }
        case CYP_AST_LITERAL_MAP:
        {
            CypherAstLiteralMap *lm = (CypherAstLiteralMap *) expr;
            int i;
            for (i = 0; i < lm->entries.count; i++)
            {
                CypherAstMapEntry *me =
                    (CypherAstMapEntry *) lm->entries.items[i];
                if (me->value == NULL ||
                    !expr_is_pure_literal(me->value))
                    return false;
            }
            return true;
        }
        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *uo = (CypherAstUnaryOp *) expr;
            return uo->operand != NULL &&
                   expr_is_pure_literal(uo->operand);
        }
        default:
            return false;
    }
}

/* ============================================================================
 * Error Reporting
 * ============================================================================ */

static void
analyzer_error(CypherAnalyzer *a, const char *msg, int line, int col)
{
    if (a->had_error)
        return;

    a->had_error = true;
    a->error_msg = psprintf("%s at line %d, column %d", msg, line, col);
}

static void
analyzer_errorf(CypherAnalyzer *a, int line, int col, const char *fmt, ...)
{
    va_list args;
    char buf[512];

    if (a->had_error)
        return;

    va_start(args, fmt);
    vsnprintf(buf, sizeof(buf), fmt, args);
    va_end(args);

    a->had_error = true;
    a->error_msg = psprintf("%s at line %d, column %d", buf, line, col);
}

/* ============================================================================
 * Duplicate Alias Detection
 * ============================================================================ */

/*
 * check_duplicate_aliases - reject explicit duplicate aliases in RETURN/WITH
 *
 * Only checks items with explicit AS aliases — implicit aliases from property
 * access (e.g., RETURN a.name, b.name both infer "name") are handled separately
 * by the JSON output layer which uses the full expression text as the key.
 */
static void
check_duplicate_aliases(CypherAnalyzer *a, CypherAstReturn *r)
{
    int i, j;

    if (a->had_error || r->return_star)
        return;

    for (i = 0; i < r->items.count; i++)
    {
        CypherAstReturnItem *ri = (CypherAstReturnItem *) r->items.items[i];

        if (ri->alias == NULL)
            continue;

        for (j = i + 1; j < r->items.count; j++)
        {
            CypherAstReturnItem *rj = (CypherAstReturnItem *) r->items.items[j];

            if (rj->alias && strcmp(ri->alias, rj->alias) == 0)
            {
                CypherAstNode *node = r->items.items[j];
                analyzer_errorf(a, node->line, node->column,
                                "Duplicate column alias '%s' in %s clause",
                                ri->alias,
                                r->base.tag == CYP_AST_RETURN ? "RETURN" : "WITH");
                return;
            }
        }
    }
}

/* ============================================================================
 * Variable Binding
 * ============================================================================ */

static bool
name_list_has(const NameList *l, const char *name)
{
    int i;

    for (i = 0; i < l->count; i++)
        if (strcmp(l->names[i], name) == 0)
            return true;
    return false;
}

static void
name_list_add(NameList *l, const char *name)
{
    if (name == NULL || name_list_has(l, name))
        return;
    if (l->count >= l->cap)
    {
        l->cap = l->cap ? l->cap * 2 : 8;
        l->names = l->names
            ? repalloc(l->names, l->cap * sizeof(char *))
            : palloc(l->cap * sizeof(char *));
    }
    l->names[l->count++] = pstrdup(name);
}

static void
name_list_remove(NameList *l, const char *name)
{
    int i;

    for (i = 0; i < l->count; i++)
    {
        if (strcmp(l->names[i], name) == 0)
        {
            l->names[i] = l->names[--l->count];
            return;
        }
    }
}

/* A clause that binds a name brings it into scope; a name bound inside
 * an expression is local to that expression: readable while the
 * expression is analyzed (expr_locals), out of scope after it.  That
 * holds for a name out of scope before the expression too (one a WITH
 * did not project), which the expression binds afresh. */
static void
scope_note_bind(CypherAnalyzer *a, const char *name, bool existed)
{
    if (a->expr_depth == 0)
    {
        name_list_remove(&a->scope_hidden, name);
        name_list_remove(&a->expr_locals, name);
    }
    else if (!existed || name_list_has(&a->scope_hidden, name))
    {
        name_list_add(&a->scope_hidden, name);
        name_list_add(&a->expr_locals, name);
    }
}

/* Whether `e` reads the name `name` and nothing else, as `WITH x` or
 * `RETURN x AS x` hands a name on unchanged. */
static bool
expr_is_ident_named(CypherAstNode *e, const char *name)
{
    return e != NULL && e->tag == CYP_AST_IDENT &&
        ((CypherAstIdent *) e)->name != NULL &&
        strcmp(((CypherAstIdent *) e)->name, name) == 0;
}

/* A subquery expression's body sees the names in scope where the
 * expression stands, and may not bind one of them again: a WITH or
 * RETURN alias or an UNWIND variable that names one is an error, as in
 * Neo4j, unless the item hands the name on unchanged.  Checked over the
 * clauses of each part of the body. */
static void
check_body_shadowing(CypherAnalyzer *a, CypherAstNode *inner,
                     const NameList *outer)
{
    CypherAstQuery *q;
    int         pi;

    if (inner == NULL || inner->tag != CYP_AST_QUERY || outer->count == 0)
        return;
    q = (CypherAstQuery *) inner;
    for (pi = 0; pi < q->parts.count && !a->had_error; pi++)
    {
        CypherAstSingleQuery *sq;
        int         ci;

        if (q->parts.items[pi]->tag != CYP_AST_SINGLE_QUERY)
            continue;
        sq = (CypherAstSingleQuery *) q->parts.items[pi];
        for (ci = 0; ci < sq->clauses.count && !a->had_error; ci++)
        {
            CypherAstNode *c = sq->clauses.items[ci];
            const char *bound = NULL;
            CypherAstNode *at = c;

            if (c->tag == CYP_AST_UNWIND)
            {
                bound = ((CypherAstUnwind *) c)->alias;
                if (bound != NULL && !name_list_has(outer, bound))
                    bound = NULL;
            }
            else if (c->tag == CYP_AST_WITH || c->tag == CYP_AST_RETURN)
            {
                CypherAstReturn *w = (CypherAstReturn *) c;
                int         ii;

                for (ii = 0; ii < w->items.count && bound == NULL; ii++)
                {
                    CypherAstReturnItem *ri =
                        (CypherAstReturnItem *) w->items.items[ii];

                    if (ri->alias != NULL && name_list_has(outer, ri->alias) &&
                        !expr_is_ident_named(ri->expr, ri->alias))
                    {
                        bound = ri->alias;
                        at = (CypherAstNode *) ri;
                    }
                }
            }
            if (bound != NULL)
                analyzer_errorf(a, at->line, at->column,
                    "SyntaxError: The variable `%s` is shadowing a "
                    "variable with the same name from the outer scope "
                    "and needs to be renamed", bound);
        }
    }
}

/*
 * A full subquery body is analyzed when it is planned, at evaluation,
 * importing the names record_subquery_scope records.  It is analyzed here
 * too, once, with those imports, so a body reading a name it does not
 * import (one a WITH dropped, or one an aggregating projection hides) is
 * refused when the statement is planned, not only when the body runs:
 * a body that never runs (no input row, an ORDER BY over one row) would
 * otherwise pass.  The names an aggregating or DISTINCT projection hides
 * where the body stands go with it (outer_hidden): the body may not bind
 * one afresh, as a body without clauses may not.  The imports carry their kinds, as the planner's do.
 * The analysis runs in the body's own memory, since analysis may write
 * into the tree.  A name the planner generated is not imported under its
 * own name at evaluation, and is not here.
 */
static void
check_body_imports(CypherAnalyzer *a, CypherAstNode *expr, CypherAstNode *inner,
                   char **imports, int n)
{
    MemoryContext mc = GetMemoryChunkContext(inner);
    MemoryContext old = MemoryContextSwitchTo(mc);
    CypherVarTable vt;
    NameList    hidden;
    char       *msg = NULL;
    int         added = 0;
    int         i;

    cypher_var_table_init(&vt);
    for (i = 0; i < n; i++)
    {
        int         from = cypher_var_table_lookup(&a->vars, imports[i]);

        if (from < 0 || cypher_planner_name_is_generated(imports[i]))
            continue;
        cypher_var_table_add(&vt, imports[i], a->vars.entries[from].kind);
        added++;
    }
    MemoryContextSwitchTo(old);
    memset(&hidden, 0, sizeof(hidden));
    for (i = 0; i < a->outer_hidden.count; i++)
        if (cypher_var_table_lookup(&a->vars, a->outer_hidden.names[i]) < 0)
            name_list_add(&hidden, a->outer_hidden.names[i]);
    for (i = 0; i < a->where_hidden.count; i++)
        if (!name_list_has(&a->where_locals, a->where_hidden.names[i]))
            name_list_add(&hidden, a->where_hidden.names[i]);
    cypher_analyze_set_base_layer(added);
    g_analyze_outer_hidden = hidden.count > 0 ? &hidden : NULL;
    /* The body's message names its own position in the statement. */
    if (!cypher_analyze(inner, &vt, mc, &msg) && !a->had_error)
    {
        if (msg == NULL)
            analyzer_error(a, "subquery body refused", expr->line, expr->column);
        else
        {
            a->had_error = true;
            a->error_msg = pstrdup(msg);
        }
    }
}

/* A subquery expression (EXISTS, COUNT or COLLECT with a full body)
 * imports the outer names in scope where it stands, and no others: not
 * a name a WITH dropped or a FOREACH kept to itself, nor one a WITH with
 * DISTINCT or an aggregate hides from its WHERE.  A name local to an
 * enclosing expression is imported too.  Recorded once on the node, in
 * the node's own memory: a subquery inside a body is analyzed again
 * each time the body is planned, in a context that does not outlive the
 * evaluation.  The body's clauses may not bind an imported name again
 * (check_body_shadowing; a name local to an expression is not held to
 * that). */
static void
record_subquery_scope(CypherAnalyzer *a, CypherAstNode *expr,
                      CypherAstNode *inner, char ***names, int *count,
                      bool *recorded)
{
    NameList    clause_scope;
    char      **imports;
    int         n = 0;
    int         i;

    memset(&clause_scope, 0, sizeof(clause_scope));
    imports = palloc(Max(a->vars.count, 1) * sizeof(char *));
    for (i = 0; i < a->vars.count; i++)
    {
        const char *nm = a->vars.entries[i].name;
        bool        hidden;

        if (nm == NULL)
            continue;
        if (a->where_hidden.count > 0 &&
            name_list_has(&a->where_hidden, nm) &&
            !name_list_has(&a->where_locals, nm))
            continue;
        hidden = name_list_has(&a->scope_hidden, nm);
        if (hidden && !name_list_has(&a->expr_locals, nm))
            continue;
        imports[n++] = (char *) nm;
        if (!hidden)
            name_list_add(&clause_scope, nm);
    }

    if (!*recorded && inner != NULL && inner->tag == CYP_AST_QUERY)
        check_body_imports(a, expr, inner, imports, n);
    if (!*recorded && !a->had_error)
    {
        MemoryContext mc = GetMemoryChunkContext(expr);
        char      **kept = MemoryContextAlloc(mc, Max(n, 1) * sizeof(char *));

        for (i = 0; i < n; i++)
            kept[i] = MemoryContextStrdup(mc, imports[i]);
        *names = kept;
        *count = n;
        *recorded = true;
    }
    pfree(imports);

    check_body_shadowing(a, inner, &clause_scope);
}

/* A comprehension's own variable shadows a name the WHERE of a
 * DISTINCT or aggregating WITH may not read, for the comprehension's
 * body.  Returns the mark to restore when the body is done. */
static int
where_local_push(CypherAnalyzer *a, const char *name)
{
    int mark = a->where_locals.count;

    if (a->where_hidden.count > 0)
        name_list_add(&a->where_locals, name);
    return mark;
}

/* Reading a name declared before a WITH or RETURN with DISTINCT or an
 * aggregate, from that WITH's WHERE or the ORDER BY of either, is an
 * error: both run over the projected rows, which no longer carry it. */
static bool
where_reads_hidden(CypherAnalyzer *a, const char *name, int line, int col)
{
    bool        outer = name != NULL && a->outer_hidden.count > 0 &&
        name_list_has(&a->outer_hidden, name) &&
        cypher_var_table_lookup(&a->vars, name) < 0;

    if (!outer &&
        (name == NULL || a->where_hidden.count == 0 ||
         !name_list_has(&a->where_hidden, name) ||
         name_list_has(&a->where_locals, name)))
        return false;

    analyzer_errorf(a, line, col,
        "SyntaxError: UndefinedVariable — In a WITH/RETURN with "
        "DISTINCT or an aggregation, it is not possible to access "
        "variables declared before the WITH/RETURN: %s", name);
    return true;
}

static int
bind_variable(CypherAnalyzer *a, const char *name, CypherVarKind kind,
              int line, int col)
{
    int existing;

    if (name == NULL)
        return -1;

    /* A pattern in the WHERE of a DISTINCT or aggregating WITH that
     * names a variable declared before the WITH reads it. */
    if (where_reads_hidden(a, name, line, col))
        return -1;

    existing = cypher_var_table_lookup(&a->vars, name);

    /* A name out of scope (a WITH dropped it, or an expression bound it
     * and is done) is bound afresh, of whatever kind: its old entry is
     * reused with the new kind. */
    if (existing >= 0 && name_list_has(&a->scope_hidden, name) &&
        !name_list_has(&a->expr_locals, name))
    {
        CypherVarEntry *e = &a->vars.entries[existing];

        e->kind = kind;
        e->edge_is_list = false;
        e->scalar_is_list_or_map = false;
        e->scalar_is_literal = false;
        scope_note_bind(a, name, true);
        return existing;
    }
    if (existing >= 0)
    {
        /* VariableTypeConflict (Cypher SyntaxError): a variable already
         * bound as one kind cannot be re-bound or used as a different
         * kind.  Every cross-kind pair is rejected — node↔edge↔path↔
         * scalar.  Same-kind rebinding is allowed (it just refers to
         * the existing slot).
         *
         * Per spec, this is a compile-time SyntaxError; it is raised as
         * an analyzer error, which the runner classifies as a
         * "syntaxerror"-class diagnostic. */
        CypherVarKind existing_kind = a->vars.entries[existing].kind;
        if (existing_kind != kind)
        {
            const char *kind_names[] = {
                [CYP_VAR_NODE]   = "node",
                [CYP_VAR_EDGE]   = "relationship",
                [CYP_VAR_PATH]   = "path",
                [CYP_VAR_SCALAR] = "value",
            };

            /* Conflict-classification rejects:
             *   NODE  vs EDGE / PATH (and reverse)
             *   EDGE  vs PATH (and reverse)
             *   SCALAR vs NODE / EDGE / PATH — a value cannot become
             *     a node/relationship/path binder.  Per Cypher spec
             *     `WITH 1 AS n MATCH (n)` is VariableTypeConflict.
             *
             * Comprehension internals use bind_variable_shadowing,
             * so reusing an outer node alias inside a list / quantified
             * predicate body still works. */
            /* SCALAR↔NODE/EDGE/PATH conflict applies only when the
             * SCALAR's value is known to be a literal (e.g.
             *   WITH 1 AS n  MATCH (n)  -- VariableTypeConflict).
             * SCALARs derived from non-literal expressions —
             * coalesce(b, c), [r1,r2], head(...) — may flow into a
             * graph pattern without conflict (Match4 [8], Match7
             * [22], Match9 [6][7], Unwind1 [12]). */
            bool scalar_is_literal =
                a->vars.entries[existing].scalar_is_literal;
            bool scalar_is_list_or_map =
                a->vars.entries[existing].scalar_is_list_or_map;
            bool scalar_to_graph =
                (existing_kind == CYP_VAR_SCALAR &&
                 (kind == CYP_VAR_NODE || kind == CYP_VAR_EDGE ||
                  kind == CYP_VAR_PATH));
            /* List/map → NODE (or PATH) is conflict.  List/map → EDGE
             * is allowed: rs in WITH [r1,r2] AS rs MATCH ()-[rs*]->()
             * is a valid var-length pattern with bound rel list
             * (Match9 [6]/[7]). */
            bool scalar_list_to_node_or_path =
                (scalar_is_list_or_map &&
                 (kind == CYP_VAR_NODE || kind == CYP_VAR_PATH));
            bool is_graph_conflict =
                ((existing_kind == CYP_VAR_NODE && kind == CYP_VAR_EDGE) ||
                 (existing_kind == CYP_VAR_EDGE && kind == CYP_VAR_NODE) ||
                 (existing_kind == CYP_VAR_NODE && kind == CYP_VAR_PATH) ||
                 (existing_kind == CYP_VAR_PATH && kind == CYP_VAR_NODE) ||
                 (existing_kind == CYP_VAR_EDGE && kind == CYP_VAR_PATH) ||
                 (existing_kind == CYP_VAR_PATH && kind == CYP_VAR_EDGE) ||
                 (scalar_to_graph && scalar_is_literal &&
                  !a->allow_scalar_graph_rebind) ||
                 (scalar_list_to_node_or_path &&
                  !a->allow_scalar_graph_rebind));

            if (is_graph_conflict)
            {
                analyzer_errorf(a, line, col,
                                "SyntaxError: VariableTypeConflict — "
                                "variable '%s' already defined as %s, "
                                "cannot reuse as %s",
                                name,
                                kind_names[existing_kind],
                                kind_names[kind]);
                return -1;
            }
            /* SCALAR↔NODE, SCALAR↔EDGE, SCALAR↔PATH: silently allow
             * (existing entry retained, caller's slot stays consistent). */
        }
        scope_note_bind(a, name, true);
        return existing;
    }

    scope_note_bind(a, name, false);
    return cypher_var_table_add(&a->vars, name, kind);
}

/* Like bind_variable but tolerates kind conflicts — used by
 * comprehension-internal binders (list comprehension variable, reduce
 * accumulator, predicate iteration variable, pattern comprehension
 * inner pattern).  Cypher comprehensions introduce a fresh local scope
 * that *shadows* the outer name; this is not a VariableTypeConflict.
 *
 * The variable table is flat and cannot model nested scopes, so the
 * rebind is allowed: lookup finds the inner binding, and the caller
 * preserves the outer one (the planner gives comprehension variables
 * slots of their own). */
static int
bind_variable_shadowing(CypherAnalyzer *a, const char *name,
                        CypherVarKind kind, int line, int col)
{
    int existing;

    if (name == NULL)
        return -1;

    existing = cypher_var_table_lookup(&a->vars, name);
    scope_note_bind(a, name, existing >= 0);
    if (existing >= 0)
        return existing;

    return cypher_var_table_add(&a->vars, name, kind);
}

static void
check_variable_ref(CypherAnalyzer *a, const char *name, int line, int col)
{
    if (name == NULL)
        return;

    if (where_reads_hidden(a, name, line, col))
        return;

    /* The variable table is flat: a name a WITH did not project, and a
     * name an expression bound once that expression is done, keep their
     * entries (the planner finds slots by name) and are out of scope
     * through scope_hidden, unless an expression being analyzed bound
     * them. */
    if (cypher_var_table_lookup(&a->vars, name) < 0 ||
        (name_list_has(&a->scope_hidden, name) &&
         !name_list_has(&a->expr_locals, name)))
    {
        analyzer_errorf(a, line, col, "Variable '%s' not defined", name);
    }
}

/* ============================================================================
 * Pattern Analysis
 * ============================================================================ */

/*
 * An inline WHERE the parse did not move into a WHERE (hoist_pattern_wheres
 * takes every one a MATCH, subquery or comprehension owns): the pattern
 * is one with no WHERE to take it -- CREATE, MERGE, or a pattern in an
 * expression.  Neo4j refuses each by name; nothing may drop it.  `what`
 * is "Node" or "Relationship".
 */
static void
refuse_pattern_predicate(CypherAnalyzer *a, CypherAstNode *pred,
                         const char *what)
{
    analyzer_errorf(a, pred->line, pred->column,
        "%s pattern predicates are not allowed in %s, but only in a MATCH "
        "clause or inside a pattern comprehension", what,
        a->in_merge_pattern ? "a MERGE clause" :
        a->in_create_pattern ? "a CREATE clause" : "an expression");
}

static void
analyze_node_pattern(CypherAnalyzer *a, CypherAstNodePattern *np)
{
    if (np->inline_where != NULL)
    {
        refuse_pattern_predicate(a, np->inline_where, "Node");
        return;
    }

    /* CREATE and MERGE: a node variable in scope may only appear as a
     * constraint-free reference inside a path that creates or merges a
     * relationship.  Anything else is VariableAlreadyBound, as Neo4j
     * answers (Merge1 [15]) -- after a WITH that projects the variable
     * too.  A name a WITH did not project is out of scope (scope_hidden):
     * the pattern binds it afresh (Merge5 [18]). */
    np->bound_before = (a->in_create_pattern && np->variable != NULL &&
                        cypher_var_table_lookup(&a->vars, np->variable) >= 0 &&
                        !name_list_has(&a->scope_hidden, np->variable));
    if (np->bound_before)
    {
        bool has_constraints =
            (np->labels.count > 0 ||
             np->label_or_groups.count > 0 ||
             np->properties != NULL);
        if (has_constraints || !a->create_path_has_rel)
        {
            analyzer_errorf(a, np->base.line, np->base.column,
                "SyntaxError: VariableAlreadyBound — node variable "
                "'%s' is already bound; cannot %s",
                np->variable,
                has_constraints
                    ? "re-bind with new labels or properties"
                    : "re-create");
            return;
        }
    }

    if (np->variable)
        bind_variable(a, np->variable, CYP_VAR_NODE,
                      np->base.line, np->base.column);

    if (np->properties)
        analyze_expr(a, np->properties);
}

static void
analyze_rel_pattern(CypherAnalyzer *a, CypherAstRelPattern *rp)
{
    if (rp->inline_where != NULL)
    {
        refuse_pattern_predicate(a, rp->inline_where, "Relationship");
        return;
    }

    /* CREATE-time validation per Cypher spec:
     *   - Exactly one type required (NoSingleRelationshipType).
     *   - Direction must be -> or <- (RequiresDirectedRelationship).
     *   - Variable-length (*) is not allowed (CreatingVarLength).
     *   - Variable, if any, must not already be bound
     *     (VariableAlreadyBound). */
    if (a->in_create_pattern)
    {
        /* VariableAlreadyBound takes precedence — once the
         * relationship variable is established as a re-use, the type /
         * direction / var-length checks are moot. */
        if (rp->variable != NULL &&
            cypher_var_table_lookup(&a->vars, rp->variable) >= 0)
        {
            analyzer_errorf(a, rp->base.line, rp->base.column,
                "SyntaxError: VariableAlreadyBound — relationship "
                "variable '%s' is already bound; cannot recreate",
                rp->variable);
            return;
        }
        if (rp->var_length)
        {
            analyzer_errorf(a, rp->base.line, rp->base.column,
                "SyntaxError: CreatingVarLength — variable-length "
                "relationships cannot be created");
            return;
        }
        if (rp->types.count != 1)
        {
            analyzer_errorf(a, rp->base.line, rp->base.column,
                "SyntaxError: NoSingleRelationshipType — relationship "
                "creation requires exactly one type, got %d",
                rp->types.count);
            return;
        }
        /* CREATE strictly requires a direction; MERGE accepts undirected
         * (treats as outgoing per spec, Merge5 [11]). */
        if (rp->direction == CYP_REL_BOTH && !a->in_merge_pattern)
        {
            analyzer_errorf(a, rp->base.line, rp->base.column,
                "SyntaxError: RequiresDirectedRelationship — "
                "relationship creation requires a direction (-> or <-)");
            return;
        }
    }

    if (rp->variable)
    {
        int rslot = bind_variable(a, rp->variable, CYP_VAR_EDGE,
                                  rp->base.line, rp->base.column);

        /* a variable-length relationship binds a list of them */
        if (rp->var_length && rslot >= 0 && rslot < a->vars.count &&
            a->vars.entries[rslot].kind == CYP_VAR_EDGE)
            a->vars.entries[rslot].edge_is_list = true;
    }

    if (rp->properties)
        analyze_expr(a, rp->properties);
}

static void
analyze_pattern(CypherAnalyzer *a, CypherAstNode *pat)
{
    CypherAstPattern *p;
    int i;
    int j;

    if (pat == NULL || a->had_error)
        return;

    if (pat->tag != CYP_AST_PATTERN)
        return;

    p = (CypherAstPattern *) pat;

    for (i = 0; i < p->paths.count; i++)
    {
        CypherAstPatternPath *path;

        if (p->paths.items[i]->tag != CYP_AST_PATTERN_PATH)
            continue;

        path = (CypherAstPatternPath *) p->paths.items[i];

        /* shortestPath() and allShortestPaths() select among the paths of
         * one relationship, of any length: with none, or with several,
         * there is no walk to select among, and Neo4j refuses the pattern */
        if (path->shortest_wrapper != CYP_SHORTEST_NONE)
        {
            int rels = 0;

            for (j = 0; j < path->elements.count; j++)
                if (path->elements.items[j]->tag == CYP_AST_REL_PATTERN)
                    rels++;
            if (rels != 1)
            {
                analyzer_errorf(a, path->base.line, path->base.column,
                    "SyntaxError: %s(...) requires a pattern containing a "
                    "single relationship",
                    path->shortest_wrapper == CYP_SHORTEST_ALL
                        ? "allShortestPaths" : "shortestPath");
                return;
            }
        }

        /* Per-path: record whether this path contains a relationship.
         * Used by analyze_node_pattern in CREATE context to decide
         * whether a re-bound endpoint is acceptable. */
        a->create_path_has_rel = false;
        for (j = 0; j < path->elements.count; j++)
        {
            if (path->elements.items[j]->tag == CYP_AST_REL_PATTERN)
            {
                a->create_path_has_rel = true;
                break;
            }
        }

        for (j = 0; j < path->elements.count; j++)
        {
            CypherAstNode *elem = path->elements.items[j];

            if (elem->tag == CYP_AST_NODE_PATTERN)
                analyze_node_pattern(a, (CypherAstNodePattern *) elem);
            else if (elem->tag == CYP_AST_REL_PATTERN)
                analyze_rel_pattern(a, (CypherAstRelPattern *) elem);
        }

        /* Bind named path variable after all elements are analyzed */
        if (path->variable)
            bind_variable(a, path->variable, CYP_VAR_PATH,
                          path->base.line, path->base.column);
    }
}

/* ============================================================================
 * Expression Analysis
 * ============================================================================ */

/* ============================================================================
 * Expression Type Inference Helpers
 * ============================================================================ */

static const char *
cypher_type_name(CypherExprType t)
{
    switch (t)
    {
        case CYP_TYPE_UNKNOWN: return "UNKNOWN";
        case CYP_TYPE_NULL:    return "NULL";
        case CYP_TYPE_BOOL:    return "BOOLEAN";
        case CYP_TYPE_NUMBER:  return "NUMBER";
        case CYP_TYPE_STRING:  return "STRING";
        case CYP_TYPE_LIST:    return "LIST";
        case CYP_TYPE_MAP:     return "MAP";
        case CYP_TYPE_NODE:    return "NODE";
        case CYP_TYPE_EDGE:    return "RELATIONSHIP";
        case CYP_TYPE_PATH:    return "PATH";
    }
    return "UNKNOWN";
}

/* Infer return type for known built-in functions */
static CypherExprType
infer_func_return_type(const char *name)
{
    /* String functions → STRING */
    if (pg_strcasecmp(name, "toString") == 0 ||
        pg_strcasecmp(name, "toUpper") == 0 ||
        pg_strcasecmp(name, "toLower") == 0 ||
        pg_strcasecmp(name, "trim") == 0 ||
        pg_strcasecmp(name, "ltrim") == 0 ||
        pg_strcasecmp(name, "rtrim") == 0 ||
        pg_strcasecmp(name, "replace") == 0 ||
        pg_strcasecmp(name, "substring") == 0 ||
        pg_strcasecmp(name, "left") == 0 ||
        pg_strcasecmp(name, "right") == 0 ||
        pg_strcasecmp(name, "reverse") == 0 ||
        pg_strcasecmp(name, "type") == 0 ||
        pg_strcasecmp(name, "elementId") == 0)
        return CYP_TYPE_STRING;

    /* Numeric functions → NUMBER */
    if (pg_strcasecmp(name, "toInteger") == 0 ||
        pg_strcasecmp(name, "toFloat") == 0 ||
        pg_strcasecmp(name, "abs") == 0 ||
        pg_strcasecmp(name, "ceil") == 0 ||
        pg_strcasecmp(name, "floor") == 0 ||
        pg_strcasecmp(name, "round") == 0 ||
        pg_strcasecmp(name, "sign") == 0 ||
        pg_strcasecmp(name, "sqrt") == 0 ||
        pg_strcasecmp(name, "log") == 0 ||
        pg_strcasecmp(name, "log10") == 0 ||
        pg_strcasecmp(name, "exp") == 0 ||
        pg_strcasecmp(name, "sin") == 0 ||
        pg_strcasecmp(name, "cos") == 0 ||
        pg_strcasecmp(name, "tan") == 0 ||
        pg_strcasecmp(name, "cosh") == 0 ||
        pg_strcasecmp(name, "sinh") == 0 ||
        pg_strcasecmp(name, "tanh") == 0 ||
        pg_strcasecmp(name, "cot") == 0 ||
        pg_strcasecmp(name, "coth") == 0 ||
        pg_strcasecmp(name, "rand") == 0 ||
        pg_strcasecmp(name, "size") == 0 ||
        pg_strcasecmp(name, "length") == 0 ||
        pg_strcasecmp(name, "id") == 0 ||
        pg_strcasecmp(name, "count") == 0 ||
        pg_strcasecmp(name, "sum") == 0 ||
        pg_strcasecmp(name, "avg") == 0 ||
        pg_strcasecmp(name, "distance") == 0 ||
        pg_strcasecmp(name, "geo.area") == 0 ||
        pg_strcasecmp(name, "geo.perimeter") == 0 ||
        pg_strcasecmp(name, "bearing") == 0)
        return CYP_TYPE_NUMBER;

    /* Boolean functions → BOOL */
    if (pg_strcasecmp(name, "toBoolean") == 0 ||
        pg_strcasecmp(name, "exists") == 0 ||
        pg_strcasecmp(name, "geo.contains") == 0 ||
        pg_strcasecmp(name, "geo.intersects") == 0 ||
        pg_strcasecmp(name, "point.withinBBox") == 0 ||
        pg_strcasecmp(name, "point.withinDistance") == 0)
        return CYP_TYPE_BOOL;

    /* Point/Map functions → MAP */
    if (pg_strcasecmp(name, "point") == 0 ||
        pg_strcasecmp(name, "geo.centroid") == 0 ||
        pg_strcasecmp(name, "toGeoJSON") == 0 ||
        pg_strcasecmp(name, "fromGeoJSON") == 0)
        return CYP_TYPE_MAP;

    /* List functions → LIST */
    if (pg_strcasecmp(name, "collect") == 0 ||
        pg_strcasecmp(name, "range") == 0 ||
        pg_strcasecmp(name, "tail") == 0 ||
        pg_strcasecmp(name, "nodes") == 0 ||
        pg_strcasecmp(name, "relationships") == 0 ||
        pg_strcasecmp(name, "keys") == 0 ||
        pg_strcasecmp(name, "labels") == 0 ||
        pg_strcasecmp(name, "split") == 0)
        return CYP_TYPE_LIST;

    /* Map functions → MAP */
    if (pg_strcasecmp(name, "properties") == 0)
        return CYP_TYPE_MAP;

    /* Aggregate functions returning same type as input or number */
    if (pg_strcasecmp(name, "min") == 0 ||
        pg_strcasecmp(name, "max") == 0)
        return CYP_TYPE_UNKNOWN;  /* depends on input */

    return CYP_TYPE_UNKNOWN;
}

/* Infer result type for binary operators */
static CypherExprType
infer_binary_op_type(CypherBinOp op, CypherExprType left, CypherExprType right)
{
    switch (op)
    {
        /* Arithmetic operators → NUMBER */
        case CYP_OP_SUB:
        case CYP_OP_MUL:
        case CYP_OP_DIV:
        case CYP_OP_MOD:
        case CYP_OP_POW:
            return CYP_TYPE_NUMBER;

        /* ADD is polymorphic: number+number→number, string+X→string, list+list→list */
        case CYP_OP_ADD:
            if (left == CYP_TYPE_STRING || right == CYP_TYPE_STRING)
                return CYP_TYPE_STRING;
            if (left == CYP_TYPE_LIST || right == CYP_TYPE_LIST)
                return CYP_TYPE_LIST;
            if (left == CYP_TYPE_NUMBER || right == CYP_TYPE_NUMBER)
                return CYP_TYPE_NUMBER;
            return CYP_TYPE_UNKNOWN;

        /* Comparison operators → BOOL */
        case CYP_OP_EQ:
        case CYP_OP_NEQ:
        case CYP_OP_LT:
        case CYP_OP_GT:
        case CYP_OP_LTE:
        case CYP_OP_GTE:
        case CYP_OP_IN:
        case CYP_OP_STARTS_WITH:
        case CYP_OP_ENDS_WITH:
        case CYP_OP_CONTAINS:
        case CYP_OP_REGEX_MATCH:
        case CYP_OP_ARRAY_CONTAINS:
            return CYP_TYPE_BOOL;

        /* Logical operators → BOOL */
        case CYP_OP_AND:
        case CYP_OP_OR:
        case CYP_OP_XOR:
            return CYP_TYPE_BOOL;
    }
    return CYP_TYPE_UNKNOWN;
}

/* Check for type mismatches that would silently produce null at runtime */
static void
check_type_mismatch(CypherAnalyzer *a, CypherAstBinaryOp *op)
{
    CypherExprType lt = op->left->inferred_type;
    CypherExprType rt = op->right->inferred_type;

    /* Skip if either side is unknown or null */
    if (lt == CYP_TYPE_UNKNOWN || rt == CYP_TYPE_UNKNOWN ||
        lt == CYP_TYPE_NULL || rt == CYP_TYPE_NULL)
        return;

    switch (op->op)
    {
        /* Arithmetic: both must be numeric (except ADD which is polymorphic) */
        case CYP_OP_SUB:
        case CYP_OP_MUL:
        case CYP_OP_DIV:
        case CYP_OP_MOD:
        case CYP_OP_POW:
            if ((lt != CYP_TYPE_NUMBER && lt != CYP_TYPE_UNKNOWN) ||
                (rt != CYP_TYPE_NUMBER && rt != CYP_TYPE_UNKNOWN))
            {
                ereport(WARNING,
                        (errmsg("Cypher type inference: arithmetic operator "
                                "requires NUMBER operands, got %s and %s "
                                "at line %d, column %d",
                                cypher_type_name(lt), cypher_type_name(rt),
                                op->base.line, op->base.column)));
            }
            break;

        /* ADD: number+number, string+X, list+list are valid */
        case CYP_OP_ADD:
            if (lt == CYP_TYPE_STRING || rt == CYP_TYPE_STRING)
                break;  /* string concatenation */
            if (lt == CYP_TYPE_LIST && rt == CYP_TYPE_LIST)
                break;  /* list concatenation */
            if (lt == CYP_TYPE_NUMBER && rt != CYP_TYPE_NUMBER)
            {
                ereport(WARNING,
                        (errmsg("Cypher type inference: cannot add %s to %s "
                                "at line %d, column %d",
                                cypher_type_name(lt), cypher_type_name(rt),
                                op->base.line, op->base.column)));
            }
            break;

        /* Logical: both should be boolean */
        case CYP_OP_AND:
        case CYP_OP_OR:
        case CYP_OP_XOR:
            if (lt != CYP_TYPE_BOOL || rt != CYP_TYPE_BOOL)
            {
                ereport(WARNING,
                        (errmsg("Cypher type inference: logical operator "
                                "expects BOOLEAN operands, got %s and %s "
                                "at line %d, column %d",
                                cypher_type_name(lt), cypher_type_name(rt),
                                op->base.line, op->base.column)));
            }
            break;

        /* String predicates: require string operands */
        case CYP_OP_STARTS_WITH:
        case CYP_OP_ENDS_WITH:
        case CYP_OP_CONTAINS:
        case CYP_OP_REGEX_MATCH:
            if (lt != CYP_TYPE_STRING || rt != CYP_TYPE_STRING)
            {
                ereport(WARNING,
                        (errmsg("Cypher type inference: string predicate "
                                "requires STRING operands, got %s and %s "
                                "at line %d, column %d",
                                cypher_type_name(lt), cypher_type_name(rt),
                                op->base.line, op->base.column)));
            }
            break;

        /* IN: right side should be a list.  When the right side is a
         * literal of a clearly non-list type, this is a compile-time
         * SyntaxError (InvalidArgumentType per Cypher spec). */
        case CYP_OP_IN:
            if (rt != CYP_TYPE_LIST)
            {
                CypherAstNode *rhs = op->right;
                bool is_literal_non_list =
                    (rhs->tag == CYP_AST_LITERAL_INT ||
                     rhs->tag == CYP_AST_LITERAL_FLOAT ||
                     rhs->tag == CYP_AST_LITERAL_STRING ||
                     rhs->tag == CYP_AST_LITERAL_BOOL ||
                     rhs->tag == CYP_AST_LITERAL_MAP);
                if (is_literal_non_list)
                {
                    analyzer_errorf(a, op->base.line, op->base.column,
                                    "SyntaxError: InvalidArgumentType — "
                                    "IN operator requires a LIST on the "
                                    "right side, got %s",
                                    cypher_type_name(rt));
                }
                else
                {
                    ereport(WARNING,
                            (errmsg("Cypher type inference: IN operator "
                                    "requires LIST on right side, got %s "
                                    "at line %d, column %d",
                                    cypher_type_name(rt),
                                    op->base.line, op->base.column)));
                }
            }
            break;

        default:
            break;
    }
}

static void analyze_expr_node(CypherAnalyzer *a, CypherAstNode *expr);

/* Every expression is analyzed one level deeper than the clause that
 * holds it, so the binders know a local from a clause's binding.  A name
 * an expression binds (a comprehension's variable, a pattern's) is local
 * to it: a subquery inside it imports the name, and once it is analyzed
 * the name leaves expr_locals, so a subquery beside it or after it does
 * not.  Inside an expression expr_locals only grows (scope_note_bind),
 * so its count is the mark. */
static void
analyze_expr(CypherAnalyzer *a, CypherAstNode *expr)
{
    int         locals_mark = a->expr_locals.count;

    a->expr_depth++;
    analyze_expr_node(a, expr);
    a->expr_depth--;
    a->expr_locals.count = locals_mark;
}

static void
analyze_expr_node(CypherAnalyzer *a, CypherAstNode *expr)
{
    /* Deeply nested ASTs that survive the parser (parse_primary's check
     * raises before this) could still recurse here from upstream
     * callers building or rewriting expressions.  Guard the recursion. */
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL || a->had_error)
        return;

    switch (expr->tag)
    {
        case CYP_AST_IDENT:
        {
            CypherAstIdent *id = (CypherAstIdent *) expr;

            /* Star identifier is special (e.g., count(*)) */
            if (strcmp(id->name, "*") != 0)
            {
                int slot;
                check_variable_ref(a, id->name, id->base.line, id->base.column);
                slot = cypher_var_table_lookup(&a->vars, id->name);
                if (slot >= 0)
                {
                    switch (a->vars.entries[slot].kind)
                    {
                        case CYP_VAR_NODE:
                            expr->inferred_type = CYP_TYPE_NODE;
                            break;
                        case CYP_VAR_EDGE:
                            expr->inferred_type =
                                a->vars.entries[slot].edge_is_list
                                ? CYP_TYPE_LIST : CYP_TYPE_EDGE;
                            break;
                        case CYP_VAR_PATH:
                            expr->inferred_type = CYP_TYPE_PATH;
                            break;
                        case CYP_VAR_SCALAR:
                            /* Scalar variables have unknown subtype */
                            break;
                    }
                }
            }
            break;
        }

        case CYP_AST_PROP_ACCESS:
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *) expr;
            analyze_expr(a, pa->expr);

            /* Property access on a bound PATH variable is invalid —
             * paths have no .name etc.  Compile-time SyntaxError per
             * spec (MatchWhere1 [14]). */
            if (pa->expr && pa->expr->tag == CYP_AST_IDENT)
            {
                CypherAstIdent *id = (CypherAstIdent *) pa->expr;
                int slot = cypher_var_table_lookup(&a->vars, id->name);
                if (slot >= 0 &&
                    a->vars.entries[slot].kind == CYP_VAR_PATH)
                {
                    analyzer_errorf(a, expr->line, expr->column,
                        "SyntaxError: InvalidArgumentType — property "
                        "access '.%s' on path variable '%s' is not "
                        "supported; paths do not have properties",
                        pa->prop_name, id->name);
                    return;
                }
            }
            break;
        }

        case CYP_AST_BINARY_OP:
        {
            CypherAstBinaryOp *op = (CypherAstBinaryOp *) expr;
            analyze_expr(a, op->left);
            analyze_expr(a, op->right);
            expr->inferred_type = infer_binary_op_type(
                op->op,
                op->left ? op->left->inferred_type : CYP_TYPE_UNKNOWN,
                op->right ? op->right->inferred_type : CYP_TYPE_UNKNOWN);
            check_type_mismatch(a, op);
            break;
        }

        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *op = (CypherAstUnaryOp *) expr;
            analyze_expr(a, op->operand);
            switch (op->op)
            {
                case CYP_UNARY_NOT:
                    expr->inferred_type = CYP_TYPE_BOOL;
                    break;
                case CYP_UNARY_MINUS:
                case CYP_UNARY_PLUS:
                    expr->inferred_type = CYP_TYPE_NUMBER;
                    break;
                case CYP_UNARY_IS_NULL:
                case CYP_UNARY_IS_NOT_NULL:
                case CYP_UNARY_IS_TYPE:
                case CYP_UNARY_IS_NOT_TYPE:
                case CYP_UNARY_IS_NORMALIZED:
                case CYP_UNARY_IS_NOT_NORMALIZED:
                    expr->inferred_type = CYP_TYPE_BOOL;
                    break;
            }
            break;
        }

        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) expr;
            int i;

            /* SyntaxError UnexpectedSyntax: a pattern expression
             * cannot be used as a function-call argument.  size((a)
             * --> ()) etc. would parse as size(<pattern_predicate>)
             * which Cypher spec rejects (List6 [6]). */
            for (i = 0; i < fc->args.count; i++)
            {
                CypherAstNode *arg = fc->args.items[i];
                if (arg != NULL &&
                    (arg->tag == CYP_AST_EXISTS_SUBQUERY ||
                     arg->tag == CYP_AST_COUNT_SUBQUERY))
                {
                    CypherAstExistsSubquery *es =
                        (CypherAstExistsSubquery *) arg;
                    if (es->is_pattern_predicate)
                    {
                        analyzer_error(a,
                            "SyntaxError: UnexpectedSyntax — a pattern "
                            "expression is not allowed as a function "
                            "argument; use EXISTS { ... } or a pattern "
                            "comprehension",
                            arg->line, arg->column);
                        return;
                    }
                }
            }

            /* DISTINCT belongs to an aggregate function: on any other
             * call it would mean nothing, and Neo4j refuses it. */
            if (fc->distinct && !is_agg_func_name(fc->func_name))
            {
                analyzer_errorf(a, expr->line, expr->column,
                                "SyntaxError: DISTINCT is allowed only in an aggregate "
                                "function, not in '%s'", fc->func_name);
                return;
            }

            /* SyntaxError NestedAggregation: aggregate functions
             * cannot contain other aggregate functions in their args
             * (Return6 [14]: count(count(*))). */
            if (is_agg_func_name(fc->func_name))
            {
                for (i = 0; i < fc->args.count; i++)
                {
                    if (expr_is_aggregate(fc->args.items[i]))
                    {
                        analyzer_error(a,
                            "SyntaxError: NestedAggregation — aggregate "
                            "function arguments cannot contain another "
                            "aggregate function",
                            expr->line, expr->column);
                        return;
                    }
                }

                /* SyntaxError NonConstantExpression: aggregate args
                 * cannot contain non-deterministic functions like
                 * rand() — would compute a different value per
                 * accumulator step (Return6 [15]). */
                for (i = 0; i < fc->args.count; i++)
                {
                    CypherAstNode *arg = fc->args.items[i];
                    if (arg != NULL && arg->tag == CYP_AST_FUNC_CALL)
                    {
                        CypherAstFuncCall *afc =
                            (CypherAstFuncCall *) arg;
                        if (pg_strcasecmp(afc->func_name, "rand") == 0 ||
                            pg_strcasecmp(afc->func_name, "randomUUID") == 0)
                        {
                            analyzer_error(a,
                                "SyntaxError: NonConstantExpression — "
                                "aggregate function arguments cannot "
                                "contain non-deterministic functions "
                                "like rand() or randomUUID()",
                                expr->line, expr->column);
                            return;
                        }
                    }
                }
            }

            for (i = 0; i < fc->args.count; i++)
                analyze_expr(a, fc->args.items[i]);
            expr->inferred_type = infer_func_return_type(fc->func_name);

            /* Compile-time argument-type checks for functions whose
             * spec demands SyntaxError (not runtime TypeError):
             *   length(NODE | RELATIONSHIP) → InvalidArgumentType
             *   type(NODE) → InvalidArgumentType
             * Only fires when the arg is an IDENT whose kind is already
             * known (CYP_VAR_NODE / CYP_VAR_EDGE).  Anything else stays
             * a runtime check. */
            if (fc->args.count == 1 && fc->args.items[0] != NULL &&
                fc->args.items[0]->tag == CYP_AST_IDENT)
            {
                CypherAstIdent *id = (CypherAstIdent *) fc->args.items[0];
                int slot = cypher_var_table_lookup(&a->vars, id->name);
                if (slot >= 0)
                {
                    CypherVarKind kind = a->vars.entries[slot].kind;
                    const char *kind_str =
                        (kind == CYP_VAR_NODE) ? "NODE" :
                        (kind == CYP_VAR_EDGE) ? "RELATIONSHIP" : NULL;

                    if (kind_str != NULL &&
                        (pg_strcasecmp(fc->func_name, "length") == 0))
                    {
                        analyzer_error(a,
                            "SyntaxError: InvalidArgumentType — length() "
                            "requires a PATH or STRING, got a node or "
                            "relationship",
                            expr->line, expr->column);
                        return;
                    }
                    if (kind == CYP_VAR_NODE &&
                        pg_strcasecmp(fc->func_name, "type") == 0)
                    {
                        analyzer_error(a,
                            "SyntaxError: InvalidArgumentType — type() "
                            "requires a RELATIONSHIP, got a node",
                            expr->line, expr->column);
                        return;
                    }
                    if (kind == CYP_VAR_PATH &&
                        pg_strcasecmp(fc->func_name, "size") == 0)
                    {
                        analyzer_error(a,
                            "SyntaxError: InvalidArgumentType — size() is "
                            "not defined for paths; use length()",
                            expr->line, expr->column);
                        return;
                    }
                    if ((kind == CYP_VAR_PATH || kind == CYP_VAR_EDGE) &&
                        pg_strcasecmp(fc->func_name, "labels") == 0)
                    {
                        analyzer_error(a,
                            "SyntaxError: InvalidArgumentType — labels() "
                            "requires a NODE, got a path or relationship",
                            expr->line, expr->column);
                        return;
                    }
                }
            }

            /* SyntaxError: UnknownFunction — reject at compile time
             * (Return2 [18]: RETURN foo(a) on empty graph would
             * silently produce 0 rows because foo() never runs).
             * Skip when resolution is uncertain: namespaced names (with
             * a '.') that could be UDFs, and names with the pdb_ /
             * apoc_ prefix, which runtime resolution may register.  A
             * dot test alone is not enough: pdb_sql has no dot but is
             * a planner-side syntactic marker the analyzer must let
             * through. */
            if (fc->func_name != NULL &&
                !is_agg_func_name(fc->func_name) &&
                !cypher_func_is_known(fc->func_name) &&
                strchr(fc->func_name, '.') == NULL &&
                pg_strncasecmp(fc->func_name, "pdb_", 4) != 0 &&
                pg_strncasecmp(fc->func_name, "apoc_", 5) != 0)
            {
                analyzer_errorf(a, expr->line, expr->column,
                    "SyntaxError: UnknownFunction — function '%s' "
                    "is not defined", fc->func_name);
                return;
            }
            break;
        }

        case CYP_AST_CASE:
        {
            CypherAstCase *cas = (CypherAstCase *) expr;
            int i;

            if (cas->test_expr)
                analyze_expr(a, cas->test_expr);

            for (i = 0; i < cas->whens.count; i++)
            {
                CypherAstCaseWhen *cw = (CypherAstCaseWhen *) cas->whens.items[i];
                analyze_expr(a, cw->when_expr);
                analyze_expr(a, cw->then_expr);
            }

            if (cas->else_expr)
                analyze_expr(a, cas->else_expr);
            break;
        }

        case CYP_AST_LITERAL_LIST:
        {
            CypherAstLiteralList *list = (CypherAstLiteralList *) expr;
            int i;

            for (i = 0; i < list->elements.count; i++)
                analyze_expr(a, list->elements.items[i]);
            expr->inferred_type = CYP_TYPE_LIST;
            break;
        }

        case CYP_AST_LITERAL_MAP:
        {
            CypherAstLiteralMap *map = (CypherAstLiteralMap *) expr;
            int i;

            for (i = 0; i < map->entries.count; i++)
            {
                CypherAstMapEntry *entry =
                    (CypherAstMapEntry *) map->entries.items[i];
                analyze_expr(a, entry->value);
            }
            expr->inferred_type = CYP_TYPE_MAP;
            break;
        }

        case CYP_AST_SUBSCRIPT:
        {
            CypherAstSubscript *sub = (CypherAstSubscript *) expr;
            analyze_expr(a, sub->expr);
            analyze_expr(a, sub->index);
            break;
        }

        case CYP_AST_SLICE:
        {
            CypherAstSlice *sl = (CypherAstSlice *) expr;
            analyze_expr(a, sl->expr);
            if (sl->start) analyze_expr(a, sl->start);
            if (sl->end)   analyze_expr(a, sl->end);
            break;
        }

        case CYP_AST_LABEL_CHECK:
        {
            CypherAstLabelCheck *lc = (CypherAstLabelCheck *) expr;
            analyze_expr(a, lc->expr);
            expr->inferred_type = CYP_TYPE_BOOL;
            break;
        }

        case CYP_AST_EXISTS_SUBQUERY:
            expr->inferred_type = CYP_TYPE_BOOL;
            /* fall through */
        case CYP_AST_COUNT_SUBQUERY:
        {
            if (expr->tag == CYP_AST_COUNT_SUBQUERY)
                expr->inferred_type = CYP_TYPE_NUMBER;
            CypherAstExistsSubquery *es = (CypherAstExistsSubquery *) expr;

            record_subquery_scope(a, expr, es->inner_query, &es->scope_names,
                                  &es->scope_name_count, &es->scope_recorded);
            if (a->had_error)
                return;
            if (es->match_clauses.count > 0)
            {
                /* Multi-MATCH body */
                int mc;
                for (mc = 0; mc < es->match_clauses.count; mc++)
                {
                    CypherAstMatch *m = (CypherAstMatch *) es->match_clauses.items[mc];
                    analyze_pattern(a, m->pattern);
                    if (m->where)
                        analyze_expr(a, m->where);
                }
            }
            else
            {
                /* Bare-pattern predicate (no EXISTS keyword) cannot
                 * introduce new variables — every referenced node/rel
                 * must already be bound.  Detected at parse time and
                 * marked via is_pattern_predicate. */
                if (es->is_pattern_predicate && es->pattern &&
                    es->pattern->tag == CYP_AST_PATTERN)
                {
                    CypherAstPattern *pat = (CypherAstPattern *) es->pattern;
                    int pi, ej;
                    for (pi = 0; pi < pat->paths.count; pi++)
                    {
                        CypherAstPatternPath *pp;
                        if (pat->paths.items[pi]->tag != CYP_AST_PATTERN_PATH)
                            continue;
                        pp = (CypherAstPatternPath *) pat->paths.items[pi];

                        /* A pattern predicate consisting of a single
                         * already-bound node with no labels / props /
                         * relationships is meaningless ("self-pattern").
                         * Cypher spec: SyntaxError: InvalidArgumentType
                         * (Pattern1 [11]). */
                        if (pp->elements.count == 1 &&
                            pp->elements.items[0]->tag == CYP_AST_NODE_PATTERN)
                        {
                            CypherAstNodePattern *np =
                                (CypherAstNodePattern *) pp->elements.items[0];
                            if (np->variable &&
                                cypher_var_table_lookup(&a->vars,
                                                        np->variable) >= 0 &&
                                np->labels.count == 0 &&
                                np->label_or_groups.count == 0 &&
                                np->properties == NULL)
                            {
                                analyzer_errorf(a,
                                    pp->elements.items[0]->line,
                                    pp->elements.items[0]->column,
                                    "SyntaxError: InvalidArgumentType "
                                    "— a bare bound-node pattern '(%s)' "
                                    "is not a valid pattern predicate",
                                    np->variable);
                                return;
                            }
                        }

                        for (ej = 0; ej < pp->elements.count; ej++)
                        {
                            CypherAstNode *el = pp->elements.items[ej];
                            const char *vname = NULL;
                            int vline = el->line, vcol = el->column;
                            if (el->tag == CYP_AST_NODE_PATTERN)
                            {
                                CypherAstNodePattern *np =
                                    (CypherAstNodePattern *) el;
                                vname = np->variable;
                            }
                            else if (el->tag == CYP_AST_REL_PATTERN)
                            {
                                CypherAstRelPattern *rp =
                                    (CypherAstRelPattern *) el;
                                vname = rp->variable;
                            }
                            if (vname &&
                                cypher_var_table_lookup(&a->vars, vname) < 0)
                            {
                                analyzer_errorf(a, vline, vcol,
                                    "SyntaxError: UndefinedVariable — "
                                    "variable '%s' in pattern predicate "
                                    "is not bound; pattern predicates "
                                    "cannot introduce new variables",
                                    vname);
                                return;
                            }
                        }
                    }
                }
                if (es->pattern)
                    analyze_pattern(a, es->pattern);
                if (es->where)
                    analyze_expr(a, es->where);
            }
            /* The body's own names leave scope when this expression is
             * done (analyze_expr); they stay hidden from RETURN *. */
            break;
        }

        /*
         * COLLECT { inner_query } — subquery expression returning a list.
         * The inner query is a full Cypher query (MATCH, WITH, CALL {}, etc.)
         * that will be separately planned and analyzed at evaluation time via
         * cypher_plan_query(), importing the names in scope here
         * (record_subquery_scope).
         */
        case CYP_AST_COLLECT_SUBQUERY:
        {
            CypherAstCollectSubquery *cs = (CypherAstCollectSubquery *) expr;

            expr->inferred_type = CYP_TYPE_LIST;
            record_subquery_scope(a, expr, cs->inner_query, &cs->scope_names,
                                  &cs->scope_name_count, &cs->scope_recorded);
            break;
        }

        /* List comprehension: [var IN list WHERE pred | map_expr] */
        case CYP_AST_LIST_COMP:
        {
            CypherAstListComp *lc = (CypherAstListComp *) expr;
            int locals_mark;

            /* Analyze the source list expression first */
            analyze_expr(a, lc->list_expr);

            /* Bind the comprehension variable — comprehension scope
             * shadows the outer environment, so rebinding an outer
             * name with a different kind is not a VariableTypeConflict. */
            bind_variable_shadowing(a, lc->variable, CYP_VAR_SCALAR,
                          lc->base.line, lc->base.column);
            locals_mark = where_local_push(a, lc->variable);

            /* SyntaxError InvalidAggregation: aggregate functions
             * (count, sum, …) cannot appear inside a list
             * comprehension's WHERE or projection — the comprehension
             * runs per-element with no row group to aggregate over
             * (List12 [7]). */
            if (lc->where_expr && expr_is_aggregate(lc->where_expr))
            {
                analyzer_error(a,
                    "SyntaxError: InvalidAggregation — aggregate "
                    "functions are not allowed inside a list "
                    "comprehension predicate",
                    lc->where_expr->line, lc->where_expr->column);
                return;
            }
            if (lc->map_expr && expr_is_aggregate(lc->map_expr))
            {
                analyzer_error(a,
                    "SyntaxError: InvalidAggregation — aggregate "
                    "functions are not allowed inside a list "
                    "comprehension projection",
                    lc->map_expr->line, lc->map_expr->column);
                return;
            }

            /* Analyze WHERE and map expression with variable in scope */
            if (lc->where_expr)
                analyze_expr(a, lc->where_expr);
            if (lc->map_expr)
                analyze_expr(a, lc->map_expr);
            a->where_locals.count = locals_mark;
            expr->inferred_type = CYP_TYPE_LIST;
            break;
        }

        /* Quantified predicate: any/all/none/single(var IN list WHERE pred) */
        case CYP_AST_QUANTIFIED_EXPR:
        {
            CypherAstQuantifiedExpr *qe = (CypherAstQuantifiedExpr *) expr;
            int locals_mark;

            analyze_expr(a, qe->list_expr);

            /* Bind the iteration variable — predicate scope shadows. */
            bind_variable_shadowing(a, qe->variable, CYP_VAR_SCALAR,
                          qe->base.line, qe->base.column);
            locals_mark = where_local_push(a, qe->variable);

            /* Type-mismatch check: when list is a literal of homogeneous
             * non-numeric type and the predicate uses arithmetic on the
             * iteration variable, raise SyntaxError InvalidArgumentType
             * (Quantifier1..4 [15] / [16]). */
            if (qe->where_expr && qe->list_expr &&
                qe->list_expr->tag == CYP_AST_LITERAL_LIST)
            {
                CypherAstLiteralList *list =
                    (CypherAstLiteralList *) qe->list_expr;
                bool all_string = list->elements.count > 0;
                bool all_bool   = list->elements.count > 0;
                int li;
                for (li = 0; li < list->elements.count; li++)
                {
                    CypherAstNode *el = list->elements.items[li];
                    if (el->tag != CYP_AST_LITERAL_STRING) all_string = false;
                    if (el->tag != CYP_AST_LITERAL_BOOL)   all_bool   = false;
                }
                if (all_string || all_bool)
                {
                    /* Walk the WHERE looking for binary arithmetic ops
                     * whose operand is the iteration variable. */
                    CypherAstNode *probe = qe->where_expr;
                    bool reject = false;
                    /* Simple top-level check: BINARY_OP arithmetic
                     * with one side IDENT(qe->variable). */
                    if (probe->tag == CYP_AST_BINARY_OP)
                    {
                        CypherAstBinaryOp *bo =
                            (CypherAstBinaryOp *) probe;
                        if (bo->op == CYP_OP_ADD || bo->op == CYP_OP_SUB ||
                            bo->op == CYP_OP_MUL || bo->op == CYP_OP_DIV ||
                            bo->op == CYP_OP_MOD || bo->op == CYP_OP_POW)
                        {
                            if (bo->left &&
                                bo->left->tag == CYP_AST_IDENT &&
                                strcmp(((CypherAstIdent *) bo->left)->name,
                                       qe->variable) == 0)
                                reject = true;
                            if (bo->right &&
                                bo->right->tag == CYP_AST_IDENT &&
                                strcmp(((CypherAstIdent *) bo->right)->name,
                                       qe->variable) == 0)
                                reject = true;
                        }
                        /* Also check inside comparisons like x % 2 = 0 */
                        if (!reject && (bo->op == CYP_OP_EQ ||
                                        bo->op == CYP_OP_NEQ ||
                                        bo->op == CYP_OP_LT ||
                                        bo->op == CYP_OP_GT ||
                                        bo->op == CYP_OP_LTE ||
                                        bo->op == CYP_OP_GTE))
                        {
                            CypherAstNode *side = bo->left;
                            if (side && side->tag == CYP_AST_BINARY_OP)
                            {
                                CypherAstBinaryOp *inner =
                                    (CypherAstBinaryOp *) side;
                                if ((inner->op == CYP_OP_ADD ||
                                     inner->op == CYP_OP_SUB ||
                                     inner->op == CYP_OP_MUL ||
                                     inner->op == CYP_OP_DIV ||
                                     inner->op == CYP_OP_MOD ||
                                     inner->op == CYP_OP_POW) &&
                                    ((inner->left &&
                                      inner->left->tag == CYP_AST_IDENT &&
                                      strcmp(((CypherAstIdent *)
                                              inner->left)->name,
                                             qe->variable) == 0) ||
                                     (inner->right &&
                                      inner->right->tag == CYP_AST_IDENT &&
                                      strcmp(((CypherAstIdent *)
                                              inner->right)->name,
                                             qe->variable) == 0)))
                                    reject = true;
                            }
                        }
                    }
                    if (reject)
                    {
                        analyzer_error(a,
                            "SyntaxError: InvalidArgumentType — "
                            "predicate applies arithmetic to a list "
                            "element that is not numeric",
                            probe->line, probe->column);
                        return;
                    }
                }
            }

            if (qe->where_expr)
                analyze_expr(a, qe->where_expr);
            a->where_locals.count = locals_mark;
            expr->inferred_type = CYP_TYPE_BOOL;
            break;
        }

        /* REDUCE expression: reduce(acc = init, x IN list | expr) */
        case CYP_AST_REDUCE:
        {
            CypherAstReduce *red = (CypherAstReduce *) expr;
            int locals_mark;

            /* Analyze the initial value and list expressions */
            analyze_expr(a, red->init_expr);
            analyze_expr(a, red->list_expr);

            /* Bind accumulator and iteration variables — reduce scope
             * shadows the outer environment. */
            bind_variable_shadowing(a, red->accumulator, CYP_VAR_SCALAR,
                          red->base.line, red->base.column);
            bind_variable_shadowing(a, red->variable, CYP_VAR_SCALAR,
                          red->base.line, red->base.column);
            locals_mark = where_local_push(a, red->accumulator);
            (void) where_local_push(a, red->variable);

            /* Analyze the body expression with both variables in scope */
            analyze_expr(a, red->expr);
            a->where_locals.count = locals_mark;
            break;
        }

        /* ALLREDUCE expression: allReduce(acc = init, x IN list | expr, pred) */
        case CYP_AST_ALLREDUCE:
        {
            CypherAstAllReduce *ar = (CypherAstAllReduce *) expr;
            int locals_mark;

            analyze_expr(a, ar->init_expr);
            analyze_expr(a, ar->list_expr);

            bind_variable_shadowing(a, ar->accumulator, CYP_VAR_SCALAR,
                          ar->base.line, ar->base.column);
            bind_variable_shadowing(a, ar->variable, CYP_VAR_SCALAR,
                          ar->base.line, ar->base.column);
            locals_mark = where_local_push(a, ar->accumulator);
            (void) where_local_push(a, ar->variable);

            analyze_expr(a, ar->expr);
            analyze_expr(a, ar->predicate);
            a->where_locals.count = locals_mark;
            break;
        }

        /* Pattern comprehension: [(n)-[:REL]->(m) WHERE pred | expr]
         *                        or [p = (n)-->() | p] (named path) */
        case CYP_AST_PATTERN_COMP:
        {
            CypherAstPatternComp *pc = (CypherAstPatternComp *) expr;
            bool saved_allow = a->allow_scalar_graph_rebind;

            /* the outer names in scope here, before the pattern binds: the
             * bindings the pattern holds, and the names its MATCH query
             * (inner_query, when the parser built one) imports */
            record_subquery_scope(a, expr, pc->inner_query, &pc->scope_names,
                                  &pc->scope_name_count, &pc->scope_recorded);
            if (a->had_error)
                return;

            /* Comprehension-internal pattern variables shadow outer
             * scalars (e.g. list-comp variable `x` reused as a node
             * binder). */
            a->allow_scalar_graph_rebind = true;

            /* Analyze the pattern path — binds node/rel variables */
            if (pc->pattern && pc->pattern->tag == CYP_AST_PATTERN_PATH)
            {
                CypherAstPatternPath *path =
                    (CypherAstPatternPath *) pc->pattern;
                int i;

                /* Bind the optional path variable (`p =` form) so
                 * the projection / WHERE can reference it. */
                if (path->variable)
                    bind_variable(a, path->variable, CYP_VAR_PATH,
                                  pc->base.line, pc->base.column);

                for (i = 0; i < path->elements.count; i++)
                {
                    CypherAstNode *elem = path->elements.items[i];
                    if (elem->tag == CYP_AST_NODE_PATTERN)
                        analyze_node_pattern(a, (CypherAstNodePattern *) elem);
                    else if (elem->tag == CYP_AST_REL_PATTERN)
                        analyze_rel_pattern(a, (CypherAstRelPattern *) elem);
                }
            }
            a->allow_scalar_graph_rebind = saved_allow;

            if (pc->where_expr)
                analyze_expr(a, pc->where_expr);
            if (pc->map_expr)
                analyze_expr(a, pc->map_expr);
            expr->inferred_type = CYP_TYPE_LIST;
            /* The pattern's own names leave scope when this expression is
             * done (analyze_expr); they stay hidden from RETURN *. */
            break;
        }

        /* Map projection: source { .prop, key: expr } */
        case CYP_AST_MAP_PROJECTION:
        {
            CypherAstMapProjection *mp = (CypherAstMapProjection *) expr;
            int i;

            analyze_expr(a, mp->source);
            for (i = 0; i < mp->entries.count; i++)
            {
                CypherAstMapEntry *entry =
                    (CypherAstMapEntry *) mp->entries.items[i];
                /* value is NULL for .prop shorthand */
                if (entry->value)
                    analyze_expr(a, entry->value);
            }
            expr->inferred_type = CYP_TYPE_MAP;
            break;
        }

        /* Literals: set inferred type */
        case CYP_AST_LITERAL_INT:
            expr->inferred_type = CYP_TYPE_NUMBER;
            break;
        case CYP_AST_LITERAL_FLOAT:
        {
            CypherAstLiteralFloat *flit = (CypherAstLiteralFloat *) expr;
            /* SyntaxError IntegerOverflow: an integer literal too
             * large for int64 was promoted to float by the lexer.
             * The unary-minus fold uses this AST node only as a
             * stepping stone for INT64_MIN; any other surviving
             * use is an out-of-range integer per Cypher spec
             * (Literals2 [9][10]). */
            if (flit->int_overflow)
            {
                analyzer_error(a,
                    "SyntaxError: IntegerOverflow — integer literal "
                    "is out of range for 64-bit signed integer",
                    expr->line, expr->column);
                return;
            }
            expr->inferred_type = CYP_TYPE_NUMBER;
            break;
        }
        case CYP_AST_LITERAL_STRING:
            expr->inferred_type = CYP_TYPE_STRING;
            break;
        case CYP_AST_LITERAL_BOOL:
            expr->inferred_type = CYP_TYPE_BOOL;
            break;
        case CYP_AST_LITERAL_NULL:
            expr->inferred_type = CYP_TYPE_NULL;
            break;
        case CYP_AST_PARAM:
            break;  /* params are dynamically typed */

        default:
            break;
    }
}

/* ============================================================================
 * Aggregate Detection
 * ============================================================================ */

/* Known aggregate function names */
/* An aggregate function's name: the executor's one list. */
static bool
is_agg_func_name(const char *name)
{
    return exec_is_agg_func_name(name);
}

/* ============================================================================
 * The expression tree's children (cypher_ast_expr_children, cypher_ast.h)
 *
 * The switch names every AST node kind and has no default: a kind added to
 * the AST is placed here (scripts/check-expr-walk.sh).
 * ============================================================================ */
static void
expr_children_list(CypherAstList *list, CypherAstExprChildFn fn, void *arg)
{
    int         i;

    for (i = 0; i < list->count; i++)
        if (list->items[i] != NULL)
            fn(list->items[i], NULL, 0, arg);
}

/*
 * The children of a pattern comprehension, each visited under the names
 * the pattern binds.  It is kept out of line so that its array of names
 * does not enlarge the stack frame of cypher_ast_expr_children, which a
 * walker re-enters once per level of an expression.
 */
pg_noinline static void
expr_children_pattern_comp(CypherAstPatternComp *pc, CypherAstExprChildFn fn,
                           void *arg)
{
    CypherAstPatternPath *path = (CypherAstPatternPath *) pc->pattern;
    char       *names[64];
    int         n = 0;
    int         i;

    /* The pattern's variables are the comprehension's own: its
     * property maps, WHERE and projection are evaluated under
     * them. */
    if (path != NULL && path->base.tag == CYP_AST_PATTERN_PATH)
    {
        if (path->variable && n < 64)
            names[n++] = path->variable;
        for (i = 0; i < path->elements.count; i++)
        {
            CypherAstNode *el = path->elements.items[i];
            char       *v = NULL;

            if (el->tag == CYP_AST_NODE_PATTERN)
                v = ((CypherAstNodePattern *) el)->variable;
            else if (el->tag == CYP_AST_REL_PATTERN)
                v = ((CypherAstRelPattern *) el)->variable;
            if (v && n < 64)
                names[n++] = v;
        }
        for (i = 0; i < path->elements.count; i++)
        {
            CypherAstNode *el = path->elements.items[i];
            CypherAstNode *props = NULL;

            if (el->tag == CYP_AST_NODE_PATTERN)
                props = ((CypherAstNodePattern *) el)->properties;
            else if (el->tag == CYP_AST_REL_PATTERN)
                props = ((CypherAstRelPattern *) el)->properties;
            if (props)
                fn(props, names, n, arg);
        }
    }
    if (pc->where_expr)
        fn(pc->where_expr, names, n, arg);
    if (pc->map_expr)
        fn(pc->map_expr, names, n, arg);
}

void
cypher_ast_expr_children(CypherAstNode *expr, CypherAstExprChildFn fn, void *arg)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (expr == NULL)
        return;
    switch (expr->tag)
    {
        case CYP_AST_PROP_ACCESS:
            fn(((CypherAstPropAccess *) expr)->expr, NULL, 0, arg);
            return;
        case CYP_AST_BINARY_OP:
            fn(((CypherAstBinaryOp *) expr)->left, NULL, 0, arg);
            fn(((CypherAstBinaryOp *) expr)->right, NULL, 0, arg);
            return;
        case CYP_AST_UNARY_OP:
            fn(((CypherAstUnaryOp *) expr)->operand, NULL, 0, arg);
            return;
        case CYP_AST_FUNC_CALL:
            expr_children_list(&((CypherAstFuncCall *) expr)->args, fn, arg);
            return;
        case CYP_AST_CASE:
        {
            CypherAstCase *c = (CypherAstCase *) expr;

            if (c->test_expr)
                fn(c->test_expr, NULL, 0, arg);
            expr_children_list(&c->whens, fn, arg);
            if (c->else_expr)
                fn(c->else_expr, NULL, 0, arg);
            return;
        }
        case CYP_AST_CASE_WHEN:
            fn(((CypherAstCaseWhen *) expr)->when_expr, NULL, 0, arg);
            fn(((CypherAstCaseWhen *) expr)->then_expr, NULL, 0, arg);
            return;
        case CYP_AST_LITERAL_LIST:
            expr_children_list(&((CypherAstLiteralList *) expr)->elements, fn, arg);
            return;
        case CYP_AST_LITERAL_MAP:
            expr_children_list(&((CypherAstLiteralMap *) expr)->entries, fn, arg);
            return;
        case CYP_AST_MAP_ENTRY:
            if (((CypherAstMapEntry *) expr)->value)
                fn(((CypherAstMapEntry *) expr)->value, NULL, 0, arg);
            return;
        case CYP_AST_MAP_PROJECTION:
            fn(((CypherAstMapProjection *) expr)->source, NULL, 0, arg);
            expr_children_list(&((CypherAstMapProjection *) expr)->entries, fn, arg);
            return;
        case CYP_AST_SUBSCRIPT:
            fn(((CypherAstSubscript *) expr)->expr, NULL, 0, arg);
            fn(((CypherAstSubscript *) expr)->index, NULL, 0, arg);
            return;
        case CYP_AST_SLICE:
        {
            CypherAstSlice *sl = (CypherAstSlice *) expr;

            fn(sl->expr, NULL, 0, arg);
            if (sl->start)
                fn(sl->start, NULL, 0, arg);
            if (sl->end)
                fn(sl->end, NULL, 0, arg);
            return;
        }
        case CYP_AST_LABEL_CHECK:
            fn(((CypherAstLabelCheck *) expr)->expr, NULL, 0, arg);
            return;
        case CYP_AST_TYPE_CAST:
            fn(((CypherAstTypeCast *) expr)->expr, NULL, 0, arg);
            return;
        case CYP_AST_LIST_COMP:
        {
            CypherAstListComp *lc = (CypherAstListComp *) expr;

            fn(lc->list_expr, NULL, 0, arg);
            if (lc->where_expr)
                fn(lc->where_expr, &lc->variable, 1, arg);
            if (lc->map_expr)
                fn(lc->map_expr, &lc->variable, 1, arg);
            return;
        }
        case CYP_AST_QUANTIFIED_EXPR:
        {
            CypherAstQuantifiedExpr *qe = (CypherAstQuantifiedExpr *) expr;

            fn(qe->list_expr, NULL, 0, arg);
            if (qe->where_expr)
                fn(qe->where_expr, &qe->variable, 1, arg);
            return;
        }
        case CYP_AST_REDUCE:
        {
            CypherAstReduce *rd = (CypherAstReduce *) expr;
            char       *names[2];

            names[0] = rd->accumulator;
            names[1] = rd->variable;
            fn(rd->init_expr, NULL, 0, arg);
            fn(rd->list_expr, NULL, 0, arg);
            fn(rd->expr, names, 2, arg);
            return;
        }
        case CYP_AST_ALLREDUCE:
        {
            CypherAstAllReduce *rd = (CypherAstAllReduce *) expr;
            char       *names[2];

            names[0] = rd->accumulator;
            names[1] = rd->variable;
            fn(rd->init_expr, NULL, 0, arg);
            fn(rd->list_expr, NULL, 0, arg);
            fn(rd->expr, names, 2, arg);
            if (rd->predicate)
                fn(rd->predicate, names, 2, arg);
            return;
        }
        case CYP_AST_PATTERN_COMP:
            expr_children_pattern_comp((CypherAstPatternComp *) expr, fn, arg);
            return;

        /* Leaves. */
        case CYP_AST_IDENT:
        case CYP_AST_LITERAL_INT:
        case CYP_AST_LITERAL_FLOAT:
        case CYP_AST_LITERAL_STRING:
        case CYP_AST_LITERAL_BOOL:
        case CYP_AST_LITERAL_NULL:
        case CYP_AST_PARAM:
        case CYP_AST_COMPARISON:
            return;

        /* Subqueries: a body of clauses with its own scope. */
        case CYP_AST_EXISTS_SUBQUERY:
        case CYP_AST_COUNT_SUBQUERY:
        case CYP_AST_COLLECT_SUBQUERY:
            return;

        /* Not expressions. */
        case CYP_AST_QUERY:
        case CYP_AST_SINGLE_QUERY:
        case CYP_AST_MATCH:
        case CYP_AST_RETURN:
        case CYP_AST_FINISH:
        case CYP_AST_WHEN_ELSE:
        case CYP_AST_WITH:
        case CYP_AST_CREATE:
        case CYP_AST_MERGE:
        case CYP_AST_DELETE:
        case CYP_AST_SET:
        case CYP_AST_REMOVE:
        case CYP_AST_UNWIND:
        case CYP_AST_LOAD_CSV:
        case CYP_AST_LOAD_JSONL:
        case CYP_AST_PATTERN:
        case CYP_AST_PATTERN_PATH:
        case CYP_AST_NODE_PATTERN:
        case CYP_AST_REL_PATTERN:
        case CYP_AST_CALL_SUBQUERY:
        case CYP_AST_CALL:
        case CYP_AST_RETURN_ITEM:
        case CYP_AST_SORT_ITEM:
        case CYP_AST_SET_PROPERTY:
        case CYP_AST_SET_LABELS:
        case CYP_AST_REMOVE_PROPERTY:
        case CYP_AST_REMOVE_LABELS:
        case CYP_AST_FOREACH:
        case CYP_AST_CREATE_CONSTRAINT:
        case CYP_AST_DROP_CONSTRAINT:
        case CYP_AST_SHOW_CONSTRAINTS:
        case CYP_AST_SHOW_TRANSACTIONS:
        case CYP_AST_CREATE_INDEX:
        case CYP_AST_DROP_INDEX:
        case CYP_AST_SHOW_INDEXES:
        case CYP_AST_SHOW_FUNCTIONS:
        case CYP_AST_SHOW_PROCEDURES:
        case CYP_AST_SHOW_SETTINGS:
        case CYP_AST_CREATE_DATABASE:
        case CYP_AST_DROP_DATABASE:
        case CYP_AST_SHOW_DATABASES:
        case CYP_AST_CREATE_PROCEDURE:
        case CYP_AST_DROP_PROCEDURE:
        case CYP_AST_ANALYZE_GRAPH:
        case CYP_AST_USE_GRAPH:
        case CYP_AST_LET:
        case CYP_AST_TERMINATE_TRANSACTIONS:
            return;
    }
}

/* ============================================================================
 * Rewriting and comparing expressions (cypher_ast.h)
 *
 * Each switch names every AST node kind and has no default
 * (scripts/check-expr-walk.sh), as cypher_ast_expr_children does.
 * ============================================================================ */
bool
cypher_ast_bound_has(const CypherAstBound *bound, const char *name)
{
    for (; bound != NULL; bound = bound->next)
        if (bound->name != NULL && name != NULL && strcmp(bound->name, name) == 0)
            return true;
    return false;
}

typedef struct RewriteWalk
{
    CypherAstRewriteFn fn;
    void       *arg;
} RewriteWalk;

static CypherAstNode *rewrite_node(CypherAstNode *expr, const RewriteWalk *w,
                                   const CypherAstBound *bound);

static void *
rewrite_copy(const void *node, Size size)
{
    void       *n = palloc(size);

    memcpy(n, node, size);
    return n;
}

/* The list rewritten into a new array, or false with the list untouched
 * when no item changed. */
static bool
rewrite_list(CypherAstList *list, const RewriteWalk *w,
             const CypherAstBound *bound)
{
    CypherAstNode **items = NULL;
    int         i;

    for (i = 0; i < list->count; i++)
    {
        CypherAstNode *n = rewrite_node(list->items[i], w, bound);

        if (n != list->items[i] && items == NULL)
        {
            items = palloc(list->count * sizeof(CypherAstNode *));
            memcpy(items, list->items, list->count * sizeof(CypherAstNode *));
        }
        if (items != NULL)
            items[i] = n;
    }
    if (items == NULL)
        return false;
    list->items = items;
    list->capacity = list->count;
    return true;
}

static CypherAstNode *
rewrite_node(CypherAstNode *expr, const RewriteWalk *w, const CypherAstBound *bound)
{
    CypherAstNode *r;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    if (expr == NULL)
        return NULL;
    r = w->fn(expr, bound, w->arg);
    if (r != expr)
        return r;

    switch (expr->tag)
    {
        case CYP_AST_PROP_ACCESS:
        {
            CypherAstPropAccess *n = (CypherAstPropAccess *) expr;
            CypherAstNode *e = rewrite_node(n->expr, w, bound);

            if (e == n->expr)
                return expr;
            n = rewrite_copy(n, sizeof(*n));
            n->expr = e;
            return (CypherAstNode *) n;
        }
        case CYP_AST_BINARY_OP:
        {
            CypherAstBinaryOp *n = (CypherAstBinaryOp *) expr;
            CypherAstNode *l = rewrite_node(n->left, w, bound);
            CypherAstNode *rt = rewrite_node(n->right, w, bound);

            if (l == n->left && rt == n->right)
                return expr;
            n = rewrite_copy(n, sizeof(*n));
            n->left = l;
            n->right = rt;
            /* New operands: whether each is row-invariant is decided again. */
            n->inv_classified = 0;
            n->left_inv_gen = 0;
            n->right_inv_gen = 0;
            return (CypherAstNode *) n;
        }
        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *n = (CypherAstUnaryOp *) expr;
            CypherAstNode *o = rewrite_node(n->operand, w, bound);

            if (o == n->operand)
                return expr;
            n = rewrite_copy(n, sizeof(*n));
            n->operand = o;
            return (CypherAstNode *) n;
        }
        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall copy = *(CypherAstFuncCall *) expr;

            if (!rewrite_list(&copy.args, w, bound))
                return expr;
            return (CypherAstNode *) rewrite_copy(&copy, sizeof(copy));
        }
        case CYP_AST_SUBSCRIPT:
        {
            CypherAstSubscript *n = (CypherAstSubscript *) expr;
            CypherAstNode *e = rewrite_node(n->expr, w, bound);
            CypherAstNode *i = rewrite_node(n->index, w, bound);

            if (e == n->expr && i == n->index)
                return expr;
            n = rewrite_copy(n, sizeof(*n));
            n->expr = e;
            n->index = i;
            return (CypherAstNode *) n;
        }
        case CYP_AST_SLICE:
        {
            CypherAstSlice *n = (CypherAstSlice *) expr;
            CypherAstNode *e = rewrite_node(n->expr, w, bound);
            CypherAstNode *s = rewrite_node(n->start, w, bound);
            CypherAstNode *t = rewrite_node(n->end, w, bound);

            if (e == n->expr && s == n->start && t == n->end)
                return expr;
            n = rewrite_copy(n, sizeof(*n));
            n->expr = e;
            n->start = s;
            n->end = t;
            return (CypherAstNode *) n;
        }
        case CYP_AST_LITERAL_LIST:
        {
            CypherAstLiteralList copy = *(CypherAstLiteralList *) expr;

            if (!rewrite_list(&copy.elements, w, bound))
                return expr;
            return (CypherAstNode *) rewrite_copy(&copy, sizeof(copy));
        }
        case CYP_AST_LITERAL_MAP:
        {
            CypherAstLiteralMap copy = *(CypherAstLiteralMap *) expr;

            if (!rewrite_list(&copy.entries, w, bound))
                return expr;
            return (CypherAstNode *) rewrite_copy(&copy, sizeof(copy));
        }
        case CYP_AST_MAP_ENTRY:
        {
            CypherAstMapEntry *n = (CypherAstMapEntry *) expr;
            CypherAstNode *v = rewrite_node(n->value, w, bound);

            if (v == n->value)
                return expr;
            n = rewrite_copy(n, sizeof(*n));
            n->value = v;
            return (CypherAstNode *) n;
        }
        case CYP_AST_MAP_PROJECTION:
        {
            CypherAstMapProjection copy = *(CypherAstMapProjection *) expr;
            CypherAstNode *src = rewrite_node(copy.source, w, bound);
            bool        changed = rewrite_list(&copy.entries, w, bound);

            if (src == copy.source && !changed)
                return expr;
            copy.source = src;
            return (CypherAstNode *) rewrite_copy(&copy, sizeof(copy));
        }
        case CYP_AST_CASE:
        {
            CypherAstCase copy = *(CypherAstCase *) expr;
            CypherAstNode *t = rewrite_node(copy.test_expr, w, bound);
            CypherAstNode *e = rewrite_node(copy.else_expr, w, bound);
            bool        changed = rewrite_list(&copy.whens, w, bound);

            if (t == copy.test_expr && e == copy.else_expr && !changed)
                return expr;
            copy.test_expr = t;
            copy.else_expr = e;
            return (CypherAstNode *) rewrite_copy(&copy, sizeof(copy));
        }
        case CYP_AST_CASE_WHEN:
        {
            CypherAstCaseWhen *n = (CypherAstCaseWhen *) expr;
            CypherAstNode *c = rewrite_node(n->when_expr, w, bound);
            CypherAstNode *t = rewrite_node(n->then_expr, w, bound);

            if (c == n->when_expr && t == n->then_expr)
                return expr;
            n = rewrite_copy(n, sizeof(*n));
            n->when_expr = c;
            n->then_expr = t;
            return (CypherAstNode *) n;
        }
        case CYP_AST_LIST_COMP:
        {
            CypherAstListComp *n = (CypherAstListComp *) expr;
            CypherAstBound inner = {n->variable, bound};
            CypherAstNode *l = rewrite_node(n->list_expr, w, bound);
            CypherAstNode *f = rewrite_node(n->where_expr, w, &inner);
            CypherAstNode *m = rewrite_node(n->map_expr, w, &inner);

            if (l == n->list_expr && f == n->where_expr && m == n->map_expr)
                return expr;
            n = rewrite_copy(n, sizeof(*n));
            n->list_expr = l;
            n->where_expr = f;
            n->map_expr = m;
            return (CypherAstNode *) n;
        }
        case CYP_AST_QUANTIFIED_EXPR:
        {
            CypherAstQuantifiedExpr *n = (CypherAstQuantifiedExpr *) expr;
            CypherAstBound inner = {n->variable, bound};
            CypherAstNode *l = rewrite_node(n->list_expr, w, bound);
            CypherAstNode *f = rewrite_node(n->where_expr, w, &inner);

            if (l == n->list_expr && f == n->where_expr)
                return expr;
            n = rewrite_copy(n, sizeof(*n));
            n->list_expr = l;
            n->where_expr = f;
            return (CypherAstNode *) n;
        }
        case CYP_AST_REDUCE:
        {
            CypherAstReduce *n = (CypherAstReduce *) expr;
            CypherAstBound acc = {n->accumulator, bound};
            CypherAstBound inner = {n->variable, &acc};
            CypherAstNode *i = rewrite_node(n->init_expr, w, bound);
            CypherAstNode *l = rewrite_node(n->list_expr, w, bound);
            CypherAstNode *e = rewrite_node(n->expr, w, &inner);

            if (i == n->init_expr && l == n->list_expr && e == n->expr)
                return expr;
            n = rewrite_copy(n, sizeof(*n));
            n->init_expr = i;
            n->list_expr = l;
            n->expr = e;
            return (CypherAstNode *) n;
        }
        case CYP_AST_ALLREDUCE:
        {
            CypherAstAllReduce *n = (CypherAstAllReduce *) expr;
            CypherAstBound acc = {n->accumulator, bound};
            CypherAstBound inner = {n->variable, &acc};
            CypherAstNode *i = rewrite_node(n->init_expr, w, bound);
            CypherAstNode *l = rewrite_node(n->list_expr, w, bound);
            CypherAstNode *e = rewrite_node(n->expr, w, &inner);
            CypherAstNode *p = rewrite_node(n->predicate, w, &inner);

            if (i == n->init_expr && l == n->list_expr && e == n->expr &&
                p == n->predicate)
                return expr;
            n = rewrite_copy(n, sizeof(*n));
            n->init_expr = i;
            n->list_expr = l;
            n->expr = e;
            n->predicate = p;
            return (CypherAstNode *) n;
        }
        case CYP_AST_LABEL_CHECK:
        {
            CypherAstLabelCheck *n = (CypherAstLabelCheck *) expr;
            CypherAstNode *e = rewrite_node(n->expr, w, bound);

            if (e == n->expr)
                return expr;
            n = rewrite_copy(n, sizeof(*n));
            n->expr = e;
            return (CypherAstNode *) n;
        }
        case CYP_AST_TYPE_CAST:
        {
            CypherAstTypeCast *n = (CypherAstTypeCast *) expr;
            CypherAstNode *e = rewrite_node(n->expr, w, bound);

            if (e == n->expr)
                return expr;
            n = rewrite_copy(n, sizeof(*n));
            n->expr = e;
            return (CypherAstNode *) n;
        }

        /* Leaves. */
        case CYP_AST_IDENT:
        case CYP_AST_LITERAL_INT:
        case CYP_AST_LITERAL_FLOAT:
        case CYP_AST_LITERAL_STRING:
        case CYP_AST_LITERAL_BOOL:
        case CYP_AST_LITERAL_NULL:
        case CYP_AST_PARAM:
        case CYP_AST_COMPARISON:
            return expr;

        /* A body with a scope of its own: fn alone answers for it. */
        case CYP_AST_PATTERN_COMP:
        case CYP_AST_EXISTS_SUBQUERY:
        case CYP_AST_COUNT_SUBQUERY:
        case CYP_AST_COLLECT_SUBQUERY:
            return expr;

        /* Not expressions. */
        case CYP_AST_QUERY:
        case CYP_AST_SINGLE_QUERY:
        case CYP_AST_MATCH:
        case CYP_AST_RETURN:
        case CYP_AST_FINISH:
        case CYP_AST_WHEN_ELSE:
        case CYP_AST_WITH:
        case CYP_AST_CREATE:
        case CYP_AST_MERGE:
        case CYP_AST_DELETE:
        case CYP_AST_SET:
        case CYP_AST_REMOVE:
        case CYP_AST_UNWIND:
        case CYP_AST_LOAD_CSV:
        case CYP_AST_LOAD_JSONL:
        case CYP_AST_PATTERN:
        case CYP_AST_PATTERN_PATH:
        case CYP_AST_NODE_PATTERN:
        case CYP_AST_REL_PATTERN:
        case CYP_AST_CALL_SUBQUERY:
        case CYP_AST_CALL:
        case CYP_AST_RETURN_ITEM:
        case CYP_AST_SORT_ITEM:
        case CYP_AST_SET_PROPERTY:
        case CYP_AST_SET_LABELS:
        case CYP_AST_REMOVE_PROPERTY:
        case CYP_AST_REMOVE_LABELS:
        case CYP_AST_FOREACH:
        case CYP_AST_CREATE_CONSTRAINT:
        case CYP_AST_DROP_CONSTRAINT:
        case CYP_AST_SHOW_CONSTRAINTS:
        case CYP_AST_SHOW_TRANSACTIONS:
        case CYP_AST_CREATE_INDEX:
        case CYP_AST_DROP_INDEX:
        case CYP_AST_SHOW_INDEXES:
        case CYP_AST_SHOW_FUNCTIONS:
        case CYP_AST_SHOW_PROCEDURES:
        case CYP_AST_SHOW_SETTINGS:
        case CYP_AST_CREATE_DATABASE:
        case CYP_AST_DROP_DATABASE:
        case CYP_AST_SHOW_DATABASES:
        case CYP_AST_CREATE_PROCEDURE:
        case CYP_AST_DROP_PROCEDURE:
        case CYP_AST_ANALYZE_GRAPH:
        case CYP_AST_USE_GRAPH:
        case CYP_AST_LET:
        case CYP_AST_TERMINATE_TRANSACTIONS:
            return expr;
    }
    return expr;
}

CypherAstNode *
cypher_ast_expr_rewrite(CypherAstNode *expr, CypherAstRewriteFn fn, void *arg,
                        const CypherAstBound *bound)
{
    RewriteWalk w;

    w.fn = fn;
    w.arg = arg;
    return rewrite_node(expr, &w, bound);
}

static bool
str_equal(const char *a, const char *b)
{
    if (a == NULL || b == NULL)
        return a == b;
    return strcmp(a, b) == 0;
}

static bool
expr_list_equal(const CypherAstList *a, const CypherAstList *b)
{
    int         i;

    if (a->count != b->count)
        return false;
    for (i = 0; i < a->count; i++)
        if (!cypher_ast_expr_equal(a->items[i], b->items[i]))
            return false;
    return true;
}

static bool
names_equal(char **a, int na, char **b, int nb)
{
    int         i;

    if (na != nb)
        return false;
    for (i = 0; i < na; i++)
        if (!str_equal(a[i], b[i]))
            return false;
    return true;
}

bool
cypher_ast_expr_equal(const CypherAstNode *a, const CypherAstNode *b)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    if (a == b)
        return true;
    if (a == NULL || b == NULL || a->tag != b->tag)
        return false;

    switch (a->tag)
    {
        case CYP_AST_IDENT:
            return str_equal(((const CypherAstIdent *) a)->name,
                             ((const CypherAstIdent *) b)->name);
        case CYP_AST_LITERAL_INT:
            return ((const CypherAstLiteralInt *) a)->value ==
                ((const CypherAstLiteralInt *) b)->value;
        case CYP_AST_LITERAL_FLOAT:
        {
            const CypherAstLiteralFloat *x = (const CypherAstLiteralFloat *) a;
            const CypherAstLiteralFloat *y = (const CypherAstLiteralFloat *) b;

            /* An integer literal past int64 is told apart by its text. */
            if (x->int_overflow || y->int_overflow)
                return x->int_overflow == y->int_overflow &&
                    x->source_len == y->source_len &&
                    memcmp(x->source_text, y->source_text, x->source_len) == 0;
            return memcmp(&x->value, &y->value, sizeof(double)) == 0;
        }
        case CYP_AST_LITERAL_STRING:
            return str_equal(((const CypherAstLiteralString *) a)->value,
                             ((const CypherAstLiteralString *) b)->value);
        case CYP_AST_LITERAL_BOOL:
            return ((const CypherAstLiteralBool *) a)->value ==
                ((const CypherAstLiteralBool *) b)->value;
        case CYP_AST_LITERAL_NULL:
            return true;
        case CYP_AST_PARAM:
            return str_equal(((const CypherAstParam *) a)->name,
                             ((const CypherAstParam *) b)->name);
        case CYP_AST_PROP_ACCESS:
        {
            const CypherAstPropAccess *x = (const CypherAstPropAccess *) a;
            const CypherAstPropAccess *y = (const CypherAstPropAccess *) b;

            return str_equal(x->prop_name, y->prop_name) &&
                cypher_ast_expr_equal(x->expr, y->expr);
        }
        case CYP_AST_BINARY_OP:
        {
            const CypherAstBinaryOp *x = (const CypherAstBinaryOp *) a;
            const CypherAstBinaryOp *y = (const CypherAstBinaryOp *) b;

            return x->op == y->op && cypher_ast_expr_equal(x->left, y->left) &&
                cypher_ast_expr_equal(x->right, y->right);
        }
        case CYP_AST_UNARY_OP:
        {
            const CypherAstUnaryOp *x = (const CypherAstUnaryOp *) a;
            const CypherAstUnaryOp *y = (const CypherAstUnaryOp *) b;

            return x->op == y->op && str_equal(x->type_name, y->type_name) &&
                cypher_ast_expr_equal(x->operand, y->operand);
        }
        case CYP_AST_FUNC_CALL:
        {
            const CypherAstFuncCall *x = (const CypherAstFuncCall *) a;
            const CypherAstFuncCall *y = (const CypherAstFuncCall *) b;

            return str_equal(x->func_name, y->func_name) &&
                x->distinct == y->distinct && expr_list_equal(&x->args, &y->args);
        }
        case CYP_AST_SUBSCRIPT:
        {
            const CypherAstSubscript *x = (const CypherAstSubscript *) a;
            const CypherAstSubscript *y = (const CypherAstSubscript *) b;

            return cypher_ast_expr_equal(x->expr, y->expr) &&
                cypher_ast_expr_equal(x->index, y->index);
        }
        case CYP_AST_SLICE:
        {
            const CypherAstSlice *x = (const CypherAstSlice *) a;
            const CypherAstSlice *y = (const CypherAstSlice *) b;

            return cypher_ast_expr_equal(x->expr, y->expr) &&
                cypher_ast_expr_equal(x->start, y->start) &&
                cypher_ast_expr_equal(x->end, y->end);
        }
        case CYP_AST_LITERAL_LIST:
            return expr_list_equal(&((const CypherAstLiteralList *) a)->elements,
                                   &((const CypherAstLiteralList *) b)->elements);
        case CYP_AST_LITERAL_MAP:
            return expr_list_equal(&((const CypherAstLiteralMap *) a)->entries,
                                   &((const CypherAstLiteralMap *) b)->entries);
        case CYP_AST_MAP_ENTRY:
        {
            const CypherAstMapEntry *x = (const CypherAstMapEntry *) a;
            const CypherAstMapEntry *y = (const CypherAstMapEntry *) b;

            return x->is_spread == y->is_spread && str_equal(x->key, y->key) &&
                cypher_ast_expr_equal(x->value, y->value);
        }
        case CYP_AST_MAP_PROJECTION:
        {
            const CypherAstMapProjection *x = (const CypherAstMapProjection *) a;
            const CypherAstMapProjection *y = (const CypherAstMapProjection *) b;

            return cypher_ast_expr_equal(x->source, y->source) &&
                expr_list_equal(&x->entries, &y->entries);
        }
        case CYP_AST_CASE:
        {
            const CypherAstCase *x = (const CypherAstCase *) a;
            const CypherAstCase *y = (const CypherAstCase *) b;

            return cypher_ast_expr_equal(x->test_expr, y->test_expr) &&
                expr_list_equal(&x->whens, &y->whens) &&
                cypher_ast_expr_equal(x->else_expr, y->else_expr);
        }
        case CYP_AST_CASE_WHEN:
        {
            const CypherAstCaseWhen *x = (const CypherAstCaseWhen *) a;
            const CypherAstCaseWhen *y = (const CypherAstCaseWhen *) b;

            return cypher_ast_expr_equal(x->when_expr, y->when_expr) &&
                cypher_ast_expr_equal(x->then_expr, y->then_expr);
        }
        case CYP_AST_LIST_COMP:
        {
            const CypherAstListComp *x = (const CypherAstListComp *) a;
            const CypherAstListComp *y = (const CypherAstListComp *) b;

            return str_equal(x->variable, y->variable) &&
                cypher_ast_expr_equal(x->list_expr, y->list_expr) &&
                cypher_ast_expr_equal(x->where_expr, y->where_expr) &&
                cypher_ast_expr_equal(x->map_expr, y->map_expr);
        }
        case CYP_AST_QUANTIFIED_EXPR:
        {
            const CypherAstQuantifiedExpr *x = (const CypherAstQuantifiedExpr *) a;
            const CypherAstQuantifiedExpr *y = (const CypherAstQuantifiedExpr *) b;

            return str_equal(x->quantifier, y->quantifier) &&
                str_equal(x->variable, y->variable) &&
                x->from_pattern == y->from_pattern &&
                cypher_ast_expr_equal(x->list_expr, y->list_expr) &&
                cypher_ast_expr_equal(x->where_expr, y->where_expr);
        }
        case CYP_AST_REDUCE:
        {
            const CypherAstReduce *x = (const CypherAstReduce *) a;
            const CypherAstReduce *y = (const CypherAstReduce *) b;

            return str_equal(x->accumulator, y->accumulator) &&
                str_equal(x->variable, y->variable) &&
                cypher_ast_expr_equal(x->init_expr, y->init_expr) &&
                cypher_ast_expr_equal(x->list_expr, y->list_expr) &&
                cypher_ast_expr_equal(x->expr, y->expr);
        }
        case CYP_AST_ALLREDUCE:
        {
            const CypherAstAllReduce *x = (const CypherAstAllReduce *) a;
            const CypherAstAllReduce *y = (const CypherAstAllReduce *) b;

            return str_equal(x->accumulator, y->accumulator) &&
                str_equal(x->variable, y->variable) &&
                cypher_ast_expr_equal(x->init_expr, y->init_expr) &&
                cypher_ast_expr_equal(x->list_expr, y->list_expr) &&
                cypher_ast_expr_equal(x->expr, y->expr) &&
                cypher_ast_expr_equal(x->predicate, y->predicate);
        }
        case CYP_AST_LABEL_CHECK:
        {
            const CypherAstLabelCheck *x = (const CypherAstLabelCheck *) a;
            const CypherAstLabelCheck *y = (const CypherAstLabelCheck *) b;

            return str_equal(x->label, y->label) &&
                names_equal(x->or_labels, x->or_label_count,
                            y->or_labels, y->or_label_count) &&
                names_equal(x->and_labels, x->and_label_count,
                            y->and_labels, y->and_label_count) &&
                cypher_ast_expr_equal(x->expr, y->expr);
        }
        case CYP_AST_TYPE_CAST:
        {
            const CypherAstTypeCast *x = (const CypherAstTypeCast *) a;
            const CypherAstTypeCast *y = (const CypherAstTypeCast *) b;

            return str_equal(x->target_type, y->target_type) &&
                cypher_ast_expr_equal(x->expr, y->expr);
        }

        /* A body of clauses or a pattern: compared by its fingerprint,
         * which describes the whole body with its names and literals.
         * Where the two sit under different binders, the callers do not
         * match them (cypher_ast_expr_reads_any). */
        case CYP_AST_PATTERN_COMP:
        case CYP_AST_EXISTS_SUBQUERY:
        case CYP_AST_COUNT_SUBQUERY:
        case CYP_AST_COLLECT_SUBQUERY:
            return cypher_ast_fingerprint_equal((CypherAstNode *) a,
                                                (CypherAstNode *) b);
        case CYP_AST_COMPARISON:
            return false;

        /* Not expressions. */
        case CYP_AST_QUERY:
        case CYP_AST_SINGLE_QUERY:
        case CYP_AST_MATCH:
        case CYP_AST_RETURN:
        case CYP_AST_FINISH:
        case CYP_AST_WHEN_ELSE:
        case CYP_AST_WITH:
        case CYP_AST_CREATE:
        case CYP_AST_MERGE:
        case CYP_AST_DELETE:
        case CYP_AST_SET:
        case CYP_AST_REMOVE:
        case CYP_AST_UNWIND:
        case CYP_AST_LOAD_CSV:
        case CYP_AST_LOAD_JSONL:
        case CYP_AST_PATTERN:
        case CYP_AST_PATTERN_PATH:
        case CYP_AST_NODE_PATTERN:
        case CYP_AST_REL_PATTERN:
        case CYP_AST_CALL_SUBQUERY:
        case CYP_AST_CALL:
        case CYP_AST_RETURN_ITEM:
        case CYP_AST_SORT_ITEM:
        case CYP_AST_SET_PROPERTY:
        case CYP_AST_SET_LABELS:
        case CYP_AST_REMOVE_PROPERTY:
        case CYP_AST_REMOVE_LABELS:
        case CYP_AST_FOREACH:
        case CYP_AST_CREATE_CONSTRAINT:
        case CYP_AST_DROP_CONSTRAINT:
        case CYP_AST_SHOW_CONSTRAINTS:
        case CYP_AST_SHOW_TRANSACTIONS:
        case CYP_AST_CREATE_INDEX:
        case CYP_AST_DROP_INDEX:
        case CYP_AST_SHOW_INDEXES:
        case CYP_AST_SHOW_FUNCTIONS:
        case CYP_AST_SHOW_PROCEDURES:
        case CYP_AST_SHOW_SETTINGS:
        case CYP_AST_CREATE_DATABASE:
        case CYP_AST_DROP_DATABASE:
        case CYP_AST_SHOW_DATABASES:
        case CYP_AST_CREATE_PROCEDURE:
        case CYP_AST_DROP_PROCEDURE:
        case CYP_AST_ANALYZE_GRAPH:
        case CYP_AST_USE_GRAPH:
        case CYP_AST_LET:
        case CYP_AST_TERMINATE_TRANSACTIONS:
            return false;
    }
    return false;
}

typedef struct ReadsAny
{
    const CypherAstBound *names;
    bool        found;
} ReadsAny;

static void reads_any_node(CypherAstNode *expr, ReadsAny *ra);

static void
reads_any_child(CypherAstNode *child, char **bound, int nbound, void *arg)
{
    (void) bound;
    (void) nbound;
    reads_any_node(child, (ReadsAny *) arg);
}

static bool
scope_reads_any(char **scope_names, int count, bool recorded,
                const CypherAstBound *names)
{
    int         i;

    if (!recorded)
        return true;
    for (i = 0; i < count; i++)
        if (cypher_ast_bound_has(names, scope_names[i]))
            return true;
    return false;
}

/* A name a nested comprehension binds again still counts as read: the
 * answer only errs towards yes. */
static void
reads_any_node(CypherAstNode *expr, ReadsAny *ra)
{
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();
    if (expr == NULL || ra->found)
        return;
    switch (expr->tag)
    {
        case CYP_AST_IDENT:
            if (cypher_ast_bound_has(ra->names, ((CypherAstIdent *) expr)->name))
                ra->found = true;
            return;
        case CYP_AST_EXISTS_SUBQUERY:
        case CYP_AST_COUNT_SUBQUERY:
        {
            CypherAstExistsSubquery *es = (CypherAstExistsSubquery *) expr;

            if (scope_reads_any(es->scope_names, es->scope_name_count,
                                es->scope_recorded, ra->names))
                ra->found = true;
            return;
        }
        case CYP_AST_COLLECT_SUBQUERY:
        {
            CypherAstCollectSubquery *cs = (CypherAstCollectSubquery *) expr;

            if (scope_reads_any(cs->scope_names, cs->scope_name_count,
                                cs->scope_recorded, ra->names))
                ra->found = true;
            return;
        }
        case CYP_AST_PATTERN_COMP:
        {
            CypherAstPatternComp *pc = (CypherAstPatternComp *) expr;

            if (scope_reads_any(pc->scope_names, pc->scope_name_count,
                                pc->scope_recorded, ra->names))
                ra->found = true;
            return;
        }
        default:
            cypher_ast_expr_children(expr, reads_any_child, ra);
            return;
    }
}

bool
cypher_ast_expr_reads_any(CypherAstNode *expr, const CypherAstBound *names)
{
    ReadsAny    ra;

    if (names == NULL)
        return false;
    ra.names = names;
    ra.found = false;
    reads_any_node(expr, &ra);
    return ra.found;
}

typedef struct ItemsToAliases
{
    CypherAstReturn *w;
    bool        idents;
} ItemsToAliases;

static CypherAstNode *
items_to_aliases_fn(CypherAstNode *node, const CypherAstBound *bound, void *arg)
{
    ItemsToAliases *c = (ItemsToAliases *) arg;
    int         i;

    if (!c->idents && (node->tag == CYP_AST_IDENT || node->tag == CYP_AST_PARAM))
        return node;
    if (cypher_ast_expr_reads_any(node, bound))
        return node;
    for (i = 0; i < c->w->items.count; i++)
    {
        CypherAstReturnItem *ri = (CypherAstReturnItem *) c->w->items.items[i];

        if (ri->alias != NULL && ri->expr != NULL && ri->expr != node &&
            cypher_ast_expr_equal(node, ri->expr))
        {
            CypherAstIdent *id = MAKE_AST(CypherAstIdent, CYP_AST_IDENT,
                                          node->line, node->column);

            id->name = pstrdup(ri->alias);
            return (CypherAstNode *) id;
        }
    }
    return node;
}

CypherAstNode *
cypher_ast_items_to_aliases(CypherAstNode *expr, CypherAstReturn *w, bool idents)
{
    ItemsToAliases c;

    if (expr == NULL || w == NULL)
        return expr;
    c.w = w;
    c.idents = idents;
    return cypher_ast_expr_rewrite(expr, items_to_aliases_fn, &c, NULL);
}

static void
aggregate_child(CypherAstNode *child, char **bound, int nbound, void *arg)
{
    bool       *found = (bool *) arg;

    (void) bound;
    (void) nbound;
    if (!*found && expr_is_aggregate(child))
        *found = true;
}

/* An aggregate call, or an expression with one anywhere in its tree. */
bool
expr_is_aggregate(CypherAstNode *expr)
{
    bool        found = false;

    if (expr == NULL)
        return false;
    if (expr->tag == CYP_AST_FUNC_CALL &&
        is_agg_func_name(((CypherAstFuncCall *) expr)->func_name))
        return true;
    cypher_ast_expr_children(expr, aggregate_child, &found);
    return found;
}

/*
 * The implicit grouping check.  In a projection with an aggregate, an item
 * that holds one may reference, outside its aggregate calls, only grouping
 * keys: a variable (or a property of one) that another item projects on its
 * own.  Anything else would group by a key nobody asked for, and Neo4j
 * refuses it with AmbiguousAggregationExpression (Return6 [20], With6 [8]).
 * The walk is the shared one: every kind of expression is looked through,
 * the names a comprehension or reduce binds are its own, and a subquery's
 * body is not looked into.
 */
typedef struct BoundNames
{
    char      **names;
    int         count;
    const struct BoundNames *up;
} BoundNames;

typedef struct GroupingScan
{
    CypherAstList *items;       /* the projection's items */
    int         self;           /* the item being checked */
    const BoundNames *bound;    /* names bound inside the item */
    const char *offender;       /* the first non-grouping reference */
} GroupingScan;

static bool
name_is_bound(const BoundNames *b, const char *name)
{
    for (; b != NULL; b = b->up)
    {
        int         i;

        for (i = 0; i < b->count; i++)
            if (b->names[i] != NULL && strcmp(b->names[i], name) == 0)
                return true;
    }
    return false;
}

/*
 * True when a SKIP or LIMIT count reads anything of a row: a variable, or a
 * subquery or pattern, whatever it is nested in.  Neo4j refuses them all, so that
 * the count is known before the first row.  Here a variable's slot may hold
 * something else by then, and the count would be whatever it holds.
 */
typedef struct CountScan
{
    const BoundNames *bound;
    bool        reads_row;
} CountScan;

static void
count_scan_child(CypherAstNode *child, char **bound, int nbound, void *arg)
{
    CountScan  *scan = (CountScan *) arg;
    BoundNames  inner = {bound, nbound, scan->bound};
    CountScan   deeper = {&inner, false};

    if (child == NULL || scan->reads_row)
        return;
    switch (child->tag)
    {
        case CYP_AST_IDENT:
            if (!name_is_bound(&inner, ((CypherAstIdent *) child)->name))
                scan->reads_row = true;
            return;
        case CYP_AST_EXISTS_SUBQUERY:
        case CYP_AST_COUNT_SUBQUERY:
        case CYP_AST_COLLECT_SUBQUERY:
        case CYP_AST_PATTERN_COMP:
        case CYP_AST_PATTERN:
        case CYP_AST_PATTERN_PATH:
            scan->reads_row = true;
            return;
        default:
            break;
    }
    cypher_ast_expr_children(child, count_scan_child, &deeper);
    scan->reads_row = deeper.reads_row;
}

static bool
count_reads_row(CypherAstNode *expr)
{
    CountScan   scan = {NULL, false};

    count_scan_child(expr, NULL, 0, &scan);
    return scan.reads_row;
}

/* hn (with prop_name, the outermost property read from it, if any) is a
 * grouping key: another item projects it, as an alias, the bare variable,
 * or the same property of it. */
static bool
is_grouping_key(CypherAstList *items, int self, const char *hn,
                const char *prop_name)
{
    int         pj;

    for (pj = 0; pj < items->count; pj++)
    {
        CypherAstReturnItem *ri2 = (CypherAstReturnItem *) items->items[pj];

        if (pj == self)
            continue;
        if (ri2->alias && strcmp(ri2->alias, hn) == 0)
            return true;
        if (ri2->expr && ri2->expr->tag == CYP_AST_IDENT &&
            strcmp(((CypherAstIdent *) ri2->expr)->name, hn) == 0)
            return true;
        if (prop_name && ri2->expr && ri2->expr->tag == CYP_AST_PROP_ACCESS)
        {
            CypherAstPropAccess *rpa = (CypherAstPropAccess *) ri2->expr;

            if (rpa->prop_name && strcmp(rpa->prop_name, prop_name) == 0 &&
                rpa->expr && rpa->expr->tag == CYP_AST_IDENT &&
                strcmp(((CypherAstIdent *) rpa->expr)->name, hn) == 0)
                return true;
        }
    }
    return false;
}

static void grouping_scan(CypherAstNode *e, GroupingScan *s);

static void
grouping_child(CypherAstNode *child, char **bound, int nbound, void *arg)
{
    GroupingScan *s = (GroupingScan *) arg;
    BoundNames  frame;
    const BoundNames *saved = s->bound;

    if (nbound > 0)
    {
        frame.names = bound;
        frame.count = nbound;
        frame.up = s->bound;
        s->bound = &frame;
    }
    grouping_scan(child, s);
    s->bound = saved;
}

static void
grouping_scan(CypherAstNode *e, GroupingScan *s)
{
    if (e == NULL || s->offender != NULL)
        return;
    if (e->tag == CYP_AST_FUNC_CALL &&
        is_agg_func_name(((CypherAstFuncCall *) e)->func_name))
        return;                 /* inside an aggregate: aggregated */
    if (e->tag == CYP_AST_IDENT || e->tag == CYP_AST_PROP_ACCESS)
    {
        const char *prop_name = NULL;
        CypherAstNode *probe = e;

        if (probe->tag == CYP_AST_PROP_ACCESS)
            prop_name = ((CypherAstPropAccess *) probe)->prop_name;
        while (probe && probe->tag == CYP_AST_PROP_ACCESS)
            probe = ((CypherAstPropAccess *) probe)->expr;
        if (probe && probe->tag == CYP_AST_IDENT)
        {
            const char *hn = ((CypherAstIdent *) probe)->name;

            if (!name_is_bound(s->bound, hn) &&
                !is_grouping_key(s->items, s->self, hn, prop_name))
                s->offender = hn;
            return;
        }
    }
    cypher_ast_expr_children(e, grouping_child, s);
}

/* False (with the error raised through the analyzer) when an item of the
 * aggregating projection items references a non-grouping variable outside
 * its aggregates. */
static bool
check_implicit_grouping(CypherAnalyzer *a, CypherAstList *items)
{
    int         j;

    for (j = 0; j < items->count; j++)
    {
        CypherAstReturnItem *ri = (CypherAstReturnItem *) items->items[j];
        GroupingScan s;

        if (!ri->expr || !expr_is_aggregate(ri->expr))
            continue;
        s.items = items;
        s.self = j;
        s.bound = NULL;
        s.offender = NULL;
        grouping_scan(ri->expr, &s);
        if (s.offender != NULL)
        {
            analyzer_errorf(a, ri->expr->line, ri->expr->column,
                            "SyntaxError: AmbiguousAggregationExpression — "
                            "variable '%s' used outside an aggregate must be "
                            "projected as an explicit group key",
                            s.offender);
            return false;
        }
    }
    return true;
}

/* ============================================================================
 * Clause Analysis
 * ============================================================================ */

static void
analyze_match(CypherAnalyzer *a, CypherAstMatch *m)
{
    bool saved_allow = a->allow_scalar_graph_rebind;

    /* RelationshipUniquenessViolation: the same relationship variable
     * may not appear twice in a single MATCH pattern.  A rel-pattern
     * variable is "fresh" — there is no syntactic way to refer to a
     * pre-bound rel inside a pattern, so a duplicate name in one
     * MATCH always asks for two distinct edges to be one edge, which
     * Cypher forbids (Match3 [29]). */
    if (m->pattern != NULL && m->pattern->tag == CYP_AST_PATTERN)
    {
        CypherAstPattern *pat = (CypherAstPattern *) m->pattern;
        const char *seen[64];
        int seen_count = 0;
        int pi, ei, si;
        for (pi = 0; pi < pat->paths.count && seen_count < 64; pi++)
        {
            CypherAstPatternPath *pp;
            if (pat->paths.items[pi]->tag != CYP_AST_PATTERN_PATH)
                continue;
            pp = (CypherAstPatternPath *) pat->paths.items[pi];
            for (ei = 0; ei < pp->elements.count && seen_count < 64; ei++)
            {
                CypherAstNode *el = pp->elements.items[ei];
                CypherAstRelPattern *rp;
                if (el->tag != CYP_AST_REL_PATTERN)
                    continue;
                rp = (CypherAstRelPattern *) el;
                if (rp->variable == NULL)
                    continue;
                /* If the variable was already bound *outside* this
                 * MATCH (existing in scope), it is not flagged — that's
                 * intentional re-use of a known edge.  Only flag
                 * duplicates that originate in this pattern. */
                if (cypher_var_table_lookup(&a->vars, rp->variable) >= 0)
                    continue;
                for (si = 0; si < seen_count; si++)
                {
                    if (strcmp(seen[si], rp->variable) == 0)
                    {
                        analyzer_errorf(a, el->line, el->column,
                            "SyntaxError: RelationshipUniquenessViolation — "
                            "relationship variable '%s' appears more than "
                            "once in the same MATCH pattern",
                            rp->variable);
                        return;
                    }
                }
                seen[seen_count++] = rp->variable;
            }
        }
    }

    /* OPTIONAL MATCH tolerates a pre-existing SCALAR-bound name being
     * used in a node/rel/path position — the binding behaves like a
     * reference (matching by id) and a null prebinding makes the whole
     * pattern null.  Plain MATCH retains the strict VariableTypeConflict
     * rule (Cypher SyntaxError per spec). */
    if (m->optional)
        a->allow_scalar_graph_rebind = true;

    analyze_pattern(a, m->pattern);
    a->allow_scalar_graph_rebind = saved_allow;
    if (a->had_error)
        return;

    if (m->where)
    {
        if (expr_is_aggregate(m->where))
        {
            analyzer_error(a,
                           "SyntaxError: InvalidAggregation — "
                           "WHERE cannot contain an aggregate "
                           "(use WITH to project the aggregate "
                           "first, then filter)",
                           m->where->line, m->where->column);
            return;
        }
        /* A bare bound-variable as WHERE root (e.g. `WHERE (n)` after
         * the parser collapses it to an IDENT) is not a valid boolean
         * predicate.  Cypher treats this as a "self-pattern" and the
         * spec requires SyntaxError InvalidArgumentType (Pattern1
         * [11]). */
        if (m->where->tag == CYP_AST_IDENT)
        {
            CypherAstIdent *id = (CypherAstIdent *) m->where;
            int slot = cypher_var_table_lookup(&a->vars, id->name);
            if (slot >= 0 &&
                (a->vars.entries[slot].kind == CYP_VAR_NODE ||
                 a->vars.entries[slot].kind == CYP_VAR_EDGE ||
                 a->vars.entries[slot].kind == CYP_VAR_PATH))
            {
                analyzer_errorf(a, m->where->line, m->where->column,
                    "SyntaxError: InvalidArgumentType — a bare "
                    "bound-%s reference '(%s)' is not a valid WHERE "
                    "predicate",
                    a->vars.entries[slot].kind == CYP_VAR_NODE ? "node" :
                    a->vars.entries[slot].kind == CYP_VAR_EDGE ?
                        "relationship" : "path",
                    id->name);
                return;
            }
        }
        analyze_expr(a, m->where);
    }
}

static int
star_name_cmp(const void *x, const void *y)
{
    return strcmp(*(const char *const *) x, *(const char *const *) y);
}

/*
 * `*` followed by items (WITH *, x AS y / RETURN *, x AS y): the star
 * becomes the names in scope, sorted by name, ahead of the items, as
 * Neo4j projects them.  A name an item answers under is left to the item,
 * which takes its place (RETURN *, 2 AS a gives a = 2).  The tree is
 * rewritten in its own memory, once: what follows reads ordinary items,
 * and a subquery's body analyzed again per row finds them already there.
 * A star alone stays a star (its names are the planner's, with the hidden
 * ones listed by star_hidden).
 */
static void
expand_star_items(CypherAnalyzer *a, CypherAstReturn *r)
{
    MemoryContext tree_cxt;
    MemoryContext old;
    CypherAstList items;
    char      **names;
    int         n = 0;
    int         i;
    int         j;

    if (!r->return_star || r->items.count == 0)
        return;
    tree_cxt = GetMemoryChunkContext(r);
    old = MemoryContextSwitchTo(tree_cxt);
    names = palloc(Max(a->vars.count, 1) * sizeof(char *));
    for (i = 0; i < a->vars.count; i++)
    {
        const char *nm = a->vars.entries[i].name;
        bool        taken = false;

        if (nm == NULL || nm[0] == '\0' ||
            name_list_has(&a->scope_hidden, nm) ||
            strncmp(nm, "_anon_", 6) == 0 || strncmp(nm, "__", 2) == 0)
            continue;
        for (j = 0; j < r->items.count && !taken; j++)
        {
            char       *col = cypher_return_item_column(
                (CypherAstReturnItem *) r->items.items[j], false);

            taken = (col != NULL && strcmp(col, nm) == 0);
        }
        for (j = 0; j < n && !taken; j++)
            taken = (strcmp(names[j], nm) == 0);
        if (!taken)
            names[n++] = pstrdup(nm);
    }
    qsort(names, n, sizeof(char *), star_name_cmp);
    cypher_ast_list_init(&items);
    for (i = 0; i < n; i++)
    {
        CypherAstIdent *id = MAKE_AST(CypherAstIdent, CYP_AST_IDENT,
                                      r->base.line, r->base.column);
        CypherAstReturnItem *ri = MAKE_AST(CypherAstReturnItem,
                                           CYP_AST_RETURN_ITEM,
                                           r->base.line, r->base.column);

        id->name = names[i];
        ri->expr = (CypherAstNode *) id;
        ri->alias = NULL;
        cypher_ast_list_append(&items, (CypherAstNode *) ri);
    }
    for (i = 0; i < r->items.count; i++)
        cypher_ast_list_append(&items, r->items.items[i]);
    r->items = items;
    r->return_star = false;
    MemoryContextSwitchTo(old);
}

/*
 * After RETURN DISTINCT only the projected items are in scope, so an ORDER
 * BY key rooted in any other variable is UndefinedVariable with a message
 * saying why.  analyze_return runs it before the keys are analysed, so
 * this message, not the general "not defined", names the cause.
 */
static void
check_distinct_sort_scope(CypherAnalyzer *a, CypherAstReturn *r)
{
    /* DISTINCT scope check: after RETURN DISTINCT, only projected items
     * are in scope.  ORDER BY referencing a variable not in projection
     * (e.g. RETURN DISTINCT a.name ORDER BY a.age) is
     * SyntaxError:UndefinedVariable (ReturnOrderBy2 [13]).
     *
     * The check has three rules per openCypher spec:
     *   (a) ORDER BY expr that's structurally identical to a projected
     *       expression is allowed (e.g. RETURN DISTINCT b.name ORDER BY b.name).
     *   (b) ORDER BY ident that matches a projection alias is allowed
     *       (RETURN DISTINCT a.foo AS x ORDER BY x).
     *   (c) ORDER BY rooted in a variable that's projected as a whole
     *       (RETURN DISTINCT n ORDER BY n.age) is allowed.
     * Otherwise the root var must equal a projection alias. */
    if (r->distinct && r->sort_items.count > 0)
    {
        int si_idx;
        for (si_idx = 0; si_idx < r->sort_items.count; si_idx++)
        {
            CypherAstSortItem *si =
                (CypherAstSortItem *) r->sort_items.items[si_idx];
            CypherAstNode *probe;
            const char *root_var;

            if (si->expr == NULL)
                continue;

            /* (a) Structural match against any projected expression.
             * Handles the common shapes: bare IDENT (x) and PROP_ACCESS
             * (x.foo, x.foo.bar).  More exotic projections (function
             * calls, list comprehensions) fall through to the root-var
             * check below — that's lossy but conservative. */
            {
                bool struct_match = false;
                int pj;
                for (pj = 0; pj < r->items.count; pj++)
                {
                    CypherAstReturnItem *ri =
                        (CypherAstReturnItem *) r->items.items[pj];
                    CypherAstNode *a_e = si->expr;
                    CypherAstNode *b_e = ri ? ri->expr : NULL;
                    if (a_e == NULL || b_e == NULL)
                        continue;
                    /* Walk both expressions in parallel for PROP_ACCESS
                     * chains, then check the IDENT leaves match. */
                    while (a_e && b_e &&
                           a_e->tag == CYP_AST_PROP_ACCESS &&
                           b_e->tag == CYP_AST_PROP_ACCESS)
                    {
                        const char *a_pn =
                            ((CypherAstPropAccess *) a_e)->prop_name;
                        const char *b_pn =
                            ((CypherAstPropAccess *) b_e)->prop_name;
                        if (a_pn == NULL || b_pn == NULL ||
                            strcmp(a_pn, b_pn) != 0)
                            break;
                        a_e = ((CypherAstPropAccess *) a_e)->expr;
                        b_e = ((CypherAstPropAccess *) b_e)->expr;
                    }
                    if (a_e && b_e &&
                        a_e->tag == CYP_AST_IDENT &&
                        b_e->tag == CYP_AST_IDENT)
                    {
                        const char *an = ((CypherAstIdent *) a_e)->name;
                        const char *bn = ((CypherAstIdent *) b_e)->name;
                        if (an && bn && strcmp(an, bn) == 0)
                        {
                            struct_match = true; break;
                        }
                    }
                }
                if (struct_match)
                    continue;
            }

            /* Walk down property accesses to find the root identifier. */
            probe = si->expr;
            while (probe && probe->tag == CYP_AST_PROP_ACCESS)
                probe = ((CypherAstPropAccess *) probe)->expr;
            if (probe == NULL || probe->tag != CYP_AST_IDENT)
                continue;
            root_var = ((CypherAstIdent *) probe)->name;
            if (root_var == NULL)
                continue;

            /* (b)+(c) Root variable matches a projection alias OR is
             * itself a whole-variable projection (RETURN DISTINCT n),
             * which under * is every variable in scope there. */
            {
                bool in_proj = false;
                int pj;

                if (r->return_star)
                {
                    for (pj = 0; pj < a->vars.count && !in_proj; pj++)
                        in_proj = a->vars.entries[pj].name != NULL &&
                                  strcmp(a->vars.entries[pj].name, root_var) == 0 &&
                                  !name_list_has(&a->scope_hidden, root_var);
                }
                for (pj = 0; pj < r->items.count; pj++)
                {
                    CypherAstReturnItem *ri =
                        (CypherAstReturnItem *) r->items.items[pj];
                    if (ri->alias && strcmp(ri->alias, root_var) == 0)
                    {
                        in_proj = true; break;
                    }
                    if (ri->expr && ri->expr->tag == CYP_AST_IDENT &&
                        strcmp(((CypherAstIdent *) ri->expr)->name,
                               root_var) == 0)
                    {
                        in_proj = true; break;
                    }
                }
                if (!in_proj)
                {
                    analyzer_errorf(a, si->expr->line, si->expr->column,
                        "SyntaxError: UndefinedVariable — '%s' is not "
                        "in scope after RETURN DISTINCT; ORDER BY may "
                        "only reference projected items",
                        root_var);
                    return;
                }
            }
        }
    }
}

static void
analyze_return(CypherAnalyzer *a, CypherAstReturn *r)
{
    int i;

    expand_star_items(a, r);

    if (r->return_star)
    {
        if (a->vars.count == 0)
        {
            analyzer_error(a, "RETURN * with no variables in scope",
                           r->base.line, r->base.column);
            return;
        }
        /* Stored in the tree's own memory, once: a subquery's inner
         * query is analyzed again for each evaluation in memory deleted
         * after it, and gives the same list each time. */
        if (!r->star_hidden_set)
        {
            MemoryContext tree_cxt = GetMemoryChunkContext(r);

            r->star_hidden = NULL;
            r->star_hidden_count = a->scope_hidden.count;
            if (a->scope_hidden.count > 0)
            {
                r->star_hidden = MemoryContextAlloc(tree_cxt,
                    a->scope_hidden.count * sizeof(char *));
                for (i = 0; i < a->scope_hidden.count; i++)
                    r->star_hidden[i] = MemoryContextStrdup(tree_cxt,
                        a->scope_hidden.names[i]);
            }
            r->star_hidden_set = true;
        }
    }
    else
    {
        for (i = 0; i < r->items.count; i++)
        {
            CypherAstReturnItem *ri =
                (CypherAstReturnItem *) r->items.items[i];

            /* SyntaxError UnexpectedSyntax: a bare pattern expression
             * cannot be used as a projection item per Cypher spec.
             * `RETURN (n)-[]->()` is invalid (Pattern1 [22]); use
             * EXISTS{ ... } or a pattern comprehension instead. */
            if (ri->expr != NULL &&
                (ri->expr->tag == CYP_AST_EXISTS_SUBQUERY ||
                 ri->expr->tag == CYP_AST_COUNT_SUBQUERY))
            {
                CypherAstExistsSubquery *es =
                    (CypherAstExistsSubquery *) ri->expr;
                if (es->is_pattern_predicate)
                {
                    analyzer_error(a,
                        "SyntaxError: UnexpectedSyntax — a pattern "
                        "expression is not allowed in a projection; "
                        "use EXISTS { ... } or a pattern comprehension",
                        ri->expr->line, ri->expr->column);
                    return;
                }
            }

            analyze_expr(a, ri->expr);
            if (a->had_error)
                return;
        }
    }

    /* Reject duplicate aliases early — prevents silent data overwrite */
    check_duplicate_aliases(a, r);
    if (a->had_error)
        return;

    /* Cypher aggregation rule: if no projection item contains an aggregate,
     * ORDER BY items also cannot contain an aggregate.  Otherwise this
     * would silently introduce a new grouping that was not requested. */
    {
        bool proj_has_agg = false;
        int j;
        for (j = 0; j < r->items.count; j++)
        {
            CypherAstReturnItem *ri = (CypherAstReturnItem *) r->items.items[j];
            if (expr_is_aggregate(ri->expr))
            {
                proj_has_agg = true;
                break;
            }
        }
        if (!proj_has_agg)
        {
            for (j = 0; j < r->sort_items.count; j++)
            {
                CypherAstSortItem *si =
                    (CypherAstSortItem *) r->sort_items.items[j];
                if (si->expr && expr_is_aggregate(si->expr))
                {
                    analyzer_error(a,
                                   "SyntaxError: InvalidAggregation — "
                                   "ORDER BY cannot contain an aggregate "
                                   "when projection does not",
                                   si->expr->line, si->expr->column);
                    return;
                }
            }
        }

        /* A projection item that mixes an aggregate with a variable that
         * is not a grouping key is ambiguous (Return6 [20]). */
        if (!r->return_star && !check_implicit_grouping(a, &r->items))
            return;
    }

    check_distinct_sort_scope(a, r);
    if (a->had_error)
        return;

    /* Analyze ORDER BY expressions.
     * ORDER BY may reference RETURN aliases (e.g., ORDER BY name
     * where name is a RETURN alias).  If the sort expression's
     * "head identifier" — either the bare IDENT or the IDENT at the
     * base of a PROP_ACCESS chain — matches a RETURN alias, skip the
     * variable lookup; the planner resolves it to the original
     * expression. */
    for (i = 0; i < r->sort_items.count; i++)
    {
        CypherAstSortItem *si = (CypherAstSortItem *) r->sort_items.items[i];
        const char *head_name = NULL;

        if (si->expr != NULL)
        {
            CypherAstNode *probe = si->expr;
            while (probe->tag == CYP_AST_PROP_ACCESS)
            {
                CypherAstPropAccess *pa = (CypherAstPropAccess *) probe;
                probe = pa->expr;
                if (probe == NULL)
                    break;
            }
            if (probe != NULL && probe->tag == CYP_AST_IDENT)
                head_name = ((CypherAstIdent *) probe)->name;
        }

        if (head_name != NULL)
        {
            bool is_alias = false;
            int j;

            if (!r->return_star)
            {
                for (j = 0; j < r->items.count; j++)
                {
                    CypherAstReturnItem *ri =
                        (CypherAstReturnItem *) r->items.items[j];
                    if (ri->alias && strcmp(ri->alias, head_name) == 0)
                    {
                        is_alias = true;
                        break;
                    }
                }
            }

            if (is_alias)
                continue;  /* Skip analysis — resolved by planner */
        }

        analyze_sort_key(a, r, si->expr);
        if (a->had_error)
            return;
    }

    /* Analyze SKIP/LIMIT */
    if (r->skip_expr)
    {
        if (count_reads_row(r->skip_expr))
        {
            analyzer_error(a,
                "SyntaxError: NonConstantExpression — SKIP must be "
                "a constant expression: it cannot read a variable, "
                "a pattern or a subquery",
                r->skip_expr->line, r->skip_expr->column);
            return;
        }
        analyze_expr(a, r->skip_expr);
    }
    if (r->limit_expr)
    {
        if (count_reads_row(r->limit_expr))
        {
            analyzer_error(a,
                "SyntaxError: NonConstantExpression — LIMIT must be "
                "a constant expression: it cannot read a variable, "
                "a pattern or a subquery",
                r->limit_expr->line, r->limit_expr->column);
            return;
        }
        analyze_expr(a, r->limit_expr);
    }
}

/* The name a WITH item is known by after the WITH: its alias, or the
 * variable or property it projects unaliased. */
static const char *
with_item_name(CypherAstReturnItem *ri)
{
    if (ri->alias != NULL)
        return ri->alias;
    if (ri->expr != NULL && ri->expr->tag == CYP_AST_IDENT)
        return ((CypherAstIdent *) ri->expr)->name;
    if (ri->expr != NULL && ri->expr->tag == CYP_AST_PROP_ACCESS)
        return ((CypherAstPropAccess *) ri->expr)->prop_name;
    return NULL;
}

static bool
with_projects_name(CypherAstReturn *w, const char *name)
{
    int i;

    for (i = 0; i < w->items.count; i++)
    {
        const char *nm =
            with_item_name((CypherAstReturnItem *) w->items.items[i]);

        if (nm != NULL && strcmp(nm, name) == 0)
            return true;
    }
    return false;
}

/* The names the comprehensions, quantifiers, reduces and pattern
 * comprehensions in expr bind, at any depth. */
static void
collect_binders(CypherAstNode *child, char **bound, int nbound, void *arg)
{
    NameList   *l = (NameList *) arg;
    int         i;

    for (i = 0; i < nbound; i++)
        name_list_add(l, bound[i]);
    cypher_ast_expr_children(child, collect_binders, arg);
}

/*
 * End the scope an ORDER BY key of a RETURN or WITH was analyzed in: the
 * aliases bound for it from saved_count on are dropped, and the names the
 * key's own comprehensions, quantifiers and reduces bind are kept.  A
 * comprehension's variable is a slot the planner and the executor find in
 * this table by name; without it the comprehension yields an empty list
 * and the key reads null.  A kept binder is still out of scope for every
 * later reference (scope_hidden), as any expression's local is.  A binder
 * named like an alias keeps that entry.
 */
static void
sort_key_scope_end(CypherAnalyzer *a, CypherAstNode *key, int saved_count)
{
    NameList    binders = {0};
    CypherVarEntry *kept;
    int         nkept = 0;
    int         i;

    if (key != NULL)
        cypher_ast_expr_children(key, collect_binders, &binders);
    kept = binders.count > 0 ? palloc(binders.count * sizeof(CypherVarEntry)) : NULL;
    for (i = 0; i < binders.count; i++)
    {
        int         at = cypher_var_table_lookup(&a->vars, binders.names[i]);

        if (at >= saved_count)
            kept[nkept++] = a->vars.entries[at];
    }
    cypher_var_table_truncate(&a->vars, saved_count);
    for (i = 0; i < nkept; i++)
    {
        int         at;
        int         slot;

        if (cypher_var_table_lookup(&a->vars, kept[i].name) >= 0)
            continue;
        at = cypher_var_table_add(&a->vars, kept[i].name, kept[i].kind);
        slot = a->vars.entries[at].slot;
        a->vars.entries[at] = kept[i];
        a->vars.entries[at].slot = slot;
    }
}

/*
 * Analyze an ORDER BY key of a RETURN or WITH, with the projection's
 * aliases in scope for it.  After an aggregate or DISTINCT the sort reads
 * the projected rows, so the key may read only what the projection holds:
 * a sub-expression equal to a projected item reads the item, and any
 * other read of a name declared before the projection, at any depth (a
 * comprehension, a subquery), is UndefinedVariable, as a WHERE after the
 * same WITH is.  An item with no alias (RETURN p.name, count(*)) is given
 * a name no query can write for the check.  The key is checked in that
 * rewritten copy; the planner rewrites the key again for itself.
 */
static void
analyze_sort_key(CypherAnalyzer *a, CypherAstReturn *r, CypherAstNode *key)
{
    int         saved_count = a->vars.count;
    bool        narrows = !r->return_star && (r->distinct || with_has_aggregate(r));
    CypherAstReturn chk = *r;
    CypherAstNode *expr = key;
    int         j;

    /* A key holding an aggregate is held to the projection's grouping
     * rule: outside its aggregates it reads only grouping keys a
     * projected item names plainly (ORDER BY me.age + you.age + count(*)
     * over a projected me.age + you.age is ambiguous, as the same item
     * would be). */
    if (narrows && key != NULL && expr_is_aggregate(key))
    {
        CypherAstList with_key = r->items;
        CypherAstReturnItem *ki = palloc0(sizeof(CypherAstReturnItem));

        with_key.items = palloc((r->items.count + 1) * sizeof(CypherAstNode *));
        memcpy(with_key.items, r->items.items, r->items.count * sizeof(CypherAstNode *));
        ki->base.tag = CYP_AST_RETURN_ITEM;
        ki->expr = key;
        with_key.items[r->items.count] = (CypherAstNode *) ki;
        with_key.count = r->items.count + 1;
        with_key.capacity = with_key.count;
        if (!check_implicit_grouping(a, &with_key))
            return;
    }
    if (narrows)
    {
        for (j = 0; j < saved_count; j++)
        {
            const char *nm = a->vars.entries[j].name;

            if (nm != NULL && !with_projects_name(r, nm) &&
                !name_list_has(&a->base_layer, nm))
                name_list_add(&a->where_hidden, nm);
        }
        chk.items.items = palloc(Max(r->items.count, 1) * sizeof(CypherAstNode *));
        for (j = 0; j < r->items.count; j++)
        {
            CypherAstReturnItem *ri = (CypherAstReturnItem *) r->items.items[j];

            if (ri->alias == NULL && ri->expr != NULL && ri->expr->tag != CYP_AST_IDENT)
            {
                ri = memcpy(palloc(sizeof(CypherAstReturnItem)), ri,
                            sizeof(CypherAstReturnItem));
                ri->alias = psprintf(" item %d", j);
            }
            chk.items.items[j] = (CypherAstNode *) ri;
        }
        expr = cypher_ast_items_to_aliases(key, &chk, true);
    }
    for (j = 0; j < chk.items.count; j++)
    {
        CypherAstReturnItem *ri = (CypherAstReturnItem *) chk.items.items[j];

        if (ri->alias && cypher_var_table_lookup(&a->vars, ri->alias) < 0)
            bind_variable(a, ri->alias, CYP_VAR_SCALAR,
                          key ? key->line : 0, key ? key->column : 0);
    }
    analyze_expr(a, expr);
    if (narrows)
    {
        a->where_hidden.count = 0;
        a->where_locals.count = 0;
    }
    sort_key_scope_end(a, expr, saved_count);
}

/* The WHERE of a WITH with DISTINCT or an aggregate reads the projected
 * rows: a sub-expression that is a projected item (WITH DISTINCT a.name
 * AS name WHERE a.name = 'B') is that item's value, so it becomes the
 * alias (cypher_ast_items_to_aliases).  The analyzer checks the copy, and
 * the planner makes its own. */
CypherAstNode *
cypher_where_projected_to_aliases(CypherAstNode *expr, CypherAstReturn *w)
{
    return cypher_ast_items_to_aliases(expr, w, false);
}

static bool
with_has_aggregate(CypherAstReturn *w)
{
    int i;

    for (i = 0; i < w->items.count; i++)
        if (expr_is_aggregate(((CypherAstReturnItem *) w->items.items[i])->expr))
            return true;
    return false;
}

static void
analyze_with(CypherAnalyzer *a, CypherAstReturn *w)
{
    int i;

    expand_star_items(a, w);

    /* First analyze expressions against current scope */
    for (i = 0; i < w->items.count; i++)
    {
        CypherAstReturnItem *ri = (CypherAstReturnItem *) w->items.items[i];

        /* Same pattern-predicate-in-projection rejection as RETURN */
        if (ri->expr != NULL &&
            (ri->expr->tag == CYP_AST_EXISTS_SUBQUERY ||
             ri->expr->tag == CYP_AST_COUNT_SUBQUERY))
        {
            CypherAstExistsSubquery *es =
                (CypherAstExistsSubquery *) ri->expr;
            if (es->is_pattern_predicate)
            {
                analyzer_error(a,
                    "SyntaxError: UnexpectedSyntax — a pattern "
                    "expression is not allowed in a WITH projection; "
                    "use EXISTS { ... } or a pattern comprehension",
                    ri->expr->line, ri->expr->column);
                return;
            }
        }

        /* SyntaxError NoExpressionAlias: in WITH, only simple
         * variable references (a) and property accesses (a.x) may
         * appear without an explicit `AS alias`.  Anything else —
         * function calls, arithmetic, list/map literals — must be
         * aliased (With4 [5]). */
        if (ri->alias == NULL && ri->expr != NULL &&
            ri->expr->tag != CYP_AST_IDENT &&
            ri->expr->tag != CYP_AST_PROP_ACCESS)
        {
            analyzer_error(a,
                "SyntaxError: NoExpressionAlias — expressions in "
                "WITH that aren't a bare variable or property "
                "access require an explicit AS alias",
                ri->expr->line, ri->expr->column);
            return;
        }

        analyze_expr(a, ri->expr);
        if (a->had_error)
            return;
    }

    /* Reject duplicate aliases early — prevents silent data overwrite */
    check_duplicate_aliases(a, w);
    if (a->had_error)
        return;

    /* Cypher aggregation rule (same as RETURN): ORDER BY cannot contain
     * an aggregate when the projection does not. */
    {
        bool proj_has_agg = false;
        int j;
        for (j = 0; j < w->items.count; j++)
        {
            CypherAstReturnItem *ri = (CypherAstReturnItem *) w->items.items[j];
            if (expr_is_aggregate(ri->expr))
            {
                proj_has_agg = true;
                break;
            }
        }
        if (!proj_has_agg)
        {
            for (j = 0; j < w->sort_items.count; j++)
            {
                CypherAstSortItem *si =
                    (CypherAstSortItem *) w->sort_items.items[j];
                if (si->expr && expr_is_aggregate(si->expr))
                {
                    analyzer_error(a,
                                   "SyntaxError: InvalidAggregation — "
                                   "ORDER BY cannot contain an aggregate "
                                   "when projection does not",
                                   si->expr->line, si->expr->column);
                    return;
                }
            }
        }

        /* A projection item that mixes an aggregate with a variable that
         * is not a grouping key is ambiguous (With6 [8]). */
        if (!check_implicit_grouping(a, &w->items))
            return;

        /* When ORDER BY of an aggregating WITH contains an aggregate
         * AND a property/IDENT whose head doesn't match any projected
         * item, the implicit grouping would silently include that
         * variable.  Spec rejects with SyntaxError UndefinedVariable
         * (WithOrderBy4 [19]).  This catches the simple case where the
         * sort expression's outer arithmetic combines an aggregate
         * with a PROP_ACCESS whose base is unprojected. */
        if (proj_has_agg)
        {
            for (j = 0; j < w->sort_items.count; j++)
            {
                CypherAstSortItem *si =
                    (CypherAstSortItem *) w->sort_items.items[j];
                if (!si->expr || !expr_is_aggregate(si->expr) ||
                    si->expr->tag != CYP_AST_BINARY_OP)
                    continue;

                /* Walk binop tree, collect IDENT/PROP_ACCESS heads
                 * that aren't inside an aggregate FUNC_CALL. */
                /* An explicit stack of the nodes still to visit. */
                CypherAstNode *stack[16];
                int sp = 0;
                stack[sp++] = si->expr;
                while (sp > 0)
                {
                    CypherAstNode *n = stack[--sp];
                    if (!n) continue;
                    if (n->tag == CYP_AST_FUNC_CALL &&
                        is_agg_func_name(
                            ((CypherAstFuncCall *) n)->func_name))
                        continue;  /* skip aggregate args */
                    if (n->tag == CYP_AST_BINARY_OP && sp + 2 <= 16)
                    {
                        CypherAstBinaryOp *bo =
                            (CypherAstBinaryOp *) n;
                        stack[sp++] = bo->left;
                        stack[sp++] = bo->right;
                        continue;
                    }
                    if (n->tag == CYP_AST_UNARY_OP && sp + 1 <= 16)
                    {
                        CypherAstUnaryOp *uo =
                            (CypherAstUnaryOp *) n;
                        stack[sp++] = uo->operand;
                        continue;
                    }
                    {
                        const char *hn = NULL;
                        const char *prop_name = NULL;
                        CypherAstNode *probe = n;
                        if (probe && probe->tag == CYP_AST_PROP_ACCESS)
                            prop_name =
                                ((CypherAstPropAccess *) probe)->prop_name;
                        while (probe &&
                               probe->tag == CYP_AST_PROP_ACCESS)
                            probe = ((CypherAstPropAccess *) probe)->expr;
                        if (probe && probe->tag == CYP_AST_IDENT)
                            hn = ((CypherAstIdent *) probe)->name;
                        if (hn != NULL)
                        {
                            bool in_proj = false;
                            int pj;
                            for (pj = 0; pj < w->items.count; pj++)
                            {
                                CypherAstReturnItem *ri =
                                    (CypherAstReturnItem *)
                                    w->items.items[pj];
                                /* alias match against head name */
                                if (ri->alias &&
                                    strcmp(ri->alias, hn) == 0)
                                {
                                    in_proj = true; break;
                                }
                                /* bare IDENT projection (WITH a, ...) */
                                if (ri->expr &&
                                    ri->expr->tag == CYP_AST_IDENT &&
                                    strcmp(((CypherAstIdent *) ri->expr)
                                               ->name, hn) == 0)
                                {
                                    in_proj = true; break;
                                }
                                /* PROP_ACCESS projection: matches if
                                 * ri->expr is the same head.prop
                                 * (WITH me.age AS age covers
                                 * ORDER BY me.age, both head=me and
                                 * prop=age). */
                                if (prop_name != NULL && ri->expr &&
                                    ri->expr->tag == CYP_AST_PROP_ACCESS)
                                {
                                    CypherAstPropAccess *rpa =
                                        (CypherAstPropAccess *)
                                        ri->expr;
                                    if (rpa->prop_name &&
                                        strcmp(rpa->prop_name,
                                               prop_name) == 0 &&
                                        rpa->expr &&
                                        rpa->expr->tag == CYP_AST_IDENT &&
                                        strcmp(((CypherAstIdent *)
                                                    rpa->expr)->name,
                                               hn) == 0)
                                    {
                                        in_proj = true; break;
                                    }
                                }
                            }
                            if (!in_proj)
                            {
                                analyzer_errorf(a,
                                    si->expr->line, si->expr->column,
                                    "SyntaxError: UndefinedVariable "
                                    "— variable '%s' in ORDER BY of "
                                    "an aggregating projection is "
                                    "not in scope (only projected "
                                    "items can be referenced)",
                                    hn);
                                return;
                            }
                        }
                    }
                }
            }
        }
    }

    /* Analyze ORDER BY against current scope.  An ORDER BY expression
     * whose head identifier (bare IDENT or IDENT at the base of a
     * PROP_ACCESS chain) matches a WITH alias is allowed — the
     * planner resolves it to the alias's expression. */
    for (i = 0; i < w->sort_items.count; i++)
    {
        CypherAstSortItem *si = (CypherAstSortItem *) w->sort_items.items[i];
        const char *head_name = NULL;

        if (si->expr != NULL)
        {
            CypherAstNode *probe = si->expr;
            while (probe->tag == CYP_AST_PROP_ACCESS)
            {
                CypherAstPropAccess *pa = (CypherAstPropAccess *) probe;
                probe = pa->expr;
                if (probe == NULL)
                    break;
            }
            if (probe != NULL && probe->tag == CYP_AST_IDENT)
                head_name = ((CypherAstIdent *) probe)->name;
        }

        if (head_name != NULL)
        {
            bool is_in_projection = false;
            int j;

            for (j = 0; j < w->items.count; j++)
            {
                CypherAstReturnItem *ri =
                    (CypherAstReturnItem *) w->items.items[j];
                /* Explicit alias */
                if (ri->alias && strcmp(ri->alias, head_name) == 0)
                {
                    is_in_projection = true;
                    break;
                }
                /* Bare-IDENT projection: WITH a -> a is in scope */
                if (ri->alias == NULL && ri->expr != NULL &&
                    ri->expr->tag == CYP_AST_IDENT)
                {
                    CypherAstIdent *id = (CypherAstIdent *) ri->expr;
                    if (strcmp(id->name, head_name) == 0)
                    {
                        is_in_projection = true;
                        break;
                    }
                }
                /* PROP_ACCESS without alias: WITH a.id -> id is in scope */
                if (ri->alias == NULL && ri->expr != NULL &&
                    ri->expr->tag == CYP_AST_PROP_ACCESS)
                {
                    CypherAstPropAccess *pa =
                        (CypherAstPropAccess *) ri->expr;
                    if (pa->prop_name &&
                        strcmp(pa->prop_name, head_name) == 0)
                    {
                        is_in_projection = true;
                        break;
                    }
                }
            }

            if (is_in_projection)
                continue;  /* Skip analysis — alias resolved by planner */

            /* Strict UndefinedVariable check applies only when the
             * preceding clause was *also* a WITH — that's when scope
             * was already narrowed and pre-WITH variables are no
             * longer valid for ORDER BY (WithOrderBy3 [8]).  After a
             * MATCH/UNWIND/CREATE, the input scope is fully visible
             * to ORDER BY (Return4 [11], With4 [6], WithOrderBy2
             * [22]). */
            if (a->scope_narrowed_by_with)
            {
                /* But: a variable projected by the *previous* WITH
                 * IS still in scope at this WITH's input
                 * (WithOrderBy4 [8]). */
                bool in_prev_with = false;
                int k;
                for (k = 0; k < a->prev_with_alias_count; k++)
                {
                    if (strcmp(a->prev_with_aliases[k],
                               head_name) == 0)
                    {
                        in_prev_with = true;
                        break;
                    }
                }
                if (!in_prev_with)
                {
                analyzer_errorf(a, si->expr->line, si->expr->column,
                    "SyntaxError: UndefinedVariable — variable '%s' "
                    "is not in scope for ORDER BY (a previous WITH "
                    "narrowed scope to its projected aliases)",
                    head_name);
                return;
                }
            }
        }

        analyze_sort_key(a, w, si->expr);
        if (a->had_error)
            return;
    }

    /*
     * WITH introduces new aliases. Add them to the existing var table
     * BEFORE analyzing SKIP/LIMIT, so expressions like
     * WITH COUNT { MATCH (m) } AS c SKIP c can reference 'c'.
     * (keep old variables so the inner Project can still evaluate
     * expressions referencing pre-WITH variables during execution).
     */
    for (i = 0; i < w->items.count; i++)
    {
        CypherAstReturnItem *ri = (CypherAstReturnItem *) w->items.items[i];
        const char *alias = ri->alias;

        /* If no explicit alias, try to infer from expression */
        if (alias == NULL && ri->expr->tag == CYP_AST_IDENT)
        {
            CypherAstIdent *id = (CypherAstIdent *) ri->expr;
            alias = id->name;
        }

        if (alias == NULL && ri->expr->tag == CYP_AST_PROP_ACCESS)
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *) ri->expr;
            alias = pa->prop_name;
        }

        if (alias != NULL)
        {
            /* Only add if not already in the var table */
            if (cypher_var_table_lookup(&a->vars, alias) < 0)
            {
                CypherVarKind kind = CYP_VAR_SCALAR;
                bool is_literal_source = false;
                int new_idx;

                if (ri->expr->tag == CYP_AST_IDENT)
                {
                    CypherAstIdent *id = (CypherAstIdent *) ri->expr;
                    int existing = cypher_var_table_lookup(&a->vars, id->name);

                    if (existing >= 0)
                    {
                        kind = a->vars.entries[existing].kind;
                        is_literal_source =
                            a->vars.entries[existing].scalar_is_literal;
                    }
                }
                else
                {
                    is_literal_source = expr_is_pure_literal(ri->expr);
                }

                new_idx = cypher_var_table_add(&a->vars, alias, kind);
                if (new_idx >= 0 && kind == CYP_VAR_SCALAR)
                {
                    a->vars.entries[new_idx].scalar_is_literal =
                        is_literal_source;
                    /* LITERAL_LIST/MAP flow as scalars but using them
                     * as a NODE pattern var is VariableTypeConflict
                     * (Match3 [30]).  Edge re-use in -[rs*]-> is
                     * still allowed via the separate check. */
                    a->vars.entries[new_idx].scalar_is_list_or_map =
                        (ri->expr->tag == CYP_AST_LITERAL_LIST ||
                         ri->expr->tag == CYP_AST_LITERAL_MAP);
                }
            }
        }
    }

    /* SKIP/LIMIT */
    if (w->skip_expr)
    {
        if (count_reads_row(w->skip_expr))
        {
            analyzer_error(a,
                "SyntaxError: NonConstantExpression — SKIP must be "
                "a constant expression: it cannot read a variable, "
                "a pattern or a subquery",
                w->skip_expr->line, w->skip_expr->column);
            return;
        }
        analyze_expr(a, w->skip_expr);
    }
    if (w->limit_expr)
    {
        if (count_reads_row(w->limit_expr))
        {
            analyzer_error(a,
                "SyntaxError: NonConstantExpression — LIMIT must be "
                "a constant expression: it cannot read a variable, "
                "a pattern or a subquery",
                w->limit_expr->line, w->limit_expr->column);
            return;
        }
        analyze_expr(a, w->limit_expr);
    }

    /* WITH ... WHERE applies to the new scope.  With DISTINCT or an
     * aggregate it filters the projected rows, so it may read only
     * what the WITH projects. */
    if (w->where)
    {
        bool narrows = (w->base.tag == CYP_AST_WITH && !w->return_star &&
                        (w->distinct || with_has_aggregate(w)));
        CypherAstNode *where = w->where;

        if (narrows)
        {
            int j;

            where = cypher_where_projected_to_aliases(w->where, w);
            for (j = 0; j < a->vars.count; j++)
                if (!with_projects_name(w, a->vars.entries[j].name) &&
                    !name_list_has(&a->base_layer, a->vars.entries[j].name))
                    name_list_add(&a->where_hidden, a->vars.entries[j].name);
        }
        analyze_expr(a, where);
        a->where_hidden.count = 0;
        a->where_locals.count = 0;
        if (a->had_error)
            return;
    }

    /* After a WITH only what it projects is in scope (RETURN * lists
     * nothing else until a later clause binds the name again). */
    if (w->base.tag == CYP_AST_WITH && !w->return_star)
    {
        int j;

        for (j = 0; j < a->vars.count; j++)
        {
            const char *nm = a->vars.entries[j].name;

            if (with_projects_name(w, nm) ||
                name_list_has(&a->base_layer, nm))
                name_list_remove(&a->scope_hidden, nm);
            else
                name_list_add(&a->scope_hidden, nm);
        }
    }

    /* Record this WITH's projection names so the *next* WITH's
     * ORDER BY can recognize them as still-in-scope under the
     * narrowed-scope rule. */
    {
        int j;
        a->prev_with_aliases = palloc0((w->items.count + 1) *
                                        sizeof(char *));
        a->prev_with_alias_count = 0;
        for (j = 0; j < w->items.count; j++)
        {
            CypherAstReturnItem *ri =
                (CypherAstReturnItem *) w->items.items[j];
            const char *nm = ri->alias;
            if (nm == NULL && ri->expr != NULL)
            {
                if (ri->expr->tag == CYP_AST_IDENT)
                    nm = ((CypherAstIdent *) ri->expr)->name;
                else if (ri->expr->tag == CYP_AST_PROP_ACCESS)
                    nm = ((CypherAstPropAccess *) ri->expr)->prop_name;
            }
            if (nm)
                a->prev_with_aliases[a->prev_with_alias_count++] =
                    pstrdup(nm);
        }
    }
}

static void
analyze_create(CypherAnalyzer *a, CypherAstCreate *c)
{
    /* Synthesize variable names for anonymous nodes adjacent to a
     * relationship.  Without a name, the planner's edge-create pass 2
     * has no way to look up the endpoint node ID, so the edge is
     * silently dropped.  Mutating the AST before analyze_pattern
     * registers the synthetic names in the var table normally. */
    if (c->pattern != NULL && c->pattern->tag == CYP_AST_PATTERN)
    {
        CypherAstPattern *pat = (CypherAstPattern *) c->pattern;
        int pi, ei;
        for (pi = 0; pi < pat->paths.count; pi++)
        {
            CypherAstPatternPath *path;
            if (pat->paths.items[pi]->tag != CYP_AST_PATTERN_PATH)
                continue;
            path = (CypherAstPatternPath *) pat->paths.items[pi];
            for (ei = 0; ei < path->elements.count; ei++)
            {
                CypherAstNode *elem = path->elements.items[ei];
                CypherAstNodePattern *np;
                bool has_adj_rel = false;

                if (elem->tag != CYP_AST_NODE_PATTERN)
                    continue;
                np = (CypherAstNodePattern *) elem;
                if (np->variable != NULL)
                    continue;

                if (ei > 0 &&
                    path->elements.items[ei - 1]->tag ==
                        CYP_AST_REL_PATTERN)
                    has_adj_rel = true;
                if (ei + 1 < path->elements.count &&
                    path->elements.items[ei + 1]->tag ==
                        CYP_AST_REL_PATTERN)
                    has_adj_rel = true;

                if (has_adj_rel)
                {
                    char synth[48];
                    snprintf(synth, sizeof(synth),
                             "__create_anon_%d_%d_%p",
                             pi, ei, (void *) np);
                    /* In the pattern's own memory: the name stays on the
                     * statement's tree, which may be planned again. */
                    np->variable = MemoryContextStrdup(GetMemoryChunkContext(np),
                                                       synth);
                }
            }
        }
    }

    /* CREATE patterns bind new variables.  The in_create_pattern flag
     * lets analyze_node_pattern apply the VariableAlreadyBound check
     * for nodes whose variable is already bound. */
    a->in_create_pattern = true;
    analyze_pattern(a, c->pattern);
    a->in_create_pattern = false;
}

static void
analyze_merge(CypherAnalyzer *a, CypherAstMerge *m)
{
    int i;

    /* A null property value is refused when the MERGE runs
     * (MergeReadOwnWrites, Merge1 [17], Merge5 [29]): a literal and a
     * parameter alike, which only the executor sees. */

    /* MERGE applies the same VariableAlreadyBound + relationship-pattern
     * validation as CREATE (Cypher spec).  Reuse the in_create_pattern
     * flag so analyze_node_pattern / analyze_rel_pattern reject the
     * same shapes; in_merge_pattern relaxes the direction requirement
     * (Merge5 [11]: MERGE (a)-[r:T]-(b) treats unspecified as outgoing). */
    a->in_create_pattern = true;
    a->in_merge_pattern = true;
    analyze_pattern(a, m->pattern);
    a->in_create_pattern = false;
    a->in_merge_pattern = false;
    if (a->had_error)
        return;

    for (i = 0; i < m->on_create.count; i++)
        analyze_expr(a, m->on_create.items[i]);

    for (i = 0; i < m->on_match.count; i++)
        analyze_expr(a, m->on_match.items[i]);
}

static void
analyze_delete(CypherAnalyzer *a, CypherAstDelete *d)
{
    int i;

    /* Reject DELETE forms that aren't node / relationship / path
     * variables.  Per Cypher spec:
     *   - DELETE n:Label / DELETE r:Type — InvalidDelete
     *     (these are LABEL_CHECK expressions; use REMOVE n:Label)
     *   - DELETE <numeric expr> / DELETE <string> / etc. —
     *     InvalidArgumentType (DELETE only accepts entities). */
    for (i = 0; i < d->exprs.count; i++)
    {
        CypherAstNode *e = d->exprs.items[i];
        if (e == NULL)
            continue;

        if (e->tag == CYP_AST_LABEL_CHECK)
        {
            analyzer_error(a,
                "SyntaxError: InvalidDelete — DELETE accepts node, "
                "relationship, or path variables; use REMOVE for "
                "labels and properties",
                e->line, e->column);
            return;
        }
        if (e->tag == CYP_AST_BINARY_OP ||
            e->tag == CYP_AST_LITERAL_INT ||
            e->tag == CYP_AST_LITERAL_FLOAT ||
            e->tag == CYP_AST_LITERAL_BOOL ||
            e->tag == CYP_AST_LITERAL_STRING ||
            e->tag == CYP_AST_LITERAL_LIST ||
            e->tag == CYP_AST_LITERAL_MAP)
        {
            analyzer_error(a,
                "SyntaxError: InvalidArgumentType — DELETE accepts "
                "node, relationship, or path expressions; got a "
                "non-entity expression",
                e->line, e->column);
            return;
        }

        analyze_expr(a, e);
    }
}

static void
analyze_set(CypherAnalyzer *a, CypherAstSet *s)
{
    int i;

    for (i = 0; i < s->items.count; i++)
    {
        CypherAstNode *item = s->items.items[i];

        if (item->tag == CYP_AST_SET_PROPERTY)
        {
            CypherAstSetProperty *sp = (CypherAstSetProperty *) item;
            analyze_expr(a, sp->target);
            analyze_expr(a, sp->value);
        }
        else if (item->tag == CYP_AST_SET_LABELS)
        {
            CypherAstSetLabels *sl = (CypherAstSetLabels *) item;
            /* Verify variable is bound */
            if (cypher_var_table_lookup(&a->vars, sl->variable) < 0)
                analyzer_errorf(a, item->line, item->column,
                                "Variable '%s' not defined", sl->variable);
        }
        else
        {
            analyze_expr(a, item);
        }
    }
}

static void
analyze_remove(CypherAnalyzer *a, CypherAstRemove *r)
{
    int i;

    for (i = 0; i < r->items.count; i++)
    {
        CypherAstNode *item = r->items.items[i];

        if (item->tag == CYP_AST_REMOVE_PROPERTY)
        {
            CypherAstRemoveProperty *rp = (CypherAstRemoveProperty *) item;
            analyze_expr(a, rp->target);
        }
        else if (item->tag == CYP_AST_REMOVE_LABELS)
        {
            CypherAstRemoveLabels *rl = (CypherAstRemoveLabels *) item;
            if (cypher_var_table_lookup(&a->vars, rl->variable) < 0)
                analyzer_errorf(a, item->line, item->column,
                                "Variable '%s' not defined", rl->variable);
        }
        else
        {
            analyze_expr(a, item);
        }
    }
}

static void
analyze_unwind(CypherAnalyzer *a, CypherAstUnwind *u)
{
    analyze_expr(a, u->expr);
    if (a->had_error)
        return;

    bind_variable_shadowing(a, u->alias, CYP_VAR_SCALAR,
                  u->base.line, u->base.column);
}

static void
analyze_load_csv(CypherAnalyzer *a, CypherAstLoadCsv *lc)
{
    analyze_expr(a, lc->url_expr);
    if (a->had_error)
        return;

    bind_variable_shadowing(a, lc->alias, CYP_VAR_SCALAR,
                  lc->base.line, lc->base.column);
}

static void
analyze_load_jsonl(CypherAnalyzer *a, CypherAstLoadJsonl *lj)
{
    analyze_expr(a, lj->path_expr);
    if (a->had_error)
        return;

    bind_variable_shadowing(a, lj->alias, CYP_VAR_SCALAR,
                  lj->base.line, lj->base.column);
}

static void
analyze_call(CypherAnalyzer *a, CypherAstCall *c)
{
    int i;

    /* Analyze argument expressions */
    for (i = 0; i < c->args.count; i++)
    {
        analyze_expr(a, c->args.items[i]);
        if (a->had_error)
            return;
        /* Spec: argument expressions to CALL may not contain
         * aggregating function calls — there's no GROUP BY context
         * for a procedure argument list (Call1 [16]). */
        if (expr_is_aggregate(c->args.items[i]))
        {
            analyzer_errorf(a, c->base.line, c->base.column,
                            "SyntaxError: InvalidAggregation — "
                            "aggregation expression not allowed in "
                            "procedure call argument");
            return;
        }
    }

    /* Validate YIELD bindings and bind them as scalar variables.
     *
     * Spec errors:
     *   - VariableAlreadyBound (Call1 [15]) — YIELD binding name
     *     must not be already bound in the surrounding query scope.
     *   - VariableAlreadyBound (Call5 [5,6]) — YIELD binding names
     *     within a single YIELD list must be unique. */
    for (i = 0; i < c->yield_count; i++)
    {
        const char *bind_name = (c->yield_aliases && c->yield_aliases[i])
                                 ? c->yield_aliases[i]
                                 : c->yield_items[i];
        int j;

        if (bind_name == NULL)
            continue;

        /* Duplicate within this YIELD list. */
        for (j = 0; j < i; j++)
        {
            const char *prev = (c->yield_aliases && c->yield_aliases[j])
                                ? c->yield_aliases[j]
                                : c->yield_items[j];
            if (prev != NULL && strcmp(prev, bind_name) == 0)
            {
                analyzer_errorf(a, c->base.line, c->base.column,
                                "SyntaxError: VariableAlreadyBound — "
                                "YIELD already binds '%s'",
                                bind_name);
                return;
            }
        }

        /* Already-bound in surrounding scope.
         *
         * Caveat: the var table is flat (no scope stack), so a prior
         * WITH that narrowed away an earlier binding doesn't actually
         * remove the entry.  Use prev_with_aliases to detect that the
         * most recent WITH dropped this name from the scope — in that
         * case the binding is dead and YIELD may legitimately re-use
         * the name (Call6 [1]). */
        if (cypher_var_table_lookup(&a->vars, bind_name) >= 0)
        {
            bool narrowed_away = false;
            if (a->prev_with_aliases != NULL)
            {
                int k;
                narrowed_away = true;
                for (k = 0; k < a->prev_with_alias_count; k++)
                {
                    if (strcmp(a->prev_with_aliases[k], bind_name) == 0)
                    {
                        narrowed_away = false;
                        break;
                    }
                }
            }
            if (!narrowed_away)
            {
                analyzer_errorf(a, c->base.line, c->base.column,
                                "SyntaxError: VariableAlreadyBound — "
                                "variable '%s' is already bound; "
                                "YIELD cannot reuse it",
                                bind_name);
                return;
            }
        }

        bind_variable_shadowing(a, bind_name, CYP_VAR_SCALAR,
                      c->base.line, c->base.column);
    }
}

static void
analyze_clause(CypherAnalyzer *a, CypherAstNode *clause)
{
    bool was_with;

    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (clause == NULL || a->had_error)
        return;

    /* Track whether this clause is a WITH so the *next* clause's
     * scope-narrow check (in analyze_with's ORDER BY) can tell that
     * the immediately preceding clause already narrowed scope. */
    was_with = (clause->tag == CYP_AST_WITH || clause->tag == CYP_AST_LET);

    switch (clause->tag)
    {
        case CYP_AST_MATCH:
            analyze_match(a, (CypherAstMatch *) clause);
            break;
        case CYP_AST_RETURN:
            analyze_return(a, (CypherAstReturn *) clause);
            break;
        case CYP_AST_FINISH:
            /* FINISH has no projection items — nothing to analyze */
            break;
        case CYP_AST_WITH:
        case CYP_AST_LET:
            analyze_with(a, (CypherAstReturn *) clause);
            break;
        case CYP_AST_CREATE:
            analyze_create(a, (CypherAstCreate *) clause);
            break;
        case CYP_AST_MERGE:
            analyze_merge(a, (CypherAstMerge *) clause);
            break;
        case CYP_AST_DELETE:
            analyze_delete(a, (CypherAstDelete *) clause);
            break;
        case CYP_AST_SET:
            analyze_set(a, (CypherAstSet *) clause);
            break;
        case CYP_AST_REMOVE:
            analyze_remove(a, (CypherAstRemove *) clause);
            break;
        case CYP_AST_UNWIND:
            analyze_unwind(a, (CypherAstUnwind *) clause);
            break;
        case CYP_AST_LOAD_CSV:
            analyze_load_csv(a, (CypherAstLoadCsv *) clause);
            break;
        case CYP_AST_LOAD_JSONL:
            analyze_load_jsonl(a, (CypherAstLoadJsonl *) clause);
            break;
        case CYP_AST_CALL:
            analyze_call(a, (CypherAstCall *) clause);
            break;
        case CYP_AST_FOREACH:
        {
            CypherAstForeach *fe = (CypherAstForeach *) clause;
            int i;
            int first_new = a->vars.count;

            analyze_expr(a, fe->list_expr);
            /* FOREACH variable shadows the outer scope (per spec
             * FOREACH introduces a fresh local binding). */
            bind_variable_shadowing(a, fe->variable, CYP_VAR_SCALAR,
                          fe->base.line, fe->base.column);

            /* Analyze inner update clauses */
            for (i = 0; i < fe->clauses.count; i++)
                analyze_clause(a, fe->clauses.items[i]);

            /* What FOREACH binds stays inside it. */
            for (i = first_new; i < a->vars.count; i++)
                name_list_add(&a->scope_hidden, a->vars.entries[i].name);
            break;
        }
        case CYP_AST_CALL_SUBQUERY:
        {
            /*
             * CALL { inner_query } — find the inner query's RETURN clause
             * and bind its aliases as variables in the outer scope.
             * inner_query is wrapped in CYP_AST_QUERY -> CYP_AST_SINGLE_QUERY.
             */
            CypherAstCallSubquery *csq = (CypherAstCallSubquery *) clause;
            CypherAstNode *inner = csq->inner_query;
            CypherAstSingleQuery *sq = NULL;

            /* Navigate through Query wrapper to get SingleQuery */
            if (inner && inner->tag == CYP_AST_QUERY)
            {
                CypherAstQuery *qw = (CypherAstQuery *) inner;
                if (qw->parts.count > 0)
                    sq = (CypherAstSingleQuery *) qw->parts.items[0];
            }
            else if (inner && inner->tag == CYP_AST_SINGLE_QUERY)
            {
                sq = (CypherAstSingleQuery *) inner;
            }

            /* The importing WITH at the head of each part of the body
             * names outer variables: each must be in scope here (not
             * one a WITH dropped). */
            if (inner && inner->tag == CYP_AST_QUERY)
            {
                CypherAstQuery *qw = (CypherAstQuery *) inner;
                int         pi;

                for (pi = 0; pi < qw->parts.count && !a->had_error; pi++)
                {
                    CypherAstSingleQuery *part = (CypherAstSingleQuery *) qw->parts.items[pi];
                    CypherAstReturn *head;
                    int         hi;

                    if (part->base.tag != CYP_AST_SINGLE_QUERY || part->clauses.count == 0 ||
                        part->clauses.items[0]->tag != CYP_AST_WITH)
                        continue;
                    head = (CypherAstReturn *) part->clauses.items[0];
                    for (hi = 0; hi < head->items.count && !a->had_error; hi++)
                    {
                        CypherAstReturnItem *hit = (CypherAstReturnItem *) head->items.items[hi];

                        if (hit->expr != NULL && hit->expr->tag == CYP_AST_IDENT)
                            check_variable_ref(a, ((CypherAstIdent *) hit->expr)->name,
                                               hit->expr->line, hit->expr->column);
                    }
                }
                if (a->had_error)
                    break;
            }

            if (sq)
            {
                int ci;
                for (ci = 0; ci < sq->clauses.count; ci++)
                {
                    CypherAstNode *ic = sq->clauses.items[ci];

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
                                bind_variable_shadowing(a, alias,
                                              CYP_VAR_SCALAR,
                                              ic->line, ic->column);
                        }
                    }
                }
            }
            /* REPORT STATUS AS s binds a new name, as Neo4j does: one the
             * query already holds is refused. */
            if (csq->status_var != NULL)
            {
                if (cypher_var_table_lookup(&a->vars, csq->status_var) >= 0 &&
                    !name_list_has(&a->scope_hidden, csq->status_var))
                {
                    analyzer_errorf(a, clause->line, clause->column,
                                    "SyntaxError: VariableAlreadyBound — variable `%s` "
                                    "already declared", csq->status_var);
                    break;
                }
                bind_variable_shadowing(a, csq->status_var, CYP_VAR_SCALAR,
                                        clause->line, clause->column);
            }
            break;
        }
        case CYP_AST_WHEN_ELSE:
        {
            /*
             * WHEN condition THEN { query } ELSE { query } END
             * Analyze condition expression, then bind RETURN aliases from
             * the THEN branch into the outer scope.
             */
            CypherAstWhenElse *we = (CypherAstWhenElse *) clause;
            CypherAstNode *inner;
            CypherAstSingleQuery *sq;

            analyze_expr(a, we->condition);

            /* Bind RETURN aliases from THEN branch (both branches must match) */
            inner = we->then_query;
            sq = NULL;
            if (inner && inner->tag == CYP_AST_QUERY)
            {
                CypherAstQuery *qw = (CypherAstQuery *) inner;
                if (qw->parts.count > 0)
                    sq = (CypherAstSingleQuery *) qw->parts.items[0];
            }
            else if (inner && inner->tag == CYP_AST_SINGLE_QUERY)
            {
                sq = (CypherAstSingleQuery *) inner;
            }

            if (sq)
            {
                int ci;
                for (ci = 0; ci < sq->clauses.count; ci++)
                {
                    CypherAstNode *ic = sq->clauses.items[ci];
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
                                bind_variable_shadowing(a, alias,
                                              CYP_VAR_SCALAR,
                                              ic->line, ic->column);
                        }
                    }
                }
            }
            break;
        }
        case CYP_AST_CREATE_CONSTRAINT:
        case CYP_AST_DROP_CONSTRAINT:
        case CYP_AST_SHOW_CONSTRAINTS:
        case CYP_AST_SHOW_TRANSACTIONS:
        case CYP_AST_TERMINATE_TRANSACTIONS:
        case CYP_AST_CREATE_INDEX:
        case CYP_AST_DROP_INDEX:
        case CYP_AST_SHOW_INDEXES:
        case CYP_AST_SHOW_FUNCTIONS:
        case CYP_AST_SHOW_PROCEDURES:
        case CYP_AST_SHOW_SETTINGS:
        case CYP_AST_CREATE_DATABASE:
        case CYP_AST_DROP_DATABASE:
        case CYP_AST_SHOW_DATABASES:
        case CYP_AST_CREATE_PROCEDURE:
        case CYP_AST_DROP_PROCEDURE:
        case CYP_AST_ANALYZE_GRAPH:
        case CYP_AST_USE_GRAPH:
            /* Schema DDL / utility — no variable bindings to analyze */
            break;

        default:
            analyzer_error(a, "Unknown clause type in analysis",
                           clause->line, clause->column);
            break;
    }

    a->scope_narrowed_by_with = was_with;
}

static void
analyze_single_query(CypherAnalyzer *a, CypherAstSingleQuery *sq)
{
    int i;
    bool has_return = false;
    bool has_updating = false;

    for (i = 0; i < sq->clauses.count; i++)
    {
        CypherAstNode *clause = sq->clauses.items[i];

        analyze_clause(a, clause);
        if (a->had_error)
            return;

        /* Track clause types for validation */
        if (clause->tag == CYP_AST_RETURN)
            has_return = true;
        if (clause->tag == CYP_AST_CREATE || clause->tag == CYP_AST_MERGE ||
            clause->tag == CYP_AST_DELETE || clause->tag == CYP_AST_SET ||
            clause->tag == CYP_AST_REMOVE || clause->tag == CYP_AST_FOREACH ||
            clause->tag == CYP_AST_CALL_SUBQUERY ||
            clause->tag == CYP_AST_CREATE_CONSTRAINT ||
            clause->tag == CYP_AST_DROP_CONSTRAINT ||
            clause->tag == CYP_AST_SHOW_CONSTRAINTS ||
            clause->tag == CYP_AST_SHOW_TRANSACTIONS ||
            clause->tag == CYP_AST_TERMINATE_TRANSACTIONS ||
            clause->tag == CYP_AST_CREATE_INDEX ||
            clause->tag == CYP_AST_DROP_INDEX ||
            clause->tag == CYP_AST_SHOW_INDEXES ||
            clause->tag == CYP_AST_SHOW_FUNCTIONS ||
            clause->tag == CYP_AST_SHOW_PROCEDURES ||
            clause->tag == CYP_AST_SHOW_SETTINGS ||
            clause->tag == CYP_AST_CREATE_DATABASE ||
            clause->tag == CYP_AST_DROP_DATABASE ||
            clause->tag == CYP_AST_SHOW_DATABASES ||
            clause->tag == CYP_AST_ANALYZE_GRAPH)
            has_updating = true;
    }

    /* A query part must have either RETURN or an updating clause */
    (void) has_return;
    (void) has_updating;
}

/* ============================================================================
 * Public Analyzer API
 * ============================================================================ */

bool
cypher_analyze(CypherAstNode *ast, CypherVarTable *out_vars,
               MemoryContext ctx, char **error_msg)
{
    CypherAnalyzer a;
    CypherAstQuery *query;
    MemoryContext old_ctx;
    int i;
    /* The one-shot settings for this call, taken before anything here can
     * raise: one left set by an error would be read by the next analysis
     * in this session (the hidden names point into the caller's stack). */
    NameList   *outer_hidden = g_analyze_outer_hidden;
    int         base_layer = g_analyze_base_layer;

    g_analyze_outer_hidden = NULL;
    g_analyze_base_layer = 0;

    old_ctx = MemoryContextSwitchTo(ctx);

    a.ctx = ctx;
    a.error_msg = NULL;
    a.had_error = false;
    a.in_aggregate = false;
    a.aggregate_depth = 0;
    a.allow_scalar_graph_rebind = false;
    a.in_create_pattern = false;
    a.in_merge_pattern = false;
    a.create_path_has_rel = false;
    a.scope_narrowed_by_with = false;
    a.prev_with_aliases = NULL;
    a.prev_with_alias_count = 0;
    a.expr_depth = 0;
    memset(&a.scope_hidden, 0, sizeof(a.scope_hidden));
    memset(&a.where_hidden, 0, sizeof(a.where_hidden));
    memset(&a.where_locals, 0, sizeof(a.where_locals));
    memset(&a.expr_locals, 0, sizeof(a.expr_locals));
    memset(&a.base_layer, 0, sizeof(a.base_layer));
    memset(&a.outer_hidden, 0, sizeof(a.outer_hidden));
    if (outer_hidden != NULL)
    {
        for (i = 0; i < outer_hidden->count; i++)
            name_list_add(&a.outer_hidden, outer_hidden->names[i]);
    }

    /*
     * If out_vars has pre-seeded entries (e.g. from correlated CALL {}
     * import context), copy them into the analyzer's var table so the
     * inner query can reference imported outer variables.
     */
    if (out_vars && out_vars->count > 0)
    {
        cypher_var_table_copy(&a.vars, out_vars);
        for (i = 0; i < base_layer && i < a.vars.count; i++)
            name_list_add(&a.base_layer, a.vars.entries[i].name);
    }
    else
    {
        cypher_var_table_init(&a.vars);
    }

    if (ast == NULL || ast->tag != CYP_AST_QUERY)
    {
        a.had_error = true;
        a.error_msg = pstrdup("Expected Query node at top level");
        MemoryContextSwitchTo(old_ctx);
        if (error_msg)
            *error_msg = a.error_msg;
        return false;
    }

    query = (CypherAstQuery *) ast;

    /* SyntaxError InvalidClauseComposition: a query may not mix
     * UNION and UNION ALL.  All UNION joins must agree on whether
     * they are ALL or not (Union3 [1][2]). */
    if (query->union_count > 1 && query->union_all != NULL)
    {
        bool first = query->union_all[0];
        int u;
        for (u = 1; u < query->union_count; u++)
        {
            if (query->union_all[u] != first)
            {
                a.had_error = true;
                a.error_msg = pstrdup(
                    "SyntaxError: InvalidClauseComposition — cannot "
                    "mix UNION and UNION ALL in the same query");
                MemoryContextSwitchTo(old_ctx);
                if (error_msg)
                    *error_msg = a.error_msg;
                return false;
            }
        }
    }

    /* SyntaxError DifferentColumnsInUnion: every part of a UNION
     * (or UNION ALL) must project the same column names.  NEXT and
     * EXCEPT/INTERSECT joins use different semantics (NEXT pipes one
     * part's rows into the next, and EXCEPT/INTERSECT are not checked
     * here), so only UNION boundaries are checked.
     * (Union1 [5], Union2 [5]). */
    if (query->parts.count > 1 && query->union_count >= 1 &&
        query->set_ops != NULL)
    {
        int p;
        CypherAstReturn *first_ret = NULL;
        bool only_unions = true;
        int u;
        for (u = 0; u < query->union_count; u++)
        {
            if (query->set_ops[u] != CYP_SETOP_UNION &&
                query->set_ops[u] != CYP_SETOP_UNION_ALL)
            {
                only_unions = false;
                break;
            }
        }
        if (!only_unions)
            goto skip_union_column_check;

        for (p = 0; p < query->parts.count; p++)
        {
            CypherAstSingleQuery *sq;
            CypherAstReturn *ret = NULL;
            int ci;
            if (query->parts.items[p]->tag != CYP_AST_SINGLE_QUERY)
                continue;
            sq = (CypherAstSingleQuery *) query->parts.items[p];
            for (ci = sq->clauses.count - 1; ci >= 0; ci--)
            {
                if (sq->clauses.items[ci]->tag == CYP_AST_RETURN)
                {
                    ret = (CypherAstReturn *) sq->clauses.items[ci];
                    break;
                }
            }
            if (ret == NULL)
                continue;
            if (first_ret == NULL)
            {
                first_ret = ret;
                continue;
            }
            /* Both must have same number of items and matching
             * inferred / explicit column names.  RETURN * is treated
             * as a wildcard that cannot be statically checked, so skip
             * if either uses *. */
            if (first_ret->return_star || ret->return_star)
                continue;
            if (first_ret->items.count != ret->items.count)
            {
                a.had_error = true;
                a.error_msg = pstrdup(
                    "SyntaxError: DifferentColumnsInUnion — UNION "
                    "branches must project the same number of columns");
                MemoryContextSwitchTo(old_ctx);
                if (error_msg)
                    *error_msg = a.error_msg;
                return false;
            }
            {
                int ci2;
                for (ci2 = 0; ci2 < first_ret->items.count; ci2++)
                {
                    CypherAstReturnItem *fi =
                        (CypherAstReturnItem *) first_ret->items.items[ci2];
                    CypherAstReturnItem *gi =
                        (CypherAstReturnItem *) ret->items.items[ci2];
                    const char *f_name = fi->alias;
                    const char *g_name = gi->alias;
                    /* Implicit alias: bare IDENT or PROP_ACCESS prop_name */
                    if (f_name == NULL && fi->expr &&
                        fi->expr->tag == CYP_AST_IDENT)
                        f_name = ((CypherAstIdent *) fi->expr)->name;
                    if (f_name == NULL && fi->expr &&
                        fi->expr->tag == CYP_AST_PROP_ACCESS)
                        f_name = ((CypherAstPropAccess *) fi->expr)->prop_name;
                    if (g_name == NULL && gi->expr &&
                        gi->expr->tag == CYP_AST_IDENT)
                        g_name = ((CypherAstIdent *) gi->expr)->name;
                    if (g_name == NULL && gi->expr &&
                        gi->expr->tag == CYP_AST_PROP_ACCESS)
                        g_name = ((CypherAstPropAccess *) gi->expr)->prop_name;
                    if (f_name == NULL || g_name == NULL ||
                        strcmp(f_name, g_name) != 0)
                    {
                        a.had_error = true;
                        a.error_msg = pstrdup(
                            "SyntaxError: DifferentColumnsInUnion — "
                            "UNION branches must project columns with "
                            "matching names");
                        MemoryContextSwitchTo(old_ctx);
                        if (error_msg)
                            *error_msg = a.error_msg;
                        return false;
                    }
                }
            }
        }
    }
skip_union_column_check:

    {
        CypherVarTable import_vars;
        CypherVarTable *arm_vars = NULL;    /* each finished arm's table */
        int            n_arm_vars = 0;
        bool           have_imports = false;

        cypher_var_table_init(&import_vars);

        /* Save pre-seeded imports so UNION branches can re-seed them: a
         * table of their own, which no arm's additions reach. */
        if (out_vars && out_vars->count > 0)
        {
            cypher_var_table_copy(&import_vars, &a.vars);
            have_imports = true;
        }

        /*
         * NEXT rewrite: merge NEXT-connected parts into a single query.
         * Convert "RETURN x AS val NEXT RETURN val * 10 AS result" into
         * a single query: "WITH x AS val RETURN val * 10 AS result".
         * This converts the first part's RETURN to WITH and appends
         * the second part's clauses.
         */
        {
            int merge_i = 0;
            while (merge_i < query->parts.count - 1)
            {
                if (query->set_ops && query->set_ops[merge_i] == CYP_SETOP_NEXT)
                {
                    CypherAstSingleQuery *sq1 =
                        (CypherAstSingleQuery *) query->parts.items[merge_i];
                    CypherAstSingleQuery *sq2 =
                        (CypherAstSingleQuery *) query->parts.items[merge_i + 1];
                    int ci, ci2;

                    /* Convert first part's RETURN to WITH */
                    for (ci = 0; ci < sq1->clauses.count; ci++)
                    {
                        if (sq1->clauses.items[ci]->tag == CYP_AST_RETURN)
                        {
                            sq1->clauses.items[ci]->tag = CYP_AST_WITH;
                            break;
                        }
                    }

                    /* Append second part's clauses to first part, the
                     * list growing in the statement's own memory: a
                     * subquery's body is analyzed again for each outer
                     * row, after the memory of this analysis is gone. */
                    {
                        MemoryContext tree_ctx =
                            MemoryContextSwitchTo(GetMemoryChunkContext(sq1));

                        for (ci2 = 0; ci2 < sq2->clauses.count; ci2++)
                            cypher_ast_list_append(&sq1->clauses,
                                                   sq2->clauses.items[ci2]);
                        MemoryContextSwitchTo(tree_ctx);
                    }

                    /* Remove the merged part and its set_op */
                    {
                        int j;
                        for (j = merge_i + 1; j < query->parts.count - 1; j++)
                            query->parts.items[j] = query->parts.items[j + 1];
                        query->parts.count--;

                        for (j = merge_i; j < query->union_count - 1; j++)
                        {
                            query->set_ops[j] = query->set_ops[j + 1];
                            query->union_all[j] = query->union_all[j + 1];
                        }
                        query->union_count--;
                    }
                    /* Don't increment — check if next part is also NEXT */
                }
                else
                {
                    merge_i++;
                }
            }
        }

        if (query->parts.count > 1)
            arm_vars = palloc0((query->parts.count - 1) * sizeof(CypherVarTable));

        for (i = 0; i < query->parts.count; i++)
        {
            CypherAstSingleQuery *sq;

            if (query->parts.items[i]->tag != CYP_AST_SINGLE_QUERY)
            {
                a.had_error = true;
                a.error_msg = pstrdup("Expected SingleQuery node");
                break;
            }

            sq = (CypherAstSingleQuery *) query->parts.items[i];

            /* For UNION/EXCEPT/INTERSECT, each part starts fresh
             * but re-seeds imported variables from correlated CALL {}.
             * The finished arm keeps its own table for the merge, and the
             * next arm starts from a copy of the imports of its own. */
            if (i > 0)
            {
                cypher_var_table_move(&arm_vars[n_arm_vars++], &a.vars);
                if (have_imports)
                    cypher_var_table_copy(&a.vars, &import_vars);
                a.scope_hidden.count = 0;
                a.expr_locals.count = 0;
            }

            analyze_single_query(&a, sq);
            if (a.had_error)
                break;
        }

        MemoryContextSwitchTo(old_ctx);

        /*
         * For multi-part (set operation) queries, merge variable tables
         * from all branches.  Each UNION branch may introduce different
         * variable names (e.g., branch 1 uses `n`, branch 2 uses `m`).
         * Every one must be resolvable at runtime, so the last branch's
         * table takes each earlier branch's names it does not hold.
         */
        if (out_vars)
        {
            int ai, fi;

            for (ai = 0; ai < n_arm_vars; ai++)
                for (fi = 0; fi < arm_vars[ai].count; fi++)
                {
                    int existing = cypher_var_table_lookup(
                        &a.vars, arm_vars[ai].entries[fi].name);
                    if (existing < 0)
                        cypher_var_table_add(&a.vars,
                                             arm_vars[ai].entries[fi].name,
                                             arm_vars[ai].entries[fi].kind);
                }
            cypher_var_table_move(out_vars, &a.vars);
        }
    }

    if (error_msg)
        *error_msg = a.error_msg;

    return !a.had_error;
}
