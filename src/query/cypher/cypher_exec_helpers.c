/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_exec_helpers.c - the SQL text the Cypher executor's emitters share
 *
 * The executor runs most clauses as SQL it writes against the graph
 * tables (the SQL path).  This file holds the pieces that SQL shares:
 * label and edge-type filters, the statement's scope as SQL, inline
 * property maps and pushed-down WHERE predicates, array literals built
 * from keys, and the small store probes (an inline {id: N}, the top-k sort
 * key) that let an emitter narrow its SQL to known node ids.  The callers
 * are cypher_exec.c, cypher_exec_traverse.c, cypher_exec_agg.c and
 * cypher_exec_mutate.c.
 */

#include "postgres.h"

#include <math.h>

#include "access/relation.h"
#include "catalog/namespace.h"
#include "executor/spi.h"
#include "utils/inval.h"
#include "utils/rel.h"
#include "catalog/pg_type_d.h"
#include "utils/acl.h"
#include "utils/builtins.h"
#include "utils/json.h"
#include "utils/jsonb.h"
#include "utils/memutils.h"
#include "miscadmin.h"

#include "cypher_ast.h"
#include "cypher_plan.h"
#include "cypher_exec.h"
#include "cypher_exec_helpers.h"
#include "plexaridb.h"
#include "graph_constraints.h"
#include "pdb_error_codes.h"

#include <errno.h>
#include <stdlib.h>
#include <string.h>

/* The executing statement's parameters, set by cypher_exec.c.  They hold
 * the caller's own parameters and the reserved `_pdb_lit_N` ones that the
 * literal normalizer (which replaces a statement's literals with
 * parameters so one cached plan serves many values) adds.  An SQL emitter
 * that meets a CYP_AST_PARAM reads its value from here with
 * cypher_jsonb_get_field. */
extern Datum cypher_current_lit_params;
extern bool  cypher_current_lit_params_null;
/* From cypher_expr.c: walks JSONB to extract a value by key.  Returns
 * a JSONB Datum (singleton object's value-as-jsonb) or 0 when missing. */
extern Datum cypher_jsonb_get_field(Datum jsonb_datum, const char *key);

/* Resolve a `pdb_sql($param)` argument to its SQL text while the SQL is
 * being written.  Looks up `param_name` in cypher_current_lit_params
 * (set by pdb_cypher from the caller's parameters and the literal
 * normalizer's _pdb_lit_N values) and expects a string.  Returns the
 * text; raises an error when the parameter is missing or not a string,
 * so the caller sees why instead of getting a silently unfiltered result.
 *
 * The returned pointer lives in the current memory context.  Caller
 * doesn't pfree — the lifetime extends through SQL build + execute. */
const char *
resolve_pdb_sql_param(const char *param_name)
{
    Datum field;
    Jsonb *jb;

    if (cypher_current_lit_params_null
        || DatumGetPointer(cypher_current_lit_params) == NULL)
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_PARAMETER),
                 errmsg("pdb_sql($%s): no parameters provided to pdb_cypher()",
                        param_name)));

    field = cypher_jsonb_get_field(cypher_current_lit_params, param_name);
    if (DatumGetPointer(field) == NULL)
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_PARAMETER),
                 errmsg("pdb_sql($%s): parameter not found", param_name)));

    jb = DatumGetJsonbP(field);
    if (!JsonContainerIsScalar(&jb->root))
        ereport(ERROR,
                (errcode(ERRCODE_DATATYPE_MISMATCH),
                 errmsg("pdb_sql($%s): parameter must be a string", param_name)));

    {
        JsonbIterator *it = JsonbIteratorInit(&jb->root);
        JsonbValue v;
        JsonbIteratorToken tok;
        while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            if (tok == WJB_ELEM && v.type == jbvString)
                return pnstrdup(v.val.string.val, v.val.string.len);
        }
    }
    ereport(ERROR,
            (errcode(ERRCODE_DATATYPE_MISMATCH),
             errmsg("pdb_sql($%s): parameter must be a string", param_name)));
    return NULL; /* unreachable */
}

/*
 * The text of a pdb_sql(...) marker, to inline into the engine's SQL: the
 * literal the planner captured, or the parameter it names, checked
 * (cypher_sql_text_checked) -- in a restricted session
 * (pdb_session_restricted; plexaridb.allowed_operations is one of its
 * settings) under the scoped policy, else as one SELECT alone.  The text
 * runs as SQL inside the engine's own statement, as the session's user, and
 * the check is what keeps it there.  Every site that inlines the text gets
 * it here, and places it inside parentheses (check-function-policy.sh).
 */
const char *
cypher_raw_sql_text(const char *literal, const char *param_name)
{
    return cypher_sql_text_checked(literal != NULL ? literal
                                   : resolve_pdb_sql_param(param_name),
                                   pdb_session_restricted() ? CYPHER_SQL_TEXT_SCOPED
                                   : CYPHER_SQL_TEXT_OPEN);
}

/* Resolve a CYP_AST_PARAM node to its current JSONB value via the
 * parameters cypher_exec_statement installed for the executing
 * statement.  *out_v receives the value; the caller can inspect
 * out_v->type and dispatch to the appropriate emit form.  Returns true
 * on success.
 *
 * A caller's own `$name` that has no value, or whose value is not a
 * scalar, returns false: the caller treats it as "predicate not
 * pushable through this emitter", and the Filter, which keeps every
 * predicate over such a name, answers it.  A reserved `_pdb_lit_N`
 * name with no value raises instead: the planner strips its predicate
 * from the Filter, so declining here would drop the predicate and
 * widen the scan to every row it was meant to exclude. */
bool
resolve_param_value(CypherAstNode *node, JsonbValue *out_v)
{
    CypherAstParam *param;
    Datum           field = (Datum) 0;
    Jsonb          *jb;
    JsonbIterator  *it;
    JsonbIteratorToken tok;

    if (!node || node->tag != CYP_AST_PARAM)
        return false;

    param = (CypherAstParam *) node;
    if (!cypher_current_lit_params_null
        && DatumGetPointer(cypher_current_lit_params) != NULL
        && param->name != NULL)
        field = cypher_jsonb_get_field(cypher_current_lit_params, param->name);
    if (DatumGetPointer(field) == NULL)
    {
        if (param->name != NULL
            && strncmp(param->name, PDB_LIT_PARAM_PREFIX,
                       strlen(PDB_LIT_PARAM_PREFIX)) == 0)
            ereport(ERROR,
                    (errcode(ERRCODE_UNDEFINED_PARAMETER),
                     errmsg("cypher: parameter $%s has no value in this execution",
                            param->name),
                     errdetail("Names starting with \"%s\" hold a statement's "
                               "own literals; a predicate over one that has "
                               "no value is refused rather than dropped.",
                               PDB_LIT_PARAM_PREFIX)));
        return false;
    }

    jb = DatumGetJsonbP(field);

    /* A list or a map is not a scalar: its first element is not its value
     * (`n.k = $k` with $k = [3, 1] is no test of 3).  A statement's own
     * literal is only ever bound to a scalar, so a container under a
     * reserved name is refused rather than declined. */
    if (!JB_ROOT_IS_SCALAR(jb))
    {
        if (param->name != NULL
            && strncmp(param->name, PDB_LIT_PARAM_PREFIX,
                       strlen(PDB_LIT_PARAM_PREFIX)) == 0)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("cypher: parameter $%s holds a list or a map",
                            param->name),
                     errdetail("Names starting with \"%s\" hold a statement's "
                               "own scalar literals.",
                               PDB_LIT_PARAM_PREFIX)));
        return false;
    }

    it = JsonbIteratorInit(&jb->root);
    while ((tok = JsonbIteratorNext(&it, out_v, true)) != WJB_DONE)
    {
        if (tok == WJB_VALUE || tok == WJB_ELEM)
            return true;
    }
    return false;
}

/* ============================================================================
 * Array literals built from keys
 *
 * A key or label written into a text[] literal is one element whatever it
 * holds.  Each element is written as array_out prints it: bare when it can
 * be, double-quoted with \ and " escaped when it is empty, is the word NULL
 * (any case), or holds a quote, a backslash, a brace, the comma delimiter
 * or whitespace -- where a bare element would be split, trimmed or read as
 * a null.  A plain key keeps its plain text, so the SQL for an ordinary
 * path does not change.  Every array literal built from a key or a label
 * goes through sb_append_array_element (scripts/check-key-paths.sh).
 * ============================================================================ */

static void
sb_append_array_element(StringInfo sb, const char *s)
{
    bool        quote = (*s == '\0' || pg_strcasecmp(s, "NULL") == 0);
    const char *c;

    for (c = s; *c && !quote; c++)
    {
        if (*c == '"' || *c == '\\' || *c == '{' || *c == '}' || *c == ',' ||
            *c == ' ' || *c == '\t' || *c == '\n' || *c == '\r' ||
            *c == '\f' || *c == '\v')
            quote = true;
    }
    if (!quote)
    {
        appendStringInfoString(sb, s);
        return;
    }
    appendStringInfoChar(sb, '"');
    for (c = s; *c; c++)
    {
        if (*c == '\\' || *c == '"')
            appendStringInfoChar(sb, '\\');
        appendStringInfoChar(sb, *c);
    }
    appendStringInfoChar(sb, '"');
}

/*
 * The text[] path for jsonb_set / #> over the given keys, as a SQL literal
 * ready to interpolate: '{k1,k2}' with each key one element, the whole
 * quoted with quote_literal_cstr.
 */
char *
jsonb_path_literal(const char *const *keys, int nkeys)
{
    StringInfoData path;
    char       *quoted;
    int         i;

    initStringInfo(&path);
    appendStringInfoChar(&path, '{');
    for (i = 0; i < nkeys; i++)
    {
        if (i > 0)
            appendStringInfoChar(&path, ',');
        sb_append_array_element(&path, keys[i]);
    }
    appendStringInfoChar(&path, '}');
    quoted = quote_literal_cstr(path.data);
    pfree(path.data);
    return quoted;
}

/* ============================================================================
 * Edge Type Filter Helpers
 *
 * Generate SQL conditions for single or multi-type edge filters.
 * - append_edge_type_filter: appends " AND alias.edge_type ..." to sql
 * - append_edge_type_cond: appends bare "alias.edge_type ..." (no AND prefix)
 * ============================================================================ */

void
append_edge_type_filter(StringInfo sql, const char *alias,
                        char **edge_types, int edge_type_count)
{
    if (edge_type_count == 0)
        return;

    /* Quote each edge_type via quote_literal_cstr so backtick-quoted
     * Cypher identifiers containing ' or other SQL specials (e.g.
     * MATCH ()-[:`X' OR 1=1 --`]->() ) can't break out of the literal
     * and inject SQL into the generated WHERE clause. */
    if (edge_type_count == 1)
    {
        char *q = quote_literal_cstr(edge_types[0]);
        appendStringInfo(sql, " AND %s.edge_type = %s", alias, q);
        pfree(q);
    }
    else
    {
        int i;
        appendStringInfo(sql, " AND %s.edge_type IN (", alias);
        for (i = 0; i < edge_type_count; i++)
        {
            char *q = quote_literal_cstr(edge_types[i]);
            if (i > 0)
                appendStringInfoChar(sql, ',');
            appendStringInfoString(sql, q);
            pfree(q);
        }
        appendStringInfoChar(sql, ')');
    }
}

void
append_edge_type_cond(StringInfo sql, const char *alias,
                      char **edge_types, int edge_type_count)
{
    if (edge_type_count == 1)
    {
        char *q = quote_literal_cstr(edge_types[0]);
        appendStringInfo(sql, "%s.edge_type = %s", alias, q);
        pfree(q);
    }
    else if (edge_type_count > 1)
    {
        int i;
        appendStringInfo(sql, "%s.edge_type IN (", alias);
        for (i = 0; i < edge_type_count; i++)
        {
            char *q = quote_literal_cstr(edge_types[i]);
            if (i > 0)
                appendStringInfoChar(sql, ',');
            appendStringInfoString(sql, q);
            pfree(q);
        }
        appendStringInfoChar(sql, ')');
    }
}

/* ============================================================================
 * Node Label Filter Helpers
 *
 * Generate SQL conditions for multi-label node filters.
 * Uses array containment (@>) on node_labels TEXT[] column.
 * MATCH (n:A:B) matches nodes that have BOTH labels A and B.
 * ============================================================================ */

/* Check if a comma-separated labels string contains a specific label.
 * Used for post-filter label matching in BFS/DFS when the result is a
 * CSV string from array_to_string(node_labels, ','). */
bool
csv_contains_label(const char *csv, const char *label)
{
    char *copy, *saveptr, *token;
    bool found = false;

    if (!csv || !label)
        return false;

    copy = pstrdup(csv);
    for (token = strtok_r(copy, ",", &saveptr);
         token != NULL;
         token = strtok_r(NULL, ",", &saveptr))
    {
        if (strcmp(token, label) == 0)
        {
            found = true;
            break;
        }
    }
    pfree(copy);
    return found;
}

void
append_label_filter(StringInfo sql, const char *col_expr,
                    char **labels, int label_count)
{
    int i;
    int pos_count = 0;
    bool has_negated = false;
    bool has_wildcard = false;

    /* Handle !Label (negation) and %Label (wildcard) prefixes.
     * Positive labels: AND col @> ARRAY['A','B']::text[]
     * Negated labels:  AND NOT col @> ARRAY['X']::text[]
     * Wildcard labels: AND node_type LIKE 'prefix%' */

    /* First pass: emit positive labels */
    for (i = 0; i < label_count; i++)
    {
        if (labels[i][0] == '!')
            has_negated = true;
        else if (labels[i][0] == '%')
            has_wildcard = true;
        else
            pos_count++;
    }

    /* Containment is ALL-of, so this is one containment test per positive
     * label, AND-ed.  It walks the list itself, rather than calling the
     * list form, because it skips the entries prefixed with ! or %. */
    if (pos_count > 0)
    {
        for (i = 0; i < label_count; i++)
        {
            if (labels[i][0] != '!' && labels[i][0] != '%')
            {
                char *q = quote_literal_cstr(labels[i]);

                append_label_cont_and(sql, col_expr, q);
                pfree(q);
            }
        }
    }

    /* Second pass: emit negated labels */
    if (has_negated)
    {
        for (i = 0; i < label_count; i++)
        {
            if (labels[i][0] == '!')
            {
                char *q = quote_literal_cstr(labels[i] + 1);

                append_label_cont_not(sql, col_expr, q);
                pfree(q);
            }
        }
    }

    /* Third pass: emit wildcard labels (uses node_type column).  LIKE
     * pattern is treated as a single literal — the trailing %% in the
     * generated SQL is the LIKE wildcard, NOT a printf escape, so the
     * wildcard is concatenated outside the quoted literal. */
    if (has_wildcard)
    {
        for (i = 0; i < label_count; i++)
        {
            if (labels[i][0] == '%')
            {
                StringInfoData pat;
                char *q;
                initStringInfo(&pat);
                appendStringInfoString(&pat, labels[i] + 1);
                appendStringInfoChar(&pat, '%');
                q = quote_literal_cstr(pat.data);
                pfree(pat.data);

                /* Replace col_expr with node_type for LIKE matching.
                 * col_expr is typically "n.node_labels" — derive table alias. */
                {
                    const char *dot = strchr(col_expr, '.');
                    if (dot)
                    {
                        char alias[64];
                        int alias_len = dot - col_expr;
                        if (alias_len > 62) alias_len = 62;
                        memcpy(alias, col_expr, alias_len);
                        alias[alias_len] = '\0';
                        appendStringInfo(sql, " AND %s.node_type LIKE %s",
                                         alias, q);
                    }
                    else
                    {
                        appendStringInfo(sql, " AND node_type LIKE %s", q);
                    }
                }
                pfree(q);
            }
        }
    }
}

/* ============================================================================
 * The label predicate is decided HERE, and nowhere else.
 *
 * The spelling is array containment on the node's own column:
 *
 *     <col> @> ARRAY['X']::text[]
 *
 * the text the planner, the plan cache and the node scan's mapped probe
 * (exec_scan_nodes in cypher_exec.c, which splices this predicate into a
 * probe query) see.  pdb_nodes is on pdb_graph_am, and pdb_nodes_labels
 * (pdb_graph_idx over node_labels) answers the containment from the
 * store's label-keyed section, streaming in id order and rechecked on the
 * fetched row.  Every emitter routes through these functions, so a change
 * to how the label predicate is spelled is one edit here.
 *
 * The outer reference is whatever column expression the caller passed,
 * never a hard-coded alias, because the mapped probe splices the same
 * predicate bytes into a subquery whose table carries a different alias.
 *
 * Containment is ALL-of and overlap is ANY-of, so they stay separate:
 * MATCH (n:A:B) asks for containment, while the scope's allowed-label list
 * asks for overlap (a node carrying any allowed label is visible), and
 * folding them together would change what one of them returns.  One shape
 * is NOT an emitter and must never be routed through here: the SET
 * expression in cypher_exec_mutate.c is an idempotence guard, not a
 * filter.
 * ============================================================================ */

/* "'a','b']::text[]" -- the shared tail of the ARRAY[...] literals below;
 * the head differs by operator and by whether a leading AND is wanted. */
static void
append_label_array_tail(StringInfo sql, char **labels, int label_count)
{
    int i, emitted = 0;

    for (i = 0; i < label_count; i++)
    {
        char *q = quote_literal_cstr(labels[i]);

        if (emitted > 0)
            appendStringInfoChar(sql, ',');
        appendStringInfoString(sql, q);
        pfree(q);
        emitted++;
    }
    appendStringInfoString(sql, "]::text[]");
}

/* " AND <col> @> ARRAY[<quoted>]::text[]" -- the common single-label filter,
 * and by count the shape most of the engine emits. */
void
append_label_cont_and(StringInfo sql, const char *col_expr,
                      const char *quoted_label)
{
    appendStringInfo(sql, " AND %s @> ARRAY[%s]::text[]", col_expr, quoted_label);
}

/* " AND <alias>.node_labels @> ARRAY[<quoted>]::text[]", or the un-aliased
 * column when alias is NULL.  Callers whose alias is a runtime string use
 * this rather than composing the column expression into a buffer: a fixed
 * buffer would truncate a long alias where the format string never could. */
void
append_label_cont_and_alias(StringInfo sql, const char *alias,
                            const char *quoted_label)
{
    if (alias == NULL)
        appendStringInfo(sql, " AND node_labels @> ARRAY[%s]::text[]",
                         quoted_label);
    else
        appendStringInfo(sql, " AND %s.node_labels @> ARRAY[%s]::text[]",
                         alias, quoted_label);
}

/* "<col> @> ARRAY[<quoted>]::text[]" -- one already-quoted label, no leading
 * AND, for a caller that has opened its own WHERE.
 *
 * Convention across this family: the single-label entry points take a label
 * the caller has ALREADY quoted (every one of them had a quote_literal_cstr
 * result in hand), while the list entry points take raw labels and quote
 * them.  Stated here because the mixture is otherwise a trap. */
void
append_label_cont_bare_q(StringInfo sql, const char *col_expr,
                         const char *quoted_label)
{
    appendStringInfo(sql, "%s @> ARRAY[%s]::text[]", col_expr, quoted_label);
}

/* The same predicate without the ::text[] cast, for the one caller that
 * spells it this way (cypher_exec_agg.c).  The planner infers the cast, so
 * the two spellings are equivalent. */
void
append_label_cont_and_nocast(StringInfo sql, const char *col_expr,
                             const char *quoted_label)
{
    appendStringInfo(sql, " AND %s @> ARRAY[%s]", col_expr, quoted_label);
}

/* "<col> @> ARRAY[a,b]::text[]" with NO leading AND: one disjunct of an
 * OR-group, or a WHERE the caller has already opened. */
void
append_label_cont_bare(StringInfo sql, const char *col_expr,
                       char **labels, int label_count)
{
    appendStringInfo(sql, "%s @> ARRAY[", col_expr);
    append_label_array_tail(sql, labels, label_count);
}

/* " AND <col> @> ARRAY[a,b]::text[]" for a whole AND-group of labels. */
void
append_label_cont_and_list(StringInfo sql, const char *col_expr,
                           char **labels, int label_count)
{
    appendStringInfoString(sql, " AND ");
    append_label_cont_bare(sql, col_expr, labels, label_count);
}

/* " AND NOT COALESCE(<col> @> ARRAY[<quoted>]::text[], false)" -- a !Label.
 * The COALESCE KEEPS a node whose array is NULL: such a node does not carry
 * the label, so !Label matches it, where a bare NOT over the NULL
 * containment would be NULL and drop the row. */
void
append_label_cont_not(StringInfo sql, const char *col_expr,
                      const char *quoted_label)
{
    appendStringInfo(sql, " AND NOT COALESCE(%s @> ARRAY[%s]::text[], false)",
                     col_expr, quoted_label);
}

/* One label of a node pattern over <alias>: "L" a node with L, "!L" a
 * node without it, "%P" a node whose type matches P% (append_label_filter
 * reads the three the same way). */
static void
append_node_label_atom_sql(StringInfo sql, const char *alias, const char *label)
{
    char       *q;

    if (label[0] == '%')
    {
        q = quote_literal_cstr(psprintf("%s%%", label + 1));
        appendStringInfo(sql, "%s.node_type LIKE %s", alias, q);
    }
    else if (label[0] == '!')
    {
        q = quote_literal_cstr(label + 1);
        appendStringInfo(sql, "NOT COALESCE(%s.node_labels @> ARRAY[%s]::text[], false)",
                         alias, q);
    }
    else
    {
        q = quote_literal_cstr(label);
        appendStringInfo(sql, "%s.node_labels @> ARRAY[%s]::text[]", alias, q);
    }
    pfree(q);
}

/* One AND-group of label names (CypherAstLiteralString), parenthesized. */
static void
append_node_label_group_sql(StringInfo sql, const char *alias,
                            const CypherAstList *labels)
{
    int         li;
    bool        any = false;

    appendStringInfoChar(sql, '(');
    for (li = 0; li < labels->count; li++)
    {
        const CypherAstNode *l = labels->items[li];

        if (l == NULL || l->tag != CYP_AST_LITERAL_STRING)
            continue;
        if (any)
            appendStringInfoString(sql, " AND ");
        append_node_label_atom_sql(sql, alias,
                                   ((const CypherAstLiteralString *) l)->value);
        any = true;
    }
    if (!any)
        appendStringInfoString(sql, "true");
    appendStringInfoChar(sql, ')');
}

/*
 * " AND (...)" for a node pattern's whole label expression over <alias>
 * (a pdb_nodes row): its one AND-group, or its AND-groups OR'd
 * (:A|B&C).  Nothing when the pattern names no label.  A renderer of a
 * node pattern that reads np->labels alone drops a disjunction, which the
 * parser keeps in np->label_or_groups instead.
 */
void
append_node_pattern_labels_sql(StringInfo sql, const char *alias,
                               const CypherAstNodePattern *np)
{
    int         gi;

    if (np->label_or_groups.count == 0)
    {
        if (np->labels.count == 0)
            return;
        appendStringInfoString(sql, " AND ");
        append_node_label_group_sql(sql, alias, &np->labels);
        return;
    }
    appendStringInfoString(sql, " AND (");
    for (gi = 0; gi < np->label_or_groups.count; gi++)
    {
        const CypherAstLiteralList *grp =
            (const CypherAstLiteralList *) np->label_or_groups.items[gi];

        if (gi > 0)
            appendStringInfoString(sql, " OR ");
        append_node_label_group_sql(sql, alias, &grp->elements);
    }
    appendStringInfoChar(sql, ')');
}

