/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * pgq_compat.c - SQL/PGQ compatibility layer for PlexariDB
 *
 * Provides SQL:2023 Property Graph Queries (SQL/PGQ) syntax support
 * by translating PGQ MATCH patterns to Cypher and executing via
 * the existing Cypher engine.
 *
 * SQL/PGQ syntax (ISO/IEC 9075-16:2023):
 *   GRAPH_TABLE(graph MATCH (n IS Label)-[e IS Type]->(m IS Label)
 *               COLUMNS (n.prop AS alias, ...))
 *
 * This module translates PGQ patterns to Cypher and runs them on PlexariDB's
 * own engine (so a GRAPH_TABLE-shaped query inherits the graph store's fast
 * paths, the
 * algorithm library, and Bolt). It is a syntax front-door, not a second
 * executor:
 *   (n IS Person)             -> (n:Person)
 *   -[e IS KNOWS]->           -> -[e:KNOWS]->
 *   (n IS Person WHERE ...)   -> (n:Person) WHERE ...
 *   -[e IS T]->{1,3}          -> -[e:T*1..3]->   (variable-length path)
 *   COLUMNS (...)             -> RETURN ...
 *
 * Scoping and strictness:
 *   - When a named property graph is queried, labels/edge types the graph does
 *     not declare are rejected (a GRAPH_TABLE over graph G may only reference
 *     elements of G); the default graph imposes no restriction.
 *   - Syntax this translator does not handle (label expressions like A|B, or
 *     stray characters) is rejected with an error rather than silently dropped,
 *     so the caller never receives a query it did not write.
 */
#include "postgres.h"
#include "funcapi.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "executor/spi.h"
#include "utils/jsonb.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"

#include <ctype.h>
#include "pdb_args.h"

PG_FUNCTION_INFO_V1(pdb_pgq_to_cypher);
PG_FUNCTION_INFO_V1(pdb_graph_table);

/* The rows pdb_graph_table, a set-returning function (SRF), returns one
 * per call. */
typedef struct PgqSrfState {
    Jsonb     **results;
    int         num_results;
    int         next_result;
} PgqSrfState;

/* ================================================================
 * PGQ Pattern Parser
 * ================================================================ */

/* Skip whitespace */
static inline const char *
skip_ws(const char *p)
{
    while (*p && isspace((unsigned char)*p))
        p++;
    return p;
}

/*
 * Skip a single-quoted string literal, handling '' escapes.
 * Returns pointer after the closing quote.
 */
static const char *
skip_string_literal(const char *p)
{
    if (*p != '\'')
        return p;
    p++; /* skip opening quote */
    while (*p) {
        if (*p == '\'' && *(p + 1) == '\'') {
            p += 2; /* escaped quote */
        } else if (*p == '\'') {
            p++; /* closing quote */
            return p;
        } else {
            p++;
        }
    }
    return p; /* unterminated string */
}

/*
 * Read an identifier (variable name, label name).
 * Identifiers can contain alphanumerics and underscores.
 * Returns length read.
 *
 * If the identifier is immediately followed by a character that could begin a
 * label expression that is not supported (alternation '|', negation prefix '!', or
 * a parenthesised label set), this is reported as an error rather than silently
 * truncating the identifier and mistranslating the pattern.
 */
static int
read_ident(const char *p, char *buf, int bufsize)
{
    int i = 0;
    while (*p && (isalnum((unsigned char)*p) || *p == '_') && i < bufsize - 1) {
        buf[i++] = *p++;
    }
    buf[i] = '\0';

    if (i == 0)
        ereport(ERROR,
                (errcode(ERRCODE_SYNTAX_ERROR),
                 errmsg("PGQ pattern: expected an identifier"),
                 errdetail("Found \"%c\" where a label, edge type, or "
                           "variable name was expected.", *p ? *p : ' ')));

    /*
     * Label expressions (Person|Company, !Temporary, %, &, etc.) are part of
     * SQL/PGQ but not supported by this translator. Reject them loudly so
     * the caller does not silently get a query that only matches the first
     * label.
     */
    if (*p == '|' || *p == '&' || *p == '!' || *p == '%')
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("PGQ label expressions are not supported"),
                 errdetail("The label/type after \"%s\" uses an operator "
                           "(\"%c\") that this translator does not handle.",
                           buf, *p),
                 errhint("Use a single label per element, or write the query "
                         "directly with pdb_cypher().")));

    return i;
}

