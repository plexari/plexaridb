/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_query.c - Entry point for Cypher query execution
 *
 * Provides pdb_cypher(query TEXT, params JSONB) RETURNS SETOF JSONB
 * which is the primary SQL interface for executing Cypher queries.
 *
 * Orchestrates: parse → analyze → plan → execute → return JSONB rows
 *
 * Includes a session-level query plan cache keyed by query text hash.
 * The cache stores parsed AST and planned trees in long-lived memory
 * contexts, avoiding re-parsing and re-planning for repeated queries.
 */

#include "postgres.h"

#include <math.h>

#include "fmgr.h"
#include "funcapi.h"
#include "executor/spi.h"
#include "utils/builtins.h"
#include "utils/fmgrprotos.h"
#include "utils/jsonb.h"
#include "utils/memutils.h"
#include "utils/numeric.h"
#include "miscadmin.h"
#include "utils/timestamp.h"

#include "cypher_ast.h"
#include "cypher_plan.h"
#include "cypher_exec.h"
#include "plexaridb.h"
#include "pdb_error_codes.h"
#include "cypher_token.h"

#include <string.h>
#include <limits.h>
#include "pdb_args.h"

/* ============================================================================
 * Contextual error hints for common Cypher mistakes
 * ============================================================================ */

static const char *
cypher_error_hint(const char *query, const char *error_msg)
{
    if (!query || !error_msg)
        return NULL;

    /* Missing RETURN clause */
    if (strstr(error_msg, "Unexpected token after query") &&
        !strstr(query, "RETURN") && !strstr(query, "return") &&
        !strstr(query, "CREATE") && !strstr(query, "create") &&
        !strstr(query, "DELETE") && !strstr(query, "delete") &&
        !strstr(query, "SET") && !strstr(query, "set") &&
        !strstr(query, "MERGE") && !strstr(query, "merge"))
        return "Read queries require a RETURN clause, e.g. MATCH (n) RETURN n";

    /* Misspelled RETURN */
    if (strstr(query, "RETRN") || strstr(query, "RETRUN") ||
        strstr(query, "REUTRN") || strstr(query, "RTURN"))
        return "Did you mean RETURN?";

    /* Misspelled MATCH */
    if (strstr(query, "MACH ") || strstr(query, "MTCH ") ||
        strstr(query, "MACTH"))
        return "Did you mean MATCH?";

    /* Misspelled WHERE */
    if (strstr(query, "WEHRE") || strstr(query, "WHRE") ||
        strstr(query, "WHER "))
        return "Did you mean WHERE?";

    /* Missing parentheses in MATCH pattern */
    if (strstr(error_msg, "Expected '(' to start node pattern") ||
        strstr(error_msg, "Expected node pattern"))
        return "MATCH patterns require parentheses, e.g. MATCH (n:Label)";

    /* Missing relationship direction */
    if (strstr(error_msg, "rel_pattern") || strstr(error_msg, "relationship"))
        return "Relationships need arrows: (a)-[r:TYPE]->(b) or (a)<-[r:TYPE]-(b)";

    /* Expected clause keyword */
    if (strstr(error_msg, "Expected clause keyword"))
        return "Valid clause keywords: MATCH, OPTIONAL MATCH, RETURN, WITH, "
               "CREATE, MERGE, DELETE, DETACH DELETE, SET, REMOVE, UNWIND, CALL";

    /* SET label error */
    if (strstr(error_msg, "SET label requires a variable"))
        return "Use SET n:Label syntax (variable before colon), e.g. SET n:Person";

    /* Common SQL-isms */
    if (strstr(query, "SELECT ") || strstr(query, "select "))
        return "Cypher uses RETURN instead of SELECT. "
               "Example: MATCH (n) RETURN n.name";

    if (strstr(query, "FROM ") && !strstr(query, "LOAD"))
        return "Cypher uses MATCH instead of FROM. "
               "Example: MATCH (n:Person) RETURN n";

    if (strstr(query, "INSERT ") || strstr(query, "insert "))
        return "Cypher uses CREATE instead of INSERT. "
               "Example: CREATE (n:Person {name: 'Alice'})";

    return NULL;
}

/* ============================================================================
 * External Declarations
 * ============================================================================ */

/* From cypher_parser.c */
extern CypherAstNode *cypher_parse(const char *query, int query_len,
                                    MemoryContext ctx, char **error_msg);

/* From cypher_analyze.c */
extern bool cypher_analyze(CypherAstNode *ast, CypherVarTable *out_vars,
                           MemoryContext ctx, char **error_msg);

/* From cypher_planner.c */
extern CypherPlanNode *cypher_plan_query(CypherAstNode *ast, MemoryContext ctx,
                                          char **error_msg);
extern CypherVarTable *cypher_plan_take_vars(void);

/* GUC variables from plexaridb.c */
extern int plexaridb_cypher_plan_cache_size;
extern int plexaridb_cypher_query_timeout_ms;
extern double plexaridb_slow_query_threshold_ms;
extern bool plexaridb_enable_session_tracing;

/* Forward declarations */
static void profile_print(CypherPlanProfile *prof, StringInfo buf, int depth);
static void log_slow_query(const char *query_text, double elapsed_ms,
                           int row_count, bool need_spi);

/* ============================================================================
 * Query Plan Cache
 *
 * Session-level LRU cache for parsed + planned Cypher queries.
 *
 * Two-level keying:
 *   1. Primary: hash of raw query text (fast exact match)
 *   2. Secondary: structural fingerprint with normalized variable names
 *
 * The structural fingerprint replaces user variable names with positional
 * indices (_v0, _v1, ...) so that structurally identical queries like
 * "MATCH (n:Person) RETURN n" and "MATCH (p:Person) RETURN p" share
 * the same cache entry. On structural hit, the variable table and
 * output column names are remapped to the caller's variable names.
 *
 * Write queries (CREATE, DELETE, SET, MERGE) are cached too since
 * caching only saves parse+plan time — execution always runs fresh.
 * ============================================================================ */

#define MAX_FINGERPRINT_VARS 64

typedef struct CypherPlanCacheEntry
{
    uint32          hash;
    char           *query_text;     /* exact query for collision check */
    uint32          fp_hash;        /* structural fingerprint hash */
    char           *fp_text;        /* structural fingerprint string */
    MemoryContext   plan_ctx;       /* context holding AST + plan tree */
    CypherPlanNode *plan;
    CypherVarTable  vars;           /* deep-copied var table */
    bool            has_projection;
    uint64          use_count;      /* LRU eviction metric */
    uint64          hit_count;      /* Total cache hits against this entry
                                     * since it was inserted (or since the
                                     * last cache_clear).  Distinct from
                                     * use_count, which encodes LRU recency
                                     * and is also bumped on insert.
                                     * Surfaced via
                                     * pdb_cypher_template_stats, which
                                     * shows how often each query shape
                                     * reuses its cached plan. */
    uint64          schema_gen;     /* schema generation at cache time */
    uint32          plan_guc_mask;  /* planner-read GUC states at insert time
                                     * (cypher_plan_guc_mask()).  A cached plan
                                     * embeds planner decisions; serving it
                                     * after a plan-affecting GUC changed hands
                                     * back the OLD plan -- a GUC differential
                                     * (on/off comparisons) then compares one
                                     * plan against itself, the off pass
                                     * reusing the on plan through the
                                     * structural fingerprint.
                                     * Mismatch on lookup → miss and evict. */
    int             api_version;    /* CYPHER_PLAN_CACHE_API_VERSION at insert
                                     * time.  Mismatch on lookup → treat as a
                                     * miss and evict.  The constant is
                                     * bumped when a code change makes
                                     * cached trees incompatible
                                     * (cypher_exec.h). */
    uint64          scope_fp;       /* the hash of scope_text, a quick test
                                     * before its comparison */
    char           *scope_text;     /* the session scope the entry was
                                     * planned under (cypher_exec_scope_key),
                                     * compared whole on every hit: part of
                                     * the key, so a session that changes
                                     * its tenant, its role, its visibility
                                     * lists or its predicates is served only
                                     * entries planned under its own, even
                                     * where two scopes hash alike */
    Size            mem_bytes;      /* Tracked memory for this entry */
    /* Variable name mapping: original names in declaration order.
     * Used to remap on structural cache hit. */
    char           *orig_names[MAX_FINGERPRINT_VARS];
    int             orig_name_count;
    /* Snapshot of the literal bindings alone, keyed by the same
     * `_pdb_lit_N` names the cached plan references (never the
     * originating call's user parameters).  Used on primary (text)
     * cache hits where the query string matches exactly — literal
     * values are guaranteed identical to the originating call, so no
     * re-walk is required; the hit merges its own parameters over it.
     * (Datum) 0 + lit_params_null=true when the cached entry has no
     * normalized literals. */
    Datum           lit_params;
    bool            lit_params_null;
} CypherPlanCacheEntry;

/* Re-entrancy guard: pdb_cypher can be re-entered on the same backend
 * (CALL procedures that run dynamic Cypher via SPI).  While any outer
 * execution is in flight, entries it touched (use_count >= the watermark
 * taken when depth went 0->1) must not be evicted, moved, or freed —
 * the outer execution holds raw pointers into them. */
static int    cypher_exec_depth = 0;
static uint64 cypher_outer_exec_clock = 0;

/* The planner GUCs a cached plan bakes in.  Every boolean the planner
 * reads gets a bit: a planner GUC missing from this mask would let a plan
 * cached before a SET of it serve after the SET. */
static uint32
cypher_plan_guc_mask(void)
{
    uint32 m = 0;
    int    b = 0;

#define PLAN_GUC_BIT(g) do { if (g) m |= (1u << b); b++; } while (0)
    PLAN_GUC_BIT(plexaridb_opt_cartesian_reorder);
    PLAN_GUC_BIT(plexaridb_opt_column_pruning);
    PLAN_GUC_BIT(plexaridb_opt_count_store_estimates);
    PLAN_GUC_BIT(plexaridb_opt_cross_project_pruning);
    PLAN_GUC_BIT(plexaridb_opt_dead_variable_elim);
    PLAN_GUC_BIT(plexaridb_opt_distinct_pushdown);
    PLAN_GUC_BIT(plexaridb_opt_filter_through_project);
    PLAN_GUC_BIT(plexaridb_opt_index_aware);
    PLAN_GUC_BIT(plexaridb_opt_index_filter_pushdown);
    PLAN_GUC_BIT(plexaridb_opt_late_materialization);
    PLAN_GUC_BIT(plexaridb_opt_lazy_or_filter);
    PLAN_GUC_BIT(plexaridb_opt_limit_pushdown);
    PLAN_GUC_BIT(plexaridb_opt_literal_structural_lookups);
    PLAN_GUC_BIT(plexaridb_opt_or_index_utilization);
    PLAN_GUC_BIT(plexaridb_opt_path_inversion);
    PLAN_GUC_BIT(plexaridb_opt_predicate_pushdown);
    PLAN_GUC_BIT(plexaridb_opt_predicate_simplification);
    PLAN_GUC_BIT(plexaridb_opt_selectivity_aware);
    PLAN_GUC_BIT(plexaridb_opt_skip_dst_props);
    PLAN_GUC_BIT(plexaridb_opt_sort_predicate_preservation);
    PLAN_GUC_BIT(plexaridb_opt_sort_pushdown);
    PLAN_GUC_BIT(plexaridb_opt_vector_search);
    PLAN_GUC_BIT(plexaridb_plan_correlated_anchor);
    PLAN_GUC_BIT(plexaridb_plan_correlated_expressions);
    PLAN_GUC_BIT(plexaridb_plan_semi_expand);
#undef PLAN_GUC_BIT
    return m;
}

static CypherPlanCacheEntry *cypher_plan_cache = NULL;
static int cypher_plan_cache_count = 0;
static int cypher_plan_cache_capacity = 0;
static uint64 cypher_cache_clock = 0;   /* monotonic counter for LRU */
static uint64 cypher_cache_hits = 0;
static uint64 cypher_cache_misses = 0;
static uint64 cypher_cache_template_hits = 0;   /* Hits that benefited from
                                                 * literal normalization
                                                 * (count > 0 walker
                                                 * bindings).  Subset of
                                                 * cypher_cache_hits. */
static Size  cypher_cache_total_mem = 0; /* Total bytes across all entries */

/* Memory-based eviction limit (KB).
 * GUC: plexaridb.cypher_plan_cache_max_mem_kb, default 8192 (8 MB).
 * When total cache memory exceeds this, LRU entries are evicted regardless
 * of count.  0 = no memory limit (count-only eviction). */
extern int plexaridb_cypher_plan_cache_max_mem_kb;

/* Schema generation counter.
 * Bumped after DDL operations (CREATE/DROP CONSTRAINT) and write queries
 * that modify graph structure.  Cache entries stamped with a stale
 * generation are treated as misses on lookup, preventing stale-plan bugs.
 * Declared in cypher_plan.h, which the planner reads it through. */
uint64 cypher_schema_generation = 1;
static uint64 cypher_cache_stale_evictions = 0;

/* API-version-mismatch eviction counter.
 * Tracks cache entries rejected because their CYPHER_PLAN_CACHE_API_VERSION
 * stamp doesn't match the current code's value.  Distinguished from
 * schema_gen evictions so a code-level cache-incompatibility bump can be
 * verified to correctly invalidate pre-bump entries.  Should be 0 in
 * normal operation; nonzero only after a deployment that bumps
 * CYPHER_PLAN_CACHE_API_VERSION. */
static uint64 cypher_cache_api_evictions = 0;

/* LRU eviction counter — tracks capacity-based evictions
 * separately from stale evictions.  High LRU eviction rate indicates the
 * cache is too small for the query workload, causing plan thrashing and
 * variable query speed.  Exposed via pdb_cypher_cache_stats(). */
static uint64 cypher_cache_lru_evictions = 0;

/* Mutation counter for auto-ANALYZE detection.
 * Tracks cumulative write operations (CREATE/DELETE/SET) since last
 * ANALYZE GRAPH.  When this exceeds the auto-analyze threshold GUC,
 * the next query execution triggers an automatic ANALYZE. */
static uint64 cypher_mutations_since_analyze = 0;
extern int plexaridb_auto_analyze_threshold;

/*
 * Simple FNV-1a hash for query text.
 */
static uint32
cypher_hash_query(const char *query, int len)
{
    uint32 hash = 2166136261u;
    int i;

    for (i = 0; i < len; i++)
    {
        hash ^= (unsigned char) query[i];
        hash *= 16777619u;
    }
    return hash;
}

/* ============================================================================
 * Structural Fingerprint
 *
 * Produces a canonical string from a parsed AST where all user variable
 * names are replaced with positional indices (_v0, _v1, ...).  Labels,
 * property names, function names, operators, and literal values are
 * preserved exactly.  Two structurally identical queries that differ
 * only in variable names will produce the same fingerprint.
 * ============================================================================ */

typedef struct FingerprintCtx
{
    StringInfo  buf;
    char       *names[MAX_FINGERPRINT_VARS];     /* original names */
    char       *canonical[MAX_FINGERPRINT_VARS];  /* _v0, _v1, ... */
    int         count;
    /* Names declared by an alias (`AS x`) or a YIELD, most recent last;
     * NULL where a later numbered declaration of the name replaced it. */
    char       *declared[MAX_FINGERPRINT_VARS];
    int         declared_count;
    bool        opaque;     /* met a node kind the walker does not describe,
                             * or more variable names than names[] or
                             * declared[] holds */
} FingerprintCtx;

/* Whether `name` is, at this point of the walk, the variable an alias or
 * a YIELD declared (fp_declare). */
static bool
fp_declared(FingerprintCtx *fp, const char *name)
{
    int         i;

    if (name == NULL)
        return false;
    for (i = fp->declared_count - 1; i >= 0; i--)
        if (fp->declared[i] != NULL && strcmp(fp->declared[i], name) == 0)
            return true;
    return false;
}

/*
 * Record that an alias or a YIELD declares the variable `name`.  The
 * declaration is written verbatim where it stands (the name is an output
 * column), so a statement sharing the fingerprint declares the same name
 * at the same place; a later reference to it is then written as that name
 * (fp_ref, below), not numbered.  Numbered by first use instead, `RETURN a` and
 * `RETURN b` after `WITH 1 AS a, 2 AS b` would key alike.
 */
static void
fp_declare(FingerprintCtx *fp, const char *name)
{
    if (name == NULL)
        return;
    if (fp->declared_count >= MAX_FINGERPRINT_VARS)
    {
        fp->opaque = true;
        return;
    }
    fp->declared[fp->declared_count++] = (char *) name;   /* the AST's, which outlives the walk */
}

/* Map an original variable name to its canonical form.
 * First occurrence of a name assigns the next index. */
static const char *
fp_intern(FingerprintCtx *fp, const char *name)
{
    int i;
    char buf[16];

    if (name == NULL)
        return "_";

    for (i = 0; i < fp->count; i++)
    {
        if (strcmp(fp->names[i], name) == 0)
            return fp->canonical[i];
    }

    /*
     * Past the table every further name reads alike, so two statements
     * that swap two of them would share one plan; and a structural hit
     * renames only the names the cache entry holds, so a variable past
     * them would keep the cached statement's name in its column.  Such a
     * statement shares a plan only with its own text.
     */
    if (fp->count >= MAX_FINGERPRINT_VARS)
    {
        fp->opaque = true;
        return "_vX";
    }

    /* A variable numbered from here on (a pattern's or an UNWIND's) takes
     * the name over from an alias that declared it before. */
    for (i = 0; i < fp->declared_count; i++)
        if (fp->declared[i] != NULL && strcmp(fp->declared[i], name) == 0)
            fp->declared[i] = NULL;

    snprintf(buf, sizeof(buf), "_v%d", fp->count);
    fp->names[fp->count] = pstrdup(name);
    fp->canonical[fp->count] = pstrdup(buf);
    fp->count++;
    return fp->canonical[fp->count - 1];
}

/*
 * Append text taken from the statement -- a name, a label, a string's
 * value -- quoted: between single quotes, with each ' and \ escaped by a
 * \, so the text ends at the first unescaped quote whatever it holds.
 * Bare, a backtick name or a string could hold the fingerprint's own
 * punctuation and read as structure: n.`a.b` as n.a.b, or a string that
 * spells out the RETURN items after it.  NULL is ~, which no quoted text
 * is.  fp_node writes statement text only through here
 * (scripts/check-fingerprint-fields.sh).
 */
static void
fp_quote(FingerprintCtx *fp, const char *text)
{
    const char *run;
    const char *c;

    if (text == NULL)
    {
        appendStringInfoChar(fp->buf, '~');
        return;
    }
    appendStringInfoChar(fp->buf, '\'');
    run = text;
    for (c = text; *c; c++)
    {
        if (*c == '\'' || *c == '\\')
        {
            appendBinaryStringInfo(fp->buf, run, (int) (c - run));
            appendStringInfoChar(fp->buf, '\\');
            run = c;
        }
    }
    appendBinaryStringInfo(fp->buf, run, (int) (c - run));
    appendStringInfoChar(fp->buf, '\'');
}

/*
 * Write a name that may refer to a variable declared before it: the
 * variable an alias or a YIELD declared (fp_declare) by its name, which
 * the declaration wrote verbatim, and any other name by its number
 * (fp_intern).  A node or relationship pattern, a label write and an
 * identifier can each name such a variable; numbered there, `MATCH (a)`
 * and `MATCH (b)` after `WITH x AS a, y AS b` would key alike.  Only a
 * place that always binds a fresh name (UNWIND ... AS, FOREACH, a
 * comprehension's variable, a path's name) numbers it directly.
 */
static void
fp_ref(FingerprintCtx *fp, const char *name)
{
    if (fp_declared(fp, name))
    {
        appendStringInfoChar(fp->buf, '@');
        fp_quote(fp, name);
    }
    else
        appendStringInfoString(fp->buf, fp_intern(fp, name));
}

/* Forward declaration */
static void fp_node(FingerprintCtx *fp, CypherAstNode *node);

static void
fp_list(FingerprintCtx *fp, CypherAstList *list)
{
    int i;
    for (i = 0; i < list->count; i++)
    {
        if (i > 0)
            appendStringInfoChar(fp->buf, ',');
        fp_node(fp, list->items[i]);
    }
}

/*
 * Fingerprint a query and its UNION parts.  Each part sees the names
 * declared before the query, not another part's aliases, so the declared
 * list is saved here and restored before every part.  The saved copy is
 * an array of MAX_FINGERPRINT_VARS pointers; it lives in this function,
 * kept out of line, so that it does not enlarge the stack frame of
 * fp_node, which recurses once per level of an expression.
 */
pg_noinline static void
fp_query(FingerprintCtx *fp, CypherAstQuery *q)
{
    int i;
    int declared_before = fp->declared_count;
    char *declared_saved[MAX_FINGERPRINT_VARS];

    memcpy(declared_saved, fp->declared, sizeof(char *) * declared_before);

    appendStringInfo(fp->buf, "Q%d(", q->union_count);
    for (i = 0; i < q->parts.count; i++)
    {
        fp->declared_count = declared_before;
        memcpy(fp->declared, declared_saved, sizeof(char *) * declared_before);
        if (i > 0)
        {
            CypherSetOpKind kind = q->set_ops ? q->set_ops[i - 1]
                                   : (q->union_all && q->union_all[i - 1])
                                     ? CYP_SETOP_UNION_ALL
                                     : CYP_SETOP_UNION;
            appendStringInfo(fp->buf, "|%d|", (int) kind);
        }
        fp_node(fp, q->parts.items[i]);
    }
    appendStringInfoChar(fp->buf, ')');
}

/*
 * Recursive AST fingerprint emitter.  Produces a compact canonical
 * string for each node type.  Variable names are normalized via
 * fp_intern(); other text from the statement (labels, properties,
 * string values, function names) goes in through fp_quote(), and
 * operators and numbers as written.
 */