/* " AND <col> && ARRAY[a,b]::text[]" -- ANY-of, not containment, for the
 * scope's allowed-label list.  The section's header comment says why this
 * keeps a name of its own. */
void
append_label_overlap(StringInfo sql, const char *col_expr,
                     char **labels, int label_count)
{
    /* An empty list emits nothing, though an empty-array overlap would be
     * false.  Every caller checks for an empty list first, so this branch
     * is not reached. */
    if (label_count <= 0)
        return;
    appendStringInfo(sql, " AND %s && ARRAY[", col_expr);
    append_label_array_tail(sql, labels, label_count);
}

/* ============================================================================
 * The statement's scope as SQL
 *
 * One builder renders "this row is visible to the statement": the graph
 * membership (pdb_scope_clause) and the scoping settings -- the
 * label list (plexaridb.allowed_labels), the edge-type list
 * (plexaridb.allowed_edge_types), the node predicate (plexaridb.tenant_id
 * and plexaridb.acl_node_predicate, both applied) and the edge predicate
 * (plexaridb.acl_edge_predicate).
 *
 * Visible means:
 *   - a node: its labels overlap the label list, and the node predicate
 *     holds for it;
 *   - an edge: its type is in the type list, the edge predicate holds for
 *     it, and both endpoints are visible nodes -- the SQL path never
 *     yields an edge whose endpoint it hides, so no tier may count one.
 *
 * Every SQL emitter under src/query/cypher scopes each node or edge alias
 * it reads or writes through one of these forms, and nothing else there
 * calls pdb_scope_clause (scripts/check-scope-tiers.sh):
 *
 *   cypher_scope_clause        the alias is a whole pdb_nodes or pdb_edges
 *                              row -- a base-table read, a write target.
 *                              The predicate is evaluated over a projection
 *                              of that row, so a write's re-check of a
 *                              concurrently updated row evaluates it on the
 *                              version it writes.  The projection names
 *                              every column of the relation, so an alias
 *                              that lacks one raises rather than letting a
 *                              predicate column resolve outward.
 *   cypher_scope_clause_by_id  the alias exposes the id only (a derived
 *                              table): a primary-key probe of the base row.
 *   cypher_scope_filter        the scoping settings alone, on a whole row,
 *                              for a statement that handles membership
 *                              itself.
 *   cypher_scope_membership    the membership alone, deliberately unscoped:
 *                              a lock taken before a scoped read, a check
 *                              that refuses a write while any row stands in
 *                              its way.
 *   cypher_scope_clause_declined, cypher_scope_clause_param
 *                              the membership only, for a tier that declines
 *                              under any scope and for a prepared plan; each
 *                              raises if a scope is in force, so a tier that
 *                              failed to decline errors instead of answering
 *                              unscoped.
 *
 * The predicates name the row's columns unqualified: a node predicate the
 * columns of pdb_nodes, an edge predicate those of pdb_edges.  Each is
 * checked once per scope by preparing it against its relation, so a column
 * the relation lacks, or a qualified name, raises instead of correlating to
 * an outer query's column.  Every form emits AND-prefixed terms, as
 * pdb_scope_clause does: the caller places it where " AND <predicate>" is
 * valid.
 * ============================================================================ */

#define SCOPE_NODE_ROW "_pdb_sn"
#define SCOPE_EDGE_ROW "_pdb_se"

static bool
scope_has_node_filter(const CypherExecContext *ctx)
{
    return ctx->allowed_label_count > 0 ||
           (ctx->acl_node_predicate != NULL && ctx->acl_node_predicate[0] != '\0');
}

static bool
scope_has_edge_filter(const CypherExecContext *ctx)
{
    return ctx->allowed_edge_type_count > 0 ||
           (ctx->acl_edge_predicate != NULL && ctx->acl_edge_predicate[0] != '\0');
}

/* The columns of pdb_nodes and pdb_edges, quoted, for the row projection;
 * dropped on any invalidation of the relation (a column added or removed). */
typedef struct ScopeRelColumns
{
    Oid         relid;
    int         ncols;
    char      **cols;
} ScopeRelColumns;

static ScopeRelColumns scope_cols[2];
static bool scope_cols_callback = false;

static void
scope_cols_invalidate(Datum arg, Oid relid)
{
    int         i;

    (void) arg;
    for (i = 0; i < 2; i++)
        if (relid == InvalidOid || relid == scope_cols[i].relid)
            scope_cols[i].relid = InvalidOid;
}

static const ScopeRelColumns *
scope_rel_columns(PdbScopeKind kind)
{
    const char *relname = kind == PDB_SCOPE_NODE ? "pdb_nodes" : "pdb_edges";
    ScopeRelColumns *c = &scope_cols[kind == PDB_SCOPE_NODE ? 0 : 1];
    Oid         relid = RelnameGetRelid(relname);
    Relation    rel;
    TupleDesc   desc;
    MemoryContext old;
    int         i;

    if (!OidIsValid(relid))
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_TABLE),
                 errmsg("relation \"%s\" is not on the search path", relname)));
    if (c->relid == relid)
        return c;
    if (!scope_cols_callback)
    {
        CacheRegisterRelcacheCallback(scope_cols_invalidate, (Datum) 0);
        scope_cols_callback = true;
    }

    rel = relation_open(relid, AccessShareLock);
    desc = RelationGetDescr(rel);
    old = MemoryContextSwitchTo(TopMemoryContext);
    if (c->cols != NULL)
    {
        for (i = 0; i < c->ncols; i++)
            pfree(c->cols[i]);
        pfree(c->cols);
    }
    c->cols = palloc(sizeof(char *) * Max(desc->natts, 1));
    c->ncols = 0;
    for (i = 0; i < desc->natts; i++)
    {
        Form_pg_attribute att = TupleDescAttr(desc, i);

        if (att->attisdropped)
            continue;
        c->cols[c->ncols++] = pstrdup(quote_identifier(NameStr(att->attname)));
    }
    MemoryContextSwitchTo(old);
    relation_close(rel, AccessShareLock);
    c->relid = relid;
    return c;
}

static void
scope_check_errcontext(void *arg)
{
    errcontext("checking %s against its relation", (const char *) arg);
}

/* Prepare "SELECT 1 FROM <rel> AS <row alias> WHERE (<predicate>)": a
 * column the relation lacks, a qualified reference to any other name, or
 * a predicate that is not boolean raises here. */
static void
scope_check_one(const char *setting, const char *rel, const char *row_alias,
                const char *pred)
{
    ErrorContextCallback cb;
    SPIPlanPtr  plan;
    char       *sql = psprintf("SELECT 1 FROM %s AS %s WHERE (%s)",
                               rel, row_alias, pred);

    cb.callback = scope_check_errcontext;
    cb.arg = (void *) setting;
    cb.previous = error_context_stack;
    error_context_stack = &cb;
    plan = SPI_prepare(sql, 0, NULL);
    error_context_stack = cb.previous;
    if (plan == NULL)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("%s cannot be checked against %s: %s",
                        setting, rel, SPI_result_code_string(SPI_result))));
    SPI_freeplan(plan);
    pfree(sql);
}

/* Check the statement's predicates once per scope.  The scope key holds
 * both predicates, the role and the graph; the one last checked is kept
 * whole and compared, its hash only as the quick test before, since two
 * scopes may hash alike and a predicate must not go unchecked. */
static void
scope_check_predicates(CypherExecContext *ctx)
{
    static char *checked_key = NULL;
    static uint64 checked_fp = 0;

    if (checked_key != NULL && checked_fp == ctx->scope_fingerprint &&
        ctx->scope_key != NULL && strcmp(checked_key, ctx->scope_key) == 0)
        return;
    if (ctx->acl_node_predicate != NULL && ctx->acl_node_predicate[0] != '\0')
        scope_check_one("the node predicate (plexaridb.tenant_id, plexaridb.acl_node_predicate)",
                        "pdb_nodes", SCOPE_NODE_ROW, ctx->acl_node_predicate);
    if (ctx->acl_edge_predicate != NULL && ctx->acl_edge_predicate[0] != '\0')
        scope_check_one("plexaridb.acl_edge_predicate",
                        "pdb_edges", SCOPE_EDGE_ROW, ctx->acl_edge_predicate);
    if (ctx->scope_key != NULL)
    {
        char       *kept = MemoryContextStrdup(TopMemoryContext, ctx->scope_key);

        if (checked_key != NULL)
            pfree(checked_key);
        checked_key = kept;
        checked_fp = ctx->scope_fingerprint;
    }
}

/* " AND <col> IN (<types>)" for the edge-type list. */
static void
scope_append_types(StringInfo buf, const char *col, CypherExecContext *ctx)
{
    int         i;

    if (ctx->allowed_edge_type_count <= 0)
        return;
    appendStringInfo(buf, " AND %s IN (", col);
    for (i = 0; i < ctx->allowed_edge_type_count; i++)
    {
        char       *q = quote_literal_cstr(ctx->allowed_edge_types[i]);

        if (i > 0)
            appendStringInfoChar(buf, ',');
        appendStringInfoString(buf, q);
        pfree(q);
    }
    appendStringInfoChar(buf, ')');
}

/* " AND EXISTS (...)": the predicate over a projection of the whole row
 * under `alias`, every column of the relation named. */
static void
scope_append_row_predicate(StringInfo buf, const char *alias,
                           PdbScopeKind kind, const char *pred)
{
    const ScopeRelColumns *c = scope_rel_columns(kind);
    int         i;

    appendStringInfoString(buf, " AND EXISTS (SELECT 1 FROM (SELECT ");
    for (i = 0; i < c->ncols; i++)
        appendStringInfo(buf, "%s%s.%s AS %s", i > 0 ? ", " : "",
                         alias, c->cols[i], c->cols[i]);
    appendStringInfo(buf, ") %s WHERE (%s))",
                     kind == PDB_SCOPE_NODE ? SCOPE_NODE_ROW : SCOPE_EDGE_ROW,
                     pred);
}

/* " AND EXISTS (...)": the node whose id is `id_expr` is visible.  Nothing
 * when no node filter is set. */
static void
scope_append_node_probe(StringInfo buf, const char *id_expr,
                        CypherExecContext *ctx)
{
    if (!scope_has_node_filter(ctx))
        return;
    appendStringInfo(buf,
                     " AND EXISTS (SELECT 1 FROM pdb_nodes " SCOPE_NODE_ROW
                     " WHERE " SCOPE_NODE_ROW ".node_id = %s", id_expr);
    if (ctx->allowed_label_count > 0)
        append_label_overlap(buf, SCOPE_NODE_ROW ".node_labels",
                             ctx->allowed_labels, ctx->allowed_label_count);
    if (ctx->acl_node_predicate != NULL && ctx->acl_node_predicate[0] != '\0')
        appendStringInfo(buf, " AND (%s)", ctx->acl_node_predicate);
    appendStringInfoChar(buf, ')');
}

/* The scoping settings on a whole row under `alias`, without the
 * membership. */
void
cypher_scope_filter(StringInfo buf, const char *alias, PdbScopeKind kind,
                    CypherExecContext *ctx)
{
    if (kind == PDB_SCOPE_NODE)
    {
        if (!scope_has_node_filter(ctx))
            return;
        scope_check_predicates(ctx);
        if (ctx->allowed_label_count > 0)
        {
            char       *col = psprintf("%s.node_labels", alias);

            append_label_overlap(buf, col, ctx->allowed_labels,
                                 ctx->allowed_label_count);
            pfree(col);
        }
        if (ctx->acl_node_predicate != NULL && ctx->acl_node_predicate[0] != '\0')
            scope_append_row_predicate(buf, alias, PDB_SCOPE_NODE,
                                       ctx->acl_node_predicate);
    }
    else
    {
        char       *col;

        if (!scope_has_edge_filter(ctx) && !scope_has_node_filter(ctx))
            return;
        scope_check_predicates(ctx);
        col = psprintf("%s.edge_type", alias);
        scope_append_types(buf, col, ctx);
        pfree(col);
        if (ctx->acl_edge_predicate != NULL && ctx->acl_edge_predicate[0] != '\0')
            scope_append_row_predicate(buf, alias, PDB_SCOPE_EDGE,
                                       ctx->acl_edge_predicate);
        col = psprintf("%s.from_node", alias);
        scope_append_node_probe(buf, col, ctx);
        pfree(col);
        col = psprintf("%s.to_node", alias);
        scope_append_node_probe(buf, col, ctx);
        pfree(col);
    }
}

/*
 * " AND <the label and type lists admit the step>": the relationship under
 * edge_alias has an allowed type and its far end, under node_alias, an
 * allowed label.  For the audit of an audited walk: a row the lists hide is
 * neither walked nor counted.
 */
void
cypher_scope_lists_admit(StringInfo buf, const char *edge_alias,
                         const char *node_alias, CypherExecContext *ctx)
{
    char       *col;

    col = psprintf("%s.edge_type", edge_alias);
    scope_append_types(buf, col, ctx);
    pfree(col);
    if (ctx->allowed_label_count > 0)
    {
        col = psprintf("%s.node_labels", node_alias);
        append_label_overlap(buf, col, ctx->allowed_labels, ctx->allowed_label_count);
        pfree(col);
    }
}

/*
 * " AND NOT ((<visible>) IS TRUE)": a predicate hides the step -- the edge
 * predicate on the relationship under edge_alias, or the node predicate
 * (the tenant's included) on its far end under node_alias.  Evaluated as
 * the reads evaluate them, over a projection of each row, so a predicate
 * that yields NULL hides.  For the audit of an audited walk, whose query
 * returns the ids of such relationships and nothing else.
 */
void
cypher_scope_predicates_fail(StringInfo buf, const char *edge_alias,
                             const char *node_alias, CypherExecContext *ctx)
{
    scope_check_predicates(ctx);
    appendStringInfoString(buf, " AND NOT ((true");
    if (ctx->acl_edge_predicate != NULL && ctx->acl_edge_predicate[0] != '\0')
        scope_append_row_predicate(buf, edge_alias, PDB_SCOPE_EDGE,
                                   ctx->acl_edge_predicate);
    if (ctx->acl_node_predicate != NULL && ctx->acl_node_predicate[0] != '\0')
        scope_append_row_predicate(buf, node_alias, PDB_SCOPE_NODE,
                                   ctx->acl_node_predicate);
    appendStringInfoString(buf, ") IS TRUE)");
}

/* The membership and the scoping settings on a whole pdb_nodes or
 * pdb_edges row. */
void
cypher_scope_clause(StringInfo buf, const char *alias, PdbScopeKind kind,
                    CypherExecContext *ctx)
{
    pdb_scope_clause_membership(buf, alias, kind, ctx->graph_id);
    cypher_scope_filter(buf, alias, kind, ctx);
}

/*
 * Must a hop's SQL join the relationship's far end even when no label,
 * property or predicate names it?  A relationship is in a graph only when
 * both its ends are.  The relationship's own membership bit is a stored
 * copy of that rule, which every supported writer keeps true, but a
 * trusted session can take a node out of the default graph with a raw
 * UPDATE and leave its relationships' bits set; a row-security policy can
 * also hide an end whose relationship the topology still shows.  While
 * pdb_use_junction_fastpath() holds, the catalog proves every row is in
 * the default graph and no policy hides one, so the ends are present and
 * the join adds nothing.  Otherwise the join, with the end's membership
 * and scope, decides whether the relationship counts.
 */
bool
cypher_hop_end_join_required(void)
{
    return !pdb_use_junction_fastpath();
}

/* The membership of another graph and the scoping settings on a whole
 * row (cypher_exec_helpers.h). */
void
cypher_scope_clause_in_graph(StringInfo buf, const char *alias,
                             PdbScopeKind kind, int graph_id,
                             CypherExecContext *ctx)
{
    pdb_scope_clause_membership(buf, alias, kind, graph_id);
    cypher_scope_filter(buf, alias, kind, ctx);
}

/* The membership and the scoping settings on an alias that exposes the
 * id (node_id or edge_id) and the membership column only. */
void
cypher_scope_clause_by_id(StringInfo buf, const char *alias,
                          PdbScopeKind kind, CypherExecContext *ctx)
{
    char       *id;

    pdb_scope_clause_membership(buf, alias, kind, ctx->graph_id);
    if (kind == PDB_SCOPE_NODE)
    {
        if (!scope_has_node_filter(ctx))
            return;
        scope_check_predicates(ctx);
        id = psprintf("%s.node_id", alias);
        scope_append_node_probe(buf, id, ctx);
        pfree(id);
        return;
    }
    if (!scope_has_edge_filter(ctx) && !scope_has_node_filter(ctx))
        return;
    scope_check_predicates(ctx);
    appendStringInfo(buf,
                     " AND EXISTS (SELECT 1 FROM pdb_edges " SCOPE_EDGE_ROW
                     " WHERE " SCOPE_EDGE_ROW ".edge_id = %s.edge_id", alias);
    scope_append_types(buf, SCOPE_EDGE_ROW ".edge_type", ctx);
    if (ctx->acl_edge_predicate != NULL && ctx->acl_edge_predicate[0] != '\0')
        appendStringInfo(buf, " AND (%s)", ctx->acl_edge_predicate);
    scope_append_node_probe(buf, SCOPE_EDGE_ROW ".from_node", ctx);
    scope_append_node_probe(buf, SCOPE_EDGE_ROW ".to_node", ctx);
    appendStringInfoChar(buf, ')');
}

/* " AND EXISTS (...)" for a node id expression of any form: the node it
 * names is visible.  Nothing when no node filter is set. */
void
cypher_scope_node_id_visible(StringInfo buf, const char *id_expr,
                             CypherExecContext *ctx)
{
    if (!scope_has_node_filter(ctx))
        return;
    scope_check_predicates(ctx);
    scope_append_node_probe(buf, id_expr, ctx);
}

static void
scope_refuse_if_active(CypherExecContext *ctx, const char *alias,
                       const char *caller)
{
    if (cypher_exec_scope_active(ctx))
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("a tier that does not apply the statement's scope ran under one"),
                 errdetail("%s scoped \"%s\" with the membership only while a scoping setting is in force.",
                           caller, alias),
                 errhint("The tier must decline on cypher_exec_scope_active().")));
}

/*
 * A boolean SQL expression: do the node labels in col satisfy the
 * statement's label list?  The overlap the scope filter renders, or
 * "true" when no list is set.  A write that changes a node's labels
 * returns it, so the check is the read's own test, never a parse of the
 * labels as text (a label may contain a comma).
 */
void
cypher_scope_labels_admit_sql(StringInfo buf, const char *col,
                              CypherExecContext *ctx)
{
    if (ctx->allowed_label_count == 0)
    {
        appendStringInfoString(buf, "true");
        return;
    }
    appendStringInfoString(buf, "(true");
    append_label_overlap(buf, col, ctx->allowed_labels, ctx->allowed_label_count);
    appendStringInfoChar(buf, ')');
}

/* The membership only, under any scope: for a statement that must see the
 * rows the scope hides -- a lock taken before a scoped read, a check that
 * refuses a write while any row stands in its way. */
void
cypher_scope_membership(StringInfo buf, const char *alias, PdbScopeKind kind,
                        CypherExecContext *ctx)
{
    pdb_scope_clause_membership(buf, alias, kind, ctx->graph_id);
}

/* The membership only, for a tier that declines under any scope. */
void
cypher_scope_clause_declined_at(StringInfo buf, const char *alias,
                                PdbScopeKind kind, CypherExecContext *ctx,
                                const char *caller)
{
    scope_refuse_if_active(ctx, alias, caller);
    pdb_scope_clause_membership(buf, alias, kind, ctx->graph_id);
}

/* A prepared plan's membership, the graph id a parameter; the plan
 * serves no scoped statement. */
void
cypher_scope_clause_param_at(StringInfo buf, const char *alias,
                             PdbScopeKind kind, const char *gid_expr,
                             CypherExecContext *ctx, const char *caller)
{
    scope_refuse_if_active(ctx, alias, caller);
    pdb_scope_clause_param(buf, alias, kind, gid_expr);
}

/* ============================================================================
 * Inline Property and WHERE Clause SQL Builders
 *
 * The SQL an emitter writes for a node or relationship pattern's inline
 * property map ({name: 'X'}) and for the WHERE predicates the planner
 * pushed down to it.  A multi-hop pattern such as
 * (a)-[:R1]->(b)-[:R2]->(c)-[:R3]->(d) can run as a single SQL query with
 * three edge joins and three node joins, each carrying these filters.
 * ============================================================================ */

/*
 * append_inline_props_containment — a GIN-servable pre-filter beside the
 * exact per-key predicates append_inline_props_sql emits: the scalar
 * members of the inline map as one containment,
 *     AND n.properties @> '{"name": "X", "year": 2010}'::jsonb
 * Containment is implied by the exact predicates (a string, number or
 * boolean value that equals the literal is contained by it) and never
 * replaces them: a property holding an ARRAY containing the literal is
 * contained too, and the ->> equality still rejects it.  The planner
 * can then answer a label-plus-property lookup from the properties GIN
 * instead of fetching every row of the label: without it, a walk that
 * starts from (tag:Tag {name: 'X'}) fetches and deforms every Tag row.
 * Non-scalar members (null, objects, arrays) are left to the exact
 * predicates.
 */
void
append_inline_props_containment(StringInfo sql, const char *node_alias,
                                CypherAstNode *inline_props, int slot_count,
                                CypherExecContext *ctx)
{
    CypherExecRow dummy;
    Datum props_datum;
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    JsonbParseState *ps = NULL;
    JsonbValue *out = NULL;
    int nscalar = 0;

    if (!inline_props)
        return;
    if (ctx->foreach_feed_rs != NULL && ctx->foreach_feed_rs->row_count > 0)
        dummy = ctx->foreach_feed_rs->rows[0];
    else
        cypher_row_init(&dummy, slot_count);
    props_datum = cypher_eval_expr(inline_props, &dummy, ctx);
    if (DatumGetPointer(props_datum) == NULL)
        return;
    jb = DatumGetJsonbP(props_datum);
    if (!JsonContainerIsObject(&jb->root))
        return;

    it = JsonbIteratorInit(&jb->root);
    r = JsonbIteratorNext(&it, &v, true);            /* WJB_BEGIN_OBJECT */
    (void) pushJsonbValue(&ps, WJB_BEGIN_OBJECT, NULL);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        JsonbValue key, val;

        if (r != WJB_KEY)
            continue;
        key = v;
        r = JsonbIteratorNext(&it, &val, true);
        if (val.type != jbvString && val.type != jbvNumeric &&
            val.type != jbvBool)
            continue;
        (void) pushJsonbValue(&ps, WJB_KEY, &key);
        (void) pushJsonbValue(&ps, WJB_VALUE, &val);
        nscalar++;
    }
    out = pushJsonbValue(&ps, WJB_END_OBJECT, NULL);
    if (nscalar == 0 || out == NULL)
        return;
    {
        Jsonb *cj = JsonbValueToJsonb(out);
        char  *txt = JsonbToCString(NULL, &cj->root, VARSIZE(cj));

        appendStringInfo(sql, " AND %s.properties @> %s::jsonb",
                         node_alias, quote_literal_cstr(txt));
        pfree(txt);
    }
}