/*
 * Verify that a label/edge type referenced in the pattern is part of the named
 * property graph's declared element set.
 *
 * allowed is the graph's vertex_labels (for nodes) or edge_labels (for edges),
 * as a NULL-terminated array of palloc'd C strings; n_allowed is its length.
 * When allowed is NULL the graph imposes no restriction (the default graph, or
 * a graph defined with an empty label set) and any name passes.
 *
 * A name that is not in a non-empty allowed set is a hard error: under SQL/PGQ
 * a GRAPH_TABLE over graph G can only reference element labels that belong to
 * G. Silently widening to the whole store would return rows the named
 * graph does not contain.
 */
static void
check_label_in_graph(const char *kind, const char *name,
                     char **allowed, int n_allowed)
{
    if (allowed == NULL || n_allowed == 0)
        return;                 /* no restriction declared */

    for (int i = 0; i < n_allowed; i++) {
        if (strcmp(allowed[i], name) == 0)
            return;
    }

    ereport(ERROR,
            (errcode(ERRCODE_UNDEFINED_OBJECT),
             errmsg("%s \"%s\" is not part of this property graph", kind, name),
             errhint("The graph was defined without this %s. Add it to the "
                     "graph definition, or query the default graph (NULL).",
                     kind)));
}

/*
 * Check if current position matches a keyword (case-insensitive),
 * followed by a non-alphanumeric character (word boundary).
 */
static bool
match_keyword(const char *p, const char *kw, int kwlen)
{
    if (strncasecmp(p, kw, kwlen) != 0)
        return false;
    /* Must be followed by non-identifier char */
    char next = p[kwlen];
    return !isalnum((unsigned char)next) && next != '_';
}

/*
 * Translate a PGQ MATCH clause + COLUMNS clause to a Cypher query string.
 *
 * Supported PGQ patterns:
 *   (var IS Label)                     -> (var:Label)
 *   (var IS Label WHERE condition)     -> (var:Label)  + WHERE condition
 *   (var:Label)                        -> (var:Label)  (pass-through)
 *   -[var IS Type]->                   -> -[var:Type]->
 *   <-[var IS Type]-                   -> <-[var:Type]-
 *   -[var IS Type]-                    -> -[var:Type]-
 *   (IS Label)                         -> (:Label)     (anonymous)
 *   -[IS Type]->                       -> -[:Type]->   (anonymous)
 *   -[var IS Type]->{1,3}              -> -[var:Type*1..3]->  (quantified)
 *
 * COLUMNS clause becomes RETURN clause.
 *
 * vlabels/n_vlabels and elabels/n_elabels carry the named property graph's
 * declared vertex and edge label sets; when non-empty, any label or edge type
 * the pattern references outside those sets is rejected (see
 * check_label_in_graph). Pass NULL/0 for an unrestricted (default) graph.
 */