static void
fp_node(FingerprintCtx *fp, CypherAstNode *node)
{
    /*
     * The recursion is as deep as the statement's expressions nest, and a
     * chain of OR or AND, which the parser builds without recursing, can
     * be tens of thousands of levels deep.  The check raises an ordinary
     * error at the stack limit instead of crashing the backend.
     */
    check_stack_depth();

    if (node == NULL)
    {
        appendStringInfoChar(fp->buf, '_');
        return;
    }

    switch (node->tag)
    {
        case CYP_AST_QUERY:
            fp_query(fp, (CypherAstQuery *) node);
            break;

        case CYP_AST_SINGLE_QUERY:
        {
            CypherAstSingleQuery *sq = (CypherAstSingleQuery *) node;
            int i;
            appendStringInfoString(fp->buf, "SQ(");
            for (i = 0; i < sq->clauses.count; i++)
            {
                if (i > 0)
                    appendStringInfoChar(fp->buf, ';');
                fp_node(fp, sq->clauses.items[i]);
            }
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_MATCH:
        {
            CypherAstMatch *m = (CypherAstMatch *) node;
            appendStringInfo(fp->buf, "%sM(",
                             m->optional ? "O" : "");
            /* GQL (ISO Graph Query Language) ANY / ALL SHORTEST /
             * SHORTEST k select another walk */
            if (m->shortest_mode != CYP_SHORTEST_NONE)
                appendStringInfo(fp->buf, "SH%d:%d,", (int) m->shortest_mode,
                                 m->shortest_k);
            fp_node(fp, m->pattern);
            if (m->graph_name)
            {
                appendStringInfoString(fp->buf, ",G:");
                fp_quote(fp, m->graph_name);
            }
            if (m->hint_count > 0)
            {
                int hi;
                for (hi = 0; hi < m->hint_count; hi++)
                {
                    CypherMatchHint *h = &m->hints[hi];
                    appendStringInfoString(fp->buf,
                                           h->type == CYP_HINT_INDEX ? ",UI:" : ",US:");
                    fp_quote(fp, h->variable);
                    appendStringInfoChar(fp->buf, ':');
                    fp_quote(fp, h->label);
                    if (h->type == CYP_HINT_INDEX)
                    {
                        appendStringInfoChar(fp->buf, '(');
                        fp_quote(fp, h->property);
                        appendStringInfoChar(fp->buf, ')');
                    }
                }
            }
            if (m->where)
            {
                appendStringInfoString(fp->buf, ",W:");
                fp_node(fp, m->where);
            }
            /* the part of the WHERE written inline applies before a path
             * selector: the same WHERE written whole plans apart */
            if (m->pattern_where)
            {
                appendStringInfoString(fp->buf, ",PW:");
                fp_node(fp, m->pattern_where);
            }
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_FINISH:
        {
            appendStringInfoString(fp->buf, "F()");
            break;
        }

        case CYP_AST_RETURN:
        case CYP_AST_WITH:
        case CYP_AST_LET:
        {
            CypherAstReturn *r = (CypherAstReturn *) node;

            /* `*, items`: the analyzer writes the star's names into the
             * plan as items, under this statement's variable names, so
             * another statement of the same shape and other names cannot
             * share it (its columns would carry these names). */
            if (r->return_star && r->items.count > 0)
                fp->opaque = true;
            appendStringInfo(fp->buf, "%s(%s%s",
                             node->tag == CYP_AST_RETURN ? "R" :
                             node->tag == CYP_AST_LET ? "LET" : "W",
                             r->distinct ? "D" : "",
                             r->return_star ? "*" : "");
            fp_list(fp, &r->items);
            if (r->sort_items.count > 0)
            {
                appendStringInfoString(fp->buf, ",S:");
                fp_list(fp, &r->sort_items);
            }
            if (r->skip_expr)
            {
                appendStringInfoString(fp->buf, ",SK:");
                fp_node(fp, r->skip_expr);
            }
            if (r->limit_expr)
            {
                appendStringInfoString(fp->buf, ",L:");
                fp_node(fp, r->limit_expr);
            }
            if (r->where)
            {
                appendStringInfoString(fp->buf, ",W:");
                fp_node(fp, r->where);
            }
            if (r->order_by)
            {
                appendStringInfoString(fp->buf, ",OB:");
                fp_node(fp, r->order_by);
            }
            if (r->is_finish)
                appendStringInfoString(fp->buf, ",FIN");
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_CREATE:
        {
            CypherAstCreate *c = (CypherAstCreate *) node;
            appendStringInfoString(fp->buf, "CR(");
            fp_node(fp, c->pattern);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_MERGE:
        {
            CypherAstMerge *m = (CypherAstMerge *) node;
            appendStringInfoString(fp->buf, "MG(");
            fp_node(fp, m->pattern);
            if (m->on_create.count > 0)
            {
                appendStringInfoString(fp->buf, ",OC:");
                fp_list(fp, &m->on_create);
            }
            if (m->on_match.count > 0)
            {
                appendStringInfoString(fp->buf, ",OM:");
                fp_list(fp, &m->on_match);
            }
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_DELETE:
        {
            CypherAstDelete *d = (CypherAstDelete *) node;
            appendStringInfo(fp->buf, "%sDL(",
                             d->detach ? "DT" : "");
            fp_list(fp, &d->exprs);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_SET:
        {
            CypherAstSet *s = (CypherAstSet *) node;
            appendStringInfoString(fp->buf, "SET(");
            fp_list(fp, &s->items);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_REMOVE:
        {
            CypherAstRemove *r = (CypherAstRemove *) node;
            appendStringInfoString(fp->buf, "RM(");
            fp_list(fp, &r->items);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_UNWIND:
        {
            CypherAstUnwind *u = (CypherAstUnwind *) node;
            appendStringInfo(fp->buf, "UW(%s,", fp_intern(fp, u->alias));
            fp_node(fp, u->expr);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_LOAD_CSV:
        {
            CypherAstLoadCsv *lc = (CypherAstLoadCsv *) node;
            appendStringInfo(fp->buf, "CSV(%s%s,",
                             lc->with_headers ? "H" : "",
                             fp_intern(fp, lc->alias));
            fp_node(fp, lc->url_expr);
            /* NULL 'x': fields equal to x read as null */
            if (lc->null_string)
            {
                appendStringInfoString(fp->buf, ",N");
                fp_quote(fp, lc->null_string);
            }
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_LOAD_JSONL:
        {
            CypherAstLoadJsonl *lj = (CypherAstLoadJsonl *) node;
            appendStringInfo(fp->buf, "JSONL(%s,", fp_intern(fp, lj->alias));
            fp_node(fp, lj->path_expr);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_FOREACH:
        {
            CypherAstForeach *fe = (CypherAstForeach *) node;
            appendStringInfo(fp->buf, "FE(%s,", fp_intern(fp, fe->variable));
            fp_node(fp, fe->list_expr);
            appendStringInfoChar(fp->buf, ',');
            fp_list(fp, &fe->clauses);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        /* Patterns */
        case CYP_AST_PATTERN:
        {
            CypherAstPattern *p = (CypherAstPattern *) node;
            appendStringInfoString(fp->buf, "P(");
            fp_list(fp, &p->paths);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_PATTERN_PATH:
        {
            CypherAstPatternPath *pp = (CypherAstPatternPath *) node;
            if (pp->variable)
                appendStringInfo(fp->buf, "%s=", fp_intern(fp, pp->variable));
            /* shortestPath(...) / allShortestPaths(...), and a selector
             * after `p =` (also on the MATCH, which parse_match moved it to) */
            appendStringInfo(fp->buf, "PP%d:%d:%d(", (int) pp->shortest_wrapper,
                             (int) pp->selector, pp->selector_k);
            fp_list(fp, &pp->elements);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_NODE_PATTERN:
        {
            CypherAstNodePattern *np = (CypherAstNodePattern *) node;
            int i;
            appendStringInfoChar(fp->buf, '(');
            if (np->variable)
                fp_ref(fp, np->variable);
            if (np->label_or_groups.count > 0)
            {
                int gi;
                appendStringInfoChar(fp->buf, ':');
                for (gi = 0; gi < np->label_or_groups.count; gi++)
                {
                    CypherAstLiteralList *grp =
                        (CypherAstLiteralList *) np->label_or_groups.items[gi];
                    int li;
                    if (gi > 0)
                        appendStringInfoChar(fp->buf, '|');
                    for (li = 0; li < grp->elements.count; li++)
                    {
                        CypherAstLiteralString *lbl =
                            (CypherAstLiteralString *) grp->elements.items[li];
                        if (li > 0)
                            appendStringInfoChar(fp->buf, '&');
                        fp_quote(fp, lbl->value);
                    }
                }
            }
            else
            {
                for (i = 0; i < np->labels.count; i++)
                {
                    CypherAstLiteralString *lbl =
                        (CypherAstLiteralString *) np->labels.items[i];
                    appendStringInfoChar(fp->buf, ':');
                    fp_quote(fp, lbl->value);
                }
            }
            if (np->properties)
            {
                appendStringInfoChar(fp->buf, '{');
                fp_node(fp, np->properties);
                appendStringInfoChar(fp->buf, '}');
            }
            /* empty after a parse that took it into a WHERE; one left
             * over is refused by the analyzer, but keyed all the same */
            if (np->inline_where)
            {
                appendStringInfoString(fp->buf, " W(");
                fp_node(fp, np->inline_where);
                appendStringInfoChar(fp->buf, ')');
            }
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_REL_PATTERN:
        {
            CypherAstRelPattern *rp = (CypherAstRelPattern *) node;
            int i;
            appendStringInfo(fp->buf, "[%d,",  (int) rp->direction);
            if (rp->variable)
                fp_ref(fp, rp->variable);
            for (i = 0; i < rp->types.count; i++)
            {
                CypherAstLiteralString *typ =
                    (CypherAstLiteralString *) rp->types.items[i];
                appendStringInfoChar(fp->buf, ':');
                fp_quote(fp, typ->value);
            }
            if (rp->var_length)
            {
                appendStringInfoChar(fp->buf, '*');
                if (rp->use_dfs)
                    appendStringInfoString(fp->buf, "dfs");
                if (rp->min_hops)
                    fp_node(fp, rp->min_hops);
                appendStringInfoString(fp->buf, "..");
                if (rp->max_hops)
                    fp_node(fp, rp->max_hops);
                /* GQL path mode (TRAIL/WALK/ACYCLIC/SIMPLE) selects a distinct
                 * enumeration semantics in the executor, so it must be part of
                 * the structural fingerprint — otherwise a cached TRAIL plan is
                 * reused for a WALK/ACYCLIC query and all modes collapse to one
                 * count. */
                appendStringInfo(fp->buf, "s%d", (int) rp->path_semantics);
                /* *N is exactly N hops; *N.. is N or more: both leave
                 * max_hops NULL */
                if (rp->has_dotdot)
                    appendStringInfoChar(fp->buf, 'r');
            }
            /* a per-source sample, -[:T LIMIT n]->, is no literal the
             * normalizer parameterizes: n is part of the plan */
            if (rp->sample_limit > 0)
                appendStringInfo(fp->buf, "L%d", rp->sample_limit);
            if (rp->properties)
            {
                appendStringInfoChar(fp->buf, '{');
                fp_node(fp, rp->properties);
                appendStringInfoChar(fp->buf, '}');
            }
            /* empty after a parse that took it into a WHERE; one left
             * over is refused by the analyzer, but keyed all the same */
            if (rp->inline_where)
            {
                appendStringInfoString(fp->buf, "W(");
                fp_node(fp, rp->inline_where);
                appendStringInfoChar(fp->buf, ')');
            }
            appendStringInfoChar(fp->buf, ']');
            break;
        }

        /* Expressions */
        case CYP_AST_IDENT:
        {
            CypherAstIdent *id = (CypherAstIdent *) node;
            /* count(*): the parser's identifier named "*" is the star, no
             * variable; numbered, it would key as the next variable and
             * count(*) would share a plan with count(v). */
            if (id->name != NULL && strcmp(id->name, "*") == 0)
                appendStringInfoString(fp->buf, "*");
            else
                fp_ref(fp, id->name);
            break;
        }

        case CYP_AST_PROP_ACCESS:
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *) node;
            fp_node(fp, pa->expr);
            appendStringInfoChar(fp->buf, '.');
            fp_quote(fp, pa->prop_name);
            break;
        }

        case CYP_AST_LITERAL_INT:
            appendStringInfo(fp->buf, "i%lld",
                             (long long) ((CypherAstLiteralInt *) node)->value);
            break;

        case CYP_AST_LITERAL_FLOAT:
        {
            CypherAstLiteralFloat *flit = (CypherAstLiteralFloat *) node;

            /* An integer literal too large for 64 bits arrives as a float
             * flagged int_overflow, which the analyzer refuses.  It is
             * told apart by its text, as expression equality does: by
             * value alone it would share the plan of the same number
             * written as a float, and answer instead of raising. */
            if (flit->int_overflow)
            {
                appendStringInfoString(fp->buf, "fo");
                fp_quote(fp, pnstrdup(flit->source_text != NULL ?
                                      flit->source_text : "",
                                      flit->source_text != NULL ?
                                      flit->source_len : 0));
                break;
            }

            /* Use "%.17g" so that 1.0 fingerprints as "1" plus tag — and
             * tag prefix "f" distinguishes float from int (otherwise
             * `RETURN 1` and `RETURN 1.0` cache-collide, the second
             * gets the int plan and emits "1" instead of "1.0").  The
             * text as written is left out: it only names an unaliased
             * column, and a statement names its columns from its own
             * tree on a cache hit too. */
            appendStringInfo(fp->buf, "f%.17g", flit->value);
            break;
        }

        case CYP_AST_LITERAL_STRING:
            fp_quote(fp, ((CypherAstLiteralString *) node)->value);
            break;

        case CYP_AST_LITERAL_BOOL:
            appendStringInfoString(fp->buf,
                                   ((CypherAstLiteralBool *) node)->value ? "T" : "F");
            break;

        case CYP_AST_LITERAL_NULL:
            appendStringInfoString(fp->buf, "N");
            break;

        case CYP_AST_LITERAL_LIST:
        {
            CypherAstLiteralList *l = (CypherAstLiteralList *) node;
            appendStringInfoString(fp->buf, "L[");
            fp_list(fp, &l->elements);
            appendStringInfoChar(fp->buf, ']');
            break;
        }

        case CYP_AST_LITERAL_MAP:
        {
            CypherAstLiteralMap *m = (CypherAstLiteralMap *) node;
            appendStringInfoString(fp->buf, "M{");
            fp_list(fp, &m->entries);
            appendStringInfoChar(fp->buf, '}');
            break;
        }

        case CYP_AST_MAP_ENTRY:
        {
            CypherAstMapEntry *e = (CypherAstMapEntry *) node;
            if (e->is_spread)
                appendStringInfoString(fp->buf, "...");   /* no key */
            else
            {
                fp_quote(fp, e->key);
                appendStringInfoChar(fp->buf, ':');
            }
            fp_node(fp, e->value);
            break;
        }

        case CYP_AST_PARAM:
        {
            CypherAstParam *p = (CypherAstParam *) node;
            appendStringInfoChar(fp->buf, '$');
            fp_quote(fp, p->name);
            break;
        }

        case CYP_AST_BINARY_OP:
        {
            CypherAstBinaryOp *op = (CypherAstBinaryOp *) node;
            appendStringInfo(fp->buf, "B%d(", (int) op->op);
            fp_node(fp, op->left);
            appendStringInfoChar(fp->buf, ',');
            fp_node(fp, op->right);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *op = (CypherAstUnaryOp *) node;
            appendStringInfo(fp->buf, "U%d(", (int) op->op);
            fp_node(fp, op->operand);
            if (op->type_name)
            {
                appendStringInfoChar(fp->buf, ':');
                fp_quote(fp, op->type_name);
            }
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_COMPARISON:
        {
            /* Comparison chain: reuse BinaryOp fingerprint with op=99 */
            CypherAstBinaryOp *op = (CypherAstBinaryOp *) node;
            appendStringInfoString(fp->buf, "CMP(");
            fp_node(fp, op->left);
            appendStringInfo(fp->buf, ",%d,", (int) op->op);
            fp_node(fp, op->right);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) node;
            appendStringInfoString(fp->buf, "F(");
            fp_quote(fp, fc->func_name);
            appendStringInfoString(fp->buf, fc->distinct ? ",D," : ",");
            fp_list(fp, &fc->args);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_CASE:
        {
            CypherAstCase *c = (CypherAstCase *) node;
            appendStringInfoString(fp->buf, "CASE(");
            if (c->test_expr)
                fp_node(fp, c->test_expr);
            appendStringInfoChar(fp->buf, ',');
            fp_list(fp, &c->whens);
            if (c->else_expr)
            {
                appendStringInfoString(fp->buf, ",E:");
                fp_node(fp, c->else_expr);
            }
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_CASE_WHEN:
        {
            CypherAstCaseWhen *cw = (CypherAstCaseWhen *) node;
            appendStringInfoString(fp->buf, "CW(");
            fp_node(fp, cw->when_expr);
            appendStringInfoChar(fp->buf, ',');
            fp_node(fp, cw->then_expr);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_RETURN_ITEM:
        {
            CypherAstReturnItem *ri = (CypherAstReturnItem *) node;
            appendStringInfoString(fp->buf, "RI(");
            fp_node(fp, ri->expr);
            /* An alias is an output column key: two queries differing
             * only in `AS x` vs `AS y` must not share a cached plan, or
             * the hit returns the first-seen key.  The post-hit alias
             * remap can rename variable-backed columns but not expression
             * aliases (count(n) AS x), so it is written verbatim.  It also
             * declares a variable (WITH 1 AS a), which a later reference
             * names (fp_declare). */
            if (ri->alias)
            {
                appendStringInfoString(fp->buf, " AS ");
                fp_quote(fp, ri->alias);
                fp_declare(fp, ri->alias);
            }
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_SORT_ITEM:
        {
            CypherAstSortItem *si = (CypherAstSortItem *) node;
            appendStringInfo(fp->buf, "SI(%s,",
                             si->ascending ? "A" : "D");
            fp_node(fp, si->expr);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_SET_PROPERTY:
        {
            CypherAstSetProperty *sp = (CypherAstSetProperty *) node;
            appendStringInfo(fp->buf, "SP(%s,",
                             sp->is_merge ? "+=" : "=");
            fp_node(fp, sp->target);
            appendStringInfoChar(fp->buf, ',');
            fp_node(fp, sp->value);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_SET_LABELS:
        {
            CypherAstSetLabels *sl = (CypherAstSetLabels *) node;
            int i;
            appendStringInfoString(fp->buf, "SL(");
            fp_ref(fp, sl->variable);
            for (i = 0; i < sl->labels.count; i++)
            {
                CypherAstLiteralString *lbl =
                    (CypherAstLiteralString *) sl->labels.items[i];
                appendStringInfoChar(fp->buf, ':');
                fp_quote(fp, lbl->value);
            }
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_REMOVE_PROPERTY:
        {
            CypherAstRemoveProperty *rp = (CypherAstRemoveProperty *) node;
            appendStringInfoString(fp->buf, "RP(");
            fp_node(fp, rp->target);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_REMOVE_LABELS:
        {
            CypherAstRemoveLabels *rl = (CypherAstRemoveLabels *) node;
            int i;
            appendStringInfoString(fp->buf, "RL(");
            fp_ref(fp, rl->variable);
            for (i = 0; i < rl->labels.count; i++)
            {
                CypherAstLiteralString *lbl =
                    (CypherAstLiteralString *) rl->labels.items[i];
                appendStringInfoChar(fp->buf, ':');
                fp_quote(fp, lbl->value);
            }
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_SUBSCRIPT:
        {
            CypherAstSubscript *sub = (CypherAstSubscript *) node;
            appendStringInfoString(fp->buf, "SUB(");
            fp_node(fp, sub->expr);
            appendStringInfoChar(fp->buf, ',');
            fp_node(fp, sub->index);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_SLICE:
        {
            CypherAstSlice *sl = (CypherAstSlice *) node;
            appendStringInfoString(fp->buf, "SL(");
            fp_node(fp, sl->expr);
            appendStringInfoChar(fp->buf, ',');
            if (sl->start) fp_node(fp, sl->start);
            else appendStringInfoString(fp->buf, "_");
            appendStringInfoChar(fp->buf, ',');
            if (sl->end) fp_node(fp, sl->end);
            else appendStringInfoString(fp->buf, "_");
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_LIST_COMP:
        {
            CypherAstListComp *lc = (CypherAstListComp *) node;
            appendStringInfo(fp->buf, "LC(%s,", fp_intern(fp, lc->variable));
            fp_node(fp, lc->list_expr);
            if (lc->where_expr)
            {
                appendStringInfoString(fp->buf, ",W:");
                fp_node(fp, lc->where_expr);
            }
            if (lc->map_expr)
            {
                appendStringInfoString(fp->buf, ",E:");
                fp_node(fp, lc->map_expr);
            }
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_PATTERN_COMP:
        {
            CypherAstPatternComp *pc = (CypherAstPatternComp *) node;
            appendStringInfoString(fp->buf, "PC(");
            fp_node(fp, pc->pattern);
            if (pc->where_expr)
            {
                appendStringInfoString(fp->buf, ",W:");
                fp_node(fp, pc->where_expr);
            }
            if (pc->map_expr)
            {
                appendStringInfoString(fp->buf, ",E:");
                fp_node(fp, pc->map_expr);
            }
            /* a variable-length pattern's MATCH query, which evaluation
             * reads instead of the fields above */
            if (pc->inner_query)
            {
                appendStringInfoString(fp->buf, ",Q:");
                fp_node(fp, pc->inner_query);
            }
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_QUANTIFIED_EXPR:
        {
            CypherAstQuantifiedExpr *qe = (CypherAstQuantifiedExpr *) node;
            /* an inline WHERE applies before a selector, the same
             * all() written in the WHERE after it: two plans */
            appendStringInfoString(fp->buf, qe->from_pattern ? "QEP(" : "QE(");
            fp_quote(fp, qe->quantifier);
            appendStringInfo(fp->buf, ",%s,", fp_intern(fp, qe->variable));
            fp_node(fp, qe->list_expr);
            if (qe->where_expr)
            {
                appendStringInfoString(fp->buf, ",W:");
                fp_node(fp, qe->where_expr);
            }
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_MAP_PROJECTION:
        {
            CypherAstMapProjection *mp = (CypherAstMapProjection *) node;
            appendStringInfoString(fp->buf, "MP(");
            fp_node(fp, mp->source);
            appendStringInfoChar(fp->buf, ',');
            fp_list(fp, &mp->entries);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_REDUCE:
        {
            CypherAstReduce *r = (CypherAstReduce *) node;
            appendStringInfo(fp->buf, "RED(%s,", fp_intern(fp, r->accumulator));
            fp_node(fp, r->init_expr);
            appendStringInfo(fp->buf, ",%s,", fp_intern(fp, r->variable));
            fp_node(fp, r->list_expr);
            appendStringInfoChar(fp->buf, ',');
            fp_node(fp, r->expr);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_ALLREDUCE:
        {
            CypherAstAllReduce *ar = (CypherAstAllReduce *) node;
            appendStringInfo(fp->buf, "ALLRED(%s,", fp_intern(fp, ar->accumulator));
            fp_node(fp, ar->init_expr);
            appendStringInfo(fp->buf, ",%s,", fp_intern(fp, ar->variable));
            fp_node(fp, ar->list_expr);
            appendStringInfoChar(fp->buf, ',');
            fp_node(fp, ar->expr);
            appendStringInfoChar(fp->buf, ',');
            fp_node(fp, ar->predicate);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_EXISTS_SUBQUERY:
        case CYP_AST_COUNT_SUBQUERY:
        {
            CypherAstExistsSubquery *es = (CypherAstExistsSubquery *) node;
            appendStringInfo(fp->buf, "%s%s(",
                             node->tag == CYP_AST_EXISTS_SUBQUERY ? "EX" : "CNT",
                             es->is_pattern_predicate ? "P" : "");
            if (es->inner_query)
            {
                appendStringInfoString(fp->buf, "Q:");
                fp_node(fp, es->inner_query);
                appendStringInfoChar(fp->buf, ';');
            }
            if (es->match_clauses.count > 0)
                fp_list(fp, &es->match_clauses);
            else
            {
                if (es->pattern) fp_node(fp, es->pattern);
                if (es->where)
                {
                    appendStringInfoString(fp->buf, ",W:");
                    fp_node(fp, es->where);
                }
            }
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_COLLECT_SUBQUERY:
        {
            CypherAstCollectSubquery *cs = (CypherAstCollectSubquery *) node;
            appendStringInfoString(fp->buf, "COLL(");
            fp_node(fp, cs->inner_query);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_CALL_SUBQUERY:
        {
            CypherAstCallSubquery *csq = (CypherAstCallSubquery *) node;
            /* OPTIONAL CALL keeps a row with no inner rows; IN TRANSACTIONS
             * batches with its own size, error mode and status */
            appendStringInfo(fp->buf, "CSQ(%s", csq->optional ? "O" : "");
            if (csq->in_transactions)
                appendStringInfo(fp->buf, "T%d:%d%s,", csq->batch_size,
                                 (int) csq->on_error,
                                 csq->report_status ? "R" : "");
            fp_node(fp, csq->inner_query);
            /* The status map's variable, as any other the query binds. */
            if (csq->status_var != NULL)
                appendStringInfo(fp->buf, ",S:%s", fp_intern(fp, csq->status_var));
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_WHEN_ELSE:
        {
            CypherAstWhenElse *we = (CypherAstWhenElse *) node;
            appendStringInfoString(fp->buf, "WE(");
            fp_node(fp, we->condition);
            appendStringInfoChar(fp->buf, ',');
            fp_node(fp, we->then_query);
            appendStringInfoChar(fp->buf, ',');
            fp_node(fp, we->else_query);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_CALL:
        {
            CypherAstCall *c = (CypherAstCall *) node;
            int i;
            appendStringInfoString(fp->buf, "CALL(");
            fp_quote(fp, c->procedure_name);
            appendStringInfoChar(fp->buf, ',');
            /* the name as written: two spellings of one procedure tell
             * the caller different names */
            fp_quote(fp, c->display_name);
            appendStringInfoChar(fp->buf, ',');
            fp_list(fp, &c->args);
            if (c->yield_count > 0)
            {
                appendStringInfoString(fp->buf, ",Y:");
                for (i = 0; i < c->yield_count; i++)
                {
                    if (i > 0)
                        appendStringInfoChar(fp->buf, ',');
                    fp_quote(fp, c->yield_items[i]);
                    /* raw, as the yield items are: an alias names an
                     * output column */
                    if (c->yield_aliases && c->yield_aliases[i])
                    {
                        appendStringInfoChar(fp->buf, '>');
                        fp_quote(fp, c->yield_aliases[i]);
                    }
                    /* the variable the item declares, as a RETURN item's
                     * alias does */
                    fp_declare(fp, c->yield_aliases && c->yield_aliases[i]
                               ? c->yield_aliases[i]
                               : c->yield_items[i]);
                }
            }
            if (c->yield_star)
                appendStringInfoString(fp->buf, ",Y*");
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_TYPE_CAST:
        {
            CypherAstTypeCast *tc = (CypherAstTypeCast *) node;

            /* expr::type: the target type chooses the conversion. */
            appendStringInfoString(fp->buf, "TC(");
            fp_node(fp, tc->expr);
            appendStringInfoChar(fp->buf, ',');
            fp_quote(fp, tc->target_type);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_LABEL_CHECK:
        {
            CypherAstLabelCheck *lc = (CypherAstLabelCheck *) node;
            int li;
            appendStringInfoString(fp->buf, "LBL(:");
            fp_quote(fp, lc->label);
            for (li = 0; li < lc->or_label_count; li++)
            {
                appendStringInfoChar(fp->buf, '|');
                fp_quote(fp, lc->or_labels[li]);
            }
            for (li = 0; li < lc->and_label_count; li++)
            {
                appendStringInfoChar(fp->buf, '&');
                fp_quote(fp, lc->and_labels[li]);
            }
            appendStringInfoChar(fp->buf, ',');
            fp_node(fp, lc->expr);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        /* Schema DDL / utility — emit tag only */
        /* A constraint statement's identity -- its label or type, its
         * properties and kind, its name -- is not in the walk, so it is
         * opaque: it shares a plan only with its own text.  Otherwise a
         * refused CREATE CONSTRAINT would stay cached (a successful one
         * bumps the schema generation, which evicts it) and the next one,
         * on another label, would run its plan. */
        case CYP_AST_CREATE_CONSTRAINT:
            appendStringInfoString(fp->buf, "DDL_CC");
            fp->opaque = true;
            break;
        case CYP_AST_DROP_CONSTRAINT:
            appendStringInfoString(fp->buf, "DDL_DC");
            fp->opaque = true;
            break;
        case CYP_AST_SHOW_CONSTRAINTS:
            appendStringInfoString(fp->buf, "DDL_SC");
            break;
        case CYP_AST_SHOW_TRANSACTIONS:
            appendStringInfoString(fp->buf, "SHOW_TX");
            break;
        case CYP_AST_TERMINATE_TRANSACTIONS:
        {
            CypherAstTerminateTransactions *tt =
                (CypherAstTerminateTransactions *) node;
            int i;
            appendStringInfoString(fp->buf, "TERM_TX(");
            for (i = 0; i < tt->tx_ids.count; i++)
            {
                if (i > 0)
                    appendStringInfoChar(fp->buf, ',');
                fp_node(fp, tt->tx_ids.items[i]);
            }
            appendStringInfoChar(fp->buf, ')');
            break;
        }
        case CYP_AST_SHOW_FUNCTIONS:
            appendStringInfoString(fp->buf, "SHOW_FN");
            break;
        case CYP_AST_SHOW_PROCEDURES:
            appendStringInfoString(fp->buf, "SHOW_PR");
            break;
        case CYP_AST_SHOW_SETTINGS:
            appendStringInfoString(fp->buf, "SHOW_SET");
            break;
        case CYP_AST_CREATE_DATABASE:
        {
            CypherAstCreateDatabase *cd = (CypherAstCreateDatabase *) node;
            appendStringInfoString(fp->buf, "DDL_CDB(");
            fp_quote(fp, cd->db_name);
            appendStringInfo(fp->buf, ",%d)", cd->if_not_exists);
            break;
        }
        case CYP_AST_DROP_DATABASE:
        {
            CypherAstDropDatabase *dd = (CypherAstDropDatabase *) node;
            appendStringInfoString(fp->buf, "DDL_DDB(");
            fp_quote(fp, dd->db_name);
            appendStringInfo(fp->buf, ",%d)", dd->if_exists);
            break;
        }
        case CYP_AST_SHOW_DATABASES:
            appendStringInfoString(fp->buf, "SHOW_DB");
            break;
        case CYP_AST_CREATE_INDEX:
        {
            CypherAstCreateIndex *ci = (CypherAstCreateIndex *) node;
            appendStringInfo(fp->buf, "DDL_CI(%d,", ci->index_type);
            fp_quote(fp, ci->label);
            appendStringInfoChar(fp->buf, ',');
            fp_quote(fp, ci->property_name);
            appendStringInfo(fp->buf, ",%d,", ci->if_not_exists);
            fp_quote(fp, ci->index_name);
            appendStringInfoChar(fp->buf, ')');
            break;
        }
        case CYP_AST_DROP_INDEX:
        {
            CypherAstDropIndex *di = (CypherAstDropIndex *) node;
            appendStringInfoString(fp->buf, "DDL_DI(");
            fp_quote(fp, di->index_name);
            appendStringInfo(fp->buf, ",%d)", di->if_exists);
            break;
        }
        case CYP_AST_SHOW_INDEXES:
            appendStringInfoString(fp->buf, "SHOW_IDX");
            break;
        case CYP_AST_ANALYZE_GRAPH:
            appendStringInfoString(fp->buf, "ANALYZE");
            break;
        case CYP_AST_USE_GRAPH:
        {
            CypherAstUseGraph *ug = (CypherAstUseGraph *) node;
            appendStringInfoString(fp->buf, "USE(");
            fp_quote(fp, ug->graph_name);
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_CREATE_PROCEDURE:
        {
            CypherAstCreateProcedure *cp = (CypherAstCreateProcedure *) node;
            int i;
            appendStringInfoString(fp->buf, "CPROC(");
            fp_quote(fp, cp->procedure_name);
            appendStringInfoChar(fp->buf, '|');
            for (i = 0; i < cp->arg_count; i++)
            {
                fp_quote(fp, cp->arg_names[i]);
                appendStringInfoChar(fp->buf, ':');
                fp_quote(fp, cp->arg_types[i]);
                appendStringInfoString(fp->buf,
                                       (cp->arg_nullable && cp->arg_nullable[i]) ? "?," : ",");
            }
            appendStringInfoChar(fp->buf, '|');
            for (i = 0; i < cp->yield_count; i++)
            {
                fp_quote(fp, cp->yield_names[i]);
                appendStringInfoChar(fp->buf, ':');
                fp_quote(fp, cp->yield_types[i]);
                appendStringInfoString(fp->buf,
                                       (cp->yield_nullable && cp->yield_nullable[i]) ? "?," : ",");
            }
            if (cp->body_query)
            {
                appendStringInfoString(fp->buf, "|B:");
                fp_node(fp, cp->body_query);
            }
            appendStringInfoChar(fp->buf, ')');
            break;
        }

        case CYP_AST_DROP_PROCEDURE:
        {
            CypherAstDropProcedure *dp = (CypherAstDropProcedure *) node;
            appendStringInfoString(fp->buf, "DPROC(");
            fp_quote(fp, dp->procedure_name);
            appendStringInfo(fp->buf, ",%d)", dp->if_exists);
            break;
        }

        default:
            /* Fallback: a node kind the walk does not describe keeps its
             * tag and makes the statement opaque -- without its operands,
             * two statements could share a plan they must not. */
            appendStringInfo(fp->buf, "?%d", (int) node->tag);
            fp->opaque = true;
            break;
    }
}

/* ============================================================================
 * Literal-to-Parameter Normalization
 *
 * The structural fingerprint above hashes literal values verbatim
 * (`{id: 42}` and `{id: 43}` produce different fingerprints).  Templated
 * workloads — RAG retrieval, recommendation, customer-360 — vary only
 * the literal property values across calls, so without normalization
 * they each pay a parse + plan cost on every call.
 *
 * Normalization walks the AST before fingerprinting and replaces
 * eligible literal nodes with synthetic CYP_AST_PARAM nodes whose names
 * live in a reserved namespace (`_pdb_lit_N`).  The cached plan tree
 * references these PARAM nodes; the existing parameter-evaluation path
 * (cypher_expr.c CYP_AST_PARAM case) reads from ctx->params.  At cache
 * lookup time the new caller's AST is walked in the same order, its
 * literal values extracted and bound to the reserved names — joined
 * onto the caller's params JSONB.
 *
 * Eligible positions (conservative scope):
 *   1. Property-map entries inside NodePattern / RelPattern: the
 *      `{id: 42}` part of `(n:Person {id: 42})`.
 *   2. WHERE predicates of shape `var.prop OP literal`, `var OP literal`
 *      or `func(var.prop) OP literal`, where OP is a comparison or
 *      equality operator, including those inside a comprehension's or
 *      quantifier's WHERE.
 *   3. The value of `SET n.prop = literal` (in SET and in MERGE's ON
 *      CREATE / ON MATCH SET).
 *   4. The query vector of cosineSimilarity / euclideanDistance, as one
 *      list-valued parameter.
 * cypher_collect_normalize_literals lists the clauses the walk enters.
 *
 * NOT eligible:
 *   - LIMIT / OFFSET literals (planner LIMIT pushdown decisions can
 *     branch on the bound)
 *   - IN-list literals (the list shape can shift between values and
 *     placeholders in unsafe ways)
 *   - Range bounds in path patterns *1..N
 *   - Other function-call literal arguments
 * ============================================================================ */

/* One normalized position: the reserved name, the literal it binds,
 * and the slot in the tree that holds the literal. */
typedef struct CypherLitBinding
{
    char            name[24];        /* "_pdb_lit_N" */
    CypherAstNode  *value_node;      /* the original literal AST node — owned
                                      * by the caller's parse context, not by
                                      * the cache.  Used only for value
                                      * extraction, never retained. */
    CypherAstNode **slot;            /* where the literal sits in the tree;
                                      * the splice writes the PARAM here */
} CypherLitBinding;

#define MAX_LIT_BINDINGS 64

/*
 * The walk only records; it never rewrites.  A statement with more
 * eligible literals than MAX_LIT_BINDINGS is planned as written: the
 * splice that replaces the literals with PARAM nodes runs after the
 * walk, and only when every literal got a binding.  A tree rewritten
 * before the cap was known would reference `$_pdb_lit_N` names with no
 * binding behind them, and the planner strips a pushed-down predicate
 * over such a name from the Filter on the promise that it is bound.
 */
typedef struct CypherLitWalker
{
    bool                mutate;       /* true = splice PARAM nodes in after
                                       * the walk; false = collect only */
    CypherLitBinding    bindings[MAX_LIT_BINDINGS];
    int                 count;        /* bindings the tree references once
                                       * the walk is done; 0 past the cap */
    bool                overflow;     /* more literals than MAX_LIT_BINDINGS:
                                       * nothing is bound or rewritten */
} CypherLitWalker;

/* If `node` is an AST that resolves to a signed scalar (a literal
 * itself, or UNARY_MINUS/PLUS wrapping one), return the underlying
 * literal node and the sign multiplier (+1 or -1) for numerics.
 * Returns NULL when `node` isn't a substitutable scalar. */
static CypherAstNode *
cypher_unwrap_signed_literal(CypherAstNode *node, int *out_sign)
{
    *out_sign = 1;
    if (!node)
        return NULL;
    if (node->tag == CYP_AST_UNARY_OP)
    {
        CypherAstUnaryOp *uop = (CypherAstUnaryOp *) node;
        if (uop->op == CYP_UNARY_MINUS && uop->operand)
        {
            *out_sign = -1;
            return uop->operand;
        }
        if (uop->op == CYP_UNARY_PLUS && uop->operand)
            return uop->operand;
        return NULL;
    }
    return node;
}

/* Is this AST node a scalar literal substitutable into a JSONB
 * parameter?  Strings, ints, floats, booleans qualify; nulls and
 * composite literals (lists, maps) do not — they're either trivial
 * to compare in the fingerprint or have shape-affecting structure.
 *
 * Also accepts UNARY_OP(MINUS|PLUS, scalar_literal) — the parser
 * emits these for `-1.0` / `+5` rather than folding into a signed
 * literal.  The serializer below resolves them to the signed value. */
static bool
cypher_is_substitutable_literal(CypherAstNode *node)
{
    if (!node)
        return false;
    switch (node->tag)
    {
        case CYP_AST_LITERAL_INT:
        case CYP_AST_LITERAL_FLOAT:
        case CYP_AST_LITERAL_STRING:
        case CYP_AST_LITERAL_BOOL:
            return true;
        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *uop = (CypherAstUnaryOp *) node;
            if (uop->op != CYP_UNARY_MINUS && uop->op != CYP_UNARY_PLUS)
                return false;
            if (!uop->operand)
                return false;
            return (uop->operand->tag == CYP_AST_LITERAL_INT
                 || uop->operand->tag == CYP_AST_LITERAL_FLOAT);
        }
        default:
            return false;
    }
}

/* Record the literal held in `slot` under the next reserved name.  The
 * tree is not touched here; cypher_lit_splice_params rewrites it once
 * the walk is done.  A slot reached twice binds once. */
static void
cypher_lit_bind(CypherLitWalker *w, CypherAstNode **slot)
{
    int idx;

    if (w->overflow)
        return;
    for (idx = 0; idx < w->count; idx++)
        if (w->bindings[idx].slot == slot)
            return;
    if (w->count >= MAX_LIT_BINDINGS)
    {
        w->overflow = true;
        return;
    }
    idx = w->count++;
    snprintf(w->bindings[idx].name, sizeof(w->bindings[idx].name),
             PDB_LIT_PARAM_PREFIX "%d", idx);
    w->bindings[idx].value_node = *slot;
    w->bindings[idx].slot = slot;
}

/* Replace every bound literal with a PARAM node of its reserved name.
 * Runs only after a walk that bound every eligible literal, so the
 * tree never references a name the bindings do not supply.  Allocates
 * in the current context (the parsed tree's). */
static void
cypher_lit_splice_params(CypherLitWalker *w)
{
    int i;

    for (i = 0; i < w->count; i++)
    {
        CypherAstNode  *lit = w->bindings[i].value_node;
        CypherAstParam *param;

        param = MAKE_AST(CypherAstParam, CYP_AST_PARAM, lit->line, lit->column);
        param->name = pstrdup(w->bindings[i].name);
        *w->bindings[i].slot = (CypherAstNode *) param;
    }
}

/* Forward decls — recursive walkers */
static void cypher_lit_walk_expr(CypherLitWalker *w, CypherAstNode **slot);
static void cypher_lit_walk_pattern_props(CypherLitWalker *w,
                                          CypherAstNode *map_node);
static void cypher_lit_walk_pattern(CypherLitWalker *w, CypherAstNode *node);

/* Walk a property-map literal that lives inside a NodePattern or
 * RelPattern.  For each entry whose value is a substitutable scalar
 * literal, replace the value with a PARAM node. */
static void
cypher_lit_walk_pattern_props(CypherLitWalker *w, CypherAstNode *map_node)
{
    CypherAstLiteralMap *m;
    int i;

    if (!map_node || map_node->tag != CYP_AST_LITERAL_MAP)
        return;
    m = (CypherAstLiteralMap *) map_node;

    for (i = 0; i < m->entries.count; i++)
    {
        CypherAstNode *entry_node = m->entries.items[i];
        CypherAstMapEntry *entry;

        if (!entry_node || entry_node->tag != CYP_AST_MAP_ENTRY)
            continue;
        entry = (CypherAstMapEntry *) entry_node;
        if (entry->is_spread || !entry->value)
            continue;
        if (cypher_is_substitutable_literal(entry->value))
            cypher_lit_bind(w, &entry->value);
    }
}

/* Walk an expression, replacing scalar literals on the right side of
 * `var.prop OP literal` predicates with PARAM nodes.  Recurses through
 * AND/OR conjunctions and similar simple expression shapes.
 *
 * `slot` is the address of the pointer holding the expression so it
 * can be rewritten in place when needed.  (Only the inner-most
 * BINARY_OP rewrites; the AND/OR shells stay structural.) */
static void
cypher_lit_walk_expr(CypherLitWalker *w, CypherAstNode **slot)
{
    CypherAstNode *expr;

    /* The recursion is as deep as the statement nests; the check raises an
     * error at the stack limit instead of crashing the backend. */
    check_stack_depth();
    if (!slot || !*slot)
        return;
    expr = *slot;

    switch (expr->tag)
    {
        case CYP_AST_BINARY_OP:
        {
            CypherAstBinaryOp *bop = (CypherAstBinaryOp *) expr;

            /* AND / OR: descend into both arms; do NOT touch the
             * top-level node since its identity affects fingerprint
             * structurally. */
            if (bop->op == CYP_OP_AND || bop->op == CYP_OP_OR)
            {
                cypher_lit_walk_expr(w, &bop->left);
                cypher_lit_walk_expr(w, &bop->right);
                return;
            }

            /* Canonicalize swapped operands: `literal OP data_side` →
             * `data_side OP' literal` where OP' is OP with its
             * direction flipped if needed.  This both:
             *   (a) enables literal normalization on swapped forms (the
             *       leaf rule below requires LHS to be the data side)
             *   (b) makes the fingerprint of `42 < n.id` match
             *       `n.id > 42` so they share a cache entry.
             *
             * The planner's try_push_single_predicate (cypher_planner.c)
             * does the same swap for `=`/`<>`.  This extends
             * to `<` / `>` / `<=` / `>=` here, flipping the operator,
             * which lets the downstream pushdown emitter handle the
             * canonical form. */
            if ((bop->op == CYP_OP_EQ || bop->op == CYP_OP_NEQ ||
                 bop->op == CYP_OP_LT || bop->op == CYP_OP_GT ||
                 bop->op == CYP_OP_LTE || bop->op == CYP_OP_GTE)
                && bop->left
                && bop->right
                && cypher_is_substitutable_literal(bop->left)
                && (bop->right->tag == CYP_AST_PROP_ACCESS
                    || bop->right->tag == CYP_AST_IDENT
                    || bop->right->tag == CYP_AST_FUNC_CALL))
            {
                CypherAstNode *tmp = bop->left;
                bop->left  = bop->right;
                bop->right = tmp;
                /* Flip the operator for the anti-symmetric cases. */
                switch (bop->op)
                {
                    case CYP_OP_LT:  bop->op = CYP_OP_GT;  break;
                    case CYP_OP_GT:  bop->op = CYP_OP_LT;  break;
                    case CYP_OP_LTE: bop->op = CYP_OP_GTE; break;
                    case CYP_OP_GTE: bop->op = CYP_OP_LTE; break;
                    default: /* EQ / NEQ — symmetric, no flip */
                        break;
                }
            }

            /* Comparison shape `<var.prop|var> OP <literal>` — eligible.
             *
             * `var.prop OP literal` is the canonical MATCH-WHERE form;
             * `var OP literal` (bare identifier) only happens inside
             * comprehension WHEREs (any/all/none/single/list_comp where
             * the loop variable is a scalar) or at the top of WITH-WHERE
             * after a projection.  Both bypass the SQL-pushdown emitters
             * (which gate on PROP_ACCESS) and are evaluated by the Filter
             * via cypher_eval_expr — which already resolves PARAM through
             * ctx->params, so substitution is safe. */
            if ((bop->op == CYP_OP_EQ || bop->op == CYP_OP_NEQ ||
                 bop->op == CYP_OP_LT || bop->op == CYP_OP_GT ||
                 bop->op == CYP_OP_LTE || bop->op == CYP_OP_GTE)
                && bop->left
                && (bop->left->tag == CYP_AST_PROP_ACCESS
                    || bop->left->tag == CYP_AST_IDENT
                    || bop->left->tag == CYP_AST_FUNC_CALL)
                && cypher_is_substitutable_literal(bop->right))
            {
                bool eligible = false;
                if (bop->left->tag == CYP_AST_PROP_ACCESS)
                {
                    CypherAstPropAccess *pa = (CypherAstPropAccess *) bop->left;
                    eligible = (pa->expr && pa->expr->tag == CYP_AST_IDENT);
                }
                else if (bop->left->tag == CYP_AST_FUNC_CALL)
                {
                    /* `func(var.prop) OP literal` — append_pushed_where_sql
                     * handles this shape via the func_buf path; the
                     * PARAM-aware extension dispatches on the resolved
                     * JSONB type.  STARTS_WITH / ENDS_WITH / CONTAINS
                     * are intentionally NOT included: the func_buf path
                     * has LIKE-specific handling that does not resolve a
                     * PARAM (the RHS is composed into a format string at
                     * emit time). */
                    eligible = true;
                }
                else /* CYP_AST_IDENT */
                {
                    eligible = true;
                }
                if (eligible)
                {
                    /* If LHS is a func call, also walk its args first
                     * — this lets nested comprehensions inside the
                     * function get normalized in the same pass
                     * (e.g. `size([... WHERE ...]) > $`). */
                    if (bop->left->tag == CYP_AST_FUNC_CALL)
                        cypher_lit_walk_expr(w, &bop->left);

                    cypher_lit_bind(w, &bop->right);
                    return;
                }
            }
            /* Comparison didn't match the leaf shape — but if either
             * side is a function call (e.g. `size(...) > 0`), descend
             * into it to reach any comprehension WHEREs nested in its
             * args.  Only FUNC_CALL is descended into specifically;
             * arbitrary expression shapes (CASE, subscript, etc.) are
             * intentionally not recursed into: a literal there can
             * change what the plan does, not only the value it compares
             * with. */
            if (bop->left && bop->left->tag == CYP_AST_FUNC_CALL)
                cypher_lit_walk_expr(w, &bop->left);
            if (bop->right && bop->right->tag == CYP_AST_FUNC_CALL)
                cypher_lit_walk_expr(w, &bop->right);
            return;
        }
        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *uop = (CypherAstUnaryOp *) expr;
            cypher_lit_walk_expr(w, &uop->operand);
            return;
        }
        case CYP_AST_LIST_COMP:
        {
            /* [var IN list WHERE pred | map_expr]
             *
             * `list_expr` is structural (its row count drives output);
             * `map_expr` is projection (changes output values — both
             * unsafe to normalize).  `where_expr` is the same shape
             * as MATCH WHERE and safe to descend into. */
            CypherAstListComp *lc = (CypherAstListComp *) expr;
            cypher_lit_walk_expr(w, &lc->where_expr);
            return;
        }
        case CYP_AST_QUANTIFIED_EXPR:
        {
            /* any/all/none/single(var IN list WHERE pred) — same
             * scope rule as list comp: only the WHERE is safe. */
            CypherAstQuantifiedExpr *q = (CypherAstQuantifiedExpr *) expr;
            cypher_lit_walk_expr(w, &q->where_expr);
            return;
        }
        case CYP_AST_PATTERN_COMP:
        {
            /* [(pattern) WHERE pred | expr] — walk the pattern's
             * property maps the same way MATCH does, plus the inner
             * WHERE.  map_expr is projection (unsafe). */
            CypherAstPatternComp *pc = (CypherAstPatternComp *) expr;
            cypher_lit_walk_pattern(w, pc->pattern);
            cypher_lit_walk_expr(w, &pc->where_expr);
            return;
        }
        case CYP_AST_FUNC_CALL:
        {
            /* Walk each function argument so any comprehension WHEREs
             * (any/all/list_comp/pattern_comp) nested inside reach the
             * normalizer.  This is purely a transit step for most
             * functions: the walker never substitutes a literal AT
             * the function-arg position itself.  Scalar literals
             * passed as function args (e.g. `substring(s, 0, 5)`
             * int args that act as planner hints) stay as AST
             * literals.
             *
             * Exception: vector args of similarity functions
             * (cosineSimilarity, euclideanDistance) are pure caller
             * data, not structural.  For those, the entire
             * LIST_LITERAL is substituted with a single PARAM whose
             * value resolves to a JSONB array at execution time, so
             * templated RAG-style workloads share a cache entry
             * across different query vectors. */
            CypherAstFuncCall *fc = (CypherAstFuncCall *) expr;
            int i;
            bool sim_func = (fc->func_name
                && (pg_strcasecmp(fc->func_name, "cosineSimilarity") == 0
                    || pg_strcasecmp(fc->func_name, "euclideanDistance") == 0));

            for (i = 0; i < fc->args.count; i++)
            {
                CypherAstNode *arg = fc->args.items[i];
                if (!arg)
                    continue;

                /* Vector-list normalization: the second arg of
                 * cosineSimilarity / euclideanDistance is a query
                 * vector.  If it's a list of scalar literals, swap
                 * it for a single PARAM. */
                if (sim_func && i == 1
                    && arg->tag == CYP_AST_LITERAL_LIST)
                {
                    CypherAstLiteralList *lst = (CypherAstLiteralList *) arg;
                    int li;
                    bool all_scalar = (lst->elements.count > 0);
                    for (li = 0; li < lst->elements.count; li++)
                    {
                        if (!cypher_is_substitutable_literal(
                                lst->elements.items[li]))
                        {
                            all_scalar = false;
                            break;
                        }
                    }
                    if (all_scalar)
                    {
                        cypher_lit_bind(w, &fc->args.items[i]);
                        continue;
                    }
                }

                cypher_lit_walk_expr(w, &fc->args.items[i]);
            }
            return;
        }
        default:
            /* Other shapes (CASE, subscript, type cast, etc.) fall
             * outside the conservative scope.  Leave untouched. */
            return;
    }
}

/* Walk a pattern subtree (PATTERN, PATTERN_PATH, NODE_PATTERN,
 * REL_PATTERN), normalizing property-map literals. */
static void
cypher_lit_walk_pattern(CypherLitWalker *w, CypherAstNode *node)
{
    int i;

    /* The recursion is as deep as the statement nests; the check raises an
     * error at the stack limit instead of crashing the backend. */
    check_stack_depth();
    if (!node)
        return;
    switch (node->tag)
    {
        case CYP_AST_PATTERN:
        {
            CypherAstPattern *p = (CypherAstPattern *) node;
            for (i = 0; i < p->paths.count; i++)
                cypher_lit_walk_pattern(w, p->paths.items[i]);
            return;
        }
        case CYP_AST_PATTERN_PATH:
        {
            CypherAstPatternPath *pp = (CypherAstPatternPath *) node;
            for (i = 0; i < pp->elements.count; i++)
                cypher_lit_walk_pattern(w, pp->elements.items[i]);
            return;
        }
        case CYP_AST_NODE_PATTERN:
        {
            CypherAstNodePattern *np = (CypherAstNodePattern *) node;
            cypher_lit_walk_pattern_props(w, np->properties);
            return;
        }
        case CYP_AST_REL_PATTERN:
        {
            CypherAstRelPattern *rp = (CypherAstRelPattern *) node;
            cypher_lit_walk_pattern_props(w, rp->properties);
            return;
        }
        default:
            return;
    }
}

/* Walk a list of SET items, normalizing the RHS scalar literal of each
 * `SET n.prop = literal` assignment.  Two storage shapes are possible:
 *
 *   1. CYP_AST_SET_PROPERTY {target=prop_access, value=expr}
 *      — produced by the `+= ` (merge) path and some `=` paths.
 *   2. CYP_AST_BINARY_OP {op=CYP_OP_EQ, left=prop_access, right=expr}
 *      — produced when parse_expr greedily consumes the `=` token
 *        before the SET parser sees it (parse_set in cypher_parser.c).
 *        The planner handles both shapes; the literal walker must too.
 *
 * SET_LABELS / REMOVE_LABELS / REMOVE_PROPERTY have no normalizable
 * literals — their structure is reference-only. */
static void
cypher_lit_walk_set_items(CypherLitWalker *w, CypherAstList *items)
{
    int i;
    if (!items)
        return;
    for (i = 0; i < items->count; i++)
    {
        CypherAstNode *item = items->items[i];
        if (!item)
            continue;
        if (item->tag == CYP_AST_SET_PROPERTY)
        {
            CypherAstSetProperty *sp = (CypherAstSetProperty *) item;
            if (cypher_is_substitutable_literal(sp->value))
                cypher_lit_bind(w, &sp->value);
        }
        else if (item->tag == CYP_AST_BINARY_OP)
        {
            CypherAstBinaryOp *bop = (CypherAstBinaryOp *) item;
            if (bop->op == CYP_OP_EQ
                && bop->left
                && bop->left->tag == CYP_AST_PROP_ACCESS
                && cypher_is_substitutable_literal(bop->right))
                cypher_lit_bind(w, &bop->right);
        }
    }
}

/* Top-level: walk a parsed AST and normalize literals at eligible
 * positions.  The walk records each eligible literal; with mutate=true
 * the literals are then replaced by PARAM nodes in one step, with
 * mutate=false the tree stays as written.  The bindings are identical
 * either way.  Past MAX_LIT_BINDINGS eligible literals nothing is
 * bound or replaced (count is 0, overflow set): the statement is
 * planned with its literals.  Returns the populated walker.
 *
 * Conservative whitelist of clause types descended into:
 *   - MATCH (pattern property maps + WHERE)
 *   - MERGE (pattern property maps + ON CREATE / ON MATCH SET RHS)
 *   - SET (SET_PROPERTY RHS)
 *   - WITH (the optional WITH-WHERE; projection items, LIMIT, SKIP all
 *     intentionally skipped because they affect plan shape or output)
 * Inside a WHERE, the walk enters the WHERE of a list comprehension,
 * a quantifier or a pattern comprehension, and a pattern comprehension's
 * property maps, but never a projection.
 *
 * Explicitly NOT descended:
 *   - CREATE (a CREATE of a node evicts the cached entry anyway; see
 *     the switch below)
 *   - RETURN items / SKIP / LIMIT (structural / output-affecting)
 *   - UNWIND list expr (row-count-affecting)
 *   - REL_PATTERN min_hops / max_hops (range bounds are structural)
 *   - CASE / CASE_WHEN (WHEN values are discriminators)
 *   - FOREACH list_expr + nested clauses
 *   - CALL / CALL_SUBQUERY args (procedure-defined semantics)
 *
 * Conservative-scope rule: when in doubt, treat a node as structural
 * (do not normalize).  Plan-cache miss is cheaper than incorrectly
 * sharing a plan across queries with different semantics. */
static void
cypher_collect_normalize_literals(CypherAstNode *ast, bool mutate,
                                  CypherLitWalker *out)
{
    int i;
    memset(out, 0, sizeof(*out));
    out->mutate = mutate;

    if (!ast)
        return;

    if (ast->tag == CYP_AST_QUERY)
    {
        CypherAstQuery *q = (CypherAstQuery *) ast;
        int p;
        for (p = 0; p < q->parts.count; p++)
        {
            CypherAstNode *part = q->parts.items[p];
            CypherAstSingleQuery *sq;
            if (!part || part->tag != CYP_AST_SINGLE_QUERY)
                continue;
            sq = (CypherAstSingleQuery *) part;
            for (i = 0; i < sq->clauses.count; i++)
            {
                CypherAstNode *clause = sq->clauses.items[i];
                if (!clause)
                    continue;
                switch (clause->tag)
                {
                    case CYP_AST_MATCH:
                    {
                        CypherAstMatch *m = (CypherAstMatch *) clause;
                        cypher_lit_walk_pattern(out, m->pattern);
                        cypher_lit_walk_expr(out, &m->where);
                        break;
                    }
                    case CYP_AST_MERGE:
                    {
                        /* MERGE benefits on the match path (no nodes
                         * created → schema_generation doesn't bump →
                         * cache hit on next call).  On the create path
                         * the entry is invalidated by the schema_gen
                         * bump, but the walker work is wasted only
                         * once.  Net positive. */
                        CypherAstMerge *mg = (CypherAstMerge *) clause;
                        cypher_lit_walk_pattern(out, mg->pattern);
                        cypher_lit_walk_set_items(out, &mg->on_create);
                        cypher_lit_walk_set_items(out, &mg->on_match);
                        break;
                    }
                    case CYP_AST_SET:
                    {
                        /* Pure SET (no node creation, no label change)
                         * doesn't bump schema_generation, so reuse of the
                         * normalized plan is unconditional. */
                        CypherAstSet *s = (CypherAstSet *) clause;
                        cypher_lit_walk_set_items(out, &s->items);
                        break;
                    }
                    case CYP_AST_WITH:
                    {
                        /* WITH and RETURN share the CypherAstReturn
                         * struct; only WITH carries a where field
                         * (post-projection filter).  Walk WHERE only. */
                        CypherAstReturn *r = (CypherAstReturn *) clause;
                        cypher_lit_walk_expr(out, &r->where);
                        break;
                    }
                    /* CYP_AST_CREATE is intentionally NOT walked: a
                     * CREATE that creates a node bumps
                     * cypher_schema_generation (after execution, in
                     * pdb_cypher), which invalidates the cached entry.
                     * Walking it would normalize literals into a
                     * template that is rarely reused.  A CREATE of
                     * relationships alone does not bump the generation,
                     * so its plan is reused only for the same literals.
                     *
                     * RETURN / FINISH / DELETE / REMOVE / UNWIND /
                     * FOREACH / CALL / CALL_SUBQUERY / LOAD_CSV /
                     * LOAD_JSONL: also untouched.  Literal positions
                     * are structural (LIMIT bounds, range bounds, list
                     * shapes, projection-output values, procedure args). */
                    default:
                        break;
                }
            }
        }
    }

    /* The cap is known only now.  Past it, bind nothing and leave every
     * literal in place; within it, rewrite the tree in one step. */
    if (out->overflow)
        out->count = 0;
    else if (out->mutate)
        cypher_lit_splice_params(out);
}

/*
 * Push a single scalar-literal AST node as a JsonbValue into the open
 * builder state.  Token must be WJB_VALUE (object value) or WJB_ELEM
 * (array element).  `lit` may be a direct CYP_AST_LITERAL_* or a
 * UNARY_OP(MINUS|PLUS, ...) wrapping one — the helper applies the
 * sign to ints and floats; signed strings/bools fall through to null
 * (cypher_is_substitutable_literal accepts a sign only on a number). */
static void
push_scalar_literal_value(JsonbParseState **state, JsonbIteratorToken token,
                          CypherAstNode *lit)
{
    int             sign = 1;
    CypherAstNode  *inner = cypher_unwrap_signed_literal(lit, &sign);
    JsonbValue      vv;

    if (!inner)
    {
        vv.type = jbvNull;
        pushJsonbValue(state, token, &vv);
        return;
    }
    switch (inner->tag)
    {
        case CYP_AST_LITERAL_INT:
        {
            int64 v = ((CypherAstLiteralInt *) inner)->value;
            if (sign < 0)
                v = -v;
            vv.type = jbvNumeric;
            vv.val.numeric = DatumGetNumeric(
                DirectFunctionCall1(int8_numeric, Int64GetDatum(v)));
            pushJsonbValue(state, token, &vv);
            break;
        }
        case CYP_AST_LITERAL_FLOAT:
        {
            double v = ((CypherAstLiteralFloat *) inner)->value;
            if (sign < 0)
                v = -v;
            /* cypher_make_jsonb_float's numeric, so the JSONB of a
             * normalized literal is byte-identical to the direct-AST
             * evaluation path's (an infinity is a numeric Infinity
             * there too). */
            vv.type = jbvNumeric;
            vv.val.numeric = cypher_float_numeric(v);
            pushJsonbValue(state, token, &vv);
            break;
        }
        case CYP_AST_LITERAL_STRING:
        {
            const char *s = ((CypherAstLiteralString *) inner)->value;
            vv.type = jbvString;
            vv.val.string.val = (char *) s;
            vv.val.string.len = (int) strlen(s);
            pushJsonbValue(state, token, &vv);
            break;
        }
        case CYP_AST_LITERAL_BOOL:
        {
            vv.type = jbvBool;
            vv.val.boolean = ((CypherAstLiteralBool *) inner)->value;
            pushJsonbValue(state, token, &vv);
            break;
        }
        default:
        {
            vv.type = jbvNull;
            pushJsonbValue(state, token, &vv);
            break;
        }
    }
}

/*
 * The parameter object a statement executes with: the caller's map with
 * the literal bindings (`_pdb_lit_N`) written over it.  Every merge of
 * parameter maps goes through here, and jsonb_concat copies each value
 * whole, nested maps and lists included.  The reserved names are written
 * last, so a caller-supplied key of the same name loses (the `_pdb_`
 * prefix is the project's internal namespace).  A caller's value that is
 * not a map binds no names; the entry refuses any $name it lacks.
 * Returns a fresh object or one of the inputs; neither is mutated.
 */
static Datum
cypher_merge_params(Datum user_params, bool user_params_null,
                    Datum lit_params, bool lit_params_null,
                    bool *out_isnull)
{
    bool        user_map = !user_params_null &&
        DatumGetPointer(user_params) != NULL &&
        JsonContainerIsObject(&DatumGetJsonbP(user_params)->root);

    if (lit_params_null || DatumGetPointer(lit_params) == NULL)
    {
        *out_isnull = user_params_null;
        return user_params;
    }
    *out_isnull = false;
    if (!user_map)
        return lit_params;
    return DirectFunctionCall2(jsonb_concat, user_params, lit_params);
}

/*
 * Build the walker's literal bindings alone, as a JSONB object
 * `{_pdb_lit_0: ..., ...}`; cypher_merge_params joins the caller's
 * parameters to it.  Sets *out_isnull true and returns 0 when the walker
 * has no bindings.
 */
static Datum
cypher_build_lit_params_jsonb(const CypherLitWalker *w, bool *out_isnull)
{
    JsonbParseState *state = NULL;
    JsonbValue      *jbv;
    int              i;

    if (w->count == 0)
    {
        *out_isnull = true;
        return (Datum) 0;
    }

    pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);
    for (i = 0; i < w->count; i++)
    {
        JsonbValue keyv;
        CypherAstNode *lit = w->bindings[i].value_node;

        keyv.type = jbvString;
        keyv.val.string.val = (char *) w->bindings[i].name;
        keyv.val.string.len = strlen(w->bindings[i].name);
        pushJsonbValue(&state, WJB_KEY, &keyv);

        if (lit && lit->tag == CYP_AST_LITERAL_LIST)
        {
            /* Vector-arg normalization: emit the list as a JSONB array
             * so cypher_eval_expr CYP_AST_PARAM receives a list-typed
             * value indistinguishable from the direct-AST eval path. */
            CypherAstLiteralList *lst = (CypherAstLiteralList *) lit;
            int j;
            pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);
            for (j = 0; j < lst->elements.count; j++)
                push_scalar_literal_value(&state, WJB_ELEM,
                                          lst->elements.items[j]);
            pushJsonbValue(&state, WJB_END_ARRAY, NULL);
        }
        else
        {
            push_scalar_literal_value(&state, WJB_VALUE, lit);
        }
    }

    jbv = pushJsonbValue(&state, WJB_END_OBJECT, NULL);
    *out_isnull = false;
    return PointerGetDatum(JsonbValueToJsonb(jbv));
}

/*
 * Whether a and b fingerprint alike under one name table: a name is
 * canonical by its first occurrence in either, so the same name in both
 * reads alike and two different names never do.  The fingerprint describes
 * the whole tree, a subquery's clauses and a pattern included, literals as
 * written; a node kind it does not describe answers false.
 */
bool
cypher_ast_fingerprint_equal(CypherAstNode *a, CypherAstNode *b)
{
    FingerprintCtx fp;
    StringInfoData ba;
    StringInfoData bb;
    bool        equal;

    initStringInfo(&ba);
    initStringInfo(&bb);
    fp.count = 0;
    fp.declared_count = 0;
    fp.opaque = false;
    fp.buf = &ba;
    fp_node(&fp, a);
    fp.buf = &bb;
    fp.declared_count = 0;      /* b declares its own, from the start */
    fp_node(&fp, b);
    equal = !fp.opaque && strcmp(ba.data, bb.data) == 0;
    pfree(ba.data);
    pfree(bb.data);
    return equal;
}

/*
 * Compute the structural fingerprint of a parsed AST.
 * Returns the fingerprint string (palloc'd) and populates
 * orig_names[] with the original variable names in declaration order.
 */
static char *
cypher_compute_fingerprint(CypherAstNode *ast, const char *query,
                           char **orig_names, int *orig_name_count)
{
    FingerprintCtx fp;
    StringInfoData buf;
    char *result;
    int i;

    initStringInfo(&buf);
    fp.buf = &buf;
    fp.count = 0;
    fp.declared_count = 0;
    fp.opaque = false;

    fp_node(&fp, ast);

    /* An opaque statement (fp_node) shares a plan only with its own text. */
    result = fp.opaque ? psprintf("TEXT:%s", query) : pstrdup(buf.data);
    pfree(buf.data);

    /* Copy original names out */
    *orig_name_count = fp.count;
    for (i = 0; i < fp.count && i < MAX_FINGERPRINT_VARS; i++)
        orig_names[i] = fp.names[i];  /* already pstrdup'd */

    /* Free canonical names (not needed outside) */
    for (i = 0; i < fp.count; i++)
        pfree(fp.canonical[i]);

    return result;
}

/* ============================================================================
 * Variable Table and Column Name Remapping
 *
 * When a structural cache hit occurs, the cached entry was planned with
 * different variable names.  The var table is remapped by matching
 * positional indices: cached orig_names[i] → new orig_names[i].
 * ============================================================================ */

/*
 * Build a remapped var table for a structural cache hit.
 * cached_entry: the cache entry with the original plan
 * new_names/new_count: the variable names from the current query
 * Returns a palloc'd CypherVarTable in CurrentMemoryContext.
 */
static CypherVarTable *
cypher_remap_var_table(CypherPlanCacheEntry *cached_entry,
                       char **new_names, int new_count)
{
    CypherVarTable *remapped = palloc0(sizeof(CypherVarTable));
    CypherVarTable *src = &cached_entry->vars;
    int i, j;

    remapped->count = src->count;
    remapped->capacity = src->count;
    remapped->entries = palloc(src->count * sizeof(CypherVarEntry));

    for (i = 0; i < src->count; i++)
    {
        const char *old_name = src->entries[i].name;
        const char *new_name = old_name;  /* default: keep original */

        /* Find this name's position in cached orig_names */
        for (j = 0; j < cached_entry->orig_name_count; j++)
        {
            if (strcmp(old_name, cached_entry->orig_names[j]) == 0)
            {
                if (j < new_count)
                    new_name = new_names[j];
                break;
            }
        }

        remapped->entries[i].name = pstrdup(new_name);
        remapped->entries[i].name_len = (int) strlen(new_name);
        remapped->entries[i].kind = src->entries[i].kind;
        remapped->entries[i].slot = src->entries[i].slot;
        remapped->entries[i].scalar_is_literal =
            src->entries[i].scalar_is_literal;
        remapped->entries[i].scalar_is_list_or_map =
            src->entries[i].scalar_is_list_or_map;
    }
    cypher_var_table_restamp(remapped);

    return remapped;
}

/*
 * The node whose items name a statement's result columns: the final
 * Project or Aggregate under ProduceResults, past what can sit above it
 * (Sort, Skip, Limit, Distinct, a procedure Call, a Union -- its first
 * part --, UseGraph).  NULL when there is none.  The row writer
 * (row_collect_columns) and a plan-cache hit's column names
 * (cypher_build_column_overrides) find it the same way.
 */
static CypherPlanNode *
result_column_node(CypherPlanNode *plan)
{
    CypherPlanNode *child;

    if (plan == NULL || plan->tag != CYP_PLAN_PRODUCE_RESULTS)
        return NULL;
    child = plan->child;
    while (child != NULL &&
           child->tag != CYP_PLAN_PROJECT &&
           child->tag != CYP_PLAN_AGGREGATE)
    {
        if (child->tag == CYP_PLAN_SORT ||
            child->tag == CYP_PLAN_SKIP ||
            child->tag == CYP_PLAN_LIMIT ||
            child->tag == CYP_PLAN_DISTINCT ||
            child->tag == CYP_PLAN_CALL ||
            child->tag == CYP_PLAN_UNION ||
            child->tag == CYP_PLAN_USE_GRAPH)
            child = child->child;
        else
            return NULL;
    }
    return child;
}

/*
 * A structural plan-cache hit runs another statement's plan, whose items
 * carry that statement's column names.  The columns are this statement's:
 * named from its own tree (cypher_statement_columns, the planner's naming,
 * in the order the plan's final Project or Aggregate writes them), never
 * by renaming the cached names -- an alias is no variable, and an
 * expression's text holds its variables anywhere.  RETURN * answers its
 * variables, each the cached one's counterpart in this statement
 * (cypher_remap_var_table), indexed by slot.  NULL (count 0) when the
 * statement's shape does not match the plan's; the cached names stand.
 */
static char **
cypher_build_column_overrides(CypherPlanNode *plan,
                              CypherPlanCacheEntry *cached_entry,
                              CypherAstNode *ast,
                              char **new_names, int new_count,
                              int *out_count)
{
    CypherPlanNode *top = result_column_node(plan);
    char      **names;
    int         n = 0;
    int         want;
    int         i;

    *out_count = 0;
    if (top == NULL)
        return NULL;

    if (top->tag == CYP_PLAN_PROJECT &&
        ((CypherPlanProject *) top)->return_star)
    {
        CypherVarTable *remapped =
            cypher_remap_var_table(cached_entry, new_names, new_count);

        names = palloc(Max(remapped->count, 1) * sizeof(char *));
        for (i = 0; i < remapped->count; i++)
            names[i] = remapped->entries[i].name;
        *out_count = remapped->count;
        return names;
    }

    if (top->tag == CYP_PLAN_PROJECT)
    {
        names = cypher_statement_columns(ast, false, &n);
        want = ((CypherPlanProject *) top)->item_count;
    }
    else
    {
        CypherPlanAggregate *agg = (CypherPlanAggregate *) top;

        names = cypher_statement_columns(ast, true, &n);
        want = agg->group_count + agg->agg_count;
    }
    if (names == NULL || n != want)
        return NULL;
    *out_count = n;
    return names;
}

/*
 * Deep-copy a CypherVarTable into a target memory context.
 */
static void
cypher_copy_var_table(CypherVarTable *dst, CypherVarTable *src,
                      MemoryContext target_ctx)
{
    MemoryContext old_ctx = MemoryContextSwitchTo(target_ctx);
    int i;

    dst->count = src->count;
    dst->capacity = src->count;
    dst->entries = palloc(src->count * sizeof(CypherVarEntry));

    for (i = 0; i < src->count; i++)
    {
        dst->entries[i].name = pstrdup(src->entries[i].name);
        dst->entries[i].name_len = src->entries[i].name_len;
        dst->entries[i].kind = src->entries[i].kind;
        dst->entries[i].slot = src->entries[i].slot;
        dst->entries[i].scalar_is_literal = src->entries[i].scalar_is_literal;
        dst->entries[i].scalar_is_list_or_map =
            src->entries[i].scalar_is_list_or_map;
    }
    cypher_var_table_restamp(dst);

    MemoryContextSwitchTo(old_ctx);
}

/*
 * Look up a query in the plan cache.
 * Returns the cache entry if found, NULL otherwise.
 */
static CypherPlanCacheEntry *
cypher_cache_lookup(const char *query, int query_len pg_attribute_unused(), uint32 hash,
                    uint64 scope_fp, const char *scope_key)
{
    int i;

    if (cypher_plan_cache == NULL || plexaridb_cypher_plan_cache_size <= 0)
        return NULL;

    for (i = 0; i < cypher_plan_cache_count; i++)
    {
        if (cypher_plan_cache[i].query_text != NULL &&
            cypher_plan_cache[i].hash == hash &&
            cypher_plan_cache[i].scope_fp == scope_fp &&
            strcmp(cypher_plan_cache[i].query_text, query) == 0 &&
            cypher_plan_cache[i].scope_text != NULL &&
            strcmp(cypher_plan_cache[i].scope_text, scope_key) == 0)
        {
            /* Reject entries built against an older API version.
             * Checked before schema_gen so a code-level change that
             * also accidentally invalidates schemas attributes its
             * eviction to the right counter. */
            if (cypher_plan_cache[i].api_version !=
                CYPHER_PLAN_CACHE_API_VERSION)
            {
                cypher_cache_api_evictions++;
                return NULL;
            }
            /* Reject stale entries from prior schema generation */
            if (cypher_plan_cache[i].schema_gen != cypher_schema_generation)
            {
                cypher_cache_stale_evictions++;
                return NULL;
            }
            /* Reject plans built under different planner GUCs */
            if (cypher_plan_cache[i].plan_guc_mask != cypher_plan_guc_mask())
            {
                cypher_cache_stale_evictions++;
                return NULL;
            }
            cypher_plan_cache[i].use_count = ++cypher_cache_clock;
            cypher_plan_cache[i].hit_count++;
            return &cypher_plan_cache[i];
        }
    }

    return NULL;
}

/*
 * Look up a query by structural fingerprint (secondary key).
 * Returns the cache entry if found, NULL otherwise.
 */
static CypherPlanCacheEntry *
cypher_cache_lookup_structural(const char *fp_text, uint32 fp_hash, uint64 scope_fp,
                               const char *scope_key)
{
    int i;

    if (cypher_plan_cache == NULL || plexaridb_cypher_plan_cache_size <= 0)
        return NULL;

    for (i = 0; i < cypher_plan_cache_count; i++)
    {
        if (cypher_plan_cache[i].fp_hash == fp_hash &&
            cypher_plan_cache[i].scope_fp == scope_fp &&
            cypher_plan_cache[i].fp_text != NULL &&
            strcmp(cypher_plan_cache[i].fp_text, fp_text) == 0 &&
            cypher_plan_cache[i].scope_text != NULL &&
            strcmp(cypher_plan_cache[i].scope_text, scope_key) == 0)
        {
            /* API version mismatch — see primary lookup. */
            if (cypher_plan_cache[i].api_version !=
                CYPHER_PLAN_CACHE_API_VERSION)
            {
                cypher_cache_api_evictions++;
                return NULL;
            }
            /* Reject stale entries from prior schema generation */
            if (cypher_plan_cache[i].schema_gen != cypher_schema_generation)
            {
                cypher_cache_stale_evictions++;
                return NULL;
            }
            /* Reject plans built under different planner GUCs */
            if (cypher_plan_cache[i].plan_guc_mask != cypher_plan_guc_mask())
            {
                cypher_cache_stale_evictions++;
                return NULL;
            }
            cypher_plan_cache[i].use_count = ++cypher_cache_clock;
            cypher_plan_cache[i].hit_count++;
            return &cypher_plan_cache[i];
        }
    }

    return NULL;
}

/*
 * Free a cache entry's resources and subtract from total memory.
 */
static void
cypher_cache_free_entry(CypherPlanCacheEntry *entry)
{
    int k;

    cypher_cache_total_mem -= entry->mem_bytes;
    if (entry->plan_ctx)
        MemoryContextDelete(entry->plan_ctx);
    if (entry->query_text)
        pfree(entry->query_text);
    if (entry->fp_text)
        pfree(entry->fp_text);
    if (entry->scope_text)
        pfree(entry->scope_text);
    for (k = 0; k < entry->orig_name_count; k++)
        pfree(entry->orig_names[k]);
    memset(entry, 0, sizeof(CypherPlanCacheEntry));
}

/*
 * Find and evict the LRU entry.  Returns the freed slot index,
 * or -1 if cache is empty.
 */
static int
cypher_cache_evict_lru(void)
{
    int lru_slot = -1;
    uint64 min_use = 0;
    int i;

    if (cypher_plan_cache_count <= 0)
        return -1;

    /* Pick the LRU among occupied slots, excluding entries touched by the
     * current in-flight execution (use_count >= watermark): a nested
     * pdb_cypher must never free or overwrite a plan the outer execution
     * still points into.  Freed slots become holes (query_text == NULL);
     * compaction is deliberately absent — moving entries would also
     * invalidate live pointers. */
    for (i = 0; i < cypher_plan_cache_count; i++)
    {
        if (cypher_plan_cache[i].query_text == NULL)
            continue;
        if (cypher_exec_depth > 0 &&
            cypher_plan_cache[i].use_count >= cypher_outer_exec_clock)
            continue;
        if (lru_slot < 0 || cypher_plan_cache[i].use_count < min_use)
        {
            min_use = cypher_plan_cache[i].use_count;
            lru_slot = i;
        }
    }

    if (lru_slot < 0)
        return -1;  /* every entry is protected — caller skips caching */

    cypher_cache_free_entry(&cypher_plan_cache[lru_slot]);
    cypher_cache_lru_evictions++;  /* Track capacity evictions */

    return lru_slot;
}

/*
 * Store a new entry in the plan cache.
 * Evicts LRU entries if count or memory limits are exceeded.
 */
static void
cypher_cache_store(const char *query, int query_len pg_attribute_unused(), uint32 hash,
                   uint64 scope_fp, const char *scope_key, MemoryContext plan_ctx, CypherPlanNode *plan,
                   CypherVarTable *vars, bool has_projection)
{
    CypherPlanCacheEntry *entry;
    int target_slot;
    Size new_entry_mem;

    if (plexaridb_cypher_plan_cache_size <= 0)
        return;

    /* Initialize cache on first use */
    if (cypher_plan_cache == NULL)
    {
        MemoryContext old_ctx = MemoryContextSwitchTo(TopMemoryContext);

        cypher_plan_cache_capacity = plexaridb_cypher_plan_cache_size;
        cypher_plan_cache = palloc0(cypher_plan_cache_capacity *
                                    sizeof(CypherPlanCacheEntry));
        cypher_plan_cache_count = 0;
        cypher_cache_total_mem = 0;

        MemoryContextSwitchTo(old_ctx);
    }

    /* Measure memory of the new plan context */
    new_entry_mem = MemoryContextMemAllocated(plan_ctx, true);

    /* Evict LRU entries while over memory limit.
     * Check memory BEFORE checking count, so large plans don't crowd out
     * small ones when near the memory ceiling. */
    if (plexaridb_cypher_plan_cache_max_mem_kb > 0)
    {
        Size limit_bytes = (Size) plexaridb_cypher_plan_cache_max_mem_kb * 1024;

        while (cypher_plan_cache_count > 0 &&
               cypher_cache_total_mem + new_entry_mem > limit_bytes)
        {
            if (cypher_cache_evict_lru() < 0)
                break;  /* all remaining entries protected */
        }
    }

    /* Find slot: reuse a hole, take a fresh slot, or evict the LRU. */
    target_slot = -1;
    {
        int hi;
        for (hi = 0; hi < cypher_plan_cache_count; hi++)
        {
            if (cypher_plan_cache[hi].query_text == NULL)
            {
                target_slot = hi;
                break;
            }
        }
    }
    if (target_slot < 0)
    {
        if (cypher_plan_cache_count < cypher_plan_cache_capacity)
            target_slot = cypher_plan_cache_count++;
        else
            target_slot = cypher_cache_evict_lru();
    }
    if (target_slot < 0)
    {
        /* Cache full and every entry belongs to the in-flight execution.
         * Don't cache this plan; it stays valid in its own context for
         * the caller's execution and is freed with the caller's context
         * (same lifecycle as cache-size 0). */
        return;
    }

    /* Populate the entry */
    entry = &cypher_plan_cache[target_slot];
    entry->hash = hash;
    entry->fp_hash = 0;
    entry->fp_text = NULL;
    entry->orig_name_count = 0;
    entry->plan_ctx = plan_ctx;
    entry->plan = plan;
    entry->has_projection = has_projection;
    entry->use_count = ++cypher_cache_clock;
    entry->hit_count = 0;
    entry->schema_gen = cypher_schema_generation;
    entry->plan_guc_mask = cypher_plan_guc_mask();
    entry->api_version = CYPHER_PLAN_CACHE_API_VERSION;
    entry->scope_fp = scope_fp;
    entry->mem_bytes = new_entry_mem;
    /* lit_params attached separately via cypher_cache_set_lit_params */
    entry->lit_params = (Datum) 0;
    entry->lit_params_null = true;
    cypher_cache_total_mem += new_entry_mem;

    /* Copy query text and var table into TopMemoryContext */
    {
        MemoryContext old_ctx = MemoryContextSwitchTo(TopMemoryContext);
        entry->query_text = pstrdup(query);
        entry->scope_text = pstrdup(scope_key);
        MemoryContextSwitchTo(old_ctx);
    }

    cypher_copy_var_table(&entry->vars, vars, plan_ctx);

    /* The cache owns the plan from here: its context outlives the call.
     * Last, after every allocation above that can fail: an entry left
     * half made holds a context the call still frees. */
    MemoryContextSetParent(plan_ctx, TopMemoryContext);
}

/*
 * Attach structural fingerprint data to the most recently stored cache entry.
 * Called after cypher_cache_store + cypher_cache_lookup to enrich the entry.
 */
static void
cypher_cache_set_fingerprint(CypherPlanCacheEntry *entry,
                             const char *fp_text, uint32 fp_hash,
                             char **orig_names, int orig_name_count)
{
    MemoryContext old_ctx = MemoryContextSwitchTo(TopMemoryContext);
    int i;

    entry->fp_hash = fp_hash;
    entry->fp_text = pstrdup(fp_text);
    entry->orig_name_count = orig_name_count < MAX_FINGERPRINT_VARS
                             ? orig_name_count : MAX_FINGERPRINT_VARS;
    for (i = 0; i < entry->orig_name_count; i++)
        entry->orig_names[i] = pstrdup(orig_names[i]);

    MemoryContextSwitchTo(old_ctx);
}

/*
 * Stash the normalized-literal bindings (`{_pdb_lit_0: v0, ...}` and
 * nothing else) in the cache entry.  A primary text-cache hit skips
 * the parse, so the walker never runs there; the entry's plan still
 * references the `$_pdb_lit_N` names, and the hit takes their values
 * from this snapshot (the literals are identical because the text is)
 * and merges the caller's own parameters over it.
 *
 * The snapshot holds only the literal bindings, never the originating
 * call's user parameters, so a later caller of the same text with
 * different parameters binds its own.  Storing it unconditionally is
 * what keeps a text hit executable: an entry whose plan needs the
 * bindings but carries no snapshot fails every later run of the text
 * in the session with "$_pdb_lit_0 not found in params".
 *
 * The JSONB datum is copied into TopMemoryContext so it survives the
 * per-call transaction.  Caller passes (Datum)0 + null=true when the
 * plan has no normalized literals.
 */
static void
cypher_cache_set_lit_params(CypherPlanCacheEntry *entry,
                             Datum lit_params, bool lit_params_null)
{
    if (lit_params_null || DatumGetPointer(lit_params) == NULL)
    {
        entry->lit_params = (Datum) 0;
        entry->lit_params_null = true;
        return;
    }
    {
        MemoryContext old_ctx = MemoryContextSwitchTo(TopMemoryContext);
        Jsonb *src = DatumGetJsonbP(lit_params);
        Jsonb *cp  = (Jsonb *) palloc(VARSIZE(src));
        memcpy(cp, src, VARSIZE(src));
        entry->lit_params = PointerGetDatum(cp);
        entry->lit_params_null = false;
        MemoryContextSwitchTo(old_ctx);
    }
}

/* ============================================================================
 * Plan Inspection: detect if plan has a projection (RETURN clause)
 *
 * Write-only queries (CREATE, DELETE, SET etc. without RETURN) should not
 * emit rows. This helper walks down the plan tree to check for Project or
 * Aggregate nodes inside the ProduceResults wrapper.
 * ============================================================================ */

static bool
plan_has_projection(CypherPlanNode *plan)
{
    CypherPlanNode *child;

    if (plan == NULL)
        return false;

    if (plan->tag == CYP_PLAN_PROJECT || plan->tag == CYP_PLAN_AGGREGATE)
        return true;

    /* A statement that ends in FINISH projects nothing out */
    if (plan->tag == CYP_PLAN_PRODUCE_RESULTS &&
        ((CypherPlanProduceResults *) plan)->finish)
        return false;

    /* Walk through ProduceResults, Sort, Skip, Limit, Distinct wrappers */
    child = plan;
    if (child->tag == CYP_PLAN_PRODUCE_RESULTS)
        child = child->child;

    while (child != NULL)
    {
        if (child->tag == CYP_PLAN_PROJECT || child->tag == CYP_PLAN_AGGREGATE)
            return true;
        if (child->tag == CYP_PLAN_SORT ||
            child->tag == CYP_PLAN_SKIP ||
            child->tag == CYP_PLAN_LIMIT ||
            child->tag == CYP_PLAN_DISTINCT ||
            child->tag == CYP_PLAN_CALL ||
            child->tag == CYP_PLAN_USE_GRAPH)
        {
            child = child->child;
        }
        else if (child->tag == CYP_PLAN_UNION)
        {
            /* UNION has projection in each branch — check left child */
            child = child->child;
        }
        else
            break;
    }

    return false;
}

/* ============================================================================
 * Result Row to JSONB Conversion
 *
 * Converts a CypherExecRow into a single JSONB object for output.
 * The keys come from the RETURN clause aliases (or column positions).
 * ============================================================================ */

/*
 * Drop-in replacement contract: rows must round-trip through Bolt with the
 * caller's RETURN column order intact. Postgres JSONB sorts keys by
 * length-then-lex on serialize, which collapses the caller's ordering. To
 * recover it, one synthetic "" key is (optionally) injected whose value is
 * a JSONB array of column names in caller order. The empty key has length 0,
 * so JSONB always serializes it before any real key — the Bolt server
 * peels it off the front, uses it to recover ordering, and strips it from
 * the RECORD it sends to the client. Other callers (SQL, REST)
 * leave the flag false and see no behavior change.
 *
 * Backend-local flag (Postgres backends are single-threaded). Set by
 * pdb_cypher_bolt() entry, cleared on exit. row_to_jsonb reads it.
 */
bool cypher_emit_order_array = false;

#define COL_ORDER_MAX 256

/* One output column: its name and the slot its value is read from.  buf
 * holds a synthesised col_N name. */
typedef struct RowCol
{
    const char *name;
    int         slot;
    char        buf[32];
} RowCol;

/* Collect the row's output columns in projection order: names from the
 * Project or Aggregate node under ProduceResults (through Sort / Skip /
 * Limit / Distinct / Call / Union / UseGraph), a structural-cache
 * override or col_N for an unaliased item, slot indices as the fallback;
 * slots resolved as the writers read them (the partitioned aggregate
 * layout, an aggregate alias that shadows a variable).  Returns the
 * count, at most cap. */
static int
row_collect_columns(CypherExecRow *row, CypherPlanNode *plan,
                    CypherVarTable *vars, char **col_overrides,
                    int col_override_count, RowCol *cols, int cap)
{
    int n = 0;

    {
        CypherPlanNode *child = result_column_node(plan);

        if (child && child->tag == CYP_PLAN_PROJECT)
        {
            CypherPlanProject *proj = (CypherPlanProject *) child;
            int i;

            if (proj->return_star)
            {
                /* RETURN * -- variable names, skipping the planner's
                 * synthetic _anon_ variables (trail tracking, Expand
                 * source bookkeeping), which must not reach the caller. */
                for (i = 0; i < vars->count && i < row->slot_count && n < cap; i++)
                {
                    const char *name = vars->entries[i].name;
                    bool        hidden = false;
                    int         h;

                    if (name != NULL && strncmp(name, "_anon_", 6) == 0)
                        continue;

                    /* Nor the variables out of scope at the RETURN *:
                     * dropped by a WITH, or local to an expression. */
                    for (h = 0; h < proj->star_hidden_count; h++)
                        if (proj->star_hidden_slots[h] == i)
                            hidden = true;
                    if (hidden)
                        continue;
                    /* a plan-cache hit's own name for the variable */
                    cols[n].name = (col_overrides && i < col_override_count &&
                                    col_overrides[i] != NULL)
                        ? col_overrides[i] : name;
                    cols[n].slot = i;
                    n++;
                }
                /* Neo4j lists the star's columns by name, as RETURN *, x
                 * already does (the analyzer sorts those). */
                for (i = 1; i < n; i++)
                {
                    RowCol      c = cols[i];
                    int         k = i - 1;

                    while (k >= 0 && strcmp(cols[k].name, c.name) > 0)
                    {
                        cols[k + 1] = cols[k];
                        k--;
                    }
                    cols[k + 1] = c;
                }
                return n;
            }

            for (i = 0; i < proj->item_count && i < row->slot_count && n < cap; i++)
            {
                /* A column override (structural cache hit) wins, then the
                 * alias, then col_N. */
                if (col_overrides && i < col_override_count &&
                    col_overrides[i] != NULL)
                    cols[n].name = col_overrides[i];
                else if (proj->items[i].alias)
                    cols[n].name = proj->items[i].alias;
                else
                {
                    snprintf(cols[n].buf, sizeof(cols[n].buf), "col_%d", i + 1);
                    cols[n].name = cols[n].buf;
                }
                cols[n].slot = i;
                n++;
            }
            return n;
        }

        if (child && child->tag == CYP_PLAN_AGGREGATE)
        {
            CypherPlanAggregate *agg = (CypherPlanAggregate *) child;
            int i;
            /* The partitioned-row layout (agg_output_base > 0) keeps the
             * output values in the upper range, clear of var-table
             * slots; without it the values sit in the sequential range
             * from 0. */
            int col_idx = (row->agg_output_count > 0)
                ? row->agg_output_base : 0;

            for (i = 0; i < agg->group_count && col_idx < row->slot_count && n < cap; i++, col_idx++)
            {
                /* A column override (structural cache hit) wins, by
                 * output position, then the alias, then col_N. */
                if (col_overrides && n < col_override_count &&
                    col_overrides[n] != NULL)
                    cols[n].name = col_overrides[n];
                else if (agg->group_keys[i].alias)
                    cols[n].name = agg->group_keys[i].alias;
                else
                {
                    /* col_N by output position (1-indexed), not raw slot,
                     * so the partitioned layout does not change names. */
                    snprintf(cols[n].buf, sizeof(cols[n].buf), "col_%d", i + 1);
                    cols[n].name = cols[n].buf;
                }
                cols[n].slot = col_idx;
                n++;
            }

            for (i = 0; i < agg->agg_count && col_idx < row->slot_count && n < cap; i++, col_idx++)
            {
                int read_slot = col_idx;

                if (col_overrides && n < col_override_count &&
                    col_overrides[n] != NULL)
                    cols[n].name = col_overrides[n];
                else if (agg->agg_items[i].alias)
                    cols[n].name = agg->agg_items[i].alias;
                else
                {
                    snprintf(cols[n].buf, sizeof(cols[n].buf), "col_%d",
                             agg->group_count + i + 1);
                    cols[n].name = cols[n].buf;
                }

                /* An aggregate alias that shadows a variable was written
                 * to the variable's slot (the sequential slot would
                 * collide with a sibling): read it from there when set. */
                if (row->agg_output_count == 0 &&
                    agg->agg_items[i].alias && vars)
                {
                    int vs = cypher_var_table_lookup(vars,
                        agg->agg_items[i].alias);
                    if (vs >= 0 && vs < row->slot_count &&
                        !row->nulls[vs] &&
                        DatumGetPointer(row->values[vs]) != NULL)
                        read_slot = vs;
                }
                cols[n].slot = read_slot;
                n++;
            }
            return n;
        }
    }

    /* Fallback: slot indices as names */
    {
        int i;

        for (i = 0; i < row->slot_count && n < cap; i++)
        {
            snprintf(cols[n].buf, sizeof(cols[n].buf), "col_%d", i + 1);
            cols[n].name = cols[n].buf;
            cols[n].slot = i;
            n++;
        }
    }
    return n;
}

/* The general arm: every column pushed through a parse state (a
 * container value re-tokenised in full), the Bolt order array under the
 * empty key when requested, then serialised. */
static Datum
row_write_general(const RowCol *cols, int n, CypherExecRow *row)
{
    JsonbParseState *state = NULL;
    JsonbValue *result;
    JsonbValue  kv;
    int         i;

    pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);
    for (i = 0; i < n; i++)
    {
        int slot = cols[i].slot;

        kv.type = jbvString;
        kv.val.string.val = (char *) cols[i].name;
        kv.val.string.len = strlen(cols[i].name);
        pushJsonbValue(&state, WJB_KEY, &kv);

        if (row->nulls[slot] || DatumGetPointer(row->values[slot]) == NULL)
        {
            kv.type = jbvNull;
            pushJsonbValue(&state, WJB_VALUE, &kv);
        }
        else
        {
            Jsonb *val_jb = DatumGetJsonbP(row->values[slot]);
            JsonbValue scalar;

            if (JsonContainerIsScalar(&val_jb->root))
            {
                JsonbExtractScalar(&val_jb->root, &scalar);
                pushJsonbValue(&state, WJB_VALUE, &scalar);
            }
            else
            {
                JsonbValue bval;
                bval.type = jbvBinary;
                bval.val.binary.data = &val_jb->root;
                bval.val.binary.len = VARSIZE(val_jb) - VARHDRSZ;
                pushJsonbValue(&state, WJB_VALUE, &bval);
            }
        }
    }
    if (cypher_emit_order_array && n > 0)
    {
        JsonbValue ekv;

        ekv.type = jbvString;
        ekv.val.string.val = "";
        ekv.val.string.len = 0;
        pushJsonbValue(&state, WJB_KEY, &ekv);
        pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);
        for (i = 0; i < n && i < COL_ORDER_MAX; i++)
        {
            ekv.type = jbvString;
            ekv.val.string.val = (char *) cols[i].name;
            ekv.val.string.len = strlen(cols[i].name);
            pushJsonbValue(&state, WJB_ELEM, &ekv);
        }
        pushJsonbValue(&state, WJB_END_ARRAY, NULL);
    }
    result = pushJsonbValue(&state, WJB_END_OBJECT, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* The direct arm: the columns as pairs in JSONB key order -- a scalar
 * value extracted, a container value copied as bytes -- and the object
 * written in place.  Declines (returns 0, *declined set) on a duplicate
 * or empty column name, where the general arm's uniqueify decides. */
static Datum
row_write_direct(const RowCol *cols, int n, CypherExecRow *row, bool *declined)
{
    JsonbDirectPair stack_pairs[32];
    JsonbDirectPair *pairs = stack_pairs;
    const char *ord_stack[32];
    int         ordlen_stack[32];
    const char **ord_names = ord_stack;
    int        *ord_lens = ordlen_stack;
    int         np = 0;
    int         i;
    bool        order = (cypher_emit_order_array && n > 0);
    Jsonb      *res;

    if (n + 1 > (int) lengthof(stack_pairs))
    {
        pairs = palloc((Size) (n + 1) * sizeof(JsonbDirectPair));
        ord_names = palloc((Size) n * sizeof(char *));
        ord_lens = palloc((Size) n * sizeof(int));
    }
    for (i = 0; i < n; i++)
    {
        JsonbDirectPair p;
        int slot = cols[i].slot;
        int j;

        p.key = cols[i].name;
        p.klen = (int) strlen(cols[i].name);
        if (p.klen == 0)
            goto decline;
        if (row->nulls[slot] || DatumGetPointer(row->values[slot]) == NULL)
            p.val.type = jbvNull;
        else
        {
            Jsonb *val_jb = DatumGetJsonbP(row->values[slot]);

            if (JsonContainerIsScalar(&val_jb->root))
                JsonbExtractScalar(&val_jb->root, &p.val);
            else
            {
                p.val.type = jbvBinary;
                p.val.val.binary.data = &val_jb->root;
                p.val.val.binary.len = VARSIZE(val_jb) - VARHDRSZ;
            }
        }
        /* insertion into key order; the lists are short */
        for (j = np; j > 0; j--)
        {
            int c = pdb_jsonb_key_cmp(pairs[j - 1].key, pairs[j - 1].klen,
                                      p.key, p.klen);

            if (c == 0)
                goto decline;
            if (c < 0)
                break;
            pairs[j] = pairs[j - 1];
        }
        pairs[j] = p;
        np++;
        if (order && i < COL_ORDER_MAX)
        {
            ord_names[i] = cols[i].name;
            ord_lens[i] = p.klen;
        }
    }
    if (order)
    {
        /* the empty key sorts before every other */
        memmove(&pairs[1], &pairs[0], (Size) np * sizeof(JsonbDirectPair));
        pairs[0].key = "";
        pairs[0].klen = 0;
        pdb_jsonb_write_string_array(ord_names, ord_lens, Min(n, COL_ORDER_MAX),
                                     &pairs[0].val);
        np++;
    }
    res = pdb_jsonb_write_object(pairs, np, NULL);
    if (order)
        pfree(pairs[0].val.val.binary.data);
    if (pairs != stack_pairs)
    {
        pfree(pairs);
        pfree(ord_names);
        pfree(ord_lens);
    }
    return JsonbPGetDatum(res);

decline:
    if (pairs != stack_pairs)
    {
        pfree(pairs);
        pfree(ord_names);
        pfree(ord_lens);
    }
    *declined = true;
    return (Datum) 0;
}

/* A result row as one JSONB object {column: value, ...}: the direct
 * writer under plexaridb.row_jsonb_direct, the general builder
 * otherwise or when the direct arm declines; verify mode builds both and
 * compares the bytes.  The Bolt entry point's order array rides along
 * on both arms. */
static Datum
row_to_jsonb(CypherExecRow *row, CypherPlanNode *plan, CypherVarTable *vars,
             char **col_overrides, int col_override_count)
{
    RowCol      stack_cols[32];
    RowCol     *cols = stack_cols;
    int         cap = row->slot_count > 0 ? row->slot_count : 1;
    int         n;
    Datum       d;

    if (vars && vars->count > cap)
        cap = vars->count;
    if (cap > (int) lengthof(stack_cols))
        cols = palloc((Size) cap * sizeof(RowCol));
    n = row_collect_columns(row, plan, vars, col_overrides, col_override_count,
                            cols, cap);
    if (plexaridb_row_jsonb_direct)
    {
        bool declined = false;

        d = row_write_direct(cols, n, row, &declined);
        if (!declined)
        {
            if (plexaridb_jsonb_direct_verify)
            {
                Datum g = row_write_general(cols, n, row);

                pdb_jsonb_direct_verify("result row (columns)", n,
                                        DatumGetJsonbP(g), DatumGetJsonbP(d));
            }
            if (cols != stack_cols)
                pfree(cols);
            return d;
        }
    }
    d = row_write_general(cols, n, row);
    if (cols != stack_cols)
        pfree(cols);
    return d;
}

/*
 * Whether a statement whose top plan node is this one returns, as its
 * rows, the result rows that node's executor built.  A database command
 * (schema, catalog, administration) and a CALL answer with the rows their
 * executor made, unprojected; any other plan without a projection is a
 * write whose result rows carry no answer, and returns its counters
 * instead.  Every command tag is named here: a command left out builds its
 * row and then loses it (scripts/check-command-results.sh).
 */
static bool
cypher_command_returns_rows(CypherPlanTag tag)
{
    switch (tag)
    {
        case CYP_PLAN_CREATE_CONSTRAINT:
        case CYP_PLAN_DROP_CONSTRAINT:
        case CYP_PLAN_SHOW_CONSTRAINTS:
        case CYP_PLAN_SHOW_TRANSACTIONS:
        case CYP_PLAN_TERMINATE_TRANSACTIONS:
        case CYP_PLAN_CREATE_INDEX:
        case CYP_PLAN_DROP_INDEX:
        case CYP_PLAN_SHOW_INDEXES:
        case CYP_PLAN_SHOW_FUNCTIONS:
        case CYP_PLAN_SHOW_PROCEDURES:
        case CYP_PLAN_SHOW_SETTINGS:
        case CYP_PLAN_CREATE_DATABASE:
        case CYP_PLAN_DROP_DATABASE:
        case CYP_PLAN_SHOW_DATABASES:
        case CYP_PLAN_CREATE_PROCEDURE:
        case CYP_PLAN_DROP_PROCEDURE:
        case CYP_PLAN_ANALYZE_GRAPH:
        case CYP_PLAN_CALL:
            return true;
        default:
            return false;
    }
}

/* ============================================================================
 * pdb_cypher(query TEXT [, params JSONB]) RETURNS SETOF JSONB
 * ============================================================================ */

static Datum pdb_cypher_guts(PG_FUNCTION_ARGS);

/*
 * Refuse a statement that names a parameter the caller did not supply,
 * before anything runs -- once, at the entry, for every plan, cached or
 * not.  Further in, a missing parameter could pass silently: a pushed
 * predicate's emitter cannot raise for it, and a scan that matches
 * nothing never evaluates the Filter that would.  A parameter supplied as
 * null is supplied.  The names are the statement's own $tokens (the
 * literal rewrite's $_pdb_lit_N never appear in its text).  Neo4j refuses
 * the same way (ParameterMissing, "Expected parameter(s): a, b"), after a
 * syntax error; EXPLAIN runs nothing and is not refused.
 */
static void
cypher_require_params(const char *query, int query_len, Datum params,
                      bool params_null)
{
    CypherLexer lexer;
    StringInfoData missing;
    Jsonb      *pj = params_null ? NULL : DatumGetJsonbP(params);
    List       *named = NIL;
    int         n_missing = 0;

    if (memchr(query, '$', query_len) == NULL)
        return;
    initStringInfo(&missing);
    cypher_lexer_init(&lexer, query, query_len, CurrentMemoryContext);
    for (;;)
    {
        CypherToken tok = cypher_lexer_next(&lexer);
        JsonbValue  key;
        char       *name;

        if (tok.type == CYP_TOK_EOF || tok.type == CYP_TOK_ERROR)
            break;
        if (tok.type != CYP_TOK_PARAM || tok.length < 2)
            continue;
        name = pnstrdup(tok.start + 1, tok.length - 1);
        key.type = jbvString;
        key.val.string.val = name;
        key.val.string.len = tok.length - 1;
        if (pj != NULL && JsonContainerIsObject(&pj->root) &&
            findJsonbValueFromContainer(&pj->root, JB_FOBJECT, &key) != NULL)
            continue;
        /* each name once, in the order the statement names them */
        {
            ListCell   *lc;
            bool        seen = false;

            foreach(lc, named)
                if (strcmp((char *) lfirst(lc), name) == 0)
                    seen = true;
            if (seen)
                continue;
            named = lappend(named, name);
        }
        if (n_missing++ > 0)
            appendStringInfoString(&missing, ", ");
        appendStringInfoString(&missing, name);
    }
    if (n_missing > 0)
    {
        /* A statement that does not parse is a syntax error first.  The
         * entry parses it and raises that error: the plan cache holds
         * only texts that parsed, so such a text always reaches the
         * entry's own parse. */
        MemoryContext parse_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                                        "CypherParamCheck",
                                                        ALLOCSET_SMALL_SIZES);
        MemoryContext old_ctx = MemoryContextSwitchTo(parse_ctx);
        char       *error_msg = NULL;
        bool        parses = cypher_parse(query, query_len, parse_ctx,
                                          &error_msg) != NULL;

        MemoryContextSwitchTo(old_ctx);
        MemoryContextDelete(parse_ctx);
        if (!parses)
            return;
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_PARAMETER),
                 errmsg("ParameterMissing: Expected parameter(s): %s",
                        missing.data),
                 PDB_ERRDETAIL("PDB.ParameterMissing.MissingParameter")));
    }
    pfree(missing.data);
}

PG_FUNCTION_INFO_V1(pdb_cypher);

Datum
pdb_cypher(PG_FUNCTION_ARGS)
{
    Datum result;

    /* Track re-entrancy (nested pdb_cypher via SPI, e.g. CALL procedures
     * running dynamic Cypher).  The watermark protects every cache entry
     * the in-flight execution touches from nested eviction. */
    if (cypher_exec_depth == 0)
        cypher_outer_exec_clock = cypher_cache_clock + 1;
    cypher_exec_depth++;
    PG_TRY();
    {
        result = pdb_cypher_guts(fcinfo);
    }
    PG_CATCH();
    {
        cypher_exec_depth--;
        PG_RE_THROW();
    }
    PG_END_TRY();
    cypher_exec_depth--;
    return result;
}

static Datum
pdb_cypher_guts(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "query");
    ReturnSetInfo  *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc       tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext   per_query_ctx;
    MemoryContext   oldcontext;
    MemoryContext   exec_ctx;
    text           *query_text;
    char           *query;
    int             query_len;
    Datum           params_datum = (Datum) 0;
    bool            params_null = true;
    CypherPlanNode *plan;
    CypherVarTable *vars;
    CypherExecContext ectx;
    CypherResultSet *results;
    bool            need_spi_finish = false;
    int             spi_result;
    int             i;
    bool            has_proj;

    /* Cache lookup state */
    uint32          query_hash;
    uint64          scope_fp;       /* the hash of scope_key */
    char           *scope_key;      /* the session's scope (the cache keys on it) */
    CypherPlanCacheEntry *cached = NULL;
    bool            from_cache = false;

    /* Structural cache hit: column name overrides */
    char          **col_overrides = NULL;
    int             col_override_count = 0;

    /* Literal-to-parameter normalization bookkeeping.  Populated by
     * cypher_collect_normalize_literals before fingerprint; its values
     * are merged into the params JSONB at execution time. */
    CypherLitWalker lit_walker = {0};
    Datum           merged_params = (Datum) 0;
    bool            merged_params_null = true;

    /* EXPLAIN/PROFILE mode flags */
    bool            explain_mode = false;
    bool            profile_mode = false;

    /* Get arguments */
    query_text = PG_GETARG_TEXT_PP(0);
    query = text_to_cstring(query_text);
    query_len = strlen(query);

    if (PG_NARGS() >= 2 && !PG_ARGISNULL(1))
    {
        params_datum = PG_GETARG_DATUM(1);
        params_null = false;

        /* An empty params object ('{}') is semantically identical to NULL:
         * it binds no keys.  Normalize it to null so the lit-param snapshot
         * (cypher_cache_set_lit_params) is still cached.  The Bolt entry
         * point always passes '{}' for literal-only queries; without this,
         * the cached entry stores no `_pdb_lit_N` snapshot and every
         * subsequent text-cache hit fails with "$_pdb_lit_0 not found". */
        if (JsonContainerSize(&DatumGetJsonbP(params_datum)->root) == 0)
        {
            params_datum = (Datum) 0;
            params_null = true;
        }
    }

    /* Detect EXPLAIN or PROFILE prefix (case-insensitive) */
    {
        const char *p = query;

        /* Skip leading whitespace */
        while (*p && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r'))
            p++;

        if (pg_strncasecmp(p, "explain ", 8) == 0)
        {
            explain_mode = true;
            p += 8;
            /* Skip whitespace after EXPLAIN */
            while (*p && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r'))
                p++;
            /* Rebuild query without prefix */
            query_len = strlen(p);
            {
                char *stripped = pstrdup(p);
                pfree(query);
                query = stripped;
            }
        }
        else if (pg_strncasecmp(p, "profile ", 8) == 0)
        {
            profile_mode = true;
            p += 8;
            while (*p && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r'))
                p++;
            query_len = strlen(p);
            {
                char *stripped = pstrdup(p);
                pfree(query);
                query = stripped;
            }
        }
    }

    /* Every parameter the statement names is supplied, or nothing runs. */
    if (!explain_mode)
        cypher_require_params(query, query_len, params_datum, params_null);

    /* Setup return mode */
    rsinfo->returnMode = SFRM_Materialize;
    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(1);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "result", JSONBOID, -1, 0);
    rsinfo->setDesc = BlessTupleDesc(tupdesc);
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Check plan cache */
    query_hash = cypher_hash_query(query, query_len);
    scope_key = cypher_exec_scope_key(&scope_fp);
    cached = cypher_cache_lookup(query, query_len, query_hash, scope_fp, scope_key);

    if (cached != NULL)
    {
        /* Cache hit — reuse plan and vars */
        cypher_cache_hits++;
        plan = cached->plan;
        vars = &cached->vars;
        has_proj = cached->has_projection;
        from_cache = true;

        /* Create execution context (separate from cached plan context) */
        exec_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                         "CypherExecContext",
                                         ALLOCSET_DEFAULT_SIZES);
    }
    else
    {
        /* Cache miss — parse, try structural match, or plan from scratch */
        CypherAstNode  *ast;
        char           *error_msg;
        MemoryContext    plan_ctx;
        char            *fp_text = NULL;
        uint32           fp_hash = 0;
        char            *fp_orig_names[MAX_FINGERPRINT_VARS];
        int              fp_orig_name_count = 0;

        /*
         * Parse and plan in a context of this call's own.  The plan cache
         * makes it long-lived when it stores the plan
         * (cypher_cache_store); until then an error, a cancel or a plan
         * the cache declines frees it with the call's context.
         */
        plan_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                         "CypherPlanCache",
                                         ALLOCSET_DEFAULT_SIZES);

        oldcontext = MemoryContextSwitchTo(plan_ctx);

        /* Parse */
        error_msg = NULL;
        ast = cypher_parse(query, query_len, plan_ctx, &error_msg);
        if (ast == NULL)
        {
            char       *safe_error;
            const char *hint;

            /*
             * The parser built the message in plan_ctx.  Copy it into the
             * caller's context, after switching back, before plan_ctx is
             * deleted: a copy made while plan_ctx is current would be
             * freed with it.  The hint is a string constant.
             */
            MemoryContextSwitchTo(oldcontext);
            safe_error = error_msg ? pstrdup(error_msg) : NULL;
            hint = cypher_error_hint(query, safe_error);
            MemoryContextDelete(plan_ctx);
            pfree(query);
            ereport(ERROR,
                    (errcode(ERRCODE_SYNTAX_ERROR),
                     errmsg("Cypher parse error: %s",
                            safe_error ? safe_error : "unknown"),
                     hint ? errhint("%s", hint) : 0,
                     PDB_ERRDETAIL(PDB_ERR_PARSE_SYNTAX)));
        }

        /* Literal-to-parameter normalization.
         *
         * Walk the AST and replace eligible scalar literals (in pattern
         * property maps and var.prop OP literal predicates) with PARAM
         * nodes drawn from the reserved `_pdb_lit_N` namespace.  The
         * fingerprint downstream then matches across queries that
         * differ only in those literal values; the collected bindings
         * are merged into ctx->params at execution time so the existing
         * CYP_AST_PARAM evaluation path produces the right values.
         *
         * Walker runs in plan_ctx so any newly minted PARAM nodes share
         * the parsed AST's lifetime — important on the miss path where
         * the (mutated) AST and plan are cached together.
         *
         * Always collect literal values from eligible positions so that
         * cache hits against entries inserted under different GUC
         * settings still bind their `$_pdb_lit_N` parameters.  Only
         * mutate the AST (to produce a normalized fingerprint) when
         * the GUC is on. */
        cypher_collect_normalize_literals(ast,
                                          /* mutate */
                                          plexaridb_cypher_lit_normalize,
                                          &lit_walker);

        MemoryContextSwitchTo(oldcontext);

        /* Build the merged params JSONB now so it can be attached to
         * any new cache entry (so future primary-text cache hits can
         * skip walking). The walker's value_node pointers reference
         * AST nodes in plan_ctx — building here, before plan_ctx is
         * potentially deleted on a structural-cache-hit path. */
        if (lit_walker.count > 0 && !lit_walker.overflow)
        {
            bool    lit_null;
            Datum   lit = cypher_build_lit_params_jsonb(&lit_walker,
                                                        &lit_null);

            merged_params = cypher_merge_params(params_datum, params_null,
                                                lit, lit_null,
                                                &merged_params_null);
        }
        else
        {
            merged_params = params_datum;
            merged_params_null = params_null;
        }

        /* Compute structural fingerprint (after normalization, so the
         * `_pdb_lit_N` PARAM names appear instead of literal values). */
        fp_text = cypher_compute_fingerprint(ast, query, fp_orig_names,
                                             &fp_orig_name_count);
        fp_hash = cypher_hash_query(fp_text, strlen(fp_text));

        /* Try structural cache lookup */
        cached = cypher_cache_lookup_structural(fp_text, fp_hash, scope_fp, scope_key);
        if (cached != NULL)
        {
            /* Structural hit — reuse plan with remapped variable names */
            cypher_cache_hits++;
            if (lit_walker.count > 0)
                cypher_cache_template_hits++;
            plan = cached->plan;
            has_proj = cached->has_projection;
            from_cache = true;

            /* Create execution context */
            exec_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                             "CypherExecContext",
                                             ALLOCSET_DEFAULT_SIZES);

            /* Use the cached entry's var table as-is.
             * The plan was built with the cached variable names,
             * so the executor must look them up by original name.
             * Column name remapping happens via col_overrides below. */
            vars = &cached->vars;

            /* Build column name overrides for row_to_jsonb */
            {
                MemoryContext remap_ctx = MemoryContextSwitchTo(exec_ctx);
                col_overrides = cypher_build_column_overrides(
                    plan, cached, ast, fp_orig_names, fp_orig_name_count,
                    &col_override_count);
                MemoryContextSwitchTo(remap_ctx);
            }

            /* Free the parse context — the new AST is not needed */
            MemoryContextDelete(plan_ctx);

            /* Free fingerprint temporaries */
            {
                int fi;
                pfree(fp_text);
                for (fi = 0; fi < fp_orig_name_count; fi++)
                    pfree(fp_orig_names[fi]);
            }
        }
        else
        {
            /* Full cache miss — plan from scratch */
            cypher_cache_misses++;

            oldcontext = MemoryContextSwitchTo(plan_ctx);

            /* Plan (includes semantic analysis) */
            error_msg = NULL;
            plan = cypher_plan_query(ast, plan_ctx, &error_msg);
            if (plan == NULL)
            {
                char *plan_error;

                /* Copied into the caller's context before plan_ctx, which
                 * holds the planner's message, is deleted. */
                MemoryContextSwitchTo(oldcontext);
                plan_error = pstrdup(error_msg ? error_msg : "unknown");
                MemoryContextDelete(plan_ctx);
                pfree(query);
                {
                    int fi;
                    pfree(fp_text);
                    for (fi = 0; fi < fp_orig_name_count; fi++)
                        pfree(fp_orig_names[fi]);
                }
                ereport(ERROR,
                        (errcode(ERRCODE_SYNTAX_ERROR),
                         errmsg("Cypher plan error: %s", plan_error),
                         PDB_ERRDETAIL(PDB_ERR_PARSE_SYNTAX)));
            }

            /* A copy in the plan's context, not the planner's own table: a
             * subquery body is planned again for each outer row, which
             * starts that table over, and a plan the cache did not keep
             * runs on these variables to the end of the statement.  The
             * copy shares its names with that table; they are in the
             * plan's context too. */
            vars = cypher_plan_take_vars();
            has_proj = plan_has_projection(plan);

            MemoryContextSwitchTo(oldcontext);

            /* Store in cache */
            cypher_cache_store(query, query_len, query_hash, scope_fp, scope_key,
                               plan_ctx, plan, vars, has_proj);

            /* Look up cached entry to get the stable vars pointer */
            cached = cypher_cache_lookup(query, query_len, query_hash, scope_fp, scope_key);
            if (cached)
            {
                /* Don't count this housekeeping lookup as a hit the
                 * caller sees.  The lookup-by-text-key path always bumps
                 * hit_count (so pdb_cypher_template_stats matches the
                 * number of calls); undo the bump here since this lookup
                 * is a side-effect of the insert path. */
                if (cached->hit_count > 0)
                    cached->hit_count--;

                vars = &cached->vars;

                /* Attach fingerprint to cache entry */
                cypher_cache_set_fingerprint(cached, fp_text, fp_hash,
                                             fp_orig_names, fp_orig_name_count);

                /* Snapshot the literal bindings alone (not this call's
                 * user parameters) for future text-cache hits, which
                 * merge their own parameters over it. */
                {
                    Datum lit_only = (Datum) 0;
                    bool  lit_only_null = true;

                    if (lit_walker.count > 0 && !lit_walker.overflow)
                        lit_only = cypher_build_lit_params_jsonb(&lit_walker,
                                                                 &lit_only_null);
                    cypher_cache_set_lit_params(cached, lit_only,
                                                lit_only_null);
                }
            }

            /* Free fingerprint temporaries */
            {
                int fi;
                pfree(fp_text);
                for (fi = 0; fi < fp_orig_name_count; fi++)
                    pfree(fp_orig_names[fi]);
            }

            /* Create execution context */
            exec_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                             "CypherExecContext",
                                             ALLOCSET_DEFAULT_SIZES);
        }
    }

    /* EXPLAIN mode: return plan tree without execution */
    if (explain_mode)
    {
        StringInfoData  plan_buf;
        Datum           values[1];
        bool            nulls[1] = {false};
        JsonbParseState *jstate = NULL;
        JsonbValue     *jresult;
        JsonbValue      kv;

        initStringInfo(&plan_buf);
        appendStringInfo(&plan_buf, "Cypher Query Plan (cache: %s)\n",
                         from_cache ? "hit" : "miss");
        cypher_plan_print(plan, &plan_buf, 0);

        /* Build JSONB: {"plan": "<plan text>"} */
        pushJsonbValue(&jstate, WJB_BEGIN_OBJECT, NULL);
        kv.type = jbvString;
        kv.val.string.val = "plan";
        kv.val.string.len = 4;
        pushJsonbValue(&jstate, WJB_KEY, &kv);
        kv.type = jbvString;
        kv.val.string.val = plan_buf.data;
        kv.val.string.len = plan_buf.len;
        pushJsonbValue(&jstate, WJB_VALUE, &kv);
        jresult = pushJsonbValue(&jstate, WJB_END_OBJECT, NULL);

        values[0] = JsonbPGetDatum(JsonbValueToJsonb(jresult));

        tuplestore_putvalues(tupstore, rsinfo->setDesc, values, nulls);

        pfree(plan_buf.data);
        MemoryContextDelete(exec_ctx);
        pfree(query);
        PG_RETURN_VOID();
    }

    /* plexaridb.allowed_operations is enforced by cypher_exec_statement,
     * for every entry point. */

    oldcontext = MemoryContextSwitchTo(exec_ctx);

    /* Connect to SPI for data access */
    spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
    {
        need_spi_finish = true;
        /* No pdb_ensure_schema_path(): every entry point here is declared
         * with SET search_path = plexaridb, pg_catalog, pg_temp, and
         * re-pathing would add public to it for every query a superuser
         * runs (scripts/check-spi-search-path.sh). */
        /* Prevent nextval() errors in parallel workers */
        pdb_disable_parallel_for_nextval();
    }
    else if (spi_result != SPI_ERROR_CONNECT)
    {
        MemoryContextSwitchTo(oldcontext);
        MemoryContextDelete(exec_ctx);
        pfree(query);
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("SPI_connect failed: %d", spi_result)));
    }

    /* Apply per-query timeout if configured */
    if (plexaridb_cypher_query_timeout_ms > 0 && need_spi_finish)
    {
        char timeout_sql[64];
        snprintf(timeout_sql, sizeof(timeout_sql),
                 "SET LOCAL statement_timeout = %d",
                 plexaridb_cypher_query_timeout_ms);
        SPI_execute(timeout_sql, false, 0);
    }

    /* ANALYZE inside the statement, when plexaridb.auto_analyze_threshold
     * asks for it (off by default: the graph tables count their writes, and
     * autovacuum analyzes them in its own worker).  SKIP_LOCKED: when
     * another session's ANALYZE holds the table, the work is left to it;
     * waiting instead would queue writers behind one another past their
     * statement timeouts. */
    if (need_spi_finish &&
        plexaridb_auto_analyze_threshold > 0 &&
        cypher_mutations_since_analyze >= (uint64) plexaridb_auto_analyze_threshold)
    {
        SPI_execute("ANALYZE (SKIP_LOCKED) pdb_nodes", false, 0);
        SPI_execute("ANALYZE (SKIP_LOCKED) pdb_edges_topology, pdb_edge_payload", false, 0);
        cypher_mutations_since_analyze = 0;
        /* log-ok: once per threshold crossing, not per query */
        elog(LOG, "PlexariDB: auto-ANALYZE triggered (threshold %d reached)",
             plexaridb_auto_analyze_threshold);
    }

    /* On a primary text-cache hit parsing was skipped and the
     * walker didn't run.  If the cached entry has a lit_params
     * snapshot, bind it (literals are identical because the query
     * text was identical) under the caller's own parameters.
     * Otherwise fall through to the caller's provided params.
     *
     * On a structural-cache hit the walker DID run on the new caller's
     * AST, so merged_params already holds *this* call's literal values.
     * Don't substitute the cached snapshot — that would bind every
     * structural hit to the originating call's literals. */
    if (from_cache && lit_walker.count == 0)
    {
        if (cached != NULL && !cached->lit_params_null)
        {
            merged_params = cypher_merge_params(params_datum, params_null,
                                                cached->lit_params,
                                                cached->lit_params_null,
                                                &merged_params_null);
        }
        else
        {
            merged_params = params_datum;
            merged_params_null = params_null;
        }
    }

    /* The execution context, with the session's scope: the visibility
     * lists, the tenant and ACL predicates, the traversal posture and
     * the graph. */
    cypher_exec_context_init(&ectx, vars, exec_ctx, merged_params,
                             merged_params_null, profile_mode);

    /* Execute plan with timing */
    {
        instr_time  start_time, end_time;
        double      elapsed_ms;
        int         result_rows;

        /* Install error context callback for stack traces */
        {
            ErrorContextCallback errcb;
            errcb.callback = cypher_error_context_callback;
            errcb.arg = (void *) &ectx;
            errcb.previous = error_context_stack;
            error_context_stack = &errcb;

            INSTR_TIME_SET_CURRENT(start_time);
            /* The per-statement memos (the IN list's, the pattern
             * comprehension's) are dropped after execution below.  A
             * statement that ends in an error keeps its memos, keyed by
             * plan pointers the plan cache hands the next statement of
             * the same text, which would then read a memoised Datum from
             * the dead statement's memory.  So they are dropped before
             * executing as well. */
            cypher_in_list_memo_reset();
            cypher_pattern_comp_memo_reset();
            results = cypher_exec_statement(plan, &ectx);
            INSTR_TIME_SET_CURRENT(end_time);

            error_context_stack = errcb.previous;
        }
        INSTR_TIME_SUBTRACT(end_time, start_time);
        elapsed_ms = INSTR_TIME_GET_MILLISEC(end_time);
        result_rows = results ? results->row_count : 0;

        /* The IN-list memo is per statement; drop it with the statement. */
        cypher_in_list_memo_reset();
        cypher_pattern_comp_memo_reset();

        /* Log slow queries if threshold is set, or all queries if tracing enabled */
        if (!explain_mode && !profile_mode &&
            ((plexaridb_slow_query_threshold_ms > 0 &&
              elapsed_ms >= plexaridb_slow_query_threshold_ms) ||
             plexaridb_enable_session_tracing))
        {
            log_slow_query(query, elapsed_ms, result_rows, need_spi_finish);
        }
    }

    /* PROFILE mode: return profiled plan tree as JSONB instead of rows */
    if (profile_mode)
    {
        StringInfoData  prof_buf;
        Datum           values[1];
        bool            nulls[1] = {false};
        JsonbParseState *jstate = NULL;
        JsonbValue     *jresult;
        JsonbValue      kv;

        initStringInfo(&prof_buf);
        appendStringInfo(&prof_buf, "Cypher Profile (%d rows, cache: %s)\n",
                         results ? results->row_count : 0,
                         from_cache ? "hit" : "miss");
        profile_print(ectx.profile_root, &prof_buf, 0);

        /* Build JSONB: {"profile": "<profile text>"} */
        pushJsonbValue(&jstate, WJB_BEGIN_OBJECT, NULL);
        kv.type = jbvString;
        kv.val.string.val = "profile";
        kv.val.string.len = 7;
        pushJsonbValue(&jstate, WJB_KEY, &kv);
        kv.type = jbvString;
        kv.val.string.val = prof_buf.data;
        kv.val.string.len = prof_buf.len;
        pushJsonbValue(&jstate, WJB_VALUE, &kv);
        jresult = pushJsonbValue(&jstate, WJB_END_OBJECT, NULL);

        values[0] = JsonbPGetDatum(JsonbValueToJsonb(jresult));

        /* Write to tuplestore — match the normal path: call tuplestore_putvalues
         * in the current context (exec_ctx), not in per_query_ctx */
        tuplestore_putvalues(tupstore, rsinfo->setDesc, values, nulls);

        pfree(prof_buf.data);

        /* Cleanup — match the normal path exactly */
        if (need_spi_finish)
            SPI_finish();

        MemoryContextSwitchTo(oldcontext);
        MemoryContextDelete(exec_ctx);
        pfree(query);
        PG_RETURN_VOID();
    }

    /* Write results to tuplestore (only if query has a RETURN clause) */
    if (results && has_proj)
    {
        for (i = 0; i < results->row_count; i++)
        {
            Datum values[1];
            bool nulls[1] = {false};

            CHECK_FOR_INTERRUPTS();

            values[0] = row_to_jsonb(&results->rows[i], plan, vars,
                                     col_overrides, col_override_count);
            tuplestore_putvalues(tupstore, rsinfo->setDesc, values, nulls);
        }
    }
    /* A database command's or a CALL's rows: returned as built, with no
     * projection */
    else if (results && results->row_count > 0 && !has_proj && plan)
    {
        CypherPlanNode *top = plan;
        CypherPlanTag top_tag;

        /* Walk through ProduceResults, and a USE naming the command's
         * graph, to the command itself */
        while ((top->tag == CYP_PLAN_PRODUCE_RESULTS ||
                top->tag == CYP_PLAN_USE_GRAPH) && top->child)
            top = top->child;
        top_tag = top->tag;

        if (cypher_command_returns_rows(top_tag))
        {
            for (i = 0; i < results->row_count; i++)
            {
                Datum values[1];
                bool nulls[1] = {false};

                if (results->rows[i].slot_count > 0 &&
                    !results->rows[i].nulls[0])
                {
                    values[0] = results->rows[i].values[0];
                    tuplestore_putvalues(tupstore, rsinfo->setDesc,
                                         values, nulls);
                }
            }
        }
    }

    /* Return mutation counters for write-only queries (no RETURN clause).
     * Queries with RETURN already have their result rows above.
     * The counters JSONB contains: nodes_created, nodes_deleted,
     * relationships_created, relationships_deleted, properties_set,
     * labels_added, labels_removed — matching Neo4j summary counters.
     * A data write reports them even when it changed nothing (a MERGE
     * that matched, a DELETE or SET that found no row), as Neo4j does;
     * the plan walk runs only in that case. */
    if (!has_proj &&
        (cypher_mutation_counters_any(&ectx.counters) ||
         (plan != NULL && cypher_plan_writes_data(plan))))
    {
        Datum           values[1];
        bool            nulls[1] = {false};
        JsonbParseState *jstate = NULL;
        JsonbValue     *jresult;
        JsonbValue      kv;

        pushJsonbValue(&jstate, WJB_BEGIN_OBJECT, NULL);

        /* _mutation_stats marker for Bolt protocol detection */
        kv.type = jbvString;
        kv.val.string.val = "_mutation_stats";
        kv.val.string.len = 15;
        pushJsonbValue(&jstate, WJB_KEY, &kv);
        kv.type = jbvBool;
        kv.val.boolean = true;
        pushJsonbValue(&jstate, WJB_VALUE, &kv);

#define PUSH_COUNTER(cname, cval) do { \
    kv.type = jbvString; \
    kv.val.string.val = (cname); \
    kv.val.string.len = strlen(cname); \
    pushJsonbValue(&jstate, WJB_KEY, &kv); \
    kv.type = jbvNumeric; \
    kv.val.numeric = DatumGetNumeric( \
        DirectFunctionCall1(int8_numeric, Int64GetDatum(cval))); \
    pushJsonbValue(&jstate, WJB_VALUE, &kv); \
} while (0)

        PUSH_COUNTER("nodes_created", ectx.counters.nodes_created);
        PUSH_COUNTER("nodes_deleted", ectx.counters.nodes_deleted);
        PUSH_COUNTER("relationships_created", ectx.counters.relationships_created);
        PUSH_COUNTER("relationships_deleted", ectx.counters.relationships_deleted);
        PUSH_COUNTER("properties_set", ectx.counters.properties_set);
        PUSH_COUNTER("labels_added", ectx.counters.labels_added);
        PUSH_COUNTER("labels_removed", ectx.counters.labels_removed);

#undef PUSH_COUNTER

        jresult = pushJsonbValue(&jstate, WJB_END_OBJECT, NULL);
        values[0] = JsonbPGetDatum(JsonbValueToJsonb(jresult));
        tuplestore_putvalues(tupstore, rsinfo->setDesc, values, nulls);
    }

    /* Invalidate plan cache after DDL or structural writes.
     *
     * DDL queries (CREATE/DROP CONSTRAINT) change schema assumptions that
     * cached plans may embed.  Write queries that create or delete nodes,
     * or add or remove labels, can also invalidate structural assumptions
     * in cached plans; a write that changes only relationships or
     * properties does not bump.  Bump the schema generation counter so
     * subsequent lookups treat stale-generation entries as misses. */
    {
        CypherPlanTag top_tag = plan ? plan->tag : 0;

        if (top_tag == CYP_PLAN_PRODUCE_RESULTS && plan->child)
            top_tag = plan->child->tag;

        /* DDL: always bump generation */
        if (top_tag == CYP_PLAN_CREATE_CONSTRAINT ||
            top_tag == CYP_PLAN_DROP_CONSTRAINT)
        {
            cypher_schema_generation++;
            cypher_mutations_since_analyze++;
        }
        /* Structural writes: bump if labels or nodes were created/deleted */
        else if (cypher_mutation_counters_any(&ectx.counters) &&
                 (ectx.counters.nodes_created > 0 ||
                  ectx.counters.nodes_deleted > 0 ||
                  ectx.counters.labels_added > 0 ||
                  ectx.counters.labels_removed > 0))
        {
            cypher_schema_generation++;
            cypher_mutations_since_analyze++;
        }

        /* Track all mutations (including edge-only writes)
         * for auto-analyze threshold detection */
        if (cypher_mutation_counters_any(&ectx.counters))
            cypher_mutations_since_analyze +=
                ectx.counters.nodes_created + ectx.counters.nodes_deleted +
                ectx.counters.relationships_created +
                ectx.counters.relationships_deleted +
                ectx.counters.properties_set;
    }

    /* Cleanup */
    if (need_spi_finish)
        SPI_finish();

    MemoryContextSwitchTo(oldcontext);
    MemoryContextDelete(exec_ctx);
    pfree(query);

    PG_RETURN_VOID();
}

/* ============================================================================
 * pdb_cypher_bolt(query TEXT [, params JSONB]) RETURNS SETOF JSONB
 *
 * Same as pdb_cypher, but each row's JSONB carries a "" key whose value
 * is a JSON array listing the statement's RETURN columns in order. The Bolt
 * executor uses this to recover ordering that JSONB serialization
 * collapses; SQL and REST callers continue to use plain pdb_cypher.
 * ============================================================================ */

PG_FUNCTION_INFO_V1(pdb_cypher_bolt);

Datum
pdb_cypher_bolt(PG_FUNCTION_ARGS)
{
    Datum result;
    bool  saved = cypher_emit_order_array;

    cypher_emit_order_array = true;
    PG_TRY();
    {
        result = pdb_cypher(fcinfo);
    }
    PG_CATCH();
    {
        cypher_emit_order_array = saved;
        PG_RE_THROW();
    }
    PG_END_TRY();
    cypher_emit_order_array = saved;
    return result;
}

/* ============================================================================
 * pdb_cypher_cache_stats() RETURNS JSONB
 *
 * Returns cache hit/miss/size statistics as a JSONB object.
 * ============================================================================ */

PG_FUNCTION_INFO_V1(pdb_cypher_cache_stats);

Datum
pdb_cypher_cache_stats(PG_FUNCTION_ARGS)
{
    JsonbParseState *state = NULL;
    JsonbValue *result;
    JsonbValue kv;
    uint64 total;
    double hit_rate;

    total = cypher_cache_hits + cypher_cache_misses;
    hit_rate = total > 0 ? (double) cypher_cache_hits / total : 0.0;

    pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);

    /* hits */
    kv.type = jbvString;
    kv.val.string.val = "hits";
    kv.val.string.len = 4;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = DatumGetNumeric(DirectFunctionCall1(int8_numeric,
                                                         Int64GetDatum((int64) cypher_cache_hits)));
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* misses */
    kv.type = jbvString;
    kv.val.string.val = "misses";
    kv.val.string.len = 6;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = DatumGetNumeric(DirectFunctionCall1(int8_numeric,
                                                         Int64GetDatum((int64) cypher_cache_misses)));
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* entries */
    kv.type = jbvString;
    kv.val.string.val = "entries";
    kv.val.string.len = 7;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = DatumGetNumeric(DirectFunctionCall1(int4_numeric,
                                                         Int32GetDatum(cypher_plan_cache_count)));
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* hit_rate */
    kv.type = jbvString;
    kv.val.string.val = "hit_rate";
    kv.val.string.len = 8;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = cypher_float_numeric(hit_rate);
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* Schema_generation */
    kv.type = jbvString;
    kv.val.string.val = "schema_generation";
    kv.val.string.len = 17;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = DatumGetNumeric(DirectFunctionCall1(int8_numeric,
                                                         Int64GetDatum((int64) cypher_schema_generation)));
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* Stale_evictions */
    kv.type = jbvString;
    kv.val.string.val = "stale_evictions";
    kv.val.string.len = 15;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = DatumGetNumeric(DirectFunctionCall1(int8_numeric,
                                                         Int64GetDatum((int64) cypher_cache_stale_evictions)));
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* Lru_evictions */
    kv.type = jbvString;
    kv.val.string.val = "lru_evictions";
    kv.val.string.len = 13;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = DatumGetNumeric(DirectFunctionCall1(int8_numeric,
                                                         Int64GetDatum((int64) cypher_cache_lru_evictions)));
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* Api_evictions: entries dropped because their api_version stamp
     * doesn't match CYPHER_PLAN_CACHE_API_VERSION.  Should be 0 in
     * normal operation; nonzero only after a deployment that bumps
     * the constant. */
    kv.type = jbvString;
    kv.val.string.val = "api_evictions";
    kv.val.string.len = 13;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = DatumGetNumeric(DirectFunctionCall1(int8_numeric,
                                                         Int64GetDatum((int64) cypher_cache_api_evictions)));
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* Mutations_since_analyze */
    kv.type = jbvString;
    kv.val.string.val = "mutations_since_analyze";
    kv.val.string.len = 23;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = DatumGetNumeric(DirectFunctionCall1(int8_numeric,
                                                         Int64GetDatum((int64) cypher_mutations_since_analyze)));
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* Total_memory_bytes */
    kv.type = jbvString;
    kv.val.string.val = "total_memory_bytes";
    kv.val.string.len = 18;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = DatumGetNumeric(DirectFunctionCall1(int8_numeric,
                                                         Int64GetDatum((int64) cypher_cache_total_mem)));
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* Max_memory_kb */
    kv.type = jbvString;
    kv.val.string.val = "max_memory_kb";
    kv.val.string.len = 13;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = DatumGetNumeric(DirectFunctionCall1(int4_numeric,
                                                         Int32GetDatum(plexaridb_cypher_plan_cache_max_mem_kb)));
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* default_graph_partial: whether a row was ever written outside the
     * default graph, so reads filter on membership and the store's
     * single-graph tiers decline (the departure marker, read directly);
     * null when it cannot be read, and for a caller row security
     * restricts, as pdb_graph_store_health() refuses one: the marker
     * table is the owner's, and the bit is about every tenant's rows.
     * The metrics listener's one statement is this function, so the
     * marker reaches it here. */
    {
        int     partial = pdb_row_security_restricts() ? -1
                          : pdb_default_graph_partial_recorded();

        kv.type = jbvString;
        kv.val.string.val = "default_graph_partial";
        kv.val.string.len = 21;
        pushJsonbValue(&state, WJB_KEY, &kv);
        if (partial < 0)
            kv.type = jbvNull;
        else
        {
            kv.type = jbvBool;
            kv.val.boolean = partial > 0;
        }
        pushJsonbValue(&state, WJB_VALUE, &kv);
    }

    result = pushJsonbValue(&state, WJB_END_OBJECT, NULL);

    PG_RETURN_JSONB_P(JsonbValueToJsonb(result));
}

/* ============================================================================
 * pdb_cypher_cache_clear() RETURNS VOID
 *
 * Flush all entries from the plan cache and reset counters.
 * ============================================================================ */

PG_FUNCTION_INFO_V1(pdb_cypher_cache_clear);

Datum
pdb_cypher_cache_clear(PG_FUNCTION_ARGS)
{
    int i;

    if (cypher_exec_depth > 0)
    {
        /* A clear from inside a running query (e.g. via the APOC bridge)
         * would free the plan that execution is using. */
        ereport(NOTICE,
                (errmsg("pdb_cypher_cache_clear skipped: a Cypher query "
                        "is executing on this backend")));
        PG_RETURN_VOID();
    }

    if (cypher_plan_cache != NULL)
    {
        for (i = 0; i < cypher_plan_cache_count; i++)
            cypher_cache_free_entry(&cypher_plan_cache[i]);
        pfree(cypher_plan_cache);
        cypher_plan_cache = NULL;
    }

    cypher_plan_cache_count = 0;
    cypher_plan_cache_capacity = 0;
    cypher_cache_clock = 0;
    cypher_cache_hits = 0;
    cypher_cache_misses = 0;
    cypher_cache_stale_evictions = 0;
    cypher_cache_lru_evictions = 0;
    cypher_cache_api_evictions = 0;
    cypher_cache_total_mem = 0;
    cypher_mutations_since_analyze = 0;
    /* Bump generation so any stale references are invalidated */
    cypher_schema_generation++;

    PG_RETURN_VOID();
}

/* ============================================================================
 * pdb_cypher_template_stats() RETURNS SETOF (per-entry breakdown)
 *
 * Per-entry view of the Cypher plan cache.  Complements the aggregate
 * pdb_cypher_cache_stats() by exposing which templates dominate cache
 * traffic — useful for shape-distribution measurement and for
 * diagnosing cache thrashing in production.
 *
 * Columns:
 *   query_text       TEXT    — exact query text that originated the entry
 *   fp_text          TEXT    — structural fingerprint (variable names
 *                              normalized to _v0, _v1, ...); NULL for
 *                              entries cached only by primary text-hash
 *   last_used_clock  BIGINT  — monotonic LRU clock value at last access
 *                              (higher = more recently used; not a hit
 *                              count and not a wall-clock timestamp).
 *                              The cache evicts entries with the lowest
 *                              value first.  Sort DESC for "most recently
 *                              accessed templates first."
 *   schema_gen       BIGINT  — cypher_schema_generation at insert time
 *   mem_bytes        BIGINT  — tracked memory for this entry
 *   api_version      INT     — CYPHER_PLAN_CACHE_API_VERSION at insert
 *                              time; mismatch with current constant
 *                              means the entry is stale
 *
 * Use cases:
 *   - "Which templates were used most recently?"
 *       SELECT query_text, last_used_clock FROM pdb_cypher_template_stats()
 *       ORDER BY last_used_clock DESC LIMIT 20;
 *   - "Are any templates pinning a lot of memory?"
 *       SELECT query_text, mem_bytes FROM pdb_cypher_template_stats()
 *       ORDER BY mem_bytes DESC LIMIT 5;
 *   - "Are any cached entries stale?  (api_version != current)"
 *       SELECT count(*) FROM pdb_cypher_template_stats()
 *       WHERE api_version != $current_value;
 *
 * Returns zero rows when the cache is empty or disabled.
 * ============================================================================ */
PG_FUNCTION_INFO_V1(pdb_cypher_template_stats);

Datum
pdb_cypher_template_stats(PG_FUNCTION_ARGS)
{
    ReturnSetInfo   *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc        tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext    per_query_ctx;
    MemoryContext    oldcontext;
    int              i;

    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    if (!(rsinfo->allowedModes & SFRM_Materialize))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("materialize mode required, but it is not allowed in this context")));

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(7);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "query_text",      TEXTOID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "fp_text",         TEXTOID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "last_used_clock", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 4, "schema_gen",      INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 5, "mem_bytes",       INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 6, "api_version",     INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 7, "hit_count",       INT8OID, -1, 0);

    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult = tupstore;
    rsinfo->setDesc = tupdesc;

    MemoryContextSwitchTo(oldcontext);

    /* Cache may be NULL (never initialized) or empty; either case
     * yields zero rows.  The lookup paths bail out the same way when
     * plexaridb_cypher_plan_cache_size <= 0. */
    if (cypher_plan_cache != NULL && cypher_plan_cache_count > 0)
    {
        for (i = 0; i < cypher_plan_cache_count; i++)
        {
            CypherPlanCacheEntry *entry = &cypher_plan_cache[i];
            Datum values[7];
            bool  nulls[7] = {false, false, false, false, false, false, false};

            /* A slot whose plan was evicted keeps its place and has no text. */
            if (entry->query_text == NULL)
                continue;
            values[0] = CStringGetTextDatum(entry->query_text);

            if (entry->fp_text != NULL)
                values[1] = CStringGetTextDatum(entry->fp_text);
            else
                nulls[1] = true;

            values[2] = Int64GetDatum((int64) entry->use_count);
            values[3] = Int64GetDatum((int64) entry->schema_gen);
            values[4] = Int64GetDatum((int64) entry->mem_bytes);
            values[5] = Int32GetDatum(entry->api_version);
            values[6] = Int64GetDatum((int64) entry->hit_count);

            tuplestore_putvalues(tupstore, tupdesc, values, nulls);
        }
    }

    PDB_TUPLESTORE_DONESTORING(tupstore);

    PG_RETURN_VOID();
}

/* ============================================================================
 * pdb_cypher_profile(query TEXT, params JSONB) RETURNS TEXT
 *
 * Execute a Cypher query with profiling enabled and return
 * a textual plan tree annotated with execution timing and row counts.
 * ============================================================================ */

/* Helper: print profile tree to a StringInfo buffer */
static void
profile_print(CypherPlanProfile *prof, StringInfo buf, int depth)
{
    int i;
    CypherPlanProfile *child;

    check_stack_depth();

    if (!prof)
        return;

    for (i = 0; i < depth; i++)
        appendStringInfoString(buf, "  ");

    appendStringInfo(buf, "%s  (%.3f ms, %d rows)\n",
                     cypher_plan_tag_name(prof->tag),
                     prof->elapsed_ms, prof->row_count);

    for (child = prof->child; child != NULL; child = child->next)
        profile_print(child, buf, depth + 1);
}

static Datum pdb_cypher_profile_guts(PG_FUNCTION_ARGS);

PG_FUNCTION_INFO_V1(pdb_cypher_profile);

Datum
pdb_cypher_profile(PG_FUNCTION_ARGS)
{
    Datum result;

    /* Track re-entrancy (nested pdb_cypher via SPI, e.g. CALL procedures
     * running dynamic Cypher).  The watermark protects every cache entry
     * the in-flight execution touches from nested eviction. */
    if (cypher_exec_depth == 0)
        cypher_outer_exec_clock = cypher_cache_clock + 1;
    cypher_exec_depth++;
    PG_TRY();
    {
        result = pdb_cypher_profile_guts(fcinfo);
    }
    PG_CATCH();
    {
        cypher_exec_depth--;
        PG_RE_THROW();
    }
    PG_END_TRY();
    cypher_exec_depth--;
    return result;
}

static Datum
pdb_cypher_profile_guts(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "query");
    text           *query_text;
    char           *query;
    int             query_len;
    Datum           params_datum = (Datum) 0;
    bool            params_null = true;
    CypherPlanNode *plan;
    CypherVarTable *vars;
    CypherExecContext ectx;
    CypherResultSet *results;
    bool            need_spi_finish = false;
    int             spi_result;
    MemoryContext   exec_ctx;
    MemoryContext   oldcontext;
    StringInfoData  output;

    /* Cache lookup state */
    uint32          query_hash;
    uint64          scope_fp;       /* the hash of scope_key */
    char           *scope_key;      /* the session's scope (the cache keys on it) */
    CypherPlanCacheEntry *cached = NULL;

    query_text = PG_GETARG_TEXT_PP(0);
    query = text_to_cstring(query_text);
    query_len = strlen(query);

    if (PG_NARGS() >= 2 && !PG_ARGISNULL(1))
    {
        params_datum = PG_GETARG_DATUM(1);
        params_null = false;

        /* Empty '{}' params == NULL for binding purposes; normalize so the
         * lit-param snapshot is cached (see the matching note in pdb_cypher). */
        if (JsonContainerSize(&DatumGetJsonbP(params_datum)->root) == 0)
        {
            params_datum = (Datum) 0;
            params_null = true;
        }
    }

    /* PROFILE runs the statement: every parameter it names is supplied. */
    cypher_require_params(query, query_len, params_datum, params_null);

    /* Check plan cache */
    query_hash = cypher_hash_query(query, query_len);
    scope_key = cypher_exec_scope_key(&scope_fp);
    cached = cypher_cache_lookup(query, query_len, query_hash, scope_fp, scope_key);

    if (cached != NULL)
    {
        plan = cached->plan;
        vars = &cached->vars;
        exec_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                         "CypherExecContext",
                                         ALLOCSET_DEFAULT_SIZES);
    }
    else
    {
        CypherAstNode  *ast;
        char           *error_msg;
        MemoryContext    plan_ctx;

        /* This call's own until the plan cache stores it, as in
         * pdb_cypher_guts. */
        plan_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                         "CypherPlanCache",
                                         ALLOCSET_DEFAULT_SIZES);

        oldcontext = MemoryContextSwitchTo(plan_ctx);

        error_msg = NULL;
        ast = cypher_parse(query, query_len, plan_ctx, &error_msg);
        if (ast == NULL)
        {
            char       *safe_error;
            const char *hint;

            /*
             * The parser built the message in plan_ctx.  Copy it into the
             * caller's context, after switching back, before plan_ctx is
             * deleted: a copy made while plan_ctx is current would be
             * freed with it.  The hint is a string constant.
             */
            MemoryContextSwitchTo(oldcontext);
            safe_error = error_msg ? pstrdup(error_msg) : NULL;
            hint = cypher_error_hint(query, safe_error);
            MemoryContextDelete(plan_ctx);
            pfree(query);
            ereport(ERROR,
                    (errcode(ERRCODE_SYNTAX_ERROR),
                     errmsg("Cypher parse error: %s",
                            safe_error ? safe_error : "unknown"),
                     hint ? errhint("%s", hint) : 0,
                     PDB_ERRDETAIL(PDB_ERR_PARSE_SYNTAX)));
        }

        error_msg = NULL;
        plan = cypher_plan_query(ast, plan_ctx, &error_msg);
        if (plan == NULL)
        {
            char *plan_error;

            /* Copied into the caller's context before plan_ctx, which
             * holds the planner's message, is deleted. */
            MemoryContextSwitchTo(oldcontext);
            plan_error = pstrdup(error_msg ? error_msg : "unknown");
            MemoryContextDelete(plan_ctx);
            pfree(query);
            ereport(ERROR,
                    (errcode(ERRCODE_SYNTAX_ERROR),
                     errmsg("Cypher plan error: %s", plan_error)));
        }

        /* A copy, as in pdb_cypher: the planner's own table is started
         * over by each planning of a subquery body. */
        vars = cypher_plan_take_vars();
        MemoryContextSwitchTo(oldcontext);

        cypher_cache_store(query, query_len, query_hash, scope_fp, scope_key,
                           plan_ctx, plan, vars, plan_has_projection(plan));

        cached = cypher_cache_lookup(query, query_len, query_hash, scope_fp, scope_key);
        if (cached)
            vars = &cached->vars;

        exec_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                         "CypherExecContext",
                                         ALLOCSET_DEFAULT_SIZES);
    }

    oldcontext = MemoryContextSwitchTo(exec_ctx);

    /* Connect to SPI */
    spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_spi_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
    {
        MemoryContextSwitchTo(oldcontext);
        MemoryContextDelete(exec_ctx);
        pfree(query);
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("SPI_connect failed: %d", spi_result)));
    }

    /* The execution context, profiling, under the session's scope.  A text
     * hit on an entry pdb_cypher inserted has a plan over `$_pdb_lit_N`
     * names; bind its snapshot exactly as pdb_cypher does. */
    {
        Datum       exec_params = params_datum;
        bool        exec_params_null = params_null;

        if (cached != NULL && !cached->lit_params_null)
            exec_params = cypher_merge_params(params_datum, params_null,
                                              cached->lit_params,
                                              cached->lit_params_null,
                                              &exec_params_null);
        cypher_exec_context_init(&ectx, vars, exec_ctx, exec_params,
                                 exec_params_null, true);
    }

    /* Execute plan with profiling + error context stack trace */
    {
        ErrorContextCallback errcb;
        errcb.callback = cypher_error_context_callback;
        errcb.arg = (void *) &ectx;
        errcb.previous = error_context_stack;
        error_context_stack = &errcb;

        cypher_in_list_memo_reset();
        cypher_pattern_comp_memo_reset();
        results = cypher_exec_statement(plan, &ectx);

        error_context_stack = errcb.previous;
    }
    cypher_in_list_memo_reset();
    cypher_pattern_comp_memo_reset();

    /* Build output text from profile tree.  Execution can leave
     * CurrentMemoryContext pointing into SPI's procedure context;
     * a buffer allocated there is freed by SPI_finish() below, and
     * cstring_to_text() would then read freed memory.  Build in
     * exec_ctx, which outlives SPI_finish. */
    {
        MemoryContext out_old = MemoryContextSwitchTo(exec_ctx);

        initStringInfo(&output);
        appendStringInfo(&output, "Cypher Profile (%d rows)\n",
                         results ? results->row_count : 0);
        profile_print(ectx.profile_root, &output, 0);
        MemoryContextSwitchTo(out_old);
    }

    /* Cleanup */
    if (need_spi_finish)
        SPI_finish();

    MemoryContextSwitchTo(oldcontext);

    {
        text *result_text = cstring_to_text(output.data);
        MemoryContextDelete(exec_ctx);
        pfree(query);
        PG_RETURN_TEXT_P(result_text);
    }
}

/*
 * Reset the Cypher plan cache, freeing all cached plans and their
 * memory contexts.  Called by pdb_memory_cleanup().
 */
void
cypher_plan_cache_reset(void)
{
    int i;

    if (cypher_plan_cache == NULL)
        return;

    if (cypher_exec_depth > 0)
    {
        /* Invalidation arrived mid-execution (ANALYZE GRAPH runs inside
         * pdb_cypher; nested DDL etc.) — bump the generation so every
         * entry reads as stale on its next lookup, but leave memory in
         * place for live pointers.  Counters are plain ints with no
         * live references; reset them so the observable contract
         * (stats zeroed after a flush) holds. */
        cypher_schema_generation++;
        cypher_cache_hits = 0;
        cypher_cache_misses = 0;
        cypher_cache_stale_evictions = 0;
        cypher_cache_lru_evictions = 0;
        cypher_cache_api_evictions = 0;
        cypher_mutations_since_analyze = 0;
        return;
    }

    for (i = 0; i < cypher_plan_cache_count; i++)
        cypher_cache_free_entry(&cypher_plan_cache[i]);

    pfree(cypher_plan_cache);
    cypher_plan_cache = NULL;
    cypher_plan_cache_count = 0;
    cypher_plan_cache_capacity = 0;
    cypher_cache_clock = 0;
    cypher_cache_hits = 0;
    cypher_cache_misses = 0;
    cypher_cache_stale_evictions = 0;
    cypher_cache_lru_evictions = 0;
    cypher_cache_api_evictions = 0;
    cypher_cache_total_mem = 0;
    cypher_mutations_since_analyze = 0;
    cypher_schema_generation++;
}

/* ============================================================================
 * Slow Query Logging
 *
 * When plexaridb.slow_query_threshold_ms > 0, Cypher queries exceeding the
 * threshold are logged to the pdb_query_log table with timing and row count.
 * ============================================================================ */

/*
 * Escape a query string for safe inclusion in a SQL literal.
 * Thin wrapper around PostgreSQL's quote_literal_cstr, which is correct
 * under either setting of standard_conforming_strings; doubling quotes
 * by hand is not, because with the setting off a backslash escapes too.
 */
static char *
quote_literal_cstr_safe(const char *str)
{
    return quote_literal_cstr(str);
}

/* ============================================================================
 * Redact literal values from Cypher query text.
 *
 * The text is read by the Cypher lexer itself, so a literal is exactly
 * what the parser would take as one: every string literal (single- or
 * double-quoted) becomes '***' or "***", and every integer or float
 * literal becomes ***.  The other tokens are copied as written:
 * identifiers, property keys and labels (digits in them included),
 * backtick-quoted names in whatever escape the lexer accepts, parameters,
 * keywords, the booleans and null.  White space is copied.  A comment
 * keeps its markers and its body becomes three stars, since a body can
 * hold anything (a literal commented out, a note naming a value): a line
 * comment becomes two slashes, a space and the stars; a block comment
 * keeps its opening and closing markers around the stars.
 *
 * Where the lexer stops on an error (an unterminated string or backtick
 * name, a character it does not know), the rest of the text is masked:
 * where a literal would end there is unknown.  A number followed by a
 * dot and an exponent (1.e5), which the lexer reads as a property access,
 * is masked whole.  A minus sign that negates a number is masked with it
 * (-5 becomes ***): it is a sign, not a subtraction, when the token before
 * it cannot end an operand (the start, an operator, a comma, an opening
 * bracket, a colon, a keyword).  A subtraction keeps its sign (a - ***).
 * ============================================================================ */
extern bool plexaridb_log_redact_parameters;

/*
 * Append the text between two tokens, which the lexer skipped as white
 * space and comments, with each comment's body masked.  The rules are the
 * lexer's (skip_whitespace_and_comments in cypher_lexer.c): a line
 * comment runs to the newline, a block comment to the first star-slash or
 * the end of the text.  Anything else here would mean the two disagree,
 * so the rest of the gap is masked.
 */
static void
redact_append_gap(StringInfo buf, const char *p, const char *q)
{
    while (p < q)
    {
        if (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')
            appendStringInfoChar(buf, *p++);
        else if (p + 1 < q && p[0] == '/' && p[1] == '/')
        {
            const char *body = p + 2;

            p = body;
            while (p < q && *p != '\n')
                p++;
            appendStringInfoString(buf, p > body ? "// ***" : "//");
        }
        else if (p + 1 < q && p[0] == '/' && p[1] == '*')
        {
            const char *body = p + 2;

            p = body;
            while (p + 1 < q && !(p[0] == '*' && p[1] == '/'))
                p++;
            if (p + 1 < q)
            {
                appendStringInfoString(buf, p > body ? "/* *** */" : "/**/");
                p += 2;
            }
            else
            {
                /* Unterminated: the comment runs to the end of the text. */
                appendStringInfoString(buf, "/* ***");
                p = q;
            }
        }
        else
        {
            appendStringInfoString(buf, "***");
            return;
        }
    }
}

/*
 * Whether a token can end an operand, so that a minus after it subtracts
 * rather than negates.  END closes a CASE expression; true, false and null
 * are values.  A keyword used as a variable name (WITH x AS limit) reads
 * as a keyword here, so a minus after it is masked with its number: more
 * is masked, never less.
 */
static bool
redact_ends_operand(CypherTokenType type)
{
    switch (type)
    {
        case CYP_TOK_IDENT:
        case CYP_TOK_PARAM:
        case CYP_TOK_STRING_LIT:
        case CYP_TOK_INTEGER_LIT:
        case CYP_TOK_FLOAT_LIT:
        case CYP_TOK_TRUE:
        case CYP_TOK_FALSE:
        case CYP_TOK_NULL_LIT:
        case CYP_TOK_RPAREN:
        case CYP_TOK_RBRACKET:
        case CYP_TOK_RBRACE:
        case CYP_TOK_END:
            return true;
        default:
            return false;
    }
}

static char *
cypher_redact_query(const char *query)
{
    StringInfoData buf;
    CypherLexer lexer;
    int         len = (int) strlen(query);
    const char *copied = query;     /* text before this is in buf */
    const char *end = query + len;
    CypherTokenType prev = CYP_TOK_EOF;     /* the token before; EOF at the start */
    int         sign_at = -1;       /* buf offset of a minus that negates */

    initStringInfo(&buf);
    cypher_lexer_init(&lexer, query, len, CurrentMemoryContext);

    for (;;)
    {
        CypherToken tok = cypher_lexer_next(&lexer);

        if (tok.type == CYP_TOK_EOF)
            break;
        if (tok.type == CYP_TOK_ERROR)
        {
            /* Copy the white space after the last token read, and mask the
             * rest, comments included. */
            while (copied < end && (*copied == ' ' || *copied == '\t' ||
                                    *copied == '\r' || *copied == '\n'))
                appendStringInfoChar(&buf, *copied++);
            if (copied < end)
                appendStringInfoString(&buf, "***");
            copied = end;
            break;
        }
        /* A token inside text already masked (an exponent folded in). */
        if (tok.start < copied)
            continue;

        redact_append_gap(&buf, copied, tok.start);
        copied = tok.start + tok.length;

        if (tok.type != CYP_TOK_STRING_LIT &&
            tok.type != CYP_TOK_INTEGER_LIT &&
            tok.type != CYP_TOK_FLOAT_LIT)
        {
            sign_at = ((tok.type == CYP_TOK_DASH || tok.type == CYP_TOK_MINUS) &&
                       !redact_ends_operand(prev))
                ? buf.len : -1;
            appendBinaryStringInfo(&buf, tok.start, tok.length);
            prev = tok.type;
            continue;
        }

        /* A sign before a number goes with it, the text between them too. */
        if (sign_at >= 0 && tok.type != CYP_TOK_STRING_LIT)
        {
            buf.len = sign_at;
            buf.data[buf.len] = '\0';
        }
        sign_at = -1;
        prev = tok.type;

        if (tok.type == CYP_TOK_STRING_LIT)
        {
            appendStringInfoChar(&buf, tok.start[0]);
            appendStringInfoString(&buf, "***");
            appendStringInfoChar(&buf, tok.start[0]);
        }
        else
            appendStringInfoString(&buf, "***");

        /* 1.e5: the lexer reads a number, a dot and the name e5. */
        if (tok.type != CYP_TOK_STRING_LIT && copied + 1 < end &&
            copied[0] == '.' && (copied[1] == 'e' || copied[1] == 'E'))
        {
            copied += 2;
            while (copied < end &&
                   ((*copied >= '0' && *copied <= '9') ||
                    (*copied >= 'a' && *copied <= 'z') ||
                    (*copied >= 'A' && *copied <= 'Z') || *copied == '_'))
                copied++;
        }
    }

    redact_append_gap(&buf, copied, end);
    return buf.data;
}

/*
 * Log a slow Cypher query to pdb_query_log.
 * Called from within an active SPI context.
 */
static void
log_slow_query(const char *query_text, double elapsed_ms, int row_count,
               bool need_spi)
{
    StringInfoData sql;
    char *escaped;
    const char *log_text;
    char *redacted = NULL;
    bool own_spi = false;
    int ret;

    /* Redact sensitive parameters before logging */
    if (plexaridb_log_redact_parameters)
    {
        redacted = cypher_redact_query(query_text);
        log_text = redacted;
    }
    else
    {
        log_text = query_text;
    }

    /* Need SPI to INSERT */
    if (!need_spi)
    {
        ret = SPI_connect();
        if (ret != SPI_OK_CONNECT)
            return;  /* silently skip if the connect fails */
        own_spi = true;
    }

    /* Ensure the log table exists (check first to avoid NOTICE).  No
     * pdb_ensure_schema_path(): this runs inside pdb_cypher's call, whose
     * declaration pins search_path (scripts/check-spi-search-path.sh). */
    ret = SPI_execute(
        "SELECT 1 FROM pg_catalog.pg_class WHERE relname = 'pdb_query_log' "
        "AND relnamespace = (SELECT extnamespace FROM pg_catalog.pg_extension "
        "WHERE extname = 'plexaridb')",
        true, 1);
    if (ret == SPI_OK_SELECT && SPI_processed == 0)
    {
        SPI_execute(
            "CREATE TABLE pdb_query_log ("
            "  id BIGSERIAL PRIMARY KEY,"
            "  query_text TEXT NOT NULL,"
            "  elapsed_ms DOUBLE PRECISION NOT NULL,"
            "  row_count INTEGER NOT NULL,"
            "  logged_at TIMESTAMPTZ NOT NULL DEFAULT now()"
            ")", false, 0);
    }

    escaped = quote_literal_cstr_safe(log_text);

    initStringInfo(&sql);
    appendStringInfo(&sql,
        "INSERT INTO pdb_query_log (query_text, elapsed_ms, rows_affected) "
        "VALUES (%s, %f, %d)",
        escaped, elapsed_ms, row_count);

    SPI_execute(sql.data, false, 0);

    pfree(sql.data);
    pfree(escaped);
    if (redacted)
        pfree(redacted);

    if (own_spi)
        SPI_finish();
}

/* ============================================================================
 * pdb_redact_query(query TEXT) RETURNS TEXT
 *
 * Public SQL function: redacts string and numeric literals in a Cypher query.
 * Useful for sanitizing queries before logging or displaying to users.
 * ============================================================================ */

PG_FUNCTION_INFO_V1(pdb_redact_query);

Datum
pdb_redact_query(PG_FUNCTION_ARGS)
{
    text *query_text = PG_GETARG_TEXT_PP(0);
    char *query = text_to_cstring(query_text);
    char *redacted = cypher_redact_query(query);
    text *result = cstring_to_text(redacted);

    pfree(query);
    pfree(redacted);

    PG_RETURN_TEXT_P(result);
}

/* ============================================================================
 * pdb_cypher_lint(query TEXT) RETURNS JSONB
 *
 * Cypher linter / static type checker.
 *
 * Parses, analyzes, and statically inspects a Cypher query without executing
 * it. Returns a JSONB object with:
 *   - valid: boolean (true if no errors)
 *   - errors: array of {severity, message, line, column}
 *   - warnings: array of {severity, message, line, column, rule}
 *   - variables: array of {name, kind} — bound variables
 *   - query_type: "read" | "write" | "schema"
 *
 * Lint rules:
 *   W001 — Unbounded variable-length path (*  with no max)
 *   W002 — Cartesian product (disconnected MATCH patterns)
 *   W003 — MATCH without WHERE (full graph scan)
 *   W004 — DELETE without DETACH (may fail on connected nodes)
 *   W005 — RETURN * in production queries (fragile projection)
 * ============================================================================ */

/* Helper: count disconnected subgraphs in a single MATCH pattern.
 * Returns the number of named variables seen and how many connected
 * components exist in the pattern paths. */
static int
lint_count_disconnected_patterns(CypherAstMatch *match)
{
    CypherAstPattern *pat;
    int path_count;

    if (match->pattern == NULL || match->pattern->tag != CYP_AST_PATTERN)
        return 0;

    pat = (CypherAstPattern *) match->pattern;
    path_count = pat->paths.count;

    /* Each top-level pattern path is its own connected component.
     * Two or more paths in a single MATCH = Cartesian product UNLESS
     * they share variables (which the planner checks, but at the lint
     * level >1 path is flagged as a warning). */
    return path_count;
}

/* Helper: check if an AST subtree has any variable-length relationships
 * with unbounded max hops */
static bool
lint_has_unbounded_var_path(CypherAstNode *node)
{
    /* The recursion is as deep as the statement nests; the check raises an
     * error at the stack limit instead of crashing the backend. */
    check_stack_depth();

    if (node == NULL)
        return false;

    if (node->tag == CYP_AST_REL_PATTERN)
    {
        CypherAstRelPattern *rel = (CypherAstRelPattern *) node;
        if (rel->var_length && rel->max_hops == NULL)
            return true;
    }

    /* Walk pattern children */
    if (node->tag == CYP_AST_PATTERN)
    {
        CypherAstPattern *p = (CypherAstPattern *) node;
        int i;
        for (i = 0; i < p->paths.count; i++)
            if (lint_has_unbounded_var_path(p->paths.items[i]))
                return true;
    }
    else if (node->tag == CYP_AST_PATTERN_PATH)
    {
        CypherAstPatternPath *pp = (CypherAstPatternPath *) node;
        int i;
        for (i = 0; i < pp->elements.count; i++)
            if (lint_has_unbounded_var_path(pp->elements.items[i]))
                return true;
    }

    return false;
}

/* Helper: push a lint diagnostic into a JSONB array */
static void
lint_push_diagnostic(JsonbParseState **jstate,
                     const char *severity, const char *message,
                     int line, int col, const char *rule)
{
    JsonbValue kv;

    pushJsonbValue(jstate, WJB_BEGIN_OBJECT, NULL);

    /* severity */
    kv.type = jbvString;
    kv.val.string.val = pstrdup("severity");
    kv.val.string.len = 8;
    pushJsonbValue(jstate, WJB_KEY, &kv);
    kv.val.string.val = pstrdup(severity);
    kv.val.string.len = strlen(severity);
    pushJsonbValue(jstate, WJB_VALUE, &kv);

    /* message */
    kv.val.string.val = pstrdup("message");
    kv.val.string.len = 7;
    pushJsonbValue(jstate, WJB_KEY, &kv);
    kv.val.string.val = pstrdup(message);
    kv.val.string.len = strlen(message);
    pushJsonbValue(jstate, WJB_VALUE, &kv);

    /* line */
    kv.val.string.val = pstrdup("line");
    kv.val.string.len = 4;
    pushJsonbValue(jstate, WJB_KEY, &kv);
    {
        JsonbValue nv;
        nv.type = jbvNumeric;
        nv.val.numeric = DatumGetNumeric(DirectFunctionCall1(int4_numeric, Int32GetDatum(line)));
        pushJsonbValue(jstate, WJB_VALUE, &nv);
    }

    /* column */
    kv.val.string.val = pstrdup("column");
    kv.val.string.len = 6;
    pushJsonbValue(jstate, WJB_KEY, &kv);
    {
        JsonbValue nv;
        nv.type = jbvNumeric;
        nv.val.numeric = DatumGetNumeric(DirectFunctionCall1(int4_numeric, Int32GetDatum(col)));
        pushJsonbValue(jstate, WJB_VALUE, &nv);
    }

    /* rule (only for warnings) */
    if (rule != NULL)
    {
        kv.val.string.val = pstrdup("rule");
        kv.val.string.len = 4;
        pushJsonbValue(jstate, WJB_KEY, &kv);
        kv.val.string.val = pstrdup(rule);
        kv.val.string.len = strlen(rule);
        pushJsonbValue(jstate, WJB_VALUE, &kv);
    }

    pushJsonbValue(jstate, WJB_END_OBJECT, NULL);
}

PG_FUNCTION_INFO_V1(pdb_cypher_lint);

Datum
pdb_cypher_lint(PG_FUNCTION_ARGS)
{
    text           *query_text;
    char           *query;
    int             query_len;
    MemoryContext   lint_ctx;
    MemoryContext   old_ctx;
    CypherAstNode  *ast;
    char           *error_msg;
    bool            valid = true;
    bool            has_writes = false;
    bool            has_schema = false;

    /* JSONB building state */
    JsonbParseState *jstate = NULL;
    JsonbParseState *err_state = NULL;
    JsonbParseState *warn_state = NULL;
    JsonbParseState *var_state = NULL;
    JsonbValue     *err_arr;
    JsonbValue     *warn_arr;
    JsonbValue     *var_arr;
    JsonbValue      kv;

    int             err_count = 0;
    int             warn_count = 0;

    query_text = PG_GETARG_TEXT_PP(0);
    query = text_to_cstring(query_text);
    query_len = strlen(query);

    lint_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                     "CypherLintContext",
                                     ALLOCSET_DEFAULT_SIZES);
    old_ctx = MemoryContextSwitchTo(lint_ctx);

    /* ---- Step 1: Parse ---- */
    error_msg = NULL;
    ast = cypher_parse(query, query_len, lint_ctx, &error_msg);

    MemoryContextSwitchTo(old_ctx);

    /* Build errors array */
    err_arr = NULL;
    err_state = NULL;
    pushJsonbValue(&err_state, WJB_BEGIN_ARRAY, NULL);

    warn_arr = NULL;
    warn_state = NULL;
    pushJsonbValue(&warn_state, WJB_BEGIN_ARRAY, NULL);

    var_arr = NULL;
    var_state = NULL;
    pushJsonbValue(&var_state, WJB_BEGIN_ARRAY, NULL);

    if (ast == NULL)
    {
        /* Syntax error */
        valid = false;
        lint_push_diagnostic(&err_state, "error",
                             error_msg ? error_msg : "Syntax error",
                             1, 0, NULL);
        err_count++;
    }
    else
    {
        /* ---- Step 2: Semantic Analysis ---- */
        CypherVarTable vars;
        char *analyze_err = NULL;

        cypher_var_table_init(&vars);

        old_ctx = MemoryContextSwitchTo(lint_ctx);

        if (!cypher_analyze(ast, &vars, lint_ctx, &analyze_err))
        {
            valid = false;
            lint_push_diagnostic(&err_state, "error",
                                 analyze_err ? analyze_err : "Semantic analysis error",
                                 1, 0, NULL);
            err_count++;
        }

        MemoryContextSwitchTo(old_ctx);

        /* ---- Step 3: Lint rules on the AST ---- */
        if (ast->tag == CYP_AST_QUERY)
        {
            CypherAstQuery *q = (CypherAstQuery *) ast;
            int part_idx;

            for (part_idx = 0; part_idx < q->parts.count; part_idx++)
            {
                CypherAstSingleQuery *sq;
                int cl_idx;
                bool has_return = false;
                bool last_part = (part_idx == q->parts.count - 1);

                if (q->parts.items[part_idx]->tag != CYP_AST_SINGLE_QUERY)
                    continue;

                sq = (CypherAstSingleQuery *) q->parts.items[part_idx];

                for (cl_idx = 0; cl_idx < sq->clauses.count; cl_idx++)
                {
                    CypherAstNode *clause = sq->clauses.items[cl_idx];

                    switch (clause->tag)
                    {
                        case CYP_AST_MATCH:
                        {
                            CypherAstMatch *m = (CypherAstMatch *) clause;

                            /* W001: Unbounded variable-length path */
                            if (lint_has_unbounded_var_path(m->pattern))
                            {
                                lint_push_diagnostic(&warn_state, "warning",
                                    "Unbounded variable-length path (no max hops) "
                                    "may cause excessive traversal",
                                    clause->line, clause->column, "W001");
                                warn_count++;
                            }

                            /* W002: Cartesian product */
                            if (lint_count_disconnected_patterns(m) > 1)
                            {
                                lint_push_diagnostic(&warn_state, "warning",
                                    "Multiple disconnected patterns in MATCH "
                                    "produce a Cartesian product",
                                    clause->line, clause->column, "W002");
                                warn_count++;
                            }

                            /* W003: MATCH without WHERE (full scan) */
                            if (!m->optional && m->where == NULL)
                            {
                                lint_push_diagnostic(&warn_state, "warning",
                                    "MATCH without WHERE clause performs a full "
                                    "graph scan",
                                    clause->line, clause->column, "W003");
                                warn_count++;
                            }
                            break;
                        }

                        case CYP_AST_RETURN:
                        {
                            CypherAstReturn *r = (CypherAstReturn *) clause;
                            has_return = true;

                            /* W005: RETURN * is fragile */
                            if (r->return_star)
                            {
                                lint_push_diagnostic(&warn_state, "warning",
                                    "RETURN * returns all variables; prefer "
                                    "explicit projections for stability",
                                    clause->line, clause->column, "W005");
                                warn_count++;
                            }
                            break;
                        }

                        case CYP_AST_FINISH:
                            has_return = true;
                            break;

                        case CYP_AST_DELETE:
                        {
                            CypherAstDelete *d = (CypherAstDelete *) clause;
                            has_writes = true;

                            /* W004: DELETE without DETACH */
                            if (!d->detach)
                            {
                                lint_push_diagnostic(&warn_state, "warning",
                                    "DELETE without DETACH may fail if node "
                                    "has connected edges; consider DETACH DELETE",
                                    clause->line, clause->column, "W004");
                                warn_count++;
                            }
                            break;
                        }

                        case CYP_AST_CREATE:
                        case CYP_AST_MERGE:
                        case CYP_AST_SET:
                        case CYP_AST_REMOVE:
                            has_writes = true;
                            break;

                        case CYP_AST_CREATE_CONSTRAINT:
                        case CYP_AST_DROP_CONSTRAINT:
                        case CYP_AST_ANALYZE_GRAPH:
                            has_schema = true;
                            break;

                        default:
                            break;
                    }
                }

                /* Warn if final query part has no RETURN and no writes */
                (void) has_return;
                (void) last_part;
            }
        }

        /* Emit bound variables */
        {
            int vi;
            for (vi = 0; vi < vars.count; vi++)
            {
                JsonbValue nkv;
                const char *kind_str;

                switch (vars.entries[vi].kind)
                {
                    case CYP_VAR_NODE: kind_str = "node"; break;
                    case CYP_VAR_EDGE: kind_str = "edge"; break;
                    case CYP_VAR_PATH: kind_str = "path"; break;
                    default: kind_str = "scalar"; break;
                }

                pushJsonbValue(&var_state, WJB_BEGIN_OBJECT, NULL);

                nkv.type = jbvString;
                nkv.val.string.val = pstrdup("name");
                nkv.val.string.len = 4;
                pushJsonbValue(&var_state, WJB_KEY, &nkv);
                nkv.val.string.val = pstrdup(vars.entries[vi].name);
                nkv.val.string.len = strlen(vars.entries[vi].name);
                pushJsonbValue(&var_state, WJB_VALUE, &nkv);

                nkv.val.string.val = pstrdup("kind");
                nkv.val.string.len = 4;
                pushJsonbValue(&var_state, WJB_KEY, &nkv);
                nkv.val.string.val = pstrdup(kind_str);
                nkv.val.string.len = strlen(kind_str);
                pushJsonbValue(&var_state, WJB_VALUE, &nkv);

                pushJsonbValue(&var_state, WJB_END_OBJECT, NULL);
            }
        }
    }

    /* Close arrays */
    err_arr = pushJsonbValue(&err_state, WJB_END_ARRAY, NULL);
    warn_arr = pushJsonbValue(&warn_state, WJB_END_ARRAY, NULL);
    var_arr = pushJsonbValue(&var_state, WJB_END_ARRAY, NULL);

    /* Build top-level JSONB object */
    pushJsonbValue(&jstate, WJB_BEGIN_OBJECT, NULL);

    /* valid */
    kv.type = jbvString;
    kv.val.string.val = pstrdup("valid");
    kv.val.string.len = 5;
    pushJsonbValue(&jstate, WJB_KEY, &kv);
    {
        JsonbValue bv;
        bv.type = jbvBool;
        bv.val.boolean = valid;
        pushJsonbValue(&jstate, WJB_VALUE, &bv);
    }

    /* errors */
    kv.val.string.val = pstrdup("errors");
    kv.val.string.len = 6;
    pushJsonbValue(&jstate, WJB_KEY, &kv);
    pushJsonbValue(&jstate, WJB_VALUE, err_arr);

    /* warnings */
    kv.val.string.val = pstrdup("warnings");
    kv.val.string.len = 8;
    pushJsonbValue(&jstate, WJB_KEY, &kv);
    pushJsonbValue(&jstate, WJB_VALUE, warn_arr);

    /* variables */
    kv.val.string.val = pstrdup("variables");
    kv.val.string.len = 9;
    pushJsonbValue(&jstate, WJB_KEY, &kv);
    pushJsonbValue(&jstate, WJB_VALUE, var_arr);

    /* query_type */
    {
        const char *qtype = has_schema ? "schema" : (has_writes ? "write" : "read");
        kv.val.string.val = pstrdup("query_type");
        kv.val.string.len = 10;
        pushJsonbValue(&jstate, WJB_KEY, &kv);
        kv.type = jbvString;
        kv.val.string.val = pstrdup(qtype);
        kv.val.string.len = strlen(qtype);
        pushJsonbValue(&jstate, WJB_VALUE, &kv);
    }

    /* error_count */
    kv.type = jbvString;
    kv.val.string.val = pstrdup("error_count");
    kv.val.string.len = 11;
    pushJsonbValue(&jstate, WJB_KEY, &kv);
    {
        JsonbValue nv;
        nv.type = jbvNumeric;
        nv.val.numeric = DatumGetNumeric(DirectFunctionCall1(int4_numeric, Int32GetDatum(err_count)));
        pushJsonbValue(&jstate, WJB_VALUE, &nv);
    }

    /* warning_count */
    kv.val.string.val = pstrdup("warning_count");
    kv.val.string.len = 13;
    pushJsonbValue(&jstate, WJB_KEY, &kv);
    {
        JsonbValue nv;
        nv.type = jbvNumeric;
        nv.val.numeric = DatumGetNumeric(DirectFunctionCall1(int4_numeric, Int32GetDatum(warn_count)));
        pushJsonbValue(&jstate, WJB_VALUE, &nv);
    }

    {
        JsonbValue *result = pushJsonbValue(&jstate, WJB_END_OBJECT, NULL);
        /* Serialized before lint_ctx goes: the diagnostics point at messages
         * and parse state allocated in it. */
        Jsonb      *out = JsonbValueToJsonb(result);

        MemoryContextDelete(lint_ctx);
        pfree(query);

        PG_RETURN_JSONB_P(out);
    }
}

/* ============================================================================
 * pdb_cypher_labels(query TEXT) RETURNS TEXT[]
 *
 * Parse a Cypher query and return the set of node labels and relationship
 * types referenced in the query without executing it, so a caller can
 * see what a statement touches before running it.
 * ============================================================================ */

/* Max distinct labels tracked per query */
#define CYPHER_LABELS_MAX 256

typedef struct CypherLabelCollector
{
    char   *labels[CYPHER_LABELS_MAX];
    int     count;
} CypherLabelCollector;

static void
label_collector_add(CypherLabelCollector *c, const char *label)
{
    int i;

    if (label == NULL || label[0] == '\0')
        return;

    /* Deduplicate */
    for (i = 0; i < c->count; i++)
    {
        if (strcmp(c->labels[i], label) == 0)
            return;
    }

    if (c->count < CYPHER_LABELS_MAX)
        c->labels[c->count++] = pstrdup(label);
}

static void
collect_labels_from_ast(CypherLabelCollector *c, CypherAstNode *node)
{
    int i;

    /* The recursion is as deep as the statement nests; the check raises an
     * error at the stack limit instead of crashing the backend. */
    check_stack_depth();

    if (node == NULL)
        return;

    switch (node->tag)
    {
        case CYP_AST_QUERY:
        {
            CypherAstQuery *q = (CypherAstQuery *) node;
            for (i = 0; i < q->parts.count; i++)
                collect_labels_from_ast(c, q->parts.items[i]);
            break;
        }

        case CYP_AST_SINGLE_QUERY:
        {
            CypherAstSingleQuery *sq = (CypherAstSingleQuery *) node;
            for (i = 0; i < sq->clauses.count; i++)
                collect_labels_from_ast(c, sq->clauses.items[i]);
            break;
        }

        case CYP_AST_MATCH:
        {
            CypherAstMatch *m = (CypherAstMatch *) node;
            collect_labels_from_ast(c, m->pattern);
            break;
        }

        case CYP_AST_CREATE:
        {
            CypherAstCreate *cr = (CypherAstCreate *) node;
            collect_labels_from_ast(c, cr->pattern);
            break;
        }

        case CYP_AST_MERGE:
        {
            CypherAstMerge *mg = (CypherAstMerge *) node;
            collect_labels_from_ast(c, mg->pattern);
            break;
        }

        case CYP_AST_PATTERN:
        {
            CypherAstPattern *p = (CypherAstPattern *) node;
            for (i = 0; i < p->paths.count; i++)
                collect_labels_from_ast(c, p->paths.items[i]);
            break;
        }

        case CYP_AST_PATTERN_PATH:
        {
            CypherAstPatternPath *pp = (CypherAstPatternPath *) node;
            for (i = 0; i < pp->elements.count; i++)
                collect_labels_from_ast(c, pp->elements.items[i]);
            break;
        }

        case CYP_AST_NODE_PATTERN:
        {
            CypherAstNodePattern *np = (CypherAstNodePattern *) node;

            /* Collect labels from the simple AND-semantics list */
            for (i = 0; i < np->labels.count; i++)
            {
                CypherAstNode *lbl = np->labels.items[i];
                if (lbl->tag == CYP_AST_IDENT)
                    label_collector_add(c, ((CypherAstIdent *) lbl)->name);
                else if (lbl->tag == CYP_AST_LITERAL_STRING)
                    label_collector_add(c, ((CypherAstLiteralString *) lbl)->value);
            }

            /* Collect from DNF label_or_groups if present */
            for (i = 0; i < np->label_or_groups.count; i++)
            {
                CypherAstNode *grp = np->label_or_groups.items[i];
                if (grp->tag == CYP_AST_LITERAL_LIST)
                {
                    CypherAstLiteralList *ll = (CypherAstLiteralList *) grp;
                    int j;
                    for (j = 0; j < ll->elements.count; j++)
                    {
                        CypherAstNode *el = ll->elements.items[j];
                        if (el->tag == CYP_AST_IDENT)
                            label_collector_add(c, ((CypherAstIdent *) el)->name);
                        else if (el->tag == CYP_AST_LITERAL_STRING)
                            label_collector_add(c, ((CypherAstLiteralString *) el)->value);
                    }
                }
            }
            break;
        }

        case CYP_AST_REL_PATTERN:
        {
            CypherAstRelPattern *rp = (CypherAstRelPattern *) node;
            for (i = 0; i < rp->types.count; i++)
            {
                CypherAstNode *t = rp->types.items[i];
                if (t->tag == CYP_AST_IDENT)
                    label_collector_add(c, ((CypherAstIdent *) t)->name);
                else if (t->tag == CYP_AST_LITERAL_STRING)
                    label_collector_add(c, ((CypherAstLiteralString *) t)->value);
            }
            break;
        }

        case CYP_AST_CALL_SUBQUERY:
        {
            CypherAstCallSubquery *csq = (CypherAstCallSubquery *) node;
            collect_labels_from_ast(c, csq->inner_query);
            break;
        }

        case CYP_AST_FOREACH:
        {
            CypherAstForeach *fe = (CypherAstForeach *) node;
            for (i = 0; i < fe->clauses.count; i++)
                collect_labels_from_ast(c, fe->clauses.items[i]);
            break;
        }

        default:
            /* Other node types don't contain label references */
            break;
    }
}

PG_FUNCTION_INFO_V1(pdb_cypher_labels);

Datum
pdb_cypher_labels(PG_FUNCTION_ARGS)
{
    text           *query_text;
    char           *query;
    int             query_len;
    CypherAstNode  *ast;
    char           *error_msg = NULL;
    MemoryContext   parse_ctx;
    MemoryContext   oldcontext;
    CypherLabelCollector collector;
    ArrayType      *result;
    Datum          *elems;
    int             i;

    query_text = PG_GETARG_TEXT_PP(0);
    query = text_to_cstring(query_text);
    query_len = strlen(query);

    /* Strip EXPLAIN/PROFILE prefix if present */
    {
        const char *p = query;
        while (*p && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r'))
            p++;
        if (pg_strncasecmp(p, "explain ", 8) == 0)
            query = pstrdup(p + 8);
        else if (pg_strncasecmp(p, "profile ", 8) == 0)
            query = pstrdup(p + 8);
        query_len = strlen(query);
    }

    parse_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                       "CypherLabelsParseCtx",
                                       ALLOCSET_DEFAULT_SIZES);
    oldcontext = MemoryContextSwitchTo(parse_ctx);

    ast = cypher_parse(query, query_len, parse_ctx, &error_msg);

    MemoryContextSwitchTo(oldcontext);

    if (ast == NULL)
    {
        /* The message lives in parse_ctx: copy it before the delete. */
        char *parse_error = pstrdup(error_msg ? error_msg : "unknown");

        MemoryContextDelete(parse_ctx);
        ereport(ERROR,
                (errcode(ERRCODE_SYNTAX_ERROR),
                 errmsg("Cypher parse error: %s", parse_error)));
    }

    /* Walk AST and collect labels */
    memset(&collector, 0, sizeof(collector));
    collect_labels_from_ast(&collector, ast);

    MemoryContextDelete(parse_ctx);

    /* Build TEXT[] result */
    if (collector.count == 0)
        PG_RETURN_NULL();

    elems = palloc(sizeof(Datum) * collector.count);
    for (i = 0; i < collector.count; i++)
        elems[i] = CStringGetTextDatum(collector.labels[i]);

    result = construct_array(elems, collector.count, TEXTOID, -1, false, TYPALIGN_INT);

    PG_RETURN_ARRAYTYPE_P(result);
}