/*
 * Whether a JSON value holds a null anywhere.  Cypher's `=` answers null
 * for a list or a map that does ([1, null] = [1, null] is null), so an
 * inline map's value holding one matches nothing.
 */
bool
jsonb_value_holds_null(const JsonbValue *v)
{
    JsonbIterator *it;
    JsonbValue  x;
    JsonbIteratorToken tok;

    if (v->type == jbvNull)
        return true;
    if (v->type != jbvBinary)
        return false;
    it = JsonbIteratorInit(v->val.binary.data);
    while ((tok = JsonbIteratorNext(&it, &x, false)) != WJB_DONE)
        if ((tok == WJB_VALUE || tok == WJB_ELEM) && x.type == jbvNull)
            return true;
    return false;
}

/*
 * The test of one inline-map key whose value is a list or a map: jsonb
 * equality, which keeps a list's order and length and a map's every key,
 * and compares numbers by value.  Containment (`@>`) reads a list as a
 * set and a map as a subset: {k: [3, 1]} would match k = [1, 2, 3].  A
 * null value, or one holding a null, matches nothing.  prefix is
 * "alias." or "".
 */
static void
append_container_key_eq_sql(StringInfo sql, const char *prefix,
                            const char *key, const JsonbValue *val)
{
    Jsonb      *vj;
    char       *vtxt;

    if (jsonb_value_holds_null(val))
    {
        appendStringInfoString(sql, " AND false");
        return;
    }
    vj = JsonbValueToJsonb((JsonbValue *) val);
    vtxt = JsonbToCString(NULL, &vj->root, VARSIZE(vj));
    appendStringInfo(sql, " AND %sproperties->%s = %s::jsonb",
                     prefix, quote_literal_cstr(key), quote_literal_cstr(vtxt));
    pfree(vtxt);
}

/*
 * After a containment of a whole evaluated inline map (exact for its
 * scalars, and what a GIN index serves), the test of each key whose value
 * is a list or a map (append_container_key_eq_sql), and AND false for a
 * null value: Cypher's `n.k = null` is null, and the containment alone
 * would match a node storing a JSON null.  Every renderer that emits
 * `properties @> map` calls this (check-inline-container-eq.sh).
 */
void
append_inline_container_eq_sql(StringInfo sql, const char *prefix, Jsonb *map)
{
    JsonbIterator *it;
    JsonbValue  v;
    JsonbIteratorToken tok;
    char       *key = NULL;

    if (map == NULL || !JsonContainerIsObject(&map->root))
        return;
    it = JsonbIteratorInit(&map->root);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (tok == WJB_KEY)
            key = pnstrdup(v.val.string.val, v.val.string.len);
        else if (tok == WJB_VALUE && key != NULL)
        {
            if (v.type == jbvBinary || v.type == jbvNull)
                append_container_key_eq_sql(sql, prefix, key, &v);
            pfree(key);
            key = NULL;
        }
    }
}

/*
 * The same test in C, for a node's properties read whole (an object): each
 * list or map value of the map is equal to the node's (compareJsonbContainers,
 * as jsonb `=` compares), and none holds a null; a null value matches
 * nothing, stored JSON null or not.  A containment check (jsonb_contains)
 * decides the scalars beside it.
 */
bool
inline_containers_equal(Jsonb *map, JsonbContainer *props)
{
    JsonbIterator *it;
    JsonbValue  v;
    JsonbValue  key;
    JsonbIteratorToken tok;
    bool        have_key = false;

    if (map == NULL || !JsonContainerIsObject(&map->root))
        return true;
    it = JsonbIteratorInit(&map->root);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (tok == WJB_KEY)
        {
            key = v;
            have_key = true;
        }
        else if (tok == WJB_VALUE && have_key)
        {
            have_key = false;
            if (v.type == jbvNull)
                return false;
            if (v.type == jbvBinary)
            {
                JsonbValue *found;

                if (jsonb_value_holds_null(&v))
                    return false;
                found = findJsonbValueFromContainer(props, JB_FOBJECT, &key);
                if (found == NULL || found->type != jbvBinary ||
                    compareJsonbContainers(found->val.binary.data,
                                           v.val.binary.data) != 0)
                    return false;
            }
        }
    }
    return true;
}

/* The SQL for an evaluated inline map: one AND per key, typed as Cypher
 * compares (a string never equals a number), and a list or a map by
 * equality (append_container_key_eq_sql).  A null value matches nothing
 * when null_matches_nothing (the map was read on its row, so any null is
 * Cypher's); otherwise it adds nothing here -- the map was evaluated
 * without a row, where a variable read is null too -- and
 * append_inline_props_sql has already refused a null the statement
 * supplied. */
static void
emit_inline_props_sql(StringInfo sql, const char *node_alias,
                      Datum props_datum, bool null_matches_nothing)
{
    if (DatumGetPointer(props_datum) == NULL)
        return;

    {
        Jsonb *jb = DatumGetJsonbP(props_datum);

        if (JsonContainerIsObject(&jb->root))
        {
            JsonbIterator *it = JsonbIteratorInit(&jb->root);
            JsonbValue v;
            JsonbIteratorToken r;
            /* Edges use alias "e" and store id in edge_id; nodes use anything
             * else (n, src, dst, n_src, n3, ...) and store id in node_id. */
            bool is_edge_alias = (node_alias != NULL && strcmp(node_alias, "e") == 0);

            r = JsonbIteratorNext(&it, &v, true);  /* WJB_BEGIN_OBJECT */

            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
            {
                if (r == WJB_KEY)
                {
                    char *key = pnstrdup(v.val.string.val, v.val.string.len);
                    JsonbValue val_v;

                    r = JsonbIteratorNext(&it, &val_v, true);

                    if (val_v.type == jbvNull && null_matches_nothing)
                        appendStringInfoString(sql, " AND false");
                    else if (val_v.type == jbvBinary)
                    {
                        char        prefix[NAMEDATALEN + 2];

                        snprintf(prefix, sizeof(prefix), "%s.", node_alias);
                        append_container_key_eq_sql(sql, prefix, key, &val_v);
                    }
                    else if (val_v.type == jbvString)
                    {
                        /* the type first: ->> renders the number 9 as
                         * the text '9', and Cypher's '9' = 9 is false */
                        char *val_str = pnstrdup(val_v.val.string.val,
                                                 val_v.val.string.len);
                        appendStringInfo(sql,
                            " AND jsonb_typeof(%s.properties->%s) = 'string'"
                            " AND %s.properties->>%s = %s",
                            node_alias, quote_literal_cstr(key),
                            node_alias, quote_literal_cstr(key),
                            quote_literal_cstr(val_str));
                    }
                    else if (val_v.type == jbvNumeric)
                    {
                        char *num_str = DatumGetCString(
                            DirectFunctionCall1(numeric_out,
                                NumericGetDatum(val_v.val.numeric)));

                        /* The Cypher spec reads `{id: N}` as a property
                         * filter, not a lookup by node id, so `id` is
                         * filtered like any other key.  The node id is
                         * id(n). */

                        appendStringInfo(sql,
                            " AND jsonb_typeof(%s.properties->%s) = 'number'"
                            " AND (%s.properties->>%s)::numeric = %s",
                            node_alias, quote_literal_cstr(key),
                            node_alias, quote_literal_cstr(key), num_str);
                    }
                    else if (val_v.type == jbvBool)
                    {
                        appendStringInfo(sql,
                            " AND jsonb_typeof(%s.properties->%s) = 'boolean'"
                            " AND (%s.properties->>%s)::boolean = %s",
                            node_alias, quote_literal_cstr(key),
                            node_alias, quote_literal_cstr(key),
                            val_v.val.boolean ? "true" : "false");
                    }
                }
            }
        }
    }
}

/*
 * Whether an inline map holds a null the statement supplied: an entry
 * written as null, or one that is a parameter holding null, or a null
 * value in a map given whole as a parameter.  props is the map evaluated.
 * Such a key matches nothing (`n.k = null` is null).  A null that comes
 * from evaluating a variable read is not one: append_inline_props_sql
 * evaluates the map without a row, where every variable reads null.
 */
static bool
inline_map_supplies_null(CypherAstNode *inline_props, Datum props)
{
    Jsonb      *jb;

    if (inline_props == NULL || DatumGetPointer(props) == NULL)
        return false;
    jb = DatumGetJsonbP(props);
    if (!JsonContainerIsObject(&jb->root))
        return false;
    if (inline_props->tag == CYP_AST_PARAM)
    {
        JsonbIterator *it = JsonbIteratorInit(&jb->root);
        JsonbValue  v;
        JsonbIteratorToken tok;

        while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
            if (tok == WJB_VALUE && v.type == jbvNull)
                return true;
        return false;
    }
    if (inline_props->tag == CYP_AST_LITERAL_MAP)
    {
        CypherAstLiteralMap *map = (CypherAstLiteralMap *) inline_props;
        int         i;

        for (i = 0; i < map->entries.count; i++)
        {
            CypherAstMapEntry *e = (CypherAstMapEntry *) map->entries.items[i];
            JsonbValue  key;
            JsonbValue *v;

            if (e->is_spread || e->key == NULL || e->value == NULL ||
                (e->value->tag != CYP_AST_LITERAL_NULL &&
                 e->value->tag != CYP_AST_PARAM))
                continue;
            key.type = jbvString;
            key.val.string.val = e->key;
            key.val.string.len = strlen(e->key);
            v = findJsonbValueFromContainer(&jb->root, JB_FOBJECT, &key);
            if (v != NULL && v->type == jbvNull)
                return true;
        }
    }
    return false;
}

/*
 * Helper: Append inline property filter SQL for a node alias.
 * Evaluates the AST inline_props expression to JSONB and generates
 * SQL AND clauses like: AND n3.properties->>'name' = 'databases'
 * A null the statement supplies matches nothing (inline_map_supplies_null).
 */
void
append_inline_props_sql(StringInfo sql, const char *node_alias,
                        CypherAstNode *inline_props, int slot_count,
                        CypherExecContext *ctx)
{
    CypherExecRow dummy;
    Datum props_datum;

    if (!inline_props)
        return;

    /* Evaluate on the current feed row of a per-row (correlated) loop when
     * there is one, so variable references resolve. */
    if (ctx->foreach_feed_rs != NULL && ctx->foreach_feed_rs->row_count > 0)
        dummy = ctx->foreach_feed_rs->rows[0];
    else
        cypher_row_init(&dummy, slot_count);
    props_datum = cypher_eval_expr(inline_props, &dummy, ctx);
    pdb_reject_reserved_keys(props_datum, "MATCH pattern");
    if (inline_map_supplies_null(inline_props, props_datum))
    {
        appendStringInfoString(sql, " AND false");
        return;
    }
    emit_inline_props_sql(sql, node_alias, props_datum, false);
}

/* The same filter with the map evaluated on the row the pattern is read
 * for (a pattern comprehension's outer row): a value that reads an outer
 * variable takes that row's value, and a null one matches nothing. */
void
append_inline_props_sql_row(StringInfo sql, const char *node_alias,
                            CypherAstNode *inline_props, CypherExecRow *row,
                            CypherExecContext *ctx)
{
    Datum props_datum;

    if (!inline_props)
        return;
    props_datum = cypher_eval_expr(inline_props, row, ctx);
    pdb_reject_reserved_keys(props_datum, "pattern");
    emit_inline_props_sql(sql, node_alias, props_datum, true);
}

/*
 * The integer an inline map holds under its PROPERTY `id`: the value the
 * hot-property probe (pdb_hot_id_probe_resolve) looks the property up by.
 * Integral by value (cypher_numeric_exact_int64): {id: 6.0} is 6, as the
 * predicate compares it, and {id: 6.5} names no integer.  The map's `id` is a property like any other; the
 * node id is id(n), and no value read here is ever used as one.
 */
bool
inline_map_id_value(Datum props, int64 *out)
{
    Jsonb      *jb;
    JsonbValue  key;
    JsonbValue *v;

    if (DatumGetPointer(props) == NULL)
        return false;
    jb = DatumGetJsonbP(props);
    if (!JsonContainerIsObject(&jb->root))
        return false;
    key.type = jbvString;
    key.val.string.val = "id";
    key.val.string.len = 2;
    v = findJsonbValueFromContainer(&jb->root, JB_FOBJECT, &key);
    if (v == NULL || v->type != jbvNumeric)
        return false;
    return cypher_numeric_exact_int64(v->val.numeric, out);
}

/*
 * append_jsonb_inline_filter - Emit SQL for a JSONB inline-prop literal.
 *
 * (n:Label {k: v, ...}) matches the nodes whose properties hold every key
 * of the map: `properties @> map`, exact for scalars, and each list or
 * map value by equality (append_inline_container_eq_sql).  A key named `id` is a property like
 * any other -- the node id is id(n) -- so {id: N} never matches node_id N.
 *
 * If alias is NULL, the column is unprefixed (matches the bare-table scan in
 * exec_scan_nodes which uses no alias).
 */
void
append_jsonb_inline_filter(StringInfo sql, const char *node_alias, Jsonb *jb)
{
    append_jsonb_inline_filter_ex(sql, node_alias, jb, NULL, 0, false);
}

/* An inline map of one key, `id`, holding an integer by
 * inline_map_id_value's rule: the map whose whole test the hot-property
 * probe answers. */
bool
jsonb_inline_is_only_int_id(Jsonb *jb, int64 *id)
{
    if (jb == NULL || !JsonContainerIsObject(&jb->root) ||
        JsonContainerSize(&jb->root) != 1)
        return false;
    return inline_map_id_value(JsonbPGetDatum(jb), id);
}

/*
 * The same emission, with the map's `id` test optionally answered by the
 * hot-property probe (pdb_hot_id_probe_resolve).  id_resolved: the probe
 * found the nodes of the scan's label whose PROPERTY id is the map's --
 * resolved_ids, nresolved of them -- so that test becomes `node_id IN
 * (those)` (no rows when there are none), and the rest of the map stays a
 * containment.  The ids are node ids the store read off the property,
 * never the map's value.  Otherwise the whole map is a containment.
 */
void
append_jsonb_inline_filter_ex(StringInfo sql, const char *node_alias,
                              Jsonb *jb, const int64 *resolved_ids,
                              int nresolved, bool id_resolved)
{
    char        prefix[128];
    int64       map_id;

    if (jb == NULL || !JsonContainerIsObject(&jb->root) ||
        JsonContainerSize(&jb->root) == 0)
        return;

    if (node_alias != NULL && node_alias[0] != '\0')
        snprintf(prefix, sizeof(prefix), "%s.", node_alias);
    else
        prefix[0] = '\0';

    if (!id_resolved || !inline_map_id_value(JsonbPGetDatum(jb), &map_id))
    {
        char       *jb_str = JsonbToCString(NULL, &jb->root, VARSIZE(jb));

        appendStringInfo(sql, " AND %sproperties @> %s::jsonb",
                         prefix, quote_literal_cstr(jb_str));
        pfree(jb_str);
        append_inline_container_eq_sql(sql, prefix, jb);
        return;
    }

    /* The id test, from the probe's node ids. */
    if (nresolved == 0)
        appendStringInfoString(sql, " AND false");
    else
    {
        int         ri;

        appendStringInfo(sql, " AND %snode_id IN (", prefix);
        for (ri = 0; ri < nresolved; ri++)
            appendStringInfo(sql, "%s%lld", ri > 0 ? "," : "",
                             (long long) resolved_ids[ri]);
        appendStringInfoChar(sql, ')');
    }

    /* The other keys, a containment of the map without `id`. */
    if (JsonContainerSize(&jb->root) > 1)
    {
        JsonbParseState *state = NULL;
        JsonbIterator *it = JsonbIteratorInit(&jb->root);
        JsonbIteratorToken r;
        JsonbValue  v;
        JsonbValue *rest = NULL;
        Jsonb      *rest_jb;
        bool        skip_value = false;
        char       *rest_str;

        while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            if (r == WJB_KEY)
            {
                skip_value = (v.val.string.len == 2 &&
                              memcmp(v.val.string.val, "id", 2) == 0);
                if (!skip_value)
                    (void) pushJsonbValue(&state, r, &v);
            }
            else if (r == WJB_VALUE)
            {
                if (!skip_value)
                    (void) pushJsonbValue(&state, r, &v);
            }
            else
                rest = pushJsonbValue(&state, r, NULL);  /* the object's ends */
        }
        rest_jb = JsonbValueToJsonb(rest);
        rest_str = JsonbToCString(NULL, &rest_jb->root, VARSIZE(rest_jb));
        appendStringInfo(sql, " AND %sproperties @> %s::jsonb",
                         prefix, quote_literal_cstr(rest_str));
        pfree(rest_str);
        append_inline_container_eq_sql(sql, prefix, jb);
    }
}

/*
 * The one node a scan's inline map names by its `id` PROPERTY, for a tier
 * that starts a walk at one node id: the map must hold only an integer id
 * (jsonb_inline_is_only_int_id), the scan one label, the graph the default
 * one, and the hot-property probe must resolve exactly one node of the
 * label holding it.  Answers false otherwise -- the tier declines and the
 * scan answers.  The map's value is never read as a node id.
 */
bool
scan_inline_id_node(CypherPlanScanNodes *scan, CypherExecContext *ctx,
                    int64 *node_id)
{
    const char *label;
    CypherExecRow dummy;
    Datum       props;
    int64       map_id;
    int64      *rids = NULL;
    int         nrids = 0;
    bool        ok;

    label = (scan->label_count == 1) ? scan->labels[0]
        : (scan->label_count == 0 && scan->label_or_group_count == 0
           ? scan->label : NULL);
    if (scan->inline_props == NULL || label == NULL ||
        !pdb_ctx_default_graph(ctx))
        return false;
    cypher_row_init(&dummy, ctx->vars->count > 0 ? ctx->vars->count : 1);
    props = cypher_eval_expr(scan->inline_props, &dummy, ctx);
    if (DatumGetPointer(props) == NULL ||
        !jsonb_inline_is_only_int_id(DatumGetJsonbP(props), &map_id))
        return false;
    if (!pdb_hot_id_probe_resolve(label, map_id, &rids, &nrids))
        return false;
    ok = (nrids == 1);
    if (ok)
        *node_id = rids[0];
    if (rids)
        pfree(rids);
    return ok;
}

/* ============================================================================
 * The hot-property probe for an inline {id: N}.
 *
 * An inline {id: N}'s containment runs through the jsonb_ops GIN index,
 * whose value entries are keyed WITHOUT their key: a probe for a value
 * that is common anywhere in the data rechecks every node holding that
 * value under any key.  When every node of the scan's one label is of one
 * node type that carries exactly that label, and `id` is a hot property
 * of that type (one whose values the base keeps in a column) that the
 * build marked clean (every value it met was exactly an int64), the
 * candidates can be read from the store instead: every node of the type
 * whose id property equals N holds N in the column.  A null or missing
 * property reads as PDB_HOT_PROP_SENTINEL, which a probe never asks for.
 *
 * The store answers under the statement's view (see the body), so a node
 * written since the build answers from its current record and the probe
 * needs no epoch or delta gate.
 * ============================================================================ */
bool
pdb_hot_id_probe_resolve(const char *label, int64 probe,
                         int64 **ids_out, int *n_out)
{
    return pdb_hot_id_probe_resolve_ex(label, probe, false, ids_out, n_out);
}

bool
pdb_hot_id_probe_resolve_ex(const char *label, int64 probe, bool any_graph,
                            int64 **ids_out, int *n_out)
{
    int16 tid = 0;

    *ids_out = NULL;
    *n_out = 0;

    if (!plexaridb_scan_hot_id_probe || label == NULL ||
        probe == PDB_HOT_PROP_SENTINEL)
        return false;
    /* No freshness gate on the base.  The probe reads no topology, and
     * the pairs answer
     * under the statement's view: an untouched node's value is the
     * base's, a touched node's (added, deleted, relabelled or written
     * since the build) is its current record's, and the resolver declines
     * on its own past GS_PAIRS_RESOLVE_MAX_TOUCHED.  An epoch or delta
     * gate here would let one committed node or edge write turn the
     * probe off for every backend until the next build, making every read
     * that starts from such a node a scan of the whole node table. */
    if (!plexaridb_expand_csr_topology || !graph_store_ensure_loaded())
        return false;
    if (!graph_store_node_label_elidable(label, &tid))
        return false;
    if (graph_store_hot_prop_lookup("id", tid) < 0)
        return false;               /* unregistered or dirty */

    /* The store answers the probe the way it answers any equality on a
     * registered key: through the value-sorted pairs when the type has a
     * registered node index on `id` (a binary search over the base's
     * pairs), by one pass over the typed column otherwise -- under the
     * statement's snapshot, the touched nodes included.  The store's
     * data is read in place: a per-backend sorted copy of a large type's
     * pairs can exceed palloc's allocation limit and would then fail
     * every probe on that type. */
    if (!graph_store_pairs_resolve(label, "id", false, NULL, probe, any_graph,
                                   ids_out, n_out))
        return false;
    if (plexaridb_log_expand_sql)
        elog(LOG, "pdb_hot_id_probe[%s.id]: %d ids", label, *n_out);
    graph_store_record_hot_id_probe();
    return true;
}

/*
 * escape_like_meta - Escape LIKE metacharacters (%, _, \) in a string value.
 * Returns a palloc'd string with metacharacters backslash-escaped.
 */
char *
escape_like_meta(const char *val)
{
    StringInfoData buf;
    const char *p;

    initStringInfo(&buf);
    for (p = val; *p; p++)
    {
        if (*p == '%' || *p == '_' || *p == '\\')
            appendStringInfoChar(&buf, '\\');
        appendStringInfoChar(&buf, *p);
    }
    return buf.data;
}

/* ---- Bound-value WHERE resolution --------------------------------------
 * On a correlated scan the nested-loop executor points
 * ctx->foreach_feed_rs at the current feed row before the scan SQL is
 * built, so a right-hand side bound by UNWIND or WITH can be evaluated to
 * its per-row value and rendered through the same branches the literal
 * spellings use.  The context is held in a file-static variable, set only
 * inside the _ex entry points (the emitters recurse through several
 * helpers; threading a parameter through every signature would dwarf the
 * feature).  Anything unresolved -- plexaridb.scan_bound_where off, no
 * feed row, an unbound or null variable, a non-scalar where a scalar is
 * needed -- emits NOTHING for that predicate, and the Filter above the
 * scan, which the planner never strips for these shapes (it strips only
 * predicates over literals), answers with the evaluator's semantics.
 * Null-safety is what matters: a variable bound only later and a
 * null-valued one look the same in the feed row, and both must emit
 * nothing. */
/* A batch's representative row, set by the _row entry point: an
 * expansion rendering one statement for a batch whose rows all carry
 * the same bound list resolves the list from this row instead of a
 * correlated feed. */
static CypherExecRow *pushed_where_row = NULL;
/* Set with pushed_where_row: render a bound list as one extraction of
 * the property compared with a jsonb array (`alias.properties->'p' =
 * ANY(ARRAY['v'::jsonb, ...])`) instead of one containment per element.
 * The containment chain lets a GIN index serve a correlated scan; a
 * collapsed chain probes its final node by key, and there the chain
 * costs one jsonb construction and containment per element per
 * candidate row, more than evaluating the filter in C. */