static char *
pgq_translate(const char *match_clause, const char *columns_clause,
              char **vlabels, int n_vlabels,
              char **elabels, int n_elabels)
{
    StringInfoData match_out;
    StringInfoData where_out;
    int            num_where = 0;
    const char    *p;

    initStringInfo(&match_out);
    initStringInfo(&where_out);

    p = skip_ws(match_clause);

    while (*p) {
        p = skip_ws(p);

        if (*p == '\0')
            break;

        if (*p == '(') {
            /* ===== Node pattern: (var IS Label [WHERE cond]) ===== */
            appendStringInfoChar(&match_out, '(');
            p++; /* skip ( */
            p = skip_ws(p);

            /* Check for anonymous node: (IS Label) */
            if (match_keyword(p, "IS", 2)) {
                /* No variable name */
                p += 2;
                p = skip_ws(p);

                char label[128];
                int  llen = read_ident(p, label, sizeof(label));
                p += llen;

                check_label_in_graph("vertex label", label,
                                     vlabels, n_vlabels);
                appendStringInfoChar(&match_out, ':');
                appendStringInfoString(&match_out, label);
            } else if (*p != ')') {
                /* Read variable name */
                char var[128];
                int  vlen = read_ident(p, var, sizeof(var));
                p += vlen;
                p = skip_ws(p);

                appendStringInfoString(&match_out, var);

                /* Check for IS or : */
                if (match_keyword(p, "IS", 2)) {
                    p += 2;
                    p = skip_ws(p);

                    char label[128];
                    int  llen = read_ident(p, label, sizeof(label));
                    p += llen;

                    check_label_in_graph("vertex label", label,
                                         vlabels, n_vlabels);
                    appendStringInfoChar(&match_out, ':');
                    appendStringInfoString(&match_out, label);
                } else if (*p == ':') {
                    p++;
                    char label[128];
                    int  llen = read_ident(p, label, sizeof(label));
                    p += llen;

                    check_label_in_graph("vertex label", label,
                                         vlabels, n_vlabels);
                    appendStringInfoChar(&match_out, ':');
                    appendStringInfoString(&match_out, label);
                }
            }

            p = skip_ws(p);

            /* Check for inline WHERE */
            if (match_keyword(p, "WHERE", 5)) {
                p += 5;
                p = skip_ws(p);

                /*
                 * Read condition until the closing ) of this node pattern.
                 * Track nested parens and string literals.
                 */
                int         depth = 1; /* already inside the outer ( */
                const char *cond_start = p;

                while (*p && depth > 0) {
                    if (*p == '\'') {
                        p = skip_string_literal(p);
                        continue;
                    }
                    if (*p == '(') {
                        depth++;
                    } else if (*p == ')') {
                        depth--;
                        if (depth == 0)
                            break;
                    }
                    p++;
                }

                int cond_len = p - cond_start;

                /* Trim trailing whitespace */
                while (cond_len > 0 &&
                       isspace((unsigned char)cond_start[cond_len - 1]))
                    cond_len--;

                if (cond_len > 0) {
                    if (num_where > 0)
                        appendStringInfoString(&where_out, " AND ");
                    appendBinaryStringInfo(&where_out, cond_start, cond_len);
                    num_where++;
                }
            }

            appendStringInfoChar(&match_out, ')');
            if (*p == ')')
                p++;

        } else if ((*p == '-' && *(p + 1) == '[') ||
                   (*p == '<' && *(p + 1) == '-' && *(p + 2) == '[')) {
            /* ===== Edge pattern: -[var IS Type]-> or <-[var IS Type]- ===== */
            bool left_arrow = (*p == '<');

            if (left_arrow) {
                appendStringInfoString(&match_out, "<-[");
                p += 3; /* skip <-[ */
            } else {
                appendStringInfoString(&match_out, "-[");
                p += 2; /* skip -[ */
            }

            p = skip_ws(p);

            /* Check for anonymous edge: -[IS Type]-> */
            if (match_keyword(p, "IS", 2)) {
                p += 2;
                p = skip_ws(p);

                char type[128];
                int  tlen = read_ident(p, type, sizeof(type));
                p += tlen;

                check_label_in_graph("edge type", type, elabels, n_elabels);
                appendStringInfoChar(&match_out, ':');
                appendStringInfoString(&match_out, type);
            } else if (*p == ':') {
                /* Colon syntax without variable */
                p++;
                char type[128];
                int  tlen = read_ident(p, type, sizeof(type));
                p += tlen;

                check_label_in_graph("edge type", type, elabels, n_elabels);
                appendStringInfoChar(&match_out, ':');
                appendStringInfoString(&match_out, type);
            } else if (*p != ']') {
                /* Read variable name */
                char var[128];
                int  vlen = read_ident(p, var, sizeof(var));
                p += vlen;
                p = skip_ws(p);

                appendStringInfoString(&match_out, var);

                /* Check for IS or : */
                if (match_keyword(p, "IS", 2)) {
                    p += 2;
                    p = skip_ws(p);

                    char type[128];
                    int  tlen = read_ident(p, type, sizeof(type));
                    p += tlen;

                    check_label_in_graph("edge type", type, elabels, n_elabels);
                    appendStringInfoChar(&match_out, ':');
                    appendStringInfoString(&match_out, type);
                } else if (*p == ':') {
                    p++;
                    char type[128];
                    int  tlen = read_ident(p, type, sizeof(type));
                    p += tlen;

                    check_label_in_graph("edge type", type, elabels, n_elabels);
                    appendStringInfoChar(&match_out, ':');
                    appendStringInfoString(&match_out, type);
                }
            }

            /* Skip to closing ] */
            p = skip_ws(p);
            while (*p && *p != ']')
                p++;
            if (*p != ']')
                ereport(ERROR,
                        (errcode(ERRCODE_SYNTAX_ERROR),
                         errmsg("PGQ pattern: edge is missing a closing ']'")));
            p++;

            /*
             * Read the direction suffix, but defer emitting it: a Cypher
             * variable-length edge writes the bound INSIDE the brackets
             * (-[e:T*1..3]->), so any quantifier must be emitted before
             * the ']'.
             */
            const char *dir_suffix;
            if (*p == '-' && *(p + 1) == '>') {
                dir_suffix = "]->";
                p += 2;
            } else if (*p == '-') {
                dir_suffix = "]-";
                p++;
            } else {
                dir_suffix = "]";
            }

            /*
             * Optional path quantifier, e.g. -[e IS T]->{1,3}.
             * SQL/PGQ writes the bound after the edge; Cypher writes it inside
             * the brackets as *m..n. Accepted forms: {n}  {m,n}  {m,}
             */
            p = skip_ws(p);
            if (*p == '{') {
                p++;
                p = skip_ws(p);

                char lo[32] = "";
                int  i = 0;
                while (isdigit((unsigned char)*p) && i < (int) sizeof(lo) - 1)
                    lo[i++] = *p++;
                p = skip_ws(p);

                bool has_comma = false;
                char hi[32] = "";
                if (*p == ',') {
                    has_comma = true;
                    p++;
                    p = skip_ws(p);
                    i = 0;
                    while (isdigit((unsigned char)*p) && i < (int) sizeof(hi) - 1)
                        hi[i++] = *p++;
                    p = skip_ws(p);
                }

                if (*p != '}')
                    ereport(ERROR,
                            (errcode(ERRCODE_SYNTAX_ERROR),
                             errmsg("PGQ pattern: malformed path quantifier"),
                             errdetail("Expected {n}, {m,n}, or {m,} after the "
                                       "edge.")));
                p++;

                if (lo[0] == '\0' && !has_comma)
                    ereport(ERROR,
                            (errcode(ERRCODE_SYNTAX_ERROR),
                             errmsg("PGQ pattern: empty path quantifier {}")));

                /* Emit Cypher variable-length: *lo..hi / *lo.. / *lo */
                appendStringInfoChar(&match_out, '*');
                if (lo[0] != '\0')
                    appendStringInfoString(&match_out, lo);
                if (has_comma) {
                    appendStringInfoString(&match_out, "..");
                    if (hi[0] != '\0')
                        appendStringInfoString(&match_out, hi);
                }
            }

            /* Now close the bracket and apply the deferred direction. */
            appendStringInfoString(&match_out, dir_suffix);

        } else if (*p == ',') {
            /* Multiple MATCH patterns separated by comma */
            appendStringInfoString(&match_out, ", ");
            p++;
        } else {
            /*
             * Anything else is syntax this translator does not understand.
             * Reject it rather than skipping the character: silently dropping
             * input produces a Cypher query the caller never wrote and, worse,
             * silently wrong results.
             */
            ereport(ERROR,
                    (errcode(ERRCODE_SYNTAX_ERROR),
                     errmsg("PGQ pattern: unexpected character \"%c\"", *p),
                     errdetail("Expected a node \"(...)\", an edge "
                               "\"-[...]->\", or a comma between patterns."),
                     errhint("Write the query directly with pdb_cypher() if it "
                             "uses SQL/PGQ syntax this translator does not "
                             "support.")));
        }
    }

    /* Build final Cypher query */
    StringInfoData cypher;
    initStringInfo(&cypher);

    appendStringInfoString(&cypher, "MATCH ");
    appendStringInfoString(&cypher, match_out.data);

    if (num_where > 0) {
        appendStringInfoString(&cypher, " WHERE ");
        appendStringInfoString(&cypher, where_out.data);
    }

    appendStringInfoString(&cypher, " RETURN ");
    if (columns_clause && columns_clause[0]) {
        appendStringInfoString(&cypher, columns_clause);
    } else {
        appendStringInfoString(&cypher, "*");
    }

    pfree(match_out.data);
    pfree(where_out.data);

    return cypher.data;
}