static bool pushed_where_prefer_any = false;
static CypherExecContext *pushed_where_ctx = NULL;

static Datum
bound_where_eval(CypherAstNode *rhs)
{
    CypherExecContext *ctx = pushed_where_ctx;

    if (!plexaridb_scan_bound_where || ctx == NULL || rhs == NULL)
        return (Datum) 0;
    if (pushed_where_row != NULL)
        return cypher_eval_expr(rhs, pushed_where_row, ctx);
    if (ctx->foreach_feed_rs == NULL || ctx->foreach_feed_rs->row_count <= 0)
        return (Datum) 0;       /* not correlated: nothing to resolve */
    return cypher_eval_expr(rhs, &ctx->foreach_feed_rs->rows[0], ctx);
}

static bool
bound_where_scalar(CypherAstNode *rhs, JsonbValue *out_v)
{
    Datum d = bound_where_eval(rhs);
    Jsonb *jb;
    JsonbIterator *it;
    JsonbIteratorToken tok;

    if (DatumGetPointer(d) == NULL)
        return false;
    jb = DatumGetJsonbP(d);
    if (!JsonContainerIsScalar(&jb->root))
        return false;
    it = JsonbIteratorInit(&jb->root);
    while ((tok = JsonbIteratorNext(&it, out_v, true)) != WJB_DONE)
        if (tok == WJB_VALUE || tok == WJB_ELEM)
            return true;
    return false;
}

/* The renderers below set the statics for the render and put them back
 * on every exit: an error inside (a bound value that does not evaluate)
 * must not leave them naming a context or row a caught error unwinds. */
void
append_pushed_where_sql_ex(StringInfo sql, const char *alias,
                           CypherAstNode *expr, CypherExecContext *ctx)
{
    CypherExecContext *saved = pushed_where_ctx;

    pushed_where_ctx = ctx;
    PG_TRY();
    {
        append_pushed_where_sql(sql, alias, expr);
    }
    PG_FINALLY();
    {
        pushed_where_ctx = saved;
    }
    PG_END_TRY();
}

void
append_composite_where_sql_ex(StringInfo sql, const char *alias,
                              CypherAstNode *expr, CypherExecContext *ctx)
{
    CypherExecContext *saved = pushed_where_ctx;

    pushed_where_ctx = ctx;
    PG_TRY();
    {
        append_composite_where_sql(sql, alias, expr);
    }
    PG_FINALLY();
    {
        pushed_where_ctx = saved;
    }
    PG_END_TRY();
}

/* The composite renderer with a batch's representative row: bound
 * variables in the predicates (a `prop IN list` whose list an earlier
 * clause bound) resolve from `row`.  The caller vouches that every row
 * of the batch carries the same value for those variables. */
void
append_composite_where_sql_row(StringInfo sql, const char *alias,
                               CypherAstNode *expr, CypherExecContext *ctx,
                               CypherExecRow *row)
{
    CypherExecContext *saved = pushed_where_ctx;
    CypherExecRow     *saved_row = pushed_where_row;
    bool        saved_prefer_any = pushed_where_prefer_any;

    pushed_where_ctx = ctx;
    pushed_where_row = row;
    pushed_where_prefer_any = true;
    PG_TRY();
    {
        append_composite_where_sql(sql, alias, expr);
    }
    PG_FINALLY();
    {
        pushed_where_prefer_any = saved_prefer_any;
        pushed_where_row = saved_row;
        pushed_where_ctx = saved;
    }
    PG_END_TRY();
}

/*
 * A float literal as SQL: the text its JSONB value holds, quoted and cast,
 * so a pushed comparison meets the stored decimal exactly (a rounded or
 * over-long print does not equal the stored number, and a pushed
 * predicate the Filter no longer checks loses the row).
 */
void
cypher_append_sql_float(StringInfo sql, double v)
{
    char        buf[CYPHER_FLOAT_TEXT_LEN];

    cypher_float_sql_text(v, buf, sizeof(buf));
    appendStringInfo(sql, "%s::numeric", quote_literal_cstr(buf));
}

bool
cypher_literal_exact_int64(const CypherAstNode *n, int64 *out)
{
    double      f;

    if (n == NULL)
        return false;
    if (n->tag == CYP_AST_LITERAL_INT)
    {
        *out = ((const CypherAstLiteralInt *) n)->value;
        return true;
    }
    if (n->tag != CYP_AST_LITERAL_FLOAT)
        return false;
    f = ((const CypherAstLiteralFloat *) n)->value;
    if (!(f == floor(f)) || f < -9223372036854775808.0 ||
        f >= 9223372036854775808.0)
        return false;
    *out = cypher_float8_to_int64(f);
    return true;
}

/*
 * A JSONB number as the int64 it equals, compared by value: 42 and 42.0
 * (a Cypher float keeps its fraction digit) are both 42.  False for a
 * number with a nonzero fraction, NaN, an infinity or one outside int64.
 * A key lookup reads its value through here, so an integral float finds
 * the integer key it equals, as the predicate it narrows would.  The
 * store's columns and pairs hold only values written as integers (a
 * float in the data leaves the key unclean and the lookup declines), so
 * the ids an integer finds are every node the float would match.
 */
bool
cypher_numeric_exact_int64(Numeric num, int64 *out)
{
    char       *txt;
    char       *end = NULL;
    long long   ll;
    bool        ok;

    /* The text at the value's least scale: an integer has no point left;
     * NaN and the infinities fail the parse. */
    txt = numeric_normalize(num);
    errno = 0;
    ll = strtoll(txt, &end, 10);
    ok = errno == 0 && end != NULL && end != txt && *end == '\0';
    if (ok)
        *out = (int64) ll;
    pfree(txt);
    return ok;
}

/* The label-filter variant of the composite renderer: the same
 * predicates with the GIN containment omitted -- the ->> conjuncts
 * (which the composite already emits beside the containment) and the
 * remaining pushed predicates -- so the planner serves the scan from the
 * label and a filter.  *neq receives the equality count (0 = nothing to
 * probe for).  Used by the scan's mapped probe (see exec_scan_nodes). */
static bool composite_no_containment = false;
static int  composite_last_eq_count = 0;

void
append_composite_where_sql_lf(StringInfo sql, const char *alias,
                              CypherAstNode *expr, CypherExecContext *ctx,
                              int *neq)
{
    CypherExecContext *saved = pushed_where_ctx;
    bool        saved_no_containment = composite_no_containment;
    int         saved_eq_count = composite_last_eq_count;

    /* All three statics are put back as they were, on error too: a render
     * nested inside this one (a parameter that runs its own scan) must not
     * leave the outer render with its flag cleared or its count changed. */
    pushed_where_ctx = ctx;
    composite_no_containment = true;
    composite_last_eq_count = 0;
    PG_TRY();
    {
        append_composite_where_sql(sql, alias, expr);
        *neq = composite_last_eq_count;
    }
    PG_FINALLY();
    {
        composite_no_containment = saved_no_containment;
        composite_last_eq_count = saved_eq_count;
        pushed_where_ctx = saved;
    }
    PG_END_TRY();
}

/* The inline pattern map {k: v, ...} as ->> conjuncts on scalar values
 * (string, numeric, boolean), for the label-filter arm.  Returns false
 * and appends nothing when a key is "id" (the id arm is its own
 * pushdown), a value is null, or a value is a container. */
bool
append_jsonb_inline_extract_filter(StringInfo sql, const char *alias,
                                   Jsonb *jb, int *neq)
{
    JsonbIterator     *it;
    JsonbValue         v;
    JsonbIteratorToken r;
    StringInfoData     buf;
    int                n = 0;

    *neq = 0;
    if (jb == NULL || !JsonContainerIsObject(&jb->root))
        return false;
    initStringInfo(&buf);
    it = JsonbIteratorInit(&jb->root);
    r = JsonbIteratorNext(&it, &v, true);   /* WJB_BEGIN_OBJECT */
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        char      *key;
        JsonbValue val;
        char      *qk;

        if (r != WJB_KEY)
            continue;
        key = pnstrdup(v.val.string.val, v.val.string.len);
        r = JsonbIteratorNext(&it, &val, true);
        if (strcmp(key, "id") == 0 ||
            (val.type != jbvString && val.type != jbvNumeric && val.type != jbvBool))
        {
            pfree(key);
            pfree(buf.data);
            return false;
        }
        qk = quote_literal_cstr(key);
        if (val.type == jbvString)
        {
            char *sv = pnstrdup(val.val.string.val, val.val.string.len);

            appendStringInfo(&buf,
                             " AND jsonb_typeof(%s.properties->%s) = 'string'"
                             " AND %s.properties->>%s = %s",
                             alias, qk, alias, qk, quote_literal_cstr(sv));
            pfree(sv);
        }
        else if (val.type == jbvNumeric)
        {
            char *num = DatumGetCString(DirectFunctionCall1(numeric_out,
                                        NumericGetDatum(val.val.numeric)));

            /* jsonb equality: numeric comparison, no cast on a string */
            appendStringInfo(&buf, " AND %s.properties->%s = to_jsonb(%s::numeric)",
                             alias, qk, num);
            pfree(num);
        }
        else
            appendStringInfo(&buf, " AND %s.properties->%s = %s::jsonb",
                             alias, qk, val.val.boolean ? "'true'" : "'false'");
        pfree(qk);
        pfree(key);
        n++;
    }
    appendBinaryStringInfo(sql, buf.data, buf.len);
    pfree(buf.data);
    *neq = n;
    return true;
}

/* Forward declaration: needed by append_or_branch_gin below. */
void append_pushed_where_sql(StringInfo sql, const char *alias,
                             CypherAstNode *expr);

/*
 * GIN-indexable OR branch renderer.
 *
 * When an OR branch is a simple equality (prop = literal), rewrite it using
 * JSONB containment (@>) instead of text extraction (->>).  This enables
 * PostgreSQL to use GIN indexes on the properties column via BitmapOr scans.
 *
 * Before: properties->>'city' = 'LA' OR properties->>'city' = 'NYC'
 * After:  properties @> jsonb_build_object('city','LA'::text) OR
 *         properties @> jsonb_build_object('city','NYC'::text)
 *
 * Non-equality branches (>, <, STARTS WITH, etc.) fall back to normal
 * rendering.  Nested ORs are handled recursively.
 */
static bool
is_simple_eq_prop_literal(CypherAstNode *expr)
{
    CypherAstBinaryOp *bop;

    if (!expr || expr->tag != CYP_AST_BINARY_OP)
        return false;
    bop = (CypherAstBinaryOp *) expr;
    if (bop->op != CYP_OP_EQ)
        return false;
    if (!bop->left || bop->left->tag != CYP_AST_PROP_ACCESS)
        return false;
    /* Not _id, the node id, which no properties containment expresses;
     * nor id -- a property like any other, but left to
     * append_pushed_where_sql's own comparison of it. */
    {
        CypherAstPropAccess *pa = (CypherAstPropAccess *) bop->left;
        if (strcmp(pa->prop_name, PDB_KEY_SYS_ID) == 0 ||
            strcmp(pa->prop_name, "id") == 0)
            return false;
    }
    if (!bop->right)
        return false;
    return (bop->right->tag == CYP_AST_LITERAL_STRING ||
            bop->right->tag == CYP_AST_LITERAL_INT ||
            bop->right->tag == CYP_AST_LITERAL_FLOAT ||
            bop->right->tag == CYP_AST_LITERAL_BOOL ||
            bop->right->tag == CYP_AST_PARAM);  /* also accept PARAM */
}

static void
render_eq_as_containment(StringInfo sql, const char *alias,
                         CypherAstBinaryOp *bop)
{
    CypherAstPropAccess *pa = (CypherAstPropAccess *) bop->left;
    const char *prop = pa->prop_name;

    if (bop->right->tag == CYP_AST_LITERAL_STRING)
    {
        CypherAstLiteralString *lit = (CypherAstLiteralString *) bop->right;
        appendStringInfo(sql,
            " AND %s.properties @> jsonb_build_object(%s, %s::text)",
            alias, quote_literal_cstr(prop),
            quote_literal_cstr(lit->value));
    }
    else if (bop->right->tag == CYP_AST_LITERAL_INT)
    {
        CypherAstLiteralInt *lit = (CypherAstLiteralInt *) bop->right;
        appendStringInfo(sql,
            " AND %s.properties @> jsonb_build_object(%s, %ld::numeric)",
            alias, quote_literal_cstr(prop), (long) lit->value);
    }
    else if (bop->right->tag == CYP_AST_LITERAL_FLOAT)
    {
        CypherAstLiteralFloat *lit = (CypherAstLiteralFloat *) bop->right;
        appendStringInfo(sql,
            " AND %s.properties @> jsonb_build_object(%s, ",
            alias, quote_literal_cstr(prop));
        cypher_append_sql_float(sql, lit->value);
        appendStringInfoChar(sql, ')');
    }
    else if (bop->right->tag == CYP_AST_LITERAL_BOOL)
    {
        CypherAstLiteralBool *lit = (CypherAstLiteralBool *) bop->right;
        appendStringInfo(sql,
            " AND %s.properties @> jsonb_build_object(%s, %s::boolean)",
            alias, quote_literal_cstr(prop),
            lit->value ? "true" : "false");
    }
    else if (bop->right->tag == CYP_AST_PARAM)
    {
        /* PARAM: resolve and dispatch on the resolved JSONB type. */
        JsonbValue v;
        if (resolve_param_value(bop->right, &v))
        {
            if (v.type == jbvString)
            {
                char *s = pnstrdup(v.val.string.val, v.val.string.len);
                appendStringInfo(sql,
                    " AND %s.properties @> jsonb_build_object(%s, %s::text)",
                    alias, quote_literal_cstr(prop),
                    quote_literal_cstr(s));
                pfree(s);
            }
            else if (v.type == jbvNumeric)
            {
                char *num = DatumGetCString(
                    DirectFunctionCall1(numeric_out,
                        NumericGetDatum(v.val.numeric)));
                appendStringInfo(sql,
                    " AND %s.properties @> jsonb_build_object(%s, %s::numeric)",
                    alias, quote_literal_cstr(prop), num);
                pfree(num);
            }
            else if (v.type == jbvBool)
            {
                appendStringInfo(sql,
                    " AND %s.properties @> jsonb_build_object(%s, %s::boolean)",
                    alias, quote_literal_cstr(prop),
                    v.val.boolean ? "true" : "false");
            }
        }
    }
}

void
append_or_branch_gin(StringInfo sql, const char *alias,
                     CypherAstNode *expr)
{
    check_stack_depth();

    if (!expr)
        return;

    /* Nested OR: recurse with GIN rewriting */
    if (expr->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop = (CypherAstBinaryOp *) expr;
        if (bop->op == CYP_OP_OR)
        {
            StringInfoData left_buf;
            StringInfoData right_buf;

            initStringInfo(&left_buf);
            initStringInfo(&right_buf);

            append_or_branch_gin(&left_buf, alias, bop->left);
            append_or_branch_gin(&right_buf, alias, bop->right);

            /* Both branches or neither: one branch alone is a stricter
             * filter than the OR and drops the other branch's rows. */
            if (left_buf.len > 5 && right_buf.len > 5)
            {
                appendStringInfoString(sql, " AND (");
                appendStringInfoString(sql, left_buf.data + 5);
                appendStringInfoString(sql, " OR ");
                appendStringInfoString(sql, right_buf.data + 5);
                appendStringInfoChar(sql, ')');
            }

            pfree(left_buf.data);
            pfree(right_buf.data);
            return;
        }
    }

    /* Equality on JSONB property: rewrite as @> containment */
    if (is_simple_eq_prop_literal(expr))
    {
        render_eq_as_containment(sql, alias, (CypherAstBinaryOp *) expr);
        return;
    }

    /* Non-equality branch: fall back to normal rendering */
    append_pushed_where_sql(sql, alias, expr);
}

/* ============================================================================
 * ONE exact scalar-comparison emitter.
 *
 * These renderings serve predicates that no Filter checks again (a scan's
 * WHERE once the planner strips it from the Filter, a destination's
 * WHERE, an edge's WHERE), so their three-valued result IS the query's
 * semantics.  The evaluator's rules, rendered:
 *   - equality is containment (notation-independent; cross-type is
 *     simply not contained = false = dropped, matching the evaluator);
 *   - INEQUALITY keeps present, non-json-null values of OTHER types
 *     (cross-type equality is false, so inequality is true) and drops
 *     exactly the contained value — `jsonb_typeof(..) <> 'null'` alone
 *     also drops missing properties (NULL <> 'null' is NULL);
 *   - ordered comparisons yield rows only for same-type values
 *     (cross-type ordered is null), strings by code point (COLLATE
 *     "C" — the evaluator compares with strcmp), numerics
 *     numerically, booleans false < true.
 * kind: 'n' numeric (valtxt = numeric text), 's' string (valtxt = raw
 * string, quoted here), 'b' boolean (valtxt = "true"/"false").
 * ============================================================================ */
/* Equality is containment: the value as SQL (a literal or a parameter),
 * cast to the comparator's type. */
static void
append_exact_eq_sql(StringInfo sql, const char *alias, const char *qp,
                    const char *value_sql, const char *cast)
{
    appendStringInfo(sql,
        " AND %s.properties @> jsonb_build_object(%s, %s::%s)",
        alias, qp, value_sql, cast);
}

static void
append_exact_cmp_sql(StringInfo sql, const char *alias, const char *prop,
                     CypherBinOp op, char kind, const char *valtxt)
{
    char *qp = quote_literal_cstr(prop);
    const char *cast = (kind == 'n') ? "numeric"
                     : (kind == 's') ? "text" : "boolean";
    const char *sql_op = (op == CYP_OP_LT) ? "<"
                       : (op == CYP_OP_GT) ? ">"
                       : (op == CYP_OP_LTE) ? "<=" : ">=";

    if (op == CYP_OP_EQ || op == CYP_OP_NEQ)
    {
        char *qv = (kind == 'b') ? pstrdup(valtxt)
                                 : quote_literal_cstr(valtxt);

        if (op == CYP_OP_EQ)
            append_exact_eq_sql(sql, alias, qp, qv, cast);
        else
            appendStringInfo(sql,
                " AND (jsonb_typeof(%s.properties->%s) <> 'null'"
                " AND NOT %s.properties @> jsonb_build_object(%s, %s::%s))",
                alias, qp, alias, qp, qv, cast);
        pfree(qv);
    }
    else if (kind == 's')
        appendStringInfo(sql,
            " AND jsonb_typeof(%s.properties->%s) = 'string'"
            " AND (%s.properties->>%s) COLLATE \"C\" %s %s",
            alias, qp, alias, qp, sql_op, quote_literal_cstr(valtxt));
    else if (kind == 'n')
        appendStringInfo(sql,
            " AND jsonb_typeof(%s.properties->%s) = 'number'"
            " AND (%s.properties->>%s)::numeric %s %s::numeric",
            alias, qp, alias, qp, sql_op, quote_literal_cstr(valtxt));
    else
        appendStringInfo(sql,
            " AND jsonb_typeof(%s.properties->%s) = 'boolean'"
            " AND (%s.properties->>%s)::boolean %s %s",
            alias, qp, alias, qp, sql_op, valtxt);
    pfree(qp);
}

/* A coordinate of a geospatial pre-filter: the property's number, or NULL
 * when it holds anything else.  The CASE keeps the cast from running on a
 * value that is not a number, so a row the Filter above would judge is
 * never turned into a cast error here. */
static void
append_spatial_coord(StringInfo sql, const char *alias, const char *qprop)
{
    appendStringInfo(sql,
        "(CASE WHEN jsonb_typeof(%s.properties->%s) = 'number'"
        " THEN (%s.properties->%s)::numeric END)",
        alias, qprop, alias, qprop);
}

/*
 * The range is a pre-filter: the Filter above re-tests every row it keeps,
 * so a row is dropped here only when both coordinates are numbers outside
 * the range.  A row with a coordinate missing or not a number is kept for
 * the Filter to judge.
 */
void
cypher_append_spatial_box_sql(StringInfo sql, const char *alias,
                              const CypherSpatialBox *box)
{
    char       *qlat = quote_literal_cstr(box->lat_prop);
    char       *qlon = quote_literal_cstr(box->lon_prop);

    appendStringInfoString(sql, " AND (");
    append_spatial_coord(sql, alias, qlat);
    appendStringInfoString(sql, " IS NULL OR ");
    append_spatial_coord(sql, alias, qlon);
    appendStringInfoString(sql, " IS NULL OR (");
    append_spatial_coord(sql, alias, qlat);
    appendStringInfoString(sql, " BETWEEN ");
    cypher_append_sql_float(sql, box->min_lat);
    appendStringInfoString(sql, " AND ");
    cypher_append_sql_float(sql, box->max_lat);
    if (!box->lon_any)
    {
        appendStringInfoString(sql, " AND ");
        if (box->lon_wraps)
        {
            appendStringInfoChar(sql, '(');
            append_spatial_coord(sql, alias, qlon);
            appendStringInfoString(sql, " >= ");
            cypher_append_sql_float(sql, box->min_lon);
            appendStringInfoString(sql, " OR ");
            append_spatial_coord(sql, alias, qlon);
            appendStringInfoString(sql, " <= ");
            cypher_append_sql_float(sql, box->max_lon);
            appendStringInfoChar(sql, ')');
        }
        else
        {
            append_spatial_coord(sql, alias, qlon);
            appendStringInfoString(sql, " BETWEEN ");
            cypher_append_sql_float(sql, box->min_lon);
            appendStringInfoString(sql, " AND ");
            cypher_append_sql_float(sql, box->max_lon);
        }
    }
    appendStringInfoChar(sql, ')');
    if (box->wgs84_offglobe)
    {
        appendStringInfoString(sql, " OR ");
        append_spatial_coord(sql, alias, qlat);
        appendStringInfoString(sql, " NOT BETWEEN -90 AND 90 OR ");
        append_spatial_coord(sql, alias, qlon);
        appendStringInfoString(sql, " NOT BETWEEN -180 AND 180");
    }
    appendStringInfoChar(sql, ')');
    pfree(qlat);
    pfree(qlon);
}

/* The exact comparator for a renderer outside this file: one comparator
 * for every pushed scalar comparison of a property with a literal. */
void
append_exact_prop_cmp_sql(StringInfo sql, const char *alias, const char *prop,
                          CypherBinOp op, char kind, const char *valtxt)
{
    append_exact_cmp_sql(sql, alias, prop, op, kind, valtxt);
}

void
append_exact_prop_eq_param_sql(StringInfo sql, const char *alias,
                               const char *prop, char kind, int paramno)
{
    char       *qp = quote_literal_cstr(prop);
    char        ref[16];

    snprintf(ref, sizeof(ref), "$%d", paramno);
    append_exact_eq_sql(sql, alias, qp, ref,
                        kind == 'n' ? "numeric" : kind == 's' ? "text" : "boolean");
    pfree(qp);
}

/*
 * The SQL for a property read as a predicate (WHERE n.p, or WHERE NOT n.p
 * when want is false): a pre-filter only.  It keeps the rows whose value
 * is the boolean wanted, and every row whose value is not a boolean, so
 * the predicate's Filter -- never stripped for this shape
 * (is_scalar_pred_pushed) -- raises Cypher's type error on those.  The
 * boolean not wanted, a JSON null and a missing key drop, as they do in
 * the Filter.  Never the value's text compared with 'true': that would
 * read every non-boolean as false (check-predicate-boolean.sh).
 */