/* ================================================================
 * SQL-callable Functions
 * ================================================================ */

/*
 * pdb_pgq_to_cypher(match_clause TEXT, columns_clause TEXT DEFAULT '*')
 * RETURNS TEXT
 *
 * Debug/utility function that shows the Cypher translation of a PGQ pattern
 * without executing it. Useful for understanding and verifying translations.
 */
Datum
pdb_pgq_to_cypher(PG_FUNCTION_ARGS)
{
    text *match_text = PG_GETARG_TEXT_PP(0);
    char *match_clause = text_to_cstring(match_text);

    char *columns_clause = "*";
    if (!PG_ARGISNULL(1)) {
        columns_clause = text_to_cstring(PG_GETARG_TEXT_PP(1));
    }

    /* Pure translation utility: no graph context, so no label scoping. */
    char *cypher = pgq_translate(match_clause, columns_clause,
                                 NULL, 0, NULL, 0);

    PG_RETURN_TEXT_P(cstring_to_text(cypher));
}

/*
 * pdb_graph_table(graph_name TEXT, match_clause TEXT,
 *                 columns_clause TEXT DEFAULT '*')
 * RETURNS SETOF JSONB
 *
 * Execute a SQL/PGQ-style query against the graph.
 * Translates the PGQ MATCH pattern to Cypher, executes it via
 * pdb_cypher(), and returns the results.
 *
 * graph_name: Name of a property graph defined via
 *             pdb_create_property_graph(), or NULL/'default' for
 *             the entire graph.
 */