static void
append_bare_predicate_prefilter(StringInfo sql, const char *alias,
                                const char *prop, bool want)
{
    char       *q = quote_literal_cstr(prop);

    if (want)
        appendStringInfo(sql,
            " AND (jsonb_typeof(%s.properties->%s) NOT IN ('boolean', 'null')"
            " OR %s.properties->%s = 'true'::jsonb)",
            alias, q, alias, q);
    else
        appendStringInfo(sql,
            " AND (jsonb_typeof(%s.properties->%s) NOT IN ('boolean', 'null')"
            " OR %s.properties->%s = 'false'::jsonb)",
            alias, q, alias, q);
    pfree(q);
}

/*
 * The part of append_pushed_where_sql below AND and OR: one predicate that
 * is not a conjunction or a disjunction.  It is kept out of line so that
 * its many locals do not enlarge the stack frame of
 * append_pushed_where_sql, which recurses once per AND or OR and so as
 * deep as a long chain of them.
 */
pg_noinline static void
append_pushed_where_leaf(StringInfo sql, const char *alias,
                         CypherAstNode *expr)
{
    CypherAstBinaryOp *bop;
    CypherAstPropAccess *pa;
    const char *prop;
    const char *sql_op;

    if (!expr)
        return;

    /* Handle unary ops: IS NULL / IS NOT NULL,
     * NOT n.prop */
    if (expr->tag == CYP_AST_UNARY_OP)
    {
        CypherAstUnaryOp *uop = (CypherAstUnaryOp *) expr;
        if ((uop->op == CYP_UNARY_IS_NULL || uop->op == CYP_UNARY_IS_NOT_NULL) &&
            uop->operand && uop->operand->tag == CYP_AST_PROP_ACCESS)
        {
            CypherAstPropAccess *upa = (CypherAstPropAccess *) uop->operand;
            const char *uprop = upa->prop_name;

            if (strcmp(uprop, PDB_KEY_SYS_ID) == 0)
            {
                bool is_edge_alias = (alias != NULL && strcmp(alias, "e") == 0);
                const char *id_col = is_edge_alias ? "edge_id" : "node_id";
                appendStringInfo(sql, " AND %s.%s IS %s",
                                 alias, id_col,
                                 uop->op == CYP_UNARY_IS_NULL ? "NULL" : "NOT NULL");
            }
            else
            {
                appendStringInfo(sql, " AND %s.properties->>%s IS %s",
                                 alias, quote_literal_cstr(uprop),
                                 uop->op == CYP_UNARY_IS_NULL ? "NULL" : "NOT NULL");
            }
        }
        /* NOT n.prop: the rows whose value is false, and every row whose
         * value is not a boolean -- the Filter keeps the predicate and
         * raises Cypher's type error for those (is_scalar_pred_pushed).
         * True, null and missing drop. */
        else if (uop->op == CYP_UNARY_NOT &&
                 uop->operand && uop->operand->tag == CYP_AST_PROP_ACCESS)
        {
            CypherAstPropAccess *upa = (CypherAstPropAccess *) uop->operand;
            append_bare_predicate_prefilter(sql, alias, upa->prop_name, false);
            return;
        }
        /* NOT (n.prop IN pdb_sql(<lit|$param>))
         *   → AND alias.properties->'prop' NOT IN (to_jsonb rows)
         *
         * NOT (id(n) IN pdb_sql(...))
         *   → AND alias.node_id NOT IN (<sql_text>) */
        else if (uop->op == CYP_UNARY_NOT
                 && uop->operand && uop->operand->tag == CYP_AST_BINARY_OP)
        {
            CypherAstBinaryOp *inner = (CypherAstBinaryOp *) uop->operand;
            if (inner->op == CYP_OP_IN
                && inner->left && inner->right
                && inner->right->tag == CYP_AST_FUNC_CALL)
            {
                CypherAstFuncCall *fc = (CypherAstFuncCall *) inner->right;
                if (fc->func_name && pg_strcasecmp(fc->func_name, "pdb_sql") == 0
                    && fc->args.count == 1 && fc->args.items[0])
                {
                    const char *sql_text = NULL;
                    if (fc->args.items[0]->tag == CYP_AST_LITERAL_STRING)
                    {
                        CypherAstLiteralString *ls =
                            (CypherAstLiteralString *) fc->args.items[0];
                        if (ls->value && ls->value[0] != '\0')
                            sql_text = cypher_raw_sql_text(ls->value, NULL);
                    }
                    else if (fc->args.items[0]->tag == CYP_AST_PARAM)
                    {
                        CypherAstParam *p = (CypherAstParam *) fc->args.items[0];
                        if (p->name && p->name[0] != '\0')
                            sql_text = cypher_raw_sql_text(NULL, p->name);
                    }
                    if (sql_text
                        && inner->left->tag == CYP_AST_PROP_ACCESS)
                    {
                        CypherAstPropAccess *ipa =
                            (CypherAstPropAccess *) inner->left;
                        /* Compare JSON values: the subquery's rows
                         * become Cypher values (an integer a number, text
                         * or a uuid a string), so 9 never matches '9'.
                         * A JSON-null property is null in Cypher: NOT
                         * (null IN ...) is null, never true. */
                        appendStringInfo(sql,
                            " AND jsonb_typeof(%s.properties->%s) <> 'null'"
                            " AND %s.properties->%s NOT IN (SELECT to_jsonb(x) FROM (%s) AS _pdbcast(x))",
                            alias, quote_literal_cstr(ipa->prop_name),
                            alias, quote_literal_cstr(ipa->prop_name),
                            sql_text);
                        return;
                    }
                    if (sql_text
                        && inner->left->tag == CYP_AST_FUNC_CALL)
                    {
                        CypherAstFuncCall *lhs =
                            (CypherAstFuncCall *) inner->left;
                        if (lhs->func_name
                            && pg_strcasecmp(lhs->func_name, "id") == 0
                            && lhs->args.count == 1 && lhs->args.items[0]
                            && lhs->args.items[0]->tag == CYP_AST_IDENT)
                        {
                            bool is_edge_alias =
                                (alias != NULL && strcmp(alias, "e") == 0);
                            const char *id_col =
                                is_edge_alias ? "edge_id" : "node_id";
                            appendStringInfo(sql,
                                " AND %s.%s NOT IN (%s)",
                                alias, id_col, sql_text);
                            return;
                        }
                    }
                }
            }
        }
        return;
    }

    /* Bare property access, WHERE n.active: the rows whose value is true,
     * and every row whose value is not a boolean, which the Filter (it
     * keeps the predicate) refuses with Cypher's type error.  False, null
     * and missing drop. */
    if (expr->tag == CYP_AST_PROP_ACCESS)
    {
        CypherAstPropAccess *upa = (CypherAstPropAccess *) expr;
        append_bare_predicate_prefilter(sql, alias, upa->prop_name, true);
        return;
    }

    if (expr->tag != CYP_AST_BINARY_OP)
        return;

    bop = (CypherAstBinaryOp *) expr;

    /* id(n) = <bound var> (planner-attached) -> the primary-key arm with
     * the value resolved from the feed row.  A resolved non-integer id
     * matches nothing: AND false (the residual Filter agrees).
     * Unresolved emits nothing. */
    if (bop->op == CYP_OP_EQ && bop->left &&
        bop->left->tag == CYP_AST_FUNC_CALL &&
        bop->right && bop->right->tag == CYP_AST_IDENT)
    {
        CypherAstFuncCall *idfc = (CypherAstFuncCall *) bop->left;

        if (idfc->func_name && pg_strcasecmp(idfc->func_name, "id") == 0 &&
            idfc->args.count == 1 && idfc->args.items[0] &&
            idfc->args.items[0]->tag == CYP_AST_IDENT)
        {
            JsonbValue v;

            if (bound_where_scalar(bop->right, &v))
            {
                bool is_edge_alias = (alias != NULL &&
                                      strcmp(alias, "e") == 0);
                const char *id_col = is_edge_alias ? "edge_id" : "node_id";

                if (v.type == jbvNumeric)
                {
                    char *num = DatumGetCString(
                        DirectFunctionCall1(numeric_out,
                            NumericGetDatum(v.val.numeric)));

                    if (strchr(num, '.') == NULL)
                        appendStringInfo(sql, " AND %s.%s = %s",
                                         alias, id_col, num);
                    else
                        appendStringInfoString(sql, " AND false");
                    pfree(num);
                }
                else
                    appendStringInfoString(sql, " AND false");
            }
            return;
        }
    }

    /* Function-wrapped predicate pushdown:
     * func(var.prop) OP const → SQL function call on JSONB property.
     * AND and OR never reach here: append_pushed_where_sql renders them. */
    if (bop->left && bop->left->tag == CYP_AST_FUNC_CALL &&
        bop->op != CYP_OP_AND && bop->op != CYP_OP_OR)
    {
        CypherAstFuncCall *fc = (CypherAstFuncCall *) bop->left;
        CypherAstPropAccess *fpa;
        const char *fprop;
        const char *sql_func_op;
        const char *func_guard = NULL;
        StringInfoData func_buf;

        /* First arg must be var.prop */
        if (fc->args.count >= 1 && fc->args.items[0] &&
            fc->args.items[0]->tag == CYP_AST_PROP_ACCESS)
        {
            fpa = (CypherAstPropAccess *) fc->args.items[0];
            fprop = fpa->prop_name;

            initStringInfo(&func_buf);

            /* Map Cypher function → SQL expression on properties */
            if (pg_strcasecmp(fc->func_name, "toUpper") == 0 ||
                pg_strcasecmp(fc->func_name, "toUPPER") == 0)
                appendStringInfo(&func_buf, "upper(%s.properties->>%s)",
                                 alias, quote_literal_cstr(fprop));
            else if (pg_strcasecmp(fc->func_name, "toLower") == 0)
                appendStringInfo(&func_buf, "lower(%s.properties->>%s)",
                                 alias, quote_literal_cstr(fprop));
            else if (pg_strcasecmp(fc->func_name, "trim") == 0)
                appendStringInfo(&func_buf, "trim(%s.properties->>%s)",
                                 alias, quote_literal_cstr(fprop));
            else if (pg_strcasecmp(fc->func_name, "ltrim") == 0)
                appendStringInfo(&func_buf, "ltrim(%s.properties->>%s)",
                                 alias, quote_literal_cstr(fprop));
            else if (pg_strcasecmp(fc->func_name, "rtrim") == 0)
                appendStringInfo(&func_buf, "rtrim(%s.properties->>%s)",
                                 alias, quote_literal_cstr(fprop));
            else if (pg_strcasecmp(fc->func_name, "reverse") == 0)
                appendStringInfo(&func_buf, "reverse(%s.properties->>%s)",
                                 alias, quote_literal_cstr(fprop));
            else if (pg_strcasecmp(fc->func_name, "toString") == 0)
                appendStringInfo(&func_buf, "(%s.properties->>%s)::text",
                                 alias, quote_literal_cstr(fprop));
            else if (pg_strcasecmp(fc->func_name, "toInteger") == 0)
                appendStringInfo(&func_buf, "(%s.properties->>%s)::numeric",
                                 alias, quote_literal_cstr(fprop));
            else if (pg_strcasecmp(fc->func_name, "toFloat") == 0)
                appendStringInfo(&func_buf, "(%s.properties->>%s)::float8",
                                 alias, quote_literal_cstr(fprop));
            else if (pg_strcasecmp(fc->func_name, "size") == 0 ||
                     pg_strcasecmp(fc->func_name, "length") == 0)
                appendStringInfo(&func_buf, "length(%s.properties->>%s)",
                                 alias, quote_literal_cstr(fprop));
            else if (pg_strcasecmp(fc->func_name, "abs") == 0)
                appendStringInfo(&func_buf, "abs((%s.properties->>%s)::numeric)",
                                 alias, quote_literal_cstr(fprop));
            else if (pg_strcasecmp(fc->func_name, "ceil") == 0 ||
                     pg_strcasecmp(fc->func_name, "ceiling") == 0)
                appendStringInfo(&func_buf, "ceil((%s.properties->>%s)::numeric)",
                                 alias, quote_literal_cstr(fprop));
            else if (pg_strcasecmp(fc->func_name, "floor") == 0)
                appendStringInfo(&func_buf, "floor((%s.properties->>%s)::numeric)",
                                 alias, quote_literal_cstr(fprop));
            else if (pg_strcasecmp(fc->func_name, "round") == 0)
                appendStringInfo(&func_buf, "round((%s.properties->>%s)::numeric)",
                                 alias, quote_literal_cstr(fprop));
            else if (pg_strcasecmp(fc->func_name, "sign") == 0)
                appendStringInfo(&func_buf, "sign((%s.properties->>%s)::numeric)",
                                 alias, quote_literal_cstr(fprop));
            /* Two-arg: left(n.prop, N), right(n.prop, N) */
            else if (pg_strcasecmp(fc->func_name, "left") == 0 &&
                     fc->args.count == 2 &&
                     fc->args.items[1]->tag == CYP_AST_LITERAL_INT)
            {
                CypherAstLiteralInt *n = (CypherAstLiteralInt *) fc->args.items[1];
                appendStringInfo(&func_buf, "left(%s.properties->>%s, %ld)",
                                 alias, quote_literal_cstr(fprop), (long) n->value);
            }
            else if (pg_strcasecmp(fc->func_name, "right") == 0 &&
                     fc->args.count == 2 &&
                     fc->args.items[1]->tag == CYP_AST_LITERAL_INT)
            {
                CypherAstLiteralInt *n = (CypherAstLiteralInt *) fc->args.items[1];
                appendStringInfo(&func_buf, "right(%s.properties->>%s, %ld)",
                                 alias, quote_literal_cstr(fprop), (long) n->value);
            }
            /* substring(n.prop, start) or substring(n.prop, start, len) */
            else if (pg_strcasecmp(fc->func_name, "substring") == 0 &&
                     fc->args.count >= 2 &&
                     fc->args.items[1]->tag == CYP_AST_LITERAL_INT)
            {
                /* Cypher substring is 0-indexed, SQL SUBSTRING is 1-indexed */
                long start = ((CypherAstLiteralInt *) fc->args.items[1])->value + 1;
                if (fc->args.count == 3 &&
                    fc->args.items[2]->tag == CYP_AST_LITERAL_INT)
                {
                    long len = ((CypherAstLiteralInt *) fc->args.items[2])->value;
                    appendStringInfo(&func_buf,
                        "substring(%s.properties->>%s FROM %ld FOR %ld)",
                        alias, quote_literal_cstr(fprop), start, len);
                }
                else
                {
                    appendStringInfo(&func_buf,
                        "substring(%s.properties->>%s FROM %ld)",
                        alias, quote_literal_cstr(fprop), start);
                }
            }
            /* replace(n.prop, from, to) */
            else if (pg_strcasecmp(fc->func_name, "replace") == 0 &&
                     fc->args.count == 3 &&
                     fc->args.items[1]->tag == CYP_AST_LITERAL_STRING &&
                     fc->args.items[2]->tag == CYP_AST_LITERAL_STRING)
            {
                CypherAstLiteralString *from_str = (CypherAstLiteralString *) fc->args.items[1];
                CypherAstLiteralString *to_str = (CypherAstLiteralString *) fc->args.items[2];
                appendStringInfo(&func_buf,
                    "replace(%s.properties->>%s, %s, %s)",
                    alias, quote_literal_cstr(fprop),
                    quote_literal_cstr(from_str->value),
                    quote_literal_cstr(to_str->value));
            }
            /* coalesce(n.prop, default) */
            else if (pg_strcasecmp(fc->func_name, "coalesce") == 0 &&
                     fc->args.count == 2 &&
                     fc->args.items[1]->tag == CYP_AST_LITERAL_STRING)
            {
                CypherAstLiteralString *def = (CypherAstLiteralString *) fc->args.items[1];
                appendStringInfo(&func_buf,
                    "coalesce(%s.properties->>%s, %s)",
                    alias, quote_literal_cstr(fprop),
                    quote_literal_cstr(def->value));
            }

            /* Which of these functions REQUIRE a string input (Cypher:
             * a non-string operand makes the predicate null), which
             * produce a string from anything (toString), and which pass
             * a default through (coalesce): the guard keeps 123 from
             * matching '1%' through the ->> stringification. */
            if (func_buf.len > 0)
            {
                if (pg_strcasecmp(fc->func_name, "toString") == 0)
                    func_guard = NULL;
                else if (pg_strcasecmp(fc->func_name, "coalesce") == 0)
                    func_guard = psprintf(
                        "(%s.properties->%s IS NULL OR "
                        "jsonb_typeof(%s.properties->%s) = 'string')",
                        alias, quote_literal_cstr(fprop),
                        alias, quote_literal_cstr(fprop));
                else
                    func_guard = psprintf(
                        "jsonb_typeof(%s.properties->%s) = 'string'",
                        alias, quote_literal_cstr(fprop));
            }

            /* If a SQL function expression was generated, emit the comparison */
            if (func_buf.len > 0)
            {
                /* Determine SQL operator */
                switch (bop->op)
                {
                    case CYP_OP_EQ:  sql_func_op = "=";  break;
                    case CYP_OP_NEQ: sql_func_op = "<>"; break;
                    case CYP_OP_LT:  sql_func_op = "<";  break;
                    case CYP_OP_GT:  sql_func_op = ">";  break;
                    case CYP_OP_LTE: sql_func_op = "<="; break;
                    case CYP_OP_GTE: sql_func_op = ">="; break;
                    default:         sql_func_op = "=";  break;
                }

                /* STARTS WITH / ENDS WITH / CONTAINS: use LIKE */
                if (bop->op == CYP_OP_STARTS_WITH &&
                    bop->right && bop->right->tag == CYP_AST_LITERAL_STRING)
                {
                    CypherAstLiteralString *lit = (CypherAstLiteralString *) bop->right;
                    char *escaped = escape_like_meta(lit->value);
                    appendStringInfo(sql, " AND (%s%s%s LIKE %s)",
                                     func_guard ? func_guard : "",
                                     func_guard ? " AND " : "",
                                     func_buf.data,
                                     quote_literal_cstr(psprintf("%s%%", escaped)));
                    pfree(escaped);
                }
                else if (bop->op == CYP_OP_ENDS_WITH &&
                         bop->right && bop->right->tag == CYP_AST_LITERAL_STRING)
                {
                    CypherAstLiteralString *lit = (CypherAstLiteralString *) bop->right;
                    char *escaped = escape_like_meta(lit->value);
                    appendStringInfo(sql, " AND (%s%s%s LIKE %s)",
                                     func_guard ? func_guard : "",
                                     func_guard ? " AND " : "",
                                     func_buf.data,
                                     quote_literal_cstr(psprintf("%%%s", escaped)));
                    pfree(escaped);
                }
                else if (bop->op == CYP_OP_CONTAINS &&
                         bop->right && bop->right->tag == CYP_AST_LITERAL_STRING)
                {
                    CypherAstLiteralString *lit = (CypherAstLiteralString *) bop->right;
                    char *escaped = escape_like_meta(lit->value);
                    appendStringInfo(sql, " AND (%s%s%s LIKE %s)",
                                     func_guard ? func_guard : "",
                                     func_guard ? " AND " : "",
                                     func_buf.data,
                                     quote_literal_cstr(psprintf("%%%s%%", escaped)));
                    pfree(escaped);
                }
                /* PARAM right-hand side, resolved through the installed
                 * parameters.  Dispatches on the resolved JSONB type,
                 * matching the literal branches below.  Only a caller's
                 * `$name` fails to resolve here (a reserved `_pdb_lit_N`
                 * name raises in resolve_param_value): emit nothing, the
                 * Filter keeps that predicate. */
                else if (bop->right && bop->right->tag == CYP_AST_PARAM)
                {
                    JsonbValue v;
                    if (resolve_param_value(bop->right, &v))
                    {
                        if (v.type == jbvString)
                        {
                            char *s = pnstrdup(v.val.string.val,
                                               v.val.string.len);
                            if (bop->op == CYP_OP_STARTS_WITH)
                            {
                                char *escaped = escape_like_meta(s);
                                appendStringInfo(sql, " AND (%s%s%s LIKE %s)",
                                    func_guard ? func_guard : "",
                                    func_guard ? " AND " : "",
                                    func_buf.data,
                                    quote_literal_cstr(psprintf("%s%%", escaped)));
                                pfree(escaped);
                            }
                            else if (bop->op == CYP_OP_ENDS_WITH)
                            {
                                char *escaped = escape_like_meta(s);
                                appendStringInfo(sql, " AND (%s%s%s LIKE %s)",
                                    func_guard ? func_guard : "",
                                    func_guard ? " AND " : "",
                                    func_buf.data,
                                    quote_literal_cstr(psprintf("%%%s", escaped)));
                                pfree(escaped);
                            }
                            else if (bop->op == CYP_OP_CONTAINS)
                            {
                                char *escaped = escape_like_meta(s);
                                appendStringInfo(sql, " AND (%s%s%s LIKE %s)",
                                    func_guard ? func_guard : "",
                                    func_guard ? " AND " : "",
                                    func_buf.data,
                                    quote_literal_cstr(psprintf("%%%s%%", escaped)));
                                pfree(escaped);
                            }
                            else
                            {
                                appendStringInfo(sql, " AND %s %s %s",
                                                 func_buf.data, sql_func_op,
                                                 quote_literal_cstr(s));
                            }
                            pfree(s);
                        }
                        else if (v.type == jbvNumeric)
                        {
                            char *num = DatumGetCString(
                                DirectFunctionCall1(numeric_out,
                                    NumericGetDatum(v.val.numeric)));
                            appendStringInfo(sql, " AND %s %s %s",
                                             func_buf.data, sql_func_op, num);
                            pfree(num);
                        }
                        else if (v.type == jbvBool)
                        {
                            appendStringInfo(sql, " AND %s %s %s",
                                             func_buf.data, sql_func_op,
                                             v.val.boolean ? "true" : "false");
                        }
                    }
                }
                /* Scalar comparison with literal */
                else if (bop->right && bop->right->tag == CYP_AST_LITERAL_STRING)
                {
                    CypherAstLiteralString *lit = (CypherAstLiteralString *) bop->right;
                    appendStringInfo(sql, " AND %s %s %s",
                                     func_buf.data, sql_func_op,
                                     quote_literal_cstr(lit->value));
                }
                else if (bop->right && bop->right->tag == CYP_AST_LITERAL_INT)
                {
                    CypherAstLiteralInt *lit = (CypherAstLiteralInt *) bop->right;
                    appendStringInfo(sql, " AND %s %s %ld",
                                     func_buf.data, sql_func_op, (long) lit->value);
                }
                else if (bop->right && bop->right->tag == CYP_AST_LITERAL_FLOAT)
                {
                    CypherAstLiteralFloat *lit = (CypherAstLiteralFloat *) bop->right;
                    appendStringInfo(sql, " AND %s %s ",
                                     func_buf.data, sql_func_op);
                    cypher_append_sql_float(sql, lit->value);
                }
                else if (bop->right && bop->right->tag == CYP_AST_LITERAL_BOOL)
                {
                    CypherAstLiteralBool *lit = (CypherAstLiteralBool *) bop->right;
                    appendStringInfo(sql, " AND %s %s %s",
                                     func_buf.data, sql_func_op,
                                     lit->value ? "true" : "false");
                }

                pfree(func_buf.data);
                return;
            }
            pfree(func_buf.data);
        }
    }

    /* id(n) IN pdb_sql(<lit|$param>).
     * Routed here when the dedicated id_subquery_sql slot on the
     * Scan/Expand was already taken by an earlier predicate; the
     * generic where-attach path lets multiple id-pdb_sql AND-chain
     * naturally via make_and_node.  Emits as
     *   AND alias.node_id IN (<sql_text>)
     * matching the dedicated emitter at the other plan-cache sites. */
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
            && rhs->args.count == 1 && rhs->args.items[0])
        {
            const char *sql_text = NULL;
            if (rhs->args.items[0]->tag == CYP_AST_LITERAL_STRING)
            {
                CypherAstLiteralString *ls =
                    (CypherAstLiteralString *) rhs->args.items[0];
                if (ls->value && ls->value[0] != '\0')
                    sql_text = cypher_raw_sql_text(ls->value, NULL);
            }
            else if (rhs->args.items[0]->tag == CYP_AST_PARAM)
            {
                CypherAstParam *p = (CypherAstParam *) rhs->args.items[0];
                if (p->name && p->name[0] != '\0')
                    sql_text = cypher_raw_sql_text(NULL, p->name);
            }
            if (sql_text)
            {
                bool is_edge_alias = (alias != NULL && strcmp(alias, "e") == 0);
                const char *id_col = is_edge_alias ? "edge_id" : "node_id";
                appendStringInfo(sql, " AND %s.%s IN (%s)",
                                 alias, id_col, sql_text);
                return;
            }
        }
    }

    /* Must be var.prop on left */
    if (!bop->left || bop->left->tag != CYP_AST_PROP_ACCESS)
        return;

    pa = (CypherAstPropAccess *) bop->left;
    prop = pa->prop_name;

    /* Handle string predicates: STARTS WITH, ENDS WITH,
     * CONTAINS, REGEX_MATCH — these use LIKE or ~ on text extraction. */
    if (bop->op == CYP_OP_STARTS_WITH || bop->op == CYP_OP_ENDS_WITH ||
        bop->op == CYP_OP_CONTAINS || bop->op == CYP_OP_REGEX_MATCH)
    {
        if (bop->right && bop->right->tag == CYP_AST_LITERAL_STRING)
        {
            CypherAstLiteralString *lit = (CypherAstLiteralString *) bop->right;
            const char *val = lit->value;

            /* ->>' stringifies numbers, booleans, and containers;
             * Cypher's string predicates are null on a non-string
             * operand.  Guard every emission with the value's jsonb
             * type so 123 never matches '1%': a pushed predicate
             * renders the evaluator's truth, not the text cast's. */
            if (bop->op == CYP_OP_STARTS_WITH)
            {
                char *escaped = escape_like_meta(val);
                appendStringInfo(sql,
                    " AND (jsonb_typeof(%s.properties->%s) = 'string'"
                    " AND %s.properties->>%s LIKE %s)",
                    alias, quote_literal_cstr(prop),
                    alias, quote_literal_cstr(prop),
                    quote_literal_cstr(psprintf("%s%%", escaped)));
                pfree(escaped);
            }
            else if (bop->op == CYP_OP_ENDS_WITH)
            {
                char *escaped = escape_like_meta(val);
                appendStringInfo(sql,
                    " AND (jsonb_typeof(%s.properties->%s) = 'string'"
                    " AND %s.properties->>%s LIKE %s)",
                    alias, quote_literal_cstr(prop),
                    alias, quote_literal_cstr(prop),
                    quote_literal_cstr(psprintf("%%%s", escaped)));
                pfree(escaped);
            }
            else if (bop->op == CYP_OP_CONTAINS)
            {
                char *escaped = escape_like_meta(val);
                appendStringInfo(sql,
                    " AND (jsonb_typeof(%s.properties->%s) = 'string'"
                    " AND %s.properties->>%s LIKE %s)",
                    alias, quote_literal_cstr(prop),
                    alias, quote_literal_cstr(prop),
                    quote_literal_cstr(psprintf("%%%s%%", escaped)));
                pfree(escaped);
            }
            else /* CYP_OP_REGEX_MATCH */
            {
                /* PostgreSQL regex operator ~.
                 * COLLATE "default" avoids ambiguity when ->> returns
                 * text without explicit collation. */
                appendStringInfo(sql,
                    " AND (jsonb_typeof(%s.properties->%s) = 'string'"
                    " AND (%s.properties->>%s) COLLATE \"default\" ~ %s)",
                    alias, quote_literal_cstr(prop),
                    alias, quote_literal_cstr(prop),
                    quote_literal_cstr(val));
            }
        }
        return;
    }

    /* Array containment: n.prop ARRAY_CONTAINS literal.
     * Generates: properties @> jsonb_build_object(prop, jsonb_build_array(value))
     * This enables GIN index scan for "value IN n.array_property" queries. */
    if (bop->op == CYP_OP_ARRAY_CONTAINS)
    {
        if (bop->right && bop->right->tag == CYP_AST_LITERAL_STRING)
        {
            CypherAstLiteralString *lit = (CypherAstLiteralString *) bop->right;
            appendStringInfo(sql,
                " AND %s.properties @> jsonb_build_object(%s, jsonb_build_array(%s::text))",
                alias, quote_literal_cstr(prop),
                quote_literal_cstr(lit->value));
        }
        else if (bop->right && bop->right->tag == CYP_AST_LITERAL_INT)
        {
            CypherAstLiteralInt *lit = (CypherAstLiteralInt *) bop->right;
            appendStringInfo(sql,
                " AND %s.properties @> jsonb_build_object(%s, jsonb_build_array(%ld::numeric))",
                alias, quote_literal_cstr(prop), (long) lit->value);
        }
        else if (bop->right && bop->right->tag == CYP_AST_LITERAL_FLOAT)
        {
            CypherAstLiteralFloat *lit = (CypherAstLiteralFloat *) bop->right;
            appendStringInfo(sql,
                " AND %s.properties @> jsonb_build_object(%s, jsonb_build_array(",
                alias, quote_literal_cstr(prop));
            cypher_append_sql_float(sql, lit->value);
            appendStringInfoString(sql, "))");
        }
        else if (bop->right && bop->right->tag == CYP_AST_LITERAL_BOOL)
        {
            CypherAstLiteralBool *lit = (CypherAstLiteralBool *) bop->right;
            appendStringInfo(sql,
                " AND %s.properties @> jsonb_build_object(%s, jsonb_build_array(%s::boolean))",
                alias, quote_literal_cstr(prop),
                lit->value ? "true" : "false");
        }
        return;
    }

    /* Determine SQL operator */
    switch (bop->op)
    {
        case CYP_OP_EQ:  sql_op = "=";  break;
        case CYP_OP_NEQ: sql_op = "<>"; break;
        case CYP_OP_LT:  sql_op = "<";  break;
        case CYP_OP_GT:  sql_op = ">";  break;
        case CYP_OP_LTE: sql_op = "<="; break;
        case CYP_OP_GTE: sql_op = ">="; break;
        case CYP_OP_IN:  sql_op = "IN"; break;
        default:
            return;  /* unsupported operator */
    }

    /* Special handling for _id: maps to the row identity column.  Note
     * that bare "id" is NOT special-cased -- the openCypher TCK and the
     * Cypher spec treat `n.id` as an ordinary property access, not a
     * metadata lookup.  (The `id(n)` function gives the node id.) */
    {
        bool is_id_prop  = false;  /* n.id is a property, never the node id */
        bool is_under_id = (strcmp(prop, PDB_KEY_SYS_ID) == 0);

        if (is_id_prop || is_under_id)
        {
            bool is_edge_alias = (alias != NULL && strcmp(alias, "e") == 0);
            const char *id_col = is_edge_alias ? "edge_id" : "node_id";

            /* IN [1, 2, 3] → id_col = ANY(ARRAY[1, 2, 3]) */
            if (bop->op == CYP_OP_IN && bop->right &&
                bop->right->tag == CYP_AST_LITERAL_LIST)
            {
                CypherAstLiteralList *list = (CypherAstLiteralList *) bop->right;
                int i;

                /* An element that is no integer (a string, a float
                 * with a fraction) never equals the id column, so
                 * skipping it is exact; an integral float (2.0) equals
                 * the id 2 and is kept (cypher_literal_exact_int64).
                 * The comma placement follows EMITTED elements, and an
                 * all-skipped list renders a valid constant, never
                 * ANY(ARRAY[]). */
                {
                    int emitted = 0;
                    int64 idv;

                    for (i = 0; i < list->elements.count; i++)
                        if (cypher_literal_exact_int64(list->elements.items[i], &idv))
                            emitted++;
                    if (emitted == 0)
                    {
                        appendStringInfoString(sql, " AND false");
                        return;
                    }
                    appendStringInfo(sql, " AND %s.%s = ANY(ARRAY[",
                                     alias, id_col);
                    emitted = 0;
                    for (i = 0; i < list->elements.count; i++)
                    {
                        if (cypher_literal_exact_int64(list->elements.items[i], &idv))
                        {
                            if (emitted > 0)
                                appendStringInfoChar(sql, ',');
                            appendStringInfo(sql, INT64_FORMAT, idv);
                            emitted++;
                        }
                    }
                    appendStringInfoString(sql, "])");
                }
                return;
            }
            if (bop->right && bop->right->tag == CYP_AST_LITERAL_INT)
            {
                CypherAstLiteralInt *lit = (CypherAstLiteralInt *) bop->right;
                appendStringInfo(sql, " AND %s.%s %s %ld",
                                 alias, id_col, sql_op,
                                 (long) lit->value);
            }
            else if (bop->right && bop->right->tag == CYP_AST_PARAM)
            {
                /* Resolve normalized integer literal at SQL-build time
                 * so the id/_id pushdown still applies. */
                JsonbValue v;
                if (resolve_param_value(bop->right, &v) &&
                    v.type == jbvNumeric)
                {
                    Datum int_d = DirectFunctionCall1(numeric_int8,
                                NumericGetDatum(v.val.numeric));
                    int64 lit_val = DatumGetInt64(int_d);
                    appendStringInfo(sql, " AND %s.%s %s %ld",
                                     alias, id_col, sql_op,
                                     (long) lit_val);
                }
                /* Unresolved (a caller's `$name` only; a reserved
                 * name raises) → emit nothing; the Filter keeps the
                 * predicate. */
            }
            return;
        }
    }

    /* `n.prop IN pdb_sql('SELECT ...')` or `n.prop IN pdb_sql($param)`:
     * inline the caller's SQL as a subquery, so PostgreSQL plans the
     * semi-join itself.  The property's jsonb value is compared with
     * to_jsonb of each row the subquery returns (below), so the subquery
     * needs no cast to text. */
    if (bop->op == CYP_OP_IN && bop->right
        && bop->right->tag == CYP_AST_FUNC_CALL)
    {
        CypherAstFuncCall *fc = (CypherAstFuncCall *) bop->right;
        if (fc->func_name && pg_strcasecmp(fc->func_name, "pdb_sql") == 0
            && fc->args.count == 1
            && fc->args.items[0])
        {
            const char *sql_text = NULL;
            if (fc->args.items[0]->tag == CYP_AST_LITERAL_STRING)
            {
                CypherAstLiteralString *ls =
                    (CypherAstLiteralString *) fc->args.items[0];
                if (ls->value && ls->value[0] != '\0')
                    sql_text = cypher_raw_sql_text(ls->value, NULL);
            }
            else if (fc->args.items[0]->tag == CYP_AST_PARAM)
            {
                CypherAstParam *p = (CypherAstParam *) fc->args.items[0];
                if (p->name && p->name[0] != '\0')
                    sql_text = cypher_raw_sql_text(NULL, p->name);
            }

            if (sql_text)
            {
                /* Compare JSON values, so the caller's pdb_sql can
                 * return whatever scalar type its column has with no
                 * cast in the query, and its rows keep their Cypher
                 * types: an integer column matches the numbers 9 and
                 * 9.0, a text, uuid or timestamp column matches
                 * strings, and 9 never matches '9'. */
                appendStringInfo(sql,
                    " AND %s.properties->%s IN (SELECT to_jsonb(x) FROM (%s) AS _pdbcast(x))",
                    alias, quote_literal_cstr(prop), sql_text);
                return;
            }
        }
    }

    /* Handle IN with literal list — use GIN-indexable @> containment.
     * Before: properties->>'name' IN ('Alice','Bob')  (seq scan)
     * After:  (properties @> '{"name":"Alice"}'::jsonb
     *          OR properties @> '{"name":"Bob"}'::jsonb)       (GIN index scan) */
    if (bop->op == CYP_OP_IN && bop->right &&
        bop->right->tag == CYP_AST_LITERAL_LIST)
    {
        CypherAstLiteralList *list = (CypherAstLiteralList *) bop->right;
        int i;
        bool first = true;
        int renderable = 0;

        if (list->elements.count == 0)
        {
            appendStringInfoString(sql, " AND false");
            return;
        }

        /* All-or-nothing (the bound-list arm's rule, below): a null
         * element may be skipped — it can only turn a non-match into
         * null, excluded either way — but any OTHER unrenderable kind
         * (a nested list, a map, an expression) refuses the WHOLE
         * rendering so the residual filter answers; a list whose
         * renderable elements all vanish is a null-only list, which
         * can never satisfy IN. */
        for (i = 0; i < list->elements.count; i++)
        {
            switch (list->elements.items[i]->tag)
            {
                case CYP_AST_LITERAL_STRING:
                case CYP_AST_LITERAL_INT:
                case CYP_AST_LITERAL_FLOAT:
                case CYP_AST_LITERAL_BOOL:
                    renderable++;
                    break;
                case CYP_AST_LITERAL_NULL:
                    break;
                default:
                    return;     /* residual filter evaluates it */
            }
        }
        if (renderable == 0)
        {
            appendStringInfoString(sql, " AND false");
            return;
        }

        appendStringInfoString(sql, " AND (");

        for (i = 0; i < list->elements.count; i++)
        {
            CypherAstNode *elem = list->elements.items[i];

            if (elem->tag == CYP_AST_LITERAL_NULL)
                continue;
            if (!first)
                appendStringInfoString(sql, " OR ");
            first = false;

            if (elem->tag == CYP_AST_LITERAL_STRING)
            {
                CypherAstLiteralString *s = (CypherAstLiteralString *) elem;
                /* Build: alias.properties @> '{"prop":"value"}'::jsonb */
                appendStringInfo(sql,
                    "%s.properties @> jsonb_build_object(%s, %s::text)",
                    alias, quote_literal_cstr(prop),
                    quote_literal_cstr(s->value));
            }
            else if (elem->tag == CYP_AST_LITERAL_INT)
            {
                CypherAstLiteralInt *n = (CypherAstLiteralInt *) elem;
                appendStringInfo(sql,
                    "%s.properties @> jsonb_build_object(%s, %ld::numeric)",
                    alias, quote_literal_cstr(prop), (long) n->value);
            }
            else if (elem->tag == CYP_AST_LITERAL_FLOAT)
            {
                CypherAstLiteralFloat *f = (CypherAstLiteralFloat *) elem;
                appendStringInfo(sql,
                    "%s.properties @> jsonb_build_object(%s, ",
                    alias, quote_literal_cstr(prop));
                cypher_append_sql_float(sql, f->value);
                appendStringInfoChar(sql, ')');
            }
            else if (elem->tag == CYP_AST_LITERAL_BOOL)
            {
                CypherAstLiteralBool *b = (CypherAstLiteralBool *) elem;
                appendStringInfo(sql,
                    "%s.properties @> jsonb_build_object(%s, %s::boolean)",
                    alias, quote_literal_cstr(prop),
                    b->value ? "true" : "false");
            }
        }

        appendStringInfoChar(sql, ')');
        return;
    }

    /* IN with a bound-variable list RHS -- resolve the list from the
     * feed row and render the same OR-of-containments the literal list
     * gets (GIN BitmapOr).  Null elements are skipped (a null element
     * can only turn a non-match into null, filtered either way); an
     * empty list matches nothing; a non-list value or nested elements
     * stay with the residual Filter. */
    if (bop->op == CYP_OP_IN && bop->right &&
        bop->right->tag == CYP_AST_IDENT)
    {
        Datum d = bound_where_eval(bop->right);

        if (DatumGetPointer(d) != NULL)
        {
            Jsonb *jb = DatumGetJsonbP(d);

            if (JB_ROOT_IS_ARRAY(jb) && !JB_ROOT_IS_SCALAR(jb))
            {
                JsonbIterator *it = JsonbIteratorInit(&jb->root);
                JsonbValue     v;
                JsonbIteratorToken tok;
                StringInfoData branches;
                bool  emitted_any = false;
                bool  ok = true;

                initStringInfo(&branches);
                while (ok && (tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
                {
                    if (tok != WJB_ELEM)
                        continue;
                    if (v.type == jbvNull)
                        continue;
                    if (v.type != jbvString && v.type != jbvNumeric &&
                        v.type != jbvBool)
                    {
                        ok = false;
                        break;
                    }
                    if (emitted_any)
                        appendStringInfoString(&branches, " OR ");
                    emitted_any = true;
                    if (v.type == jbvString)
                    {
                        char *s = pnstrdup(v.val.string.val,
                                           v.val.string.len);

                        appendStringInfo(&branches,
                            "%s.properties @> jsonb_build_object(%s, %s::text)",
                            alias, quote_literal_cstr(prop),
                            quote_literal_cstr(s));
                        pfree(s);
                    }
                    else if (v.type == jbvNumeric)
                    {
                        char *num = DatumGetCString(
                            DirectFunctionCall1(numeric_out,
                                NumericGetDatum(v.val.numeric)));

                        appendStringInfo(&branches,
                            "%s.properties @> jsonb_build_object(%s, %s::numeric)",
                            alias, quote_literal_cstr(prop), num);
                        pfree(num);
                    }
                    else
                        appendStringInfo(&branches,
                            "%s.properties @> jsonb_build_object(%s, %s::boolean)",
                            alias, quote_literal_cstr(prop),
                            v.val.boolean ? "true" : "false");
                }
                if (ok)
                {
                    if (!emitted_any)
                        appendStringInfoString(sql, " AND false");
                    else if (pushed_where_prefer_any)
                    {
                        /* The same elements as a jsonb array: one
                         * extraction per candidate row, jsonb equality
                         * (the containment's semantics for a scalar). */
                        JsonbIterator *it2 = JsonbIteratorInit(&jb->root);
                        JsonbValue     v2;
                        JsonbIteratorToken tok2;
                        bool           first2 = true;

                        appendStringInfo(sql, " AND %s.properties->%s = ANY(ARRAY[",
                                         alias, quote_literal_cstr(prop));
                        while ((tok2 = JsonbIteratorNext(&it2, &v2, true)) != WJB_DONE)
                        {
                            Jsonb *ej;
                            char  *etxt;

                            if (tok2 != WJB_ELEM || v2.type == jbvNull)
                                continue;
                            ej = JsonbValueToJsonb(&v2);
                            etxt = JsonbToCString(NULL, &ej->root, VARSIZE(ej));
                            if (!first2)
                                appendStringInfoChar(sql, ',');
                            first2 = false;
                            appendStringInfo(sql, "%s::jsonb", quote_literal_cstr(etxt));
                            pfree(etxt);
                        }
                        appendStringInfoString(sql, "]::jsonb[])");
                    }
                    else
                        appendStringInfo(sql, " AND (%s)", branches.data);
                }
                pfree(branches.data);
                return;
            }
        }
        return;         /* unresolved: the residual Filter answers */
    }

    /* Scalar comparison with a bound-variable RHS -- resolve against the
     * feed row and dispatch exactly as the PARAM arm below.  Unresolved
     * (no feed, unbound or null variable, non-scalar value) emits
     * nothing: the residual Filter answers. */
    if (bop->right && bop->right->tag == CYP_AST_IDENT)
    {
        JsonbValue v;

        if (bound_where_scalar(bop->right, &v))
        {
            if (v.type == jbvString)
            {
                char *s = pnstrdup(v.val.string.val, v.val.string.len);

                append_exact_cmp_sql(sql, alias, prop, bop->op, 's', s);
                pfree(s);
            }
            else if (v.type == jbvNumeric)
            {
                char *num = DatumGetCString(
                    DirectFunctionCall1(numeric_out,
                        NumericGetDatum(v.val.numeric)));

                append_exact_cmp_sql(sql, alias, prop, bop->op, 'n', num);
                pfree(num);
            }
            else if (v.type == jbvBool)
                append_exact_cmp_sql(sql, alias, prop, bop->op, 'b',
                                     v.val.boolean ? "true" : "false");
        }
        return;
    }

    /* Handle scalar comparison with PARAM right-hand side.
     * Resolves the param's current value through the installed
     * parameters and dispatches to the same SQL forms used for AST
     * literals.  A reserved `_pdb_lit_N` name always resolves or raises
     * (resolve_param_value): the planner strips its predicate from the
     * Filter, so nothing else would evaluate it. */
    if (bop->right && bop->right->tag == CYP_AST_PARAM)
    {
        JsonbValue v;
        if (resolve_param_value(bop->right, &v))
        {
            if (v.type == jbvString)
            {
                char *s = pnstrdup(v.val.string.val, v.val.string.len);

                append_exact_cmp_sql(sql, alias, prop, bop->op, 's', s);
                pfree(s);
                return;
            }
            if (v.type == jbvNumeric)
            {
                char *num = DatumGetCString(
                    DirectFunctionCall1(numeric_out,
                        NumericGetDatum(v.val.numeric)));

                append_exact_cmp_sql(sql, alias, prop, bop->op, 'n', num);
                pfree(num);
                return;
            }
            if (v.type == jbvBool)
            {
                append_exact_cmp_sql(sql, alias, prop, bop->op, 'b',
                                     v.val.boolean ? "true" : "false");
                return;
            }
        }
        /* A caller's `$name` with no scalar value — emit nothing.  The
         * Filter keeps every predicate over such a name and answers it
         * (or raises "parameter not found"); only predicates over a
         * reserved name are stripped, and those resolve or raise above. */
        return;
    }

    /* Handle scalar comparison with string constant.
     * For equality (=), use GIN-indexable @> containment.
     * For other ops (>, <, <>, etc.), use ->> text extraction. */
    if (bop->right && bop->right->tag == CYP_AST_LITERAL_STRING)
    {
        CypherAstLiteralString *lit = (CypherAstLiteralString *) bop->right;

        append_exact_cmp_sql(sql, alias, prop, bop->op, 's', lit->value);
        return;
    }

    /*
     * Handle scalar comparison with numeric constant.
     * Guard with jsonb_typeof check to avoid "invalid input syntax for type
     * numeric" when the property holds a non-numeric value (e.g., a string).
     * PostgreSQL short-circuits AND, so the cast is never attempted on
     * non-numeric values.
     */
    if (bop->right && bop->right->tag == CYP_AST_LITERAL_INT)
    {
        CypherAstLiteralInt *lit = (CypherAstLiteralInt *) bop->right;
        char buf[32];

        snprintf(buf, sizeof(buf), "%ld", (long) lit->value);
        append_exact_cmp_sql(sql, alias, prop, bop->op, 'n', buf);
        return;
    }

    if (bop->right && bop->right->tag == CYP_AST_LITERAL_FLOAT)
    {
        CypherAstLiteralFloat *lit = (CypherAstLiteralFloat *) bop->right;
        char buf[CYPHER_FLOAT_TEXT_LEN];

        cypher_float_sql_text(lit->value, buf, sizeof(buf));
        append_exact_cmp_sql(sql, alias, prop, bop->op, 'n', buf);
        return;
    }

    /* Handle boolean constant — guard with jsonb_typeof for type safety */
    if (bop->right && bop->right->tag == CYP_AST_LITERAL_BOOL)
    {
        CypherAstLiteralBool *lit = (CypherAstLiteralBool *) bop->right;

        append_exact_cmp_sql(sql, alias, prop, bop->op, 'b',
                             lit->value ? "true" : "false");
        return;
    }
}

/*
 * Append the SQL for a WHERE predicate the planner pushed down to a node
 * or edge alias: one " AND ..." term per conjunct it can render, walking
 * the expression tree.  It renders comparisons of a property with a
 * literal or parameter (through the exact comparator above), IN lists,
 * string predicates, a property read as a boolean, IS NULL, a few
 * functions wrapped around a property, AND and OR, id(n) tests and
 * pdb_sql() subqueries.  A predicate it cannot render emits nothing.
 */
void
append_pushed_where_sql(StringInfo sql, const char *alias,
                        CypherAstNode *expr)
{
    CypherAstBinaryOp *bop;

    check_stack_depth();

    if (!expr)
        return;
    if (expr->tag != CYP_AST_BINARY_OP ||
        (((CypherAstBinaryOp *) expr)->op != CYP_OP_AND &&
         ((CypherAstBinaryOp *) expr)->op != CYP_OP_OR))
    {
        append_pushed_where_leaf(sql, alias, expr);
        return;
    }
    bop = (CypherAstBinaryOp *) expr;

    /* AND: recurse on both sides */
    if (bop->op == CYP_OP_AND)
    {
        append_pushed_where_sql(sql, alias, bop->left);
        append_pushed_where_sql(sql, alias, bop->right);
        return;
    }

    /* OR: generate (left_cond OR right_cond) wrapped in AND.
     * Each branch is rendered into a temporary buffer; the leading " AND "
     * (5 chars) is stripped so the branches can join with " OR ".
     *
     * When plexaridb.opt_or_index_utilization is on, equality
     * branches (prop = literal) are rewritten from properties->>'key' = 'value'
     * to properties @> jsonb_build_object('key', 'value'::text), enabling
     * PostgreSQL BitmapOr scans via GIN indexes on the properties column.
     * Non-equality branches (>, <, STARTS WITH, etc.) use normal rendering.
     * Nested ORs are handled recursively. */
    if (bop->op == CYP_OP_OR)
    {
        StringInfoData left_buf;
        StringInfoData right_buf;

        initStringInfo(&left_buf);
        initStringInfo(&right_buf);

        if (plexaridb_opt_or_index_utilization)
        {
            append_or_branch_gin(&left_buf, alias, bop->left);
            append_or_branch_gin(&right_buf, alias, bop->right);
        }
        else
        {
            append_pushed_where_sql(&left_buf, alias, bop->left);
            append_pushed_where_sql(&right_buf, alias, bop->right);
        }

        /* Both branches or neither: a branch that renders nothing (a
         * shape the renderer does not know, a parameter it cannot
         * resolve) leaves the OR unrendered -- the residual Filter, which
         * keeps every OR, decides it.  One branch alone would be a
         * stricter filter than the OR and drop the other branch's rows. */
        if (left_buf.len > 5 && right_buf.len > 5)
        {
            appendStringInfoString(sql, " AND (");
            /* Strip leading " AND " from each branch */
            appendStringInfoString(sql, left_buf.data + 5);
            appendStringInfoString(sql, " OR ");
            appendStringInfoString(sql, right_buf.data + 5);
            appendStringInfoChar(sql, ')');
        }

        pfree(left_buf.data);
        pfree(right_buf.data);
        return;
    }
}

/* ============================================================================
 * Composite Containment Optimization
 *
 * When multiple equality conditions on the same node's properties are ANDed,
 * combine them into a single JSONB @> containment check instead of separate
 * per-property conditions.  This enables a single GIN index scan rather than
 * multiple index lookups or per-condition filtering.
 *
 * Before: AND properties @> '{"name":"Alice"}'::jsonb
 *         AND jsonb_typeof(properties->'age') = 'number'
 *         AND (properties->>'age')::numeric = 30
 * After:  AND properties @> '{"name":"Alice","age":30}'::jsonb
 *         (single GIN index scan)
 *
 * Non-equality conditions (>, <, LIKE, etc.) are emitted individually,
 * since GIN can't accelerate range/pattern predicates.
 * ============================================================================ */

#define MAX_COMPOSITE_EQ 32

/* CompositeEqEntry is defined in cypher_exec_helpers.h */

/* Collect equality conditions suitable for @> containment merging.
 * Returns the number of equalities collected. Non-equality conditions
 * are stored in the 'remaining' array. */
int
collect_eq_conditions(CypherAstNode *expr,
                      CompositeEqEntry *eq_out, int max_eq,
                      CypherAstNode **remaining, int max_rem, int *rem_count)
{
    int eq_count = 0;
    CypherAstBinaryOp *bop;

    check_stack_depth();

    if (!expr)
        return 0;

    if (expr->tag == CYP_AST_BINARY_OP)
    {
        bop = (CypherAstBinaryOp *) expr;

        /* AND: recurse into both sides */
        if (bop->op == CYP_OP_AND)
        {
            eq_count += collect_eq_conditions(bop->left,
                                              eq_out + eq_count,
                                              max_eq - eq_count,
                                              remaining, max_rem, rem_count);
            eq_count += collect_eq_conditions(bop->right,
                                              eq_out + eq_count,
                                              max_eq - eq_count,
                                              remaining, max_rem, rem_count);
            return eq_count;
        }

        /* Equality on prop = literal_string, literal_int, literal_float,
         * literal_bool.  Also accept CYP_AST_PARAM whose value is
         * resolvable through cypher_current_lit_params (the literal
         * normalizer replaces a statement's literals with such
         * parameters, so one cached plan serves many values). */
        if (bop->op == CYP_OP_EQ &&
            bop->left && bop->left->tag == CYP_AST_PROP_ACCESS &&
            bop->right && eq_count < max_eq)
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *) bop->left;

            /* Not _id (the node id) nor id (a property, left to
             * append_pushed_where_sql's comparison, as above) */
            if (strcmp(pa->prop_name, PDB_KEY_SYS_ID) != 0 &&
                strcmp(pa->prop_name, "id") != 0 &&
                (bop->right->tag == CYP_AST_LITERAL_STRING ||
                 bop->right->tag == CYP_AST_LITERAL_INT ||
                 bop->right->tag == CYP_AST_LITERAL_FLOAT ||
                 bop->right->tag == CYP_AST_LITERAL_BOOL ||
                 bop->right->tag == CYP_AST_PARAM))
            {
                eq_out[eq_count].prop_name = pa->prop_name;
                eq_out[eq_count].value_node = bop->right;
                return eq_count + 1;
            }
        }
    }

    /* Non-equality or non-AND: store as remaining */
    if (*rem_count < max_rem)
    {
        remaining[*rem_count] = expr;
        (*rem_count)++;
    }

    return eq_count;
}