Datum
pdb_graph_table(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(1, "match_clause");
    FuncCallContext *funcctx;
    PgqSrfState    *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Get arguments */
        char *graph_name = NULL;
        if (!PG_ARGISNULL(0))
            graph_name = text_to_cstring(PG_GETARG_TEXT_PP(0));

        text *match_text = PG_GETARG_TEXT_PP(1);
        char *match_clause = text_to_cstring(match_text);

        char *columns_clause = "*";
        if (!PG_ARGISNULL(2))
            columns_clause = text_to_cstring(PG_GETARG_TEXT_PP(2));

        /* Execute via SPI calling pdb_cypher */
        int  ret;
        bool need_finish = false;

        ret = SPI_connect();
        if (ret == SPI_OK_CONNECT)
            need_finish = true;
        else if (ret != SPI_ERROR_CONNECT)
            elog(ERROR, "pdb_graph_table: SPI_connect failed: %d", ret);

        /*
         * Resolve the named graph. Two registries can back a name:
         *
         *   1. pdb_property_graphs  — the SQL/PGQ label-list definition created
         *      by pdb_create_property_graph(). Carries vertex/edge label sets
         *      that scope the translation (a label the graph does not declare is
         *      rejected; see check_label_in_graph).
         *
         *   2. pdb_graphs           — a Mapped Graph (pdb_mapped_graph_*).
         *      Its data lives in pdb_nodes/pdb_edges scoped by the
         *      plexaridb.current_graph GUC, so the query runs under that
         *      scope instead of a label allow-list.
         *
         * The default graph (NULL/'default') is the whole store: no restriction.
         */
        char **vlabels = NULL;
        int    n_vlabels = 0;
        char **elabels = NULL;
        int    n_elabels = 0;
        char  *saved_current_graph = NULL;  /* set iff scoped to a mapped graph */

        if (graph_name && strcmp(graph_name, "default") != 0) {
            Oid      check_argtypes[1] = {TEXTOID};
            Datum    check_args[1];
            char     check_nulls[1] = {' '};
            bool     is_property_graph = false;

            check_args[0] = CStringGetTextDatum(graph_name);

            /* (1) Try the label-list property graph first. */
            SPIPlanPtr check_plan = SPI_prepare(
                "SELECT vertex_labels, edge_labels "
                "FROM pdb_property_graphs WHERE graph_name = $1",
                1, check_argtypes);
            if (!check_plan)
                elog(ERROR,
                     "pdb_graph_table: failed to prepare graph lookup");

            ret = SPI_execute_plan(check_plan, check_args, check_nulls,
                                   true, 1);
            if (ret == SPI_OK_SELECT && SPI_processed > 0) {
                is_property_graph = true;

                /* Deconstruct vertex_labels (col 1) and edge_labels (col 2). */
                for (int col = 1; col <= 2; col++) {
                    bool  isnull;
                    Datum arr_datum = SPI_getbinval(SPI_tuptable->vals[0],
                                                    SPI_tuptable->tupdesc,
                                                    col, &isnull);
                    if (isnull)
                        continue;

                    ArrayType *arr = DatumGetArrayTypeP(arr_datum);
                    Datum     *elems;
                    bool      *nulls_arr;
                    int        nelems;

                    deconstruct_array(arr, TEXTOID, -1, false, 'i',
                                      &elems, &nulls_arr, &nelems);

                    if (nelems == 0)
                        continue;

                    char **out = palloc(sizeof(char *) * nelems);
                    int    n = 0;
                    for (int i = 0; i < nelems; i++) {
                        if (!nulls_arr[i])
                            out[n++] = TextDatumGetCString(elems[i]);
                    }

                    if (col == 1) { vlabels = out; n_vlabels = n; }
                    else          { elabels = out; n_elabels = n; }
                }
            }

            /* (2) Otherwise try a Mapped Graph and scope the query to it. */
            if (!is_property_graph) {
                SPIPlanPtr ag_plan = SPI_prepare(
                    "SELECT 1 FROM pdb_graphs WHERE graph_name = $1",
                    1, check_argtypes);
                if (!ag_plan)
                    elog(ERROR,
                         "pdb_graph_table: failed to prepare mapped-graph lookup");

                ret = SPI_execute_plan(ag_plan, check_args, check_nulls, true, 1);
                if (ret == SPI_OK_SELECT && SPI_processed > 0) {
                    /*
                     * Scope the query to this mapped graph for the duration of
                     * the SRF's first call. The prior value is saved and
                     * restored after the Cypher executes, so the scope does
                     * not leak into the rest of the caller's transaction.
                     */
                    const char *cur = GetConfigOption("plexaridb.current_graph",
                                                      true, false);
                    saved_current_graph = cur ? pstrdup(cur) : pstrdup("");
                    SetConfigOption("plexaridb.current_graph", graph_name,
                                    PGC_USERSET, PGC_S_SESSION);
                } else {
                    elog(ERROR,
                         "pdb_graph_table: graph '%s' not found. Define it with "
                         "pdb_create_property_graph() or a mapped graph "
                         "(pdb_mapped_graph_create / _auto_register), or pass "
                         "NULL/'default' for the whole store.",
                         graph_name);
                }
            }
        }

        /* Translate PGQ to Cypher, scoped to the named graph's labels. */
        char *cypher = pgq_translate(match_clause, columns_clause,
                                     vlabels, n_vlabels,
                                     elabels, n_elabels);

        /* Execute Cypher query via parameterized SPI */
        Oid      argtypes[1] = {TEXTOID};
        Datum    args[1];
        char     nulls[1] = {' '};

        args[0] = CStringGetTextDatum(cypher);

        SPIPlanPtr plan = SPI_prepare(
            "SELECT * FROM pdb_cypher($1)", 1, argtypes);
        if (!plan)
            elog(ERROR, "pdb_graph_table: SPI_prepare failed");

        ret = SPI_execute_plan(plan, args, nulls, true, 0);

        /*
         * Restore the graph scope before checking the result code, so the
         * error raised below does not leave plexaridb.current_graph pointing
         * at this graph.  An error raised inside the query skips this, but
         * the (sub)transaction's abort undoes the setting then.
         */
        if (saved_current_graph != NULL) {
            SetConfigOption("plexaridb.current_graph",
                            saved_current_graph[0] ? saved_current_graph : NULL,
                            PGC_USERSET, PGC_S_SESSION);
        }

        if (ret != SPI_OK_SELECT)
            elog(ERROR,
                 "pdb_graph_table: Cypher execution failed (code %d). "
                 "Translated query: %s",
                 ret, cypher);

        int nrows = SPI_processed;

        /* Copy results to multi_call_memory_ctx */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = palloc0(sizeof(PgqSrfState));
        state->num_results = nrows;
        state->next_result = 0;

        if (nrows > 0) {
            state->results = palloc(sizeof(Jsonb *) * nrows);
            for (int i = 0; i < nrows; i++) {
                bool  isnull;
                Datum val = SPI_getbinval(SPI_tuptable->vals[i],
                                          SPI_tuptable->tupdesc,
                                          1, &isnull);
                if (!isnull) {
                    Jsonb *jb    = DatumGetJsonbP(val);
                    int    jbsz  = VARSIZE(jb);
                    Jsonb *copy  = (Jsonb *) palloc(jbsz);
                    memcpy(copy, jb, jbsz);
                    state->results[i] = copy;
                } else {
                    state->results[i] = NULL;
                }
            }
        }

        MemoryContextSwitchTo(oldcontext);

        if (need_finish)
            SPI_finish();

        funcctx->user_fctx = state;
        funcctx->max_calls = nrows;
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (PgqSrfState *) funcctx->user_fctx;

    if (state->next_result < state->num_results) {
        Jsonb *result = state->results[state->next_result++];
        if (result)
            SRF_RETURN_NEXT(funcctx, JsonbPGetDatum(result));
        else
            SRF_RETURN_NEXT(funcctx, (Datum) 0);
    }

    SRF_RETURN_DONE(funcctx);
}