/* Emit a merged @> containment for collected equalities, plus individual
 * conditions for non-equality predicates. */
void
append_composite_where_sql(StringInfo sql, const char *alias,
                            CypherAstNode *expr)
{
    CompositeEqEntry equalities[MAX_COMPOSITE_EQ];
    CypherAstNode *remaining[MAX_COMPOSITE_EQ];
    int eq_count = 0;
    int rem_count = 0;
    int i;

    if (!expr)
        return;

    eq_count = collect_eq_conditions(expr, equalities, MAX_COMPOSITE_EQ,
                                     remaining, MAX_COMPOSITE_EQ, &rem_count);

    /* Single equality also benefits from GIN @> containment.
     * properties @> '{"key": value}' uses the GIN index on properties,
     * whereas properties->>'key' = value requires a separate B-tree
     * expression index. Fall back only when no equalities found. */
    if (eq_count < 1)
    {
        append_pushed_where_sql(sql, alias, expr);
        return;
    }

    /* Pre-scan: if any equality has a PARAM RHS that doesn't resolve
     * (params snapshot missing or wrong shape), the composite emit
     * would have to inject NULL into jsonb_build_object — and
     * `properties @> jsonb_build_object('k', NULL)` matches NO rows,
     * not all rows.  That would silently filter out everything and hide
     * the parameter error the Filter above the scan raises.
     *
     * Bail to the per-predicate emitter (append_pushed_where_sql),
     * which emits nothing for an unresolved caller's `$name` and lets
     * the Filter raise the proper "parameter not found" / "no params
     * provided" error via cypher_eval_expr.  A reserved `_pdb_lit_N`
     * name with no value raises in resolve_param_value itself. */
    for (i = 0; i < eq_count; i++)
    {
        if (equalities[i].value_node->tag == CYP_AST_PARAM)
        {
            JsonbValue v;
            if (!resolve_param_value(equalities[i].value_node, &v))
            {
                append_pushed_where_sql(sql, alias, expr);
                return;
            }
        }
    }

    composite_last_eq_count = eq_count;

    /* Build merged containment: AND alias.properties @> '{"k1":v1,"k2":v2}'::jsonb
     * Use jsonb_build_object() for type-safe construction.  The
     * label-filter variant omits it (the ->> conjuncts below carry the
     * same predicates). */
    if (!composite_no_containment)
    {
    appendStringInfo(sql, " AND %s.properties @> jsonb_build_object(", alias);
    for (i = 0; i < eq_count; i++)
    {
        if (i > 0)
            appendStringInfoString(sql, ", ");

        appendStringInfoString(sql, quote_literal_cstr(equalities[i].prop_name));
        appendStringInfoString(sql, ", ");

        switch (equalities[i].value_node->tag)
        {
            case CYP_AST_LITERAL_STRING:
            {
                CypherAstLiteralString *s =
                    (CypherAstLiteralString *) equalities[i].value_node;
                appendStringInfo(sql, "%s::text",
                                 quote_literal_cstr(s->value));
                break;
            }
            case CYP_AST_LITERAL_INT:
            {
                CypherAstLiteralInt *n =
                    (CypherAstLiteralInt *) equalities[i].value_node;
                appendStringInfo(sql, "%ld::numeric", (long) n->value);
                break;
            }
            case CYP_AST_LITERAL_FLOAT:
            {
                CypherAstLiteralFloat *f =
                    (CypherAstLiteralFloat *) equalities[i].value_node;
                cypher_append_sql_float(sql, f->value);
                break;
            }
            case CYP_AST_LITERAL_BOOL:
            {
                CypherAstLiteralBool *b =
                    (CypherAstLiteralBool *) equalities[i].value_node;
                appendStringInfo(sql, "%s::boolean",
                                 b->value ? "true" : "false");
                break;
            }
            case CYP_AST_PARAM:
            {
                /* Resolve normalized literal at SQL-build time. */
                JsonbValue v;
                if (!resolve_param_value(equalities[i].value_node, &v))
                {
                    /* Non-scalar or a caller's `$name` with no value
                     * (a reserved name raises) — can't push down.  Emit
                     * a no-op-but-syntax-valid value so the surrounding
                     * jsonb_build_object stays well-formed; the Filter
                     * keeps a predicate over a caller's name. */
                    appendStringInfoString(sql, "NULL");
                    break;
                }
                if (v.type == jbvString)
                {
                    char *s = pnstrdup(v.val.string.val, v.val.string.len);
                    appendStringInfo(sql, "%s::text", quote_literal_cstr(s));
                    pfree(s);
                }
                else if (v.type == jbvNumeric)
                {
                    char *num = DatumGetCString(
                        DirectFunctionCall1(numeric_out,
                            NumericGetDatum(v.val.numeric)));
                    appendStringInfo(sql, "%s::numeric", num);
                    pfree(num);
                }
                else if (v.type == jbvBool)
                {
                    appendStringInfo(sql, "%s::boolean",
                                     v.val.boolean ? "true" : "false");
                }
                else
                {
                    appendStringInfoString(sql, "NULL");
                }
                break;
            }
            default:
                break;
        }
    }
    appendStringInfoString(sql, ")");
    }

    /* Also emit individual ->> extraction conditions for each
     * equality predicate.  This is redundant with the @> containment above,
     * but enables PostgreSQL's planner to use B-tree expression indexes on
     * individual JSONB properties (e.g. CREATE INDEX ON pdb_nodes
     * ((properties->>'name'))).  The GIN index handles the @> condition;
     * the B-tree expression index handles the ->> condition.  PG's optimizer
     * picks whichever index is cheaper — they never both scan. */
    for (i = 0; i < eq_count; i++)
    {
        switch (equalities[i].value_node->tag)
        {
            case CYP_AST_LITERAL_STRING:
            {
                CypherAstLiteralString *s =
                    (CypherAstLiteralString *) equalities[i].value_node;
                /* Without the containment beside it, ->> would match the
                 * number 9 to the string '9': compare JSON values, as the
                 * number and boolean arms do. */
                if (composite_no_containment)
                    appendStringInfo(sql,
                        " AND %s.properties->%s = to_jsonb(%s::text)",
                        alias,
                        quote_literal_cstr(equalities[i].prop_name),
                        quote_literal_cstr(s->value));
                else
                appendStringInfo(sql, " AND %s.properties->>%s = %s",
                                 alias,
                                 quote_literal_cstr(equalities[i].prop_name),
                                 quote_literal_cstr(s->value));
                break;
            }
            case CYP_AST_LITERAL_INT:
            {
                CypherAstLiteralInt *n =
                    (CypherAstLiteralInt *) equalities[i].value_node;
                /* The label-filter arm evaluates this on every label
                 * row, so it must not cast: jsonb equality compares
                 * numbers numerically (5 = 5.0) and a string never
                 * errors.  The containment arm keeps the cast form the
                 * expression indexes match. */
                if (composite_no_containment)
                    appendStringInfo(sql,
                        " AND %s.properties->%s = to_jsonb(%ld::numeric)",
                        alias,
                        quote_literal_cstr(equalities[i].prop_name),
                        (long) n->value);
                else
                appendStringInfo(sql,
                    " AND (%s.properties->>%s)::numeric = %ld",
                    alias,
                    quote_literal_cstr(equalities[i].prop_name),
                    (long) n->value);
                break;
            }
            case CYP_AST_LITERAL_FLOAT:
            {
                CypherAstLiteralFloat *f =
                    (CypherAstLiteralFloat *) equalities[i].value_node;
                if (composite_no_containment)
                {
                    appendStringInfo(sql,
                        " AND %s.properties->%s = to_jsonb(",
                        alias,
                        quote_literal_cstr(equalities[i].prop_name));
                    cypher_append_sql_float(sql, f->value);
                    appendStringInfoChar(sql, ')');
                }
                else
                {
                    appendStringInfo(sql,
                        " AND (%s.properties->>%s)::numeric = ",
                        alias,
                        quote_literal_cstr(equalities[i].prop_name));
                    cypher_append_sql_float(sql, f->value);
                }
                break;
            }
            case CYP_AST_LITERAL_BOOL:
            {
                CypherAstLiteralBool *b =
                    (CypherAstLiteralBool *) equalities[i].value_node;
                if (composite_no_containment)
                    appendStringInfo(sql,
                        " AND %s.properties->%s = %s::jsonb",
                        alias,
                        quote_literal_cstr(equalities[i].prop_name),
                        b->value ? "'true'" : "'false'");
                else
                appendStringInfo(sql,
                    " AND (%s.properties->>%s)::boolean = %s",
                    alias,
                    quote_literal_cstr(equalities[i].prop_name),
                    b->value ? "true" : "false");
                break;
            }
            case CYP_AST_PARAM:
            {
                /* Resolve and dispatch on the JSONB type.  When the
                 * value is non-scalar or a caller's `$name` has none
                 * (a reserved name raises), skip the redundant ->>
                 * condition (the @> containment above is still correct
                 * and the Filter keeps a predicate over a caller's
                 * name). */
                JsonbValue v;
                if (!resolve_param_value(equalities[i].value_node, &v))
                    break;
                if (v.type == jbvString)
                {
                    char *s = pnstrdup(v.val.string.val, v.val.string.len);
                    if (composite_no_containment)
                        appendStringInfo(sql,
                            " AND %s.properties->%s = to_jsonb(%s::text)",
                            alias,
                            quote_literal_cstr(equalities[i].prop_name),
                            quote_literal_cstr(s));
                    else
                    appendStringInfo(sql,
                        " AND %s.properties->>%s = %s",
                        alias,
                        quote_literal_cstr(equalities[i].prop_name),
                        quote_literal_cstr(s));
                    pfree(s);
                }
                else if (v.type == jbvNumeric)
                {
                    char *num = DatumGetCString(
                        DirectFunctionCall1(numeric_out,
                            NumericGetDatum(v.val.numeric)));
                    if (composite_no_containment)
                        appendStringInfo(sql,
                            " AND %s.properties->%s = to_jsonb(%s::numeric)",
                            alias,
                            quote_literal_cstr(equalities[i].prop_name),
                            num);
                    else
                    appendStringInfo(sql,
                        " AND (%s.properties->>%s)::numeric = %s",
                        alias,
                        quote_literal_cstr(equalities[i].prop_name),
                        num);
                    pfree(num);
                }
                else if (v.type == jbvBool)
                {
                    if (composite_no_containment)
                        appendStringInfo(sql,
                            " AND %s.properties->%s = %s::jsonb",
                            alias,
                            quote_literal_cstr(equalities[i].prop_name),
                            v.val.boolean ? "'true'" : "'false'");
                    else
                    appendStringInfo(sql,
                        " AND (%s.properties->>%s)::boolean = %s",
                        alias,
                        quote_literal_cstr(equalities[i].prop_name),
                        v.val.boolean ? "true" : "false");
                }
                break;
            }
            default:
                break;
        }
    }

    /* Emit remaining non-equality conditions individually */
    for (i = 0; i < rem_count; i++)
        append_pushed_where_sql(sql, alias, remaining[i]);
}

/* ============================================================================
 * Row slot management
 * ============================================================================ */

/* Ensure row has enough slots */
void
row_ensure_slots(CypherExecRow *row, int needed)
{
    if (needed > row->slot_count)
    {
        int old_count = row->slot_count;
        Datum *old_vals = row->values;
        bool *old_nulls = row->nulls;
        Datum *new_vals = palloc0(needed * sizeof(Datum));
        bool *new_nulls = palloc0(needed * sizeof(bool));

        if (old_vals)
        {
            memcpy(new_vals, old_vals, old_count * sizeof(Datum));
            memcpy(new_nulls, old_nulls, old_count * sizeof(bool));
            pfree(old_vals);
            pfree(old_nulls);
        }
        memset(new_nulls + old_count, 1, (needed - old_count) * sizeof(bool));
        row->values = new_vals;
        row->nulls = new_nulls;
        row->slot_count = needed;
    }
}

/* ============================================================================
 * Anti-join NOT EXISTS SQL generation
 *
 * Appends AND NOT EXISTS (SELECT 1 FROM pdb_edges ...) clauses to a SQL
 * query being built. Called from ScanNodes and Expand SQL builders.  The
 * edges it asks about are the statement's visible ones: an edge the scope
 * hides does not make the pattern exist.
 *
 * The node_col parameter is the SQL column expression for the bound node's
 * node_id (e.g., "_s.node_id" for ScanNodes, "n.node_id" for Expand dst).
 * ============================================================================ */
void
append_anti_join_sql(StringInfo sql, const char *node_col,
                     CypherExecContext *ctx,
                     char **edge_types, int edge_type_count,
                     CypherRelDir direction,
                     char **dst_labels, int dst_label_count)
{
    check_stack_depth();

    /* Undirected with an end label: the pattern exists when it does
     * outgoing or incoming, each with its own far end -- the edge's other
     * endpoint, which one SQL test of to_node would miss for an edge
     * pointing at the bound node */
    if (direction == CYP_REL_BOTH && dst_label_count > 0)
    {
        append_anti_join_sql(sql, node_col, ctx, edge_types, edge_type_count,
                             CYP_REL_RIGHT, dst_labels, dst_label_count);
        append_anti_join_sql(sql, node_col, ctx, edge_types, edge_type_count,
                             CYP_REL_LEFT, dst_labels, dst_label_count);
        return;
    }

    appendStringInfoString(sql, " AND NOT EXISTS (SELECT 1 FROM pdb_edges _aj WHERE ");

    /* Connect the anti-join edge to the bound node */
    if (direction == CYP_REL_RIGHT)
        appendStringInfo(sql, "_aj.from_node = %s", node_col);
    else if (direction == CYP_REL_LEFT)
        appendStringInfo(sql, "_aj.to_node = %s", node_col);
    else /* BOTH */
        appendStringInfo(sql, "(_aj.from_node = %s OR _aj.to_node = %s)",
                         node_col, node_col);

    cypher_scope_clause(sql, "_aj", PDB_SCOPE_EDGE, ctx);

    /* Edge type filter */
    if (edge_type_count == 1)
    {
        char *q = quote_literal_cstr(edge_types[0]);
        appendStringInfo(sql, " AND _aj.edge_type = %s", q);
        pfree(q);
    }
    else if (edge_type_count > 1)
    {
        int t;
        appendStringInfoString(sql, " AND _aj.edge_type IN (");
        for (t = 0; t < edge_type_count; t++)
        {
            char *q = quote_literal_cstr(edge_types[t]);
            if (t > 0) appendStringInfoChar(sql, ',');
            appendStringInfoString(sql, q);
            pfree(q);
        }
        appendStringInfoChar(sql, ')');
    }

    /* Destination label filter: the far end of the edge has the labels
     * (an undirected pattern with labels came here one direction at a
     * time) */
    if (dst_label_count > 0)
    {
        const char *target_col = (direction == CYP_REL_LEFT)
            ? "_aj.from_node" : "_aj.to_node";

        appendStringInfo(sql,
            " AND EXISTS (SELECT 1 FROM pdb_nodes _ajn WHERE _ajn.node_id = %s",
            target_col);
        cypher_scope_clause(sql, "_ajn", PDB_SCOPE_NODE, ctx);

        append_label_cont_and_list(sql, "_ajn.node_labels",
                                   dst_labels, dst_label_count);
        appendStringInfoChar(sql, ')');   /* closes the nested EXISTS */
    }

    appendStringInfoChar(sql, ')');
}

/*
 * Whether a node scan returns every node of its labels: no inline map, no
 * pushed WHERE, no id filter (a literal, a parameter, a list or a
 * subquery), no spatial filter, no pattern predicate pushed into it (an
 * anti-join) and no LIMIT or SKIP.  A tier that renders a scan by its
 * labels alone, or reads the label's extent from the store, serves the
 * scan only then; one that renders the scan's filters renders the
 * anti-joins too (append_scan_anti_joins).
 */
bool
cypher_scan_keeps_label(const CypherPlanScanNodes *scan)
{
    return scan->inline_props == NULL &&
           scan->scan_where_expr == NULL &&
           scan->node_id_filter < 0 &&
           scan->node_id_param_name == NULL &&
           scan->id_list_filter == NULL &&
           scan->id_subquery_sql == NULL &&
           scan->id_subquery_sql_param_name == NULL &&
           scan->spatial_box == NULL &&
           scan->anti_join_count == 0 &&
           scan->limit_hint <= 0 &&
           scan->skip_hint <= 0;
}

/*
 * Append the scan's id(n) [NOT] IN pdb_sql(...) test on id_col, the
 * subquery the planner moved out of every Filter onto the scan; nothing
 * when the scan has none.  A tier that renders a scan into its own SQL
 * appends it here or declines on the scan's id_subquery_sql: without it
 * the SQL answers for every node of the scan's labels.
 */
void
append_scan_id_subquery(StringInfo sql, const CypherPlanScanNodes *scan,
                        const char *id_col)
{
    if (scan->id_subquery_sql == NULL && scan->id_subquery_sql_param_name == NULL)
        return;
    appendStringInfo(sql, " AND %s %s IN (%s)", id_col,
                     scan->id_subquery_sql_negated ? "NOT" : "",
                     cypher_raw_sql_text(scan->id_subquery_sql,
                                         scan->id_subquery_sql_param_name));
}

/*
 * Append all anti-join hints from a ScanNodes plan node.
 */
void
append_scan_anti_joins(StringInfo sql, CypherPlanScanNodes *scan,
                       const char *node_col, CypherExecContext *ctx)
{
    int i;
    for (i = 0; i < scan->anti_join_count; i++)
    {
        append_anti_join_sql(sql, node_col, ctx,
                             scan->anti_join_edge_types[i],
                             scan->anti_join_edge_type_counts[i],
                             scan->anti_join_directions[i],
                             scan->anti_join_dst_labels[i],
                             scan->anti_join_dst_label_counts[i]);
    }
}

/*
 * Append all anti-join hints from an Expand plan node.
 */
void
append_expand_anti_joins(StringInfo sql, CypherPlanExpand *exp,
                         const char *node_col, CypherExecContext *ctx)
{
    int i;
    for (i = 0; i < exp->anti_join_count; i++)
    {
        append_anti_join_sql(sql, node_col, ctx,
                             exp->anti_join_edge_types[i],
                             exp->anti_join_edge_type_counts[i],
                             exp->anti_join_directions[i],
                             exp->anti_join_dst_labels[i],
                             exp->anti_join_dst_label_counts[i]);
    }
}

/*
 * The store's value-sorted pairs at the scan: an equality on a registered
 * key of the label's type -- an inline property {k: v} or a pushed WHERE
 * conjunct n.k = v with a string or integer literal -- resolves to node
 * ids at emission, the way the hot-property id probe does, and the
 * predicate
 * itself stays in the SQL as the check (the ids are every node that can
 * match under the snapshot: the pairs' matches, and the label's touched
 * nodes that hold the value, numbers compared by value).  The
 * first key that resolves wins; the store declines when it cannot prove the
 * label stands for its type, when the key has no clean pairs of the value's
 * kind, or when the touched set is too large to inline.
 *
 * A topology graph has no pairs, as its labels hold no column.  There the map
 * answers an equality on the source's key.  Every caller but one holds the
 * default graph, so the graph to ask about is that one.  The one, any_graph,
 * reads a named graph that is not external: the store is asked for the
 * nodes of every graph, and a constraint's keys, which are the default
 * graph's, are not asked whatever use_keys says.
 */
static bool
scan_pairs_ids(const char *label, const char *key, bool is_str, const char *sval,
               int64 ival, bool store_ok, bool use_keys, bool any_graph,
               int64 **ids_out, int *n_out)
{
    int64  *ids = NULL;
    int     n = 0;
    bool    external = !any_graph && pdb_external_graph(1);
    const char *source = external ? "source key" : "pairs";

    if (external)
    {
        if (!store_ok || !pdb_external_key_ids(1, label, key, is_str, sval, ival, &ids, &n))
            return false;
    }
    else if (!store_ok ||
             !graph_store_pairs_resolve(label, key, is_str, sval, ival, any_graph, &ids, &n))
    {
        /* The store declined: the keys of a uniqueness constraint on this one
         * property, when they are known whole in this snapshot. */
        if (!use_keys || any_graph ||
            !pdb_graph_constraints_key_nodes(1, label, key, is_str, sval, ival, &ids, &n))
            return false;
        source = "constraint keys";
    }
    if (plexaridb_log_expand_sql)
        elog(LOG, "pdb_scan_sql[%s/%s]: %d ids", source, key, n);
    *ids_out = ids;
    *n_out = n;
    return true;
}

/* The resolved nodes as the SQL's narrowing: " AND false" for none. */
static void
scan_pairs_append_ids(StringInfo sql, const char *id_expr, const char *id_expr2,
                      const int64 *ids, int n)
{
    int         i;

    if (n == 0)
        appendStringInfoString(sql, " AND false");
    else
    {
        appendStringInfo(sql, " AND %s IN (", id_expr);
        for (i = 0; i < n; i++)
            appendStringInfo(sql, "%s%lld", i > 0 ? "," : "", (long long) ids[i]);
        appendStringInfoChar(sql, ')');
        /* The same list on a second alias: a join's other side gets a
         * key-list index condition of its own, which the planner prices
         * as that many probes and takes over a label-wide scan that
         * assembles every row of the label to find the same ids. */
        if (id_expr2 != NULL)
        {
            appendStringInfo(sql, " AND %s IN (", id_expr2);
            for (i = 0; i < n; i++)
                appendStringInfo(sql, "%s%lld", i > 0 ? "," : "", (long long) ids[i]);
            appendStringInfoChar(sql, ')');
        }
    }
}

/* One key's pairs (scan_pairs_ids) as the SQL's narrowing. */
static bool
scan_pairs_try(StringInfo sql, const char *id_expr, const char *id_expr2,
               const char *label, const char *key, bool is_str,
               const char *sval, int64 ival, bool store_ok, bool use_keys, bool any_graph)
{
    int64  *ids = NULL;
    int     n = 0;

    if (!scan_pairs_ids(label, key, is_str, sval, ival, store_ok, use_keys, any_graph,
                        &ids, &n))
        return false;
    scan_pairs_append_ids(sql, id_expr, id_expr2, ids, n);
    if (ids)
        pfree(ids);
    return true;
}

static bool
scan_pairs_where_walk(StringInfo sql, const char *id_expr, const char *id_expr2,
                      const char *label, CypherAstNode *e, bool store_ok, bool any_graph)
{
    CypherAstBinaryOp *b;
    CypherAstNode *pa, *lit;

    check_stack_depth();

    if (e == NULL || e->tag != CYP_AST_BINARY_OP)
        return false;
    b = (CypherAstBinaryOp *) e;
    if (b->op == CYP_OP_AND)
        return scan_pairs_where_walk(sql, id_expr, id_expr2, label, b->left, store_ok, any_graph) ||
               scan_pairs_where_walk(sql, id_expr, id_expr2, label, b->right, store_ok, any_graph);
    if (b->op != CYP_OP_EQ || b->left == NULL || b->right == NULL)
        return false;
    if (b->left->tag == CYP_AST_PROP_ACCESS)
    {
        pa = b->left;
        lit = b->right;
    }
    else if (b->right->tag == CYP_AST_PROP_ACCESS)
    {
        pa = b->right;
        lit = b->left;
    }
    else
        return false;
    if (((CypherAstPropAccess *) pa)->prop_name == NULL ||
        ((CypherAstPropAccess *) pa)->expr == NULL ||
        ((CypherAstPropAccess *) pa)->expr->tag != CYP_AST_IDENT)
        return false;
    if (lit->tag == CYP_AST_LITERAL_STRING)
        return scan_pairs_try(sql, id_expr, id_expr2, label, ((CypherAstPropAccess *) pa)->prop_name,
                              true, ((CypherAstLiteralString *) lit)->value, 0, store_ok, true,
                              any_graph);
    if (lit->tag == CYP_AST_LITERAL_INT || lit->tag == CYP_AST_LITERAL_FLOAT)
    {
        int64 iv;

        /* an integral float is the integer it equals */
        if (!cypher_literal_exact_int64(lit, &iv))
            return false;
        return scan_pairs_try(sql, id_expr, id_expr2, label, ((CypherAstPropAccess *) pa)->prop_name,
                              false, NULL, iv, store_ok, true, any_graph);
    }
    if (lit->tag == CYP_AST_PARAM)
    {
        /* a normalized literal, or a query parameter: its value now */
        JsonbValue  v;

        if (!resolve_param_value(lit, &v))
            return false;
        if (v.type == jbvString)
        {
            char *s = pnstrdup(v.val.string.val, v.val.string.len);
            bool  done = scan_pairs_try(sql, id_expr, id_expr2, label, ((CypherAstPropAccess *) pa)->prop_name,
                                        true, s, 0, store_ok, true, any_graph);

            pfree(s);
            return done;
        }
        if (v.type == jbvNumeric)
        {
            int64 iv;

            if (!cypher_numeric_exact_int64(v.val.numeric, &iv))
                return false;
            return scan_pairs_try(sql, id_expr, id_expr2, label, ((CypherAstPropAccess *) pa)->prop_name,
                                  false, NULL, iv, store_ok, true, any_graph);
        }
    }
    return false;
}

bool
scan_pairs_resolve_append(StringInfo sql, const char *id_expr, const char *id_expr2,
                          const char *label, Datum inline_props, CypherAstNode *where)
{
    return scan_pairs_resolve_append_ex(sql, id_expr, id_expr2, label, inline_props,
                                        where, true, true, false);
}

/* The same, with the inline map's keys kept off the constraint's keys when
 * map_keys is false: the node scan answers a map of `id` alone through its
 * hot-property id probe instead, whose SQL text is the same from row to
 * row. */
/* The first key of the inline map whose pairs resolve, as scan_pairs_ids
 * answers it; false when none does. */
static bool
scan_pairs_map_ids(const char *label, Datum inline_props, bool store_ok,
                   bool map_keys, bool any_graph, int64 **ids, int *n)
{
    if (DatumGetPointer(inline_props) != NULL)
    {
        Jsonb *jb = DatumGetJsonbP(inline_props);

        if (JB_ROOT_IS_OBJECT(jb))
        {
            JsonbIterator     *it = JsonbIteratorInit(&jb->root);
            JsonbValue         v;
            JsonbIteratorToken r;

            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
            {
                char       *key;
                JsonbValue  val;
                bool        done = false;

                if (r != WJB_KEY)
                    continue;
                key = pnstrdup(v.val.string.val, v.val.string.len);
                r = JsonbIteratorNext(&it, &val, true);
                /* {id: v} is a property filter like any other (the row id
                 * is id(n)): a registered "id" key resolves the same way. */
                if (val.type == jbvString)
                {
                    char *s = pnstrdup(val.val.string.val, val.val.string.len);

                    done = scan_pairs_ids(label, key, true, s, 0, store_ok, map_keys,
                                          any_graph, ids, n);
                    pfree(s);
                }
                else if (val.type == jbvNumeric)
                {
                    int64 iv;

                    if (cypher_numeric_exact_int64(val.val.numeric, &iv))
                        done = scan_pairs_ids(label, key, false, NULL, iv,
                                              store_ok, map_keys, any_graph, ids, n);
                }
                pfree(key);
                if (done)
                    return true;
            }
        }
    }
    return false;
}

bool
scan_pairs_resolve_ids(const char *label, Datum inline_props, bool store_ok,
                       bool any_graph, int64 **ids, int *n)
{
    *ids = NULL;
    *n = 0;
    /* The switch that turns the store's pairs off for a scan turns them
     * off here as well, leaving a constraint's keys to answer. */
    store_ok = store_ok && plexaridb_scan_key_pairs;
    return scan_pairs_map_ids(label, inline_props, store_ok, true, any_graph, ids, n);
}

bool
scan_pairs_resolve_append_ex(StringInfo sql, const char *id_expr, const char *id_expr2,
                             const char *label, Datum inline_props, CypherAstNode *where,
                             bool store_ok, bool map_keys, bool any_graph)
{
    int64      *ids = NULL;
    int         n = 0;

    store_ok = store_ok && plexaridb_scan_key_pairs;
    if (scan_pairs_map_ids(label, inline_props, store_ok, map_keys, any_graph, &ids, &n))
    {
        scan_pairs_append_ids(sql, id_expr, id_expr2, ids, n);
        if (ids)
            pfree(ids);
        return true;
    }
    return scan_pairs_where_walk(sql, id_expr, id_expr2, label, where, store_ok, any_graph);
}

/* ============================================================================
 * The top-k shape of the Expand tier that reads the store's topology.
 *
 * A single hop sorted and limited by a property of its destinations, such
 * as `MATCH (friend)<-[:HAS_CREATOR]-(message) WHERE message.creationDate
 * < $d ... ORDER BY message.creationDate DESC LIMIT 20`, would otherwise
 * expand every message of every source only to sort them after.  The
 * set-returning function (SRF) pdb_csr_topk walks the same runs once,
 * keeps the k best keys from the hot property's column and emits them
 * with their ties; with the bound it never holds a candidate the
 * predicate would drop.  The tier uses it only when the sort key is a
 * hot int64 column, clean and without nulls, of every destination type
 * the count store names for the edge type, so the SRF cannot fail part
 * way (it raises when a reached type lacks the column or a value is the
 * null marker, and that error would be the statement's).  The ORDER BY
 * and LIMIT above it stay: the SRF emits k rows plus ties, and they make
 * the answer exact.  Both the batched emitter and the Sort-and-LIMIT
 * executor use these.
 * ============================================================================ */
bool
topk_key_servable(const char *type_name, int dir, const char *key)
{
    /* The labels on the side the hop lands on; the count store keeps a
     * (source label, type, destination label) tally per edge.  One plan
     * per side, kept and generic: the text never changes, and parsing and
     * planning it was most of the check's cost. */
    static SPIPlanPtr side_plan[2] = {NULL, NULL};
    int     side = (dir == 0) ? 0 : 1;
    bool    servable = false;
    bool    own;
    Datum   arg;
    int     ret;

    if (type_name == NULL || key == NULL || !graph_store_is_loaded())
        return false;
    /* The count store names every tenant's labels, so the tenant grant
     * withholds it; a caller who may not read it is not served here, and
     * the read takes the tier's fallback, as it would without the store. */
    {
        Oid     tc = pdb_relid("pdb_triple_counts");

        if (!OidIsValid(tc) ||
            pg_class_aclcheck(tc, GetUserId(), ACL_SELECT) != ACLCHECK_OK)
            return false;
    }
    own = (SPI_connect() == SPI_OK_CONNECT);
    if (!own)
        return false;
    if (side_plan[side] == NULL)
    {
        Oid         argtypes[1] = {TEXTOID};
        SPIPlanPtr  p = SPI_prepare_cursor(side == 0
            ? "SELECT DISTINCT dst_label FROM pdb_triple_counts WHERE rel_type = $1 AND count > 0"
            : "SELECT DISTINCT src_label FROM pdb_triple_counts WHERE rel_type = $1 AND count > 0",
            1, argtypes, CURSOR_OPT_GENERIC_PLAN);

        if (p != NULL && SPI_keepplan(p) == 0)
            side_plan[side] = p;
    }
    if (side_plan[side] == NULL)
    {
        SPI_finish();
        return false;
    }
    arg = CStringGetTextDatum(type_name);
    ret = SPI_execute_plan(side_plan[side], &arg, NULL, true, 0);
    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        uint64  r;

        servable = true;
        for (r = 0; r < SPI_processed && servable; r++)
        {
            char   *label = SPI_getvalue(SPI_tuptable->vals[r], SPI_tuptable->tupdesc, 1);
            int16   ntype;
            int     slot;
            PdbHotCol col;

            if (label == NULL)
            {
                servable = false;
                break;
            }
            ntype = graph_store_node_type_id_by_name(label);
            slot = ntype > 0 ? graph_store_hot_prop_lookup(key, ntype) : -1;
            if (slot < 0 || !graph_store_hot_prop_col(slot, &col) ||
                col.vals == NULL || col.nulls != NULL)
                servable = false;   /* no clean column, or a null in it */
        }
    }
    SPI_finish();
    return servable;
}

/* An integer the bound can take: a literal, or a $param (what the
 * literal normalizer leaves in a literal's place) resolved from the
 * call's parameters. */
bool
topk_bound_value(CypherAstNode *n, CypherExecContext *ctx, int64 *v)
{
    if (n == NULL)
        return false;
    if (n->tag == CYP_AST_LITERAL_INT)
    {
        *v = ((CypherAstLiteralInt *) n)->value;
        return true;
    }
    if (n->tag == CYP_AST_PARAM)
    {
        CypherAstParam *pm = (CypherAstParam *) n;

        return pm->name != NULL && ctx != NULL && DatumGetPointer(ctx->params) != NULL &&
               cypher_jsonb_get_field_int64(ctx->params, pm->name, v);
    }
    return false;
}

/* The pushed WHERE as a bound on the sort key: one comparison `dst.key < v`
 * (or <=, or v > dst.key) for a descending order, `> v` (or >=, or
 * v < dst.key) for an ascending one, with an integer value -- or a
 * conjunction of such bounds on the same key (the literal normalizer
 * pushes a parameterised comparison twice), the tightest of which
 * prunes.  Anything else -- another conjunct, another key -- and the
 * shape is refused: a filter applied after a top-k walk would drop
 * survivors the losers should have replaced.  The predicate stays in the
 * SQL as a second check; the bound is what prunes. */
bool
topk_bound_from_where(CypherAstNode *w, const char *dst_var, const char *key,
                      bool descending, CypherExecContext *ctx, int64 *bound)
{
    CypherAstBinaryOp *b;
    CypherAstNode *pa_side, *lit_side;
    bool    flipped;
    CypherBinOp op;

    check_stack_depth();

    if (w == NULL || w->tag != CYP_AST_BINARY_OP)
        return false;
    b = (CypherAstBinaryOp *) w;
    if (b->op == CYP_OP_AND)
    {
        int64   l = 0, r = 0;

        if (!topk_bound_from_where(b->left, dst_var, key, descending, ctx, &l) ||
            !topk_bound_from_where(b->right, dst_var, key, descending, ctx, &r))
            return false;
        *bound = descending ? Min(l, r) : Max(l, r);
        return true;
    }
    if (b->op != CYP_OP_LT && b->op != CYP_OP_LTE && b->op != CYP_OP_GT && b->op != CYP_OP_GTE)
        return false;
    if (b->left && b->left->tag == CYP_AST_PROP_ACCESS)
    {
        pa_side = b->left; lit_side = b->right; flipped = false;
    }
    else if (b->right && b->right->tag == CYP_AST_PROP_ACCESS)
    {
        pa_side = b->right; lit_side = b->left; flipped = true;
    }
    else
        return false;
    {
        CypherAstPropAccess *pa = (CypherAstPropAccess *) pa_side;
        CypherAstIdent *id = (CypherAstIdent *) pa->expr;
        int64   v;

        if (!topk_bound_value(lit_side, ctx, &v))
            return false;
        if (pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT ||
            id->name == NULL || dst_var == NULL || strcmp(id->name, dst_var) != 0 ||
            pa->prop_name == NULL || strcmp(pa->prop_name, key) != 0)
            return false;
        /* normalise to `dst.key OP v` */
        op = b->op;
        if (flipped)
            op = (op == CYP_OP_LT) ? CYP_OP_GT : (op == CYP_OP_LTE) ? CYP_OP_GTE
               : (op == CYP_OP_GT) ? CYP_OP_LT : CYP_OP_LTE;
        if (descending)
        {
            if (op == CYP_OP_LT) { *bound = v; return true; }
            if (op == CYP_OP_LTE && v < PG_INT64_MAX) { *bound = v + 1; return true; }
        }
        else
        {
            if (op == CYP_OP_GT) { *bound = v; return true; }
            if (op == CYP_OP_GTE && v > PG_INT64_MIN) { *bound = v - 1; return true; }
        }
    }
    return false;
}

/*
 * The hops of the MATCH clause `pattern_seq` in the plan below `below`: its
 * Expands and its variable-length walks, through Filters and both sides of
 * a CartesianProduct (a comma-separated pattern joins its paths there).
 * Any other node -- a scan, a projection, another clause's hop -- ends the
 * search on that branch.  Stores up to cap of them in out (when out is not
 * NULL) and answers how many there are, so a caller sees an overflow.
 * One MATCH binds each relationship once, whichever path of the clause
 * binds it: these are the relationships an input row of a hop of the
 * clause holds already (every reader of relationship uniqueness asks
 * here; scripts/check-clause-uniqueness.sh).
 */
int
clause_hops_below(CypherPlanNode *below, int pattern_seq,
                  CypherPlanNode **out, int cap)
{
    int         n = 0;

    check_stack_depth();

    while (below != NULL)
    {
        if (below->tag == CYP_PLAN_FILTER)
        {
            below = below->child;
            continue;
        }
        if (below->tag == CYP_PLAN_CARTESIAN)
        {
            int         r = clause_hops_below(below->right_child, pattern_seq,
                                              out ? out + Min(n, cap) : NULL,
                                              Max(cap - n, 0));

            n += r;
            below = below->child;
            continue;
        }
        if ((below->tag == CYP_PLAN_EXPAND &&
             ((CypherPlanExpand *) below)->pattern_seq == pattern_seq) ||
            (below->tag == CYP_PLAN_VAR_EXPAND &&
             ((CypherPlanVarExpand *) below)->pattern_seq == pattern_seq))
        {
            if (out != NULL && n < cap)
                out[n] = below;
            n++;
            below = below->child;
            continue;
        }
        break;
    }
    return n;
}

/*
 * Whether a hop below `below`, of the MATCH clause `pattern_seq`, could bind
 * an edge a hop of types `types` binds: an Expand or var-expand of that
 * clause (clause_hops_below: through Filters and either side of a
 * CartesianProduct) that is untyped, or shares a type -- either side
 * untyped shares every type.  Relationship uniqueness forbids the repeat
 * within a clause.  A fast path that binds its hop's edges without the
 * edges the input rows arrived by -- a tier that adds per-source degrees,
 * a pushdown that fetches per source, a chain of hops run as one walk --
 * cannot exclude it, and declines when this is true; the row-at-a-time
 * Expand checks the edges each row has bound (expand_trail_dup).
 */
bool
hops_below_may_share_edge(CypherPlanNode *below, int pattern_seq,
                          char **types, int ntypes)
{
    CypherPlanNode *hops[64];
    int         n = clause_hops_below(below, pattern_seq, hops, 64);
    int         h, i, j;

    if (n > 64)
        return true;            /* more than it can look at: assume so */
    for (h = 0; h < n; h++)
    {
        char      **btypes;
        int         nb;

        if (hops[h]->tag == CYP_PLAN_EXPAND)
        {
            btypes = ((CypherPlanExpand *) hops[h])->edge_types;
            nb = ((CypherPlanExpand *) hops[h])->edge_type_count;
        }
        else
        {
            btypes = ((CypherPlanVarExpand *) hops[h])->edge_types;
            nb = ((CypherPlanVarExpand *) hops[h])->edge_type_count;
        }
        if (nb == 0 || ntypes == 0)
            return true;
        for (i = 0; i < nb; i++)
            for (j = 0; j < ntypes; j++)
                if (btypes[i] != NULL && types[j] != NULL &&
                    strcmp(btypes[i], types[j]) == 0)
                    return true;
    }
    return false;
}
