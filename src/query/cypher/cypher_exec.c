/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_exec.c - Plan node executor for Cypher queries
 *
 * Executes plan trees produced by cypher_planner.c.  Each plan node
 * materializes its results: it runs its child to a complete result set,
 * transforms the rows, and returns a result set of its own.  The
 * dispatcher (cypher_exec_plan) is here, with the scans, projection,
 * sorting, set operations, CALL and the schema statements; Expand and
 * the walks live in cypher_exec_traverse.c, aggregation in
 * cypher_exec_agg.c and the writes in cypher_exec_mutate.c.  Rows are read
 * through SPI queries against the graph tables, or from the graph store
 * by a fast path.
 */

#include "postgres.h"
#include <math.h>
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "utils/array.h"         /* the scope parsers return text[] */
#include "nodes/supportnodes.h"  /* pdb_scope_unset answers the planner */
#include "optimizer/optimizer.h" /* estimate_expression_value */
#include "utils/catcache.h"      /* CALL finds procedures in the caches */
#include "utils/syscache.h"
#include "catalog/namespace.h"  /* FunctionIsVisible */
#include "catalog/pg_proc.h"    /* call_function_sql reads its schema */
#include "utils/acl.h"           /* the count store needs a grant check */
#include "catalog/pg_authid.h"   /* LOAD checks pg_read_server_files */
#include "catalog/pg_type_d.h"
#include "storage/fd.h"
#include "storage/shmem.h"
#include "utils/builtins.h"
#include "utils/guc.h"            /* a setting saved for one statement */
#include "utils/lsyscache.h"
#include "utils/fmgroids.h"
#include "funcapi.h"
#include "utils/jsonb.h"
#include "utils/numeric.h"
#include "utils/memutils.h"
#include "utils/rls.h"
#include "utils/datum.h"
#include "utils/hsearch.h"
#include "utils/snapmgr.h"
#include "access/xact.h"
#include "miscadmin.h"

#include "cypher_ast.h"
#include "cypher_plan.h"
#include "cypher_exec.h"
#include "cypher_visibility.h"
#include "cypher_exec_helpers.h"
#include "plexaridb.h"
#include "pdb_error_codes.h"
#include "graph_constraints.h"

#include <ctype.h>
#include <errno.h>
#include <string.h>
#include <time.h>
#include <limits.h>
#include "portability/instr_time.h"

/* Settings (GUC variables) that plexaridb.c defines. */
extern int plexaridb_cypher_max_expansion_depth;
extern int plexaridb_cypher_max_frontier_size;
extern int plexaridb_cypher_max_result_rows;
extern int plexaridb_max_memory_mb;
extern int plexaridb_cypher_max_visited_nodes;
extern int plexaridb_cypher_query_timeout_ms;
extern int plexaridb_cypher_supernode_degree_cap;
extern int plexaridb_cypher_max_datum_size_mb;

/* Active literal-parameter snapshot for SQL pushdown.
 *
 * When the plan-cache literal normalizer mutates `(n {key: 42})` or
 * `WHERE n.key = 42` to use synthetic `_pdb_lit_N` parameters, the
 * downstream predicate-pushdown SQL emitters (append_pushed_where_sql,
 * append_composite_where_sql, etc.) need to resolve those parameters
 * back to literal values when generating SQL.  Threading a CypherExecContext
 * through every emitter would change the signature of each of them, so
 * this is a module global, as other process-local state is
 * (pdb_cypher_scope_in_force).  Written only by
 * cypher_exec_statement, from the executing statement's own context, for
 * the length of its plan's execution.  Process-per-connection makes this
 * safe without locking.
 *
 * NULL Datum + cypher_current_lit_params_null=true means no parameters
 * are in scope.  A reserved `_pdb_lit_N` name the emitters cannot
 * resolve raises (resolve_param_value): the planner has stripped its
 * predicate from the Filter, so emitting nothing would drop it. */
Datum cypher_current_lit_params = (Datum) 0;
bool  cypher_current_lit_params_null = true;

/* ============================================================================
 * The session's scope
 *
 * The scoping settings an execution applies: the label and edge-type
 * visibility lists, the tenant and the ACL predicates, the traversal
 * posture and the graph.  The executor reads them
 * here and nowhere else, into the SCOPE fields of a context built by
 * cypher_exec_context_init, so every entry point that runs a plan runs
 * it under the session's scope.  A setting that does not parse raises:
 * a scope read wrongly must not read as no scope.
 * ============================================================================ */

extern char *plexaridb_allowed_labels;
extern char *plexaridb_allowed_edge_types;
extern char *plexaridb_tenant_id;
extern char *plexaridb_acl_node_predicate;
extern char *plexaridb_acl_edge_predicate;
extern char *plexaridb_acl_traversal_mode;
extern char *plexaridb_current_user_id;

/* Split a comma-separated name list into its trimmed entries.  An empty
 * entry raises: a list read as fewer names than were set would lift
 * part of the restriction the setting imposes, and one read as no names
 * would lift all of it. */
static char **
scope_parse_name_list(const char *setting, const char *value, int *count)
{
    int         cap = 8;
    int         n = 0;
    char      **out = palloc(sizeof(char *) * cap);
    const char *p = value;

    for (;;)
    {
        const char *comma = strchr(p, ',');
        const char *b = p;
        const char *e = comma ? comma : p + strlen(p);

        while (b < e && (*b == ' ' || *b == '\t'))
            b++;
        while (e > b && (e[-1] == ' ' || e[-1] == '\t'))
            e--;
        if (e == b)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("%s has an empty entry", setting),
                     errhint("List the names separated by commas, with "
                             "nothing empty between them.")));
        if (n >= cap)
        {
            if (cap > INT_MAX / 2)
                ereport(ERROR,
                        (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                         errmsg("%s has too many entries", setting)));
            cap *= 2;
            out = repalloc(out, sizeof(char *) * cap);
        }
        out[n++] = pnstrdup(b, e - b);
        if (comma == NULL)
            break;
        p = comma + 1;
    }
    *count = n;
    return out;
}

static AclTraversalMode
scope_parse_traversal_mode(const char *value)
{
    if (value == NULL || value[0] == '\0' || pg_strcasecmp(value, "filter") == 0)
        return ACL_TRAVERSAL_FILTER;
    if (pg_strcasecmp(value, "block") == 0)
        return ACL_TRAVERSAL_BLOCK;
    if (pg_strcasecmp(value, "error") == 0)
        return ACL_TRAVERSAL_ERROR;
    ereport(ERROR,
            (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
             errmsg("plexaridb.acl_traversal_mode must be filter, block or error")));
    return ACL_TRAVERSAL_FILTER;    /* unreachable */
}

/* One field of the scope key: its length, a colon, its bytes and a
 * semicolon, so the field boundaries are part of the key whatever bytes a
 * value holds (in any encoding).  An unset setting is the empty string,
 * which it means. */
static void
scope_key_field(StringInfo key, const char *s)
{
    int         len = (s != NULL) ? (int) strlen(s) : 0;

    appendStringInfo(key, "%d:", len);
    appendBinaryStringInfo(key, s != NULL ? s : "", len);
    appendStringInfoChar(key, ';');
}

/*
 * The session's scope as text: every setting a scoped plan inlines or is
 * shaped by.  A cache whose contents depend on the scope stores this text
 * with each entry and compares it on a hit (strcmp); its hash
 * (cypher_exec_scope_fingerprint) is only a quick test before that, as two
 * different scopes may hash alike.  Allocated in the current memory
 * context; *hash receives its hash when hash is not NULL.
 */
char *
cypher_exec_scope_key(uint64 *hash)
{
    StringInfoData key;
    char        num[32];

    initStringInfo(&key);
    scope_key_field(&key, plexaridb_allowed_labels);
    scope_key_field(&key, plexaridb_allowed_edge_types);
    scope_key_field(&key, plexaridb_tenant_id);
    scope_key_field(&key, plexaridb_acl_node_predicate);
    scope_key_field(&key, plexaridb_acl_edge_predicate);
    snprintf(num, sizeof(num), "%d",
             (int) scope_parse_traversal_mode(plexaridb_acl_traversal_mode));
    scope_key_field(&key, num);
    scope_key_field(&key, plexaridb_current_graph);
    /* The effective role: a pooled backend serves successive clients
     * under SET ROLE, and a plan made under one role (its row security,
     * its grants) is not another's. */
    snprintf(num, sizeof(num), "%u", (unsigned int) GetUserId());
    scope_key_field(&key, num);
    /* Whether a restricted statement may be answered from the store under
     * a row filter: a plan shaped where it may is not reused where it may
     * not, nor the reverse. */
    snprintf(num, sizeof(num), "%d%d", plexaridb_store_row_filter ? 1 : 0,
             row_security ? 1 : 0);
    scope_key_field(&key, num);

    if (hash != NULL)
    {
        uint64      h = UINT64CONST(14695981039346656037);
        int         i;

        for (i = 0; i < key.len; i++)
        {
            h ^= (unsigned char) key.data[i];
            h *= UINT64CONST(1099511628211);
        }
        *hash = h;
    }
    return key.data;
}

/* The hash of the session's scope key, a quick test before the key's own
 * comparison. */
uint64
cypher_exec_scope_fingerprint(void)
{
    uint64      h;

    pfree(cypher_exec_scope_key(&h));
    return h;
}

/*
 * A custom ACL predicate is raw SQL the engine wraps in parentheses and
 * adds to every scan: " AND (<predicate>)".  Refuse one that would not
 * stay inside them: an unterminated literal, a parenthesis without its
 * pair, a comment (which would swallow the closing parenthesis and the
 * conditions after it) or a semicolon, outside a literal.  "x) OR (y"
 * would otherwise turn the tenant's "(T) AND (x) OR (y)" into a filter
 * that no longer requires T.  The predicate is otherwise trusted: only a
 * superuser sets it.
 */
static void
scope_check_predicate(const char *setting, const char *pred)
{
    const char *p = pred;
    int         depth = 0;
    const char *why = NULL;

    while (*p && why == NULL)
    {
        if (*p == '\'' || ((*p == 'E' || *p == 'e') && p[1] == '\'' &&
                           (p == pred || !(isalnum((unsigned char) p[-1]) || p[-1] == '_'))))
        {
            bool        escapes = (*p != '\'');

            p += escapes ? 2 : 1;
            for (;;)
            {
                if (*p == '\0')
                {
                    why = "an unterminated string";
                    break;
                }
                if (escapes && *p == '\\' && p[1] != '\0')
                    p += 2;
                else if (*p == '\'' && p[1] == '\'')
                    p += 2;
                else if (*p == '\'')
                {
                    p++;
                    break;
                }
                else
                    p++;
            }
        }
        else if (*p == '"')
        {
            p++;
            for (;;)
            {
                if (*p == '\0')
                {
                    why = "an unterminated quoted identifier";
                    break;
                }
                if (*p == '"' && p[1] == '"')
                    p += 2;
                else if (*p == '"')
                {
                    p++;
                    break;
                }
                else
                    p++;
            }
        }
        else if (*p == '$' && (p[1] == '$' || isalpha((unsigned char) p[1]) || p[1] == '_'))
        {
            const char *t = p + 1;
            const char *close;
            char       *tag;

            while (isalnum((unsigned char) *t) || *t == '_')
                t++;
            if (*t != '$')
            {
                p = t;          /* not a dollar quote */
                continue;
            }
            tag = pnstrdup(p, t - p + 1);
            close = strstr(t + 1, tag);
            if (close == NULL)
                why = "an unterminated dollar-quoted string";
            else
                p = close + strlen(tag);
            pfree(tag);
        }
        else if ((*p == '-' && p[1] == '-') || (*p == '/' && p[1] == '*'))
            why = "a comment outside a literal";
        else if (*p == ';')
            why = "a semicolon outside a literal";
        else if (*p == '(')
        {
            depth++;
            p++;
        }
        else if (*p == ')')
        {
            if (--depth < 0)
                why = "a closing parenthesis without its opening one";
            p++;
        }
        else
            p++;
    }
    if (why == NULL && depth != 0)
        why = "an opening parenthesis without its closing one";
    if (why != NULL)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("%s holds %s", setting, why),
                 errdetail("The predicate is added to every scan inside "
                           "parentheses and must stay inside them.")));
}

/* Read the session's scope into the SCOPE fields of ctx. */
static void
cypher_exec_scope_read(CypherExecContext *ctx)
{
    /* The graph catalog is read here, before the executor runs, and not
     * from the fast paths inside it (pdb_graph_catalog_refresh). */
    pdb_graph_catalog_refresh();
    graph_store_debug_pause_catalog_refreshed();
    ctx->graph_id = get_current_graph_id();

    if (plexaridb_allowed_labels && plexaridb_allowed_labels[0] != '\0')
        ctx->allowed_labels =
            scope_parse_name_list("plexaridb.allowed_labels",
                                  plexaridb_allowed_labels,
                                  &ctx->allowed_label_count);
    if (plexaridb_allowed_edge_types && plexaridb_allowed_edge_types[0] != '\0')
        ctx->allowed_edge_types =
            scope_parse_name_list("plexaridb.allowed_edge_types",
                                  plexaridb_allowed_edge_types,
                                  &ctx->allowed_edge_type_count);

    /* The node predicate: the tenant's -- nodes whose tenant_id is this
     * value as a JSON string (a numeric tenant_id belongs to no tenant, as
     * in the row-security policies) -- and the custom acl_node_predicate,
     * both applied when both are set.  On nodes; an edge is visible
     * through its endpoints.  The tenant's is written with
     * pdb_scope_key_eq, jsonb's = as a call, schema-qualified so no other
     * function of the name can stand in: its planner support estimates
     * the filter from the statistics on the tenant key. */
    {
        char       *tenant_pred = NULL;
        const char *custom = plexaridb_acl_node_predicate;

        if (plexaridb_tenant_id && plexaridb_tenant_id[0] != '\0')
        {
            char       *q = quote_literal_cstr(plexaridb_tenant_id);

            tenant_pred =
                psprintf("plexaridb.pdb_scope_key_eq(properties->'tenant_id', "
                         "to_jsonb(%s::text))", q);
            pfree(q);
        }
        if (custom != NULL && custom[0] == '\0')
            custom = NULL;
        if (custom != NULL)
            scope_check_predicate("plexaridb.acl_node_predicate", custom);
        ctx->scope_tenant = (tenant_pred != NULL);
        ctx->scope_tenant_id = tenant_pred != NULL ? pstrdup(plexaridb_tenant_id) : NULL;
        ctx->scope_custom_node_predicate = (custom != NULL);
        if (tenant_pred != NULL && custom != NULL)
            ctx->acl_node_predicate = psprintf("(%s) AND (%s)", tenant_pred, custom);
        else if (tenant_pred != NULL)
            ctx->acl_node_predicate = tenant_pred;
        else if (custom != NULL)
            ctx->acl_node_predicate = pstrdup(custom);
    }
    if (plexaridb_acl_edge_predicate && plexaridb_acl_edge_predicate[0] != '\0')
    {
        scope_check_predicate("plexaridb.acl_edge_predicate",
                              plexaridb_acl_edge_predicate);
        ctx->acl_edge_predicate = pstrdup(plexaridb_acl_edge_predicate);
    }

    ctx->acl_traversal_mode =
        scope_parse_traversal_mode(plexaridb_acl_traversal_mode);
    ctx->scope_key = cypher_exec_scope_key(&ctx->scope_fingerprint);
}

void
cypher_exec_context_init(CypherExecContext *ctx, CypherVarTable *vars,
                         MemoryContext exec_ctx, Datum params,
                         bool params_null, bool profiling)
{
    memset(ctx, 0, sizeof(*ctx));
    ctx->vars = vars;
    ctx->params = params;
    ctx->params_null = params_null;
    ctx->exec_ctx = exec_ctx;
    ctx->profiling = profiling;
    cypher_deleted_set_init(&ctx->deleted);
    cypher_mutation_counters_init(&ctx->counters);
    cypher_exec_scope_read(ctx);
}

/*
 * Is any of the engine's scoping inputs set for this statement -- the
 * label list, the edge-type list, the node predicate (the tenant's
 * included), the edge predicate?  A fast path that reads the store, or
 * composes SQL without the scope builder (cypher_scope_clause), declines
 * while one is: the store holds every row and applies none of them.
 */
bool
cypher_exec_scope_active(const CypherExecContext *ctx)
{
    return ctx->allowed_label_count > 0 ||
           ctx->allowed_edge_type_count > 0 ||
           (ctx->acl_node_predicate != NULL && ctx->acl_node_predicate[0] != '\0') ||
           (ctx->acl_edge_predicate != NULL && ctx->acl_edge_predicate[0] != '\0');
}

/*
 * Would a node with these labels be one the statement can see, as far as
 * plexaridb.allowed_labels goes?  The same test the SQL the scope builder
 * renders makes (node_labels && ARRAY[...]): an exact, case-sensitive
 * overlap.  An empty label is no label, so a label-less node -- written
 * ARRAY[] or ARRAY[''] -- is outside a label list.
 */
bool
cypher_exec_scope_labels_admit(const CypherExecContext *ctx,
                               const char *const *labels, int n)
{
    int         i;
    int         j;

    if (ctx->allowed_label_count == 0)
        return true;
    for (i = 0; i < n; i++)
    {
        if (labels[i] == NULL || labels[i][0] == '\0')
            continue;
        for (j = 0; j < ctx->allowed_label_count; j++)
            if (strcmp(labels[i], ctx->allowed_labels[j]) == 0)
                return true;
    }
    return false;
}

/*
 * Would a relationship of this type be one the statement can see, as far
 * as plexaridb.allowed_edge_types goes?  The test the builder renders
 * (edge_type IN (...)): exact and case-sensitive.
 */
bool
cypher_exec_scope_type_admits(const CypherExecContext *ctx, const char *type)
{
    int         j;

    if (ctx->allowed_edge_type_count == 0)
        return true;
    if (type == NULL)
        return false;
    for (j = 0; j < ctx->allowed_edge_type_count; j++)
        if (strcmp(type, ctx->allowed_edge_types[j]) == 0)
            return true;
    return false;
}

/*
 * Is a custom acl_node_predicate set (beyond the tenant's own)?  A node a
 * write creates satisfies it only if its properties do: the one part of
 * the scope a created node is re-read for.
 */
bool
cypher_exec_scope_custom_predicate(const CypherExecContext *ctx)
{
    return ctx->scope_custom_node_predicate;
}

/*
 * Is acl_edge_predicate set?  A relationship a write creates or changes
 * satisfies it only if its properties do: the flush re-reads it.
 */
bool
cypher_exec_scope_edge_predicate(const CypherExecContext *ctx)
{
    return ctx->acl_edge_predicate != NULL && ctx->acl_edge_predicate[0] != '\0';
}

/*
 * Is the scope the tenant alone -- plexaridb.tenant_id, and no label, edge
 * type or custom predicate?  A node a write creates is then the
 * statement's to see: the node trigger stamps it with the tenant's
 * tenant_id (tenant_guard.c).
 */
bool
cypher_exec_scope_tenant_only(const CypherExecContext *ctx)
{
    return ctx->scope_tenant &&
           !ctx->scope_custom_node_predicate &&
           ctx->allowed_label_count == 0 &&
           ctx->allowed_edge_type_count == 0 &&
           (ctx->acl_edge_predicate == NULL || ctx->acl_edge_predicate[0] == '\0');
}

/*
 * Must every fast path decline, so that the plan's own operators, which
 * build each row, answer?  They must under the block and error traversal
 * modes with a node or edge predicate set: only those operators count
 * what the predicates hide, so a fast path would answer where "error"
 * must raise.  The SQL paths that apply the scope builder serve under
 * every other scope.
 */
bool
cypher_exec_scope_row_path_only(const CypherExecContext *ctx)
{
    return cypher_exec_scope_audited(ctx);
}

/* Do the plan's operators count the relationships the predicates hide?
 * They do under the block or error traversal mode with a node or edge
 * predicate set. */
bool
cypher_exec_scope_audited(const CypherExecContext *ctx)
{
    if (ctx->acl_traversal_mode == ACL_TRAVERSAL_FILTER)
        return false;
    return (ctx->acl_node_predicate != NULL && ctx->acl_node_predicate[0] != '\0') ||
           (ctx->acl_edge_predicate != NULL && ctx->acl_edge_predicate[0] != '\0');
}

/*
 * Is any scoping setting set for the session, read from the settings
 * themselves?  For a function that runs without a statement's context: it
 * must refuse rather than read unscoped while one is.
 */
bool
cypher_exec_scope_settings_set(void)
{
    return (plexaridb_tenant_id && plexaridb_tenant_id[0] != '\0') ||
        (plexaridb_allowed_labels && plexaridb_allowed_labels[0] != '\0') ||
        (plexaridb_allowed_edge_types && plexaridb_allowed_edge_types[0] != '\0') ||
        (plexaridb_acl_node_predicate && plexaridb_acl_node_predicate[0] != '\0') ||
        (plexaridb_acl_edge_predicate && plexaridb_acl_edge_predicate[0] != '\0');
}

/*
 * The session's plexaridb.tenant_id as it is now, or NULL when it has none.
 * For the MERGE lock where no statement context exists (its SQL entry
 * points) and for the check that a statement's tenant is still the one the
 * row will be stamped with (cypher_merge_lock.c).
 */
const char *
cypher_exec_scope_tenant_now(void)
{
    return (plexaridb_tenant_id && plexaridb_tenant_id[0] != '\0') ?
        plexaridb_tenant_id : NULL;
}

/* An engine scope input in force: the statement's, or any of the session's
 * scope settings away from its default (plexaridb.h).  Not only the
 * settings that narrow a read: a session under current_user_id alone,
 * acl_traversal_mode alone or an allowed_operations list (read through its
 * parser, which raises on a list it cannot read) is confined too, and must
 * not reach set_config or SQL text to undo it. */
bool
pdb_engine_scope_set(void)
{
    uint32      operations;

    return pdb_cypher_scope_in_force || cypher_exec_scope_settings_set() ||
        (plexaridb_current_user_id != NULL && plexaridb_current_user_id[0] != '\0') ||
        cypher_allowed_operations(&operations) ||
        (plexaridb_acl_traversal_mode != NULL && plexaridb_acl_traversal_mode[0] != '\0' &&
         pg_strcasecmp(plexaridb_acl_traversal_mode, "filter") != 0);
}

/* The confined session (plexaridb.h): a scope input in force, or row
 * security confining the role.  What a server file is refused on (LOAD):
 * it belongs to no tenant, while a bare identity switch confines no data
 * and only claims a role's own grants (scripts/check-restricted-session.sh). */
bool
pdb_session_confined(void)
{
    return pdb_engine_scope_set() || pdb_row_security_confines();
}

/* The restricted session (plexaridb.h): a confined session, or a switched
 * identity.  Every route to session state, SQL text or a shared catalog
 * asks this, and nothing else (scripts/check-restricted-session.sh). */
bool
pdb_session_restricted(void)
{
    return pdb_session_confined() || pdb_identity_switched();
}

/* A function that runs caller-supplied SQL text refuses under a scope
 * (plexaridb.h): reached from a CALL, a bridged expression, pdb_sql text
 * or a SQL-text function's own text, the scope reaches none of it. */
void
pdb_refuse_sql_text_under_scope(const char *fn)
{
    if (pdb_session_restricted())
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("%s is not available in a restricted session", fn),
                 errdetail(PDB_RESTRICTED_DETAIL),
                 errhint("Its query text runs as SQL, which the scoping settings "
                         "do not reach and which can reach the session's state.")));
}

/* For a fast path reached only behind a gate that declines under any
 * scope: raise if a scope is set anyway, so a gate that failed errors
 * instead of answering unscoped. */
void
cypher_scope_assert_declined_at(const CypherExecContext *ctx,
                                const char *caller)
{
    if (cypher_exec_scope_active(ctx))
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("a tier that does not apply the statement's scope ran under one"),
                 errdetail("%s ran while a scoping setting is in force.", caller),
                 errhint("The tier must decline on cypher_exec_scope_active().")));
}

/*
 * plexaridb.allowed_operations.  Empty allows everything.  Otherwise the
 * setting lists operations -- all, write, read, create, delete, merge,
 * set, remove; any case; separated by commas, semicolons or spaces --
 * and a plan with a node the list does not allow is refused
 * (cypher_plan_first_denied walks every sub-plan).  `read` allows nothing
 * beyond reading, which every list allows; `write` allows every write
 * operation, which schema, catalog and administrative statements and a
 * procedure not known to only read need; `all` also allows a plan node
 * whose operation is not classified.  An unknown entry, or a setting with
 * no entry, raises.  Every entry point runs it (cypher_exec_statement),
 * and so does a subquery body planned while its statement runs.
 *
 * cypher_parse_allowed_operations parses a value of the setting: false
 * when it is empty (nothing is restricted), else true with the operations
 * it allows.  cypher_allowed_operations reads the session's setting with
 * it; the plan check, the function policy (cypher_func.c) and the SQL
 * wrapper the row-security policies call (pdb_scope_operations) share it.
 */
bool
cypher_parse_allowed_operations(const char *setting, const char *value,
                                uint32 *allowed_out)
{
    const char *p = value;
    uint32      allowed = 0;
    int         entries = 0;

    *allowed_out = CYP_PLAN_OP_EVERY_WRITE | CYP_PLAN_OP_UNCLASSIFIED;
    if (p == NULL || p[0] == '\0')
        return false;
    for (;;)
    {
        const char *b;
        char        tok[16];

        while (*p == ',' || *p == ';' || *p == ' ' || *p == '\t')
            p++;
        if (*p == '\0')
            break;
        b = p;
        while (*p && *p != ',' && *p != ';' && *p != ' ' && *p != '\t')
            p++;
        entries++;
        if (p - b >= (ptrdiff_t) sizeof(tok))
            tok[0] = '\0';
        else
        {
            memcpy(tok, b, p - b);
            tok[p - b] = '\0';
        }
        if (pg_strcasecmp(tok, "all") == 0)
            allowed |= CYP_PLAN_OP_EVERY_WRITE | CYP_PLAN_OP_UNCLASSIFIED;
        else if (pg_strcasecmp(tok, "write") == 0)
            allowed |= CYP_PLAN_OP_EVERY_WRITE;
        else if (pg_strcasecmp(tok, "read") == 0)
            ;
        else if (pg_strcasecmp(tok, "create") == 0)
            allowed |= CYP_PLAN_OP_CREATE;
        else if (pg_strcasecmp(tok, "delete") == 0)
            allowed |= CYP_PLAN_OP_DELETE;
        else if (pg_strcasecmp(tok, "merge") == 0)
            allowed |= CYP_PLAN_OP_MERGE;
        else if (pg_strcasecmp(tok, "set") == 0)
            allowed |= CYP_PLAN_OP_SET;
        else if (pg_strcasecmp(tok, "remove") == 0)
            allowed |= CYP_PLAN_OP_REMOVE;
        else
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("%s has an unknown entry \"%.*s\"",
                            setting, (int) Min(p - b, 64), b),
                     errhint("The entries are all, write, read, create, "
                             "delete, merge, set and remove.")));
    }
    if (entries == 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("%s has no entry", setting)));
    *allowed_out = allowed;
    return true;
}

bool
cypher_allowed_operations(uint32 *allowed_out)
{
    return cypher_parse_allowed_operations("plexaridb.allowed_operations",
                                           plexaridb_allowed_operations,
                                           allowed_out);
}

/*
 * The engine's parsers, for SQL: the row-security policies and the SQL
 * helpers read the scope settings through these, so a value means there
 * what it means to the engine.  Each is a function of its arguments
 * alone, which a policy calls with current_setting(...); parallel safe, so
 * a parallel scan under the policies survives.
 *
 * pdb_scope_names(name, value) -> the entries of a name list setting
 * (allowed_labels, allowed_edge_types), trimmed; NULL when the value is
 * NULL or empty (the setting is unset); an empty entry raises.
 */
PG_FUNCTION_INFO_V1(pdb_scope_names);
Datum
pdb_scope_names(PG_FUNCTION_ARGS)
{
    const char *name;
    char       *value;
    char      **names;
    Datum      *elems;
    int         n;
    int         i;

    if (PG_ARGISNULL(1))
        PG_RETURN_NULL();
    value = text_to_cstring(PG_GETARG_TEXT_PP(1));
    if (value[0] == '\0')
        PG_RETURN_NULL();
    name = PG_ARGISNULL(0) ? "the setting" : text_to_cstring(PG_GETARG_TEXT_PP(0));
    names = scope_parse_name_list(name, value, &n);
    elems = palloc(sizeof(Datum) * n);
    for (i = 0; i < n; i++)
        elems[i] = CStringGetTextDatum(names[i]);
    PG_RETURN_ARRAYTYPE_P(construct_array(elems, n, TEXTOID, -1, false, TYPALIGN_INT));
}

/*
 * pdb_scope_unset(value) -> whether a scope setting's value leaves the
 * setting unset: true for NULL or empty, false for anything else, never
 * NULL.  It is exactly the case in which pdb_scope_names returns NULL, and
 * the tenant and user settings' "IS NULL OR = ''" test.  The generated
 * policies call it, as pdb_scope_unset(current_setting(name, true)), in
 * place of an IS NULL test on that value, so that the planner can be told
 * how many rows the test passes (pdb_scope_unset_support).
 */
PG_FUNCTION_INFO_V1(pdb_scope_unset);
Datum
pdb_scope_unset(PG_FUNCTION_ARGS)
{
    if (PG_ARGISNULL(0))
        PG_RETURN_BOOL(true);
    PG_RETURN_BOOL(VARSIZE_ANY_EXHDR(PG_GETARG_TEXT_PP(0)) == 0);
}

/*
 * The planner's estimate of pdb_scope_unset's selectivity.  PostgreSQL
 * keeps no statistics on a setting, so an IS NULL test on one takes a
 * 0.5% default, and a scan under two such policies was planned at a few
 * rows when every row passes.  This folds the argument the way the
 * planner folds a comparison's constant side (current_setting is stable,
 * so it gives the session's value as the statement is planned) and
 * answers 1.0 when the value leaves the setting unset, 0.0 when it does
 * not.  The answer is an estimate only: a plan kept across a SET returns
 * the same rows, perhaps by a slower path.  Any other request, a join's
 * estimate, or an argument that does not fold to a constant (a generic
 * plan's parameter) is declined, and the planner keeps its default.
 */
PG_FUNCTION_INFO_V1(pdb_scope_unset_support);
Datum
pdb_scope_unset_support(PG_FUNCTION_ARGS)
{
    Node       *rawreq = (Node *) PG_GETARG_POINTER(0);
    SupportRequestSelectivity *req;
    Node       *arg;
    Const      *c;

    if (!IsA(rawreq, SupportRequestSelectivity))
        PG_RETURN_POINTER(NULL);
    req = (SupportRequestSelectivity *) rawreq;
    if (req->is_join || req->funcid == InvalidOid || list_length(req->args) != 1)
        PG_RETURN_POINTER(NULL);
    arg = estimate_expression_value(req->root, (Node *) linitial(req->args));
    if (arg == NULL || !IsA(arg, Const))
        PG_RETURN_POINTER(NULL);
    c = (Const *) arg;
    if (c->consttype != TEXTOID)
        PG_RETURN_POINTER(NULL);
    req->selectivity = (c->constisnull ||
                        VARSIZE_ANY_EXHDR(DatumGetTextPP(c->constvalue)) == 0) ? 1.0 : 0.0;
    PG_RETURN_POINTER(req);
}

/*
 * The procedure a message names: as the query wrote it (gds.pageRank.stream),
 * not the function name the parser folded it to (gds_pagerank_stream), which
 * the user's code does not contain.  A CALL the parser built itself (SHOW
 * ...) has no written name and shows its function's.
 */
static const char *
call_shown_name(const CypherPlanCall *call)
{
    return call->display_name != NULL ? call->display_name : call->procedure_name;
}

/*
 * pdb_scope_operations(name, value) -> the write operations an
 * allowed_operations value grants: create, delete, merge, set, remove, and
 * all when it also grants what no class names.  Empty for a read-only
 * list, in any spelling; NULL when the value is NULL or empty (unset); an
 * unknown entry, or a value with no entry, raises.
 */
PG_FUNCTION_INFO_V1(pdb_scope_operations);
Datum
pdb_scope_operations(PG_FUNCTION_ARGS)
{
    static const struct
    {
        uint32      bit;
        const char *name;
    }           ops[] = {
        {CYP_PLAN_OP_CREATE, "create"}, {CYP_PLAN_OP_DELETE, "delete"},
        {CYP_PLAN_OP_MERGE, "merge"}, {CYP_PLAN_OP_SET, "set"},
        {CYP_PLAN_OP_REMOVE, "remove"}, {CYP_PLAN_OP_UNCLASSIFIED, "all"},
    };
    const char *name;
    char       *value;
    uint32      allowed;
    Datum       elems[lengthof(ops)];
    int         n = 0;
    int         i;

    if (PG_ARGISNULL(1))
        PG_RETURN_NULL();
    value = text_to_cstring(PG_GETARG_TEXT_PP(1));
    if (value[0] == '\0')
        PG_RETURN_NULL();
    name = PG_ARGISNULL(0) ? "the setting" : text_to_cstring(PG_GETARG_TEXT_PP(0));
    (void) cypher_parse_allowed_operations(name, value, &allowed);
    for (i = 0; i < (int) lengthof(ops); i++)
        if (allowed & ops[i].bit)
            elems[n++] = CStringGetTextDatum(ops[i].name);
    PG_RETURN_ARRAYTYPE_P(construct_array(elems, n, TEXTOID, -1, false, TYPALIGN_INT));
}

void
cypher_check_allowed_operations(CypherPlanNode *plan)
{
    uint32      allowed;
    uint32      needs;
    const CypherPlanNode *denied;

    /* A restricted session runs no command that writes a catalog every
     * tenant shares or reaches another session (cypher_plan_first_restricted),
     * whatever allowed_operations says. */
    if (pdb_session_restricted())
    {
        const CypherPlanNode *refused = cypher_plan_first_restricted(plan);

        if (refused != NULL)
            ereport(ERROR,
                    (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                     errmsg("Cypher %s is not available in a restricted session",
                            cypher_plan_tag_name(refused->tag)),
                     errdetail(PDB_RESTRICTED_DETAIL),
                     errhint("It writes a catalog every tenant shares or reaches "
                             "another session: run it as a superuser or a "
                             "BYPASSRLS role, with no scoping setting and no "
                             "switched identity.")));
    }

    if (!cypher_allowed_operations(&allowed))
        return;
    denied = cypher_plan_first_denied(plan, allowed);
    if (denied == NULL)
        return;
    needs = cypher_plan_operation(denied);
    if (needs == CYP_PLAN_OP_UNCLASSIFIED)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("Cypher %s not allowed", cypher_plan_tag_name(denied->tag)),
                 errdetail("Its operation is not classified; only "
                           "plexaridb.allowed_operations = 'all' allows it.")));
    if (needs == CYP_PLAN_OP_EVERY_WRITE)
    {
        const char *what = cypher_plan_tag_name(denied->tag);

        if (denied->tag == CYP_PLAN_CALL &&
            ((const CypherPlanCall *) denied)->procedure_name != NULL)
            what = psprintf("CALL %s",
                            call_shown_name((const CypherPlanCall *) denied));
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("Cypher %s not allowed", what),
                 errdetail("It needs every write operation: "
                           "plexaridb.allowed_operations must be 'write' or 'all'.")));
    }
    if ((allowed & CYP_PLAN_OP_EVERY_WRITE) == 0)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("Cypher write operation not allowed"),
                 errdetail("plexaridb.allowed_operations is set to 'read'; "
                           "CREATE, DELETE, SET, MERGE, and REMOVE are prohibited.")));
    {
        const char *name = needs == CYP_PLAN_OP_CREATE ? "CREATE"
            : needs == CYP_PLAN_OP_DELETE ? "DELETE"
            : needs == CYP_PLAN_OP_MERGE ? "MERGE"
            : needs == CYP_PLAN_OP_SET ? "SET" : "REMOVE";

        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("Cypher %s operation not allowed", name),
                 errdetail("plexaridb.allowed_operations does not include '%s'.",
                           name)));
    }
}

/*
 * Execute a statement's plan.  The plan is refused first when
 * plexaridb.allowed_operations does not allow its writes.  Its
 * parameters and whether a scope is in force (the graph store's gates
 * read it) are installed for the SQL emitters and the store from the
 * context the plan executes with, so
 * they read what the evaluator reads, whichever entry point built the
 * context.  What was installed before is restored on the way out, on
 * error too: a statement run from inside another's SQL (pdb_cypher in a
 * pdb_sql() subquery, a trigger) leaves the outer statement's values in
 * place, and a failed statement leaves none.
 */
/* The context of the Cypher statement running now, for SQL it calls that
 * must act in the statement's graph (pdb_statement_graph_id).  Set for the
 * statement and restored after it, so a nested statement has its own. */
static CypherExecContext *cypher_running_ctx = NULL;
/* The running statement's root plan: an operator that answers only for the
 * statement's last clause asks whether it is that clause. */
static const CypherPlanNode *cypher_running_plan = NULL;

const CypherPlanNode *
cypher_exec_running_plan(void)
{
    return cypher_running_plan;
}

/*
 * The graph the running Cypher statement reads and writes: its USE, or the
 * session's plexaridb.current_graph.  Outside a statement, the session's.
 * The APOC procedures write, match, merge and refactor here, as the
 * engine's own clauses do.
 */
int
cypher_statement_graph_id(void)
{
    int         gid;

    if (cypher_running_ctx != NULL)
        return cypher_running_ctx->graph_id;
    if (SPI_connect() != SPI_OK_CONNECT)
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("pdb_statement_graph_id: SPI_connect failed")));
    gid = get_current_graph_id();
    SPI_finish();
    return gid;
}

/* pdb_statement_graph_id() -> cypher_statement_graph_id(), for SQL. */
PG_FUNCTION_INFO_V1(pdb_statement_graph_id);
Datum
pdb_statement_graph_id(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT32(cypher_statement_graph_id());
}

/*
 * _pdb_scope_graph(graph_id) - the graph a SQL scope helper reads
 * (sql/extension/015_multigraph_ops.sql): the id it is given, or, for NULL
 * or a negative id, the statement's graph -- the counterpart of the -1
 * sentinel the C scope emitters re-resolve.  It refuses while a graph
 * projection's restriction is in force: the C emitters render that
 * restriction from relation ids, and a SQL helper cannot apply it.
 *
 * Not STRICT, so a NULL reaches the resolution.  Declared PARALLEL
 * RESTRICTED: the statement's USE graph is this backend's state, which a
 * parallel worker does not have.  The helpers ask it in an uncorrelated
 * sub-select, run once per execution in the leader.
 */
PG_FUNCTION_INFO_V1(pdb_scope_graph_sql);
Datum
pdb_scope_graph_sql(PG_FUNCTION_ARGS)
{
    int         gid;

    if (pdb_gds_projection_in_force)
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("a SQL graph reader cannot run under a graph projection's restriction"),
                 errhint("Run the algorithm on the whole graph, or use one written in C.")));
    if (!PG_ARGISNULL(0) && PG_GETARG_INT32(0) >= 0)
        PG_RETURN_INT32(PG_GETARG_INT32(0));
    gid = cypher_statement_graph_id();
    if (gid < 0)
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("cannot resolve current graph for membership predicate"),
                 errhint("plexaridb.current_graph names a graph that could not "
                         "be resolved in this execution context.")));
    PG_RETURN_INT32(gid);
}

/* The session's scope as SQL terms for `alias`, rendered by the
 * statement's builder (plexaridb.h): the running statement's scope when a
 * statement calls the helper -- its USE graph included -- otherwise the
 * session's, read as a statement's is.  Caller holds SPI. */
char *
cypher_session_scope_clause(const char *alias, PdbScopeKind kind)
{
    CypherExecContext local;
    CypherExecContext *ctx = cypher_running_ctx;
    StringInfoData buf;

    if (ctx == NULL)
    {
        cypher_exec_context_init(&local, NULL, CurrentMemoryContext,
                                 (Datum) 0, true, false);
        ctx = &local;
    }
    initStringInfo(&buf);
    cypher_scope_clause(&buf, alias, kind, ctx);
    return buf.data;
}

/* What the session's scope filters (plexaridb.h), from the same context
 * as cypher_session_scope_clause.  Caller holds SPI: the current graph is
 * resolved, and an unknown one raises. */
void
cypher_session_scope_info(PdbSessionScopeInfo *info)
{
    CypherExecContext local;
    CypherExecContext *ctx = cypher_running_ctx;

    if (ctx == NULL)
    {
        cypher_exec_context_init(&local, NULL, CurrentMemoryContext,
                                 (Datum) 0, true, false);
        ctx = &local;
    }

    info->tenant = ctx->scope_tenant;
    info->node_predicate = ctx->acl_node_predicate != NULL &&
        ctx->acl_node_predicate[0] != '\0';
    info->edge_predicate = ctx->acl_edge_predicate != NULL &&
        ctx->acl_edge_predicate[0] != '\0';
    info->labels = ctx->allowed_label_count > 0;
    info->edge_types = ctx->allowed_edge_type_count > 0;
    info->active = cypher_exec_scope_active(ctx);
    switch (ctx->acl_traversal_mode)
    {
        case ACL_TRAVERSAL_BLOCK:
            info->mode = "block";
            break;
        case ACL_TRAVERSAL_ERROR:
            info->mode = "error";
            break;
        default:
            info->mode = "filter";
            break;
    }
}

/*
 * The statement's visibility object when the caller is restricted (row
 * security on a graph table, or the engine's scope) and the store can be
 * filtered for it.  NULL for an unrestricted caller, who needs none, and
 * NULL when the filter cannot be built for this scope.  A fast path that
 * reads the store and takes the object tests each node and edge type with
 * it before anything else reads them.
 */
struct GsVisibility *
cypher_exec_visibility(CypherExecContext *ctx)
{
    if (!cypher_exec_scope_active(ctx) && !pdb_row_security_restricts())
        return NULL;
    if (!ctx->visibility_tried)
    {
        ctx->visibility_tried = true;
        ctx->visibility = cypher_visibility_build(ctx, ctx->reads_only);
    }
    return ctx->visibility;
}

CypherResultSet *
cypher_exec_statement(CypherPlanNode *plan, CypherExecContext *ctx)
{
    Datum               saved = cypher_current_lit_params;
    bool                saved_null = cypher_current_lit_params_null;
    bool                saved_scope = pdb_cypher_scope_in_force;
    struct GsVisibility *saved_vis = ctx->visibility;
    bool                saved_vis_tried = ctx->visibility_tried;
    bool                saved_reads_only = ctx->reads_only;
    CypherExecContext  *saved_running = cypher_running_ctx;
    const CypherPlanNode *saved_plan = cypher_running_plan;
    /* The function and window contexts point at this statement's context
     * while it runs; an error must not leave them pointing at it. */
    CypherExecContext  *saved_func_ctx = cypher_get_current_func_context();
    CypherExecContext  *saved_window_ctx = cypher_get_window_context();
    CypherResultSet    *volatile result = NULL;

    cypher_check_allowed_operations(plan);

    cypher_current_lit_params = ctx->params_null ? (Datum) 0 : ctx->params;
    cypher_current_lit_params_null = ctx->params_null;
    pdb_cypher_scope_in_force = cypher_exec_scope_active(ctx);
    ctx->visibility = NULL;
    ctx->visibility_tried = false;
    ctx->reads_only = cypher_plan_reads_only(plan);
    cypher_running_ctx = ctx;
    cypher_running_plan = plan;
    cypher_set_current_func_context(ctx);
    PG_TRY();
    {
        result = cypher_exec_plan(plan, ctx);
    }
    PG_FINALLY();
    {
        cypher_current_lit_params = saved;
        cypher_current_lit_params_null = saved_null;
        pdb_cypher_scope_in_force = saved_scope;
        ctx->visibility = saved_vis;
        ctx->visibility_tried = saved_vis_tried;
        ctx->reads_only = saved_reads_only;
        cypher_running_ctx = saved_running;
        cypher_running_plan = saved_plan;
        cypher_set_current_func_context(saved_func_ctx);
        cypher_set_window_context(saved_window_ctx);
    }
    PG_END_TRY();

    /* The audit's count: the distinct relationships the statement's
     * patterns would have stepped onto that a predicate hides
     * (acl_audit_record).  A NOTICE reaches a SQL client only. */
    if (ctx->acl_traversal_mode == ACL_TRAVERSAL_BLOCK &&
        ctx->acl_filtered_count > 0)
        ereport(NOTICE,
                (errmsg("ACL traversal blocked %s%ld relationships during graph expansion",
                        ctx->acl_count_capped ? "at least " : "",
                        (long) ctx->acl_filtered_count),
                 errhint("Under plexaridb.acl_traversal_mode 'block' a walk returns only what "
                         "the scoping settings let it see.")));
    return result;
}

/* ============================================================================
 * Prepared SPI plan cache
 *
 * SPI_execute parses and plans its SQL on every call.  For the queries a
 * statement runs most often (a node fetched by id, an anchor's key probe),
 * the plan is prepared once with SPI_prepare and SPI_keepplan, then reused
 * through SPI_execute_plan.  Kept plans live in TopMemoryContext for the
 * lifetime of the backend.  Expand's kept plans are in
 * cypher_exec_traverse.c.
 * ============================================================================ */

/* PointGet: node fetch by id, scoped through pdb_scope_clause.  Two
 * cached variants because the emitted text differs: _scoped carries the
 * junction EXISTS with $1 = graph_id, _fast has no membership predicate
 * and may only run while pdb_use_junction_fastpath() holds. */
static SPIPlanPtr spi_plan_pointget_scoped = NULL;
static SPIPlanPtr spi_plan_pointget_fast = NULL;
/* ... and with one label, a third parameter */
static SPIPlanPtr spi_plan_pointget_label_scoped = NULL;
static SPIPlanPtr spi_plan_pointget_label_fast = NULL;

/* The scan's one plain label -- a single label with no negation (!) or
 * prefix (%) and no label expression -- or NULL: none, or another form,
 * or a scan with anti-joins (a pattern predicate pushed into it), which
 * only the dynamic SQL applies.  Sets *labelled when the scan carries any
 * label at all. */
/* One node row of a scan, put in the result: its node value in the
 * variable's slot and, for a single-node named path, the path.  The node
 * value is built only when a slot takes it.  node_type is the labels
 * joined by commas (array_to_string(node_labels, ',')), NULL for none. */
static void
scan_add_node_row(CypherResultSet *rs, CypherPlanScanNodes *scan, int slot_count,
                  int64 node_id, const char *node_type, Datum props, bool props_null)
{
    CypherExecRow row;
    Datum       node_jb = (Datum) 0;

    cypher_row_init(&row, slot_count);
    if (scan->var_slot >= 0 && scan->var_slot < slot_count)
    {
        node_jb = cypher_build_node_jsonb(node_id, node_type ? node_type : "",
                                          props, props_null);
        row.values[scan->var_slot] = node_jb;
        row.nulls[scan->var_slot] = false;
    }
    /* Single-node named path (MATCH p = (n)): {"_path": [node]} */
    if (scan->path_slot >= 0 && scan->path_slot < slot_count)
    {
        Datum       elems[1];

        if (DatumGetPointer(node_jb) == NULL)
            node_jb = cypher_build_node_jsonb(node_id, node_type ? node_type : "",
                                              props, props_null);
        elems[0] = node_jb;
        row.values[scan->path_slot] = cypher_make_path_jsonb(elems, 1);
        row.nulls[scan->path_slot] = false;
    }
    cypher_rs_add_row(rs, &row);
}

static const char *
scan_one_plain_label(const CypherPlanScanNodes *scan, bool *labelled)
{
    const char *l = NULL;

    *labelled = scan->label != NULL || scan->label_count > 0 ||
        scan->label_or_group_count > 0;
    if (scan->label_or_group_count > 0 || scan->anti_join_count > 0)
        return NULL;
    if (scan->label_count == 1)
        l = scan->labels[0];
    else if (scan->label_count == 0)
        l = scan->label;
    if (l == NULL || l[0] == '!' || l[0] == '%')
        return NULL;
    return l;
}

/* The anchor's plans: an inline {id: X} the hot-id probe resolved names
 * its ids as $1, so the scan's text is the same from one call to the next
 * and is planned once per text -- generic, a key probe whatever the ids.
 * The text carries every other clause as the scan emitted it this call
 * (membership, labels, visibility, ACL), so a plan is reused only under
 * the text that made it.  A text past the bounds runs with $1 bound,
 * planned per call. */
#define SCAN_ANCHOR_PLAN_MAX 64

typedef struct ScanAnchorPlan
{
    char        text[512];      /* hash key: the scan's SQL */
    SPIPlanPtr  plan;
} ScanAnchorPlan;

static HTAB *scan_anchor_plans = NULL;

static int
scan_anchor_execute(const char *text, const int64 *ids, int n)
{
    Oid         argtypes[1] = {INT8ARRAYOID};
    Datum      *elems = palloc(sizeof(Datum) * (n > 0 ? n : 1));
    Datum       arg;
    ScanAnchorPlan *entry = NULL;
    bool        found = false;
    int         i;

    for (i = 0; i < n; i++)
        elems[i] = Int64GetDatum(ids[i]);
    arg = PointerGetDatum(construct_array(elems, n, INT8OID, 8, true,
                                          TYPALIGN_DOUBLE));
    pfree(elems);

    if (strlen(text) < sizeof(((ScanAnchorPlan *) NULL)->text))
    {
        if (scan_anchor_plans == NULL)
        {
            HASHCTL     hctl;

            memset(&hctl, 0, sizeof(hctl));
            hctl.keysize = sizeof(((ScanAnchorPlan *) NULL)->text);
            hctl.entrysize = sizeof(ScanAnchorPlan);
            scan_anchor_plans = hash_create("scan anchor plans",
                                            SCAN_ANCHOR_PLAN_MAX, &hctl,
                                            HASH_ELEM | HASH_STRINGS);
        }
        entry = hash_search(scan_anchor_plans, text,
                            hash_get_num_entries(scan_anchor_plans) < SCAN_ANCHOR_PLAN_MAX
                                ? HASH_ENTER : HASH_FIND,
                            &found);
        if (entry != NULL && !found)
        {
            /* NULL first: a prepare that raises leaves an entry with no
             * plan, which later calls run as unprepared SQL, never a
             * pointer to freed memory */
            entry->plan = NULL;
            entry->plan = SPI_prepare_cursor(text, 1, argtypes,
                                             CURSOR_OPT_GENERIC_PLAN);
            if (entry->plan != NULL)
                SPI_keepplan(entry->plan);
        }
    }
    if (entry != NULL && entry->plan != NULL)
        return SPI_execute_plan(entry->plan, &arg, NULL, true, 0);
    return SPI_execute_with_args(text, 1, argtypes, &arg, NULL, true, 0);
}

/* A correlated product's batched key probes (ctx->anchor_batch).  While
 * the product runs its right-side scan for a chunk of left rows, a scan
 * that reaches the anchor's kept form records its text and ids here and
 * returns no rows; the product then runs the text once with every row's
 * ids and gives each row the nodes of its own ids.  The text names no
 * row -- the row's value reaches the query only through $1 -- so the
 * union's rows split by id into each row's answer; the text is compared,
 * and a row whose text differs runs its own query. */
typedef struct ScanAnchorBatch
{
    const CypherPlanScanNodes *scan;    /* the scan whose queries are kept */
    char       *text;                   /* the chunk's query (NULL: none yet) */
    int64      *ids;                    /* every recorded row's ids, in row order */
    int         nids;
    int         cap;
    bool        recorded;               /* the last run of the scan recorded */
} ScanAnchorBatch;

/* Rows of a correlated product answered from a batched query; session-local. */
static int64 key_probe_batch_rows = 0;

PG_FUNCTION_INFO_V1(pdb_key_probe_batch_rows);
Datum
pdb_key_probe_batch_rows(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT64(key_probe_batch_rows);
}

/* Record one run of the batched scan: its text (the chunk's first) and its
 * ids, appended.  The caller has compared the text. */
static void
scan_anchor_record(ScanAnchorBatch *ab, const char *text,
                   const int64 *ids, int n)
{
    if (ab->text == NULL)
        ab->text = pstrdup(text);
    if (ab->nids + n > ab->cap)
    {
        int newcap = Max(ab->cap * 2, ab->nids + n + 64);

        ab->ids = ab->ids ? repalloc(ab->ids, sizeof(int64) * newcap)
                          : palloc(sizeof(int64) * newcap);
        ab->cap = newcap;
    }
    if (n > 0)
        memcpy(ab->ids + ab->nids, ids, sizeof(int64) * n);
    ab->nids += n;
    ab->recorded = true;
}

/* ============================================================================
 * Forward Declarations
 * ============================================================================ */

/* The scan's mapped probe (exec_scan_nodes): probes run and probes
 * that resolved on the label-filter arm (a full page, or an unlimited
 * scan with a hit rate at least plexaridb.scan_probe_min_hit_pct).
 * Session-local. */
static int64 scan_probe_count = 0;
static int64 scan_probe_hit_count = 0;

PG_FUNCTION_INFO_V1(pdb_scan_probes);
Datum
pdb_scan_probes(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT64(scan_probe_count);
}

PG_FUNCTION_INFO_V1(pdb_scan_probe_hits);
Datum
pdb_scan_probe_hits(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT64(scan_probe_hit_count);
}

/* The probe window: a page of n fills when the value's share of the
 * label is at least n / K (2% for LIMIT 100); an unlimited scan takes
 * the label-filter form at plexaridb.scan_probe_min_hit_pct of it. */
#define SCAN_PROBE_K 5000

/* The static conditions for the probe: the switch is on, the scan has one
 * plain label whose node count in the count store is at most
 * plexaridb.scan_probe_max_label_rows, and it has no other arm (id,
 * spatial, anti-join, sort, hints).  The caller checks the predicate
 * conditions (a scalar equality the ->> forms can carry). */
bool
pdb_scan_probe_eligible(const CypherPlanScanNodes *scan)
{
    return plexaridb_scan_probe &&
        scan->label_rows > 0 &&
        scan->label_rows <= (int64) plexaridb_scan_probe_max_label_rows &&
        ((scan->label != NULL && scan->label_count == 0) || scan->label_count == 1) &&
        scan->label_or_group_count == 0 &&
        scan->node_id_filter < 0 && scan->node_id_param_name == NULL &&
        scan->id_list_filter == NULL &&
        scan->id_subquery_sql == NULL && scan->id_subquery_sql_param_name == NULL &&
        scan->spatial_box == NULL && scan->anti_join_count == 0 &&
        scan->sort_hint_count == 0 && scan->index_hint_property == NULL &&
        !scan->scan_hint;
}

/* The unlimited decision: count the ->> hits in the label's first K rows
 * (base = the SQL from the table alias through the label clause, lf =
 * the ->> forms qualified by out_alias) and return whether the hit rate
 * reaches the threshold -- the label-filter form of the full scan is
 * then the cheaper plan.  Counts the probe either way. */
bool
pdb_scan_probe_prefers_label_filter(const CypherPlanScanNodes *scan,
                                    const char *in_alias,
                                    const char *base, int base_len,
                                    const char *out_alias,
                                    const char *lf, int lf_len)
{
    StringInfoData psql;
    int     ret;
    int64   hits = -1;
    bool    prefer = false;

    initStringInfo(&psql);
    appendStringInfo(&psql, "SELECT count(*) FROM (SELECT * FROM pdb_nodes%s", in_alias);
    appendBinaryStringInfo(&psql, base, base_len);
    appendStringInfo(&psql, " LIMIT %d) %s WHERE true", SCAN_PROBE_K, out_alias);
    appendBinaryStringInfo(&psql, lf, lf_len);
    scan_probe_count++;
    ret = SPI_execute(psql.data, true, 0);
    if (ret == SPI_OK_SELECT && SPI_processed == 1)
    {
        bool isnull;

        hits = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                           SPI_tuptable->tupdesc, 1, &isnull));
        if (isnull)
            hits = -1;
    }
    if (ret == SPI_OK_SELECT)
        SPI_freetuptable(SPI_tuptable);
    pfree(psql.data);
    if (hits >= 0 &&
        hits * 100 >= Min((int64) SCAN_PROBE_K, scan->label_rows) *
                      plexaridb_scan_probe_min_hit_pct)
        prefer = true;
    if (prefer)
        scan_probe_hit_count++;
    return prefer;
}

static int yield_column_index(TupleDesc tupdesc, const char *item);
static void cypher_exec_scope_seal(CypherPlanNode *plan, CypherResultSet *rs,
                                   CypherExecContext *ctx);
static void cartesian_check_slot(CypherExecContext *ctx, int slot,
                                 Datum left, Datum right);
static CypherResultSet *exec_scan_nodes(CypherPlanScanNodes *scan,
                                        CypherExecContext *ctx);
static CypherResultSet *exec_filter(CypherPlanFilter *filter,
                                    CypherExecContext *ctx);
static CypherResultSet *exec_project(CypherPlanProject *proj,
                                     CypherExecContext *ctx);
static CypherResultSet *exec_sort_rows(CypherPlanSort *sort,
                                       CypherExecContext *ctx);
static CypherResultSet *exec_sort(CypherPlanSort *sort,
                                  CypherExecContext *ctx);
static CypherResultSet *exec_skip(CypherPlanSkip *skip,
                                  CypherExecContext *ctx);
static CypherResultSet *exec_limit(CypherPlanLimit *lim,
                                   CypherExecContext *ctx);
static CypherResultSet *try_sort_limit_pushdown(CypherPlanLimit *lim,
                                                int limit_count,
                                                CypherExecContext *ctx);
static CypherResultSet *exec_distinct(CypherPlanNode *node,
                                      CypherExecContext *ctx);
static CypherResultSet *exec_path_select(CypherPlanPathSelect *ps,
                                         CypherExecContext *ctx);
static CypherResultSet *exec_unwind(CypherPlanUnwind *uw,
                                    CypherExecContext *ctx);
static CypherResultSet *exec_call(CypherPlanCall *call,
                                  CypherExecContext *ctx);
static CypherResultSet *exec_union(CypherPlanUnion *un,
                                   CypherExecContext *ctx);
static CypherResultSet *exec_produce_results(CypherPlanProduceResults *pr,
                                             CypherExecContext *ctx);

/* Forward declarations of further operators in this file. */
static CypherResultSet *exec_foreach(CypherPlanForeach *pf,
                                     CypherExecContext *ctx);
static CypherResultSet *exec_call_subquery(CypherPlanCallSubquery *csq,
                                           CypherExecContext *ctx);
static CypherResultSet *exec_ann_search(CypherPlanAnnSearch *ann,
                                        CypherExecContext *ctx);
static CypherResultSet *exec_when_else(CypherPlanWhenElse *we,
                                       CypherExecContext *ctx);
static CypherResultSet *exec_spi_to_jsonb_rs(const char *sql, bool read_only);
static CypherResultSet *exec_create_constraint(CypherPlanCreateConstraint *cc,
                                               CypherExecContext *ctx);
static CypherResultSet *exec_drop_constraint(CypherPlanDropConstraint *dc,
                                             CypherExecContext *ctx);
static CypherResultSet *exec_show_constraints(CypherPlanShowConstraints *sc,
                                              CypherExecContext *ctx);
static CypherResultSet *exec_create_index(CypherPlanCreateIndex *ci,
                                          CypherExecContext *ctx);
static CypherResultSet *exec_drop_index(CypherPlanDropIndex *di,
                                        CypherExecContext *ctx);
static CypherResultSet *exec_show_indexes(CypherPlanShowIndexes *si,
                                          CypherExecContext *ctx);
static CypherResultSet *exec_show_functions(CypherPlanShowFunctions *sf,
                                            CypherExecContext *ctx);
static CypherResultSet *exec_show_procedures(CypherPlanShowProcedures *sp,
                                             CypherExecContext *ctx);
static CypherResultSet *exec_show_settings(CypherPlanShowSettings *ss,
                                           CypherExecContext *ctx);
static CypherResultSet *exec_create_database(CypherPlanCreateDatabase *cd,
                                             CypherExecContext *ctx);
static CypherResultSet *exec_drop_database(CypherPlanDropDatabase *dd,
                                           CypherExecContext *ctx);
static CypherResultSet *exec_show_databases(CypherPlanShowDatabases *sd,
                                            CypherExecContext *ctx);
static CypherResultSet *exec_create_procedure(CypherPlanCreateProcedure *cp,
                                              CypherExecContext *ctx);
static CypherResultSet *exec_drop_procedure(CypherPlanDropProcedure *dp,
                                            CypherExecContext *ctx);
static CypherResultSet *exec_analyze_graph(CypherPlanAnalyzeGraph *ag,
                                           CypherExecContext *ctx);
static CypherResultSet *exec_use_graph(CypherPlanUseGraph *ug,
                                       CypherExecContext *ctx);
static CypherResultSet *cypher_exec_plan_inner(CypherPlanNode *plan,
                                               CypherExecContext *ctx);

/* ============================================================================
 * Result Set Operations
 * ============================================================================ */

void
cypher_rs_init(CypherResultSet *rs)
{
    rs->rows = NULL;
    rs->row_count = 0;
    rs->row_capacity = 0;
    rs->pre_sorted = false;
    rs->window_row_numbers = NULL;
    rs->window_ranks = NULL;
    rs->window_dense_ranks = NULL;
    rs->has_window_values = false;
}

/*
 * Grow rs->rows to hold at least n rows.  Every rows-array allocation
 * goes through here: the array is the one executor allocation that
 * scales with result cardinality, and plain palloc's MaxAllocSize cap
 * (1 GB) sits far below what plexaridb.cypher_max_result_rows permits
 * (100M rows * 32 bytes).  Huge allocation lifts the cap; the guards
 * that bound runaway queries are the row-count and memory-byte checks
 * in cypher_rs_add_row.
 */
void
cypher_rs_reserve(CypherResultSet *rs, uint64 n)
{
    Size        bytes;

    if (n <= (uint64) rs->row_capacity)
        return;

    /* row_count/row_capacity are int throughout the executor; refuse
     * past the type's range rather than wrapping. */
    if (n > (uint64) PG_INT32_MAX)
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("cypher result set cannot hold more than %d rows",
                        PG_INT32_MAX),
                 PDB_ERRDETAIL(PDB_ERR_LIMIT_RESULT_ROWS),
                 errhint("Add LIMIT or aggregate earlier to reduce the "
                         "intermediate result size.")));

    bytes = mul_size((Size) n, sizeof(CypherExecRow));
    if (rs->rows)
        rs->rows = repalloc_huge(rs->rows, bytes);
    else
        rs->rows = MemoryContextAllocHuge(CurrentMemoryContext, bytes);
    rs->row_capacity = (int) n;
}

/*
 * Release row slots beyond n.  The array may be huge-allocated, and n
 * slots can still exceed MaxAllocSize, so the huge repalloc is
 * required on the shrink side too.
 */
void
cypher_rs_shrink(CypherResultSet *rs, int n)
{
    if (n <= 0 || n >= rs->row_capacity)
        return;
    rs->rows = repalloc_huge(rs->rows,
                             mul_size((Size) n, sizeof(CypherExecRow)));
    rs->row_capacity = n;
}

/* Rows added to any result set since the memory guard last ran. */
static uint32 rs_rows_since_memory_check = 0;

void
cypher_rs_add_row(CypherResultSet *rs, CypherExecRow *row)
{
    /* Guard against row explosion (DoS via UNWIND/Cartesian products) */
    if (plexaridb_cypher_max_result_rows > 0 &&
        rs->row_count >= plexaridb_cypher_max_result_rows)
    {
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("query exceeded maximum result row limit (%d)",
                        plexaridb_cypher_max_result_rows),
                 PDB_ERRDETAIL(PDB_ERR_LIMIT_RESULT_ROWS),
                 errhint("Reduce UNWIND/Cartesian product size or increase "
                         "plexaridb.cypher_max_result_rows.")));
    }

    /*
     * Memory-byte guard: every 1024 rows, check if the current memory
     * context has exceeded the effective budget.  This catches
     * Cartesian-product + COLLECT and ORDER BY buffering that would
     * otherwise OOM before PostgreSQL's own palloc guard can react --
     * and because cypher_rs_reserve huge-allocates the rows array,
     * this guard (with the row-count one) IS the boundary: nothing
     * else stops a runaway materialization before the OOM killer.
     *
     * The rows are counted across every result set, not each set's own:
     * the check walks every context below the current one, so it must
     * not run at each small set's first row.  An UNWIND that probes a key
     * per row builds one small result set per row.
     */
    if (++rs_rows_since_memory_check >= 1024)
    {
        int  budget_mb = pdb_effective_memory_budget_mb();
        Size mem_used = MemoryContextMemAllocated(CurrentMemoryContext, true);
        Size mem_limit = (Size) budget_mb * 1024UL * 1024UL;

        rs_rows_since_memory_check = 0;

        if (mem_used > mem_limit)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("query memory usage (%zu MB) exceeds "
                            "the memory budget (%d MB)",
                            mem_used / (1024 * 1024), budget_mb),
                     PDB_ERRDETAIL(PDB_ERR_LIMIT_MEMORY),
                     errhint("Add LIMIT or reduce Cartesian products. The "
                             "budget is plexaridb.max_memory_mb, or "
                             "auto-detected from available memory and "
                             "plexaridb.memory_safety_factor when 0.")));
    }

    if (rs->row_count >= rs->row_capacity)
        cypher_rs_reserve(rs, rs->row_capacity == 0 ? 64 :
                              (uint64) rs->row_capacity * 2);

    rs->rows[rs->row_count++] = *row;
}

void
cypher_row_init(CypherExecRow *row, int slot_count)
{
    row->values = palloc0(slot_count * sizeof(Datum));
    row->nulls = palloc(slot_count * sizeof(bool));
    memset(row->nulls, 1, slot_count * sizeof(bool));  /* all null initially */
    row->slot_count = slot_count;
    row->agg_output_base = 0;
    row->agg_output_count = 0;
}

CypherExecRow
cypher_row_copy(CypherExecRow *src)
{
    return cypher_row_copy_skip(src, NULL, 0);
}

CypherExecRow
cypher_row_copy_skip(CypherExecRow *src,
                     const int *skip_slots, int skip_count)
{
    CypherExecRow dst;
    int i, s;

    dst.slot_count = src->slot_count;
    dst.values = palloc(src->slot_count * sizeof(Datum));
    dst.nulls = palloc(src->slot_count * sizeof(bool));
    dst.agg_output_base = src->agg_output_base;
    dst.agg_output_count = src->agg_output_count;
    memcpy(dst.nulls, src->nulls, src->slot_count * sizeof(bool));

    for (i = 0; i < src->slot_count; i++)
    {
        /* A slot in the caller's skip list is left unset: the caller
         * overwrites it, so copying its value would be wasted. */
        bool skip = false;
        for (s = 0; s < skip_count; s++)
        {
            if (skip_slots[s] == i) { skip = true; break; }
        }
        if (skip)
        {
            dst.values[i] = (Datum) 0;
            dst.nulls[i] = true;
            continue;
        }

        if (src->nulls[i] || DatumGetPointer(src->values[i]) == NULL)
        {
            dst.values[i] = (Datum) 0;
            dst.nulls[i] = true;
        }
        else
        {
            /* Share the parent's datum.  Every result set lives until
             * the statement's execution context is deleted (nothing
             * frees one earlier) and a JSONB datum is never modified in
             * place once built, so a child row referencing its parent's
             * value is safe.  A deep copy here would cost every emitted
             * row the whole size of every carried value: a large list
             * carried through a large expansion multiplies into
             * gigabytes held to the end of the statement.  The size
             * guard stays on the value itself. */
            Jsonb *jb = DatumGetJsonbP(src->values[i]);
            Size   sz = VARSIZE(jb);

            if (plexaridb_cypher_max_datum_size_mb > 0 &&
                sz > (Size) plexaridb_cypher_max_datum_size_mb * 1024UL * 1024UL)
                ereport(ERROR,
                        (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                         errmsg("property value size (%zu MB) exceeds "
                                "plexaridb.cypher_max_datum_size_mb (%d MB)",
                                sz / (1024 * 1024),
                                plexaridb_cypher_max_datum_size_mb),
                         PDB_ERRDETAIL(PDB_ERR_LIMIT_DATUM_SIZE),
                         errhint("Reduce property size or increase "
                                 "plexaridb.cypher_max_datum_size_mb.")));

            dst.values[i] = src->values[i];
            dst.nulls[i] = false;
        }
    }

    return dst;
}

/* ============================================================================
 * ScanNodes: Scan pdb_nodes table
 * ============================================================================ */


static int  scan_append_spi_rows(CypherResultSet *rs, CypherPlanScanNodes *scan,
                                 int slot_count, int max_rows);

/*
 * The audit of the NOT patterns pushed into a scan, under an audited scope:
 * each is a step from the scan's node, and its starts are the nodes the
 * scan reads before the NOT patterns apply -- `scan_sql`, the scan's query
 * up to them (node_id first) -- whatever else bounds the scan after.
 */
static void
scan_anti_join_audit(const CypherPlanScanNodes *scan, const char *scan_sql,
                     CypherExecContext *ctx)
{
    StringInfoData q;
    CypherAuditHop *hops;
    const char *var = "scan";
    const int64 *starts[1];
    int64      *ids;
    int         n = 0;
    uint64      k;
    int         ret;
    int         i;

    initStringInfo(&q);
    appendStringInfo(&q, "SELECT _aud.node_id FROM (%s) _aud", scan_sql);
    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "the ACL traversal audit's start query failed: %d", ret);
    ids = palloc(sizeof(int64) * Max(SPI_processed, 1));
    for (k = 0; k < SPI_processed; k++)
    {
        bool        isnull;
        Datum       d = SPI_getbinval(SPI_tuptable->vals[k], SPI_tuptable->tupdesc,
                                      1, &isnull);

        if (!isnull)
            ids[n++] = DatumGetInt64(d);
    }
    SPI_freetuptable(SPI_tuptable);

    hops = palloc0(sizeof(CypherAuditHop) * scan->anti_join_count);
    for (i = 0; i < scan->anti_join_count; i++)
    {
        hops[i].direction = scan->anti_join_directions[i];
        hops[i].edge_types = scan->anti_join_edge_types[i];
        hops[i].edge_type_count = scan->anti_join_edge_type_counts[i];
        hops[i].src_var = var;
        hops[i].dst_var = NULL;
    }
    starts[0] = ids;
    cypher_acl_audit_pattern(ctx, hops, scan->anti_join_count, &var, starts, &n, 1);
    pfree(hops);
    pfree(ids);
}

static CypherResultSet *
exec_scan_nodes(CypherPlanScanNodes *scan, CypherExecContext *ctx)
{
    CypherResultSet *rs;
    StringInfoData sql;
    StringInfoData probe_lf;        /* the ->> forms of the pushed predicates */
    int            probe_where_off = -1;
    int            probe_base_end = -1;
    int            probe_neq = 0;
    bool           probe_lf_ok = true;
    int ret;
    int            scan_hint_nest = 0;
    int i;
    int slot_count;
    /* An anchor's ids bound as $1 (scan_anchor_execute), or NULL. */
    int64         *anchor_ids = NULL;
    int            anchor_nids = 0;
    /* When lit_normalize=on rewrote `id(n) = N` to `id(n) = $param`, the
     * planner stored the param name in scan->node_id_param_name and left
     * scan->node_id_filter at -1.  effective_id_filter holds the literal
     * value resolved from either source — both the prepared point-get
     * fast path and the dynamic SQL path below probe by primary key
     * when it's >= 0.  When the value does not resolve to a non-negative
     * integer the filter stays unset and the scan runs without the id
     * pushdown; the Filter above keeps the id() predicate and decides
     * it. */
    int64 effective_id_filter;
    const char *scan_label;     /* the one plain label, or NULL */
    bool        scan_labelled;  /* any label at all */

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);

    slot_count = ctx->vars->count;
    if (slot_count == 0)
        slot_count = 1;

    effective_id_filter = scan->node_id_filter;
    scan_label = scan_one_plain_label(scan, &scan_labelled);
    if (effective_id_filter < 0 && scan->node_id_param_name != NULL
        && !ctx->params_null
        && DatumGetPointer(ctx->params) != NULL)
    {
        Datum field = cypher_jsonb_get_field(ctx->params,
                                             scan->node_id_param_name);
        if (DatumGetPointer(field) != NULL)
        {
            Jsonb *jb = DatumGetJsonbP(field);
            if (JsonContainerIsScalar(&jb->root))
            {
                JsonbIterator     *it = JsonbIteratorInit(&jb->root);
                JsonbValue         v;
                JsonbIteratorToken tok;

                while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
                {
                    if (tok == WJB_ELEM && v.type == jbvNumeric)
                    {
                        Datum int_d = DirectFunctionCall1(
                            numeric_int8,
                            NumericGetDatum(v.val.numeric));
                        int64 val = DatumGetInt64(int_d);
                        if (val >= 0)
                            effective_id_filter = val;
                        break;
                    }
                }
            }
        }
    }

    /* Under the store filter, a node by id is read and judged as every
     * other node of a hop the store answers is (cypher_visibility_fetch_node:
     * in the default graph, the caller's policies, the engine scope, the
     * label), not through SQL: the SQL would be planned in every statement
     * with the policies in it.  The same scan shapes as the kept lookup
     * below, the scope aside, which the filter applies; only while
     * row_security is on (else the SQL form answers or raises), and only
     * where the store answers. */
    if (effective_id_filter >= 0 && row_security &&
        (!scan_labelled || scan_label != NULL) &&
        scan->index_hint_property == NULL && !scan->scan_hint &&
        scan->inline_props == NULL && scan->scan_where_expr == NULL &&
        scan->anti_join_count == 0 && scan->spatial_box == NULL &&
        scan->id_subquery_sql == NULL &&
        scan->id_subquery_sql_param_name == NULL &&
        scan->id_list_filter == NULL &&
        scan->limit_hint <= 0)
    {
        struct GsVisibility *vis = cypher_exec_visibility(ctx);

        if (vis != NULL && cypher_visibility_store_ready(vis))
        {
            GsDeltaView *view = graph_store_delta_view_open(GetActiveSnapshot());
            char       *labels_csv;
            Datum       props;
            bool        props_null;
            int         got;

            got = cypher_visibility_fetch_node(vis, view, effective_id_filter, scan_label,
                                               &labels_csv, &props, &props_null);
            graph_store_delta_view_close(view);
            if (got == 1)
                scan_add_node_row(rs, scan, slot_count, effective_id_filter,
                                  labels_csv, props, props_null);
            return rs;
        }
    }

    /* Fast path: pure PointGet via prepared plan.
     * When the scan is a simple node_id lookup with no label or one plain
     * label, no inline props, no WHERE pushdown, no other filter (a
     * pattern predicate, a spatial box, an id subquery) and no LIMIT, use
     * a cached SPI_prepare plan to avoid parsing and planning the SQL on
     * every call.  Under a row policy that planning is the policy's too
     * (its sub-selects become init plans), so the dynamic SQL below costs
     * several times the kept plan; PostgreSQL's plan cache plans a kept
     * plan again when the role, row_security or a policy changes. */
    if (effective_id_filter >= 0 &&
        (!scan_labelled || scan_label != NULL) &&
        /* a USING INDEX hint adds its property's presence to the
         * dynamic SQL, and a USING SCAN hint its planner settings */
        scan->index_hint_property == NULL && !scan->scan_hint &&
        scan->inline_props == NULL && scan->scan_where_expr == NULL &&
        scan->anti_join_count == 0 && scan->spatial_box == NULL &&
        scan->id_subquery_sql == NULL &&
        scan->id_subquery_sql_param_name == NULL &&
        /* an id list beside the id narrows the dynamic SQL further */
        scan->id_list_filter == NULL &&
        /* skip_node_props does not bar it: the one row it reads carries
         * its properties, a value as correct as the minimal one */
        scan->limit_hint <= 0 &&
        /* A prepared plan carries no scope: none while one is set */
        !cypher_exec_scope_active(ctx))
    {
        Datum vals[3];
        char nulls[3] = {' ', ' ', ' '};
        Oid argtypes[3] = {INT4OID, INT8OID, TEXTOID};
        bool scoped = !(ctx->graph_id == 1 && pdb_use_junction_fastpath());
        SPIPlanPtr *slot = scan_label != NULL
            ? (scoped ? &spi_plan_pointget_label_scoped : &spi_plan_pointget_label_fast)
            : (scoped ? &spi_plan_pointget_scoped : &spi_plan_pointget_fast);

        if (*slot == NULL)
        {
            StringInfoData psql;

            initStringInfo(&psql);
            appendStringInfoString(&psql,
                "SELECT n.node_id, array_to_string(n.node_labels, ','), n.properties "
                "FROM pdb_nodes n WHERE n.node_id = $2");
            /* the label as the dynamic SQL renders it beside an id probe:
             * under IS TRUE, a recheck of the one row, not an index arm */
            if (scan_label != NULL)
                appendStringInfoString(&psql,
                    " AND ((n.node_labels @> ARRAY[$3]::text[]) IS TRUE)");
            if (scoped)
                cypher_scope_clause_param(&psql, "n", PDB_SCOPE_NODE, "$1", ctx);
            *slot = SPI_prepare(psql.data, scan_label != NULL ? 3 : 2, argtypes);
            pfree(psql.data);
            if (*slot)
                SPI_keepplan(*slot);
        }

        if (*slot)
        {
            vals[0] = Int32GetDatum(ctx->graph_id);
            vals[1] = Int64GetDatum(effective_id_filter);
            if (scan_label != NULL)
                vals[2] = CStringGetTextDatum(scan_label);
            ret = SPI_execute_plan(*slot, vals, nulls, true, 0);
            goto scan_process_results;
        }
        /* Fall through to dynamic SQL if prepare failed */
    }

    /* Build SQL query.  Use table alias when WHERE pushdown is active
     * so append_pushed_where_sql can reference _s.properties.
     * Skip node properties when variable is only used as
     * traversal anchor (no downstream property access). */
    initStringInfo(&sql);
    initStringInfo(&probe_lf);
    {
        const char *props_col = scan->skip_node_props
            ? "NULL::jsonb" : "properties";

        if (scan->scan_where_expr)
            appendStringInfo(&sql,
                "SELECT node_id, array_to_string(node_labels, ','), %s FROM pdb_nodes _s",
                props_col);
        else
            appendStringInfo(&sql,
                "SELECT node_id, array_to_string(node_labels, ','), %s FROM pdb_nodes",
                props_col);
    }

    /* The mapped probe (below) re-uses the SQL's base WHERE (scope,
     * labels, visibility, ACL) under a different predicate rendering:
     * record where it starts and where the pushed predicates begin. */
    probe_where_off = sql.len;

    /* Multi-graph filter.  "WHERE true" anchors the clause so the scope
     * predicate and all downstream filters attach as AND terms whether
     * or not the scope is elided. */
    {
        const char *alias = scan->scan_where_expr ? "_s" : "pdb_nodes";
        appendStringInfoString(&sql, " WHERE true");
        cypher_scope_clause(&sql, alias, PDB_SCOPE_NODE, ctx);
    }

    /* Evaluate inline props before the label clause: whether they carry
     * an id equality decides how that clause is rendered.  When inside
     * FOREACH, use the feed row so variable references resolve to the
     * iteration value. */
    {
        Datum inline_props_datum = (Datum) 0;
        bool  id_probe;
        int64 map_probe_id = 0;
        int64 *map_rids = NULL;
        int    map_nrids = 0;
        bool   map_resolved = false;

        if (scan->inline_props)
        {
            CypherExecRow dummy;

            if (ctx->foreach_feed_rs != NULL &&
                ctx->foreach_feed_rs->row_count > 0)
                dummy = ctx->foreach_feed_rs->rows[0];
            else
                cypher_row_init(&dummy, slot_count);
            inline_props_datum = cypher_eval_expr(scan->inline_props,
                                                  &dummy, ctx);
            pdb_reject_reserved_keys(inline_props_datum, "MATCH pattern");
        }

        /* A maximally selective probe: an id() pkey pushdown, or an inline
         * {id: N} whose PROPERTY the store's pairs or column, or a
         * uniqueness constraint's keys, resolved to the nodes holding it.
         * The map's id is resolved here, once, and the answer reused below.
         * An id nothing resolved is only a containment no index of
         * pdb_nodes answers: the label must stay indexable then, or the
         * scan reads every node of the graph. */
        id_probe = (effective_id_filter >= 0);
        if (DatumGetPointer(inline_props_datum) != NULL &&
            inline_map_id_value(inline_props_datum, &map_probe_id))
        {
            const char *probe_label = (scan->label_count == 1) ? scan->labels[0]
                : (scan->label_count == 0 && scan->label_or_group_count == 0
                   ? scan->label : NULL);

            if (probe_label != NULL && pdb_ctx_store_narrows_named(ctx))
            {
                /* Inside a named graph the nodes holding the property in
                 * every graph narrow the text, whose scope clause tests the
                 * graph's membership.  A constraint's keys are the default
                 * graph's and are not asked here. */
                map_resolved = pdb_hot_id_probe_resolve_ex(probe_label, map_probe_id, true,
                                                           &map_rids, &map_nrids);
            }
            else if (probe_label != NULL && pdb_ctx_graph(ctx) == 1)
            {
                /* The store's nodes holding the property narrow a text that
                 * keeps its scope clause, so they are asked for wherever
                 * the store may narrow, beside a named graph included. */
                if (pdb_ctx_store_narrows(ctx))
                    map_resolved = pdb_hot_id_probe_resolve(probe_label, map_probe_id,
                                                            &map_rids, &map_nrids);
                /* The store declined, or may not narrow here: a
                 * uniqueness constraint's keys of `id`, when they are known
                 * whole in this snapshot.  Their ids are the nodes holding
                 * the property, as the probe's are, read under the snapshot
                 * the scan runs under; the scan's text keeps its scope
                 * clause. */
                if (!map_resolved)
                    map_resolved = pdb_graph_constraints_key_nodes(1, probe_label, "id",
                                                                   false, NULL, map_probe_id,
                                                                   &map_rids, &map_nrids);
            }
            if (map_resolved)
                id_probe = true;
            else if (plexaridb_log_expand_sql)
                elog(LOG, "pdb_scan_sql[id/label]: the id resolved nothing; the label stays indexable");
        }

    /* Label filters.  Built into a buffer so the id-probe case can wrap
     * the whole clause in IS TRUE: a BooleanTest is not an indexable
     * clause, so the planner keeps the label as a RECHECK over the
     * probe's handful of rows instead of a bitmap arm, which would read
     * every index entry of a large label to intersect it with those few
     * rows.  Without the probe the parenthesized form is flattened by
     * the planner and plans as an ordinary label conjunct. */
    {
        StringInfoData lbuf;

        initStringInfo(&lbuf);
        appendStringInfoString(&lbuf, "true");

    if (scan->label_or_group_count > 0)
    {
        /* DNF label expression: OR of AND-groups */
        int gi;
        appendStringInfoString(&lbuf, " AND (");
        for (gi = 0; gi < scan->label_or_group_count; gi++)
        {
            if (gi > 0)
                appendStringInfoString(&lbuf, " OR ");
            append_label_cont_bare(&lbuf, "node_labels",
                                   scan->label_or_groups[gi],
                                   scan->label_or_group_sizes[gi]);
        }
        appendStringInfoChar(&lbuf, ')');
    }
    else if (scan->label_count > 0)
        append_label_filter(&lbuf, "node_labels", scan->labels, scan->label_count);
    else if (scan->label)
    {
        char *q = quote_literal_cstr(scan->label);
        append_label_cont_and(&lbuf, "node_labels", q);
        pfree(q);
    }

        if (lbuf.len > (int) strlen("true"))
        {
            if (id_probe)
                appendStringInfo(&sql, " AND ((%s) IS TRUE)", lbuf.data);
            else
                appendStringInfo(&sql, " AND (%s)", lbuf.data);
        }
        pfree(lbuf.data);
    }

    /* Inline property filters from the pattern, e.g. (n:Person
     * {name: 'Alice'}) -- @> containment for GIN-indexable lookups,
     * evaluated once above.  An integer id's property arm is resolved
     * from a registered hot column when provable, replacing the GIN
     * containment whose value entries collide across keys. */
    /* The store's value-sorted pairs: an equality on a registered key of
     * the label's type resolves to node ids here, inside the base WHERE
     * the mapped probe splices, with the predicate kept as the check.
     * Not beside an id probe or an id list: those already name the
     * rows. */
    /* A uniqueness constraint's keys of that key answer where the store
     * cannot, in the default graph of any catalog: they narrow this SQL,
     * which carries the scope clause itself.  The store's pairs narrow it
     * the same way, in the default graph of any catalog
     * (pdb_ctx_store_narrows), and inside a named graph with the nodes of
     * every graph and no constraint's keys (pdb_ctx_store_narrows_named). */
    if (!id_probe && effective_id_filter < 0 && scan->id_list_filter == NULL &&
        scan->label_or_group_count == 0 &&
        (pdb_ctx_graph(ctx) == 1 || pdb_ctx_store_narrows_named(ctx)))
    {
        bool        named = pdb_ctx_store_narrows_named(ctx);

        const char *plabel = (scan->label_count == 1) ? scan->labels[0]
            : (scan->label_count == 0 ? scan->label : NULL);

        if (plabel != NULL)
        {
            int64       only_id;

            /* A map of `id` alone takes the constraint's keys below, in the
             * anchor's form, not here. */
            (void) scan_pairs_resolve_append_ex(&sql, "node_id", NULL, plabel,
                                                inline_props_datum,
                                                scan->scan_where_expr,
                                                named || pdb_ctx_store_narrows(ctx),
                                                DatumGetPointer(inline_props_datum) == NULL ||
                                                !jsonb_inline_is_only_int_id(DatumGetJsonbP(inline_props_datum),
                                                                             &only_id),
                                                named);
        }
    }
    probe_base_end = sql.len;
    if (DatumGetPointer(inline_props_datum) != NULL)
    {
        Jsonb *jb = DatumGetJsonbP(inline_props_datum);
        int64 probe_id2 = map_probe_id;
        int64 *rids = map_rids;
        int    nrids = map_nrids;
        bool   resolved = map_resolved;
        int    lf_n = 0;

        if (!append_jsonb_inline_extract_filter(&probe_lf,
                                                scan->scan_where_expr ? "_s" : "pdb_nodes",
                                                jb, &lf_n))
            probe_lf_ok = false;
        probe_neq += lf_n;

        /* The anchor's kept form: a map of the id alone, resolved, on a
         * scan with nothing that splices or extends the text (no WHERE,
         * id list, id subquery, spatial filter, anti-join, sort, limit,
         * skip, or index or scan hint).  The ids are the dynamic form's
         * own list -- the nodes the probe found holding the PROPERTY, never
         * the map's value -- named $1 (an empty list answers no rows); the
         * probe below never runs for a map with an id, so no other branch
         * sees the parameter. */
        {
            int64       only_id;

            if (resolved && effective_id_filter < 0 &&
                scan->scan_where_expr == NULL &&
                scan->id_list_filter == NULL &&
                scan->id_subquery_sql == NULL &&
                scan->id_subquery_sql_param_name == NULL &&
                scan->spatial_box == NULL &&
                scan->anti_join_count == 0 &&
                scan->sort_hint_count == 0 &&
                scan->limit_hint <= 0 && scan->skip_hint <= 0 &&
                scan->index_hint_property == NULL && !scan->scan_hint &&
                jsonb_inline_is_only_int_id(jb, &only_id) &&
                only_id == probe_id2)
            {
                int         ri;

                anchor_ids = palloc(sizeof(int64) * (nrids + 1));
                for (ri = 0; ri < nrids; ri++)
                    anchor_ids[anchor_nids++] = rids[ri];
                appendStringInfoString(&sql, " AND node_id = ANY($1)");
            }
            else
                append_jsonb_inline_filter_ex(&sql, NULL, jb, rids, nrids,
                                              resolved);
        }
        if (rids)
            pfree(rids);
    }
    }

    /* Primary key pushdown: WHERE node_id = X for O(1) index lookup.
     * effective_id_filter holds either the literal scan->node_id_filter
     * or the value resolved from scan->node_id_param_name above. */
    if (effective_id_filter >= 0)
        appendStringInfo(&sql, " AND node_id = %ld",
                         (long) effective_id_filter);

    /* Multi-ID primary key pushdown: WHERE node_id IN (X,Y,Z).
     * Uses primary key index for efficient multi-ID lookup instead of
     * full table scan + C-side id() function evaluation. */
    if (scan->id_list_filter && scan->id_list_count > 0)
    {
        int i;
        appendStringInfoString(&sql, " AND node_id IN (");
        for (i = 0; i < scan->id_list_count; i++)
        {
            if (i > 0)
                appendStringInfoChar(&sql, ',');
            appendStringInfo(&sql, "%ld",
                             (long) scan->id_list_filter[i]);
        }
        appendStringInfoChar(&sql, ')');
    }

    /* Cross-engine: WHERE id(n) [NOT] IN pdb_sql('SELECT ...').
     * Inline the caller's subquery directly into the scan SQL so
     * Postgres handles the semi-/anti-join with its own index/cardinality
     * machinery — single plan, single execution.  Text source: either
     * the literal arg captured by try_push_id_predicate, or a $param
     * resolved from ctx->params at this point. */
    append_scan_id_subquery(&sql, scan, "node_id");

    /* Add pushed WHERE predicates from planner (e.g. WHERE n.name = 'Alice').
     * Use composite containment to merge multiple equality conditions into
     * a single GIN-indexable @> check. */
    if (scan->scan_where_expr)
    {
        int lf_n = 0;

        append_composite_where_sql_ex(&sql, "_s", scan->scan_where_expr, ctx);
        append_composite_where_sql_lf(&probe_lf, "_s", scan->scan_where_expr, ctx, &lf_n);
        probe_neq += lf_n;
    }

    /* Geospatial pre-filter on the scanned node, under the alias the
     * FROM above gives it. */
    if (scan->spatial_box)
        cypher_append_spatial_box_sql(&sql, scan->scan_where_expr ? "_s" : "pdb_nodes",
                                      scan->spatial_box);

    /* Anti-join pushdown: NOT EXISTS subqueries pushed from
     * WHERE NOT EXISTS { (n)-[:TYPE]->(:Label) } into the scan SQL.
     * Enables PostgreSQL anti-join instead of per-row SPI SubPlan. */
    if (scan->anti_join_count > 0)
    {
        const char *node_col = scan->scan_where_expr ? "_s.node_id" : "node_id";

        /* Under an audited scope each NOT pattern is a step from the nodes
         * the scan reads before it applies: audited from them, as the
         * pattern evaluated per row would be. */
        if (cypher_exec_scope_audited(ctx))
            scan_anti_join_audit(scan, sql.data, ctx);
        append_scan_anti_joins(&sql, scan, node_col, ctx);
    }

    /* A single sort key with a limit over a labeled scan whose key is an
     * int64 column the store's build proved numeric runs as NULL-safe arms
     * over the store's value-sorted pairs (graph_store_pairs_topk). */
    if (plexaridb_scan_topk_index &&
        scan->sort_hint_count == 1 && scan->limit_hint > 0 &&
        effective_id_filter < 0 && scan->id_list_filter == NULL &&
        scan->id_subquery_sql == NULL &&
        scan->id_subquery_sql_param_name == NULL &&
        scan->label_or_group_count == 0 && !scan->scan_hint &&
        scan->sort_hints[0].expr != NULL &&
        scan->sort_hints[0].expr->ast_expr != NULL &&
        scan->sort_hints[0].expr->ast_expr->tag == CYP_AST_PROP_ACCESS)
    {
        const char *lbl = (scan->label_count == 1) ? scan->labels[0]
                        : (scan->label_count == 0 ? scan->label : NULL);
        CypherAstPropAccess *pa0 =
            (CypherAstPropAccess *) scan->sort_hints[0].expr->ast_expr;

        if (lbl != NULL && pa0->prop_name != NULL && pdb_ctx_default_graph(ctx))
        {
            /* The ids are the first `need` untouched base values plus
             * every touched node of the label, a superset the arm's
             * ORDER BY ... LIMIT narrows.  One more arm reads the nodes
             * whose key is null: ->> reads a JSON null and a missing key
             * alike as NULL, and Cypher sorts nulls last ascending and
             * first descending. */
            bool    desc = !scan->sort_hints[0].ascending;
            int     need = scan->limit_hint +
                           (scan->skip_hint > 0 ? scan->skip_hint : 0);
            int64  *tids = NULL;
            int     tn = 0;

            if (graph_store_pairs_topk(lbl, pa0->prop_name, need, desc, &tids, &tn))
            {
                const char *adot = scan->scan_where_expr ? "_s." : "";
                char *qk = quote_literal_cstr(pa0->prop_name);
                int   got = 0, arm, ti;
                StringInfoData a_idx, a_null;
                const char *arms[2];
                char *vkey = psprintf("(%sproperties->%s)", adot, qk);

                initStringInfo(&a_idx);
                if (tn == 0)
                    appendStringInfoString(&a_idx, " AND false");
                else
                {
                    appendStringInfoString(&a_idx, " AND node_id IN (");
                    for (ti = 0; ti < tn; ti++)
                        appendStringInfo(&a_idx, "%s%lld", ti > 0 ? "," : "",
                                         (long long) tids[ti]);
                    appendStringInfoChar(&a_idx, ')');
                }
                appendStringInfo(&a_idx,
                    " AND (%sproperties->>%s) IS NOT NULL ORDER BY ",
                    adot, qk);
                cypher_append_sql_order_key(&a_idx, vkey, desc);
                pfree(vkey);
                /* The null arm. */
                initStringInfo(&a_null);
                appendStringInfo(&a_null,
                    " AND (%sproperties->>%s) IS NULL", adot, qk);
                arms[0] = desc ? a_null.data : a_idx.data;
                arms[1] = desc ? a_idx.data : a_null.data;
                pfree(qk);
                if (tids)
                    pfree(tids);

                for (arm = 0; arm < 2 && got < need; arm++)
                {
                    StringInfoData asql;

                    initStringInfo(&asql);
                    appendStringInfoString(&asql, sql.data);
                    appendStringInfoString(&asql, arms[arm]);
                    appendStringInfo(&asql, " LIMIT %d", need - got);
                    if (plexaridb_log_expand_sql)
                        elog(LOG, "pdb_scan_sql[topk_pairs/arm%d]: %s", arm, asql.data);
                    ret = SPI_execute(asql.data, true, 0);
                    pfree(asql.data);
                    if (ret != SPI_OK_SELECT)
                        break;
                    got += scan_append_spi_rows(rs, scan, slot_count, need - got);
                }
                pfree(a_idx.data);
                pfree(a_null.data);
                pfree(sql.data);
                if (scan->skip_hint > 0 && rs->row_count > 0)
                {
                    int drop = scan->skip_hint < rs->row_count ? scan->skip_hint
                                                               : rs->row_count;

                    memmove(rs->rows, rs->rows + drop,
                            (size_t) (rs->row_count - drop) * sizeof(CypherExecRow));
                    rs->row_count -= drop;
                }
                rs->pre_sorted = true;
                return rs;
            }
        }
    }

    /* ORDER BY pushdown: append ORDER BY when sort hints are available.
     * This lets PostgreSQL use covering B-tree indexes for WHERE + ORDER BY
     * and top-N heapsort instead of materializing + qsort in C. */
    if (scan->sort_hint_count > 0)
    {
        const char *alias = scan->scan_where_expr ? "_s" : "";
        int si;

        appendStringInfoString(&sql, " ORDER BY ");
        for (si = 0; si < scan->sort_hint_count; si++)
        {
            CypherAstPropAccess *pa;

            if (si > 0)
                appendStringInfoString(&sql, ", ");

            pa = (CypherAstPropAccess *) scan->sort_hints[si].expr->ast_expr;
            /* The jsonb value (->, not ->> text) in Cypher's order: with a
             * LIMIT the SQL chooses the rows, so its order must be the
             * executor's (cypher_append_sql_order_key). */
            {
                char *q = quote_literal_cstr(pa->prop_name);
                char *key = alias[0]
                    ? psprintf("(%s.properties->%s)", alias, q)
                    : psprintf("(properties->%s)", q);

                cypher_append_sql_order_key(&sql, key,
                                            !scan->sort_hints[si].ascending);
                pfree(key);
                pfree(q);
            }
        }
    }

    /* USING INDEX hint: add property existence check (GIN-indexable).
     * properties ? 'prop_name' encourages PostgreSQL to use a GIN index
     * on the properties column if one exists. */
    if (scan->index_hint_property)
        appendStringInfo(&sql, " AND properties ? %s",
                         quote_literal_cstr(scan->index_hint_property));

    /* LIMIT pushdown: append SQL LIMIT if planner set a hint */
    if (scan->limit_hint > 0)
        appendStringInfo(&sql, " LIMIT %d", scan->limit_hint);

    /* SKIP → OFFSET pushdown.  When the planner detected
     * Limit → Skip → ScanNodes with no Sort in between, skip_hint holds
     * the SKIP value.  Push as OFFSET to let PostgreSQL skip rows in the
     * index scan rather than materializing and discarding in C. */
    if (scan->skip_hint > 0)
        appendStringInfo(&sql, " OFFSET %d", scan->skip_hint);

    /* USING SCAN hint: temporarily disable index scans so PostgreSQL
     * uses a sequential scan for this query. */
    if (scan->scan_hint)
    {
        /* For this scan's statement only: the settings are saved in a
         * nesting level of their own and the caller's values come back
         * when the statement has run. */
        scan_hint_nest = NewGUCNestLevel();
        (void) set_config_option("enable_indexscan", "off", PGC_USERSET,
                                 PGC_S_SESSION, GUC_ACTION_SAVE, true, 0, false);
        (void) set_config_option("enable_bitmapscan", "off", PGC_USERSET,
                                 PGC_S_SESSION, GUC_ACTION_SAVE, true, 0, false);
    }

    /* The mapped probe.  A pushed equality renders as GIN containment,
     * and for a value that is frequent across the table PostgreSQL reads
     * its whole posting list before the LIMIT; the label bitmap plus a
     * filter answers the same page in a fraction of that, but reads the
     * whole label when the value is rare.
     * Neither side has a per-value statistic, so on a small label the
     * executor probes: the label's first K rows filtered by the ->>
     * forms.  A full page is the answer; an unlimited scan whose probe
     * hit rate reaches the threshold takes the label-filter form of the
     * full scan; otherwise the containment SQL runs. */
    if (probe_lf_ok && probe_neq > 0 && anchor_ids == NULL &&
        probe_where_off >= 0 && probe_base_end > probe_where_off &&
        effective_id_filter < 0 &&
        pdb_scan_probe_eligible(scan) &&
        (scan->limit_hint <= 0 ||
         (int64) scan->limit_hint + (scan->skip_hint > 0 ? scan->skip_hint : 0) <= SCAN_PROBE_K))
    {
        const char *props_col = scan->skip_node_props ? "NULL::jsonb" : "properties";
        const char *in_alias = scan->scan_where_expr ? " _s" : "";
        const char *out_alias = scan->scan_where_expr ? "_s" : "pdb_nodes";
        const int   K = SCAN_PROBE_K;
        StringInfoData psql;
        bool        resolved = false;

        initStringInfo(&psql);
        appendStringInfo(&psql,
            "SELECT node_id, array_to_string(node_labels, ','), %s FROM (SELECT * FROM pdb_nodes%s",
            props_col, in_alias);
        appendBinaryStringInfo(&psql, sql.data + probe_where_off,
                               probe_base_end - probe_where_off);
        appendStringInfo(&psql, " LIMIT %d) %s WHERE true", K, out_alias);
        appendBinaryStringInfo(&psql, probe_lf.data, probe_lf.len);
        if (scan->limit_hint > 0)
            appendStringInfo(&psql, " LIMIT %d", scan->limit_hint);
        if (scan->skip_hint > 0)
            appendStringInfo(&psql, " OFFSET %d", scan->skip_hint);

        if (scan->limit_hint > 0)
        {
            /* a full page from the probe is the answer */
            scan_probe_count++;
            ret = SPI_execute(psql.data, true, 0);
            if (ret == SPI_OK_SELECT && (int64) SPI_processed >= scan->limit_hint)
            {
                resolved = true;
                scan_probe_hit_count++;
            }
            else if (ret == SPI_OK_SELECT)
                SPI_freetuptable(SPI_tuptable);
        }
        else if (pdb_scan_probe_prefers_label_filter(scan, in_alias,
                                                     sql.data + probe_where_off,
                                                     probe_base_end - probe_where_off,
                                                     out_alias,
                                                     probe_lf.data, probe_lf.len))
        {
            /* frequent enough: the whole label under the filter */
            StringInfoData fsql;

            initStringInfo(&fsql);
            appendBinaryStringInfo(&fsql, sql.data, probe_base_end);
            appendBinaryStringInfo(&fsql, probe_lf.data, probe_lf.len);
            ret = SPI_execute(fsql.data, true, 0);
            pfree(fsql.data);
            resolved = (ret == SPI_OK_SELECT);
        }
        if (!resolved)
            ret = SPI_execute(sql.data, true, 0);
        pfree(psql.data);
        pfree(probe_lf.data);
        pfree(sql.data);
        goto scan_process_results;
    }
    pfree(probe_lf.data);

    if (anchor_ids != NULL)
    {
        ScanAnchorBatch *ab = ctx->anchor_batch;

        /* A batching product's scan: the query is the chunk's, run once
         * for every row by the product. */
        if (ab != NULL && ab->scan == scan &&
            (ab->text == NULL || strcmp(ab->text, sql.data) == 0))
        {
            scan_anchor_record(ab, sql.data, anchor_ids, anchor_nids);
            pfree(anchor_ids);
            pfree(sql.data);
            if (scan->scan_hint)
                AtEOXact_GUC(true, scan_hint_nest);
            return rs;
        }
        ret = scan_anchor_execute(sql.data, anchor_ids, anchor_nids);
        pfree(anchor_ids);
    }
    else
        ret = SPI_execute(sql.data, true, 0);
    pfree(sql.data);

scan_process_results:

    /* The statement has run: the caller's scan settings come back.  The
     * rows are in the tuple table already. */
    if (scan->scan_hint)
        AtEOXact_GUC(true, scan_hint_nest);

    if (ret != SPI_OK_SELECT)
        return rs;

    /* Mark as pre-sorted when ORDER BY was pushed to SQL,
     * so parent Sort can skip redundant qsort. */
    if (scan->sort_hint_count > 0)
        rs->pre_sorted = true;

    /* Pre-allocate row buffer to SPI_processed when known.  Avoids
     * 4-7 repalloc rounds for moderate-size result sets (the default
     * grow strategy doubles from 64). */
    if (SPI_processed > 0 && rs->row_capacity == 0)
        cypher_rs_reserve(rs, SPI_processed);

    /* Process results */
    for (i = 0; i < (int) SPI_processed; i++)
    {
        bool isnull;
        int64 node_id;
        char *node_type;
        Datum props;
        bool props_null;

        CHECK_FOR_INTERRUPTS();

        node_id = DatumGetInt64(
            SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc,
                          1, &isnull));

        node_type = SPI_getvalue(SPI_tuptable->vals[i],
                                 SPI_tuptable->tupdesc, 2);
        props = SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc,
                              3, &props_null);

        scan_add_node_row(rs, scan, slot_count, node_id, node_type, props, props_null);

        if (node_type)
            pfree(node_type);
    }

    /* The rows are built (the node object is a copy, not a reference into
     * the result): the result goes now.  Kept, it lives until the
     * statement's SPI_finish -- one table a call, and an UNWIND that
     * probes a key per row makes thousands. */
    SPI_freetuptable(SPI_tuptable);

    return rs;
}

/* ============================================================================
 * ANN Search: Vector similarity search via pdb_vector_search()
 *
 * Optimizer-injected plan node that replaces ScanNodes when the query
 * contains ORDER BY cosineSimilarity/euclideanDistance DESC LIMIT k.
 * Routes to HNSW index when available, falls back to SIMD brute-force.
 * ============================================================================ */

/* ============================================================================
 * WHEN/ELSE — Conditional query composition (Cypher 25)
 *
 * For each input row, evaluate condition. If true, feed row to THEN branch;
 * if false, feed to ELSE branch. Results are combined.
 * ============================================================================ */

static CypherResultSet *
exec_when_else(CypherPlanWhenElse *we, CypherExecContext *ctx)
{
    CypherResultSet *child_rs = NULL;
    CypherResultSet *rs;
    int outer_slot_count;
    int i, j, k;

    if (we->base.child)
        child_rs = cypher_exec_plan(we->base.child, ctx);

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    outer_slot_count = ctx->vars->count;

    if (child_rs == NULL)
    {
        /*
         * No preceding clauses — evaluate condition once (standalone).
         * Use a dummy empty row for condition evaluation.
         */
        CypherExecRow dummy;
        CypherResultSet *branch_rs;
        bool cond_true;

        cypher_row_init(&dummy, outer_slot_count);
        cond_true = cypher_eval_expr_bool(we->condition->ast_expr,
                                           &dummy, ctx);

        if (cond_true)
            branch_rs = cypher_exec_plan(we->then_plan, ctx);
        else if (we->else_plan)
            branch_rs = cypher_exec_plan(we->else_plan, ctx);
        else
            return rs;  /* no ELSE, condition false — empty result */

        if (branch_rs == NULL)
            return rs;

        /* Map branch results to outer slots */
        for (j = 0; j < branch_rs->row_count; j++)
        {
            CypherExecRow mapped;
            cypher_row_init(&mapped, outer_slot_count);

            for (k = 0; k < we->return_count; k++)
            {
                int outer_slot = we->return_slots[k];
                int inner_slot = we->return_inner_slots[k];

                if (outer_slot >= 0 && outer_slot < outer_slot_count &&
                    inner_slot >= 0 && inner_slot < branch_rs->rows[j].slot_count)
                {
                    if (!branch_rs->rows[j].nulls[inner_slot])
                    {
                        mapped.values[outer_slot] = branch_rs->rows[j].values[inner_slot];
                        mapped.nulls[outer_slot] = false;
                    }
                }
            }
            cypher_rs_add_row(rs, &mapped);
        }
        return rs;
    }

    /* Per-row dispatch: partition rows by condition, execute each branch */
    {
        /* The branch feeds outlive any frame a caught error unwinds */
        CypherResultSet *then_feed = palloc(sizeof(CypherResultSet));
        CypherResultSet *else_feed = palloc(sizeof(CypherResultSet));
        CypherResultSet *then_rs = NULL, *else_rs = NULL;
        int *row_branch;  /* 0 = then, 1 = else */

        cypher_rs_init(then_feed);
        cypher_rs_init(else_feed);
        row_branch = palloc(child_rs->row_count * sizeof(int));

        /* Partition input rows */
        for (i = 0; i < child_rs->row_count; i++)
        {
            CHECK_FOR_INTERRUPTS();
            if (cypher_eval_expr_bool(we->condition->ast_expr,
                                       &child_rs->rows[i], ctx))
            {
                cypher_rs_add_row(then_feed, &child_rs->rows[i]);
                row_branch[i] = 0;
            }
            else
            {
                cypher_rs_add_row(else_feed, &child_rs->rows[i]);
                row_branch[i] = 1;
            }
        }

        /* Execute THEN branch if there are rows */
        if (then_feed->row_count > 0)
        {
            CypherResultSet *saved_feed = ctx->foreach_feed_rs;
            ctx->foreach_feed_rs = then_feed;
            then_rs = cypher_exec_plan(we->then_plan, ctx);
            ctx->foreach_feed_rs = saved_feed;
        }

        /* Execute ELSE branch if there are rows */
        if (else_feed->row_count > 0 && we->else_plan)
        {
            CypherResultSet *saved_feed = ctx->foreach_feed_rs;
            ctx->foreach_feed_rs = else_feed;
            else_rs = cypher_exec_plan(we->else_plan, ctx);
            ctx->foreach_feed_rs = saved_feed;
        }

        /*
         * Combine results: for each input row, map from the appropriate
         * branch result. Since branches execute independently, this uses
         * positional mapping (row i in then_feed maps to row i in then_rs).
         */
        {
            int then_idx = 0, else_idx = 0;

            for (i = 0; i < child_rs->row_count; i++)
            {
                CypherResultSet *branch_rs;
                int branch_idx;
                CypherExecRow combined;

                if (row_branch[i] == 0)
                {
                    branch_rs = then_rs;
                    branch_idx = then_idx++;
                }
                else
                {
                    branch_rs = else_rs;
                    branch_idx = else_idx++;
                }

                cypher_row_init(&combined, outer_slot_count);

                /* Copy outer input row */
                for (k = 0; k < child_rs->rows[i].slot_count && k < outer_slot_count; k++)
                {
                    if (!child_rs->rows[i].nulls[k])
                    {
                        combined.values[k] = child_rs->rows[i].values[k];
                        combined.nulls[k] = false;
                    }
                }

                /* Overwrite with branch RETURN columns */
                if (branch_rs && branch_idx < branch_rs->row_count)
                {
                    for (k = 0; k < we->return_count; k++)
                    {
                        int outer_slot = we->return_slots[k];
                        int inner_slot = we->return_inner_slots[k];

                        if (outer_slot >= 0 && outer_slot < outer_slot_count &&
                            inner_slot >= 0 &&
                            inner_slot < branch_rs->rows[branch_idx].slot_count)
                        {
                            if (!branch_rs->rows[branch_idx].nulls[inner_slot])
                            {
                                combined.values[outer_slot] =
                                    branch_rs->rows[branch_idx].values[inner_slot];
                                combined.nulls[outer_slot] = false;
                            }
                        }
                    }
                }

                cypher_rs_add_row(rs, &combined);
            }
        }

        pfree(row_branch);
    }

    return rs;
}

/* The session narrows what a scan may see: the statement's scope (the
 * tenant, the label and edge-type lists, the node and edge predicates),
 * or a graph other than the default.  The vector
 * search ranks every stored embedding, so while either holds it declines
 * and the scan it stands in for -- which applies both -- runs as written. */
static bool
ann_scope_set(CypherExecContext *ctx)
{
    return cypher_exec_scope_active(ctx) || !pdb_ctx_default_graph(ctx);
}

typedef struct AnnRank
{
    int64       id;
    int         rank;
} AnnRank;

static int
ann_rank_by_id(const void *a, const void *b)
{
    int64       x = ((const AnnRank *) a)->id;
    int64       y = ((const AnnRank *) b)->id;

    return (x > y) - (x < y);
}

static int
ann_rank_by_rank(const void *a, const void *b)
{
    return ((const AnnRank *) a)->rank - ((const AnnRank *) b)->rank;
}

/* The k nearest of the rows that passed, in the search's order: ids[] is
 * the ranking, the rows hold the node at var_slot. */
static CypherResultSet *
ann_nearest_first(CypherResultSet *passed, const int64 *ids, int got,
                  int var_slot, int want)
{
    AnnRank    *by_id = palloc(got * sizeof(AnnRank));
    AnnRank    *rows = palloc(passed->row_count * sizeof(AnnRank));
    CypherResultSet *out = palloc0(sizeof(CypherResultSet));
    int         i;

    for (i = 0; i < got; i++)
    {
        by_id[i].id = ids[i];
        by_id[i].rank = i;
    }
    qsort(by_id, got, sizeof(AnnRank), ann_rank_by_id);
    for (i = 0; i < passed->row_count; i++)
    {
        CypherExecRow *row = &passed->rows[i];
        AnnRank     key = {0, 0};
        AnnRank    *hit = NULL;
        JsonbValue  v;

        rows[i].id = i;             /* the row's position */
        rows[i].rank = INT_MAX;
        if (var_slot >= 0 && var_slot < row->slot_count && !row->nulls[var_slot])
        {
            Jsonb      *jb = DatumGetJsonbP(row->values[var_slot]);

            if (JsonContainerIsObject(&jb->root) &&
                getKeyJsonValueFromContainer(&jb->root, PDB_KEY_SYS_ID,
                                             strlen(PDB_KEY_SYS_ID), &v) != NULL &&
                v.type == jbvNumeric)
            {
                key.id = DatumGetInt64(DirectFunctionCall1(numeric_int8,
                                                           NumericGetDatum(v.val.numeric)));
                hit = bsearch(&key, by_id, got, sizeof(AnnRank), ann_rank_by_id);
            }
        }
        if (hit != NULL)
            rows[i].rank = hit->rank;
    }
    qsort(rows, passed->row_count, sizeof(AnnRank), ann_rank_by_rank);
    cypher_rs_init(out);
    for (i = 0; i < passed->row_count && i < want; i++)
        cypher_rs_add_row(out, &passed->rows[rows[i].id]);
    pfree(by_id);
    pfree(rows);
    return out;
}

/*
 * The vector search in place of a scan sorted by similarity under a LIMIT
 * k.  pdb_vector_search ranks the stored embeddings; the nearest
 * candidates are handed to the scan the search stands in for (ann->scan)
 * as an id list, so its label and every condition it carries -- inline
 * properties, pushed predicates, label groups, anti-joins, a spatial
 * filter, the session's scope -- apply before the k are chosen.  When
 * fewer than k candidates pass and the ranking was not exhausted, the
 * next, wider batch is taken: the k nearest that pass are always among
 * the candidates of the last round, and are returned in the search's
 * order.  Once the ranking is exhausted with fewer than k passed, the scan
 * runs as written.
 *
 * The search ranks by the stored embedding and the Sort above by the
 * property it names: the two answer alike when every scanned node's
 * property and stored embedding agree (both present and equal, or both
 * absent and the node never among the k).
 */
static CypherResultSet *
exec_ann_search(CypherPlanAnnSearch *ann, CypherExecContext *ctx)
{
    CypherResultSet *rs;
    StringInfoData sql;
    StringInfoData vec_lit;
    CypherExecRow dummy;
    Datum vec_datum;
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    int ret;
    int i;
    int slot_count;
    int elem_count = 0;
    int want;
    int fetch;

    if (ann->scan == NULL || ann_scope_set(ctx))
        return ann->scan != NULL
            ? cypher_exec_plan((CypherPlanNode *) ann->scan, ctx)
            : NULL;

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);

    slot_count = ctx->vars->count;
    if (slot_count == 0)
        slot_count = 1;

    /* Evaluate the query vector expression to get a JSONB array */
    cypher_row_init(&dummy, slot_count);
    vec_datum = cypher_eval_expr(ann->query_vec_expr, &dummy, ctx);

    /* A vector the search cannot rank by -- null, not a list, empty, or
     * holding a non-number -- leaves the scored Sort to the scan. */
    if (DatumGetPointer(vec_datum) == NULL)
        return cypher_exec_plan((CypherPlanNode *) ann->scan, ctx);

    jb = DatumGetJsonbP(vec_datum);
    if (JsonContainerIsScalar(&jb->root) || !JsonContainerIsArray(&jb->root))
        return cypher_exec_plan((CypherPlanNode *) ann->scan, ctx);

    /* Convert JSONB array to ARRAY[x,y,z]::real[] literal */
    initStringInfo(&vec_lit);
    appendStringInfoString(&vec_lit, "ARRAY[");

    it = JsonbIteratorInit(&jb->root);
    r = JsonbIteratorNext(&it, &v, true);   /* WJB_BEGIN_ARRAY */

    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_END_ARRAY)
    {
        if (r != WJB_ELEM)
            continue;

        if (elem_count > 0)
            appendStringInfoChar(&vec_lit, ',');

        if (v.type != jbvNumeric)
        {
            pfree(vec_lit.data);
            return cypher_exec_plan((CypherPlanNode *) ann->scan, ctx);
        }
        appendStringInfo(&vec_lit, "%.17g",
                         cypher_numeric_to_float8(v.val.numeric));
        elem_count++;
    }

    appendStringInfoString(&vec_lit, "]::real[]");

    if (elem_count == 0)
    {
        pfree(vec_lit.data);
        return cypher_exec_plan((CypherPlanNode *) ann->scan, ctx);
    }

    want = ann->k > 0 ? ann->k : 10;
    fetch = Max(want * 4, 32);
    for (;;)
    {
        CypherPlanScanNodes over;
        CypherResultSet *passed;
        int64      *ids;
        int         got;

        CHECK_FOR_INTERRUPTS();
        initStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT node_id FROM pdb_vector_search(%s, %d, '%s')",
            vec_lit.data, fetch, ann->metric ? ann->metric : "cosine");
        ret = SPI_execute(sql.data, true, 0);
        pfree(sql.data);
        if (ret != SPI_OK_SELECT || SPI_processed == 0)
            break;
        got = (int) SPI_processed;
        ids = palloc(got * sizeof(int64));
        for (i = 0; i < got; i++)
        {
            bool        isnull;

            ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                 SPI_tuptable->tupdesc, 1,
                                                 &isnull));
        }

        /* The scan as written, over these candidates: its hints for the
         * Sort and LIMIT above would cut the candidates short. */
        over = *ann->scan;
        over.id_list_filter = ids;
        over.id_list_count = got;
        over.limit_hint = -1;
        over.skip_hint = -1;
        over.sort_hints = NULL;
        over.sort_hint_count = 0;
        passed = cypher_exec_plan((CypherPlanNode *) &over, ctx);

        if (passed != NULL && passed->row_count >= want)
        {
            pfree(vec_lit.data);
            return ann_nearest_first(passed, ids, got, ann->var_slot, want);
        }
        /* The ranking is exhausted and fewer than k passed: the scan as
         * written answers, nodes with no stored embedding included (the
         * Sort places their null scores). */
        if (got < fetch || fetch >= INT_MAX / 4)
        {
            pfree(vec_lit.data);
            return cypher_exec_plan((CypherPlanNode *) ann->scan, ctx);
        }
        fetch *= 4;
    }

    pfree(vec_lit.data);
    return rs;
}

/* ============================================================================
 * Expand: Follow edges from source nodes
 * ============================================================================ */

/* SrcIdHashEntry is defined in cypher_exec.h (shared with cypher_exec_traverse.c) */

/* ============================================================================
 * Multi-Hop Expand Collapse
 *
 * Detects chains of consecutive Expand nodes and compiles them into a single
 * SQL multi-JOIN query instead of executing each expand separately. This
 * eliminates intermediate JSONB materialization and SPI roundtrips.
 *
 * Example: (a)-[:KNOWS]-(b)<-[:HAS_CREATOR]-(c)-[:HAS_TAG]->(d:Tag{name:'x'})
 * ============================================================================ */


/* ============================================================================
 * Filter: Apply WHERE predicate
 * ============================================================================ */

/* Is `needle` a top-level conjunct of the AND tree `expr`? */
static bool
filter_and_tree_contains(CypherAstNode *expr, CypherAstNode *needle)
{
    check_stack_depth();

    if (expr == NULL)
        return false;
    if (expr == needle)
        return true;
    if (expr->tag == CYP_AST_BINARY_OP &&
        ((CypherAstBinaryOp *) expr)->op == CYP_OP_AND)
        return filter_and_tree_contains(((CypherAstBinaryOp *) expr)->left, needle) ||
               filter_and_tree_contains(((CypherAstBinaryOp *) expr)->right, needle);
    return false;
}

/* The Filter's keep-decision with one conjunct already decided by the
 * child: a row is kept iff every other conjunct evaluates to true
 * (Cypher's AND: a null or false conjunct rejects, so plain boolean
 * conjunction of the per-conjunct truth is the same decision). */
static bool
filter_eval_bool_decided(CypherAstNode *expr, CypherAstNode *decided,
                         CypherExecRow *row, CypherExecContext *ctx)
{
    check_stack_depth();

    if (decided == NULL)
        return cypher_eval_expr_bool(expr, row, ctx);
    if (expr == decided)
        return true;
    if (expr != NULL && expr->tag == CYP_AST_BINARY_OP &&
        ((CypherAstBinaryOp *) expr)->op == CYP_OP_AND)
        return filter_eval_bool_decided(((CypherAstBinaryOp *) expr)->left, decided, row, ctx) &&
               filter_eval_bool_decided(((CypherAstBinaryOp *) expr)->right, decided, row, ctx);
    return cypher_eval_expr_bool(expr, row, ctx);
}

/*
 * The window values (row_number, rank, dense_rank) of the rows a node
 * kept from its input.  A Filter, Skip, Limit or Distinct passes rows on
 * in order, each the input row itself (its arrays shared).  A window
 * function numbers the rows its own projection receives, in the order
 * the Sort below established: the kept rows are numbered again from 1,
 * a tie (equal dense ranks from the Sort) keeping its shared rank.  So a
 * RETURN after `WITH ... ORDER BY ... SKIP 1 LIMIT 2` numbers its two
 * rows 1 and 2, and a WITH's WHERE numbers the same whether it was pushed
 * below the Sort or not; a projection that holds the ORDER BY itself
 * numbers before its own SKIP and LIMIT, as before.  A row that is not
 * one of the input's leaves the values off: the functions answer null,
 * as with no Sort.
 */
static CypherResultSet *
rs_carry_window(CypherResultSet *rs, const CypherResultSet *from)
{
    int         k;
    int         i = 0;
    int64       prev_dense = 0;

    if (rs == NULL || from == NULL || rs == from || rs->has_window_values ||
        !from->has_window_values || rs->row_count == 0)
        return rs;
    rs->window_row_numbers = palloc(rs->row_count * sizeof(int64));
    rs->window_ranks = palloc(rs->row_count * sizeof(int64));
    rs->window_dense_ranks = palloc(rs->row_count * sizeof(int64));
    for (k = 0; k < rs->row_count; k++)
    {
        while (i < from->row_count && from->rows[i].values != rs->rows[k].values)
            i++;
        if (i >= from->row_count)
        {
            pfree(rs->window_row_numbers);
            pfree(rs->window_ranks);
            pfree(rs->window_dense_ranks);
            rs->window_row_numbers = NULL;
            rs->window_ranks = NULL;
            rs->window_dense_ranks = NULL;
            return rs;
        }
        /* the input's dense rank, renumbered below */
        rs->window_dense_ranks[k] = from->window_dense_ranks[i];
        i++;
    }
    for (k = 0; k < rs->row_count; k++)
    {
        bool        tied = (k > 0 &&
                            rs->window_dense_ranks[k] == prev_dense);

        prev_dense = rs->window_dense_ranks[k];
        rs->window_row_numbers[k] = k + 1;
        rs->window_ranks[k] = tied ? rs->window_ranks[k - 1] : k + 1;
        rs->window_dense_ranks[k] = k == 0 ? 1
            : rs->window_dense_ranks[k - 1] + (tied ? 0 : 1);
    }
    rs->has_window_values = true;
    return rs;
}

/* A new generation for a scan that evaluates a predicate over rows (a
 * Filter, or a walk passing its paths through the WHERE): a row-invariant
 * operand is memoized per generation (cypher_eval_binop_operand).  One
 * backend-wide counter for every such scan, so no two scans share a
 * generation and a memo made in a freed context is never read again. */
uint64
cypher_filter_scan_gen_next(void)
{
    static uint64 filter_scan_gen_counter = 0;

    return ++filter_scan_gen_counter;
}

static CypherResultSet *
exec_filter(CypherPlanFilter *filter, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    int i;
    int limit = filter->limit_hint;  /* -1 = no limit */
    CypherAstNode *decided_conjunct = NULL;

    child_rs = cypher_exec_plan(filter->base.child, ctx);
    if (child_rs == NULL)
        return NULL;

    /* A VarExpand child that decided its pushed edge quantifier for
     * EVERY row it emitted says so through the context; when this
     * Filter's predicate is exactly that quantifier, the rows are
     * already what it would keep.  Any other predicate (more
     * conjuncts, a rewrite) evaluates as always -- the pushed rows
     * still pass their own conjunct, so this is only ever redundant
     * work, never a wrong row. */
    if (ctx->edge_quant_applied_child != NULL &&
        ctx->edge_quant_applied_child == (void *) filter->base.child)
    {
        CypherPlanVarExpand *vx = (CypherPlanVarExpand *) filter->base.child;
        CypherAstNode *pa = filter->predicate ? filter->predicate->ast_expr : NULL;

        ctx->edge_quant_applied_child = NULL;
        if (pa != NULL && pa->tag == CYP_AST_QUANTIFIED_EXPR &&
            ((CypherAstQuantifiedExpr *) pa)->where_expr == vx->edge_quant_pred)
            return child_rs;
        /* The quantifier is one conjunct among others: the other
         * conjuncts evaluate, the decided one counts as true.  Under the
         * sole-reader arm the relationship slot is null, so evaluating
         * the quantifier again here would reject every row. */
        if (vx->edge_quant_expr != NULL &&
            filter_and_tree_contains(pa, vx->edge_quant_expr))
            decided_conjunct = vx->edge_quant_expr;
    }

    /* New filter scan: assign a backend-global, monotonically increasing
     * generation so any row-invariant predicate operand is evaluated once
     * for this scan — see cypher_eval_binop_operand.
     *
     * The counter MUST be global (not per-context): the memo lives on the
     * AST nodes of a CACHED plan shared across query executions, while a
     * per-context counter restarts for every query.  A later execution
     * reaching the same per-context value would reuse a Datum palloc'd in
     * the previous query's (long freed) execution context.  A global
     * counter never repeats within a backend, so a cached plan's stale
     * memo entries can never be mistaken for current ones. */
    ctx->filter_scan_gen = cypher_filter_scan_gen_next();

    /* Lazy OR filter — when limit_hint is set and the child
     * has more rows than the limit, skip the zero-copy fast path and go
     * straight to the limit-aware loop.  This avoids evaluating the
     * predicate on rows beyond what the caller needs. */
    if (limit > 0 && child_rs->row_count > limit)
    {
        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);

        for (i = 0; i < child_rs->row_count; i++)
        {
            CHECK_FOR_INTERRUPTS();
            if (filter_eval_bool_decided(filter->predicate->ast_expr, decided_conjunct,
                                         &child_rs->rows[i], ctx))
            {
                cypher_rs_add_row(rs, &child_rs->rows[i]);
                if (rs->row_count >= limit)
                    break;  /* enough matches — stop evaluating */
            }
        }

        return rs_carry_window(rs, child_rs);
    }

    /* Avoid O(n) copy when filter keeps all rows.
     * Scan first to find the first rejected row.  If no row is rejected,
     * return child_rs directly — zero allocation, zero copy. */
    {
        int first_reject = -1;
        for (i = 0; i < child_rs->row_count; i++)
        {
            CHECK_FOR_INTERRUPTS();
            if (!filter_eval_bool_decided(filter->predicate->ast_expr, decided_conjunct,
                                          &child_rs->rows[i], ctx))
            {
                first_reject = i;
                break;
            }
        }

        if (first_reject < 0)
            return child_rs;  /* all rows passed — zero-copy passthrough */

        /* Some rows rejected: build filtered result set.
         * Copy rows that passed before the first reject, then continue. */
        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);

        /* Output is bounded by child_rs->row_count - 1 (one row is
         * known to be rejected).  Pre-size to that upper bound to avoid the
         * doubling repalloc chain for large filter inputs. */
        {
            int upper = child_rs->row_count - 1;
            if (upper > 0)
                cypher_rs_reserve(rs, (uint64) upper);
        }

        for (i = 0; i < first_reject; i++)
            cypher_rs_add_row(rs, &child_rs->rows[i]);

        for (i = first_reject + 1; i < child_rs->row_count; i++)
        {
            CHECK_FOR_INTERRUPTS();
            if (filter_eval_bool_decided(filter->predicate->ast_expr, decided_conjunct,
                                         &child_rs->rows[i], ctx))
                cypher_rs_add_row(rs, &child_rs->rows[i]);
        }
    }

    return rs_carry_window(rs, child_rs);
}

/* ============================================================================
 * Project: Evaluate RETURN/WITH expressions
 * ============================================================================ */

/*
 * Where a projection's items go in its output row: item j at column j,
 * which is what a RETURN's results read, by position.  A WITH also puts
 * each alias in its variable's slot, which the clauses after it read by
 * name; a RETURN must not, or an alias that shares a pattern variable's
 * name (RETURN b.i AS b) would land in the variable's slot and column j
 * would keep whatever the row held there.  vals and nulls are the items'
 * values, evaluated first: a later item's column can be an earlier
 * item's variable slot.  Every projection writes through here.
 */
static void
project_place_items(CypherPlanProject *proj, CypherExecRow *out_row,
                    const Datum *vals, const bool *nulls, int slot_count,
                    CypherExecContext *ctx)
{
    int         j;

    for (j = 0; j < proj->item_count && j < slot_count; j++)
    {
        out_row->values[j] = vals[j];
        out_row->nulls[j] = nulls[j];
    }
    if (proj->is_final_return)
        return;
    for (j = 0; j < proj->item_count; j++)
    {
        int         var_slot;

        if (proj->items[j].alias == NULL)
            continue;
        var_slot = cypher_var_table_lookup(ctx->vars, proj->items[j].alias);
        if (var_slot >= 0 && var_slot < slot_count && var_slot != j)
        {
            out_row->values[var_slot] = vals[j];
            out_row->nulls[var_slot] = nulls[j];
        }
    }
}

/* The slot a projection's item j is read from after it: its column for a
 * RETURN, its alias's variable slot for a WITH (project_place_items). */
static int
project_item_slot(CypherPlanProject *proj, int j, CypherExecContext *ctx)
{
    int         vs;

    if (proj->is_final_return || proj->items[j].alias == NULL)
        return j;
    vs = cypher_var_table_lookup(ctx->vars, proj->items[j].alias);
    return (vs >= 0 && vs < ctx->vars->count) ? vs : j;
}

/*
 * A SKIP or LIMIT count: an integer of zero or more, as Neo4j holds it, so 5.0 is
 * refused like 1.5.  Past an int it is as good as the largest int: result sets count
 * in int, so no row is lost, and the cast alone is undefined.
 */
static int
row_count_of(Datum val, const char *clause)
{
    Jsonb      *jb = DatumGetPointer(val) != NULL ? DatumGetJsonbP(val) : NULL;
    JsonbValue  scalar;
    const char *shown = jb != NULL ? JsonbToCString(NULL, &jb->root, VARSIZE(jb)) : "null";

    if (jb != NULL && JsonContainerIsScalar(&jb->root) &&
        JsonbExtractScalar(&jb->root, &scalar) && scalar.type == jbvNumeric &&
        DatumGetInt32(DirectFunctionCall1(numeric_scale,
                                          NumericGetDatum(scalar.val.numeric))) == 0)
    {
        double  count = cypher_jsonb_to_float8(val);

        if (count < 0)
            ereport(ERROR,
                    (errcode(ERRCODE_SYNTAX_ERROR),
                     errmsg("SyntaxError: %s must be a non-negative integer, got %s",
                            clause, shown),
                     PDB_ERRDETAIL("PDB.SyntaxError.NegativeIntegerArgument")));
        return count >= (double) PG_INT32_MAX ? PG_INT32_MAX : (int) count;
    }
    ereport(ERROR,
            (errcode(ERRCODE_SYNTAX_ERROR),
             errmsg("SyntaxError: %s must be a non-negative integer, got %s", clause, shown),
             PDB_ERRDETAIL("PDB.SyntaxError.InvalidArgumentType")));
    return 0;                   /* not reached */
}

/*
 * A parameter or a literal that is no number, checked before the input runs, so an
 * empty input does not hide it.  Any other count goes through row_count_of on the
 * first row: the analyzer holds every count to a constant.
 */
static void
check_constant_row_count(CypherAstNode *expr, const char *clause, CypherExecContext *ctx)
{
    if (expr->tag == CYP_AST_LITERAL_LIST || expr->tag == CYP_AST_LITERAL_MAP)
        ereport(ERROR,
                (errcode(ERRCODE_SYNTAX_ERROR),
                 errmsg("SyntaxError: %s must be a non-negative integer, got a %s", clause,
                        expr->tag == CYP_AST_LITERAL_LIST ? "list" : "map"),
                 PDB_ERRDETAIL("PDB.SyntaxError.InvalidArgumentType")));
    if (expr->tag == CYP_AST_PARAM || expr->tag == CYP_AST_LITERAL_STRING ||
        expr->tag == CYP_AST_LITERAL_BOOL || expr->tag == CYP_AST_LITERAL_NULL)
        (void) row_count_of(cypher_eval_expr(expr, NULL, ctx), clause);
}

static CypherResultSet *
exec_project(CypherPlanProject *proj, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    int i;

    child_rs = cypher_exec_plan(proj->base.child, ctx);

    /* No child (standalone RETURN) → synthesize a single empty row */
    if (child_rs == NULL)
    {
        CypherExecRow empty;
        child_rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(child_rs);
        cypher_row_init(&empty, ctx->vars->count > 0 ? ctx->vars->count : 1);
        cypher_rs_add_row(child_rs, &empty);
    }

    /*
     * Pre-evaluate pending SKIP/LIMIT expressions on pre-projection rows.
     * SKIP/LIMIT may reference variables (e.g. WITH 2 AS c ... RETURN x SKIP c)
     * that get overwritten by the projection. Evaluating here, on the original
     * child rows, ensures the variable values are still available.
     *
     * Only accept numeric results — a NULL or non-numeric result means this
     * Project runs before the variable is computed (e.g. inner WITH Project).
     * The outer RETURN Project will retry with rows that have the value.
     */
    if (child_rs->row_count > 0)
    {
        CypherExecRow *probe = &child_rs->rows[0];
        if (ctx->pending_skip_expr && !ctx->has_precomputed_skip)
        {
            Datum val = cypher_eval_expr(ctx->pending_skip_expr, probe, ctx);
            if (DatumGetPointer(val) != NULL)
            {
                Jsonb *jb = DatumGetJsonbP(val);
                if (JsonContainerIsScalar(&jb->root))
                {
                    JsonbValue scalar;
                    JsonbExtractScalar(&jb->root, &scalar);
                    if (scalar.type == jbvNumeric)
                    {
                        ctx->precomputed_skip = row_count_of(val, "SKIP");
                        ctx->has_precomputed_skip = true;
                    }
                }
            }
        }
        if (ctx->pending_limit_expr && !ctx->has_precomputed_limit)
        {
            Datum val = cypher_eval_expr(ctx->pending_limit_expr, probe, ctx);
            if (DatumGetPointer(val) != NULL)
            {
                Jsonb *jb = DatumGetJsonbP(val);
                if (JsonContainerIsScalar(&jb->root))
                {
                    JsonbValue scalar;
                    JsonbExtractScalar(&jb->root, &scalar);
                    if (scalar.type == jbvNumeric)
                    {
                        ctx->precomputed_limit = row_count_of(val, "LIMIT");
                        ctx->has_precomputed_limit = true;
                    }
                }
            }
        }
    }

    if (proj->return_star)
    {
        /* RETURN * passthrough — return child_rs directly
         * instead of allocating a new result set and shallow-copying
         * every row.  Eliminates O(n) copy for passthrough projections. */
        return child_rs;
    }

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);

    /* Project emits exactly one output row per input row (no filter,
     * no aggregate).  Pre-size rs->rows to child_rs->row_count to
     * avoid 2x doubling repalloc rounds in cypher_rs_add_row. */
    if (child_rs->row_count > 0)
        cypher_rs_reserve(rs, (uint64) child_rs->row_count);

    /* Hoist projection scratch buffers out of the per-row loop.
     * proj_vals/proj_nulls are sized by proj->item_count and reused
     * for every row — palloc once instead of N times. */
    Datum *hoisted_proj_vals = NULL;
    bool  *hoisted_proj_nulls = NULL;
    if (proj->item_count > 0)
    {
        hoisted_proj_vals = palloc(proj->item_count * sizeof(Datum));
        hoisted_proj_nulls = palloc(proj->item_count * sizeof(bool));
    }

    for (i = 0; i < child_rs->row_count; i++)
    {
        CypherExecRow out_row;
        int j;
        int slot_count;

        CHECK_FOR_INTERRUPTS();

        /* Set window function context if sort computed window values */
        if (child_rs->has_window_values && i < child_rs->row_count)
        {
            ctx->window_row_number = child_rs->window_row_numbers[i];
            ctx->window_rank = child_rs->window_ranks[i];
            ctx->window_dense_rank = child_rs->window_dense_ranks[i];
            ctx->window_active = true;
            cypher_set_window_context(ctx);
        }

        /*
         * Use the larger of item_count and the full variable count.
         * This preserves original variable slots for downstream nodes
         * (needed when WITH introduces aliases but the inner expressions
         * still reference original variables).
         */
        slot_count = proj->item_count;
        if (ctx->vars->count > slot_count)
            slot_count = ctx->vars->count;

        cypher_row_init(&out_row, slot_count);

        /* Copy original row slots first (preserves upstream variables) */
        for (j = 0; j < child_rs->rows[i].slot_count && j < slot_count; j++)
        {
            out_row.values[j] = child_rs->rows[i].values[j];
            out_row.nulls[j] = child_rs->rows[i].nulls[j];
        }

        /* WITH scope reset: NULL out slots for variables that fell out
         * of scope (set by the planner — With7 [1]).  Without this,
         * the executor sees stale JSONB at the slot and a later MATCH
         * treats the var as bound. */
        if (proj->clear_slots != NULL && proj->clear_slot_count > 0)
        {
            int cs;
            for (cs = 0; cs < proj->clear_slot_count; cs++)
            {
                int slot = proj->clear_slots[cs];
                if (slot >= 0 && slot < slot_count)
                {
                    out_row.values[slot] = (Datum) 0;
                    out_row.nulls[slot] = true;
                }
            }
        }

        /* Evaluate and place projected items.
         *
         * Each projection item is written to BOTH the sequential slot j
         * (for row_to_jsonb output) and, if its alias maps to a different
         * var_table slot, to that slot too (for WITH alias propagation).
         *
         * Two-phase write: evaluate all items into temporary buffers
         * first, then place sequentially AND at var_table slots in a
         * second pass.  The two-phase order is required: if a later
         * item's sequential slot collides with an earlier item's
         * var_table slot, single-pass writes would overwrite each
         * other in either direction (e.g. `WITH n.age AS age, n.name
         * AS name` where age maps to var_slot 1 and name's sequential
         * slot is also 1). */
        {
            Datum *proj_vals = hoisted_proj_vals;
            bool  *proj_nulls = hoisted_proj_nulls;

            for (j = 0; j < proj->item_count; j++)
            {
                /* Skip evaluating dead projection items.
                 * Dead items are never referenced downstream, so the
                 * original row value is preserved instead of evaluated. */
                if (proj->item_dead != NULL && proj->item_dead[j])
                {
                    proj_vals[j] = out_row.values[j];
                    proj_nulls[j] = out_row.nulls[j];
                    continue;
                }
                {
                    Datum val = cypher_eval_expr(proj->items[j].expr->ast_expr,
                                                 &child_rs->rows[i], ctx);
                    proj_vals[j] = val;
                    proj_nulls[j] = (DatumGetPointer(val) == NULL) ||
                                    cypher_jsonb_is_null_value(val);
                }
            }

            /* Columns, and a WITH's alias slots, from the buffered
             * values (project_place_items) */
            project_place_items(proj, &out_row, proj_vals, proj_nulls,
                                slot_count, ctx);
        }

        cypher_rs_add_row(rs, &out_row);
    }

    if (hoisted_proj_vals != NULL)
    {
        pfree(hoisted_proj_vals);
        pfree(hoisted_proj_nulls);
    }

    /* Reset window state after projection.  Propagate the window
     * values to the output result set so a downstream Project (e.g.
     * a RETURN above a WITH ... ORDER BY) can also resolve
     * row_number/rank/dense_rank against the same sort positions. */
    if (child_rs->has_window_values)
    {
        ctx->window_active = false;
        cypher_set_window_context(NULL);

        if (rs->row_count == child_rs->row_count)
        {
            int wi;
            rs->window_row_numbers =
                palloc(rs->row_count * sizeof(int64));
            rs->window_ranks =
                palloc(rs->row_count * sizeof(int64));
            rs->window_dense_ranks =
                palloc(rs->row_count * sizeof(int64));
            for (wi = 0; wi < rs->row_count; wi++)
            {
                rs->window_row_numbers[wi] = child_rs->window_row_numbers[wi];
                rs->window_ranks[wi] = child_rs->window_ranks[wi];
                rs->window_dense_ranks[wi] = child_rs->window_dense_ranks[wi];
            }
            rs->has_window_values = true;
        }
    }

    return rs;
}


/* ============================================================================
 * Sort: ORDER BY
 * ============================================================================ */

/*
 * A sort key, read from its row once.
 *
 * Comparing two rows' JSONB values extracts both scalars, and a sort makes
 * about n log n comparisons.  Each row's keys are therefore read once,
 * before sorting, into plain C values: a string's bytes, a boolean, a
 * number's float8 image.  Any other value (a list, a map, a temporal
 * value) keeps its Datum and is compared by cypher_jsonb_compare, so the
 * order is exactly the one that function defines.
 *
 * The kinds are listed in Cypher's ascending order: strings, then
 * booleans, then numbers, then null.
 */
typedef enum SortKeyKind
{
    SORT_KEY_STRING,
    SORT_KEY_BOOL,
    SORT_KEY_NUMBER,
    SORT_KEY_NULL,
    SORT_KEY_OTHER
} SortKeyKind;

typedef struct SortKey
{
    SortKeyKind kind;
    Datum       datum;          /* the value, for the exact comparisons */
    const char *str;            /* STRING: the bytes, inside datum */
    int         len;
    bool        boolean;        /* BOOL */
    double      number;         /* NUMBER: the value's float8 image */
    bool        number_exact;   /* NUMBER: the image is the value itself */
    Numeric     numeric;        /* NUMBER: the value */
} SortKey;

typedef struct SortKeys
{
    SortKey        *keys;       /* row_count x spec_count, row-major */
    CypherSortSpec *specs;
    int             spec_count;
} SortKeys;

/* Session-local: how many comparisons a Cypher sort made between two JSONB
 * values (pdb_cypher_sort_jsonb_compares).  Strings, booleans, numbers and
 * nulls are compared as C values; a comparison comes here only when one
 * side is a list, a map or a temporal value. */
static int64 cypher_sort_jsonb_compare_count = 0;

PG_FUNCTION_INFO_V1(pdb_cypher_sort_jsonb_compares);
Datum
pdb_cypher_sort_jsonb_compares(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT64(cypher_sort_jsonb_compare_count);
}

/* Session-local: sorts under a DISTINCT that kept only the rows through
 * the K-th distinct key (pdb_cypher_sort_distinct_cuts), and those whose
 * first K rows held fewer than K keys, so the rest was sorted after them
 * (pdb_cypher_sort_distinct_extends). */
static int64 cypher_sort_distinct_cut_count = 0;
static int64 cypher_sort_distinct_extend_count = 0;

PG_FUNCTION_INFO_V1(pdb_cypher_sort_distinct_cuts);
Datum
pdb_cypher_sort_distinct_cuts(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT64(cypher_sort_distinct_cut_count);
}

PG_FUNCTION_INFO_V1(pdb_cypher_sort_distinct_extends);
Datum
pdb_cypher_sort_distinct_extends(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT64(cypher_sort_distinct_extend_count);
}

/*
 * The value a sort spec orders by in one row.  A spec the planner bound to
 * a slot reads it, shifted past an aggregate's group columns when the row
 * was built that way; any other spec evaluates its expression.
 */
static Datum
sort_spec_value(CypherSortSpec *spec, CypherExecRow *row,
                CypherExecContext *ctx)
{
    if (spec->slot_index >= 0)
    {
        int slot = spec->slot_index;

        if (row->agg_output_count > 0 && slot < row->agg_output_count)
            slot += row->agg_output_base;
        if (slot < row->slot_count)
            return row->nulls[slot] ? (Datum) 0 : row->values[slot];
    }
    return cypher_eval_expr(spec->expr->ast_expr, row, ctx);
}

/*
 * Reads a value into a sort key.
 *
 * A number's image comes from its text through strtod, which rounds
 * correctly and never raises an error: overflow gives an infinity.  That
 * rounding is monotonic, so two numbers whose images differ compare as
 * their images do, and only equal images need the exact comparison.  An
 * integer written without a fraction or an exponent whose image is below
 * 2^53 is its own image, and two such keys are equal exactly when their
 * images are.  The bound is strict: 2^53 + 1 rounds to 2^53.
 */
static void
sort_key_read(SortKey *key, Datum value)
{
    Jsonb      *jb;
    JsonbValue  scalar;

    key->datum = value;
    if (DatumGetPointer(value) == NULL)
    {
        key->kind = SORT_KEY_NULL;
        return;
    }

    jb = DatumGetJsonbP(value);
    if (!JsonContainerIsScalar(&jb->root))
    {
        key->kind = SORT_KEY_OTHER;
        return;
    }

    JsonbExtractScalar(&jb->root, &scalar);
    switch (scalar.type)
    {
        case jbvNull:
            key->kind = SORT_KEY_NULL;
            break;
        case jbvString:
            key->kind = SORT_KEY_STRING;
            key->str = scalar.val.string.val;
            key->len = scalar.val.string.len;
            break;
        case jbvBool:
            key->kind = SORT_KEY_BOOL;
            key->boolean = scalar.val.boolean;
            break;
        case jbvNumeric:
            {
                char *text = DatumGetCString(DirectFunctionCall1(numeric_out,
                                    NumericGetDatum(scalar.val.numeric)));

                key->kind = SORT_KEY_NUMBER;
                key->numeric = scalar.val.numeric;
                key->number = strtod(text, NULL);
                key->number_exact = strpbrk(text, ".eEnNiI") == NULL &&
                                    fabs(key->number) < 9007199254740992.0;
                pfree(text);
            }
            break;
        default:
            key->kind = SORT_KEY_OTHER;
            break;
    }
}

/*
 * Compares two keys in Cypher's ascending order, as cypher_jsonb_compare
 * would: -1, 0 or 1.
 */
static int
sort_key_compare(const SortKey *a, const SortKey *b)
{
    if (a->kind == SORT_KEY_OTHER || b->kind == SORT_KEY_OTHER)
    {
        cypher_sort_jsonb_compare_count++;
        return cypher_jsonb_compare(a->datum, b->datum);
    }

    if (a->kind != b->kind)
        return a->kind < b->kind ? -1 : 1;

    switch (a->kind)
    {
        case SORT_KEY_STRING:
            {
                int cmp = memcmp(a->str, b->str, Min(a->len, b->len));

                if (cmp != 0)
                    return cmp < 0 ? -1 : 1;
                return a->len < b->len ? -1 : (a->len > b->len ? 1 : 0);
            }
        case SORT_KEY_BOOL:
            return a->boolean == b->boolean ? 0 : (a->boolean ? 1 : -1);
        case SORT_KEY_NUMBER:
            if (a->number < b->number)
                return -1;
            if (a->number > b->number)
                return 1;
            if (a->number_exact && b->number_exact)
                return 0;
            {
                int cmp = DatumGetInt32(DirectFunctionCall2(numeric_cmp,
                                NumericGetDatum(a->numeric),
                                NumericGetDatum(b->numeric)));

                return cmp < 0 ? -1 : (cmp > 0 ? 1 : 0);
            }
        default:
            return 0;           /* two nulls */
    }
}

/*
 * Reads every row's sort keys, once per row and spec.
 */
static void
sort_keys_read(SortKeys *sk, CypherPlanSort *sort, CypherResultSet *rs,
               CypherExecContext *ctx)
{
    int r, i;

    sk->specs = sort->specs;
    sk->spec_count = sort->spec_count;
    sk->keys = palloc_extended(mul_size(mul_size((Size) rs->row_count,
                                                 (Size) sort->spec_count),
                                        sizeof(SortKey)),
                               MCXT_ALLOC_HUGE);

    for (r = 0; r < rs->row_count; r++)
        for (i = 0; i < sort->spec_count; i++)
            sort_key_read(&sk->keys[(Size) r * sort->spec_count + i],
                          sort_spec_value(&sort->specs[i], &rs->rows[r], ctx));
}

/*
 * Compares two rows by their keys, in the specs' directions.  Both nulls
 * are equal and move on to the next spec.
 */
static int
sort_rows_compare(const SortKeys *sk, int row_a, int row_b)
{
    const SortKey *ka = &sk->keys[(Size) row_a * sk->spec_count];
    const SortKey *kb = &sk->keys[(Size) row_b * sk->spec_count];
    int i;

    for (i = 0; i < sk->spec_count; i++)
    {
        int cmp = sort_key_compare(&ka[i], &kb[i]);

        if (cmp != 0)
            return sk->specs[i].ascending ? cmp : -cmp;
    }
    return 0;
}

/* qsort_arg comparator over an array of row positions. */
static int
sort_order_compare(const void *a, const void *b, void *arg)
{
    return sort_rows_compare((const SortKeys *) arg,
                             *(const int *) a, *(const int *) b);
}

/* ============================================================================
 * Heap-based partial sort for top-K optimization.
 *
 * When only the top K rows from N total are needed (K << N), a min/max-heap
 * of size K is O(N log K) vs full qsort's O(N log N).  Used for patterns
 * like ORDER BY n.created DESC LIMIT 10 on large row sets.
 *
 * Algorithm: maintain a binary heap of K "worst" candidates.  For each
 * remaining row, if it beats the heap root, replace root and sift down.
 * At the end, the heap contains the top-K rows (unsorted), then a final
 * qsort on K elements yields the correct order.  The heap holds row
 * positions; the rows themselves move once, after the sort.
 * ============================================================================ */

static inline void
heap_sift_down(int *heap, int heap_size, int pos, const SortKeys *sk)
{
    int tmp;
    int child;

    while ((child = 2 * pos + 1) < heap_size)
    {
        /* Pick the "worse" child: the root of this max-heap is the row that
         * sorts last among the K candidates. */
        if (child + 1 < heap_size &&
            sort_rows_compare(sk, heap[child], heap[child + 1]) < 0)
            child++;

        if (sort_rows_compare(sk, heap[pos], heap[child]) >= 0)
            break;

        tmp = heap[pos];
        heap[pos] = heap[child];
        heap[child] = tmp;
        pos = child;
    }
}

static void
topk_partial_sort(int *order, int row_count, int top_k, SortKeys *sk)
{
    int i;
    int tmp;

    /* Phase 1: Build a max-heap from the first top_k positions. */
    for (i = top_k / 2 - 1; i >= 0; i--)
        heap_sift_down(order, top_k, i, sk);

    /* Phase 2: a row that sorts before the heap root replaces it. */
    for (i = top_k; i < row_count; i++)
    {
        if (sort_rows_compare(sk, order[i], order[0]) < 0)
        {
            tmp = order[0];
            order[0] = order[i];
            order[i] = tmp;
            heap_sift_down(order, top_k, 0, sk);
        }
    }

    /* Phase 3: put the K survivors in sort order. */
    qsort_arg(order, top_k, sizeof(int), sort_order_compare, sk);
}

/* A LIMIT's or SKIP's count as an int: one past either end of the type is
 * that end, so a count no result can reach stays larger than any result,
 * and a negative one stays negative for its caller to refuse. */
static int
row_count_as_int(double v)
{
    if (v >= (double)PG_INT32_MAX)
        return PG_INT32_MAX;
    if (!(v > (double)PG_INT32_MIN))
        return PG_INT32_MIN;
    return (int)v;
}

/*
 * The rows a Sort under Limit(K) > DISTINCT > Project keeps: those through
 * the last one tying the K-th distinct key.  Every sort key is a projected
 * item (distinct_cut_k), so rows the DISTINCT folds together tie on each
 * key, each distinct key begins at least one distinct row, and the first K
 * distinct rows lie within the first K keys.  That holds for strings,
 * booleans, numbers and nulls, whose DISTINCT equality is the sort's; a
 * list, map or temporal key in the rows kept keeps every row.  Leaves the
 * kept rows sorted in order[0, kept) and answers kept.
 */
static int
sort_distinct_cut(int *order, int n, int k, const SortKeys *sk)
{
    int         kept, keys, i, s;

    if (k <= (n - 1) / 4) /* k * 4 < n, without the product */
    {
        /* The first k rows; every other row sorts after them. */
        topk_partial_sort(order, n, k, (SortKeys *) sk);
        keys = 1;
        for (i = 1; i < k; i++)
            if (sort_rows_compare(sk, order[i - 1], order[i]) != 0)
                keys++;
        if (keys == k)
        {
            /* The k-th key's ties among the rest follow it. */
            kept = k;
            for (i = k; i < n; i++)
                if (sort_rows_compare(sk, order[k - 1], order[i]) == 0)
                {
                    int         t = order[kept];

                    order[kept++] = order[i];
                    order[i] = t;
                }
        }
        else
        {
            cypher_sort_distinct_extend_count++;
            qsort_arg(order + k, n - k, sizeof(int), sort_order_compare,
                      (SortKeys *) sk);
            kept = n;
        }
    }
    else
    {
        qsort_arg(order, n, sizeof(int), sort_order_compare, (SortKeys *) sk);
        kept = n;
    }
    if (kept == n)
    {
        /* order[0, n) is sorted: keep through the end of the k-th key. */
        keys = 1;
        for (kept = 1; kept < n; kept++)
            if (sort_rows_compare(sk, order[kept - 1], order[kept]) != 0 &&
                ++keys > k)
                break;
    }

    for (i = 0; i < kept; i++)
        for (s = 0; s < sk->spec_count; s++)
            if (sk->keys[(Size) order[i] * sk->spec_count + s].kind == SORT_KEY_OTHER)
            {
                /* Not a scalar: the rest, sorted, follow the rows kept. */
                if (kept < n)
                    qsort_arg(order + kept, n - kept, sizeof(int),
                              sort_order_compare, (SortKeys *) sk);
                return n;
            }
    if (kept < n)
        cypher_sort_distinct_cut_count++;
    return kept;
}

/*
 * Moves the rows into the sorted order and keeps the first n of them.
 */
static void
sort_rows_permute(CypherResultSet *rs, const int *order, int n)
{
    CypherExecRow *sorted = palloc_extended(mul_size((Size) n, sizeof(CypherExecRow)),
                                            MCXT_ALLOC_HUGE);
    int i;

    for (i = 0; i < n; i++)
        sorted[i] = rs->rows[order[i]];
    memcpy(rs->rows, sorted, mul_size((Size) n, sizeof(CypherExecRow)));
    pfree(sorted);

    if (n < rs->row_count)
    {
        rs->row_count = n;
        cypher_rs_shrink(rs, n);
    }
}

/*
 * Whether two adjacent rows of a pre-sorted result tie on every sort spec,
 * for rank() and dense_rank().  Two nulls tie; a null and a value do not.
 */
static bool
sort_values_tied(CypherPlanSort *sort, CypherExecRow *prev, CypherExecRow *row,
                 CypherExecContext *ctx)
{
    int si;

    for (si = 0; si < sort->spec_count; si++)
    {
        CypherSortSpec *spec = &sort->specs[si];
        Datum va, vb;
        bool va_null, vb_null;

        if (spec->slot_index >= 0 &&
            spec->slot_index < prev->slot_count &&
            spec->slot_index < row->slot_count)
        {
            va = prev->nulls[spec->slot_index]
                 ? (Datum) 0 : prev->values[spec->slot_index];
            vb = row->nulls[spec->slot_index]
                 ? (Datum) 0 : row->values[spec->slot_index];
        }
        else
        {
            va = cypher_eval_expr(spec->expr->ast_expr, prev, ctx);
            vb = cypher_eval_expr(spec->expr->ast_expr, row, ctx);
        }

        va_null = (DatumGetPointer(va) == NULL) || cypher_jsonb_is_null_value(va);
        vb_null = (DatumGetPointer(vb) == NULL) || cypher_jsonb_is_null_value(vb);

        if (va_null && vb_null)
            continue;
        if (va_null || vb_null)
            return false;
        if (cypher_jsonb_compare(va, vb) != 0)
            return false;
    }
    return true;
}

static CypherResultSet *
exec_sort_rows(CypherPlanSort *sort, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    SortKeys    sk;
    int        *order = NULL;   /* the sorted row positions, when sorted here */

    child_rs = cypher_exec_plan(sort->base.child, ctx);
    if (child_rs == NULL)
        return child_rs;

    /* Single row: no sorting needed but still compute window values */
    if (child_rs->row_count == 1)
    {
        child_rs->window_row_numbers = palloc(sizeof(int64));
        child_rs->window_ranks = palloc(sizeof(int64));
        child_rs->window_dense_ranks = palloc(sizeof(int64));
        child_rs->window_row_numbers[0] = 1;
        child_rs->window_ranks[0] = 1;
        child_rs->window_dense_ranks[0] = 1;
        child_rs->has_window_values = true;
        return child_rs;
    }

    /* An aggregate pushed down with its ORDER BY returns its rows already
     * in order: PostgreSQL sorted them (an index-ordered scan, a top-N
     * heapsort). */
    if (!child_rs->pre_sorted && child_rs->row_count > 1)
    {
        int n = child_rs->row_count;
        int i;

        sort_keys_read(&sk, sort, child_rs, ctx);
        order = palloc_extended(mul_size((Size) n, sizeof(int)), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++)
            order[i] = i;

        /* When only K rows of N are needed, a heap selects them in
         * O(N log K).  It pays only when K is well below N.  Under a
         * DISTINCT the rows kept run through the K-th distinct key. */
        if (plexaridb_sort_distinct_cut &&
            sort->distinct_cut_k > 0 && sort->distinct_cut_k < n)
            n = sort_distinct_cut(order, n, sort->distinct_cut_k, &sk);
        else if (sort->top_k > 0 &&
                 sort->top_k <= (n - 1) / 4) /* top_k * 4 < n, without the product */
        {
            topk_partial_sort(order, n, sort->top_k, &sk);
            n = sort->top_k;
        }
        else
        {
            qsort_arg(order, n, sizeof(int), sort_order_compare, &sk);
            if (sort->top_k > 0 && sort->top_k < n)
                n = sort->top_k;
        }

        /* Rows past a LIMIT are dropped here rather than in exec_limit, so
         * the full sorted array and the limit's copy never coexist. */
        sort_rows_permute(child_rs, order, n);
    }

    /* Compute window function values (row_number, rank, dense_rank)
     * on the sorted result for use by downstream projection. */
    if (child_rs->row_count > 0)
    {
        int wi;
        int64 cur_rank = 1;
        int64 cur_dense = 1;

        child_rs->window_row_numbers = palloc(sizeof(int64) * child_rs->row_count);
        child_rs->window_ranks = palloc(sizeof(int64) * child_rs->row_count);
        child_rs->window_dense_ranks = palloc(sizeof(int64) * child_rs->row_count);
        child_rs->has_window_values = true;

        child_rs->window_row_numbers[0] = 1;
        child_rs->window_ranks[0] = 1;
        child_rs->window_dense_ranks[0] = 1;

        for (wi = 1; wi < child_rs->row_count; wi++)
        {
            bool same_key;

            /* Rows sorted here are tied when their keys are, the test the
             * sort itself applied; a pre-sorted result reads its values. */
            if (order != NULL)
                same_key = sort_rows_compare(&sk, order[wi - 1], order[wi]) == 0;
            else
                same_key = sort_values_tied(sort, &child_rs->rows[wi - 1],
                                            &child_rs->rows[wi], ctx);

            child_rs->window_row_numbers[wi] = wi + 1;   /* always sequential */
            if (same_key)
            {
                child_rs->window_ranks[wi] = cur_rank;
                child_rs->window_dense_ranks[wi] = cur_dense;
            }
            else
            {
                cur_rank = wi + 1;
                cur_dense++;
                child_rs->window_ranks[wi] = cur_rank;
                child_rs->window_dense_ranks[wi] = cur_dense;
            }
        }
    }

    /* A pre-sorted result keeps its first top_k rows (the optimizer sets
     * top_k when a Limit is above the Sort), so the operators above it see
     * no more; a result sorted here was cut when it was permuted. */
    if (sort->top_k > 0 && child_rs->row_count > sort->top_k)
        child_rs->row_count = sort->top_k;

    return child_rs;
}

/* A Sort the planner made the late-materialization point rebuilds the
 * stubs below it -- node values built with their id, labels and the keys
 * the plan reads, without the rest of their properties -- in the rows it
 * keeps, after it has ordered and cut them by keys the stubs hold. */
static CypherResultSet *
exec_sort(CypherPlanSort *sort, CypherExecContext *ctx)
{
    CypherResultSet *rs = exec_sort_rows(sort, ctx);

    if (sort->lm_rehydrate)
        cypher_lm_rehydrate(rs, ctx);
    return rs;
}

/* ============================================================================
 * Skip: SKIP n rows
 * ============================================================================ */

static CypherResultSet *
exec_skip(CypherPlanSkip *skip, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    int skip_count;
    int i;
    bool is_literal;

    /* OFFSET was pushed into ScanNodes SQL.
     * Skip executor is a no-op — just pass through child results. */
    if (skip->pushed_down)
        return cypher_exec_plan(skip->base.child, ctx);

    is_literal = (skip->count_expr->ast_expr->tag == CYP_AST_LITERAL_INT ||
                  skip->count_expr->ast_expr->tag == CYP_AST_LITERAL_FLOAT);

    /* For non-literal expressions, register for pre-evaluation by
     * exec_project. This handles the RETURN case where projection
     * overwrites variable slots from earlier clauses. */
    if (!is_literal)
    {
        check_constant_row_count(skip->count_expr->ast_expr, "SKIP", ctx);
        ctx->pending_skip_expr = skip->count_expr->ast_expr;
        ctx->has_precomputed_skip = false;
    }

    child_rs = cypher_exec_plan(skip->base.child, ctx);
    if (child_rs == NULL)
        return NULL;

    if (is_literal)
    {
        CypherExecRow dummy;
        cypher_row_init(&dummy, 1);
        /* Float literal SKIP (e.g. SKIP 1.5) is a SyntaxError. */
        if (skip->count_expr->ast_expr->tag == CYP_AST_LITERAL_FLOAT)
            ereport(ERROR,
                    (errcode(ERRCODE_SYNTAX_ERROR),
                     errmsg("SyntaxError: SKIP must be an integer, got float"),
                     PDB_ERRDETAIL("PDB.SyntaxError.InvalidArgumentType")));
        skip_count =
            row_count_as_int(cypher_eval_expr_float(skip->count_expr->ast_expr, &dummy, ctx));
    }
    else
    {
        /* Try evaluating on first child row (works for WITH case where
         * the variable is in the post-projection row). Only accept
         * numeric results since SKIP/LIMIT must be integers. */
        bool got_value = false;
        if (child_rs->row_count > 0)
        {
            Datum val = cypher_eval_expr(skip->count_expr->ast_expr,
                                         &child_rs->rows[0], ctx);
            if (DatumGetPointer(val) != NULL)
            {
                Jsonb *jb = DatumGetJsonbP(val);
                if (JsonContainerIsScalar(&jb->root))
                {
                    JsonbValue scalar;
                    JsonbExtractScalar(&jb->root, &scalar);
                    if (scalar.type == jbvNumeric)
                    {
                        skip_count = row_count_of(val, "SKIP");
                        got_value = true;
                    }
                }
            }
        }
        /* Fall back to pre-evaluated value (RETURN case where projection
         * overwrites the variable's slot with a non-numeric value) */
        if (!got_value && ctx->has_precomputed_skip)
            skip_count = ctx->precomputed_skip;
        else if (!got_value && child_rs->row_count > 0)
            skip_count = row_count_of(cypher_eval_expr(skip->count_expr->ast_expr,
                                                       &child_rs->rows[0], ctx), "SKIP");
        else if (!got_value)
            skip_count = 0;

        ctx->pending_skip_expr = NULL;
        ctx->has_precomputed_skip = false;
    }

    if (skip_count < 0)
        ereport(ERROR,
                (errcode(ERRCODE_SYNTAX_ERROR),
                 errmsg("SyntaxError: SKIP must be a non-negative "
                        "integer, got %d", skip_count),
                 PDB_ERRDETAIL("PDB.SyntaxError.NegativeIntegerArgument")));

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);

    {
        int emit_count = child_rs->row_count - skip_count;
        if (emit_count > 0)
            cypher_rs_reserve(rs, (uint64) emit_count);
    }

    for (i = skip_count; i < child_rs->row_count; i++)
        cypher_rs_add_row(rs, &child_rs->rows[i]);

    return rs_carry_window(rs, child_rs);
}

/* ============================================================================
 * Sort+Limit Pushdown: when Limit sits on Sort → [Project] → [Filter] →
 * Expand, push ORDER BY + LIMIT into the expand's SQL query. This avoids
 * materializing every expanded row just to sort and take the top N.
 *
 * Example: MATCH (p)-[:KNOWS]-(f)<-[:HAS_CREATOR]-(m) RETURN m ORDER BY
 * m.creationDate DESC LIMIT 20, the recent messages of p's friends:
 * instead of expanding every message, sorting, and taking the top 20,
 * this runs:
 *   SELECT ... FROM pdb_edges e JOIN pdb_nodes n ON ...
 *   WHERE e.to_node IN (friend_ids) ORDER BY ... DESC LIMIT 20
 * ============================================================================ */

/* The sort-limit pushdown's top-down walk takes a source set this large
 * or larger; a smaller one sorts its expansion bottom-up. */
#define TOP_DOWN_MIN_SOURCES 32

/* Append the rows of the current SPI result to rs, at most max_rows
 * (< 0 = all).  Shared by the single-statement scan and the top-k arms. */
static int
scan_append_spi_rows(CypherResultSet *rs, CypherPlanScanNodes *scan,
                     int slot_count, int max_rows)
{
    int i, added = 0;

    if (SPI_processed > 0 && rs->row_capacity == 0)
        cypher_rs_reserve(rs, SPI_processed);

    for (i = 0; i < (int) SPI_processed; i++)
    {
        CypherExecRow row;
        bool isnull;
        int64 node_id;
        char *node_type;
        Datum props;
        bool props_null;
        Datum node_jb;

        if (max_rows >= 0 && added >= max_rows)
            break;
        CHECK_FOR_INTERRUPTS();

        node_id = DatumGetInt64(
            SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc,
                          1, &isnull));
        node_type = SPI_getvalue(SPI_tuptable->vals[i],
                                 SPI_tuptable->tupdesc, 2);
        props = SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc,
                              3, &props_null);

        cypher_row_init(&row, slot_count);
        node_jb = (Datum) 0;
        if (scan->var_slot >= 0 && scan->var_slot < slot_count)
        {
            node_jb = cypher_build_node_jsonb(node_id,
                                              node_type ? node_type : "",
                                              props, props_null);
            row.values[scan->var_slot] = node_jb;
            row.nulls[scan->var_slot] = false;
        }
        if (scan->path_slot >= 0 && scan->path_slot < slot_count)
        {
            Datum elems[1];
            if (DatumGetPointer(node_jb) == NULL)
                node_jb = cypher_build_node_jsonb(node_id,
                                                  node_type ? node_type : "",
                                                  props, props_null);
            elems[0] = node_jb;
            row.values[scan->path_slot] = cypher_make_path_jsonb(elems, 1);
            row.nulls[scan->path_slot] = false;
        }
        cypher_rs_add_row(rs, &row);
        added++;
        if (node_type)
            pfree(node_type);
    }
    return added;
}

/* Hash-entry for the pushdown's Distinct (RowHashEntry is declared
 * further down, past this function). */
/* Entity identity for row-set semantics.  DISTINCT (and the
 * row-set operators sharing these comparators) dedupe a node or
 * relationship VALUE by identity, not serialization — two
 * representations of one entity (a props-elided stub beside the full
 * node) are one row.  Nodes carry _id+_labels, relationships
 * _id+_type; plain maps and scalars keep value semantics. */
static bool
row_value_entity_identity(Datum jb, int64 *id_out, bool *is_edge_out)
{
    Jsonb *j;

    if (DatumGetPointer(jb) == NULL)
        return false;
    j = DatumGetJsonbP(jb);
    if (!JB_ROOT_IS_OBJECT(j))
        return false;
    if (!cypher_jsonb_get_field_int64(jb, PDB_KEY_SYS_ID, id_out))
        return false;
    *is_edge_out =
        (DatumGetPointer(cypher_jsonb_get_field(jb, PDB_KEY_SYS_TYPE))
         != NULL);
    return true;
}

/* A row slot is null when its flag says so, or when its value is absent
 * ((Datum) 0) or a stored JSON null.  Operators carry nulls each their own
 * way -- a flag, a zero datum with the flag clear (aggregate outputs), a
 * JSON null -- so the row hash and equality ask this one predicate, and no
 * producer's spelling can split a DISTINCT or a grouping. */
static inline bool
row_slot_is_null(const CypherExecRow *row, int slot)
{
    return slot >= row->slot_count || row->nulls[slot] ||
           cypher_jsonb_is_null_value(row->values[slot]);
}

/* Fold one value into a DJB2a hash with entity-identity semantics. */
static uint32
row_hash_value(uint32 h, Datum v)
{
    int64 eid;
    bool  isedge;

    if (row_value_entity_identity(v, &eid, &isedge))
    {
        char buf[32];
        const char *p;

        snprintf(buf, sizeof(buf), "%c%lld",
                 isedge ? 'E' : 'N', (long long) eid);
        for (p = buf; *p; p++)
            h = ((h << 5) + h) ^ (unsigned char) *p;
        return h;
    }
    {
        /* the canonical key, as grouping keys the value: 9 and 9.0 hash
         * alike, '9' apart */
        StringInfoData k;
        int i;

        initStringInfo(&k);
        cypher_value_canonical_key(&k, v);
        for (i = 0; i < k.len; i++)
            h = ((h << 5) + h) ^ (unsigned char) k.data[i];
        pfree(k.data);
    }
    return h;
}

/* Non-entity value equality by the canonical key -- the hash's own
 * key, so equal rows always hash alike. */
static bool
row_values_canon_equal(Datum av, Datum bv)
{
    StringInfoData ka, kb;
    bool eq;

    initStringInfo(&ka);
    initStringInfo(&kb);
    cypher_value_canonical_key(&ka, av);
    cypher_value_canonical_key(&kb, bv);
    eq = (ka.len == kb.len && memcmp(ka.data, kb.data, ka.len) == 0);
    pfree(ka.data);
    pfree(kb.data);
    return eq;
}

/* Entity-aware value equality; falls back to the caller's comparison
 * (returns -1) when neither side is an entity. */
static int
row_values_entity_cmp(Datum av, Datum bv)
{
    int64 ia, ib;
    bool  ea, eb;
    bool  enta = row_value_entity_identity(av, &ia, &ea);
    bool  entb = row_value_entity_identity(bv, &ib, &eb);

    if (!enta && !entb)
        return -1;              /* neither: value semantics */
    if (enta != entb)
        return 1;               /* entity vs non-entity: unequal */
    return (ia == ib && ea == eb) ? 0 : 1;
}

typedef struct SortLimitSeenEntry
{
    uint32  hash;
    int     row_index;
} SortLimitSeenEntry;

/* The row hash, narrowed under plexaridb.debug_row_hash_bits: a test of a
 * deduplication's equality check makes distinct rows collide. */
static inline uint32
row_hash_width(uint32 h)
{
    if (plexaridb_debug_row_hash_bits >= 32)
        return h;
    return h & ((1u << plexaridb_debug_row_hash_bits) - 1);
}

/* Hash / equality over an explicit slot LIST -- the Distinct tuple in
 * the sort+limit pushdown lives at the projection's target slots, which
 * are alias-resolved and therefore not necessarily [0, item_count).
 * Same value semantics as row_hash_cols / rows_equal_cols. */
static uint32
row_hash_slots(CypherExecRow *row, const int *slots, int nslots)
{
    uint32 h = 5381;
    int i;

    for (i = 0; i < nslots; i++)
    {
        int si = slots[i];

        if (row_slot_is_null(row, si))
            h = ((h << 5) + h) ^ 0xFF;
        else
            h = row_hash_value(h, row->values[si]);
    }
    return row_hash_width(h);
}

static bool
rows_equal_slots(CypherExecRow *a, CypherExecRow *b,
                 const int *slots, int nslots)
{
    int i;

    for (i = 0; i < nslots; i++)
    {
        int si = slots[i];
        bool a_null = row_slot_is_null(a, si);
        bool b_null = row_slot_is_null(b, si);

        if (a_null && b_null)
            continue;
        if (a_null != b_null)
            return false;
        {
            int ec = row_values_entity_cmp(a->values[si], b->values[si]);

            if (ec >= 0)
            {
                if (ec != 0)
                    return false;
            }
            else if (!row_values_canon_equal(a->values[si], b->values[si]))
                return false;
        }
    }
    return true;
}

static CypherResultSet *
try_sort_limit_pushdown(CypherPlanLimit *lim, int limit_count,
                        CypherExecContext *ctx)
{
    CypherPlanSort *sort;
    CypherPlanNode *walk;
    CypherPlanProject *project = NULL;
    CypherPlanFilter *filter = NULL;
    CypherPlanExpand *exp;
    CypherResultSet *grandchild_rs;
    CypherResultSet *rs;
    int i, j, src_slot, slot_count;
    int64 *src_ids;
    bool *row_valid;
    int src_id_count = 0;
    /* Per-sort-key alias: false=dst (`n` in SQL), true=edge (`e`). */
    bool sort_on_edge[16];
    bool candidates_exhausted = false;
    /* The store-backed form names its anchors $1 (see csr_topo_plan). */
    bool  sortlimit_bound = false;
    Datum sortlimit_sources = (Datum) 0;
    int   sortlimit_nsources = 0;
    /* The frontier seed -- a VarExpand below this Expand that the store
     * serves supplies its frontier as (id, child row) pairs instead of
     * rows; the source variable's slot is stubbed and backfilled for the
     * output rows only. */
    bool   frontier_mode = false;
    /* A child Expand paired for late materialization (stub_dst_props)
     * runs under this Expand's pairing when no post-hoc Filter reads its
     * destination; the output rows are backfilled below, as exec_expand's
     * are. */
    bool   stub_paired = false;
    const CypherPlanExpand *saved_stub_child;
    const CypherPlanExpand *saved_stub_ran;
    void  *fr_handle = NULL;
    int64 *fr_ids = NULL;
    int   *fr_rows = NULL;
    int    fr_n = 0;

    /* Its SQL sorts and limits inside derived tables, and its store form
     * reads the store: it declines under any scope. */
    if (cypher_exec_scope_active(ctx))
        return NULL;

    /* Walk: Limit → [Project] → Sort → [Project] → [Filter] → Expand
     * Non-aggregation plan: Limit(Project(Sort(Expand)))
     * Aggregation plan:     Limit(Sort(Project(Expand))) */
    walk = lim->base.child;
    if (walk == NULL)
        return NULL;

    /* Walk through optional Distinct (RETURN DISTINCT ... ORDER BY ...
     * LIMIT n).  The pushdown then over-fetches
     * sorted candidates, dedups them post-projection IN ORDER, and
     * keeps the first limit_count distinct rows.  Exactness guard: if
     * dedup leaves fewer than limit_count rows while the candidate set
     * was NOT exhaustive, the pushdown declines and the normal plan
     * runs -- a Distinct can legally consume unbounded input to yield N
     * distinct rows, and a fixed over-fetch cannot promise that.  The
     * guard makes the fast path exact-or-absent, never approximate. */
    bool has_distinct = false;
    if (walk->tag == CYP_PLAN_DISTINCT)
    {
        if (!plexaridb_opt_sortlimit_distinct)
            return NULL;
        has_distinct = true;
        walk = walk->child;
        if (walk == NULL)
            return NULL;
    }

    /* Walk through optional outer Project */
    if (walk->tag == CYP_PLAN_PROJECT)
    {
        project = (CypherPlanProject *) walk;
        walk = project->base.child;
    }

    if (walk == NULL || walk->tag != CYP_PLAN_SORT)
        return NULL;
    sort = (CypherPlanSort *) walk;
    /* A Sort the planner made the late-materialization point rebuilds the
     * nodes built without their properties itself, in exec_sort. */
    if (sort->spec_count == 0 || sort->lm_rehydrate)
        return NULL;

    walk = sort->base.child;

    /* Walk through optional inner Project (if not already found) */
    if (walk != NULL && walk->tag == CYP_PLAN_PROJECT && project == NULL)
    {
        project = (CypherPlanProject *) walk;
        walk = project->base.child;
    }
    if (walk != NULL && walk->tag == CYP_PLAN_FILTER)
    {
        filter = (CypherPlanFilter *) walk;
        walk = filter->base.child;
    }
    if (walk == NULL || walk->tag != CYP_PLAN_EXPAND)
        return NULL;

    exp = (CypherPlanExpand *) walk;

    /* The SQL fetches this hop's edges per source id, blind to the edges
     * the input rows arrived by: when a hop below in the clause could bind
     * the same edge, the plan's own Expand checks the trail per row. */
    if (hops_below_may_share_edge(exp->base.child, exp->pattern_seq,
                                  exp->edge_types, exp->edge_type_count))
        return NULL;

    /* A chain that can rank its candidates from a store column is served
     * by the store-backed chain execution, which the multi-hop collapse
     * below this Expand reaches only when this pushdown declines.  The
     * Sort above then finishes the order over the superset that execution
     * returns. */
    if (native_bounded_chain_precheck(exp, ctx))
        return NULL;

    /* Distinct compares the PROJECTED tuple; without a Project there is
     * no defined tuple to compare, so decline. */
    if (has_distinct && (project == NULL || project->return_star))
        return NULL;

    /* Only handle directed expands (RIGHT or LEFT) */
    if (exp->direction == CYP_REL_BOTH)
        return NULL;
    if (exp->dst_var == NULL || exp->src_var == NULL)
        return NULL;
    /* An end or relationship bound before the hop is a constraint the
     * emission below never applies (it writes both slots): the hop's own
     * executor serves it. */
    if (exp->dst_already_bound || exp->edge_already_bound)
        return NULL;

    /* All sort keys must be property access on the Expand's dst_var
     * OR its edge_var.  edge_var sort lets a query that orders by a
     * relationship property (ORDER BY w.workFrom) reach this pushdown --
     * the SQL emitter
     * uses alias `e.properties->>...` for edge keys (and optionally
     * the CSR accessor when configured).  src_var sort isn't
     * supported by the bottom-up emitter (no src-side JOIN). */
    if (sort->spec_count > (int)(sizeof(sort_on_edge)/sizeof(sort_on_edge[0])))
        return NULL;
    for (i = 0; i < sort->spec_count; i++)
    {
        CypherAstNode *key_ast;
        CypherAstPropAccess *pa;
        CypherAstIdent *ident;

        if (sort->specs[i].slot_index >= 0)
            return NULL;    /* post-aggregate sort, not applicable */

        key_ast = sort->specs[i].expr->ast_expr;
        if (key_ast == NULL || key_ast->tag != CYP_AST_PROP_ACCESS)
            return NULL;

        pa = (CypherAstPropAccess *) key_ast;
        if (pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT)
            return NULL;

        ident = (CypherAstIdent *) pa->expr;
        if (strcmp(ident->name, exp->dst_var) == 0)
            sort_on_edge[i] = false;
        else if (exp->edge_var != NULL &&
                 strcmp(ident->name, exp->edge_var) == 0)
            sort_on_edge[i] = true;
        else
            return NULL;
    }

    /* Execute grandchild plan (expand's input).  When the input is a
     * VarExpand whose frontier the store can collect (and no post-hoc
     * Filter would read the stubbed source variable), execute ITS child
     * and take the frontier as ids; the sort-limit query below then
     * runs against bare ids instead of a materialized frontier.  A
     * collect failure runs the VarExpand normally. */
    if (filter == NULL && exp->base.child != NULL &&
        exp->base.child->tag == CYP_PLAN_VAR_EXPAND &&
        native_frontier_fusable_chain(&exp, 1,
                                      (CypherPlanVarExpand *) exp->base.child,
                                      ctx, &fr_handle))
    {
        CypherPlanVarExpand *fvexp = (CypherPlanVarExpand *) exp->base.child;
        CypherResultSet *child_rs = cypher_exec_plan(fvexp->base.child, ctx);

        if (child_rs == NULL || child_rs->row_count == 0)
        {
            rs = palloc0(sizeof(CypherResultSet));
            cypher_rs_init(rs);
            return rs;
        }
        if (native_frontier_collect(fr_handle, fvexp, child_rs, ctx,
                                    &fr_ids, &fr_rows, &fr_n, NULL))
        {
            frontier_mode = true;
            grandchild_rs = child_rs;
        }
        else
            grandchild_rs = cypher_exec_plan(exp->base.child, ctx);
    }
    else
    {
        saved_stub_child = ctx->expand_stub_child;
        stub_paired = filter == NULL && exp->backfill_src_props &&
            exp->src_var != NULL && exp->base.child != NULL &&
            exp->base.child->tag == CYP_PLAN_EXPAND &&
            ((CypherPlanExpand *) exp->base.child)->stub_dst_props;
        ctx->expand_stub_child =
            stub_paired ? (CypherPlanExpand *) exp->base.child : NULL;
        saved_stub_ran = ctx->expand_stub_ran;
        ctx->expand_stub_ran = NULL;
        grandchild_rs = cypher_exec_plan(exp->base.child, ctx);
        stub_paired = stub_paired &&
            ctx->expand_stub_ran == (CypherPlanExpand *) exp->base.child;
        ctx->expand_stub_child = saved_stub_child;
        ctx->expand_stub_ran = saved_stub_ran;
    }
    if (grandchild_rs == NULL || grandchild_rs->row_count == 0)
    {
        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);
        return rs;
    }

    slot_count = ctx->vars->count;
    if (slot_count == 0) slot_count = 1;

    src_slot = cypher_var_table_lookup(ctx->vars, exp->src_var);
    if (src_slot < 0)
    {
        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);
        return rs;
    }

    /* Phase 1: Extract source node IDs (same as exec_expand) */
    src_ids = palloc(grandchild_rs->row_count * sizeof(int64));
    row_valid = palloc0(grandchild_rs->row_count * sizeof(bool));

    if (frontier_mode)
        src_id_count = fr_n;        /* the pairs are the sources */
    else
    for (i = 0; i < grandchild_rs->row_count; i++)
    {
        CypherExecRow *input_row = &grandchild_rs->rows[i];
        Datum src_jb, id_datum;

        if (src_slot >= input_row->slot_count || input_row->nulls[src_slot])
            continue;

        src_jb = input_row->values[src_slot];
        id_datum = cypher_jsonb_get_field(src_jb, PDB_KEY_SYS_ID);
        if (DatumGetPointer(id_datum) == NULL)
            continue;

        src_ids[i] = cypher_jsonb_to_int64(id_datum);
        row_valid[i] = true;
        src_id_count++;
    }

    if (src_id_count == 0)
    {
        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);
        return rs;
    }

    /* Phase 2: Build SQL with ORDER BY + LIMIT */
    {
        StringInfoData sql;
        StringInfoData in_list;
        HASHCTL hash_ctl;
        HTAB *src_id_hash;
        bool first = true;
        int ret;
        int fetch_limit;
        int out_count = 0;

        /* Over-fetch when a post-hoc filter or a Distinct can consume
         * rows before the limit.  For Distinct the factor is a bet, not
         * a bound -- the exactness guard below declines when it loses. */
        fetch_limit = (filter || has_distinct) ? limit_count * 5 : limit_count;
        if (has_distinct && fetch_limit < 100)
            fetch_limit = 100;
        if (fetch_limit < limit_count)
            fetch_limit = limit_count;

        /* Build hash table and IN-list (same as exec_expand) */
        memset(&hash_ctl, 0, sizeof(hash_ctl));
        hash_ctl.keysize = sizeof(int64);
        hash_ctl.entrysize = sizeof(SrcIdHashEntry);
        hash_ctl.hcxt = CurrentMemoryContext;
        src_id_hash = hash_create("sortlimit_src_ids",
                                   src_id_count > 16 ? src_id_count : 16,
                                   &hash_ctl,
                                   HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

        initStringInfo(&in_list);
        {
        int pair_n = frontier_mode ? fr_n : grandchild_rs->row_count;
        int pi;

        for (pi = 0; pi < pair_n; pi++)
        {
            SrcIdHashEntry *entry;
            bool found;
            int64 sid;
            int   ridx;

            if (frontier_mode)
            {
                sid = fr_ids[pi];
                ridx = fr_rows[pi];
            }
            else
            {
                if (!row_valid[pi])
                    continue;
                sid = src_ids[pi];
                ridx = pi;
            }

            entry = hash_search(src_id_hash, &sid, HASH_ENTER, &found);
            if (!found)
            {
                entry->capacity = 4;
                entry->count = 0;
                entry->sample_emitted = 0;
                entry->row_indices = palloc(entry->capacity * sizeof(int));

                if (!first)
                    appendStringInfoChar(&in_list, ',');
                appendStringInfo(&in_list, "%ld", (long) sid);
                first = false;
            }

            if (entry->count >= entry->capacity)
            {
                if (entry->capacity > INT_MAX / 2)
                    ereport(ERROR,
                            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                             errmsg("sort/limit pushdown bucket too large")));
                entry->capacity *= 2;
                entry->row_indices = repalloc(entry->row_indices,
                                              entry->capacity * sizeof(int));
            }
            entry->row_indices[entry->count++] = ridx;
        }
        }

        /* Build SQL query — Column pruning for edge/dst props.
         *
         * Two emission shapes:
         *   - Bottom-up (default): IN-list + JOIN + ORDER BY + LIMIT.  PG plans
         *     this as materialize-all-tuples + top-K-sort.  Fast for small
         *     source sets, slow when the input has thousands of source
         *     IDs.
         *   - Top-down (when plexaridb_expand_top_down_sort_limit=on and
         *     src_id_count >= TOP_DOWN_MIN_SOURCES): order the
         *     destinations, EXISTS-probe connectivity, stop at LIMIT N.  Uses the
         *     OFFSET 0 subquery fence to prevent PG from inlining the
         *     EXISTS+ORDER+LIMIT back into the bottom-up plan.  Same 8-column output shape as
         *     bottom-up so the result-processing loop below is unchanged.
         */
        initStringInfo(&sql);
        {
            const char *edge_props_col = exp->skip_edge_props
                ? "NULL::jsonb" : "e.properties";
            const char *dst_props_col = exp->skip_dst_props
                ? "NULL::jsonb" : "n.properties";
            bool any_sort_on_edge = false;
            for (i = 0; i < sort->spec_count; i++)
                if (sort_on_edge[i]) { any_sort_on_edge = true; break; }

            bool use_top_down =
                plexaridb_expand_top_down_sort_limit
                && src_id_count >= TOP_DOWN_MIN_SOURCES
                && (exp->direction == CYP_REL_RIGHT ||
                    exp->direction == CYP_REL_LEFT)
                && exp->edge_inline_props == NULL
                && exp->edge_where_expr == NULL
                /* dst predicates are FINE top-down: they reference the
                 * inner SELECT's own alias `n` and are emitted there.
                 * Edge predicates stay gated (alias `e` is outside). */
                && exp->dedup_hint == false
                && exp->triadic_src_var == NULL
                && exp->anti_join_count == 0
                && exp->sample_limit == 0
                && exp->edge_already_bound == false
                && exp->dst_id_subquery_sql == NULL
                && exp->dst_id_subquery_sql_param_name == NULL
                && exp->spatial_box == NULL
                && ctx->graph_id == 1   /* store-gate-check: allow -- an SQL emitter
                                         * shape; it emits pdb_scope_clause for both
                                         * n and ex, so it is scope-safe in any catalog */
                /* Top-down emitter sorts inside the dst-only inner
                 * SELECT (alias `n`); edge-keyed ORDER BY needs the
                 * edge alias `e` which is outside that subquery. */
                && !any_sort_on_edge;

            if (use_top_down)
            {
                /* Top-down shape (LATERAL LIMIT 1 binds the canonical src
                 * edge per dst row).  The OFFSET 0 fence keeps PostgreSQL
                 * from inlining the subquery back into the bottom-up
                 * plan. */
                const char *src_join_col;
                const char *dst_join_col;

                if (exp->direction == CYP_REL_RIGHT)
                {
                    src_join_col = "from_node";
                    dst_join_col = "to_node";
                }
                else
                {
                    src_join_col = "to_node";
                    dst_join_col = "from_node";
                }

                appendStringInfo(&sql,
                    "SELECT e.edge_id, e.from_node, e.to_node, e.edge_type, "
                    "%s, n.node_id, array_to_string(n.node_labels, ','), %s "
                    "FROM ( "
                    "    SELECT n.node_id, n.node_labels, n.properties "
                    "    FROM pdb_nodes n "
                    "    WHERE true",
                    edge_props_col, dst_props_col);
                cypher_scope_clause_declined(&sql, "n", PDB_SCOPE_NODE, ctx);
                appendStringInfo(&sql,
                    "      AND EXISTS ( "
                    "          SELECT 1 FROM pdb_edges ex "
                    "          WHERE ex.%s = n.node_id "
                    "            AND ex.%s IN (%s)",
                    dst_join_col, src_join_col, in_list.data);
                cypher_scope_clause_declined(&sql, "ex", PDB_SCOPE_EDGE, ctx);

                if (exp->edge_type_count > 0)
                {
                    appendStringInfoString(&sql, " AND ex.edge_type IN (");
                    for (i = 0; i < exp->edge_type_count; i++)
                    {
                        char *q = quote_literal_cstr(exp->edge_types[i]);
                        if (i > 0)
                            appendStringInfoChar(&sql, ',');
                        appendStringInfoString(&sql, q);
                        pfree(q);
                    }
                    appendStringInfoChar(&sql, ')');
                }

                appendStringInfoString(&sql, " )");  /* close EXISTS */

                /* Optional dst label filter (inner SELECT scope) */
                if (exp->dst_label_count > 0)
                    append_label_filter(&sql, "n.node_labels",
                                        exp->dst_labels,
                                        exp->dst_label_count);
                else if (exp->dst_label)
                {
                    char *q = quote_literal_cstr(exp->dst_label);
                    append_label_cont_and(&sql, "n.node_labels", q);
                    pfree(q);
                }

                /* Folded dst predicates, inside the ordered inner scan.
                 * Same emission the bottom-up branch performs, and the
                 * note on that branch below applies here too: this SQL is
                 * the only thing enforcing them. */
                append_inline_props_sql(&sql, "n", exp->dst_inline_props,
                                        slot_count, ctx);
                append_composite_where_sql(&sql, "n", exp->dst_where_expr);

                appendStringInfoString(&sql, " ORDER BY ");
                for (i = 0; i < sort->spec_count; i++)
                {
                    CypherAstPropAccess *pa =
                        (CypherAstPropAccess *) sort->specs[i].expr->ast_expr;
                    char *q = quote_literal_cstr(pa->prop_name);
                    if (i > 0)
                        appendStringInfoString(&sql, ", ");
                    {
                        char *key = psprintf("(n.properties->%s)", q);

                        cypher_append_sql_order_key(&sql, key,
                                                    !sort->specs[i].ascending);
                        pfree(key);
                    }
                    pfree(q);
                }
                appendStringInfo(&sql,
                    " OFFSET 0 LIMIT %d "
                    ") n "
                    "JOIN LATERAL ( "
                    "    SELECT e.edge_id, e.from_node, e.to_node, e.edge_type, e.properties "
                    "    FROM pdb_edges e "
                    "    WHERE e.%s = n.node_id "
                    "      AND e.%s IN (%s)",
                    fetch_limit, dst_join_col, src_join_col, in_list.data);
                cypher_scope_clause_declined(&sql, "e", PDB_SCOPE_EDGE, ctx);

                if (exp->edge_type_count > 0)
                {
                    appendStringInfoString(&sql, " AND e.edge_type IN (");
                    for (i = 0; i < exp->edge_type_count; i++)
                    {
                        char *q = quote_literal_cstr(exp->edge_types[i]);
                        if (i > 0)
                            appendStringInfoChar(&sql, ',');
                        appendStringInfoString(&sql, q);
                        pfree(q);
                    }
                    appendStringInfoChar(&sql, ')');
                }

                appendStringInfoString(&sql,
                    " LIMIT 1"
                    ") e ON true");
            }
            else if (exp->direction == CYP_REL_RIGHT ||
                     exp->direction == CYP_REL_LEFT)
            {
                const char *dst_col =
                    (exp->direction == CYP_REL_RIGHT) ? "e.to_node"
                                                      : "e.from_node";
                const char *src_col =
                    (exp->direction == CYP_REL_RIGHT) ? "e.from_node"
                                                      : "e.to_node";
                /* This emitter owns the sort/limit-hinted single hop
                 * and never reaches exec_expand's sequence of fast
                 * paths, so it reads the same CSR (compressed sparse
                 * row) topology source as exec_expand's store path: a
                 * set-returning function over the mapped store, batched
                 * over the sources, instead of heap self-joins.  Edge
                 * attributes join through the retained pkey only when
                 * referenced (props kept, edge filters, or an edge
                 * sort key); multi-type hops pass NULL and rely on the
                 * appended edge_type filter, which is exact because the
                 * source includes the delta's pending edge changes. */
                bool use_csr =
                    fused_csr_edges_overlayable() &&    /* overlays pending edge ops */
                    pdb_ctx_default_graph(ctx) &&       /* the store is the default graph's */
                    (exp->edge_type_count != 1 ||
                     graph_store_get_edge_type_id(exp->edge_types[0]) >= 0);

                if (use_csr)
                {
                    bool need_edge_attrs =
                        !exp->skip_edge_props || any_sort_on_edge ||
                        exp->edge_inline_props != NULL ||
                        exp->edge_where_expr != NULL;
                    StringInfoData typearg;
                    StringInfoData topo;        /* the CSR source, aliased c */
                    /* The top-k shape.  When the first sort key is a
                     * property of the destination that is a clean,
                     * null-free column of every destination type the
                     * count store names for the edge type, and nothing
                     * filters the destinations after the walk but a
                     * bound on that key (or nothing), pdb_csr_topk walks
                     * the runs once and emits the fetch limit's best keys
                     * with their ties; the ORDER BY and LIMIT below make
                     * it exact.  Without it, the latest messages of a
                     * person's friends and friends of friends expand
                     * every message of that circle only to sort them
                     * after. */
                    const char *topk_key = NULL;
                    bool    topk_desc = true;
                    bool    topk_has_bound = false;
                    int64   topk_bound = 0;

                    if (exp->edge_type_count == 1 && sort->spec_count >= 1 &&
                        !sort_on_edge[0] && sort->specs[0].expr != NULL &&
                        sort->specs[0].expr->ast_expr != NULL &&
                        sort->specs[0].expr->ast_expr->tag == CYP_AST_PROP_ACCESS &&
                        exp->dst_var != NULL && exp->dst_label == NULL &&
                        exp->dst_label_count == 0 && exp->dst_inline_props == NULL &&
                        exp->edge_where_expr == NULL && exp->edge_inline_props == NULL)
                    {
                        CypherAstPropAccess *spa =
                            (CypherAstPropAccess *) sort->specs[0].expr->ast_expr;
                        CypherAstIdent *sid = (CypherAstIdent *) spa->expr;

                        if (spa->expr != NULL && spa->expr->tag == CYP_AST_IDENT &&
                            sid->name != NULL && strcmp(sid->name, exp->dst_var) == 0 &&
                            spa->prop_name != NULL &&
                            topk_key_servable(exp->edge_types[0],
                                              exp->direction == CYP_REL_RIGHT ? 0 : 1,
                                              spa->prop_name))
                        {
                            bool    desc = !sort->specs[0].ascending;
                            int64   bnd = 0;
                            bool    has = topk_bound_from_where(exp->dst_where_expr,
                                                                exp->dst_var, spa->prop_name,
                                                                desc, ctx, &bnd);

                            if (exp->dst_where_expr == NULL || has)
                            {
                                topk_key = spa->prop_name;
                                topk_desc = desc;
                                topk_has_bound = has;
                                topk_bound = bnd;
                            }
                        }
                    }

                    initStringInfo(&typearg);
                    if (exp->edge_type_count == 1)
                    {
                        char *q = quote_literal_cstr(exp->edge_types[0]);

                        appendStringInfo(&typearg, "%s::text", q);
                        pfree(q);
                    }
                    else
                        appendStringInfoString(&typearg, "NULL::text");

                    initStringInfo(&topo);
                    if (topk_key != NULL)
                    {
                        char   *qk = quote_literal_cstr(topk_key);

                        /* the SRF's (src, dst) as the heap's (from, to) */
                        /* The anchors are $1 (see csr_topo_plan). */
                        appendStringInfo(&topo,
                            "(SELECT t.%s AS from_node, t.%s AS to_node, t.edge_id, "
                            "%s AS edge_type FROM pdb_csr_topk($1, %s, %d, "
                            "%s, %d, %s, ",
                            (exp->direction == CYP_REL_RIGHT) ? "src_node" : "dst_node",
                            (exp->direction == CYP_REL_RIGHT) ? "dst_node" : "src_node",
                            typearg.data, typearg.data,
                            (exp->direction == CYP_REL_RIGHT) ? 0 : 1,
                            qk, fetch_limit, topk_desc ? "true" : "false");
                        if (topk_has_bound)
                            appendStringInfo(&topo, "%lld::bigint) t) c", (long long) topk_bound);
                        else
                            appendStringInfoString(&topo, "NULL::bigint) t) c");
                        pfree(qk);
                        graph_store_record_csr_topk_hit();
                    }
                    else
                        appendStringInfo(&topo,
                            "pdb_csr_expand($1, %s, %d) c",
                            typearg.data,
                            (exp->direction == CYP_REL_RIGHT) ? 0 : 1);

                    if (need_edge_attrs)
                        appendStringInfo(&sql,
                            "SELECT e.edge_id, e.from_node, e.to_node, "
                            "e.edge_type, "
                            "%s, n.node_id, array_to_string(n.node_labels, ','), %s "
                            "FROM (SELECT c.from_node, c.to_node, c.edge_id, "
                            "c.edge_type, " PDB_EDGE_PROPS_COL ", " PDB_SCOPE_MEMBER_LOOKUP("c.edge_id") " "
                            "FROM %s "
                            PDB_EDGE_PAYLOAD_JOIN("c.edge_id") ") e "
                            "JOIN pdb_nodes n ON n.node_id = %s",
                            edge_props_col, dst_props_col,
                            topo.data, dst_col);
                    else
                        appendStringInfo(&sql,
                            "SELECT e.edge_id, e.from_node, e.to_node, "
                            "e.edge_type, "
                            "NULL::jsonb, n.node_id, array_to_string(n.node_labels, ','), %s "
                            "FROM (SELECT c.from_node, c.to_node, c.edge_id, "
                            "c.edge_type, "
                            PDB_SCOPE_MEMBER_LOOKUP("c.edge_id") " "
                            "FROM %s) e "
                            "JOIN pdb_nodes n ON n.node_id = %s",
                            dst_props_col, topo.data, dst_col);
                    pfree(typearg.data);
                    pfree(topo.data);
                    cypher_scope_clause_declined(&sql, "n", PDB_SCOPE_NODE, ctx);
                    appendStringInfoString(&sql, " WHERE TRUE");
                    cypher_scope_clause_declined(&sql, "e", PDB_SCOPE_EDGE, ctx);
                    graph_store_record_csr_topo_hit();
                    sortlimit_sources = id_list_to_array(in_list.data,
                                                         &sortlimit_nsources);
                    sortlimit_bound = true;
                }
                else
                {
                    appendStringInfo(&sql,
                        "SELECT e.edge_id, e.from_node, e.to_node, e.edge_type, "
                        "%s, n.node_id, array_to_string(n.node_labels, ','), %s "
                        "FROM pdb_edges e JOIN pdb_nodes n ON n.node_id = %s",
                        edge_props_col, dst_props_col, dst_col);
                    cypher_scope_clause_declined(&sql, "n", PDB_SCOPE_NODE, ctx);
                    appendStringInfo(&sql,
                        " WHERE %s IN (%s)", src_col, in_list.data);
                    cypher_scope_clause_declined(&sql, "e", PDB_SCOPE_EDGE, ctx);
                }
            }

            if (!use_top_down)
            {
                append_edge_type_filter(&sql, "e", exp->edge_types,
                                        exp->edge_type_count);
                if (exp->dst_label_count > 0)
                    append_label_filter(&sql, "n.node_labels",
                                        exp->dst_labels,
                                        exp->dst_label_count);
                else if (exp->dst_label)
                {
                    char *q = quote_literal_cstr(exp->dst_label);
                    append_label_cont_and(&sql, "n.node_labels", q);
                    pfree(q);
                }

                /* Pushed WHERE predicates.  The planner folds a
                 * WHERE on the Expand's dst into dst_where_expr and
                 * removes the Filter node (the plan prints
                 * [sort-predicate-combined]), so try_sort_limit_pushdown's
                 * post-hoc filter application sees filter == NULL and
                 * this SQL is the ONLY thing enforcing the predicate.
                 * ORDER BY + LIMIT without it would select the top rows
                 * of an UNFILTERED set -- rows that fail the WHERE, while
                 * count(*) over the same MATCH+WHERE and ORDER BY without
                 * LIMIT stay correct, so only the two together leak.
                 * Inline props and the edge predicate ride the same
                 * path. */
                append_inline_props_sql(&sql, "n", exp->dst_inline_props,
                                        slot_count, ctx);
                append_composite_where_sql(&sql, "n", exp->dst_where_expr);
                append_inline_props_sql(&sql, "e", exp->edge_inline_props,
                                        slot_count, ctx);
                append_composite_where_sql(&sql, "e", exp->edge_where_expr);

                /* ORDER BY from sort specs (bottom-up shape; top-down
                 * shape applied ORDER BY inside the inner SELECT). */
                appendStringInfoString(&sql, " ORDER BY ");
                for (i = 0; i < sort->spec_count; i++)
                {
                    CypherAstPropAccess *pa =
                        (CypherAstPropAccess *) sort->specs[i].expr->ast_expr;
                    char *q = quote_literal_cstr(pa->prop_name);
                    if (i > 0)
                        appendStringInfoString(&sql, ", ");
                    {
                        /* The edge's or the node's jsonb value (->, no
                         * function-call boundary per row) in Cypher's
                         * order. */
                        char *key = psprintf(sort_on_edge[i]
                                                 ? "(e.properties->%s)"
                                                 : "(n.properties->%s)", q);

                        cypher_append_sql_order_key(&sql, key,
                                                    !sort->specs[i].ascending);
                        pfree(key);
                    }
                    pfree(q);
                }

                appendStringInfo(&sql, " LIMIT %d", fetch_limit);
            }
        }
        pfree(in_list.data);

        if (plexaridb_log_expand_sql)
            elog(LOG, "pdb_expand_sql[sortlimit]: %s", sql.data);
        /* Every form below runs the SELECT with read_only=true. */
        if (sortlimit_bound)
        {
            Oid         argtypes[1] = {INT8ARRAYOID};
            SPIPlanPtr  kept = csr_topo_plan(sql.data, sortlimit_nsources,
                                             false);

            ret = kept != NULL
                ? SPI_execute_plan(kept, &sortlimit_sources, NULL, true, 0)
                : SPI_execute_with_args(sql.data, 1, argtypes, &sortlimit_sources,
                                        NULL, true, 0);
        }
        else
            ret = SPI_execute(sql.data, true, 0);
        if (plexaridb_log_expand_sql)
            elog(LOG, "pdb_expand_sql[sortlimit]: ret=%d rows=%lu fetch=%d",
                 ret, (unsigned long) SPI_processed, fetch_limit);
        pfree(sql.data);

        if (ret != SPI_OK_SELECT)
        {
            hash_destroy(src_id_hash);
            return NULL;
        }

        /* Phase 3: Build result rows from SQL results */
        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);

        {
        int out_cap = has_distinct ? fetch_limit : limit_count;
        /* The post-hoc Filter can run statements of its own (a pattern
         * comprehension, a subquery, a procedure), each replacing
         * SPI_tuptable and SPI_processed: this statement's rows are read
         * through locals, which those leave alone. */
        SPITupleTable *tt = SPI_tuptable;
        int nrows = (int) SPI_processed;

        for (j = 0; j < nrows && out_count < out_cap; j++)
        {
            bool isnull;
            int64 edge_id, from_node, to_node, dst_node_id, match_src_id;
            char *edge_type_str, *dst_node_type;
            Datum edge_props, dst_props;
            bool edge_props_null, dst_props_null;
            Datum edge_jb, dst_jb;
            SrcIdHashEntry *entry;

            edge_id = DatumGetInt64(
                SPI_getbinval(tt->vals[j], tt->tupdesc,
                              1, &isnull));
            from_node = DatumGetInt64(
                SPI_getbinval(tt->vals[j], tt->tupdesc,
                              2, &isnull));
            to_node = DatumGetInt64(
                SPI_getbinval(tt->vals[j], tt->tupdesc,
                              3, &isnull));
            edge_type_str = SPI_getvalue(tt->vals[j],
                                         tt->tupdesc, 4);
            edge_props = SPI_getbinval(tt->vals[j],
                                       tt->tupdesc, 5,
                                       &edge_props_null);
            dst_node_id = DatumGetInt64(
                SPI_getbinval(tt->vals[j], tt->tupdesc,
                              6, &isnull));
            dst_node_type = SPI_getvalue(tt->vals[j],
                                         tt->tupdesc, 7);
            dst_props = SPI_getbinval(tt->vals[j],
                                      tt->tupdesc, 8,
                                      &dst_props_null);

            edge_jb = cypher_build_edge_jsonb(edge_id, from_node, to_node,
                                              edge_type_str ? edge_type_str : "",
                                              edge_props, edge_props_null);
            dst_jb = cypher_build_node_jsonb(dst_node_id,
                                             dst_node_type ? dst_node_type : "",
                                             dst_props, dst_props_null);

            if (exp->direction == CYP_REL_RIGHT)
                match_src_id = from_node;
            else
                match_src_id = to_node;

            entry = hash_search(src_id_hash, &match_src_id, HASH_FIND, NULL);
            if (entry &&
                !(exp->sample_limit > 0 &&
                  entry->sample_emitted >= exp->sample_limit))
            {
                int k;
                for (k = 0; k < entry->count && out_count < out_cap; k++)
                {
                    int row_idx = entry->row_indices[k];
                    CypherExecRow new_row;

                    new_row = cypher_row_copy(&grandchild_rs->rows[row_idx]);
                    row_ensure_slots(&new_row, slot_count);

                    /* The frontier variable was never a row; stub it
                     * with the matched id, backfilled after the loop for
                     * the output rows only. */
                    if (frontier_mode && src_slot >= 0 && src_slot < slot_count)
                    {
                        new_row.values[src_slot] = cypher_build_node_jsonb(
                            match_src_id, "", (Datum) 0, true);
                        new_row.nulls[src_slot] = false;
                    }

                    if (exp->edge_slot >= 0 && exp->edge_slot < slot_count)
                    {
                        new_row.values[exp->edge_slot] = edge_jb;
                        new_row.nulls[exp->edge_slot] = false;
                    }
                    if (exp->dst_slot >= 0 && exp->dst_slot < slot_count)
                    {
                        new_row.values[exp->dst_slot] = dst_jb;
                        new_row.nulls[exp->dst_slot] = false;
                    }

                    /* Apply filter post-hoc if present */
                    if (filter &&
                        !cypher_eval_expr_bool(filter->predicate->ast_expr,
                                               &new_row, ctx))
                        continue;

                    cypher_rs_add_row(rs, &new_row);
                    out_count++;

                    /* Per-source sample limit increment */
                    if (exp->sample_limit > 0)
                    {
                        entry->sample_emitted++;
                        if (entry->sample_emitted >= exp->sample_limit)
                            break;
                    }
                }
            }

            if (edge_type_str) pfree(edge_type_str);
            if (dst_node_type) pfree(dst_node_type);
        }

        /* Exhaustive iff the SQL returned fewer candidates than its own
         * LIMIT (no more exist) AND distribution consumed them all
         * without hitting the output cap.  Only then is a short Distinct
         * result provably complete. */
        candidates_exhausted = (nrows < fetch_limit && j >= nrows);
        }

        hash_destroy(src_id_hash);

        /* The Filter over the over-fetch is the same bet as a Distinct:
         * a short result stands only when the candidates ran out;
         * otherwise the normal plan answers. */
        if (filter != NULL && out_count < limit_count && !candidates_exhausted)
        {
            if (plexaridb_log_expand_sql)
                elog(LOG, "pdb_expand_sql[sortlimit]: filter kept %d of %d, declined",
                     out_count, limit_count);
            return NULL;
        }
    }

    if (stub_paired)
        native_backfill_var_props(rs, exp, ctx);
    if (frontier_mode)
    {
        /* Survivors only: the projection above reads the frontier
         * variable's properties, which the stubs do not carry. */
        native_backfill_var_props(rs, exp, ctx);
        graph_store_record_native_frontier();
        pfree(fr_ids);
        pfree(fr_rows);
        pfree(fr_handle);
    }

    /* Apply project post-hoc if present */
    if (project && !project->return_star)
    {
        CypherResultSet *proj_rs = palloc0(sizeof(CypherResultSet));
        int  dedup_slots[64];
        int  dedup_nslots = 0;
        bool dedup_slots_set = false;

        cypher_rs_init(proj_rs);

        for (i = 0; i < rs->row_count; i++)
        {
            CypherExecRow out_row;
            int proj_slot_count;

            proj_slot_count = project->item_count;
            if (ctx->vars->count > proj_slot_count)
                proj_slot_count = ctx->vars->count;

            cypher_row_init(&out_row, proj_slot_count);

            for (j = 0; j < rs->rows[i].slot_count && j < proj_slot_count; j++)
            {
                out_row.values[j] = rs->rows[i].values[j];
                out_row.nulls[j] = rs->rows[i].nulls[j];
            }

            {
                Datum      *vals = palloc(project->item_count * sizeof(Datum));
                bool       *nulls = palloc(project->item_count * sizeof(bool));

                for (j = 0; j < project->item_count; j++)
                {
                    vals[j] = cypher_eval_expr(project->items[j].expr->ast_expr,
                                               &rs->rows[i], ctx);
                    nulls[j] = cypher_jsonb_is_null_value(vals[j]);
                }
                project_place_items(project, &out_row, vals, nulls,
                                    proj_slot_count, ctx);
                pfree(vals);
                pfree(nulls);
            }

            /* The Distinct tuple is compared where the items are read
             * from: a RETURN's columns, a WITH's alias slots. */
            if (!dedup_slots_set)
            {
                for (j = 0; j < project->item_count &&
                     dedup_nslots < (int) lengthof(dedup_slots); j++)
                    dedup_slots[dedup_nslots++] = project_item_slot(project, j, ctx);
                dedup_slots_set = true;
            }

            cypher_rs_add_row(proj_rs, &out_row);
        }

        /* Distinct: in-order dedup on the projected tuple, first
         * limit_count survivors.  Exactness guard: a short result is
         * only returned when the candidate set was exhaustive;
         * otherwise decline and let the full plan run. */
        if (has_distinct)
        {
            CypherResultSet *dd_rs = palloc0(sizeof(CypherResultSet));
            HASHCTL dctl;
            HTAB   *seen;

            if (project->item_count > (int) lengthof(dedup_slots))
                return NULL;    /* tuple wider than the key buffer */

            cypher_rs_init(dd_rs);
            memset(&dctl, 0, sizeof(dctl));
            dctl.keysize = sizeof(uint32);
            dctl.entrysize = sizeof(SortLimitSeenEntry);
            dctl.hcxt = CurrentMemoryContext;
            seen = hash_create("sortlimit_distinct_seen",
                               proj_rs->row_count > 16
                                   ? proj_rs->row_count : 16,
                               &dctl, HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

            for (i = 0; i < proj_rs->row_count &&
                        dd_rs->row_count < limit_count; i++)
            {
                uint32 h = row_hash_slots(&proj_rs->rows[i],
                                          dedup_slots, dedup_nslots);
                SortLimitSeenEntry *entry = (SortLimitSeenEntry *)
                    hash_search(seen, &h, HASH_FIND, NULL);
                bool dup = false;

                if (entry != NULL)
                {
                    int di;

                    /* Hash hit: verify against every emitted row (also
                     * covers bucket collisions). */
                    for (di = 0; di < dd_rs->row_count && !dup; di++)
                        if (rows_equal_slots(&proj_rs->rows[i],
                                             &dd_rs->rows[di],
                                             dedup_slots, dedup_nslots))
                            dup = true;
                }
                if (!dup)
                {
                    bool found;

                    cypher_rs_add_row(dd_rs, &proj_rs->rows[i]);
                    entry = (SortLimitSeenEntry *)
                        hash_search(seen, &h, HASH_ENTER, &found);
                    if (!found)
                        entry->row_index = dd_rs->row_count - 1;
                }
            }
            hash_destroy(seen);

            if (plexaridb_log_expand_sql)
                elog(LOG, "pdb_sortlimit_distinct: in=%d out=%d exhausted=%d",
                     proj_rs->row_count, dd_rs->row_count,
                     (int) candidates_exhausted);
            if (dd_rs->row_count < limit_count && !candidates_exhausted)
                return NULL;    /* starved: exact-or-absent, so absent */

            return dd_rs;
        }

        return proj_rs;
    }

    return rs;
}

/* ============================================================================
 * Limit: LIMIT n rows
 * ============================================================================ */

static CypherResultSet *
exec_limit(CypherPlanLimit *lim, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    int limit_count;
    int i;
    int count;
    bool is_literal;

    /* Check if limit expression is a literal (can evaluate without rows) */
    is_literal = (lim->count_expr->ast_expr->tag == CYP_AST_LITERAL_INT ||
                  lim->count_expr->ast_expr->tag == CYP_AST_LITERAL_FLOAT);

    if (is_literal)
    {
        CypherExecRow dummy;
        cypher_row_init(&dummy, 1);
        /* Float literal LIMIT (e.g. LIMIT 1.5) is a SyntaxError. */
        if (lim->count_expr->ast_expr->tag == CYP_AST_LITERAL_FLOAT)
            ereport(ERROR,
                    (errcode(ERRCODE_SYNTAX_ERROR),
                     errmsg("SyntaxError: LIMIT must be an integer, got float"),
                     PDB_ERRDETAIL("PDB.SyntaxError.InvalidArgumentType")));
        limit_count =
            row_count_as_int(cypher_eval_expr_float(lim->count_expr->ast_expr, &dummy, ctx));

        /* Negative LIMIT is a SyntaxError per Cypher spec.  TCK
         * rejects `LIMIT -1` etc. */
        if (limit_count < 0)
            ereport(ERROR,
                    (errcode(ERRCODE_SYNTAX_ERROR),
                     errmsg("SyntaxError: LIMIT must be a non-negative integer, got %d",
                            limit_count),
                     PDB_ERRDETAIL("PDB.SyntaxError.NegativeIntegerArgument")));
        /* LIMIT 0 bounds the rows returned, never the side effects: a
         * child that only reads is not run; one that writes runs, and
         * none of its rows is returned. */
        if (limit_count == 0 && cypher_plan_reads_only(lim->base.child))
        {
            rs = palloc0(sizeof(CypherResultSet));
            cypher_rs_init(rs);
            return rs;
        }

        /* Try Sort+Limit pushdown (only for literal limits) */
        if (plexaridb_sort_limit_pushdown &&
            limit_count > 0 && limit_count <= 1000)
        {
            CypherResultSet *pushdown_rs =
                try_sort_limit_pushdown(lim, limit_count, ctx);
            if (pushdown_rs != NULL)
                return pushdown_rs;
        }
    }
    else
    {
        check_constant_row_count(lim->count_expr->ast_expr, "LIMIT", ctx);

        /* Register for pre-evaluation by exec_project (RETURN case) */
        ctx->pending_limit_expr = lim->count_expr->ast_expr;
        ctx->has_precomputed_limit = false;
    }

    child_rs = cypher_exec_plan(lim->base.child, ctx);
    if (child_rs == NULL)
        return NULL;

    if (!is_literal)
    {
        /* Try evaluating on first child row (works for WITH case).
         * Only accept numeric results since LIMIT must be an integer. */
        bool got_value = false;
        if (child_rs->row_count > 0)
        {
            Datum val = cypher_eval_expr(lim->count_expr->ast_expr,
                                         &child_rs->rows[0], ctx);
            if (DatumGetPointer(val) != NULL)
            {
                Jsonb *jb = DatumGetJsonbP(val);
                if (JsonContainerIsScalar(&jb->root))
                {
                    JsonbValue scalar;
                    JsonbExtractScalar(&jb->root, &scalar);
                    if (scalar.type == jbvNumeric)
                    {
                        limit_count = row_count_of(val, "LIMIT");
                        got_value = true;
                    }
                }
            }
        }
        /* Fall back to pre-evaluated value (RETURN case) */
        if (!got_value && ctx->has_precomputed_limit)
            limit_count = ctx->precomputed_limit;
        else if (!got_value && child_rs->row_count > 0)
            limit_count = row_count_of(cypher_eval_expr(lim->count_expr->ast_expr,
                                                        &child_rs->rows[0], ctx), "LIMIT");
        else if (!got_value)
            limit_count = 0;

        ctx->pending_limit_expr = NULL;
        ctx->has_precomputed_limit = false;
    }

    if (limit_count < 0)
        limit_count = 0;

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);

    count = child_rs->row_count < limit_count
            ? child_rs->row_count : limit_count;

    /* Pre-size rs->rows to exactly the count to be emitted.  Avoids
     * the 2x doubling repalloc rounds when limit is large. */
    if (count > 0)
        cypher_rs_reserve(rs, (uint64) count);

    for (i = 0; i < count; i++)
        cypher_rs_add_row(rs, &child_rs->rows[i]);

    return rs_carry_window(rs, child_rs);
}

/* ============================================================================
 * Distinct: Remove duplicate rows
 * ============================================================================ */

static bool
rows_equal_cols(CypherExecRow *a, CypherExecRow *b, int max_cols)
{
    int cols = a->slot_count > b->slot_count ? a->slot_count : b->slot_count;
    int i;

    if (max_cols > 0 && max_cols < cols)
        cols = max_cols;

    for (i = 0; i < cols; i++)
    {
        bool a_null = row_slot_is_null(a, i);
        bool b_null = row_slot_is_null(b, i);

        if (a_null && b_null)
            continue;
        if (a_null != b_null)
            return false;

        /* An entity by identity, any other value by the canonical
         * key the row hash folds -- grouping's equivalence. */
        {
            Datum av = a->values[i];
            Datum bv = b->values[i];
            if (DatumGetPointer(av) == NULL && DatumGetPointer(bv) == NULL)
                continue;
            if (DatumGetPointer(av) == NULL || DatumGetPointer(bv) == NULL)
                return false;
            {
                int ec = row_values_entity_cmp(av, bv);

                if (ec >= 0)
                {
                    if (ec != 0)
                        return false;
                }
                else if (!row_values_canon_equal(av, bv))
                    return false;
            }
        }
    }

    return true;
}

/* ============================================================================
 * Hash-based row set for optimized INTERSECT/EXCEPT/UNION DISTINCT.
 * O(N+M) hash probes instead of O(N*M) nested-loop comparisons.
 * ============================================================================ */

/* DJB2a hash of a single row's serialized values */
static uint32
row_hash_cols(CypherExecRow *row, int max_cols)
{
    uint32 h = 5381;
    int i;
    int n = row->slot_count;
    if (max_cols > 0 && max_cols < n)
        n = max_cols;

    for (i = 0; i < n; i++)
    {
        if (row_slot_is_null(row, i))
        {
            h = ((h << 5) + h) ^ 0xFF;
        }
        else
            h = row_hash_value(h, row->values[i]);
    }
    return row_hash_width(h);
}

/* Hash table entry for row-set membership testing */
typedef struct RowHashEntry
{
    uint32              hash;           /* hash key (for HASH_ELEM) */
    int                 row_index;      /* index into source result set */
    CypherResultSet    *source_rs;      /* the result set this row belongs to */
    bool                matched;        /* used by INTERSECT ALL tracking */
} RowHashEntry;

/* Build a hash table from a result set for O(1) membership probes.
 * Returns NULL if result set is empty or NULL. */
static HTAB *
build_row_hash_table_cols(CypherResultSet *rs, const char *name, int max_cols)
{
    HASHCTL     ctl;
    HTAB       *htab;
    int         i;

    if (!rs || rs->row_count == 0)
        return NULL;

    memset(&ctl, 0, sizeof(ctl));
    ctl.keysize = sizeof(uint32);
    ctl.entrysize = sizeof(RowHashEntry);
    ctl.hcxt = CurrentMemoryContext;

    htab = hash_create(name, rs->row_count * 2, &ctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    for (i = 0; i < rs->row_count; i++)
    {
        uint32 h = row_hash_cols(&rs->rows[i], max_cols);
        bool found;
        RowHashEntry *entry;

        entry = (RowHashEntry *) hash_search(htab, &h, HASH_ENTER, &found);
        if (!found)
        {
            entry->row_index = i;
            entry->source_rs = rs;
            entry->matched = false;
        }
        /* On collision: keep first entry. Collisions handled by verify
         * via rows_equal_cols() below. */
    }

    return htab;
}

/* Check if a row exists in a hash table, verifying via rows_equal_cols on collision. */
static bool
row_in_hash_cols(HTAB *htab, CypherExecRow *row,
                 CypherResultSet *search_rs, int max_cols)
{
    uint32 h;
    RowHashEntry *entry;

    if (!htab)
        return false;

    h = row_hash_cols(row, max_cols);
    entry = (RowHashEntry *) hash_search(htab, &h, HASH_FIND, NULL);
    if (!entry)
        return false;

    /* Verify match (handles hash collisions) */
    if (rows_equal_cols(row, &entry->source_rs->rows[entry->row_index],
                        max_cols))
        return true;

    /* Hash collision but not equal — fall back to linear scan of
     * rows with same hash. This is rare with good hash distribution. */
    if (search_rs)
    {
        int j;
        for (j = 0; j < search_rs->row_count; j++)
        {
            if (row_hash_cols(&search_rs->rows[j], max_cols) == h &&
                rows_equal_cols(row, &search_rs->rows[j], max_cols))
                return true;
        }
    }

    return false;
}

static CypherResultSet *
exec_distinct(CypherPlanNode *node, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    int i;
    int compare_cols = 0;
    int *slots = NULL;          /* where each projected item's value is */

    child_rs = cypher_exec_plan(node->child, ctx);
    if (child_rs == NULL)
        return NULL;

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);

    /* If child is Project, only compare projection columns — upstream
     * variables remain in higher slots and would falsely make every
     * row look distinct.  A RETURN's items are at [0, item_count).  A
     * WITH's Project writes each item there and then each alias into
     * its variable's slot, which may be another item's position (WITH
     * DISTINCT m, g with m's slot 1): the positional copy is gone, the
     * alias slot holds the value.  Compare a WITH's items there, as the
     * sort+limit pushdown does (row_hash_slots, rows_equal_slots). */
    if (node->child != NULL && node->child->tag == CYP_PLAN_PROJECT)
    {
        CypherPlanProject *proj = (CypherPlanProject *) node->child;
        compare_cols = proj->item_count;
        if (!proj->is_final_return && compare_cols > 0)
        {
            int j;

            slots = palloc(compare_cols * sizeof(int));
            for (j = 0; j < compare_cols; j++)
                slots[j] = project_item_slot(proj, j, ctx);
        }
    }

    /* Output is bounded by child_rs->row_count; pre-size to avoid
     * doubling repalloc rounds when most rows are distinct. */
    if (child_rs->row_count > 0)
        cypher_rs_reserve(rs, (uint64) child_rs->row_count);

    /* O(N) hash dedup: index already-emitted rows by their hash so
     * lookup is O(1) average instead of O(N) linear scan per row. */
    if (child_rs->row_count > 1)
    {
        HASHCTL ctl;
        HTAB   *seen;
        memset(&ctl, 0, sizeof(ctl));
        ctl.keysize = sizeof(uint32);
        ctl.entrysize = sizeof(RowHashEntry);
        ctl.hcxt = CurrentMemoryContext;
        seen = hash_create("distinct_seen",
                           child_rs->row_count * 2, &ctl,
                           HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

        for (i = 0; i < child_rs->row_count; i++)
        {
            uint32 h;
            RowHashEntry *entry;
            bool found;
            bool dup = false;

            CHECK_FOR_INTERRUPTS();

            h = slots ? row_hash_slots(&child_rs->rows[i], slots, compare_cols)
                      : row_hash_cols(&child_rs->rows[i], compare_cols);
            entry = (RowHashEntry *) hash_search(seen, &h, HASH_FIND, NULL);

            if (entry != NULL)
            {
                /* Verify on hash hit — handles collisions.  Bucket
                 * collision => walk rs to find equal row. */
                if (slots ? rows_equal_slots(&child_rs->rows[i],
                                             &entry->source_rs->rows[entry->row_index],
                                             slots, compare_cols)
                          : rows_equal_cols(&child_rs->rows[i],
                                            &entry->source_rs->rows[entry->row_index],
                                            compare_cols))
                    dup = true;
                else
                {
                    int j;
                    for (j = 0; j < rs->row_count; j++)
                    {
                        if (slots ? rows_equal_slots(&child_rs->rows[i],
                                                     &rs->rows[j], slots,
                                                     compare_cols)
                                  : rows_equal_cols(&child_rs->rows[i],
                                                    &rs->rows[j], compare_cols))
                        {
                            dup = true;
                            break;
                        }
                    }
                }
            }

            if (!dup)
            {
                int new_idx = rs->row_count;
                cypher_rs_add_row(rs, &child_rs->rows[i]);
                entry = (RowHashEntry *) hash_search(seen, &h,
                                                     HASH_ENTER, &found);
                if (!found)
                {
                    entry->row_index = new_idx;
                    entry->source_rs = rs;
                    entry->matched = false;
                }
            }
        }

        hash_destroy(seen);
    }
    else
    {
        /* 0 or 1 row — nothing to dedup against. */
        for (i = 0; i < child_rs->row_count; i++)
            cypher_rs_add_row(rs, &child_rs->rows[i]);
    }

    return rs_carry_window(rs, child_rs);
}

/* ============================================================================
 * PathSelect: a GQL path selector's choice among a pattern's paths
 * ============================================================================ */

typedef struct PathSelectEntry
{
    char       *key;            /* the partition, as text */
    int64       length;         /* the path's length */
    int         index;          /* the row's position in the child */
} PathSelectEntry;

static int
path_select_cmp(const void *a, const void *b)
{
    const PathSelectEntry *x = (const PathSelectEntry *) a;
    const PathSelectEntry *y = (const PathSelectEntry *) b;
    int         c = strcmp(x->key, y->key);

    if (c != 0)
        return c;
    if (x->length != y->length)
        return x->length < y->length ? -1 : 1;
    return (x->index > y->index) - (x->index < y->index);
}

/* One value of a partition key: a node or relationship by its identity,
 * anything else by its JSON text, null as a mark of its own. */
static void
path_select_key_value(StringInfo key, const CypherExecRow *row, int slot)
{
    int64       id;
    bool        is_edge;

    appendStringInfoChar(key, '\x1f');
    if (slot < 0 || row_slot_is_null(row, slot))
        appendStringInfoChar(key, 'N');
    else if (row_value_entity_identity(row->values[slot], &id, &is_edge))
        appendStringInfo(key, "%c" INT64_FORMAT, is_edge ? 'E' : 'V', id);
    else
    {
        Jsonb      *jb = DatumGetJsonbP(row->values[slot]);

        appendStringInfoChar(key, 'J');
        appendStringInfoString(key, JsonbToCString(NULL, &jb->root, VARSIZE(jb)));
    }
}

/*
 * The child's rows are one path pattern's paths.  Per partition -- the
 * values carried into the MATCH and the path's two ends -- keep the k
 * shortest (ANY: 1; ties in the order the paths arrived), or for ALL
 * SHORTEST every path of the least length.  Rows keep the child's order.
 */
static CypherResultSet *
exec_path_select(CypherPlanPathSelect *ps, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    PathSelectEntry *entries;
    bool       *keep;
    int        *key_slots;
    int        *varlen_slots;
    int         start_slot;
    int         end_slot;
    int         n;
    int         i;
    int         j;

    child_rs = cypher_exec_plan(ps->base.child, ctx);
    if (child_rs == NULL)
        return NULL;
    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    n = child_rs->row_count;
    if (n == 0)
        return rs;

    start_slot = cypher_var_table_lookup(ctx->vars, ps->start_var);
    end_slot = cypher_var_table_lookup(ctx->vars, ps->end_var);
    key_slots = palloc(sizeof(int) * (ps->n_key + 1));
    for (i = 0; i < ps->n_key; i++)
        key_slots[i] = cypher_var_table_lookup(ctx->vars, ps->key_vars[i]);
    varlen_slots = palloc(sizeof(int) * (ps->n_varlen + 1));
    for (i = 0; i < ps->n_varlen; i++)
        varlen_slots[i] = cypher_var_table_lookup(ctx->vars, ps->varlen_vars[i]);

    entries = palloc(sizeof(PathSelectEntry) * n);
    for (i = 0; i < n; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];
        StringInfoData key;
        int64       length = ps->fixed_hops;

        CHECK_FOR_INTERRUPTS();
        initStringInfo(&key);
        for (j = 0; j < ps->n_key; j++)
            path_select_key_value(&key, row, key_slots[j]);
        path_select_key_value(&key, row, start_slot);
        path_select_key_value(&key, row, end_slot);
        for (j = 0; j < ps->n_varlen; j++)
        {
            int         s = varlen_slots[j];

            if (s >= 0 && !row_slot_is_null(row, s))
            {
                Jsonb      *list = DatumGetJsonbP(row->values[s]);

                if (JB_ROOT_IS_ARRAY(list))
                    length += JB_ROOT_COUNT(list);
            }
        }
        entries[i].key = key.data;
        entries[i].length = length;
        entries[i].index = i;
    }
    qsort(entries, n, sizeof(PathSelectEntry), path_select_cmp);

    keep = palloc0(sizeof(bool) * n);
    for (i = 0; i < n; i = j)
    {
        int         taken = 0;

        for (j = i; j < n && strcmp(entries[j].key, entries[i].key) == 0; j++)
        {
            if (ps->select_mode == CYP_SHORTEST_ALL)
                keep[entries[j].index] = entries[j].length == entries[i].length;
            else if (taken < ps->select_k)
            {
                keep[entries[j].index] = true;
                taken++;
            }
        }
    }

    cypher_rs_reserve(rs, (uint64) n);
    for (i = 0; i < n; i++)
        if (keep[i])
            cypher_rs_add_row(rs, &child_rs->rows[i]);
    return rs;
}

/* ============================================================================
 * Unwind: Expand list into rows
 * ============================================================================ */

static CypherResultSet *
exec_unwind(CypherPlanUnwind *uw, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    int i;
    int slot_count;

    /* If no child, unwind from a single empty row */
    if (uw->base.child)
        child_rs = cypher_exec_plan(uw->base.child, ctx);
    else
    {
        CypherExecRow empty;
        child_rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(child_rs);
        cypher_row_init(&empty, ctx->vars->count);
        cypher_rs_add_row(child_rs, &empty);
    }

    if (child_rs == NULL)
        return NULL;

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    slot_count = ctx->vars->count;

    /* When the child has a single row the list is pre-evaluated once,
     * its length probed, and rs->rows pre-sized.  Avoids both the
     * doubling repalloc chain when N is large AND a second eval inside
     * the per-row loop. */
    Datum cached_list_datum = (Datum) 0;
    bool  have_cached_list = false;
    if (child_rs->row_count == 1)
    {
        cached_list_datum = cypher_eval_expr(uw->list_expr->ast_expr,
                                              &child_rs->rows[0], ctx);
        have_cached_list = true;
        if (DatumGetPointer(cached_list_datum) != NULL &&
            !cypher_jsonb_is_null_value(cached_list_datum))
        {
            Jsonb *jb = DatumGetJsonbP(cached_list_datum);
            if (JsonContainerIsArray(&jb->root) &&
                !JsonContainerIsScalar(&jb->root))
            {
                int n = JsonContainerSize(&jb->root);
                if (n > 0)
                    cypher_rs_reserve(rs, (uint64) n);
            }
        }
    }

    for (i = 0; i < child_rs->row_count; i++)
    {
        Datum list_datum;
        Jsonb *list_jb;
        JsonbIterator *it;
        JsonbValue v;
        JsonbIteratorToken r;

        CHECK_FOR_INTERRUPTS();

        if (have_cached_list && i == 0)
            list_datum = cached_list_datum;
        else
            list_datum = cypher_eval_expr(uw->list_expr->ast_expr,
                                          &child_rs->rows[i], ctx);

        if (DatumGetPointer(list_datum) == NULL ||
            cypher_jsonb_is_null_value(list_datum))
            continue;

        list_jb = DatumGetJsonbP(list_datum);
        /* Spec: UNWIND on a non-list, non-null value is an error
         * (UNWIND 5 AS x raises rather than producing 0 rows). */
        if (!JsonContainerIsArray(&list_jb->root) ||
            JsonContainerIsScalar(&list_jb->root))
            ereport(ERROR,
                    (errcode(ERRCODE_DATATYPE_MISMATCH),
                     errmsg("UNWIND expects a list expression, got a scalar"),
                     errhint("To wrap a scalar, use UNWIND [expr] AS x.")));

        it = JsonbIteratorInit(&list_jb->root);
        while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            if (r == WJB_ELEM)
            {
                CypherExecRow new_row = cypher_row_copy(&child_rs->rows[i]);
                Datum elem_datum = JsonbPGetDatum(JsonbValueToJsonb(&v));

                row_ensure_slots(&new_row, slot_count);

                if (uw->var_slot >= 0 && uw->var_slot < slot_count)
                {
                    new_row.values[uw->var_slot] = elem_datum;
                    new_row.nulls[uw->var_slot] = false;
                }

                cypher_rs_add_row(rs, &new_row);
            }
        }
    }

    return rs;
}

/* ============================================================================
 * LOAD CSV: Read CSV file and bind rows to a variable
 * ============================================================================ */

/*
 * csv_parse_field - Parse one CSV field starting at data[*pos].
 * Handles quoted fields (double-quote enclosed) with escaped quotes ("").
 * Returns palloc'd field string and advances *pos past the field and its
 * trailing delimiter (comma or end-of-line).
 * Sets *end_of_row to true when a line terminator or EOF ends the field.
 */
static char *
csv_parse_field(const char *data, int data_len, int *pos, bool *end_of_row)
{
    StringInfoData buf;
    int p = *pos;

    initStringInfo(&buf);
    *end_of_row = false;

    if (p >= data_len)
    {
        *end_of_row = true;
        return buf.data;
    }

    if (data[p] == '"')
    {
        /* Quoted field */
        p++;  /* skip opening quote */
        while (p < data_len)
        {
            if (data[p] == '"')
            {
                if (p + 1 < data_len && data[p + 1] == '"')
                {
                    /* Escaped quote */
                    appendStringInfoChar(&buf, '"');
                    p += 2;
                }
                else
                {
                    /* End of quoted field */
                    p++;  /* skip closing quote */
                    break;
                }
            }
            else
            {
                appendStringInfoChar(&buf, data[p]);
                p++;
            }
        }
        /* Skip delimiter after quoted field */
        if (p < data_len && data[p] == ',')
            p++;
        else if (p < data_len && (data[p] == '\n' || data[p] == '\r'))
        {
            *end_of_row = true;
            if (data[p] == '\r' && p + 1 < data_len && data[p + 1] == '\n')
                p += 2;
            else
                p++;
        }
        else
            *end_of_row = true;  /* EOF */
    }
    else
    {
        /* Unquoted field */
        while (p < data_len && data[p] != ',' &&
               data[p] != '\n' && data[p] != '\r')
        {
            appendStringInfoChar(&buf, data[p]);
            p++;
        }

        if (p < data_len && data[p] == ',')
            p++;
        else if (p < data_len && (data[p] == '\n' || data[p] == '\r'))
        {
            *end_of_row = true;
            if (data[p] == '\r' && p + 1 < data_len && data[p + 1] == '\n')
                p += 2;
            else
                p++;
        }
        else
            *end_of_row = true;  /* EOF */
    }

    *pos = p;
    return buf.data;
}

/*
 * csv_parse_row - Parse one CSV row into an array of field strings.
 * Returns the number of fields parsed. Sets *fields to a palloc'd array.
 * Advances *pos to the start of the next row.
 */
static int
csv_parse_row(const char *data, int data_len, int *pos,
              char ***fields, int *field_cap)
{
    int count = 0;
    bool end_of_row = false;

    if (*fields == NULL)
    {
        *field_cap = 16;
        *fields = palloc(*field_cap * sizeof(char *));
    }

    while (!end_of_row && *pos < data_len)
    {
        char *field = csv_parse_field(data, data_len, pos, &end_of_row);

        if (count >= *field_cap)
        {
            int new_cap = *field_cap * 2;
            char **new_fields = palloc(new_cap * sizeof(char *));
            memcpy(new_fields, *fields, count * sizeof(char *));
            pfree(*fields);
            *fields = new_fields;
            *field_cap = new_cap;
        }
        (*fields)[count++] = field;
    }

    return count;
}

/*
 * LOAD reads a file on the database server, named by the statement.  That
 * is what COPY FROM a file does, and PostgreSQL grants it only to a role
 * with the privileges of pg_read_server_files (a superuser has them): a
 * role that holds EXECUTE on pdb_cypher alone must not read the server's
 * filesystem.  In a confined session (a scope setting, or row security
 * confining the role) the statement is a tenant's text, and a server file
 * belongs to no tenant: refused whatever the role running it may read.  A
 * bare SET ROLE confines nothing here: the file is read only with the
 * privileges the role in effect holds.  Checked before the file is
 * opened, for the effective role.
 */
static void
load_require_read_server_files(const char *clause)
{
    if (pdb_session_confined())
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("%s from a file is not available in a confined session",
                        clause),
                 errdetail(PDB_CONFINED_DETAIL),
                 errhint("A server file is outside every scope.")));
    if (!has_privs_of_role(GetUserId(), ROLE_PG_READ_SERVER_FILES))
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("permission denied to %s from a file", clause),
                 errdetail("Only roles with privileges of the \"%s\" role may "
                           "read a server file through %s.",
                           "pg_read_server_files", clause)));
}

static CypherResultSet *
exec_load_csv(CypherPlanLoadCsv *lc, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    int i;
    int slot_count;

    /* Get input rows (or single empty row if no child) */
    if (lc->base.child)
        child_rs = cypher_exec_plan(lc->base.child, ctx);
    else
    {
        CypherExecRow empty;
        child_rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(child_rs);
        cypher_row_init(&empty, ctx->vars->count);
        cypher_rs_add_row(child_rs, &empty);
    }

    if (child_rs == NULL)
        return NULL;

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    slot_count = ctx->vars->count;

    for (i = 0; i < child_rs->row_count; i++)
    {
        Datum url_datum;
        char *file_path;
        FILE *fp;
        StringInfoData file_buf;
        char *data;
        int data_len;
        int pos;
        /* Header tracking */
        char **headers = NULL;
        int header_count = 0;
        /* Row parsing workspace */
        char **fields = NULL;
        int field_cap = 0;

        CHECK_FOR_INTERRUPTS();

        /* Evaluate URL expression to get file path */
        url_datum = cypher_eval_expr(lc->url_expr->ast_expr,
                                     &child_rs->rows[i], ctx);
        if (DatumGetPointer(url_datum) == NULL)
            continue;

        file_path = cypher_jsonb_to_cstring(url_datum);
        if (file_path == NULL || file_path[0] == '\0')
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("LOAD CSV: file path cannot be empty")));

        /* Strip file:// prefix if present */
        if (strncmp(file_path, "file://", 7) == 0)
            file_path += 7;

        /* A server file: the role needs pg_read_server_files first. */
        load_require_read_server_files("LOAD CSV");

        /* Read entire file */
        fp = AllocateFile(file_path, "r");
        if (fp == NULL)
            ereport(ERROR,
                    (errcode_for_file_access(),
                     errmsg("LOAD CSV: could not open file \"%s\": %m",
                            file_path)));

        initStringInfo(&file_buf);
        {
            char buf[8192];
            size_t nread;

            while ((nread = fread(buf, 1, sizeof(buf), fp)) > 0)
                appendBinaryStringInfo(&file_buf, buf, (int) nread);
        }
        FreeFile(fp);

        data = file_buf.data;
        data_len = file_buf.len;
        pos = 0;

        /* Skip UTF-8 BOM if present */
        if (data_len >= 3 &&
            (unsigned char) data[0] == 0xEF &&
            (unsigned char) data[1] == 0xBB &&
            (unsigned char) data[2] == 0xBF)
            pos = 3;

        /* Parse header row if WITH HEADERS */
        if (lc->with_headers && pos < data_len)
        {
            header_count = csv_parse_row(data, data_len, &pos,
                                         &headers, &field_cap);
            /* Reset fields for data rows */
            fields = NULL;
            field_cap = 0;
        }

        /* Parse data rows */
        while (pos < data_len)
        {
            CypherExecRow new_row;
            Datum row_datum;
            int field_count;
            int j;

            CHECK_FOR_INTERRUPTS();

            /* Skip empty lines */
            if (data[pos] == '\n')
            {
                pos++;
                continue;
            }
            if (data[pos] == '\r')
            {
                pos++;
                if (pos < data_len && data[pos] == '\n')
                    pos++;
                continue;
            }

            field_count = csv_parse_row(data, data_len, &pos,
                                        &fields, &field_cap);

            if (field_count == 0)
                continue;

            /* Build JSONB datum for this row */
            if (lc->with_headers && headers != NULL)
            {
                /* Map: {header1: val1, header2: val2, ...} */
                const char **keys;
                Datum *values;
                int map_count;

                map_count = header_count < field_count
                            ? header_count : field_count;
                keys = palloc(map_count * sizeof(char *));
                values = palloc(map_count * sizeof(Datum));

                for (j = 0; j < map_count; j++)
                {
                    keys[j] = headers[j];
                    if (lc->null_string != NULL &&
                        strcmp(fields[j], lc->null_string) == 0)
                        values[j] = cypher_make_jsonb_null();
                    else
                        values[j] = cypher_make_jsonb_string(fields[j]);
                }

                row_datum = make_jsonb_map(keys, values, map_count);
                pfree(keys);
                pfree(values);
            }
            else
            {
                /* Array: [val1, val2, ...] */
                Datum *elements;

                elements = palloc(field_count * sizeof(Datum));
                for (j = 0; j < field_count; j++)
                {
                    if (lc->null_string != NULL &&
                        strcmp(fields[j], lc->null_string) == 0)
                        elements[j] = cypher_make_jsonb_null();
                    else
                        elements[j] = cypher_make_jsonb_string(fields[j]);
                }

                row_datum = make_jsonb_list(elements, field_count);
                pfree(elements);
            }

            /* Copy parent row and bind the CSV row datum */
            new_row = cypher_row_copy(&child_rs->rows[i]);
            row_ensure_slots(&new_row, slot_count);

            if (lc->var_slot >= 0 && lc->var_slot < slot_count)
            {
                new_row.values[lc->var_slot] = row_datum;
                new_row.nulls[lc->var_slot] = false;
            }

            cypher_rs_add_row(rs, &new_row);
        }

        pfree(file_buf.data);
    }

    return rs;
}

/* ============================================================================
 * LOAD JSONL: Read JSONL file and bind rows as JSONB values
 * ============================================================================ */

static CypherResultSet *
exec_load_jsonl(CypherPlanLoadJsonl *lj, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    int i;
    int slot_count;

    /* Get input rows (or single empty row if no child) */
    if (lj->base.child)
        child_rs = cypher_exec_plan(lj->base.child, ctx);
    else
    {
        CypherExecRow empty;
        child_rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(child_rs);
        cypher_row_init(&empty, ctx->vars->count);
        cypher_rs_add_row(child_rs, &empty);
    }

    if (child_rs == NULL)
        return NULL;

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    slot_count = ctx->vars->count;

    for (i = 0; i < child_rs->row_count; i++)
    {
        Datum path_datum;
        char *file_path;
        FILE *fp;
        StringInfoData file_buf;
        char *data;
        int data_len;
        int pos;
        int line_number;

        CHECK_FOR_INTERRUPTS();

        /* Evaluate path expression */
        path_datum = cypher_eval_expr(lj->path_expr->ast_expr,
                                      &child_rs->rows[i], ctx);
        if (DatumGetPointer(path_datum) == NULL)
            continue;

        file_path = cypher_jsonb_to_cstring(path_datum);
        if (file_path == NULL || file_path[0] == '\0')
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("LOAD JSONL: file path cannot be empty")));

        /* Strip file:// prefix if present */
        if (strncmp(file_path, "file://", 7) == 0)
            file_path += 7;

        /* A server file: the role needs pg_read_server_files first. */
        load_require_read_server_files("LOAD JSONL");

        /* Read entire file */
        fp = AllocateFile(file_path, "r");
        if (fp == NULL)
            ereport(ERROR,
                    (errcode_for_file_access(),
                     errmsg("LOAD JSONL: could not open file \"%s\": %m",
                            file_path)));

        initStringInfo(&file_buf);
        {
            char buf[8192];
            size_t nread;

            while ((nread = fread(buf, 1, sizeof(buf), fp)) > 0)
                appendBinaryStringInfo(&file_buf, buf, (int) nread);
        }
        FreeFile(fp);

        data = file_buf.data;
        data_len = file_buf.len;
        pos = 0;
        line_number = 0;

        /* Skip UTF-8 BOM if present */
        if (data_len >= 3 &&
            (unsigned char) data[0] == 0xEF &&
            (unsigned char) data[1] == 0xBB &&
            (unsigned char) data[2] == 0xBF)
            pos = 3;

        /* Parse line by line */
        while (pos < data_len)
        {
            CypherExecRow new_row;
            Datum row_datum;
            int line_start;
            int line_end;

            CHECK_FOR_INTERRUPTS();

            /* Skip empty lines and carriage returns */
            if (data[pos] == '\n')
            {
                pos++;
                continue;
            }
            if (data[pos] == '\r')
            {
                pos++;
                if (pos < data_len && data[pos] == '\n')
                    pos++;
                continue;
            }

            /* Find end of line */
            line_start = pos;
            while (pos < data_len && data[pos] != '\n' && data[pos] != '\r')
                pos++;
            line_end = pos;

            /* Skip trailing \r\n */
            if (pos < data_len && data[pos] == '\r')
                pos++;
            if (pos < data_len && data[pos] == '\n')
                pos++;

            line_number++;

            /* Null-terminate the line for jsonb_in */
            {
                char saved = data[line_end];
                data[line_end] = '\0';

                /* Parse JSON line to JSONB */
                row_datum = DirectFunctionCall1(jsonb_in,
                                CStringGetDatum(data + line_start));

                data[line_end] = saved;
            }

            /* Copy parent row and bind the JSONL row datum */
            new_row = cypher_row_copy(&child_rs->rows[i]);
            row_ensure_slots(&new_row, slot_count);

            if (lj->var_slot >= 0 && lj->var_slot < slot_count)
            {
                new_row.values[lj->var_slot] = row_datum;
                new_row.nulls[lj->var_slot] = false;
            }

            cypher_rs_add_row(rs, &new_row);
        }

        pfree(file_buf.data);
    }

    return rs;
}

/* ============================================================================
 * CALL: Execute a PostgreSQL function via SPI
 * ============================================================================ */

static Datum
spi_datum_to_jsonb(Datum val, Oid typid, bool isnull)
{
    check_stack_depth();

    if (isnull)
        return cypher_make_jsonb_null();

    switch (typid)
    {
        case INT2OID:
            return cypher_make_jsonb_int((int64) DatumGetInt16(val));
        case INT4OID:
            return cypher_make_jsonb_int((int64) DatumGetInt32(val));
        case INT8OID:
            return cypher_make_jsonb_int(DatumGetInt64(val));
        case FLOAT4OID:
            return cypher_make_jsonb_float4(DatumGetFloat4(val));
        case FLOAT8OID:
            return cypher_make_jsonb_float(DatumGetFloat8(val));
        case BOOLOID:
            return cypher_make_jsonb_bool(DatumGetBool(val));
        case JSONBOID:
            return val;
        case TEXTOID:
        case VARCHAROID:
        {
            char *str = TextDatumGetCString(val);
            return cypher_make_jsonb_string(str);
        }
        case NAMEOID:
            /* name is a fixed-length C string, not a varlena like text */
            return cypher_make_jsonb_string(pstrdup(NameStr(*DatumGetName(val))));
        case NUMERICOID:
        {
            /* Convert numeric to float8 */
            double d = DatumGetFloat8(DirectFunctionCall1(
                                        numeric_float8, val));
            return cypher_make_jsonb_float(d);
        }
        case INT4ARRAYOID:
        case INT8ARRAYOID:
        case FLOAT4ARRAYOID:
        case FLOAT8ARRAYOID:
        case TEXTARRAYOID:
        {
            /* SPI-returned PG arrays — convert to a Cypher list (JSONB array)
             * so size()/list functions/index access work as Neo4j users expect.
             * Without this, callers like CALL pdb.find_shortest_path() YIELD path
             * see size(path) operate on the text serialization '{2,501}' rather
             * than the 2-element list. */
            ArrayType  *arr = DatumGetArrayTypeP(val);
            Datum      *elems;
            bool       *nulls;
            int         n;
            Oid         elem_type = ARR_ELEMTYPE(arr);
            int16       elem_len;
            bool        elem_byval;
            char        elem_align;
            Datum      *elem_datums;
            int         i;
            Datum       result;

            get_typlenbyvalalign(elem_type, &elem_len, &elem_byval, &elem_align);
            deconstruct_array(arr, elem_type, elem_len, elem_byval, elem_align,
                              &elems, &nulls, &n);

            elem_datums = palloc(n * sizeof(Datum));
            for (i = 0; i < n; i++)
                elem_datums[i] = spi_datum_to_jsonb(elems[i], elem_type, nulls[i]);

            result = make_jsonb_list(elem_datums, n);
            pfree(elem_datums);
            return result;
        }
        default:
        {
            /* Fall back to text representation via type's output function */
            Oid typoutput;
            bool typIsVarlena;
            char *str;
            getTypeOutputInfo(typid, &typoutput, &typIsVarlena);
            str = OidOutputFunctionCall(typoutput, val);
            return cypher_make_jsonb_string(str);
        }
    }
}

/* Serialize a Cypher JSONB datum to a SQL literal string */
static void
append_jsonb_as_sql_literal(StringInfo buf, Datum val)
{
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;

    if (DatumGetPointer(val) == NULL)
    {
        appendStringInfoString(buf, "NULL");
        return;
    }

    jb = DatumGetJsonbP(val);
    if (!JsonContainerIsScalar(&jb->root))
    {
        /* Non-scalar (array/object) — serialize as text + quote_literal
         * so embedded single quotes in the JSON (e.g. {"k":"O'Brien"})
         * don't break out of the SQL string literal. */
        char *str = JsonbToCString(NULL, &jb->root, VARSIZE(jb));
        char *q = quote_literal_cstr(str);
        appendStringInfoString(buf, q);
        pfree(q);
        pfree(str);
        return;
    }

    /* Extract scalar value */
    it = JsonbIteratorInit(&jb->root);
    JsonbIteratorNext(&it, &v, true); /* WJB_BEGIN_ARRAY (scalar container) */
    JsonbIteratorNext(&it, &v, true); /* WJB_ELEM (the actual value) */

    switch (v.type)
    {
        case jbvString:
        {
            /* Escape the string value with quote_literal_cstr, which
             * also handles standard_conforming_strings=off (backslash
             * escapes): doubling the quotes alone is safe only when that
             * setting is on. */
            char *str = pnstrdup(v.val.string.val, v.val.string.len);
            char *q = quote_literal_cstr(str);
            appendStringInfoString(buf, q);
            pfree(q);
            pfree(str);
            break;
        }
        case jbvNumeric:
        {
            char *numstr = DatumGetCString(
                DirectFunctionCall1(numeric_out,
                                     NumericGetDatum(v.val.numeric)));
            appendStringInfoString(buf, numstr);
            break;
        }
        case jbvBool:
            appendStringInfoString(buf, v.val.boolean ? "true" : "false");
            break;
        case jbvNull:
            appendStringInfoString(buf, "NULL");
            break;
        default:
            appendStringInfoString(buf, "NULL");
            break;
    }
}

/*
 * A CALL's arguments as the SQL of its function call.  PostgreSQL resolves
 * the function from the arguments as written, so a scalar keeps its SQL
 * literal (append_jsonb_as_sql_literal).  A Cypher list has no literal an
 * array argument reads: its JSON text is a malformed array literal.  When
 * the functions the call can resolve to take an array at a position, a
 * list (or a null) there is converted element by element to that array
 * and bound as a parameter of the array's type (call_append_arg).
 */
typedef struct CallArgs
{
    int         n;              /* parameters bound so far */
    int         cap;
    Oid        *types;
    Datum      *values;
    char       *nulls;          /* SPI's convention: 'n' null, ' ' not */
} CallArgs;

/* The Cypher kind of a JSONB value, for an error message. */
static const char *
call_value_kind(const JsonbValue *v)
{
    switch (v->type)
    {
        case jbvNull:
            return "NULL";
        case jbvString:
            return "a STRING";
        case jbvBool:
            return "a BOOLEAN";
        case jbvNumeric:
            {
                /* A Cypher float is a numeric with a fraction digit, or NaN
                 * or an infinity; an integer has neither. */
                char       *t = DatumGetCString(DirectFunctionCall1(numeric_out,
                                                 NumericGetDatum(v->val.numeric)));

                return strpbrk(t, ".NI") != NULL ? "a FLOAT" : "an INTEGER";
            }
        case jbvBinary:
            return JsonContainerIsArray(v->val.binary.data) ? "a LIST" : "a MAP";
        default:
            return "a value of another kind";
    }
}

static void
call_refuse_element(const CypherPlanCall *call, int argno, Oid elemtype, int elemno,
                    const JsonbValue *v)
{
    ereport(ERROR,
            (errcode(ERRCODE_DATATYPE_MISMATCH),
             errmsg("TypeError: procedure '%s' argument %d takes a list of %s; "
                    "element %d is %s",
                    call_shown_name(call), argno, format_type_be(elemtype),
                    elemno, call_value_kind(v)),
             errhint("Pass a list whose every element is a value of that type, or null.")));
}

/*
 * A Cypher list as a one-dimensional array of `arraytype`: each element
 * converted to the element type, a null element kept null.  An integer
 * array takes integers only (a FLOAT is the wrong kind, as Cypher's types
 * go), a float or numeric array takes any number, text takes strings,
 * boolean booleans, jsonb any value; any other element type reads a string
 * through its input function.  An element of another kind, a nested list
 * included, is refused naming the element.
 */
static Datum
call_list_to_array(const CypherPlanCall *call, int argno, Oid arraytype, Jsonb *jb)
{
    Oid         elemtype = get_element_type(arraytype);
    int16       typlen;
    bool        typbyval;
    char        typalign;
    JsonbIterator *it;
    JsonbValue  v;
    JsonbIteratorToken tok;
    int         count = JB_ROOT_COUNT(jb);
    Datum      *elems;
    bool       *enulls;
    int         n = 0;
    int         dims[1];
    int         lbs[1] = {1};

    get_typlenbyvalalign(elemtype, &typlen, &typbyval, &typalign);
    if (count == 0)
        return PointerGetDatum(construct_empty_array(elemtype));
    elems = palloc(sizeof(Datum) * count);
    enulls = palloc(sizeof(bool) * count);
    it = JsonbIteratorInit(&jb->root);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        Datum       d = (Datum) 0;

        if (tok != WJB_ELEM)
            continue;
        enulls[n] = false;
        if (v.type == jbvNull)
        {
            enulls[n++] = true;
            continue;
        }
        switch (elemtype)
        {
            case INT8OID:
            case INT4OID:
            case INT2OID:
                {
                    int64       iv;

                    if (v.type != jbvNumeric ||
                        strcmp(call_value_kind(&v), "an INTEGER") != 0)
                        call_refuse_element(call, argno, elemtype, n + 1, &v);
                    if (!cypher_numeric_exact_int64(v.val.numeric, &iv) ||
                        (elemtype == INT4OID && (iv < PG_INT32_MIN || iv > PG_INT32_MAX)) ||
                        (elemtype == INT2OID && (iv < PG_INT16_MIN || iv > PG_INT16_MAX)))
                        ereport(ERROR,
                                (errcode(ERRCODE_NUMERIC_VALUE_OUT_OF_RANGE),
                                 errmsg("procedure '%s' argument %d takes a list of %s; "
                                        "element %d is out of its range",
                                        call_shown_name(call), argno,
                                        format_type_be(elemtype), n + 1)));
                    d = elemtype == INT8OID ? Int64GetDatum(iv)
                        : elemtype == INT4OID ? Int32GetDatum((int32) iv)
                        : Int16GetDatum((int16) iv);
                    break;
                }
            case FLOAT8OID:
            case FLOAT4OID:
            case NUMERICOID:
                if (v.type != jbvNumeric)
                    call_refuse_element(call, argno, elemtype, n + 1, &v);
                d = elemtype == NUMERICOID
                    ? NumericGetDatum(v.val.numeric)
                    : DirectFunctionCall1(elemtype == FLOAT8OID ? numeric_float8
                                          : numeric_float4,
                                          NumericGetDatum(v.val.numeric));
                break;
            case BOOLOID:
                if (v.type != jbvBool)
                    call_refuse_element(call, argno, elemtype, n + 1, &v);
                d = BoolGetDatum(v.val.boolean);
                break;
            case JSONBOID:
                d = JsonbPGetDatum(JsonbValueToJsonb(&v));
                break;
            case TEXTOID:
                if (v.type != jbvString)
                    call_refuse_element(call, argno, elemtype, n + 1, &v);
                d = PointerGetDatum(cstring_to_text_with_len(v.val.string.val,
                                                             v.val.string.len));
                break;
            default:
                {
                    Oid         typinput;
                    Oid         typioparam;

                    if (v.type != jbvString)
                        call_refuse_element(call, argno, elemtype, n + 1, &v);
                    getTypeInputInfo(elemtype, &typinput, &typioparam);
                    d = OidInputFunctionCall(typinput,
                                             pnstrdup(v.val.string.val, v.val.string.len),
                                             typioparam, -1);
                    break;
                }
        }
        elems[n++] = d;
    }
    dims[0] = n;
    return PointerGetDatum(construct_md_array(elems, enulls, 1, dims, lbs, elemtype,
                                              typlen, typbyval, typalign));
}

/*
 * What the functions a CALL can resolve to take at one argument position:
 * the distinct array types (polymorphic and variadic positions left out),
 * whether one takes json or jsonb there, which reads a list's JSON text as
 * it always has, whether one takes anything that is not an array, and the
 * array of a VARIADIC last argument a list there is passed as whole.
 */
#define CALL_ARG_MAX_TYPES 8
typedef struct CallArgSlot
{
    int         ntypes;
    Oid         types[CALL_ARG_MAX_TYPES];
    bool        takes_json;
    bool        takes_other;    /* a function takes no array type here */
    Oid         variadic;       /* the VARIADIC array a list here passes whole */
} CallArgSlot;

/*
 * Add one function the call can resolve to (call_function_sql's lookup,
 * which admits it per setting) to the slots of a call with `nargs`
 * arguments: nothing when it does not take that many, with its defaults.
 */
static void
call_arg_slots_add(CallArgSlot *slots, int nargs, Form_pg_proc p)
{
    int         i;

    if (nargs > p->pronargs || nargs < p->pronargs - p->pronargdefaults)
        return;
    for (i = 0; i < nargs; i++)
    {
        Oid         t = p->proargtypes.values[i];
        CallArgSlot *sl = &slots[i];
        int         j;

        if (t == JSONBOID || t == JSONOID)
            sl->takes_json = true;
        if (OidIsValid(p->provariadic) && i == p->pronargs - 1 &&
            !IsPolymorphicType(t))
        {
            /* VARIADIC text[]: a list here is the whole array */
            if (OidIsValid(sl->variadic) && sl->variadic != t)
                sl->takes_other = true;
            sl->variadic = t;
            continue;
        }
        if (!OidIsValid(get_element_type(t)) || IsPolymorphicType(t))
        {
            sl->takes_other = true;
            continue;
        }
        for (j = 0; j < sl->ntypes && sl->types[j] != t; j++)
            ;
        if (j == sl->ntypes && sl->ntypes < CALL_ARG_MAX_TYPES)
            sl->types[sl->ntypes++] = t;
    }
}

/*
 * The array type a list binds as at a slot: the one array type there, or,
 * when overloads differ in it, the first present in the order that fits
 * the list's elements -- integers (nulls aside) to bigint, integer,
 * smallint, numeric, double precision, real; any float to double
 * precision, numeric, real; strings to text; booleans to boolean.
 * InvalidOid when nothing there takes an array, a json overload takes the
 * list's text, or no array type fits.
 */
static Oid
call_slot_array_type(const CallArgSlot *sl, Jsonb *jb)
{
    static const Oid ints[] = {INT8OID, INT4OID, INT2OID, NUMERICOID, FLOAT8OID, FLOAT4OID};
    static const Oid floats[] = {FLOAT8OID, NUMERICOID, FLOAT4OID};
    static const Oid strs[] = {TEXTOID};
    static const Oid bools[] = {BOOLOID};
    const Oid  *order = NULL;
    int         norder = 0;
    bool        any_int = false, any_float = false, any_str = false,
                any_bool = false, any_other = false;
    JsonbIterator *it;
    JsonbValue  v;
    JsonbIteratorToken tok;
    int         i;
    int         j;

    if (sl->ntypes == 0 || sl->takes_json)
        return InvalidOid;
    if (sl->ntypes == 1)
        return sl->types[0];
    it = JsonbIteratorInit(&jb->root);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        const char *kind;

        if (tok != WJB_ELEM || v.type == jbvNull)
            continue;
        kind = call_value_kind(&v);
        if (strcmp(kind, "an INTEGER") == 0)
            any_int = true;
        else if (strcmp(kind, "a FLOAT") == 0)
            any_float = true;
        else if (v.type == jbvString)
            any_str = true;
        else if (v.type == jbvBool)
            any_bool = true;
        else
            any_other = true;
    }
    if (any_other || any_str + any_bool + (any_int || any_float) > 1)
        return InvalidOid;
    if (any_float)
        order = floats, norder = lengthof(floats);
    else if (any_int)
        order = ints, norder = lengthof(ints);
    else if (any_str)
        order = strs, norder = lengthof(strs);
    else if (any_bool)
        order = bools, norder = lengthof(bools);
    else
        return InvalidOid;      /* an empty or all-null list fits every one */
    for (i = 0; i < norder; i++)
        for (j = 0; j < sl->ntypes; j++)
            if (get_element_type(sl->types[j]) == order[i])
                return sl->types[j];
    return InvalidOid;
}

/*
 * Append one argument to a CALL's SQL.  At a position whose functions take
 * an array, a list binds as a parameter of the array type
 * call_slot_array_type picks, and a null as a null of the one array type
 * there; a number, a boolean or a map is refused when every function takes
 * an array there.  A string stays a literal, which PostgreSQL may read as
 * an array literal ('{1,2}'); anything else is its literal as before.
 */
static void
call_append_arg(StringInfo sql, CallArgs *ca, const CypherPlanCall *call, int argno,
                const CallArgSlot *sl, Datum val)
{
    bool        is_null = DatumGetPointer(val) == NULL || cypher_jsonb_is_null_value(val);
    Jsonb      *jb = is_null ? NULL : DatumGetJsonbP(val);
    bool        is_list = !is_null && JsonContainerIsArray(&jb->root) &&
        !JsonContainerIsScalar(&jb->root);
    Oid         arraytype = InvalidOid;

    if (is_list && OidIsValid(sl->variadic) && sl->ntypes == 0 && !sl->takes_other)
    {
        arraytype = sl->variadic;
        appendStringInfoString(sql, "VARIADIC ");
    }
    else if (is_list)
    {
        arraytype = call_slot_array_type(sl, jb);
        /* Overloads take several array types here and the elements pick
         * none: an empty or all-null list, mixed kinds, or a kind no
         * overload's array holds. */
        if (!OidIsValid(arraytype) && sl->ntypes > 1 && !sl->takes_json)
        {
            StringInfoData types;
            int         t;

            initStringInfo(&types);
            for (t = 0; t < sl->ntypes; t++)
                appendStringInfo(&types, "%s%s", t > 0 ? ", " : "",
                                 format_type_be(sl->types[t]));
            ereport(ERROR,
                    (errcode(ERRCODE_AMBIGUOUS_FUNCTION),
                     errmsg("TypeError: procedure '%s' argument %d is taken as %s by its "
                            "overloads, and the list's elements choose none of them",
                            call_shown_name(call), argno, types.data),
                     errhint("Pass a list whose elements are all integers, all floats, "
                             "all strings or all booleans.")));
        }
    }
    else if (is_null)
        arraytype = sl->ntypes == 1 && !sl->takes_json ? sl->types[0] : InvalidOid;
    else if (sl->ntypes > 0)
    {
        JsonbValue  sv;

        if (!JsonContainerIsScalar(&jb->root))
        {
            sv.type = jbvBinary;
            sv.val.binary.data = &jb->root;
        }
        else
            (void) JsonbExtractScalar(&jb->root, &sv);
        /* A function taking something other than an array here may read
         * it; refused only when every one takes an array. */
        if (sv.type != jbvString && !sl->takes_other)
            ereport(ERROR,
                    (errcode(ERRCODE_DATATYPE_MISMATCH),
                     errmsg("TypeError: procedure '%s' argument %d takes a list of %s; "
                            "the argument is %s",
                            call_shown_name(call), argno,
                            format_type_be(get_element_type(sl->types[0])),
                            call_value_kind(&sv))));
    }
    if (!OidIsValid(arraytype))
    {
        append_jsonb_as_sql_literal(sql, val);
        return;
    }
    if (ca->n == ca->cap)
    {
        ca->cap = Max(4, ca->cap * 2);
        ca->types = ca->types ? repalloc(ca->types, sizeof(Oid) * ca->cap)
            : palloc(sizeof(Oid) * ca->cap);
        ca->values = ca->values ? repalloc(ca->values, sizeof(Datum) * ca->cap)
            : palloc(sizeof(Datum) * ca->cap);
        ca->nulls = ca->nulls ? repalloc(ca->nulls, ca->cap)
            : palloc(ca->cap);
    }
    ca->types[ca->n] = arraytype;
    ca->values[ca->n] = is_null ? (Datum) 0 : call_list_to_array(call, argno, arraytype, jb);
    ca->nulls[ca->n] = is_null ? 'n' : ' ';
    ca->n++;
    appendStringInfo(sql, "$%d", ca->n);
}

/* Run a CALL's SQL with the parameters call_append_arg bound. */
static int
call_execute(const char *sql, CallArgs *ca)
{
    if (ca->n == 0)
        return SPI_execute(sql, true, 0);
    return SPI_execute_with_args(sql, ca->n, ca->types, ca->values, ca->nulls, true, 0);
}

/* May the caller read the count store?  It names every tenant's labels and
 * triples, so the tenant grant withholds it; db.schema.visualization reads
 * it only when this is true. */
static bool
count_store_readable(void)
{
    Oid     lc = pdb_relid("pdb_label_counts");
    Oid     tc = pdb_relid("pdb_triple_counts");

    return OidIsValid(lc) && OidIsValid(tc) &&
           pg_class_aclcheck(lc, GetUserId(), ACL_SELECT) == ACLCHECK_OK &&
           pg_class_aclcheck(tc, GetUserId(), ACL_SELECT) == ACLCHECK_OK;
}

/* The built-in Cypher functions, for SHOW FUNCTIONS and pdb.show_functions:
 * a VALUES list of (name, category, signature). */
#define PDB_CYPHER_FUNCTION_CATALOG \
        "(VALUES " \
        "('id', 'Graph', 'id(node_or_edge) :: integer')," \
        "('labels', 'Graph', 'labels(node) :: list')," \
        "('label', 'Graph', 'label(node) :: string')," \
        "('type', 'Graph', 'type(relationship) :: string')," \
        "('exists', 'Graph', 'exists(expression) :: boolean')," \
        "('properties', 'Graph', 'properties(node_or_edge) :: map')," \
        "('keys', 'Graph', 'keys(map) :: list')," \
        "('values', 'Graph', 'values(map) :: list')," \
        "('nodes', 'Path', 'nodes(path) :: list')," \
        "('relationships', 'Path', 'relationships(path) :: list')," \
        "('toLower', 'String', 'toLower(string) :: string')," \
        "('toUpper', 'String', 'toUpper(string) :: string')," \
        "('trim', 'String', 'trim(string) :: string')," \
        "('ltrim', 'String', 'ltrim(string) :: string')," \
        "('rtrim', 'String', 'rtrim(string) :: string')," \
        "('toString', 'String', 'toString(expression) :: string')," \
        "('split', 'String', 'split(string, delimiter) :: list')," \
        "('substring', 'String', 'substring(string, start, length?) :: string')," \
        "('replace', 'String', 'replace(string, search, replacement) :: string')," \
        "('left', 'String', 'left(string, length) :: string')," \
        "('right', 'String', 'right(string, length) :: string')," \
        "('reverse', 'String', 'reverse(string) :: string')," \
        "('toInteger', 'Conversion', 'toInteger(expression) :: integer')," \
        "('toFloat', 'Conversion', 'toFloat(expression) :: float')," \
        "('toBoolean', 'Conversion', 'toBoolean(expression) :: boolean')," \
        "('toIntegerOrNull', 'Conversion', 'toIntegerOrNull(expression) :: integer?')," \
        "('toFloatOrNull', 'Conversion', 'toFloatOrNull(expression) :: float?')," \
        "('toBooleanOrNull', 'Conversion', 'toBooleanOrNull(expression) :: boolean?')," \
        "('size', 'Collection', 'size(list_or_string) :: integer')," \
        "('length', 'Collection', 'length(path) :: integer')," \
        "('head', 'Collection', 'head(list) :: any')," \
        "('last', 'Collection', 'last(list) :: any')," \
        "('tail', 'Collection', 'tail(list) :: list')," \
        "('enumerate', 'Collection', 'enumerate(list) :: list')," \
        "('range', 'Math', 'range(start, end, step?) :: list')," \
        "('abs', 'Math', 'abs(number) :: number')," \
        "('ceil', 'Math', 'ceil(number) :: integer')," \
        "('floor', 'Math', 'floor(number) :: integer')," \
        "('round', 'Math', 'round(number, precision?) :: number')," \
        "('sqrt', 'Math', 'sqrt(number) :: float')," \
        "('log', 'Math', 'log(number) :: float')," \
        "('log10', 'Math', 'log10(number) :: float')," \
        "('exp', 'Math', 'exp(number) :: float')," \
        "('sign', 'Math', 'sign(number) :: integer')," \
        "('rand', 'Math', 'rand() :: float')," \
        "('pi', 'Math', 'pi() :: float')," \
        "('e', 'Math', 'e() :: float')," \
        "('isNaN', 'Math', 'isNaN(number) :: boolean')," \
        "('sin', 'Trigonometric', 'sin(radians) :: float')," \
        "('cos', 'Trigonometric', 'cos(radians) :: float')," \
        "('tan', 'Trigonometric', 'tan(radians) :: float')," \
        "('asin', 'Trigonometric', 'asin(value) :: float')," \
        "('acos', 'Trigonometric', 'acos(value) :: float')," \
        "('atan', 'Trigonometric', 'atan(value) :: float')," \
        "('atan2', 'Trigonometric', 'atan2(y, x) :: float')," \
        "('coalesce', 'Utility', 'coalesce(expr1, expr2, ...) :: any')," \
        "('nullIf', 'Utility', 'nullIf(expr1, expr2) :: any')," \
        "('randomUUID', 'Utility', 'randomUUID() :: string')," \
        "('char', 'Utility', 'char(code) :: string')," \
        "('characterLength', 'Utility', 'characterLength(string) :: integer')," \
        "('valueType', 'Utility', 'valueType(expression) :: string')," \
        "('normalize', 'Utility', 'normalize(string, form?) :: string')," \
        "('date', 'Temporal', 'date(value?) :: date')," \
        "('datetime', 'Temporal', 'datetime(value?) :: datetime')," \
        "('localtime', 'Temporal', 'localtime(value?) :: time')," \
        "('duration', 'Temporal', 'duration(value) :: duration')," \
        "('date.truncate', 'Temporal', 'date.truncate(unit, date) :: date')," \
        "('point', 'Spatial', 'point(map) :: point')," \
        "('distance', 'Spatial', 'distance(point1, point2) :: float')," \
        "('shortestPath', 'Graph', 'shortestPath(pattern) :: path')," \
        "('cosineSimilarity', 'Vector', 'cosineSimilarity(vec1, vec2) :: float')," \
        "('euclideanDistance', 'Vector', 'euclideanDistance(vec1, vec2) :: float')," \
        "('dotProduct', 'Vector', 'dotProduct(vec1, vec2) :: float')," \
        "('l2norm', 'Vector', 'l2norm(vector) :: float')," \
        "('textSearch', 'Search', 'textSearch(text, query, config?) :: boolean')," \
        "('textSearchScore', 'Search', 'textSearchScore(text, query, config?) :: float')," \
        "('fuzzyMatch', 'Search', 'fuzzyMatch(text, pattern, threshold?) :: boolean')," \
        "('fuzzyScore', 'Search', 'fuzzyScore(string1, string2) :: float')," \
        "('count', 'Aggregation', 'count(expression) :: integer')," \
        "('sum', 'Aggregation', 'sum(expression) :: number')," \
        "('avg', 'Aggregation', 'avg(expression) :: float')," \
        "('min', 'Aggregation', 'min(expression) :: any')," \
        "('max', 'Aggregation', 'max(expression) :: any')," \
        "('collect', 'Aggregation', 'collect(expression) :: list')" \
        ") AS f(name, category, signature)"

/* The built-in introspection procedures exec_call answers itself, by
 * name with dots as underscores ("db.labels" arrives as "db_labels"). */
static const char *const builtin_procedures[] = {
    "pdb_procedures", "dbms_procedures", "pdb_functions", "dbms_functions",
    "pdb_indexes", "db_indexes", "pdb_constraints", "db_constraints",
    "db_labels", "db_relationshiptypes", "db_propertykeys", "db_info",
    "db_ping", "dbms_components", "dbms_info", "db_cdc_current",
    "db_cdc_earliest", "db_schema_visualization",
    "pdb_show_indexes", "pdb_show_constraints", "pdb_show_procedures",
    "pdb_show_functions", "pdb_show_transactions", "pdb_show_settings",
    "pdb_show_databases", NULL
};

bool
cypher_builtin_procedure(const char *name)
{
    int         i;

    if (name == NULL)
        return false;
    for (i = 0; builtin_procedures[i] != NULL; i++)
        if (pg_strcasecmp(name, builtin_procedures[i]) == 0)
            return true;
    return false;
}

/* Whether a user procedure's body row answers a call with these argument
 * values.  A body row that names an argument answers only when its value
 * equals the call's (numbers by value, 42 = 42.0; null only null); an
 * argument the row does not name matches anything, so a row that names
 * none answers every call. */
static bool
user_proc_body_row_matches(Datum elem, char **arg_names, int n_args,
                           const Datum *vals, const bool *nulls)
{
    int         ai;

    for (ai = 0; ai < n_args; ai++)
    {
        Datum       bv = cypher_jsonb_get_field(elem, arg_names[ai]);
        Jsonb      *bj;
        bool        bv_is_null = false;

        if (DatumGetPointer(bv) == NULL)
            continue;
        bj = DatumGetJsonbP(bv);
        if (JsonContainerIsScalar(&bj->root))
        {
            JsonbValue  sv;

            JsonbExtractScalar(&bj->root, &sv);
            bv_is_null = (sv.type == jbvNull);
        }
        if (nulls[ai] || bv_is_null)
        {
            if (nulls[ai] != bv_is_null)
                return false;
        }
        else if (compareJsonbContainers(&bj->root,
                                        &DatumGetJsonbP(vals[ai])->root) != 0)
            return false;
    }
    return true;
}

/* Whether a declared procedure type is `name`, case aside. */
static bool
proc_type_is(const char *declared, const char *name)
{
    return pg_strcasecmp(declared, name) == 0;
}

/* The strings of a jsonb array, in order (other elements skipped). */
static char **
jsonb_string_elements(Datum arr, int *count_out)
{
    Jsonb      *jb = DatumGetJsonbP(arr);
    JsonbIterator *it;
    JsonbValue  v;
    JsonbIteratorToken tok;
    char      **out;
    int         n = 0;

    *count_out = 0;
    if (!JsonContainerIsArray(&jb->root) || JsonContainerIsScalar(&jb->root))
        return NULL;
    out = palloc(Max(JsonContainerSize(&jb->root), 1) * sizeof(char *));
    it = JsonbIteratorInit(&jb->root);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        if (tok == WJB_ELEM && v.type == jbvString)
            out[n++] = pnstrdup(v.val.string.val, v.val.string.len);
    *count_out = n;
    return out;
}

/* A user procedure's argument as Neo4j coerces it on the way in, on every
 * call, whatever the argument's expression.  INTEGER takes an integer, or
 * a float truncated toward zero (3.7 is 3, -2.7 is -2); FLOAT and NUMBER
 * take any number; STRING, BOOLEAN and LIST take their own kind; MAP takes
 * a map, node or relationship; any other declared type (ANY, NODE, ...)
 * takes anything.  Null passes.  Anything else is a TypeError naming the
 * argument and the value's type. */
static Datum
user_proc_coerce_arg(const CypherPlanCall *call, int argno,
                     const char *arg_name, const char *declared, Datum v)
{
    Jsonb      *jb;
    JsonbValue  sv;
    const char *got;
    bool        ok;

    if (declared == NULL || DatumGetPointer(v) == NULL ||
        cypher_jsonb_is_null_value(v))
        return v;
    sv.type = jbvNull;
    jb = DatumGetJsonbP(v);
    got = cypher_jsonb_type_name(v);
    if (JsonContainerIsScalar(&jb->root))
    {
        JsonbExtractScalar(&jb->root, &sv);
        if (sv.type == jbvNumeric)
            got = strchr(DatumGetCString(DirectFunctionCall1(numeric_out,
                             NumericGetDatum(sv.val.numeric))), '.') != NULL
                ? "FLOAT" : "INTEGER";
    }

    if (proc_type_is(declared, "INTEGER") || proc_type_is(declared, "INT"))
    {
        if (strcmp(got, "FLOAT") == 0)
        {
            JsonbValue  tv;

            tv.type = jbvNumeric;
            tv.val.numeric = DatumGetNumeric(
                DirectFunctionCall2(numeric_trunc,
                                    NumericGetDatum(sv.val.numeric),
                                    Int32GetDatum(0)));
            return JsonbPGetDatum(cypher_jsonb_from_scalar(&tv));
        }
        ok = strcmp(got, "INTEGER") == 0;
    }
    else if (proc_type_is(declared, "FLOAT") ||
             proc_type_is(declared, "NUMBER"))
        ok = strcmp(got, "INTEGER") == 0 || strcmp(got, "FLOAT") == 0;
    else if (proc_type_is(declared, "STRING"))
        ok = strcmp(got, "STRING") == 0;
    else if (proc_type_is(declared, "BOOLEAN"))
        ok = strcmp(got, "BOOLEAN") == 0;
    else if (proc_type_is(declared, "MAP"))
        ok = strcmp(got, "MAP") == 0 || strcmp(got, "NODE") == 0 ||
             strcmp(got, "RELATIONSHIP") == 0;
    else if (pg_strncasecmp(declared, "LIST", 4) == 0)
        ok = strcmp(got, "LIST") == 0;
    else
        ok = true;

    if (!ok)
    {
        char       *shown = JsonbToCString(NULL, &jb->root, VARSIZE(jb));

        if (strlen(shown) > 60)
            strcpy(shown + 57, "...");
        ereport(ERROR,
                (errcode(ERRCODE_DATATYPE_MISMATCH),
                 errmsg("TypeError: InvalidArgumentType — procedure '%s' "
                        "argument %d (%s) expects %s, got %s %s",
                        call_shown_name(call), argno, arg_name, declared,
                        got, shown),
                 PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentType")));
    }
    return v;
}

/* A user procedure called in a query without YIELD must declare no output
 * (Neo4j refuses naming results implicitly there).  Read from the
 * catalog when the CALL starts, before its input, so the refusal does not
 * depend on the input's rows and a cached plan never outlives a procedure
 * redefined since. */
static void
user_proc_require_yield(const CypherPlanCall *call)
{
    static SPIPlanPtr outputs_plan = NULL;
    Datum       arg;
    bool        isnull;
    int         ret;

    if (outputs_plan == NULL)
    {
        Oid         argtypes[1] = {TEXTOID};
        SPIPlanPtr  plan = SPI_prepare(
            "SELECT cardinality(yield_names) FROM pdb_user_procedures "
            "WHERE proc_name = $1", 1, argtypes);

        if (plan == NULL || SPI_keepplan(plan) != 0)
            ereport(ERROR,
                    (errcode(ERRCODE_INTERNAL_ERROR),
                     errmsg("CALL: could not prepare the procedure outputs lookup")));
        outputs_plan = plan;
    }
    arg = CStringGetTextDatum(call->procedure_name);
    ret = SPI_execute_plan(outputs_plan, &arg, NULL, true, 1);
    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        Datum       n = SPI_getbinval(SPI_tuptable->vals[0],
                                      SPI_tuptable->tupdesc, 1, &isnull);

        if (!isnull && DatumGetInt32(n) > 0)
            ereport(ERROR,
                    (errcode(ERRCODE_SYNTAX_ERROR),
                     errmsg("SyntaxError: Procedure call inside a query does "
                            "not support naming results implicitly (name "
                            "explicitly using `YIELD` instead)"),
                     PDB_ERRDETAIL("PDB.Parse.SyntaxError")));
    }
}

/* A YIELD name none of the candidate functions returns is a caller's typo:
 * refused before the call runs, whatever rows it would return.  The hint
 * lists the columns of the first function that could run. */
static void
call_refuse_unknown_yield(char **yield_items, int yield_count,
                          const bool *yield_known, TupleDesc shown_columns)
{
    int         y;

    for (y = 0; y < yield_count; y++)
    {
        StringInfoData cols;
        int         a;

        if (yield_known[y])
            continue;
        initStringInfo(&cols);
        for (a = 0; a < shown_columns->natts; a++)
        {
            if (TupleDescAttr(shown_columns, a)->attisdropped)
                continue;
            if (cols.len > 0)
                appendStringInfoString(&cols, ", ");
            appendStringInfoString(&cols,
                NameStr(TupleDescAttr(shown_columns, a)->attname));
        }
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_COLUMN),
                 errmsg("unknown YIELD item \"%s\"", yield_items[y]),
                 errhint("The procedure's output columns are: %s.",
                         cols.data)));
    }
}

/*
 * The SQL a procedure CALL names its function by.  Unrestricted, the quoted
 * name, resolved through the pinned search path as before.  Under a
 * restricted setting -- an engine scope input, or allowed_operations
 * without every write -- the name is qualified with the extension's schema,
 * so nothing outside it resolves (pg_catalog's ts_stat or query_to_xml run
 * SQL text), and under a scope only what the scope admits runs
 * (cypher_scope_admit_call: the readers a CALL alone may run, then
 * cypher_scope_admit_function).  Every CALL site takes its name here
 * (check-cypher-sql-scope.sh).  Nothing by the name: ProcedureNotFound, or
 * NULL when `missing_ok`.  `may_write` (when not NULL) answers whether a
 * function the name may resolve to is VOLATILE: one that is not cannot
 * write.  `rows_unnamed` (when not NULL) answers whether every one returns
 * rows whose columns its caller must name (a bare record: SELECT * FROM f()
 * AS t(a int, ...)), which a Cypher CALL cannot.  Each of the
 * `yield_count` YIELD names must be an output column of a function the name
 * resolves to; a function with one output column answers any name.
 * `arg_slots` (when not NULL) receives, for each of `nargs` arguments,
 * what the functions the call could run take there (CallArgSlot).
 */
static char *
call_function_sql(const char *procedure_name, const char *shown, bool missing_ok,
                  bool *may_write, bool *rows_unnamed,
                  char **yield_items, int yield_count,
                  int nargs, CallArgSlot **arg_slots)
{
    bool        scoped = pdb_session_restricted();
    uint32      allowed;
    bool        restricted;
    Oid         nsp = InvalidOid;
    CatCList   *procs;
    int         found = 0;
    int         k;
    bool        any_volatile = false;
    bool        any_named = false;
    bool        any_name_yields = false;
    bool       *yield_known = NULL;
    TupleDesc   shown_columns = NULL;

    restricted = scoped ||
        (cypher_allowed_operations(&allowed) &&
         (allowed & CYP_PLAN_OP_EVERY_WRITE) != CYP_PLAN_OP_EVERY_WRITE);
    if (restricted)
        nsp = pdb_extension_namespace();

    /* The syscache list for the bare name: any schema unrestricted (the
     * parser folded schema.proname to schema_proname), the extension's
     * alone otherwise. */
    if (arg_slots != NULL)
        *arg_slots = palloc0(sizeof(CallArgSlot) * Max(nargs, 1));
    procs = SearchSysCacheList1(PROCNAMEARGSNSP, CStringGetDatum(procedure_name));
    for (k = 0; k < procs->n_members; k++)
    {
        Form_pg_proc p = (Form_pg_proc) GETSTRUCT(&procs->members[k]->tuple);

        if (!restricted || (OidIsValid(nsp) && p->pronamespace == nsp))
        {
            found++;
            /* What it takes at each argument, for a list bound there: a
             * function the call could run (on the search path, unless the
             * setting is restricted to the extension's schema). */
            if (arg_slots != NULL && (restricted || FunctionIsVisible(p->oid)))
                call_arg_slots_add(*arg_slots, nargs, p);
            /* A VOLATILE function may write; a STABLE or IMMUTABLE one
             * cannot. */
            if (p->provolatile == PROVOLATILE_VOLATILE)
                any_volatile = true;
            {
                TupleDesc   td = NULL;
                TypeFuncClass tc = get_func_result_type(p->oid, NULL, &td);
                int         y;

                if (tc != TYPEFUNC_RECORD)
                    any_named = true;
                if (yield_count == 0)
                    continue;
                /* Only a function the call could run says what a YIELD may
                 * name, or shows its columns: on the search path (or, under
                 * a restricted setting, in the extension's schema) and
                 * executable by the current role. */
                if ((!restricted && !FunctionIsVisible(p->oid)) ||
#if PG_VERSION_NUM >= 160000
                    object_aclcheck(ProcedureRelationId, p->oid, GetUserId(),
                                    ACL_EXECUTE) != ACLCHECK_OK
#else
                    pg_proc_aclcheck(p->oid, GetUserId(), ACL_EXECUTE) != ACLCHECK_OK
#endif
                    )
                    continue;
                /* One output column, or none named: any YIELD name reads
                 * it, as yield_column_index does. */
                if ((tc != TYPEFUNC_COMPOSITE &&
                     tc != TYPEFUNC_COMPOSITE_DOMAIN) ||
                    td == NULL || td->natts <= 1)
                {
                    any_name_yields = true;
                    continue;
                }
                if (shown_columns == NULL)
                    shown_columns = td;
                if (yield_known == NULL)
                    yield_known = palloc0(yield_count * sizeof(bool));
                for (y = 0; y < yield_count; y++)
                {
                    int         a;

                    for (a = 0; a < td->natts && !yield_known[y]; a++)
                        if (!TupleDescAttr(td, a)->attisdropped &&
                            strcmp(NameStr(TupleDescAttr(td, a)->attname),
                                   yield_items[y]) == 0)
                            yield_known[y] = true;
                }
            }
        }
    }
    ReleaseSysCacheList(procs);

    if (may_write != NULL)
        *may_write = any_volatile;
    if (rows_unnamed != NULL)
        *rows_unnamed = found > 0 && !any_named;
    if (found == 0)
    {
        if (missing_ok)
            return NULL;
        if (scoped)
            ereport(ERROR,
                    (errcode(ERRCODE_UNDEFINED_FUNCTION),
                     errmsg("ProcedureError: ProcedureNotFound — "
                            "procedure '%s' is not registered, or is not "
                            "available in a restricted session",
                            shown),
                     errdetail(PDB_RESTRICTED_DETAIL)));
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_FUNCTION),
                 errmsg("ProcedureError: ProcedureNotFound — "
                        "procedure '%s' is not registered",
                        shown),
                 errdetail("It is looked up as the SQL function %s.", procedure_name)));
    }
    /* The YIELD names are judged once the call is known to be one the
     * session may make, so a refusal never shows the columns of a function
     * the scope does not admit. */
    if (restricted)
        cypher_scope_admit_call(procedure_name, procedure_name);
    if (yield_known != NULL && !any_name_yields)
        call_refuse_unknown_yield(yield_items, yield_count, yield_known,
                                  shown_columns);
    if (!restricted)
        return pstrdup(quote_identifier(procedure_name));
    return psprintf("%s.%s", quote_identifier(get_namespace_name(nsp)),
                    quote_identifier(procedure_name));
}


/*
 * A built-in procedure's rows are maps that name every column, a null
 * value included, so a YIELD name that no returned row holds is no column
 * of the procedure: refused as a user procedure's is, the hint listing the
 * first row's columns.  A call that returns no rows yields nothing to read
 * a wrong name from, and is not checked.
 */
static void
builtin_refuse_unknown_yield(const CypherPlanCall *call, Datum *maps, int n_maps)
{
    int         k;

    for (k = 0; k < call->yield_count && n_maps > 0; k++)
    {
        Datum       key = CStringGetTextDatum(call->yield_items[k]);
        bool        found = false;
        int         j;

        for (j = 0; j < n_maps && !found; j++)
            found = DatumGetBool(DirectFunctionCall2(jsonb_exists, maps[j], key));
        if (!found)
        {
            Jsonb      *first = DatumGetJsonbP(maps[0]);
            JsonbIterator *it = JsonbIteratorInit(&first->root);
            JsonbValue  v;
            JsonbIteratorToken tok;
            StringInfoData cols;
            int         depth = 0;

            initStringInfo(&cols);
            while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
            {
                if (tok == WJB_BEGIN_OBJECT || tok == WJB_BEGIN_ARRAY)
                    depth++;
                else if (tok == WJB_END_OBJECT || tok == WJB_END_ARRAY)
                    depth--;
                else if (tok == WJB_KEY && depth == 1)
                {
                    if (cols.len > 0)
                        appendStringInfoString(&cols, ", ");
                    appendBinaryStringInfo(&cols, v.val.string.val, v.val.string.len);
                }
            }
            ereport(ERROR,
                    (errcode(ERRCODE_UNDEFINED_COLUMN),
                     errmsg("unknown YIELD item \"%s\"", call->yield_items[k]),
                     errhint("The procedure's output columns are: %s.", cols.data)));
        }
    }
}

/*
 * The rows of SHOW CONSTRAINTS for one graph (the format's one argument is
 * the graph id): the graph's declared constraints, with Neo4j's columns.
 * CALL db.constraints() reads the same rows.
 */
#define SHOW_CONSTRAINTS_SQL \
    "SELECT jsonb_build_object(" \
    "'id', row_number() OVER (ORDER BY constraint_name), " \
    "'name', constraint_name, " \
    "'type', CASE kind WHEN 'UNIQUE' THEN 'UNIQUENESS' WHEN 'NODE_KEY' THEN 'NODE_KEY' " \
    "  ELSE (CASE entity WHEN 'node' THEN 'NODE' ELSE 'RELATIONSHIP' END) || " \
    "  (CASE kind WHEN 'NOT_NULL' THEN '_PROPERTY_EXISTENCE' " \
    "   ELSE '_PROPERTY_TYPE' END) END, " \
    "'entityType', CASE entity WHEN 'node' THEN 'NODE' ELSE 'RELATIONSHIP' END, " \
    "'labelsOrTypes', jsonb_build_array(label), " \
    "'properties', to_jsonb(properties), 'ownedIndex', NULL, " \
    "'propertyType', type_name, 'options', NULL, " \
    "'createStatement', 'CREATE CONSTRAINT `' || replace(constraint_name, '`', '``') " \
    "  || '` FOR ' || CASE entity WHEN 'node' " \
    "     THEN '(n:`' || replace(label, '`', '``') || '`)' " \
    "     ELSE '()-[r:`' || replace(label, '`', '``') || '`]-()' END " \
    "  || ' REQUIRE ' || CASE WHEN cardinality(properties) = 1 " \
    "     THEN v || '.`' || replace(properties[1], '`', '``') || '`' " \
    "     ELSE '(' || (SELECT string_agg(v || '.`' || replace(q, '`', '``') || '`', ', ') " \
    "                  FROM unnest(properties) q) || ')' END " \
    "  || CASE kind WHEN 'NOT_NULL' THEN ' IS NOT NULL' " \
    "     WHEN 'UNIQUE' THEN ' IS UNIQUE' WHEN 'NODE_KEY' THEN ' IS NODE KEY' " \
    "     ELSE ' IS :: ' || type_name END" \
    ") AS row FROM pdb_declared_constraints, " \
    "LATERAL (SELECT CASE entity WHEN 'node' THEN 'n' ELSE 'r' END AS v) var " \
    "WHERE graph_id = %d " \
    "ORDER BY constraint_name"

/*
 * The planner's check of a CALL's YIELD names, before any row is read: the
 * call may return no rows, or run on no input rows, and the executor would
 * never look at the names.  The names resolve as exec_call resolves them: a
 * user procedure's declared outputs first (outside a restricted session),
 * then call_function_sql's own lookup under the session's settings.  A
 * name nothing answers is left to the executor (ProcedureNotFound).
 */
void
cypher_call_check_yield(const char *procedure_name, const char *shown,
                        char **items, int count)
{
    char       *fn_sql;

    if (procedure_name == NULL || count <= 0)
        return;

    /* A user procedure answers before any SQL function of its name, as in
     * exec_call, and a restricted session reads none. */
    if (!pdb_session_restricted())
    {
        Oid         argtypes[1] = {TEXTOID};
        Datum       arg[1];
        bool        found = false;

        arg[0] = CStringGetTextDatum(procedure_name);
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "CALL: SPI_connect failed");
        if (SPI_execute_with_args("SELECT yield_names FROM pdb_user_procedures "
                                  "WHERE proc_name = $1",
                                  1, argtypes, arg, NULL, true, 1) == SPI_OK_SELECT &&
            SPI_processed > 0)
        {
            bool        isnull;
            Datum       names = SPI_getbinval(SPI_tuptable->vals[0],
                                              SPI_tuptable->tupdesc, 1, &isnull);
            Datum      *elems = NULL;
            int         nelems = 0;
            int         y;

            found = true;
            if (!isnull)
                deconstruct_array(DatumGetArrayTypeP(names), TEXTOID, -1, false,
                                  TYPALIGN_INT, &elems, NULL, &nelems);
            for (y = 0; y < count; y++)
            {
                StringInfoData cols;
                int         e;
                bool        known = false;

                initStringInfo(&cols);
                for (e = 0; e < nelems; e++)
                {
                    char       *nm = TextDatumGetCString(elems[e]);

                    if (strcmp(nm, items[y]) == 0)
                        known = true;
                    if (cols.len > 0)
                        appendStringInfoString(&cols, ", ");
                    appendStringInfoString(&cols, nm);
                }
                if (!known)
                {
                    /* The column list is in SPI's memory, which SPI_finish
                     * releases: copied out first (SPI_palloc allocates in
                     * the caller's context). */
                    char       *shown_cols = SPI_palloc(cols.len + 1);

                    memcpy(shown_cols, cols.data, cols.len + 1);
                    SPI_finish();
                    ereport(ERROR,
                            (errcode(ERRCODE_UNDEFINED_COLUMN),
                             errmsg("unknown YIELD item \"%s\"", items[y]),
                             nelems > 0
                             ? errhint("The procedure's output columns are: %s.", shown_cols)
                             : errhint("The procedure returns no columns.")));
                }
            }
        }
        SPI_finish();
        if (found)
            return;
    }

    fn_sql = call_function_sql(procedure_name, shown, true, NULL, NULL,
                               items, count, 0, NULL);
    if (fn_sql != NULL)
        pfree(fn_sql);
}

/*
 * A catalog procedure's read of relationships under alias e: while a row
 * can be outside the graph or hidden (cypher_hop_end_join_required), join
 * both ends as fe and te, so that a relationship counts only beside two
 * nodes the statement may see.  The first appends the join, the second the
 * ends' membership and scope; both add nothing otherwise.
 */
static void
append_catalog_edge_ends(StringInfo sql, CypherExecContext *ctx)
{
    (void) ctx;
    if (cypher_hop_end_join_required())
        appendStringInfoString(sql,
            " JOIN pdb_nodes fe ON fe.node_id = e.from_node"
            " JOIN pdb_nodes te ON te.node_id = e.to_node");
}

static void
append_catalog_edge_end_scope(StringInfo sql, CypherExecContext *ctx)
{
    if (cypher_hop_end_join_required())
    {
        cypher_scope_clause(sql, "fe", PDB_SCOPE_NODE, ctx);
        cypher_scope_clause(sql, "te", PDB_SCOPE_NODE, ctx);
    }
}

static CypherResultSet *
exec_call(CypherPlanCall *call, CypherExecContext *ctx)
{
    char       *fn_sql;
    CypherResultSet *child_rs = NULL;
    CypherResultSet *rs;
    int slot_count;
    StringInfoData sql;
    int i, j, k;
    bool        may_write = false;  /* the function may write (VOLATILE) */
    bool        rows_unnamed = false;   /* its rows have no declared columns */
    CallArgSlot *arg_slots;     /* per argument: the array types it may bind as */
    CallArgs    args = {0};

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    slot_count = ctx->vars->count;

    /* Built-in introspection procedures.  These are dotted Cypher procedure
     * names that don't map to SQL functions; they route to the equivalent
     * SHOW executor's underlying SQL.  Note: the parser converts dots to
     * underscores, so "pdb.procedures" arrives as "pdb_procedures". */
    if (call->procedure_name != NULL &&
        cypher_builtin_procedure(call->procedure_name))
    {
        bool is_funcs = (pg_strcasecmp(call->procedure_name, "pdb_functions") == 0 ||
                         pg_strcasecmp(call->procedure_name, "dbms_functions") == 0);
        bool is_indexes = (pg_strcasecmp(call->procedure_name, "pdb_indexes") == 0 ||
                           pg_strcasecmp(call->procedure_name, "db_indexes") == 0);
        bool is_constraints = (pg_strcasecmp(call->procedure_name, "pdb_constraints") == 0 ||
                                pg_strcasecmp(call->procedure_name, "db_constraints") == 0);
        bool is_labels = (pg_strcasecmp(call->procedure_name, "db_labels") == 0);
        bool is_reltypes = (pg_strcasecmp(call->procedure_name, "db_relationshiptypes") == 0);
        bool is_propkeys = (pg_strcasecmp(call->procedure_name, "db_propertykeys") == 0);
        bool is_db_info = (pg_strcasecmp(call->procedure_name, "db_info") == 0);
        bool is_db_ping = (pg_strcasecmp(call->procedure_name, "db_ping") == 0);
        bool is_dbms_components = (pg_strcasecmp(call->procedure_name, "dbms_components") == 0);
        bool is_dbms_info = (pg_strcasecmp(call->procedure_name, "dbms_info") == 0);
        bool is_cdc_current = (pg_strcasecmp(call->procedure_name, "db_cdc_current") == 0);
        bool is_cdc_earliest = (pg_strcasecmp(call->procedure_name, "db_cdc_earliest") == 0);
        bool is_schema_viz = (pg_strcasecmp(call->procedure_name, "db_schema_visualization") == 0);
        bool is_show_indexes = (pg_strcasecmp(call->procedure_name, "pdb_show_indexes") == 0);
        bool is_show_constraints = (pg_strcasecmp(call->procedure_name, "pdb_show_constraints") == 0);
        bool is_show_procedures = (pg_strcasecmp(call->procedure_name, "pdb_show_procedures") == 0);
        bool is_show_functions = (pg_strcasecmp(call->procedure_name, "pdb_show_functions") == 0);
        bool is_show_transactions = (pg_strcasecmp(call->procedure_name, "pdb_show_transactions") == 0);
        bool is_show_settings = (pg_strcasecmp(call->procedure_name, "pdb_show_settings") == 0);
        bool is_show_databases = (pg_strcasecmp(call->procedure_name, "pdb_show_databases") == 0);
        StringInfoData isql;
        /* The meta procedures read the graph's own rows: the ones in the
         * graph the statement reads (its membership) that its scope admits,
         * as MATCH would see them.  A relationship counts only beside two
         * such ends.  The count store and the edge payload alone hold every
         * graph's rows and can be neither scoped nor narrowed to one graph,
         * so they are read only while every row is the default graph's and
         * no scope or policy narrows it (pdb_ctx_default_graph). */
        bool whole_graph = pdb_ctx_default_graph(ctx);

        initStringInfo(&isql);
        if (is_labels)
        {
            appendStringInfoString(&isql,
                "SELECT jsonb_build_object('label', label) AS row FROM ("
                "SELECT DISTINCT unnest(node_labels) AS label "
                "FROM pdb_nodes WHERE node_labels IS NOT NULL");
            cypher_scope_clause(&isql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
            appendStringInfoString(&isql,
                " UNION SELECT DISTINCT node_type AS label "
                "FROM pdb_nodes WHERE node_type IS NOT NULL");
            cypher_scope_clause(&isql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
            appendStringInfoString(&isql,
                ") sub WHERE label IS NOT NULL ORDER BY label");
        }
        else if (is_reltypes)
        {
            appendStringInfoString(&isql,
                "SELECT jsonb_build_object('relationshipType', edge_type) AS row "
                "FROM (SELECT DISTINCT e.edge_type FROM pdb_edges e");
            append_catalog_edge_ends(&isql, ctx);
            appendStringInfoString(&isql, " WHERE e.edge_type IS NOT NULL");
            cypher_scope_clause(&isql, "e", PDB_SCOPE_EDGE, ctx);
            append_catalog_edge_end_scope(&isql, ctx);
            appendStringInfoString(&isql,
                ") sub ORDER BY edge_type");
        }
        else if (is_propkeys)
        {
            appendStringInfoString(&isql,
                "SELECT jsonb_build_object('propertyKey', k) AS row FROM ("
                "SELECT DISTINCT jsonb_object_keys(properties) AS k "
                "FROM pdb_nodes WHERE properties IS NOT NULL");
            cypher_scope_clause(&isql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
            if (!whole_graph)
            {
                appendStringInfoString(&isql,
                    " UNION SELECT DISTINCT jsonb_object_keys(e.properties) AS k "
                    "FROM pdb_edges e");
                append_catalog_edge_ends(&isql, ctx);
                appendStringInfoString(&isql, " WHERE e.properties IS NOT NULL");
                cypher_scope_clause(&isql, "e", PDB_SCOPE_EDGE, ctx);
                append_catalog_edge_end_scope(&isql, ctx);
            }
            else
                appendStringInfoString(&isql,
                    " UNION SELECT DISTINCT jsonb_object_keys(properties) AS k "
                    "FROM pdb_edge_payload WHERE properties IS NOT NULL");
            appendStringInfoString(&isql, ") sub ORDER BY k");
        }
        else if (is_db_info)
        {
            /* Single-row info: name, creationDate, edition. */
            appendStringInfoString(&isql,
                "SELECT jsonb_build_object("
                "'name', current_database(), "
                "'creationDate', NULL, "
                "'storeId', NULL, "
                "'edition', 'plexaridb') AS row");
        }
        else if (is_db_ping)
        {
            appendStringInfoString(&isql,
                "SELECT jsonb_build_object('success', true) AS row");
        }
        else if (is_dbms_components)
        {
            appendStringInfoString(&isql,
                "SELECT jsonb_build_object("
                "'name', 'PlexariDB Cypher', "
                "'versions', jsonb_build_array(extversion), "
                "'edition', 'community') AS row "
                "FROM pg_extension WHERE extname = 'plexaridb'");
        }
        else if (is_dbms_info)
        {
            appendStringInfoString(&isql,
                "SELECT jsonb_build_object("
                "'id', NULL, "
                "'name', 'PlexariDB', "
                "'creationDate', NULL) AS row");
        }
        else if (is_cdc_current || is_cdc_earliest)
        {
            /* CDC isn't implemented in PlexariDB.  Return a sentinel
             * id so clients that just want a token to feed into
             * db.cdc.query() get a stable answer rather than a parse
             * error.  The id matches Neo4j's empty-token format. */
            appendStringInfoString(&isql,
                "SELECT jsonb_build_object("
                "'id', 'AAAAAAAAAAAAAAAAAAAAAA') AS row");
        }
        else if (is_schema_viz)
        {
            /* db.schema.visualization() returns a single row with two
             * arrays:
             *   nodes         — one virtual node per distinct label
             *                   ({_id, _labels, name, indexes, constraints})
             *   relationships — one virtual relationship per (srcLabel,
             *                   relType, dstLabel) triple actually present
             *                   in the data
             *
             * Labels and triples: read from the count store
             * (pdb_label_counts, its staged label deltas, and
             * pdb_triple_counts), which statement triggers keep.  When
             * the count store is empty (immediately after a bulk load
             * with skip_count_store=on, before pdb_count_store_rebuild()
             * has been called) execution falls back to DISTINCT scans of
             * every node and every edge -- correct, but their cost grows
             * with the graph.
             *
             * The count store names every graph's and every tenant's
             * labels and triples, so it is read only while it is the
             * statement's whole graph (pdb_ctx_default_graph) and by a
             * caller who may select it.  Otherwise the scans answer,
             * under the statement's membership, scope and its own row
             * security.  The count store's branches
             * have to be left out of the text, not guarded in it: the
             * privilege check covers every table a query names. */
            bool    store_readable = whole_graph && count_store_readable();

            appendStringInfoString(&isql, "WITH labels AS (");
            if (store_readable)
                appendStringInfoString(&isql,
                    "  SELECT label FROM pdb_label_counts "
                    "  UNION SELECT label FROM pdb_label_counts_staged() "
                    "    WHERE delta > 0 "
                    "  UNION ");
            appendStringInfoString(&isql,
                "  SELECT DISTINCT unnest(node_labels) AS label FROM pdb_nodes "
                "    WHERE node_labels IS NOT NULL ");
            cypher_scope_clause(&isql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
            if (store_readable)
                appendStringInfoString(&isql,
                    "    AND NOT EXISTS (SELECT 1 FROM pdb_label_counts)");
            appendStringInfoString(&isql, "), edge_rows AS (");
            if (store_readable)
                appendStringInfoString(&isql,
                    "  SELECT src_label, rel_type, dst_label "
                    "    FROM pdb_triple_counts "
                    "  UNION ");
            appendStringInfoString(&isql,
                "  SELECT DISTINCT "
                "    src.node_labels[1] AS src_label, "
                "    e.edge_type AS rel_type, "
                "    dst.node_labels[1] AS dst_label "
                "  FROM pdb_edges e "
                "  JOIN pdb_nodes src ON src.node_id = e.from_node "
                "  JOIN pdb_nodes dst ON dst.node_id = e.to_node "
                "  WHERE e.edge_type IS NOT NULL "
                "    AND src.node_labels[1] IS NOT NULL AND dst.node_labels[1] IS NOT NULL ");
            cypher_scope_clause(&isql, "e", PDB_SCOPE_EDGE, ctx);
            cypher_scope_clause(&isql, "src", PDB_SCOPE_NODE, ctx);
            cypher_scope_clause(&isql, "dst", PDB_SCOPE_NODE, ctx);
            if (store_readable)
                appendStringInfoString(&isql,
                    "    AND NOT EXISTS (SELECT 1 FROM pdb_triple_counts)");
            appendStringInfoString(&isql,
                ")"
                ", node_objs AS ("
                "  SELECT jsonb_build_object("
                "    '" PDB_KEY_SYS_ID "',         row_number() OVER (ORDER BY l.label), "
                "    '" PDB_KEY_SYS_LABELS "',     jsonb_build_array(l.label), "
                "    'name',        l.label, "
                "    'indexes',     '[]'::jsonb, "
                "    'constraints', '[]'::jsonb) AS jb, "
                "  l.label "
                "  FROM labels l"
                ")"
                "SELECT jsonb_build_object("
                "  'nodes', "
                "    COALESCE((SELECT jsonb_agg(jb ORDER BY label) "
                "              FROM node_objs), '[]'::jsonb), "
                "  'relationships', "
                "    COALESCE((SELECT jsonb_agg(jsonb_build_object("
                "        '" PDB_KEY_SYS_TYPE "',     er.rel_type, "
                "        'name',      er.rel_type, "
                "        'startNode', er.src_label, "
                "        'endNode',   er.dst_label) "
                "      ORDER BY er.src_label, er.rel_type, er.dst_label) "
                "      FROM edge_rows er), '[]'::jsonb)"
                ") AS row");
        }
        /*
         * The rows SHOW ... YIELD / WHERE reads (cypher_parser.c,
         * parse_show_query), with Neo4j 5's columns; its YIELD list names
         * every key built here.  An index is a declared one (its pairs, ONLINE
         * once the mapped store holds them; FAILED, with the reason, when its
         * property has no typed column, which no build can fill), or the
         * label lookup -- a typed
         * column alone is no index: a lookup on it passes over every value
         * of the label; a constraint is a declared one
         * in the statement's graph; a procedure is a built-in one or a pdb_
         * function the caller may execute; a function is the Cypher catalog.
         */
        else if (is_show_indexes)
        {
            Oid         idxs = pdb_relid("pdb_store_node_indexes");
            Oid         cols = pdb_relid("pdb_store_node_columns");

            appendStringInfoString(&isql,
                "SELECT jsonb_build_object("
                "'id', row_number() OVER (ORDER BY name), 'name', name, "
                "'state', state, "
                "'populationPercent', CASE state WHEN 'ONLINE' THEN 100.0 ELSE 0.0 END, "
                "'type', type, "
                "'entityType', 'NODE', 'labelsOrTypes', lot, 'properties', props, "
                "'indexProvider', provider, 'owningConstraint', owner, "
                "'lastRead', NULL, 'readCount', NULL, 'trackedSince', NULL, "
                "'options', jsonb_build_object('indexProvider', provider, "
                "                              'indexConfig', '{}'::jsonb), "
                "'failureMessage', failure, 'createStatement', NULL) AS row FROM ("
                "SELECT 'pdb_nodes_labels'::text AS name, 'LOOKUP'::text AS type, "
                "NULL::jsonb AS lot, NULL::jsonb AS props, "
                "'token-lookup-1.0'::text AS provider, 'ONLINE'::text AS state, "
                "NULL::text AS owner, ''::text AS failure");
            /* The registry is read only by a caller who may select it: the
             * privilege check covers every table the text names. */
            if (OidIsValid(idxs) && OidIsValid(cols) &&
                pg_class_aclcheck(idxs, GetUserId(), ACL_SELECT) == ACLCHECK_OK &&
                pg_class_aclcheck(cols, GetUserId(), ACL_SELECT) == ACLCHECK_OK)
                appendStringInfoString(&isql,
                    " UNION ALL "
                    "SELECT COALESCE(i.index_name, 'index_' || i.node_type || '_' || i.prop_key), "
                    "i.index_type, "
                    "jsonb_build_array(i.node_type), jsonb_build_array(i.prop_key), "
                    "'plexaridb-column-1.0', "
                    "CASE WHEN c.prop_key IS NULL THEN 'FAILED' "
                    "     WHEN pdb_store_node_index_online(i.node_type, i.prop_key) "
                    "     THEN 'ONLINE' ELSE 'POPULATING' END, "
                    "i.owning_constraint, "
                    "CASE WHEN c.prop_key IS NULL "
                    "     THEN 'The property has no typed column in pdb_store_node_columns, "
                    "so no build can fill the index: drop it, or register the column.' "
                    "     ELSE '' END "
                    "FROM pdb_store_node_indexes i "
                    "LEFT JOIN pdb_store_node_columns c "
                    "  ON c.node_type = i.node_type AND c.prop_key = i.prop_key");
            appendStringInfoString(&isql, ") s ORDER BY name");
        }
        else if (is_show_constraints)
        {
            appendStringInfo(&isql, SHOW_CONSTRAINTS_SQL, ctx->graph_id);
        }
        else if (is_show_procedures)
        {
            appendStringInfoString(&isql,
                "SELECT jsonb_build_object("
                "'name', name, 'description', description, 'mode', mode, "
                "'worksOnSystem', false, 'signature', signature, "
                "'argumentDescription', '[]'::jsonb, 'returnDescription', '[]'::jsonb, "
                "'admin', false, 'rolesExecution', NULL, 'rolesBoostedExecution', NULL, "
                "'isDeprecated', false, 'option', '{}'::jsonb) AS row FROM ("
                "SELECT b.name, b.description, 'READ'::text AS mode, "
                "b.name || '()' AS signature FROM (VALUES "
                "('db.labels', 'The node labels in the graph.'), "
                "('db.relationshipTypes', 'The relationship types in the graph.'), "
                "('db.propertyKeys', 'The property keys in the graph.'), "
                "('db.info', 'The database''s name and edition.'), "
                "('db.ping', 'Whether the database answers.'), "
                "('db.indexes', 'The indexes over the extension''s tables.'), "
                "('db.constraints', 'The graph''s declared constraints.'), "
                "('db.schema.visualization', 'The labels and the relationship types between them.'), "
                "('dbms.components', 'The engine''s name and version.'), "
                "('dbms.info', 'The engine''s name.'), "
                "('dbms.procedures', 'The callable pdb_ functions.'), "
                "('dbms.functions', 'The pdb_ functions.'), "
                "('db.cdc.current', 'A change-data-capture token (not implemented).'), "
                "('db.cdc.earliest', 'A change-data-capture token (not implemented).'), "
                "('pdb.show_indexes', 'The rows of SHOW INDEXES.'), "
                "('pdb.show_constraints', 'The rows of SHOW CONSTRAINTS.'), "
                "('pdb.show_procedures', 'The rows of SHOW PROCEDURES.'), "
                "('pdb.show_functions', 'The rows of SHOW FUNCTIONS.'), "
                "('pdb.show_transactions', 'The rows of SHOW TRANSACTIONS.'), "
                "('pdb.show_settings', 'The rows of SHOW SETTINGS.'), "
                "('pdb.show_databases', 'The rows of SHOW DATABASES.')"
                ") b(name, description) "
                "UNION ALL "
                "SELECT 'pdb.' || substr(p.proname, 5), "
                "coalesce(obj_description(p.oid, 'pg_proc'), ''), 'DEFAULT', "
                "'pdb.' || substr(p.proname, 5) || '(' || pg_get_function_arguments(p.oid) "
                "  || ') :: ' || pg_get_function_result(p.oid) "
                "FROM pg_proc p "
                "WHERE p.pronamespace = (SELECT e.extnamespace FROM pg_extension e "
                "                        WHERE e.extname = 'plexaridb') "
                "  AND p.proname LIKE 'pdb\\_%' AND p.prokind = 'f' "
                "  AND has_function_privilege(p.oid, 'EXECUTE')"
                ") s ORDER BY name, signature");
        }
        else if (is_show_functions)
        {
            appendStringInfoString(&isql,
                "SELECT jsonb_build_object("
                "'name', f.name, 'category', f.category, 'description', '', "
                "'signature', f.signature, 'isBuiltIn', true, "
                "'argumentDescription', '[]'::jsonb, 'returnDescription', '', "
                "'aggregating', f.category = 'Aggregation', 'rolesExecution', NULL, "
                "'rolesBoostedExecution', NULL, 'isDeprecated', false) AS row "
                "FROM " PDB_CYPHER_FUNCTION_CATALOG " ORDER BY f.name");
        }
        /* A transaction is a client backend with one open; a restricted
         * session sees its own alone, as SHOW TRANSACTIONS confines it. */
        else if (is_show_transactions)
        {
            appendStringInfoString(&isql,
                "SELECT jsonb_build_object("
                "'database', datname, 'transactionId', pid::text, "
                "'currentQueryId', CASE WHEN state = 'active' THEN pid::text END, "
                "'connectionId', pid::text, "
                "'clientAddress', COALESCE(host(client_addr), 'local') || ':' || COALESCE(client_port, 0), "
                "'username', usename, 'currentQuery', query, 'startTime', xact_start, "
                "'status', CASE WHEN wait_event_type = 'Lock' THEN 'Blocked' ELSE 'Running' END, "
                "'elapsedTime', 'PT' || round(EXTRACT(EPOCH FROM now() - xact_start)::numeric, 3) || 'S', "
                "'outerTransactionId', '', 'metaData', jsonb_build_object('application', application_name), "
                "'parameters', '{}'::jsonb, 'planner', NULL, 'runtime', NULL, 'indexes', '[]'::jsonb, "
                "'currentQueryStartTime', CASE WHEN state = 'active' THEN query_start END, "
                "'protocol', 'postgresql', 'requestUri', NULL, "
                "'currentQueryStatus', CASE WHEN state <> 'active' THEN NULL "
                "  WHEN wait_event_type = 'Lock' THEN 'waiting' ELSE 'running' END, "
                "'statusDetails', COALESCE(wait_event_type || ': ' || wait_event, ''), "
                "'resourceInformation', '{}'::jsonb, "
                "'activeLockCount', (SELECT count(*) FROM pg_locks l WHERE l.pid = a.pid AND l.granted), "
                "'currentQueryActiveLockCount', NULL, 'cpuTime', NULL, 'waitTime', NULL, "
                "'idleTime', CASE WHEN state LIKE 'idle%' THEN "
                "  'PT' || round(EXTRACT(EPOCH FROM now() - state_change)::numeric, 3) || 'S' END, "
                "'currentQueryElapsedTime', CASE WHEN state = 'active' THEN "
                "  'PT' || round(EXTRACT(EPOCH FROM now() - query_start)::numeric, 3) || 'S' END, "
                "'currentQueryCpuTime', NULL, 'currentQueryWaitTime', NULL, "
                "'currentQueryIdleTime', NULL, 'currentQueryAllocatedBytes', NULL, "
                "'allocatedDirectBytes', NULL, 'estimatedUsedHeapMemory', NULL, "
                "'pageHits', NULL, 'pageFaults', NULL, 'currentQueryPageHits', NULL, "
                "'currentQueryPageFaults', NULL, 'initializationStackTrace', '') AS row "
                /* The session's own backend from its own functions: after a
                 * SET ROLE, pg_stat_activity hides the login's backend's
                 * details from the role, its own session's included. */
                "FROM (SELECT s.pid, s.datname, s.usename, s.client_addr, s.client_port, "
                "  s.application_name, s.wait_event_type, s.wait_event, s.state_change, "
                "  CASE WHEN s.pid = pg_backend_pid() THEN 'client backend' "
                "       ELSE s.backend_type END AS backend_type, "
                "  CASE WHEN s.pid = pg_backend_pid() THEN 'active' ELSE s.state END AS state, "
                "  CASE WHEN s.pid = pg_backend_pid() THEN transaction_timestamp() "
                "       ELSE s.xact_start END AS xact_start, "
                "  CASE WHEN s.pid = pg_backend_pid() THEN statement_timestamp() "
                "       ELSE s.query_start END AS query_start, "
                "  CASE WHEN s.pid = pg_backend_pid() THEN current_query() "
                "       ELSE s.query END AS query "
                "  FROM pg_stat_activity s) a "
                "WHERE backend_type = 'client backend' AND xact_start IS NOT NULL ");
            if (pdb_session_restricted())
                appendStringInfoString(&isql, "AND pid = pg_backend_pid() ");
            appendStringInfoString(&isql, "ORDER BY xact_start, pid");
        }
        else if (is_show_settings)
        {
            appendStringInfoString(&isql,
                "SELECT jsonb_build_object("
                "'name', name, 'value', setting, "
                "'isDynamic', context NOT IN ('postmaster', 'internal'), "
                "'defaultValue', boot_val, 'description', short_desc, "
                "'startupValue', reset_val, 'isExplicitlySet', source <> 'default', "
                "'validValues', CASE WHEN vartype = 'enum' THEN array_to_string(enumvals, ', ') "
                "  WHEN min_val IS NOT NULL THEN min_val || '..' || max_val ELSE vartype END, "
                "'isDeprecated', false) AS row "
                "FROM pg_settings WHERE name LIKE 'plexaridb.%' ORDER BY name");
        }
        /* The graphs SHOW DATABASES lists -- confined there for a restricted
         * session -- each as one row with Neo4j's columns. */
        else if (is_show_databases)
        {
            CypherResultSet *dbs = exec_show_databases(NULL, ctx);
            char       *listed = "{\"databases\": []}";

            if (dbs != NULL && dbs->row_count > 0 && dbs->rows[0].slot_count > 0 &&
                !dbs->rows[0].nulls[0])
                listed = DatumGetCString(DirectFunctionCall1(jsonb_out,
                                                             dbs->rows[0].values[0]));
            appendStringInfo(&isql,
                "SELECT jsonb_build_object("
                "'name', d->>'name', 'type', 'standard', 'aliases', '[]'::jsonb, "
                "'access', 'read-write', 'address', NULL, 'role', 'primary', "
                "'writer', true, 'requestedStatus', 'online', 'currentStatus', 'online', "
                "'statusMessage', '', 'default', d->'graph_id' = to_jsonb(1), "
                "'home', d->'graph_id' = to_jsonb(%d), 'constituents', '[]'::jsonb, "
                "'databaseID', d->>'graph_id', 'serverID', NULL, "
                "'creationTime', d->>'created_at', 'lastStartTime', NULL, "
                "'lastStopTime', NULL, 'store', NULL, 'lastCommittedTxn', NULL, "
                "'replicationLag', 0, 'currentPrimariesCount', 1, "
                "'currentSecondariesCount', 0, 'requestedPrimariesCount', 1, "
                "'requestedSecondariesCount', 0, 'options', '{}'::jsonb) AS row "
                "FROM jsonb_array_elements(%s::jsonb -> 'databases') d "
                "ORDER BY (d->>'graph_id')::int",
                ctx->graph_id, quote_literal_cstr(listed));
        }
        else if (is_funcs)
        {
            /* Reuse SHOW FUNCTIONS catalog query — minimal version. */
            appendStringInfoString(&isql,
                "SELECT jsonb_array_elements(funcs) AS row FROM ("
                "SELECT jsonb_agg("
                "jsonb_build_object('name', proname, "
                "'signature', pg_get_function_arguments(p.oid))"
                " ORDER BY proname) AS funcs "
                "FROM pg_proc p JOIN pg_namespace n ON p.pronamespace=n.oid "
                "WHERE (n.nspname='plexaridb' OR n.nspname='public') "
                "  AND proname LIKE 'pdb_%'"
                ") sub");
        }
        else if (is_indexes)
        {
            appendStringInfoString(&isql,
                "SELECT jsonb_build_object("
                "'name', indexname, 'table', tablename, "
                "'definition', indexdef) AS row "
                /* Include the extension's schema: the pdb_ indexes are
                 * not in 'public' (exec_show_indexes does the same). */
                "FROM pg_indexes WHERE schemaname IN ('public', "
                "  (SELECT n.nspname FROM pg_extension e "
                "   JOIN pg_namespace n ON n.oid = e.extnamespace "
                "   WHERE e.extname = 'plexaridb')) "
                "ORDER BY indexname");
        }
        else if (is_constraints)
        {
            /* Neo4j's db.constraints() columns: name, description (the
             * statement that declares it) and details. */
            appendStringInfoString(&isql,
                "SELECT jsonb_build_object("
                "'name', c.row->>'name', "
                "'description', c.row->>'createStatement', "
                "'details', format('Constraint( name=''%s'', type=''%s'', schema=%s )', "
                "c.row->>'name', c.row->>'type', "
                "format(CASE c.row->>'entityType' WHEN 'NODE' THEN '(:%s {%s})' "
                "ELSE '()-[:%s {%s}]-()' END, c.row->'labelsOrTypes'->>0, "
                "(SELECT string_agg(q, ', ') FROM jsonb_array_elements_text(c.row->'properties') q)))"
                ") AS row FROM (");
            appendStringInfo(&isql, SHOW_CONSTRAINTS_SQL, ctx->graph_id);
            appendStringInfoString(&isql, ") c ORDER BY c.row->>'name'");
        }
        else  /* procedures */
        {
            appendStringInfoString(&isql,
                "SELECT jsonb_build_object("
                "'name', n.nspname || '.' || p.proname, "
                "'signature', pg_get_function_arguments(p.oid), "
                "'returnType', pg_get_function_result(p.oid)) AS row "
                "FROM pg_proc p JOIN pg_namespace n ON p.pronamespace=n.oid "
                "WHERE (n.nspname='plexaridb' OR n.nspname='public') "
                "  AND p.proname LIKE 'pdb_%' "
                "ORDER BY p.proname");
        }

        /* In a query (after UNWIND, MATCH, WITH, or as a subquery body
         * over its imports) the procedure answers for every input row:
         * its rows are crossed with the input rows, which keep their
         * variables.  An input with no row has nothing to answer. */
        if (call->base.child)
        {
            child_rs = cypher_exec_plan(call->base.child, ctx);
            if (child_rs == NULL || child_rs->row_count == 0)
            {
                pfree(isql.data);
                return rs;
            }
        }

        {
            int spi_ret = SPI_execute(isql.data, true, 0);
            int row_count_local;
            int n_maps = 0;
            Datum *maps;
            int eff_slot_count = (slot_count > 0) ? slot_count : 1;

            if (spi_ret != SPI_OK_SELECT || SPI_tuptable == NULL)
            {
                pfree(isql.data);
                return rs;
            }
            row_count_local = (int) SPI_processed;
            maps = palloc(sizeof(Datum) * Max(row_count_local, 1));
            for (j = 0; j < row_count_local; j++)
            {
                bool isn;
                Datum spi_d = SPI_getbinval(SPI_tuptable->vals[j],
                                             SPI_tuptable->tupdesc, 1, &isn);

                if (isn)
                    continue;
                /* spi_d is jsonb; copy out of SPI memory */
                maps[n_maps++] = SPI_datumTransfer(spi_d, false, -1);
            }
            builtin_refuse_unknown_yield(call, maps, n_maps);

            for (i = 0; i < (child_rs != NULL ? child_rs->row_count : 1); i++)
            {
                for (j = 0; j < n_maps; j++)
                {
                    CypherExecRow row;

                    if (child_rs != NULL)
                    {
                        row = cypher_row_copy(&child_rs->rows[i]);
                        row_ensure_slots(&row, slot_count);
                    }
                    else
                        cypher_row_init(&row, eff_slot_count);

                    if (call->yield_count > 0)
                    {
                        for (k = 0; k < call->yield_count; k++)
                        {
                            Datum field;

                            if (call->yield_slots[k] < 0 ||
                                call->yield_slots[k] >= row.slot_count)
                                continue;
                            field = cypher_jsonb_get_field(maps[j],
                                                           call->yield_items[k]);
                            if (DatumGetPointer(field) != NULL)
                            {
                                row.values[call->yield_slots[k]] = field;
                                row.nulls[call->yield_slots[k]] = false;
                            }
                            else
                                row.nulls[call->yield_slots[k]] = true;
                        }
                    }
                    else if (child_rs == NULL)
                    {
                        /* standalone without YIELD, or YIELD *: the
                         * procedure's columns, as one map per row */
                        row.values[0] = maps[j];
                        row.nulls[0] = false;
                    }
                    cypher_rs_add_row(rs, &row);
                }
            }
            pfree(isql.data);
        }
        return rs;
    }

    if (call->in_query && call->yield_count == 0 && !call->yield_star &&
        !pdb_session_restricted())
        user_proc_require_yield(call);

    /* Execute child plan if present (inline CALL after MATCH) */
    if (call->base.child)
    {
        child_rs = cypher_exec_plan(call->base.child, ctx);
        if (child_rs == NULL || child_rs->row_count == 0)
            return rs;
    }

    /* User-defined procedure?  Look up pdb_user_procedures; if matched,
     * validate arg count and emit body_rows.  A declaration with no body
     * rows answers a successful CALL with zero rows, after checking the
     * arguments and the YIELD bindings. */
    {
        /* One parse and plan per backend for the lookup: a fresh SPI
         * statement on every CALL would cost more than the procedure
         * it finds.  The plan is kept in
         * TopMemoryContext; the table is read on every call, so a
         * procedure registered later in the session is still found. */
        static SPIPlanPtr user_proc_plan = NULL;
        Datum  upargs[1];
        bool   up_found = false;

        /* A restricted session reads no user procedure and runs none: one
         * answers the rows stored with its declaration, which no scope
         * reaches, and the catalog is not the tenant's to read.  The name
         * goes on to call_function_sql, which resolves it among the
         * functions the session may run. */
        if (!pdb_session_restricted() && user_proc_plan == NULL)
        {
            Oid argtypes[1] = { TEXTOID };
            SPIPlanPtr plan = SPI_prepare(
                "SELECT array_length(arg_names, 1), body_rows, array_to_json(yield_names)::jsonb, "
                "array_to_json(arg_names)::jsonb, "
                "array_to_json(arg_types)::jsonb, cardinality(yield_names) "
                "FROM pdb_user_procedures WHERE proc_name = $1",
                1, argtypes);

            if (plan == NULL || SPI_keepplan(plan) != 0)
                ereport(ERROR,
                        (errcode(ERRCODE_INTERNAL_ERROR),
                         errmsg("CALL: could not prepare the procedure lookup")));
            user_proc_plan = plan;
        }
        if (!pdb_session_restricted())
        {
            upargs[0] = CStringGetTextDatum(call->procedure_name);
            up_found = SPI_execute_plan(user_proc_plan, upargs, NULL, true, 1) == SPI_OK_SELECT &&
                SPI_processed > 0;
        }
        if (up_found)
        {
            bool null_argc, null_body, null_yields, null_argnames, null_argtypes,
                 null_nyields;
            Datum argc_d = SPI_getbinval(SPI_tuptable->vals[0],
                                         SPI_tuptable->tupdesc, 1, &null_argc);
            Datum body_d = SPI_getbinval(SPI_tuptable->vals[0],
                                         SPI_tuptable->tupdesc, 2, &null_body);
            Datum yields_d = SPI_getbinval(SPI_tuptable->vals[0],
                                           SPI_tuptable->tupdesc, 3, &null_yields);
            Datum argnames_d = SPI_getbinval(SPI_tuptable->vals[0],
                                             SPI_tuptable->tupdesc, 4, &null_argnames);
            Datum argtypes_d = SPI_getbinval(SPI_tuptable->vals[0],
                                             SPI_tuptable->tupdesc, 5, &null_argtypes);
            Datum nyields_d = SPI_getbinval(SPI_tuptable->vals[0],
                                            SPI_tuptable->tupdesc, 6, &null_nyields);
            int declared_argc = null_argc ? 0 : DatumGetInt32(argc_d);
            /* A procedure that declares no output (`:: ()`, VOID) passes
             * its input rows through; one with outputs answers a row only
             * through the body rows that match it. */
            int declared_yields = null_nyields ? 0 : DatumGetInt32(nyields_d);
            int passed_argc = call->arg_count;

            /* Implicit-args form: `CALL proc.name` with no parens
             * (or empty parens) when the procedure declares args.
             * Spec says the values are pulled from query parameters
             * named after the declared arg names (Call2 [3]).  If a
             * required param is missing, raise ParameterMissing
             * (Call1 [11]). */
            bool implicit_args = (passed_argc == 0 && declared_argc > 0);
            Datum *implicit_arg_vals = NULL;
            bool  *implicit_arg_nulls = NULL;

            if (implicit_args)
            {
                /* Need arg_names already decoded — fetch from
                 * argnames_d (built above). */
                Jsonb *an_jb_pre;
                JsonbIterator *it_pre;
                JsonbValue v_pre;
                JsonbIteratorToken tok_pre;
                int argi = 0;

                if (null_argnames)
                    ereport(ERROR,
                        (errcode(ERRCODE_UNDEFINED_PARAMETER),
                         errmsg("SyntaxError: ParameterMissing — "
                                "procedure '%s' takes %d argument(s) "
                                "but none were provided",
                                call_shown_name(call), declared_argc)));

                implicit_arg_vals  = palloc0(declared_argc * sizeof(Datum));
                implicit_arg_nulls = palloc0(declared_argc * sizeof(bool));

                an_jb_pre = DatumGetJsonbP(argnames_d);
                it_pre = JsonbIteratorInit(&an_jb_pre->root);
                tok_pre = JsonbIteratorNext(&it_pre, &v_pre, true);
                while ((tok_pre = JsonbIteratorNext(&it_pre, &v_pre, true))
                        != WJB_DONE && argi < declared_argc)
                {
                    if (tok_pre == WJB_ELEM && v_pre.type == jbvString)
                    {
                        char *nm = pnstrdup(v_pre.val.string.val,
                                             v_pre.val.string.len);
                        Datum pv;
                        if (cypher_current_lit_params_null ||
                            DatumGetPointer(cypher_current_lit_params) == NULL)
                            ereport(ERROR,
                                (errcode(ERRCODE_UNDEFINED_PARAMETER),
                                 errmsg("SyntaxError: ParameterMissing — "
                                        "MissingParameter '%s' for "
                                        "procedure '%s'",
                                        nm, call_shown_name(call))));
                        pv = cypher_jsonb_get_field(
                                cypher_current_lit_params, nm);
                        if (DatumGetPointer(pv) == NULL)
                            ereport(ERROR,
                                (errcode(ERRCODE_UNDEFINED_PARAMETER),
                                 errmsg("SyntaxError: ParameterMissing — "
                                        "MissingParameter '%s' for "
                                        "procedure '%s'",
                                        nm, call_shown_name(call))));
                        if (cypher_jsonb_is_null_value(pv))
                            implicit_arg_nulls[argi] = true;
                        else
                            implicit_arg_vals[argi] = pv;
                        argi++;
                    }
                }
                /* Treat the call as if it had been written with the
                 * collected values.  The type-check is skipped (the
                 * literal-only walk uses call->arg_exprs which is
                 * empty here) — at runtime the body-row arg-match
                 * filter handles the values. */
                passed_argc = declared_argc;
            }

            /* Spec error: SyntaxError: InvalidNumberOfArguments when
             * the explicit arg count is wrong (Call1 [7-10]). */
            if (passed_argc != declared_argc)
                ereport(ERROR,
                        (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                         errmsg("SyntaxError: InvalidNumberOfArguments — "
                                "procedure '%s' expects %d argument(s) "
                                "but received %d",
                                call_shown_name(call),
                                declared_argc, passed_argc)));

            /* Type-check call args against declared arg types.  Only
             * trips on obvious mismatches that the AST already pins
             * down (literal BOOLEAN vs declared numeric/STRING; literal
             * STRING vs declared numeric/BOOLEAN; literal numeric vs
             * declared STRING/BOOLEAN).  Variable references and
             * complex expressions skip the check — those would need
             * full type inference.  Skip when args came in implicit
             * form via $params — those have no source AST to inspect. */
            if (!null_argtypes && passed_argc > 0 &&
                !implicit_args && call->arg_exprs != NULL)
            {
                Jsonb *at_jb = DatumGetJsonbP(argtypes_d);
                if (JsonContainerIsArray(&at_jb->root) &&
                    !JsonContainerIsScalar(&at_jb->root))
                {
                    JsonbIterator *ait = JsonbIteratorInit(&at_jb->root);
                    JsonbValue av;
                    JsonbIteratorToken atok;
                    int aidx = 0;
                    atok = JsonbIteratorNext(&ait, &av, true);
                    while ((atok = JsonbIteratorNext(&ait, &av, true)) != WJB_DONE
                            && aidx < passed_argc)
                    {
                        if (atok == WJB_ELEM && av.type == jbvString)
                        {
                            const char *declared = av.val.string.val;
                            int dlen = av.val.string.len;
                            CypherAstNode *arg = call->arg_exprs[aidx]->ast_expr;
                            bool is_int_lit = (arg->tag == CYP_AST_LITERAL_INT);
                            bool is_float_lit = (arg->tag == CYP_AST_LITERAL_FLOAT);
                            bool is_str_lit = (arg->tag == CYP_AST_LITERAL_STRING);
                            bool is_bool_lit = (arg->tag == CYP_AST_LITERAL_BOOL);
                            bool is_null_lit = (arg->tag == CYP_AST_LITERAL_NULL);
                            bool decl_int =
                                (dlen >= 7 && pg_strncasecmp(declared, "INTEGER", 7) == 0);
                            bool decl_float =
                                (dlen >= 5 && pg_strncasecmp(declared, "FLOAT", 5) == 0);
                            bool decl_number =
                                (dlen >= 6 && pg_strncasecmp(declared, "NUMBER", 6) == 0);
                            bool decl_str =
                                (dlen >= 6 && pg_strncasecmp(declared, "STRING", 6) == 0);
                            bool decl_bool =
                                (dlen >= 7 && pg_strncasecmp(declared, "BOOLEAN", 7) == 0);
                            bool mismatch = false;

                            if (!is_null_lit)
                            {
                                if (decl_int && (is_float_lit || is_str_lit || is_bool_lit))
                                    mismatch = true;
                                else if (decl_float && (is_str_lit || is_bool_lit))
                                    mismatch = true;
                                else if (decl_number && (is_str_lit || is_bool_lit))
                                    mismatch = true;
                                else if (decl_str && (is_int_lit || is_float_lit || is_bool_lit))
                                    mismatch = true;
                                else if (decl_bool && (is_int_lit || is_float_lit || is_str_lit))
                                    mismatch = true;
                            }

                            if (mismatch)
                                ereport(ERROR,
                                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                                     errmsg("SyntaxError: InvalidArgumentType — "
                                            "procedure '%s' argument %d expects %.*s",
                                            call_shown_name(call),
                                            aidx + 1,
                                            dlen, declared)));
                            aidx++;
                        }
                    }
                }
            }

            /* body_rows is a JSONB array of row-objects.  For each
             * element, emit one result row.  Each element is a
             * single-key map: the key becomes the row's yield-slot
             * value, the YIELD aliases bind to slots.
             *
             * A declaration without rows has body_rows `[]`: zero
             * rows, no work.  A procedure declared with its rows
             * (Call1 [4-6] in the openCypher TCK) has entries like
             * `[{"label":"A"}, {"label":"B"}]`. */
            /* The procedure's declared outputs, in declared order: what a
             * standalone call without YIELD answers. */
            int    n_declared_outputs = 0;
            char **declared_outputs = null_yields ? NULL
                : jsonb_string_elements(yields_d, &n_declared_outputs);

            /* Decode body_rows into a small in-memory list of JSONB
             * datums to cross-product with child_rs cleanly. */
            Datum *body_elems = NULL;
            int    body_count = 0;
            if (!null_body)
            {
                Jsonb *body_jb = DatumGetJsonbP(body_d);
                if (JsonContainerIsArray(&body_jb->root) &&
                    !JsonContainerIsScalar(&body_jb->root))
                {
                    JsonbIterator *it = JsonbIteratorInit(&body_jb->root);
                    JsonbValue v;
                    JsonbIteratorToken tok;
                    int cap = 8;
                    body_elems = palloc(cap * sizeof(Datum));

                    /* Consume opening WJB_BEGIN_ARRAY */
                    tok = JsonbIteratorNext(&it, &v, true);

                    while ((tok = JsonbIteratorNext(&it, &v, true))
                            != WJB_DONE)
                    {
                        if (tok == WJB_ELEM && v.type == jbvBinary)
                        {
                            if (body_count >= cap)
                            {
                                if (cap > INT_MAX / 2)
                                    ereport(ERROR,
                                            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                             errmsg("CALL body has too many elements")));
                                cap *= 2;
                                body_elems = repalloc(body_elems,
                                                      cap * sizeof(Datum));
                            }
                            body_elems[body_count++] = JsonbPGetDatum(
                                JsonbValueToJsonb(&v));
                        }
                    }
                }
            }

            /* Arg-matching filter: when body_rows entries contain the
             * arg-name keys (e.g. {"in": 42, "out": "wisdom"}), treat
             * the body as a lookup table — keep only rows where every
             * declared arg's body value JSONB-equals the evaluated
             * call argument.  Uses compareJsonbContainers, which
             * handles numeric equivalence (42 == 42.0).  Body rows
             * that omit *all* arg keys are kept unconditionally so
             * "rows-by-declaration" procedures (Call1 [4-6]) still
             * cross-product without an explicit filter.
             *
             * A CALL in a query evaluates its arguments on each input
             * row, so its filter runs in the per-row loop below. */
            char **arg_names_arr = NULL;
            int    arg_names_count = 0;
            char **arg_types_arr = NULL;
            int    arg_types_count = 0;
            Datum *call_arg_vals = NULL;
            bool  *call_arg_nulls = NULL;
            bool   filter_body = false;

            if (!null_argnames && (call->arg_count > 0 || implicit_args))
            {
                Jsonb *an_jb = DatumGetJsonbP(argnames_d);
                if (JsonContainerIsArray(&an_jb->root) &&
                    !JsonContainerIsScalar(&an_jb->root))
                {
                    JsonbIterator *it2 = JsonbIteratorInit(&an_jb->root);
                    JsonbValue v2;
                    JsonbIteratorToken tok2;
                    int cap = 4;
                    arg_names_arr = palloc(cap * sizeof(char *));
                    tok2 = JsonbIteratorNext(&it2, &v2, true);
                    while ((tok2 = JsonbIteratorNext(&it2, &v2, true)) != WJB_DONE)
                    {
                        if (tok2 == WJB_ELEM && v2.type == jbvString)
                        {
                            if (arg_names_count >= cap)
                            {
                                if (cap > INT_MAX / 2)
                                    ereport(ERROR,
                                            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                             errmsg("CALL has too many argument names")));
                                cap *= 2;
                                arg_names_arr = repalloc(arg_names_arr,
                                                          cap * sizeof(char *));
                            }
                            arg_names_arr[arg_names_count++] =
                                pnstrdup(v2.val.string.val,
                                          v2.val.string.len);
                        }
                    }
                }
            }

            /* The declared argument types, in argument order: each value
             * is coerced to its type (user_proc_coerce_arg) before it
             * meets the body rows. */
            if (!null_argtypes)
                arg_types_arr = jsonb_string_elements(argtypes_d,
                                                      &arg_types_count);

            /* Pre-evaluate call args for standalone path to allow
             * filtering body_elems before slot projection.  Implicit
             * args (from $params, see above) plug straight in. */
            if (implicit_args && implicit_arg_vals != NULL)
            {
                int ai;

                for (ai = 0; ai < arg_names_count && ai < declared_argc; ai++)
                    if (!implicit_arg_nulls[ai])
                        implicit_arg_vals[ai] =
                            user_proc_coerce_arg(call, ai + 1, arg_names_arr[ai],
                                                 ai < arg_types_count
                                                 ? arg_types_arr[ai] : NULL,
                                                 implicit_arg_vals[ai]);
                call_arg_vals  = implicit_arg_vals;
                call_arg_nulls = implicit_arg_nulls;
                filter_body = true;
            }
            else if (arg_names_count > 0 &&
                arg_names_count == call->arg_count &&
                (child_rs == NULL || child_rs->row_count == 0))
            {
                CypherExecRow empty;
                int ai;
                cypher_row_init(&empty, slot_count);
                call_arg_vals  = palloc0(arg_names_count * sizeof(Datum));
                call_arg_nulls = palloc0(arg_names_count * sizeof(bool));
                for (ai = 0; ai < arg_names_count; ai++)
                {
                    Datum v = cypher_eval_expr(call->arg_exprs[ai]->ast_expr,
                                                &empty, ctx);

                    v = user_proc_coerce_arg(call, ai + 1, arg_names_arr[ai],
                                             ai < arg_types_count
                                             ? arg_types_arr[ai] : NULL, v);
                    if (DatumGetPointer(v) == NULL ||
                        cypher_jsonb_is_null_value(v))
                    {
                        call_arg_nulls[ai] = true;
                    }
                    else
                    {
                        call_arg_vals[ai]  = v;
                        call_arg_nulls[ai] = false;
                    }
                }
                filter_body = true;
            }

            /* Apply filter in-place by compacting body_elems. */
            if (filter_body && body_count > 0)
            {
                int src = 0, dst = 0;
                for (src = 0; src < body_count; src++)
                    if (user_proc_body_row_matches(body_elems[src],
                                                   arg_names_arr,
                                                   arg_names_count,
                                                   call_arg_vals,
                                                   call_arg_nulls))
                        body_elems[dst++] = body_elems[src];
                body_count = dst;
            }

            /* A CALL in a query answers for each input row: its
             * arguments are evaluated on that row, and the row is
             * crossed with each body row that matches them.  A row the
             * procedure answers with nothing is dropped, unless the
             * procedure declares no output (VOID): that passes every
             * input row through once.
             *
             * Standalone CALL (no child): emit one row per body element.
             * Empty body -> empty result. */
            if (child_rs != NULL && child_rs->row_count > 0)
            {
                bool   per_row_args = (!filter_body && arg_names_count > 0 &&
                                       arg_names_count == call->arg_count);
                Datum *row_arg_vals = NULL;
                bool  *row_arg_nulls = NULL;
                int r_idx;

                if (per_row_args)
                {
                    row_arg_vals = palloc0(arg_names_count * sizeof(Datum));
                    row_arg_nulls = palloc0(arg_names_count * sizeof(bool));
                }
                for (r_idx = 0; r_idx < child_rs->row_count; r_idx++)
                {
                    CypherExecRow *src = &child_rs->rows[r_idx];
                    int b;

                    /* The arguments are read and coerced on every row,
                     * a VOID procedure's too. */
                    if (per_row_args)
                    {
                        CypherExecRow arow = cypher_row_copy(src);
                        int ai;

                        row_ensure_slots(&arow, slot_count);
                        for (ai = 0; ai < arg_names_count; ai++)
                        {
                            Datum v = cypher_eval_expr(
                                call->arg_exprs[ai]->ast_expr, &arow, ctx);

                            v = user_proc_coerce_arg(call, ai + 1,
                                                     arg_names_arr[ai],
                                                     ai < arg_types_count
                                                     ? arg_types_arr[ai] : NULL,
                                                     v);
                            row_arg_nulls[ai] = (DatumGetPointer(v) == NULL ||
                                                 cypher_jsonb_is_null_value(v));
                            row_arg_vals[ai] = row_arg_nulls[ai] ? (Datum) 0 : v;
                        }
                    }
                    if (declared_yields == 0)
                    {
                        /* Pass child row through unchanged.  cypher_rs_add_row
                         * shallow-copies the row. */
                        cypher_rs_add_row(rs, src);
                        continue;
                    }
                    for (b = 0; b < body_count; b++)
                    {
                        CypherExecRow row;

                        if (per_row_args &&
                            !user_proc_body_row_matches(body_elems[b],
                                                        arg_names_arr,
                                                        arg_names_count,
                                                        row_arg_vals,
                                                        row_arg_nulls))
                            continue;
                        row = cypher_row_copy(src);
                        row_ensure_slots(&row, slot_count);
                        if (call->yield_count > 0)
                        {
                            int k;
                            for (k = 0; k < call->yield_count; k++)
                            {
                                Datum field;
                                if (call->yield_slots[k] < 0 ||
                                    call->yield_slots[k] >= row.slot_count)
                                    continue;
                                field = cypher_jsonb_get_field(
                                    body_elems[b], call->yield_items[k]);
                                if (DatumGetPointer(field) != NULL)
                                {
                                    row.values[call->yield_slots[k]] = field;
                                    row.nulls[call->yield_slots[k]] = false;
                                }
                                else
                                {
                                    row.nulls[call->yield_slots[k]] = true;
                                }
                            }
                        }
                        cypher_rs_add_row(rs, &row);
                    }
                }
            }
            else
            {
                /* Standalone CALL.  When there's no explicit YIELD,
                 * Cypher spec says the procedure's declared output
                 * columns are implicitly projected: each row is a map
                 * of the catalog-declared outputs, emitted as one JSONB
                 * column that the DDL-output branch in cypher_query.c
                 * (which includes CYP_PLAN_CALL) passes through.
                 * Allocate at least one slot for this case even when
                 * the var table is empty. */
                int b;
                int eff_slot_count = (slot_count > 0) ? slot_count : 1;
                for (b = 0; b < body_count; b++)
                {
                    CypherExecRow row;
                    cypher_row_init(&row, eff_slot_count);

                    if (call->yield_count > 0)
                    {
                        int k;
                        for (k = 0; k < call->yield_count; k++)
                        {
                            Datum field;
                            if (call->yield_slots[k] < 0 ||
                                call->yield_slots[k] >= slot_count)
                                continue;
                            field = cypher_jsonb_get_field(
                                body_elems[b], call->yield_items[k]);
                            if (DatumGetPointer(field) != NULL)
                            {
                                row.values[call->yield_slots[k]] = field;
                                row.nulls[call->yield_slots[k]] = false;
                            }
                            else
                            {
                                row.nulls[call->yield_slots[k]] = true;
                            }
                        }
                    }
                    else
                    {
                        /* Without YIELD (or with YIELD *) the declared
                         * outputs, each from the body row and null where
                         * the row has none -- never the argument keys a
                         * body row carries for matching. */
                        Datum      *outs = palloc(Max(n_declared_outputs, 1) *
                                                  sizeof(Datum));
                        int         k;

                        for (k = 0; k < n_declared_outputs; k++)
                        {
                            Datum field = cypher_jsonb_get_field(
                                body_elems[b], declared_outputs[k]);

                            outs[k] = DatumGetPointer(field) != NULL
                                ? field : cypher_make_jsonb_null();
                        }
                        row.values[0] = make_jsonb_map(
                            (const char **) declared_outputs, outs,
                            n_declared_outputs);
                        row.nulls[0] = false;
                    }
                    cypher_rs_add_row(rs, &row);
                }
            }

            return rs;
        }
    }

    /* Verify the procedure exists before trying to call it; PG's
     * "function X does not exist" wouldn't match the spec-required
     * "ProcedureError: ProcedureNotFound" diagnostic (Call1 [13][14]).
     * The name comes back quoted for SQL (and qualified under a restricted
     * setting): procedure_name is built by the parser from IDENT tokens,
     * which can be backtick-quoted in Cypher and so admit arbitrary text,
     * and a CALL `evil(); DROP TABLE pdb_nodes; --`() must name one
     * (likely non-existent) function, never compose to SQL that runs. */
    fn_sql = call_function_sql(call->procedure_name, call_shown_name(call), false,
                               &may_write, &rows_unnamed,
                               call->yield_items, call->yield_count,
                               call->arg_count, &arg_slots);
    /* Cypher has no column definition list: refused by name, not inside
     * the SQL it would run. */
    if (rows_unnamed)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("ProcedureError: %s returns rows whose columns its caller names, "
                        "which a Cypher CALL cannot", call_shown_name(call)),
                 errhint("Call it from SQL with a column definition list: "
                         "SELECT * FROM %s(...) AS t(column type, ...).",
                         call->procedure_name)));

    /* Build SQL: SELECT yield_cols FROM procedure(args) */
    initStringInfo(&sql);
    appendStringInfo(&sql, "SELECT * FROM %s(", fn_sql);

    /* If no child rows, execute once with literal args */
    if (child_rs == NULL)
    {
        /* Evaluate args from an empty row context */
        CypherExecRow empty;
        cypher_row_init(&empty, slot_count);

        for (i = 0; i < call->arg_count; i++)
        {
            Datum arg_val;

            if (i > 0)
                appendStringInfoString(&sql, ", ");

            arg_val = cypher_eval_expr(call->arg_exprs[i]->ast_expr,
                                        &empty, ctx);
            call_append_arg(&sql, &args, call, i + 1, &arg_slots[i], arg_val);
        }
        appendStringInfoChar(&sql, ')');

        {
            int ret = call_execute(sql.data, &args);
            pfree(sql.data);

            if (ret != SPI_OK_SELECT || SPI_tuptable == NULL)
                return rs;

            for (j = 0; j < (int) SPI_processed; j++)
            {
                CypherExecRow row;
                cypher_row_init(&row, slot_count);

                CHECK_FOR_INTERRUPTS();

                /* Map SPI columns to YIELD slots (errors on unknown
                 * names — see yield_column_index) */
                for (k = 0; k < call->yield_count; k++)
                {
                    int col_idx = yield_column_index(SPI_tuptable->tupdesc,
                                                     call->yield_items[k]);
                    if (col_idx > 0)
                    {
                        bool col_null;
                        Datum col_val = SPI_getbinval(SPI_tuptable->vals[j],
                                                      SPI_tuptable->tupdesc,
                                                      col_idx, &col_null);
                        Oid col_type = TupleDescAttr(SPI_tuptable->tupdesc, col_idx - 1)->atttypid;
                        Datum jb_val = spi_datum_to_jsonb(col_val, col_type,
                                                           col_null);

                        if (call->yield_slots[k] >= 0 &&
                            call->yield_slots[k] < slot_count)
                        {
                            row.values[call->yield_slots[k]] = jb_val;
                            row.nulls[call->yield_slots[k]] = false;
                        }
                    }
                }
                cypher_rs_add_row(rs, &row);
            }
        }
    }
    else
    {
        /* Inline CALL: for each input row, re-execute the procedure.  A
         * procedure that may write writes what the engine cannot see: each
         * input row is refreshed before its arguments are read, and what it
         * holds is read again after the call, for the rows the call
         * emitted and every row after it (cypher_row_reread_held). */
        for (i = 0; i < child_rs->row_count; i++)
        {
            CypherExecRow *inp = &child_rs->rows[i];
            StringInfoData row_sql;
            int ret;
            int first;
            CallArgs    row_args = {0};

            CHECK_FOR_INTERRUPTS();

            (void) cypher_row_refresh_written(ctx, inp);

            initStringInfo(&row_sql);
            /* The name as call_function_sql quoted it above. */
            appendStringInfo(&row_sql, "SELECT * FROM %s(", fn_sql);

            for (j = 0; j < call->arg_count; j++)
            {
                Datum arg_val;

                if (j > 0)
                    appendStringInfoString(&row_sql, ", ");

                arg_val = cypher_eval_expr(call->arg_exprs[j]->ast_expr,
                                            inp, ctx);
                call_append_arg(&row_sql, &row_args, call, j + 1, &arg_slots[j],
                                arg_val);
            }
            appendStringInfoChar(&row_sql, ')');

            ret = call_execute(row_sql.data, &row_args);
            pfree(row_sql.data);
            first = rs->row_count;

            if (ret != SPI_OK_SELECT || SPI_tuptable == NULL)
            {
                if (may_write)
                    cypher_row_reread_held(ctx, inp);
                continue;
            }

            for (j = 0; j < (int) SPI_processed; j++)
            {
                CypherExecRow row = cypher_row_copy(inp);
                row_ensure_slots(&row, slot_count);

                for (k = 0; k < call->yield_count; k++)
                {
                    int col_idx = yield_column_index(SPI_tuptable->tupdesc,
                                                     call->yield_items[k]);
                    if (col_idx > 0)
                    {
                        bool col_null;
                        Datum col_val = SPI_getbinval(SPI_tuptable->vals[j],
                                                      SPI_tuptable->tupdesc,
                                                      col_idx, &col_null);
                        Oid col_type = TupleDescAttr(SPI_tuptable->tupdesc, col_idx - 1)->atttypid;
                        Datum jb_val = spi_datum_to_jsonb(col_val, col_type,
                                                           col_null);

                        if (call->yield_slots[k] >= 0 &&
                            call->yield_slots[k] < slot_count)
                        {
                            row.values[call->yield_slots[k]] = jb_val;
                            row.nulls[call->yield_slots[k]] = false;
                        }
                    }
                }
                cypher_rs_add_row(rs, &row);
            }
            if (may_write)
            {
                int         r;

                cypher_row_reread_held(ctx, inp);
                for (r = first; r < rs->row_count; r++)
                    (void) cypher_row_refresh_written(ctx, &rs->rows[r]);
            }
        }
        pfree(sql.data);
    }

    return rs;
}

/* ============================================================================
 * Union: Combine two result sets
 * ============================================================================ */

/*
 * Normalize result set rows to a target slot count.
 * For set operations (EXCEPT/INTERSECT/UNION DISTINCT), both branches
 * may produce rows with different internal slot layouts due to different
 * var tables. Normalizing to the projected output column count ensures
 * correct cross-branch row comparisons.
 */
static void
normalize_rs_slots(CypherResultSet *rs, int target_slots)
{
    int i;

    if (rs == NULL || target_slots <= 0)
        return;

    for (i = 0; i < rs->row_count; i++)
    {
        CypherExecRow *row = &rs->rows[i];

        if (row->slot_count > target_slots)
        {
            /* Truncate: keep only the first target_slots columns */
            row->slot_count = target_slots;
        }
        else if (row->slot_count < target_slots)
        {
            /* Extend: add null columns */
            Datum *new_vals = palloc0(target_slots * sizeof(Datum));
            bool *new_nulls = palloc0(target_slots * sizeof(bool));
            int j;

            memcpy(new_vals, row->values, row->slot_count * sizeof(Datum));
            memcpy(new_nulls, row->nulls, row->slot_count * sizeof(bool));
            for (j = row->slot_count; j < target_slots; j++)
                new_nulls[j] = true;

            row->values = new_vals;
            row->nulls = new_nulls;
            row->slot_count = target_slots;
        }
    }
}

/*
 * Determine the projected output column count for a result set.
 * Uses the minimum slot count across all rows as the output column count.
 * Returns 0 if the result set is empty or NULL.
 */
static int
rs_output_cols(CypherResultSet *rs)
{
    int min_slots = INT_MAX;
    int i;

    if (rs == NULL || rs->row_count == 0)
        return 0;

    for (i = 0; i < rs->row_count; i++)
    {
        if (rs->rows[i].slot_count < min_slots)
            min_slots = rs->rows[i].slot_count;
    }

    return min_slots;
}

/*
 * The number of columns a set operation's branch returns: the first slots
 * of its rows (exec_project writes the projected items there).  The
 * branch's RETURN is its Project or Aggregate, under what the RETURN adds
 * above it (ORDER BY, SKIP, LIMIT, DISTINCT); a nested set operation's
 * columns are its first branch's.  0 when there is none.
 */
static int
set_op_branch_cols(const CypherPlanNode *n)
{
    while (n != NULL)
    {
        switch (n->tag)
        {
            case CYP_PLAN_PROJECT:
                return ((const CypherPlanProject *) n)->item_count;
            case CYP_PLAN_AGGREGATE:
                return ((const CypherPlanAggregate *) n)->group_count +
                       ((const CypherPlanAggregate *) n)->agg_count;
            case CYP_PLAN_UNION:
            case CYP_PLAN_SORT:
            case CYP_PLAN_SKIP:
            case CYP_PLAN_LIMIT:
            case CYP_PLAN_DISTINCT:
                n = n->child;
                break;
            default:
                return 0;
        }
    }
    return 0;
}

/*
 * A set of rows compared on their first ncols columns, for a set
 * operation's deduplication.  The hash finds a bucket, and a row is a
 * duplicate only when it equals a row already in the bucket: two rows
 * whose hashes collide both stay.
 */
typedef struct RowSetEntry
{
    uint32      hash;           /* hash key (HASH_ELEM) */
    List       *rows;           /* CypherExecRow *: the set's rows of this hash */
} RowSetEntry;

static HTAB *
rowset_create(const char *name, long size)
{
    HASHCTL     ctl;

    memset(&ctl, 0, sizeof(ctl));
    ctl.keysize = sizeof(uint32);
    ctl.entrysize = sizeof(RowSetEntry);
    ctl.hcxt = CurrentMemoryContext;
    return hash_create(name, Max(size, 16), &ctl, HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
}

/* Add row unless an equal row is in the set; true when it was added. */
static bool
rowset_add(HTAB *set, CypherExecRow *row, int ncols)
{
    uint32      h = row_hash_cols(row, ncols);
    bool        found;
    RowSetEntry *e = (RowSetEntry *) hash_search(set, &h, HASH_ENTER, &found);
    ListCell   *lc;

    if (!found)
        e->rows = NIL;
    foreach(lc, e->rows)
    {
        if (rows_equal_cols((CypherExecRow *) lfirst(lc), row, ncols))
            return false;
    }
    e->rows = lappend(e->rows, row);
    return true;
}

static CypherResultSet *
exec_union(CypherPlanUnion *un, CypherExecContext *ctx)
{
    CypherResultSet *left_rs;
    CypherResultSet *right_rs;
    CypherResultSet *rs;
    int i;
    int dedup_cols = 0;

    left_rs = cypher_exec_plan(un->base.child, ctx);

    /*
     * Deep-copy left result set rows before executing the right branch.
     * The right branch may perform SPI operations (CREATE, SET, DELETE)
     * that invalidate or overwrite the SPI memory context where the left
     * branch's JSONB Datums live, causing stale pointer reads (null values).
     */
    if (left_rs)
    {
        for (i = 0; i < left_rs->row_count; i++)
            left_rs->rows[i] = cypher_row_copy(&left_rs->rows[i]);
    }

    right_rs = cypher_exec_plan(un->base.right_child, ctx);

    /*
     * For non-ALL set operations, normalize both result sets to the same
     * slot count so rows from different branches can be compared correctly.
     * Each branch may have different internal var table layouts but must
     * produce the same number of output columns.
     */
    if (un->set_op_kind != CYP_SETOP_UNION_ALL)
    {
        int left_cols = rs_output_cols(left_rs);
        int right_cols = rs_output_cols(right_rs);
        int norm_cols = (left_cols > 0 && right_cols > 0) ?
                        (left_cols < right_cols ? left_cols : right_cols) :
                        (left_cols > right_cols ? left_cols : right_cols);

        if (norm_cols > 0)
        {
            normalize_rs_slots(left_rs, norm_cols);
            normalize_rs_slots(right_rs, norm_cols);
        }
        /* Hashing for dedup must use only the projected output cols;
         * different branches may carry different bound-var slots
         * after their projection (slot N is `a` in branch 1 but `b`
         * in branch 2), and those would make hash differ even when
         * the output rows are identical.
         *
         * exec_project writes the projected items into slots
         * [0..item_count) of each output row, then preserves higher
         * slots for downstream var resolution.  So the branch's
         * projection count says exactly which slots are output;
         * set_op_branch_cols reads it through a nested set operation
         * (a third branch) and what a RETURN adds over its Project, and
         * norm_cols stands in when there is none. */
        dedup_cols = set_op_branch_cols(un->base.child);
        if (dedup_cols <= 0 || (norm_cols > 0 && dedup_cols > norm_cols))
            dedup_cols = norm_cols;
    }

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);

    switch (un->set_op_kind)
    {
        case CYP_SETOP_UNION_ALL:
        {
            /* UNION ALL: append all rows from both sides */
            if (left_rs)
                for (i = 0; i < left_rs->row_count; i++)
                    cypher_rs_add_row(rs, &left_rs->rows[i]);
            if (right_rs)
                for (i = 0; i < right_rs->row_count; i++)
                    cypher_rs_add_row(rs, &right_rs->rows[i]);
            break;
        }

        case CYP_SETOP_UNION:
        {
            /*
             * UNION DISTINCT: deduplicate rows from both sides.
             * Hash-based: O(N+M) instead of O(N^2) pairwise dedup.
             */
            int total = (left_rs ? left_rs->row_count : 0) +
                        (right_rs ? right_rs->row_count : 0);
            HTAB *union_set = rowset_create("union_dedup", total);

            if (left_rs)
            {
                for (i = 0; i < left_rs->row_count; i++)
                {
                    CHECK_FOR_INTERRUPTS();
                    if (rowset_add(union_set, &left_rs->rows[i], dedup_cols))
                        cypher_rs_add_row(rs, &left_rs->rows[i]);
                }
            }
            if (right_rs)
            {
                for (i = 0; i < right_rs->row_count; i++)
                {
                    CHECK_FOR_INTERRUPTS();
                    if (rowset_add(union_set, &right_rs->rows[i], dedup_cols))
                        cypher_rs_add_row(rs, &right_rs->rows[i]);
                }
            }

            hash_destroy(union_set);
            break;
        }

        case CYP_SETOP_EXCEPT:
        {
            /*
             * EXCEPT DISTINCT: left rows not present in right.
             * Hash-based: O(N+M) instead of O(N*M) nested loops.
             */
            if (left_rs && right_rs)
            {
                HTAB *right_ht = build_row_hash_table_cols(right_rs, "except_right", dedup_cols);
                HTAB *result_set = rowset_create("except_result", left_rs->row_count);

                for (i = 0; i < left_rs->row_count; i++)
                {
                    CHECK_FOR_INTERRUPTS();

                    /* Exclude if found in right; keep one of equal rows */
                    if (!row_in_hash_cols(right_ht, &left_rs->rows[i],
                                          right_rs, dedup_cols) &&
                        rowset_add(result_set, &left_rs->rows[i], dedup_cols))
                        cypher_rs_add_row(rs, &left_rs->rows[i]);
                }

                hash_destroy(result_set);
                hash_destroy(right_ht);
            }
            else if (left_rs)
            {
                /* No right side: return all distinct left rows */
                HTAB *result_set = rowset_create("except_dedup", left_rs->row_count);

                for (i = 0; i < left_rs->row_count; i++)
                {
                    if (rowset_add(result_set, &left_rs->rows[i], dedup_cols))
                        cypher_rs_add_row(rs, &left_rs->rows[i]);
                }

                hash_destroy(result_set);
            }
            break;
        }

        case CYP_SETOP_EXCEPT_ALL:
        {
            /* EXCEPT ALL: each right row cancels one matching left row */
            if (left_rs && right_rs)
            {
                /* Track which right rows have been used to cancel a left row */
                bool *right_used = palloc0(right_rs->row_count * sizeof(bool));

                for (i = 0; i < left_rs->row_count; i++)
                {
                    int j;
                    bool cancelled = false;

                    CHECK_FOR_INTERRUPTS();
                    for (j = 0; j < right_rs->row_count; j++)
                    {
                        if (!right_used[j] &&
                            rows_equal_cols(&left_rs->rows[i], &right_rs->rows[j], dedup_cols))
                        {
                            right_used[j] = true;
                            cancelled = true;
                            break;
                        }
                    }
                    if (!cancelled)
                        cypher_rs_add_row(rs, &left_rs->rows[i]);
                }
                pfree(right_used);
            }
            else if (left_rs)
            {
                for (i = 0; i < left_rs->row_count; i++)
                    cypher_rs_add_row(rs, &left_rs->rows[i]);
            }
            break;
        }

        case CYP_SETOP_INTERSECT:
        {
            /*
             * INTERSECT DISTINCT: rows present in both sides.
             * Hash-based: O(N+M) instead of O(N*M) nested loops.
             * Build hash table on right side, probe with left, dedup result.
             */
            if (left_rs && right_rs)
            {
                HTAB *right_ht = build_row_hash_table_cols(right_rs, "intersect_right", dedup_cols);
                HTAB *result_set = rowset_create("intersect_result", left_rs->row_count);

                for (i = 0; i < left_rs->row_count; i++)
                {
                    CHECK_FOR_INTERRUPTS();

                    /* In the right side too; keep one of equal rows */
                    if (row_in_hash_cols(right_ht, &left_rs->rows[i],
                                         right_rs, dedup_cols) &&
                        rowset_add(result_set, &left_rs->rows[i], dedup_cols))
                        cypher_rs_add_row(rs, &left_rs->rows[i]);
                }

                hash_destroy(result_set);
                hash_destroy(right_ht);
            }
            /* If either side is NULL, intersection is empty */
            break;
        }

        case CYP_SETOP_INTERSECT_ALL:
        {
            /* INTERSECT ALL: for each left row, include if matches unmatched right */
            if (left_rs && right_rs)
            {
                bool *right_matched = palloc0(right_rs->row_count * sizeof(bool));

                for (i = 0; i < left_rs->row_count; i++)
                {
                    int j;

                    CHECK_FOR_INTERRUPTS();
                    for (j = 0; j < right_rs->row_count; j++)
                    {
                        if (!right_matched[j] &&
                            rows_equal_cols(&left_rs->rows[i], &right_rs->rows[j], dedup_cols))
                        {
                            right_matched[j] = true;
                            cypher_rs_add_row(rs, &left_rs->rows[i]);
                            break;
                        }
                    }
                }
                pfree(right_matched);
            }
            break;
        }

        default:
        {
            /* Fallback: treat as UNION ALL */
            if (left_rs)
                for (i = 0; i < left_rs->row_count; i++)
                    cypher_rs_add_row(rs, &left_rs->rows[i]);
            if (right_rs)
                for (i = 0; i < right_rs->row_count; i++)
                    cypher_rs_add_row(rs, &right_rs->rows[i]);
            break;
        }
    }

    return rs;
}

/* ============================================================================
 * Null property validation helper (used by CREATE and MERGE)
 * ============================================================================ */

void
validate_no_null_properties(Datum props_datum, const char *operation)
{
    /* Cypher convention: `{p: null}` in a CREATE/MERGE map silently
     * drops the property (a property "set to null" is a property
     * "not set").  Validation therefore is a no-op.  Callers should
     * strip nulls before INSERT via strip_null_properties() so the
     * resulting node/edge has only present-valued props. */
    (void) props_datum;
    (void) operation;
}

/* Return a JSONB map with all top-level null-valued properties
 * removed.  Used by CREATE to honor Cypher's "null prop is absent prop"
 * convention.  When the map has no nulls, returns the original Datum
 * unchanged (no copy). */
Datum
strip_null_properties(Datum props_datum)
{
    return strip_null_properties_keys(props_datum, NULL);
}

/* strip_null_properties, and when null_keys is not NULL, the keys whose
 * value was null appended to *null_keys (palloc'd strings): a write that
 * merges the map into stored properties removes those keys.  Only the top
 * level counts; a null inside a map value is data and is kept. */
Datum
strip_null_properties_keys(Datum props_datum, List **null_keys)
{
    Jsonb      *jb;
    JsonbIterator *it;
    JsonbValue  v;
    JsonbIteratorToken r;
    JsonbParseState *state = NULL;
    JsonbValue *result;
    bool any_null = false;

    if (DatumGetPointer(props_datum) == NULL)
        return props_datum;

    jb = DatumGetJsonbP(props_datum);
    if (!JsonContainerIsObject(&jb->root))
        return props_datum;

    /* First pass: find the null-valued keys.  None, and the original is
     * returned without the rebuild cost. */
    it = JsonbIteratorInit(&jb->root);
    r = JsonbIteratorNext(&it, &v, true);  /* BEGIN_OBJECT */
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_KEY)
        {
            JsonbValue key_v = v;

            r = JsonbIteratorNext(&it, &v, true);
            if (v.type == jbvNull)
            {
                any_null = true;
                if (null_keys == NULL)
                    break;
                *null_keys = lappend(*null_keys,
                                     pnstrdup(key_v.val.string.val,
                                              key_v.val.string.len));
            }
        }
        else if (r == WJB_END_OBJECT)
            break;
    }
    if (!any_null)
        return props_datum;

    /* Rebuild without null entries. */
    pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);
    it = JsonbIteratorInit(&jb->root);
    r = JsonbIteratorNext(&it, &v, true);  /* BEGIN_OBJECT */
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_KEY)
        {
            JsonbValue key_v = v;
            r = JsonbIteratorNext(&it, &v, true);
            if (v.type == jbvNull)
                continue;  /* drop */
            pushJsonbValue(&state, WJB_KEY, &key_v);
            pushJsonbValue(&state, r, r < WJB_BEGIN_ARRAY ? &v : NULL);
        }
        else if (r == WJB_END_OBJECT)
            break;
    }
    result = pushJsonbValue(&state, WJB_END_OBJECT, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* ============================================================================
 * CreateNode: Create a new node in pdb_nodes
 * ============================================================================ */


/* ============================================================================
 * ProduceResults: Top-level wrapper (passthrough)
 * ============================================================================ */

static CypherResultSet *
exec_produce_results(CypherPlanProduceResults *pr, CypherExecContext *ctx)
{
    /* cypher_exec_plan handles ctx->foreach_feed_rs fallback when child is NULL */
    return cypher_exec_plan(pr->base.child, ctx);
}

/* ============================================================================
 * FOREACH: iterate list and execute update clauses for each element
 *
 * For each input row, evaluates the list expression, then for each element
 * binds the variable and executes the inner update clauses. The input rows
 * are passed through unchanged (FOREACH is a side-effect clause).
 *
 * To feed the current row (with the FOREACH variable bound) to inner write
 * plans, a "feeder" plan node is used: a PRODUCE_RESULTS node whose child
 * is temporarily set to return a single-row result set.
 * ============================================================================ */

/*
 * A node or relationship value's kind, for matching one binding to another
 * by its entity: 'n' (it holds _labels), 'e' (_type and _start), or 0 (a
 * value that names no entity).  Node and relationship ids are separate
 * spaces, so an id alone does not match.
 */
static char
binding_entity(Datum value, int64 *id)
{
    if (DatumGetPointer(value) == NULL ||
        !cypher_jsonb_get_field_int64(value, PDB_KEY_SYS_ID, id))
        return 0;
    if (DatumGetPointer(cypher_jsonb_get_field(value, PDB_KEY_SYS_LABELS)) != NULL)
        return 'n';
    if (DatumGetPointer(cypher_jsonb_get_field(value, PDB_KEY_SYS_TYPE)) != NULL &&
        DatumGetPointer(cypher_jsonb_get_field(value, PDB_KEY_SYS_START)) != NULL)
        return 'e';
    return 0;
}

/*
 * The statement's written set: a write is seen by every later read of what
 * it wrote.
 *
 * Each write the engine makes publishes the entity's new value
 * (cypher_written_publish): a SET or REMOVE of a property or a label, by
 * its operator or as a MERGE action.  An operator that writes refreshes
 * each row before it reads it (cypher_row_refresh_written), so a SET over
 * one entity in several rows reads what the earlier rows left; and every
 * node during which the set grew leaves its rows refreshed
 * (exec_plan_refresh), so the clauses after it read the write through
 * every binding.  A row holds an entity in a slot, or inside a path, a
 * list or a map at any depth; an entity's own value holds none.  A write
 * the engine cannot see -- a procedure's -- marks the whole set stale and
 * reads what the row holds back by id (cypher_row_reread_held).  A
 * rolled-back IN TRANSACTIONS batch marks what it published stale
 * (cypher_exec_restore).  A stale value is read again before it is used.
 * Values are copied in and out, so no row holds the set's memory; the set
 * lives in the statement's memory.
 */
typedef struct WrittenKey
{
    int64       id;
    int32       kind;           /* 'n' or 'e' */
    int32       pad;            /* zero: the key hashes as bytes */
} WrittenKey;

typedef struct WrittenEntry
{
    WrittenKey  key;
    Datum       value;          /* in the set's memory */
    bool        stale;          /* published by a batch since rolled back */
} WrittenEntry;

typedef struct CypherWritten
{
    MemoryContext mcxt;
    HTAB       *map;
    WrittenKey *journal;        /* each publish's key, in order */
    int         journal_n;
    int         journal_cap;
} CypherWritten;

static WrittenKey
written_key(char kind, int64 id)
{
    WrittenKey  key;

    memset(&key, 0, sizeof(key));
    key.id = id;
    key.kind = kind;
    return key;
}

static CypherWritten *
written_set(CypherExecContext *ctx)
{
    if (ctx->written == NULL)
    {
        MemoryContext mcxt = AllocSetContextCreate(ctx->exec_ctx != NULL ?
                                                   ctx->exec_ctx : CurrentMemoryContext,
                                                   "Cypher written set",
                                                   ALLOCSET_DEFAULT_SIZES);
        CypherWritten *w = MemoryContextAllocZero(mcxt, sizeof(CypherWritten));
        HASHCTL     hctl;

        memset(&hctl, 0, sizeof(hctl));
        hctl.keysize = sizeof(WrittenKey);
        hctl.entrysize = sizeof(WrittenEntry);
        hctl.hcxt = mcxt;
        w->mcxt = mcxt;
        w->map = hash_create("Cypher written set", 64, &hctl,
                             HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        ctx->written = w;
    }
    return ctx->written;
}

static bool
written_any(const CypherExecContext *ctx)
{
    return ctx->written != NULL && hash_get_num_entries(ctx->written->map) > 0;
}

/* Where the journal stands, for cypher_exec_save. */
static int
written_mark(const CypherWritten *w)
{
    return w != NULL ? w->journal_n : 0;
}

/* After a rolled-back batch (cypher_exec_restore): what it published since
 * `mark` is stale, to be read again before it is used. */
static void
written_rollback(CypherWritten *w, int mark)
{
    int         i;

    if (w == NULL)
        return;
    for (i = Max(mark, 0); i < w->journal_n; i++)
    {
        WrittenEntry *e = hash_search(w->map, &w->journal[i], HASH_FIND, NULL);

        if (e != NULL)
            e->stale = true;
    }
}

/* After a write the engine cannot see (a procedure's): every value the set
 * holds may be stale, to be read again before it is used -- the procedure
 * may have written an entity no row holds any more, and a later read of it
 * from the store must not be overwritten by the value the set held. */
static void
written_stale_all(CypherWritten *w)
{
    HASH_SEQ_STATUS seq;
    WrittenEntry *e;

    if (w == NULL)
        return;
    hash_seq_init(&seq, w->map);
    while ((e = hash_seq_search(&seq)) != NULL)
        e->stale = true;
}

/* Record a written node's or relationship's new value (cypher_exec.h).  A
 * value that names no entity is ignored. */
void
cypher_written_publish(CypherExecContext *ctx, Datum value)
{
    CypherWritten *w;
    WrittenKey  key;
    WrittenEntry *e;
    MemoryContext old;
    int64       id;
    char        kind;
    bool        found;

    kind = binding_entity(value, &id);
    if (kind == 0)
        return;
    w = written_set(ctx);
    key = written_key(kind, id);
    e = hash_search(w->map, &key, HASH_ENTER, &found);
    old = MemoryContextSwitchTo(w->mcxt);
    if (found && DatumGetPointer(e->value) != NULL)
        pfree(DatumGetPointer(e->value));
    e->value = datumCopy(value, false, -1);
    e->stale = false;
    if (w->journal_n == w->journal_cap)
    {
        w->journal_cap = w->journal_cap > 0 ? w->journal_cap * 2 : 64;
        w->journal = w->journal == NULL ?
            palloc(sizeof(WrittenKey) * w->journal_cap) :
            repalloc(w->journal, sizeof(WrittenKey) * w->journal_cap);
    }
    w->journal[w->journal_n++] = key;
    MemoryContextSwitchTo(old);
}

/*
 * The nodes ('n') or relationships ('e') with these ids, as the store holds
 * them now under the statement's scope, published -- each one that differs
 * from what the set holds for it.  Read with a new command id, so the
 * statement's own writes are seen, a procedure's among them.  An id the
 * read does not find (deleted, or hidden) publishes nothing.
 */
static void
written_reread(CypherExecContext *ctx, char kind, const int64 *ids, int n)
{
    StringInfoData sql;
    Oid         argtypes[1] = {INT8ARRAYOID};
    Datum       args[1];
    Datum      *elems;
    uint64      r;
    int         ret;
    int         i;

    if (n <= 0)
        return;
    elems = palloc(sizeof(Datum) * n);
    for (i = 0; i < n; i++)
        elems[i] = Int64GetDatum(ids[i]);
    args[0] = PointerGetDatum(construct_array(elems, n, INT8OID, sizeof(int64),
                                              FLOAT8PASSBYVAL, TYPALIGN_DOUBLE));
    initStringInfo(&sql);
    if (kind == 'n')
    {
        appendStringInfoString(&sql,
                               "SELECT node_id, array_to_string(node_labels, ','), properties "
                               "FROM pdb_nodes WHERE node_id = ANY ($1)");
        cypher_scope_clause(&sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
    }
    else
    {
        appendStringInfoString(&sql,
                               "SELECT edge_id, from_node, to_node, edge_type, properties "
                               "FROM pdb_edges WHERE edge_id = ANY ($1)");
        cypher_scope_clause(&sql, "pdb_edges", PDB_SCOPE_EDGE, ctx);
    }
    ret = SPI_execute_with_args(sql.data, 1, argtypes, args, NULL, false, 0);
    pfree(sql.data);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "reading written entities again failed: %d", ret);
    for (r = 0; r < SPI_processed; r++)
    {
        HeapTuple   tup = SPI_tuptable->vals[r];
        TupleDesc   desc = SPI_tuptable->tupdesc;
        bool        isnull;
        bool        props_null;
        int64       id = DatumGetInt64(SPI_getbinval(tup, desc, 1, &isnull));
        Datum       value;

        if (kind == 'n')
        {
            char       *labels = SPI_getvalue(tup, desc, 2);
            Datum       props = SPI_getbinval(tup, desc, 3, &props_null);

            value = cypher_build_node_jsonb(id, labels ? labels : "", props, props_null);
        }
        else
        {
            int64       from = DatumGetInt64(SPI_getbinval(tup, desc, 2, &isnull));
            int64       to = DatumGetInt64(SPI_getbinval(tup, desc, 3, &isnull));
            char       *type = SPI_getvalue(tup, desc, 4);
            Datum       props = SPI_getbinval(tup, desc, 5, &props_null);

            value = cypher_build_edge_jsonb(id, from, to, type ? type : "", props, props_null);
        }
        if (ctx->written != NULL)
        {
            WrittenKey  key = written_key(kind, id);
            WrittenEntry *e = hash_search(ctx->written->map, &key, HASH_FIND, NULL);

            if (e != NULL && !e->stale &&
                compareJsonbContainers(&DatumGetJsonbP(e->value)->root,
                                       &DatumGetJsonbP(value)->root) == 0)
                continue;
        }
        cypher_written_publish(ctx, value);
    }
    SPI_freetuptable(SPI_tuptable);
    pfree(elems);
}

/* The value last published for an entity, read again first when it is
 * stale; 0 when there is none (or a stale one is no longer found). */
static Datum
written_current(CypherExecContext *ctx, char kind, int64 id)
{
    WrittenKey  key = written_key(kind, id);
    WrittenEntry *e = hash_search(ctx->written->map, &key, HASH_FIND, NULL);

    if (e == NULL)
        return (Datum) 0;
    if (e->stale)
    {
        written_reread(ctx, kind, &id, 1);
        e = hash_search(ctx->written->map, &key, HASH_FIND, NULL);
        if (e != NULL && e->stale)
        {
            if (DatumGetPointer(e->value) != NULL)
                pfree(DatumGetPointer(e->value));
            (void) hash_search(ctx->written->map, &key, HASH_REMOVE, NULL);
            e = NULL;
        }
        if (e == NULL)
            return (Datum) 0;
    }
    return e->value;
}

/* The entity a JSONB object names, as binding_entity reads a value: 'n'
 * (it holds _labels), 'e' (_type and _start), or 0. */
static char
container_entity(JsonbContainer *c, int64 *id)
{
    JsonbValue  v;

    if (!JsonContainerIsObject(c) ||
        getKeyJsonValueFromContainer(c, PDB_KEY_SYS_ID, strlen(PDB_KEY_SYS_ID), &v) == NULL ||
        v.type != jbvNumeric)
        return 0;
    *id = DatumGetInt64(DirectFunctionCall1(numeric_int8,
                                            NumericGetDatum(v.val.numeric)));
    if (getKeyJsonValueFromContainer(c, PDB_KEY_SYS_LABELS,
                                     strlen(PDB_KEY_SYS_LABELS), &v) != NULL)
        return 'n';
    if (getKeyJsonValueFromContainer(c, PDB_KEY_SYS_TYPE,
                                     strlen(PDB_KEY_SYS_TYPE), &v) != NULL &&
        getKeyJsonValueFromContainer(c, PDB_KEY_SYS_START,
                                     strlen(PDB_KEY_SYS_START), &v) != NULL)
        return 'e';
    return 0;
}

/*
 * The value under `c` with each entity it holds replaced by the value last
 * published for it, in the current memory context; NULL when nothing under
 * it changes.  An entity stops the descent: its properties hold no entity.
 * A list or a map is rebuilt around the elements that changed.
 */
static Jsonb *
written_subst(CypherExecContext *ctx, JsonbContainer *c)
{
    JsonbIterator *it;
    JsonbIteratorToken tok;
    JsonbValue  v;
    JsonbValue *keys;
    JsonbValue *vals;
    JsonbParseState *st = NULL;
    JsonbValue *res;
    int         size;
    int         nk = 0;
    int         nv = 0;
    int         i;
    bool        is_object;
    bool        changed = false;
    int64       id;
    char        kind;

    check_stack_depth();
    if (JsonContainerIsScalar(c))
        return NULL;
    kind = container_entity(c, &id);
    if (kind != 0)
    {
        Datum       cur = written_current(ctx, kind, id);
        Jsonb      *cj;
        Jsonb      *copy;

        if (DatumGetPointer(cur) == NULL)
            return NULL;
        cj = DatumGetJsonbP(cur);
        if (compareJsonbContainers(&cj->root, c) == 0)
            return NULL;
        copy = (Jsonb *) palloc(VARSIZE(cj));
        memcpy(copy, cj, VARSIZE(cj));
        return copy;
    }

    is_object = JsonContainerIsObject(c);
    size = JsonContainerSize(c);
    if (size == 0)
        return NULL;
    keys = is_object ? palloc(sizeof(JsonbValue) * size) : NULL;
    vals = palloc(sizeof(JsonbValue) * size);
    it = JsonbIteratorInit(c);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (tok == WJB_KEY && nk < size)
            keys[nk++] = v;
        else if ((tok == WJB_VALUE || tok == WJB_ELEM) && nv < size)
        {
            if (v.type == jbvBinary)
            {
                Jsonb      *fresh = written_subst(ctx, v.val.binary.data);

                if (fresh != NULL)
                {
                    v.val.binary.data = &fresh->root;
                    v.val.binary.len = VARSIZE(fresh) - VARHDRSZ;
                    changed = true;
                }
            }
            vals[nv++] = v;
        }
    }
    if (!changed)
    {
        if (keys != NULL)
            pfree(keys);
        pfree(vals);
        return NULL;
    }
    (void) pushJsonbValue(&st, is_object ? WJB_BEGIN_OBJECT : WJB_BEGIN_ARRAY, NULL);
    for (i = 0; i < nv; i++)
    {
        if (is_object)
        {
            (void) pushJsonbValue(&st, WJB_KEY, &keys[i]);
            (void) pushJsonbValue(&st, WJB_VALUE, &vals[i]);
        }
        else
            (void) pushJsonbValue(&st, WJB_ELEM, &vals[i]);
    }
    res = pushJsonbValue(&st, is_object ? WJB_END_OBJECT : WJB_END_ARRAY, NULL);
    return JsonbValueToJsonb(res);
}

/* Each node and relationship `row` holds takes the value last published for
 * it (cypher_exec.h). */
bool
cypher_row_refresh_written(CypherExecContext *ctx, CypherExecRow *row)
{
    bool        copied = false;
    int         k;

    if (row == NULL || !written_any(ctx))
        return false;
    for (k = 0; k < row->slot_count; k++)
    {
        Jsonb      *fresh;

        if (row->nulls[k] || DatumGetPointer(row->values[k]) == NULL)
            continue;
        fresh = written_subst(ctx, &DatumGetJsonbP(row->values[k])->root);
        if (fresh == NULL)
            continue;
        if (!copied)
        {
            *row = cypher_row_copy(row);
            copied = true;
        }
        row->values[k] = JsonbPGetDatum(fresh);
    }
    return copied;
}

/* cypher_row_refresh_written for every row of `rs`. */
void
cypher_rs_refresh_written(CypherExecContext *ctx, CypherResultSet *rs)
{
    int         r;

    if (rs == NULL || !written_any(ctx))
        return;
    for (r = 0; r < rs->row_count; r++)
    {
        CHECK_FOR_INTERRUPTS();
        (void) cypher_row_refresh_written(ctx, &rs->rows[r]);
    }
}

/* The node and relationship ids a row holds, collected for a read. */
typedef struct HeldIds
{
    int64      *ids[2];         /* [0] nodes, [1] relationships */
    int         n[2];
    int         cap[2];
} HeldIds;

static void
held_collect(HeldIds *h, JsonbContainer *c)
{
    JsonbIterator *it;
    JsonbIteratorToken tok;
    JsonbValue  v;
    int64       id;
    char        kind;

    check_stack_depth();
    if (JsonContainerIsScalar(c))
        return;
    kind = container_entity(c, &id);
    if (kind != 0)
    {
        int         w = kind == 'n' ? 0 : 1;

        if (h->n[w] == h->cap[w])
        {
            h->cap[w] = h->cap[w] > 0 ? h->cap[w] * 2 : 8;
            h->ids[w] = h->ids[w] == NULL ? palloc(sizeof(int64) * h->cap[w]) :
                repalloc(h->ids[w], sizeof(int64) * h->cap[w]);
        }
        h->ids[w][h->n[w]++] = id;
        return;
    }
    it = JsonbIteratorInit(c);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        if ((tok == WJB_VALUE || tok == WJB_ELEM) && v.type == jbvBinary)
            held_collect(h, v.val.binary.data);
}

/* After a write the engine cannot see: what `row` holds read again and
 * published, and the row refreshed (cypher_exec.h). */
void
cypher_row_reread_held(CypherExecContext *ctx, CypherExecRow *row)
{
    HeldIds     h;
    int         k;

    written_stale_all(ctx->written);
    memset(&h, 0, sizeof(h));
    for (k = 0; k < row->slot_count; k++)
        if (!row->nulls[k] && DatumGetPointer(row->values[k]) != NULL)
            held_collect(&h, &DatumGetJsonbP(row->values[k])->root);
    for (k = 0; k < 2; k++)
    {
        written_reread(ctx, k == 0 ? 'n' : 'e', h.ids[k], h.n[k]);
        if (h.ids[k] != NULL)
            pfree(h.ids[k]);
    }
    (void) cypher_row_refresh_written(ctx, row);
}

static CypherResultSet *
exec_foreach(CypherPlanForeach *pf, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    int i, slot_count;
    MemoryContext iter_ctx;
    MemoryContext old_ctx;

    /* Execute child to get input rows */
    if (pf->base.child)
        child_rs = cypher_exec_plan(pf->base.child, ctx);
    else if (ctx->foreach_feed_rs != NULL)
        child_rs = ctx->foreach_feed_rs;
    else
    {
        CypherExecRow empty;
        child_rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(child_rs);
        cypher_row_init(&empty, ctx->vars->count);
        cypher_rs_add_row(child_rs, &empty);
    }

    if (child_rs == NULL)
        return NULL;

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    slot_count = ctx->vars->count;

    /*
     * Create a per-iteration memory context for FOREACH work rows.
     * Work rows and inner plan results are discarded after each element,
     * so this context is reset each iteration to prevent O(N*M) accumulation.
     */
    iter_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                     "CypherForeachIter",
                                     ALLOCSET_DEFAULT_SIZES);

    for (i = 0; i < child_rs->row_count; i++)
    {
        Datum list_datum;
        Jsonb *list_jb;
        JsonbIterator *it;
        JsonbValue v;
        JsonbIteratorToken r;
        /* The outer row as the body leaves it: the input row, refreshed
         * from what the statement wrote before it is read, then after each
         * body (cypher_row_refresh_written); the next iteration starts from
         * it and the rows after the FOREACH read it. */
        CypherExecRow cur;

        CHECK_FOR_INTERRUPTS();

        (void) cypher_row_refresh_written(ctx, &child_rs->rows[i]);
        cur = child_rs->rows[i];

        list_datum = cypher_eval_expr(pf->list_expr->ast_expr,
                                      &child_rs->rows[i], ctx);

        if (DatumGetPointer(list_datum) == NULL ||
            cypher_jsonb_is_null_value(list_datum))
            goto pass_through;

        list_jb = DatumGetJsonbP(list_datum);
        if (!JsonContainerIsArray(&list_jb->root))
            goto pass_through;

        it = JsonbIteratorInit(&list_jb->root);
        while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            if (r == WJB_ELEM)
            {
                CypherExecRow work_row;
                CypherResultSet *feed_rs;
                Datum elem_datum;
                int j;

                /*
                 * Switch to per-iteration context for work row allocations.
                 * These are discarded after inner plan execution completes.
                 */
                old_ctx = MemoryContextSwitchTo(iter_ctx);

                elem_datum = JsonbPGetDatum(JsonbValueToJsonb(&v));

                /*
                 * Create a working row with the FOREACH variable bound.
                 * The input row is copied so inner writes see the full context.
                 */
                work_row = cypher_row_copy(&cur);
                row_ensure_slots(&work_row, slot_count);

                if (pf->var_slot >= 0 && pf->var_slot < slot_count)
                {
                    work_row.values[pf->var_slot] = elem_datum;
                    work_row.nulls[pf->var_slot] = false;
                }

                /*
                 * Set up a feed result set containing the work row.
                 * Inner plans will get this row as their child input
                 * when they have a non-NULL child plan node.
                 */
                /* In the iteration's memory, not the frame's: a
                 * reader left holding it after a caught error never
                 * holds a dead local. */
                feed_rs = palloc(sizeof(CypherResultSet));
                cypher_rs_init(feed_rs);
                cypher_rs_add_row(feed_rs, &work_row);

                MemoryContextSwitchTo(old_ctx);

                /* Execute each update plan with this row as context */
                for (j = 0; j < pf->update_count; j++)
                {
                    CypherPlanNode *update_plan = pf->update_plans[j];
                    CypherResultSet *saved_feed;

                    if (update_plan == NULL)
                        continue;

                    /*
                     * Set the static feed result set so that inner plans
                     * (which have NULL child) will pick up the working row
                     * via the ctx->foreach_feed_rs fallback in exec_produce_results
                     * and exec_create_node/etc's NULL child handling.
                     */
                    saved_feed = ctx->foreach_feed_rs;
                    ctx->foreach_feed_rs = feed_rs;

                    (void) cypher_exec_plan(update_plan, ctx);

                    ctx->foreach_feed_rs = saved_feed;

                    /* What the body wrote, in the outer row: each entity
                     * it holds takes the body's writes. */
                    (void) cypher_row_refresh_written(ctx, &cur);
                }

                /* Reset per-iteration context to free work row memory */
                MemoryContextReset(iter_ctx);
            }
        }

pass_through:
        /* FOREACH passes its rows on as its body left them */
        cypher_rs_add_row(rs, &cur);
    }

    MemoryContextDelete(iter_ctx);

    /* The body's flush. */
    cypher_scope_check_written(ctx);

    return rs;
}

/* ============================================================================
 * CALL {} Subquery Executor
 * ============================================================================ */

/* try_count_call_pushdown: `CALL proc(args) YIELD ... RETURN count(*)`
 * -- and count(yield) for the non-null count of one yielded column -- is
 * the procedure's row count.  The CALL and Aggregate operators build a
 * Cypher row per yielded tuple only to count them, which dominates the
 * query when the
 * procedure yields a row per node (PageRank over a large graph).
 * This runs `SELECT count(*), count(sub."col") ... FROM (SELECT * FROM
 * proc(args)) sub` through SPI and emits the one row.  Admits only a
 * keyless aggregate directly over a standalone builtin CALL (no rows
 * feeding it, no Filter between, no user procedure) whose aggregates are
 * all count(*) or count(<yield>).  NULL = not served; the unknown-
 * procedure error stays exec_call's. */
CypherResultSet *
try_count_call_pushdown(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
    CypherPlanCall *call;
    CypherResultSet *rs;
    StringInfoData sql;
    CypherExecRow empty, out_row;
    char       *fn_sql;
    int slot_count, var_count, total_out;
    int i, j, ret;
    CallArgSlot *arg_slots;     /* per argument: the array types it may bind as */
    CallArgs    args = {0};

    if (!plexaridb_count_store_paths)
        return NULL;
    if (agg == NULL || agg->group_count != 0 || agg->agg_count < 1 ||
        agg->base.child == NULL || agg->base.child->tag != CYP_PLAN_CALL)
        return NULL;
    call = (CypherPlanCall *) agg->base.child;
    if (call->base.child != NULL || call->is_user_procedure ||
        call->procedure_name == NULL)
        return NULL;
    /* The meta procedures (labels, relationshipTypes, ...) take the
     * jsonb_build_object path in exec_call; leave them to it. */
    if (strncmp(call->procedure_name, "db.", 3) == 0 ||
        strncmp(call->procedure_name, "db_", 3) == 0 ||
        strncmp(call->procedure_name, "dbms", 4) == 0)
        return NULL;
    for (j = 0; j < agg->agg_count; j++)
    {
        CypherAstNode *ast = agg->agg_items[j].expr
            ? agg->agg_items[j].expr->ast_expr : NULL;
        CypherAstFuncCall *fc;

        if (ast == NULL || ast->tag != CYP_AST_FUNC_CALL)
            return NULL;
        fc = (CypherAstFuncCall *) ast;
        if (pg_strcasecmp(fc->func_name, "count") != 0 || fc->distinct)
            return NULL;
        /* count(*) parses as count with the one identifier "*", or no
         * argument at all (the agg executor's is_count_star). */
        if (fc->args.count == 0)
            continue;
        if (fc->args.count != 1 || fc->args.items[0] == NULL ||
            fc->args.items[0]->tag != CYP_AST_IDENT)
            return NULL;
        {
            const char *vn = ((CypherAstIdent *) fc->args.items[0])->name;
            bool yielded = false;

            if (strcmp(vn, "*") == 0)
                continue;   /* count(*) */
            for (i = 0; i < call->yield_count; i++)
                if (call->yield_items[i] != NULL &&
                    strcmp(call->yield_items[i], vn) == 0)
                    yielded = true;
            if (!yielded)
                return NULL;
        }
    }
    /* In a restricted session the CALL runs only what the scope admits,
     * and through exec_call alone. */
    if (pdb_session_restricted())
        return NULL;
    /* The procedure must exist, or exec_call raises ProcedureNotFound. */
    fn_sql = call_function_sql(call->procedure_name, call_shown_name(call), true, NULL, NULL,
                               NULL, 0, call->arg_count, &arg_slots);
    if (fn_sql == NULL)
        return NULL;
    slot_count = ctx->vars->count;
    initStringInfo(&sql);
    appendStringInfoString(&sql, "SELECT ");
    for (j = 0; j < agg->agg_count; j++)
    {
        CypherAstFuncCall *fc = (CypherAstFuncCall *)
            agg->agg_items[j].expr->ast_expr;

        if (j > 0)
            appendStringInfoString(&sql, ", ");
        if (fc->args.count == 0 ||
            strcmp(((CypherAstIdent *) fc->args.items[0])->name, "*") == 0)
            appendStringInfoString(&sql, "count(*)");
        else
            appendStringInfo(&sql, "count(sub.%s)",
                             quote_identifier(((CypherAstIdent *) fc->args.items[0])->name));
    }
    appendStringInfo(&sql, " FROM (SELECT * FROM %s(", fn_sql);
    cypher_row_init(&empty, slot_count);
    for (i = 0; i < call->arg_count; i++)
    {
        Datum arg_val;

        if (i > 0)
            appendStringInfoString(&sql, ", ");
        arg_val = cypher_eval_expr(call->arg_exprs[i]->ast_expr, &empty, ctx);
        call_append_arg(&sql, &args, call, i + 1, &arg_slots[i], arg_val);
    }
    appendStringInfoString(&sql, ")) sub");
    if (plexaridb_log_expand_sql)
        elog(LOG, "pdb_agg_sql[call_count_pushdown]: %s", sql.data);
    ret = args.n == 0 ? SPI_execute(sql.data, true, 0)
        : SPI_execute_with_args(sql.data, args.n, args.types, args.values, args.nulls, true, 0);
    pfree(sql.data);
    if (ret != SPI_OK_SELECT || SPI_tuptable == NULL || SPI_processed != 1)
        return NULL;

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    var_count = ctx->vars->count;
    total_out = agg->group_count + agg->agg_count;
    cypher_row_init(&out_row, var_count + total_out);
    out_row.agg_output_base = var_count;
    out_row.agg_output_count = total_out;
    for (j = 0; j < agg->agg_count; j++)
    {
        bool  isnull;
        int64 cnt = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                                SPI_tuptable->tupdesc, j + 1, &isnull));
        int   target_slot = var_count + j;

        out_row.values[target_slot] = cypher_make_jsonb_int(isnull ? 0 : cnt);
        out_row.nulls[target_slot] = false;
        if (agg->agg_items[j].alias)
        {
            int as = cypher_var_table_lookup(ctx->vars, agg->agg_items[j].alias);

            if (as >= 0 && as < var_count)
            {
                out_row.values[as] = out_row.values[target_slot];
                out_row.nulls[as] = false;
            }
        }
    }
    cypher_rs_add_row(rs, &out_row);
    graph_store_record_count_store();
    return rs;
}

/* Take one occurrence of each of `gone` out of ids[0..*count), keeping
 * the order of the rest. */
static void
deleted_ids_remove(int64 *ids, int *count, const int64 *gone, int ngone)
{
    int64      *sorted;
    bool       *used;
    int         i;
    int         kept = 0;

    if (ngone <= 0 || *count <= 0)
        return;
    sorted = palloc(sizeof(int64) * ngone);
    memcpy(sorted, gone, sizeof(int64) * ngone);
    qsort(sorted, ngone, sizeof(int64), cypher_deleted_set_int64_cmp);
    used = palloc0(sizeof(bool) * ngone);
    for (i = 0; i < *count; i++)
    {
        int64       x = ids[i];
        int         lo = 0;
        int         hi = ngone;

        while (lo < hi)
        {
            int         mid = lo + (hi - lo) / 2;

            if (sorted[mid] < x)
                lo = mid + 1;
            else
                hi = mid;
        }
        while (lo < ngone && sorted[lo] == x && used[lo])
            lo++;
        if (lo < ngone && sorted[lo] == x)
        {
            used[lo] = true;
            continue;
        }
        ids[kept++] = x;
    }
    *count = kept;
    pfree(sorted);
    pfree(used);
}

void
cypher_deleted_set_rollback(CypherDeletedSet *ds, CypherDeletedMark m)
{
    deleted_ids_remove(ds->node_ids, &ds->node_count,
                       ds->node_log.ids + m.node_log,
                       ds->node_log.count - m.node_log);
    deleted_ids_remove(ds->edge_ids, &ds->edge_count,
                       ds->edge_log.ids + m.edge_log,
                       ds->edge_log.count - m.edge_log);
    ds->node_log.count = m.node_log;
    ds->edge_log.count = m.edge_log;
    if (ds->open > 0 && --ds->open == 0)
    {
        ds->node_log.count = 0;
        ds->edge_log.count = 0;
    }
}

/* Save what running a plan changes (cypher_exec.h). */
void
cypher_exec_save(CypherExecContext *ctx, CypherExecSaved *s)
{
    s->vars = ctx->vars;
    s->foreach_feed_rs = ctx->foreach_feed_rs;
    s->profile_current = ctx->profile_current;
    s->graph_id = ctx->graph_id;
    s->counters = ctx->counters;
    s->deleted = cypher_deleted_set_begin(&ctx->deleted);
    s->agg_override_node = ctx->agg_override_node;
    s->agg_override_result = ctx->agg_override_result;
    s->agg_override_nodes = ctx->agg_override_nodes;
    s->agg_override_results = ctx->agg_override_results;
    s->agg_override_count = ctx->agg_override_count;
    s->pending_skip_expr = ctx->pending_skip_expr;
    s->precomputed_skip = ctx->precomputed_skip;
    s->has_precomputed_skip = ctx->has_precomputed_skip;
    s->pending_limit_expr = ctx->pending_limit_expr;
    s->precomputed_limit = ctx->precomputed_limit;
    s->has_precomputed_limit = ctx->has_precomputed_limit;
    s->edge_quant_applied_child = ctx->edge_quant_applied_child;
    s->count_dst_vexp = ctx->count_dst_vexp;
    s->count_dst_set = ctx->count_dst_set;
    s->plan_depth = ctx->plan_depth;
    s->acl_filtered_count = ctx->acl_filtered_count;
    s->acl_audit_top = ctx->acl_audit_top;
    s->written_node_count = ctx->written_node_count;
    s->written_edge_count = ctx->written_edge_count;
    s->created_edge_count = ctx->created_edge_count;
    s->visibility = ctx->visibility;
    s->visibility_tried = ctx->visibility_tried;
    s->scope_exempt_node = ctx->scope_exempt_node;
    s->scope_exempt_edge = ctx->scope_exempt_edge;
    s->window_row_number = ctx->window_row_number;
    s->window_rank = ctx->window_rank;
    s->window_dense_rank = ctx->window_dense_rank;
    s->window_active = ctx->window_active;
    s->error_stack_depth = ctx->error_stack_depth;
    s->check_deleted_access = ctx->check_deleted_access;
    s->expand_stub_child = ctx->expand_stub_child;
    s->expand_stub_self = ctx->expand_stub_self;
    s->expand_stub_ran = ctx->expand_stub_ran;
    s->lent_node = ctx->lent_node;
    s->lent_rs = ctx->lent_rs;
    s->anchor_batch = ctx->anchor_batch;
    s->merge_fold_top = ctx->merge_fold_top;
    s->merge_folded_node = ctx->merge_folded_node;
    s->merge_folded_rows = ctx->merge_folded_rows;
    s->merge_folded_nrows = ctx->merge_folded_nrows;
    s->written_mark = written_mark(ctx->written);
    s->window_ctx = cypher_get_window_context();
    s->func_ctx = cypher_get_current_func_context();
}

/* After a caught error: the state the plan's normal exit would have
 * left, and the deleted ids its rolled-back work added taken out. */
void
cypher_exec_restore(CypherExecContext *ctx, const CypherExecSaved *s)
{
    ctx->vars = s->vars;
    ctx->foreach_feed_rs = s->foreach_feed_rs;
    ctx->profile_current = s->profile_current;
    ctx->graph_id = s->graph_id;
    ctx->counters = s->counters;
    cypher_deleted_set_rollback(&ctx->deleted, s->deleted);
    ctx->agg_override_node = s->agg_override_node;
    ctx->agg_override_result = s->agg_override_result;
    ctx->agg_override_nodes = s->agg_override_nodes;
    ctx->agg_override_results = s->agg_override_results;
    ctx->agg_override_count = s->agg_override_count;
    ctx->pending_skip_expr = s->pending_skip_expr;
    ctx->precomputed_skip = s->precomputed_skip;
    ctx->has_precomputed_skip = s->has_precomputed_skip;
    ctx->pending_limit_expr = s->pending_limit_expr;
    ctx->precomputed_limit = s->precomputed_limit;
    ctx->has_precomputed_limit = s->has_precomputed_limit;
    ctx->edge_quant_applied_child = s->edge_quant_applied_child;
    ctx->count_dst_vexp = s->count_dst_vexp;
    ctx->count_dst_set = s->count_dst_set;
    ctx->plan_depth = s->plan_depth;
    ctx->acl_filtered_count = s->acl_filtered_count;
    ctx->acl_audit_top = s->acl_audit_top;
    /* A rolled-back batch's writes are gone, and so are their ids. */
    ctx->written_node_count = s->written_node_count;
    ctx->written_edge_count = s->written_edge_count;
    ctx->created_edge_count = s->created_edge_count;
    /* An object built inside the part that failed took its table lock
     * there, and the lock went with it: back to the one held before. */
    ctx->visibility = s->visibility;
    ctx->visibility_tried = s->visibility_tried;
    ctx->scope_exempt_node = s->scope_exempt_node;
    ctx->scope_exempt_edge = s->scope_exempt_edge;
    ctx->window_row_number = s->window_row_number;
    ctx->window_rank = s->window_rank;
    ctx->window_dense_rank = s->window_dense_rank;
    ctx->window_active = s->window_active;
    ctx->error_stack_depth = s->error_stack_depth;
    ctx->check_deleted_access = s->check_deleted_access;
    ctx->expand_stub_child = s->expand_stub_child;
    ctx->expand_stub_self = s->expand_stub_self;
    ctx->expand_stub_ran = s->expand_stub_ran;
    ctx->lent_node = s->lent_node;
    ctx->lent_rs = s->lent_rs;
    ctx->anchor_batch = s->anchor_batch;
    ctx->merge_fold_top = s->merge_fold_top;
    ctx->merge_folded_node = s->merge_folded_node;
    ctx->merge_folded_rows = s->merge_folded_rows;
    ctx->merge_folded_nrows = s->merge_folded_nrows;
    /* What a rolled-back batch published is read again before use. */
    written_rollback(ctx->written, s->written_mark);
    cypher_set_window_context(s->window_ctx);
    cypher_set_current_func_context(s->func_ctx);
}

/* The saved work completed: its deleted ids stay. */
void
cypher_exec_keep(CypherExecContext *ctx, const CypherExecSaved *s)
{
    cypher_deleted_set_keep(&ctx->deleted, s->deleted);
}

/* The outer row with the subquery's variables null: an OPTIONAL CALL
 * that found nothing, and a row whose IN TRANSACTIONS batch failed or
 * never ran. */
static void
call_add_outer_row(CypherResultSet *rs, CypherExecRow *outer, int outer_slot_count)
{
    CypherExecRow row;
    int         k;

    cypher_row_init(&row, outer_slot_count);
    for (k = 0; k < outer->slot_count && k < outer_slot_count; k++)
    {
        if (!outer->nulls[k])
        {
            row.values[k] = outer->values[k];
            row.nulls[k] = false;
        }
    }
    cypher_rs_add_row(rs, &row);
}

/* Rows [from, to) of the CALL's input, each with the subquery's
 * variables null.  Not inlined: its loop must not live in the frame of
 * exec_call_subquery's setjmp. */
pg_noinline static void
call_add_outer_rows(CypherResultSet *rs, CypherResultSet *input, int from,
                    int to, int outer_slot_count)
{
    int         r;

    for (r = from; r < to; r++)
        call_add_outer_row(rs, &input->rows[r], outer_slot_count);
}

/*
 * REPORT STATUS AS s: the map Neo4j binds per row -- started, committed,
 * transactionId (one per batch, null for a batch that never started) and
 * errorMessage (null unless the batch failed).
 */
pg_noinline static Datum
call_status_map(bool started, bool committed, const char *txid, const char *error)
{
    JsonbParseState *jstate = NULL;
    JsonbValue  kv;
    JsonbValue *res;

    pushJsonbValue(&jstate, WJB_BEGIN_OBJECT, NULL);
#define CALL_STATUS_KEY(k) \
    do { kv.type = jbvString; kv.val.string.val = (char *) (k); \
         kv.val.string.len = strlen(k); pushJsonbValue(&jstate, WJB_KEY, &kv); } while (0)
    CALL_STATUS_KEY("started");
    kv.type = jbvBool;
    kv.val.boolean = started;
    pushJsonbValue(&jstate, WJB_VALUE, &kv);
    CALL_STATUS_KEY("committed");
    kv.type = jbvBool;
    kv.val.boolean = committed;
    pushJsonbValue(&jstate, WJB_VALUE, &kv);
    CALL_STATUS_KEY("transactionId");
    if (txid != NULL)
    {
        kv.type = jbvString;
        kv.val.string.val = (char *) txid;
        kv.val.string.len = strlen(txid);
    }
    else
        kv.type = jbvNull;
    pushJsonbValue(&jstate, WJB_VALUE, &kv);
    CALL_STATUS_KEY("errorMessage");
    if (error != NULL)
    {
        kv.type = jbvString;
        kv.val.string.val = (char *) error;
        kv.val.string.len = strlen(error);
    }
    else
        kv.type = jbvNull;
    pushJsonbValue(&jstate, WJB_VALUE, &kv);
#undef CALL_STATUS_KEY
    res = pushJsonbValue(&jstate, WJB_END_OBJECT, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(res));
}

/* The status map into rows [from, to) of the CALL's output.  Not inlined:
 * its loop must not live in the frame of exec_call_subquery's setjmp. */
pg_noinline static void
call_set_status(CypherResultSet *rs, int from, int to, int slot, Datum status)
{
    int         r;

    if (slot < 0)
        return;
    for (r = from; r < to; r++)
        if (slot < rs->rows[r].slot_count)
        {
            rs->rows[r].values[slot] = status;
            rs->rows[r].nulls[slot] = false;
        }
}

/* A batch's transaction id: unique to this backend's batches. */
static char *
call_batch_txid(void)
{
    static uint64 batches = 0;

    return psprintf("pdb-transaction-%d-" UINT64_FORMAT, MyProcPid, ++batches);
}

static CypherResultSet *
exec_call_subquery(CypherPlanCallSubquery *csq, CypherExecContext *ctx)
{
    CypherResultSet *volatile child_rs = NULL;  /* read after a caught error */
    CypherResultSet *inner_rs;
    CypherResultSet *rs;
    CypherVarTable *saved_vars;
    int outer_slot_count;
    int i, j, k;

    /* Execute child plan (preceding clauses) */
    if (csq->base.child)
        child_rs = cypher_exec_plan(csq->base.child, ctx);

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    outer_slot_count = ctx->vars->count;

    /*
     * Execute inner plan with the inner var table, then map results
     * back to outer slots using return_aliases/return_slots.
     */
    saved_vars = ctx->vars;

    /* Use inner var table for inner plan execution */
    ctx->vars = &csq->inner_vars;

    if (child_rs != NULL && child_rs->row_count == 0)
    {
        /* Preceding clauses produced 0 rows — propagate empty result.
         * Without this check, nested CALL subqueries after WHERE false
         * would incorrectly execute their inner plan standalone.
         * Even OPTIONAL CALL produces no rows when preceding clauses are empty. */
        ctx->vars = saved_vars;
        return rs;
    }

    if (child_rs == NULL)
    {
        /* No preceding clauses — execute inner plan once standalone */
        inner_rs = cypher_exec_plan(csq->inner_plan, ctx);
        ctx->vars = saved_vars;
        /* The body's flush. */
        cypher_scope_check_written(ctx);

        /* A unit subquery runs for its effects: the one input row goes on,
         * whatever the body produced. */
        if (csq->unit)
        {
            CypherExecRow row;

            cypher_row_init(&row, outer_slot_count);
            cypher_rs_add_row(rs, &row);
            return rs;
        }

        if (inner_rs == NULL || inner_rs->row_count == 0)
        {
            if (csq->optional)
            {
                /* OPTIONAL CALL: emit one row with all RETURN slots null */
                CypherExecRow null_row;
                cypher_row_init(&null_row, outer_slot_count);
                cypher_rs_add_row(rs, &null_row);
            }
            return rs;
        }

        /*
         * Map inner results to outer slots.
         * When return_inner_slots[k] >= 0, the inner Project placed the
         * item at its var_table slot (e.g., correlated subquery with
         * existing variables). When < 0, the alias wasn't in the inner
         * var table, so the Project used positional index k.
         */
        for (j = 0; j < inner_rs->row_count; j++)
        {
            CypherExecRow mapped;
            cypher_row_init(&mapped, outer_slot_count);

            for (k = 0; k < csq->return_count; k++)
            {
                int outer_slot = csq->return_slots[k];
                int inner_slot = (csq->return_inner_slots[k] >= 0)
                    ? csq->return_inner_slots[k] : k;

                if (outer_slot >= 0 && outer_slot < outer_slot_count &&
                    inner_slot >= 0 && inner_slot < inner_rs->rows[j].slot_count)
                {
                    if (!inner_rs->rows[j].nulls[inner_slot])
                    {
                        mapped.values[outer_slot] = inner_rs->rows[j].values[inner_slot];
                        mapped.nulls[outer_slot] = false;
                    }
                }
            }
            cypher_rs_add_row(rs, &mapped);
        }
        return rs;
    }

    /* For each input row, execute inner plan and combine results.
     * In IN TRANSACTIONS mode, rows are grouped into batches and each
     * batch runs inside a subtransaction for error isolation. */
    {
        int batch_size = csq->in_transactions ? csq->batch_size : child_rs->row_count;
        int batch_start = 0;
        bool body_writes = !cypher_plan_reads_only(csq->inner_plan);
        bool stop_processing = false;
        int status_slot = csq->report_status ? csq->status_slot : -1;

        if (batch_size <= 0)
            batch_size = child_rs->row_count;  /* no batching */

        while (batch_start < child_rs->row_count && !stop_processing)
        {
            volatile int batch_end = batch_start + batch_size;
            MemoryContext before_subxact = CurrentMemoryContext;
            ResourceOwner before_owner = CurrentResourceOwner;
            /* What the batch's rows change, as the normal exit leaves it
             * (cypher_exec_save), and the rows emitted so far: a failed
             * batch restores both before it continues or re-throws. */
            CypherExecSaved batch_state;
            int         batch_rows = rs->row_count;
            char       *batch_txid = (status_slot >= 0) ? call_batch_txid() : NULL;

            if (batch_end > child_rs->row_count)
                batch_end = child_rs->row_count;

            /* Begin subtransaction for this batch (only in IN TRANSACTIONS mode) */
            if (csq->in_transactions)
            {
                BeginInternalSubTransaction(NULL);
                MemoryContextSwitchTo(before_subxact);
                /* The batch reads and writes on a snapshot of its own
                 * level: a write swaps the active snapshot, and the swap
                 * must not consume the statement's, which a rollback would
                 * then leave missing from the stack. */
                PushActiveSnapshot(GetTransactionSnapshot());
            }
            cypher_exec_save(ctx, &batch_state);

            PG_TRY();
            {
                for (i = batch_start; i < batch_end; i++)
                {
                    /* In the CALL's memory, not on the stack: a reader
                     * left holding the feed after an error never holds a
                     * dead local. */
                    CypherResultSet *feed_rs = palloc(sizeof(CypherResultSet));
                    CypherExecRow *orow;
                    CypherExecRow orow_buf;

                    CHECK_FOR_INTERRUPTS();

                    /* What the statement wrote, in the row the body
                     * imports from. */
                    (void) cypher_row_refresh_written(ctx, &child_rs->rows[i]);
                    cypher_rs_init(feed_rs);

                    if (csq->import_count > 0)
                    {
                        CypherExecRow import_row;
                        int inner_slot_count = csq->inner_vars.count;
                        if (inner_slot_count < 1) inner_slot_count = 1;
                        cypher_row_init(&import_row, inner_slot_count);

                        for (k = 0; k < csq->import_count; k++)
                        {
                            int o_slot = csq->import_outer_slots[k];
                            int i_slot = csq->import_inner_slots[k];

                            if (o_slot >= 0 && o_slot < child_rs->rows[i].slot_count &&
                                i_slot >= 0 && i_slot < inner_slot_count)
                            {
                                if (!child_rs->rows[i].nulls[o_slot])
                                {
                                    import_row.values[i_slot] =
                                        datumCopy(child_rs->rows[i].values[o_slot],
                                                  false, -1);
                                    import_row.nulls[i_slot] = false;
                                }
                            }
                        }
                        cypher_rs_add_row(feed_rs, &import_row);
                    }
                    else
                    {
                        /* Nothing imported: the body starts from one
                         * empty row in its own variable layout.  The
                         * outer row's slots mean other variables there
                         * (a leading OPTIONAL MATCH read them as its
                         * input row). */
                        CypherExecRow empty_row;
                        int inner_slot_count = csq->inner_vars.count;
                        if (inner_slot_count < 1) inner_slot_count = 1;
                        cypher_row_init(&empty_row, inner_slot_count);
                        cypher_rs_add_row(feed_rs, &empty_row);
                    }

                    ctx->foreach_feed_rs = feed_rs;
                    ctx->vars = &csq->inner_vars;
                    inner_rs = cypher_exec_plan(csq->inner_plan, ctx);
                    ctx->vars = saved_vars;
                    ctx->foreach_feed_rs = batch_state.foreach_feed_rs;

                    /* The outer row as the body left it: each node and
                     * relationship it holds, imported or not, takes what
                     * the body wrote (cypher_row_refresh_written). */
                    orow_buf = child_rs->rows[i];
                    orow = &orow_buf;
                    if (body_writes)
                        (void) cypher_row_refresh_written(ctx, orow);

                    /* A unit subquery runs for its effects: the outer row
                     * goes on once, whatever the body produced. */
                    if (csq->unit)
                        call_add_outer_row(rs, orow, outer_slot_count);
                    else if (inner_rs != NULL && inner_rs->row_count > 0)
                    {
                        for (j = 0; j < inner_rs->row_count; j++)
                        {
                            CypherExecRow combined;
                            cypher_row_init(&combined, outer_slot_count);

                            for (k = 0; k < orow->slot_count && k < outer_slot_count; k++)
                            {
                                if (!orow->nulls[k])
                                {
                                    combined.values[k] = orow->values[k];
                                    combined.nulls[k] = false;
                                }
                            }

                            for (k = 0; k < csq->return_count; k++)
                            {
                                int outer_slot = csq->return_slots[k];
                                int inner_slot = (csq->return_inner_slots[k] >= 0)
                                    ? csq->return_inner_slots[k] : k;

                                if (outer_slot >= 0 && outer_slot < outer_slot_count &&
                                    inner_slot >= 0 && inner_slot < inner_rs->rows[j].slot_count)
                                {
                                    if (!inner_rs->rows[j].nulls[inner_slot])
                                    {
                                        combined.values[outer_slot] = inner_rs->rows[j].values[inner_slot];
                                        combined.nulls[outer_slot] = false;
                                    }
                                }
                            }

                            cypher_rs_add_row(rs, &combined);
                        }
                    }
                    else if (csq->optional)
                        call_add_outer_row(rs, orow, outer_slot_count);
                }

                /* The batch's flush, inside its subtransaction: a refused
                 * write rolls the batch back, and its refusal is raised as
                 * itself under every ON ERROR mode. */
                cypher_scope_check_written(ctx);

                /* Commit subtransaction for this batch */
                if (csq->in_transactions)
                {
                    PopActiveSnapshot();
                    ReleaseCurrentSubTransaction();
                    MemoryContextSwitchTo(before_subxact);
                    CurrentResourceOwner = before_owner;
                    /* the clauses after the CALL see the batch's writes */
                    CommandCounterIncrement();
                    PopActiveSnapshot();
                    PushActiveSnapshot(GetTransactionSnapshot());
                }
                cypher_exec_keep(ctx, &batch_state);
                /* Every row the batch emitted: started and committed. */
                if (status_slot >= 0)
                    call_set_status(rs, batch_rows, rs->row_count, status_slot,
                                    call_status_map(true, true, batch_txid, NULL));
            }
            PG_CATCH();
            {
                /* Out of the error's memory, and out of the failed
                 * subtransaction's: the error copy and the restore must
                 * outlive the rollback, which frees that memory. */
                MemoryContextSwitchTo(before_subxact);

                if (csq->in_transactions)
                {
                    ErrorData  *edata;
                    int         pad_end;

                    edata = CopyErrorData();
                    FlushErrorState();

                    RollbackAndReleaseCurrentSubTransaction();
                    MemoryContextSwitchTo(before_subxact);
                    CurrentResourceOwner = before_owner;

                    /* The state the normal exit leaves: the frames the
                     * error unwound never reached their restores. */
                    cypher_exec_restore(ctx, &batch_state);

                    /* A privilege refusal or a cancel is never the batch's
                     * to skip, or to wrap: it surfaces as itself whatever
                     * ON ERROR says, and the server logs it. */
                    if (pdb_error_never_swallowed(edata->sqlerrcode))
                        ReThrowError(edata);

                    if (csq->on_error == CYP_ON_ERROR_FAIL)
                        ereport(ERROR,
                                (errcode(ERRCODE_TRANSACTION_ROLLBACK),
                                 errmsg("CALL IN TRANSACTIONS batch %d failed: %s",
                                        (batch_start / batch_size) + 1,
                                        edata->message ? edata->message : "unknown error")));
                    /* The batch is rolled back, so the rows it emitted go
                     * with it.  Each of its outer rows stays, with the
                     * subquery's variables null, as in Neo4j; under BREAK so
                     * does every row of the batches that will not run.
                     * REPORT STATUS: the failed batch's rows started and
                     * did not commit, with the error; the rows after a
                     * BREAK never started. */
                    rs->row_count = batch_rows;
                    pad_end = batch_end;
                    if (csq->on_error == CYP_ON_ERROR_BREAK)
                    {
                        stop_processing = true;
                        pad_end = child_rs->row_count;
                    }
                    call_add_outer_rows(rs, child_rs, batch_start, pad_end,
                                        outer_slot_count);
                    if (status_slot >= 0)
                    {
                        int failed_end = batch_rows + (batch_end - batch_start);

                        call_set_status(rs, batch_rows, failed_end, status_slot,
                                        call_status_map(true, false, batch_txid,
                                                        edata->message ? edata->message : "unknown error"));
                        call_set_status(rs, failed_end, rs->row_count, status_slot,
                                        call_status_map(false, false, NULL, NULL));
                    }
                    FreeErrorData(edata);
                }
                else
                {
                    cypher_exec_restore(ctx, &batch_state);
                    PG_RE_THROW();
                }
            }
            PG_END_TRY();

            batch_start = batch_end;
        }

    }

    ctx->vars = saved_vars;
    return rs;
}

/* ============================================================================
 * Schema DDL Executors
 * ============================================================================ */

/*
 * Helper: execute an SPI query and return the first column as a JSONB datum
 * in a single-row result set. Returns empty result set if no rows.
 */
static CypherResultSet *
exec_spi_to_jsonb_rs(const char *sql, bool read_only)
{
    CypherResultSet *rs;
    int ret;

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);

    ret = SPI_execute(sql, read_only, 1);
    if (ret < 0)
    {
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("SPI_execute failed: %d", ret)));
    }

    if (SPI_processed > 0 && SPI_tuptable)
    {
        CypherExecRow row;
        Datum val;
        bool isnull;

        val = SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 1, &isnull);

        row.slot_count = 1;
        row.values = palloc(sizeof(Datum));
        row.nulls = palloc(sizeof(bool));

        if (isnull)
        {
            row.values[0] = (Datum) 0;
            row.nulls[0] = true;
        }
        else
        {
            /* Copy the datum out of SPI context */
            row.values[0] = SPI_datumTransfer(val, false, -1);
            row.nulls[0] = false;
        }

        cypher_rs_add_row(rs, &row);
    }

    return rs;
}

/*
 * Execute CREATE CONSTRAINT: one row of pdb_declared_constraints, kept by its
 * name.  The table triggers enforce it on every writer (graph_constraints.c);
 * the entities that exist already are checked here, and a violation refuses
 * the constraint.
 */
static CypherResultSet *
exec_create_constraint(CypherPlanCreateConstraint *cc, CypherExecContext *ctx)
{
    StringInfoData sql;
    StringInfoData props;
    const char *entity = cc->is_edge ? "edge" : "node";
    const char *kind;
    bool        keyed;
    int         i, ret;

    /* The topology is a pdb_graph_am table served by the graph store,
     * which carries no B-tree: relationship uniqueness, which needs a
     * partial unique B-tree, has no form. */
    if (cc->is_edge &&
        (cc->kind == CYP_CONSTRAINT_UNIQUE ||
         cc->kind == CYP_CONSTRAINT_REL_UNIQUE ||
         cc->kind == CYP_CONSTRAINT_REL_UNIQUE_SOURCE ||
         cc->kind == CYP_CONSTRAINT_REL_UNIQUE_TARGET))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("relationship uniqueness constraints are not available on the store-backed topology"),
                 errdetail("A constraint on :%s would need a unique index over pdb_edges_topology, "
                           "which the graph store does not carry.",
                           cc->label),
                 errhint("Enforce the uniqueness in the application, or with MERGE.")));

    if (cc->kind == CYP_CONSTRAINT_NOT_NULL)
        kind = "NOT_NULL";
    else if (cc->kind == CYP_CONSTRAINT_TYPE_CHECK)
        kind = "TYPE";
    else if (cc->kind == CYP_CONSTRAINT_UNIQUE)
        kind = "UNIQUE";
    else if (cc->kind == CYP_CONSTRAINT_NODE_KEY)
        kind = "NODE_KEY";
    else
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("this constraint kind is not supported")));
    if (cc->property_count < 1)
        ereport(ERROR,
                (errcode(ERRCODE_SYNTAX_ERROR),
                 errmsg("a constraint names at least one property")));

    initStringInfo(&props);
    appendStringInfoString(&props, "ARRAY[");
    for (i = 0; i < cc->property_count; i++)
    {
        if (i > 0)
            appendStringInfoChar(&props, ',');
        appendStringInfoString(&props, quote_literal_cstr(cc->properties[i]));
    }
    appendStringInfoString(&props, "]::text[]");

    initStringInfo(&sql);

    /* As Neo4j: nothing to do when the name is in use, whatever it defines, or
     * the definition is, whatever it is called. */
    if (cc->if_not_exists)
    {
        const char *type_name = (cc->kind == CYP_CONSTRAINT_TYPE_CHECK && cc->type_name)
            ? quote_literal_cstr(cc->type_name) : "NULL::text";

        appendStringInfo(&sql,
            "SELECT jsonb_build_object('status', 'exists', 'constraint_name', constraint_name) "
            "FROM pdb_declared_constraints WHERE graph_id = %d AND (constraint_name = %s OR "
            "(entity = %s AND label = %s AND kind = %s AND properties = %s "
            "AND type_name IS NOT DISTINCT FROM %s)) LIMIT 1",
            ctx->graph_id,
            cc->constraint_name ? quote_literal_cstr(cc->constraint_name) : "NULL::text",
            quote_literal_cstr(entity), quote_literal_cstr(cc->label), quote_literal_cstr(kind),
            props.data, type_name);
        ret = SPI_execute(sql.data, true, 1);
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "CREATE CONSTRAINT: reading the constraints failed: %d", ret);
        if (SPI_processed > 0)
        {
            CypherResultSet *rs = exec_spi_to_jsonb_rs(sql.data, true);

            pfree(sql.data);
            pfree(props.data);
            return rs;
        }
        resetStringInfo(&sql);
    }

    /* Keys are built from the nodes as they stand, so no writer may run meanwhile,
     * and a snapshot from before this lock would miss what the last one wrote. */
    keyed = !cc->is_edge && (cc->kind == CYP_CONSTRAINT_UNIQUE ||
                             cc->kind == CYP_CONSTRAINT_NODE_KEY);
    if (keyed)
    {
        if (IsolationUsesXactSnapshot())
            ereport(ERROR,
                    (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                     errmsg("a uniqueness constraint is created at READ COMMITTED")));
        ret = SPI_execute("LOCK TABLE pdb_nodes IN SHARE MODE", false, 0);
        if (ret != SPI_OK_UTILITY)
            elog(ERROR, "CREATE CONSTRAINT: locking the nodes failed: %d", ret);
    }

    /* A relationship type gets its id before the constraint names it: the
     * trigger matches an edge's type by id, and a type first seen after the
     * constraint would otherwise be one the cached constraint never names. */
    if (cc->is_edge)
    {
        appendStringInfo(&sql, "SELECT pdb_edge_type_id(%s)",
                         quote_literal_cstr(cc->label));
        ret = SPI_execute(sql.data, false, 1);
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "CREATE CONSTRAINT: registering the relationship type failed: %d", ret);
        resetStringInfo(&sql);
    }

    /* The name given, or constraint_<8 hex> of the definition, as Neo4j
     * names an unnamed one. */
    appendStringInfo(&sql,
        "WITH def AS (SELECT COALESCE(%s, 'constraint_' || substr(md5(%s || ':' || %s || ':' "
        "  || %s || ':' || array_to_string(%s, ',') || ':' || COALESCE(%s, '')), 1, 8)) AS name), "
        "ins AS (INSERT INTO pdb_declared_constraints "
        "  (graph_id, constraint_name, entity, label, kind, properties, type_name) "
        "  SELECT %d, def.name, %s, %s, %s, %s, %s FROM def "
        "  ON CONFLICT (graph_id, constraint_name) DO NOTHING RETURNING constraint_name) "
        "SELECT def.name, (SELECT count(*) FROM ins) FROM def",
        cc->constraint_name ? quote_literal_cstr(cc->constraint_name) : "NULL::text",
        quote_literal_cstr(entity), quote_literal_cstr(cc->label), quote_literal_cstr(kind),
        props.data,
        cc->type_name ? quote_literal_cstr(cc->type_name) : "NULL::text",
        ctx->graph_id,
        quote_literal_cstr(entity), quote_literal_cstr(cc->label), quote_literal_cstr(kind),
        props.data,
        (cc->kind == CYP_CONSTRAINT_TYPE_CHECK && cc->type_name)
            ? quote_literal_cstr(cc->type_name) : "NULL::text");
    pdb_graph_constraint_creating = true;
    PG_TRY();
    {
        ret = SPI_execute(sql.data, false, 1);
    }
    PG_FINALLY();
    {
        pdb_graph_constraint_creating = false;
    }
    PG_END_TRY();
    if (ret != SPI_OK_SELECT || SPI_processed != 1)
        elog(ERROR, "CREATE CONSTRAINT: writing the constraint failed: %d", ret);
    {
        char   *name = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
        char   *inserted = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2);
        char   *name_copy = pstrdup(name);

        if (strcmp(inserted, "0") == 0)
            ereport(ERROR,
                    (errcode(ERRCODE_DUPLICATE_OBJECT),
                     errmsg("constraint \"%s\" already exists", name_copy)));
        CommandCounterIncrement();

        /* The entities that exist already: the same check the triggers
         * make, over the label's nodes or the type's edges.  The first
         * violation raises, and the constraint goes with the statement. */
        pdb_graph_constraints_check_existing(cc->is_edge, cc->label);

        if (keyed)
        {
            resetStringInfo(&sql);
            appendStringInfo(&sql, "SELECT _pdb_graph_constraints_create_keys(%d, %s)",
                             ctx->graph_id, quote_literal_cstr(name_copy));
            ret = SPI_execute(sql.data, false, 0);
            if (ret != SPI_OK_SELECT)
                elog(ERROR, "CREATE CONSTRAINT: building the keys failed: %d", ret);

            /* Neo4j backs a uniqueness constraint with an index, and an
             * application's MERGE on its key expects a lookup.  One key only:
             * pdb_node_unique_keys holds digests of the whole key, and the
             * pairs hold the default graph's nodes. */
            if (cc->property_count == 1 && ctx->graph_id == 1)   /* store-gate-check: allow -- a catalog write, reads no store */
            {
                resetStringInfo(&sql);
                appendStringInfo(&sql, "SELECT _pdb_store_declare_node_index(%s, %s, %s, 'RANGE', %s)",
                                 quote_literal_cstr(name_copy), quote_literal_cstr(cc->label),
                                 quote_literal_cstr(cc->properties[0]),
                                 quote_literal_cstr(name_copy));
                ret = SPI_execute(sql.data, false, 0);
                if (ret != SPI_OK_SELECT)
                    elog(ERROR, "CREATE CONSTRAINT: declaring its index failed: %d", ret);
            }
        }

        resetStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT jsonb_build_object('status', 'created', 'constraint_name', %s, "
            "'entity', %s, 'label', %s, 'kind', %s, 'properties', to_jsonb(%s), "
            "'type', %s, 'graph_id', %d)",
            quote_literal_cstr(name_copy), quote_literal_cstr(entity),
            quote_literal_cstr(cc->label), quote_literal_cstr(kind), props.data,
            (cc->kind == CYP_CONSTRAINT_TYPE_CHECK && cc->type_name)
                ? quote_literal_cstr(cc->type_name) : "NULL::text",
            ctx->graph_id);
    }
    pfree(props.data);
    {
        CypherResultSet *rs = exec_spi_to_jsonb_rs(sql.data, true);

        pfree(sql.data);
        return rs;
    }
}

/*
 * Execute DROP CONSTRAINT: the catalog row of that name, in this graph.
 */
static CypherResultSet *
exec_drop_constraint(CypherPlanDropConstraint *dc, CypherExecContext *ctx)
{
    StringInfoData sql;
    CypherResultSet *rs;
    const char *qname = quote_literal_cstr(dc->constraint_name);

    initStringInfo(&sql);
    appendStringInfo(&sql,
        "WITH d AS (DELETE FROM pdb_declared_constraints "
        "  WHERE graph_id = %d AND constraint_name = %s RETURNING 1) "
        "SELECT jsonb_build_object('status', "
        "  CASE WHEN count(*) > 0 THEN 'dropped' ELSE 'not_found' END, "
        "  'constraint_name', %s) FROM d",
        ctx->graph_id, qname, qname);

    rs = exec_spi_to_jsonb_rs(sql.data, false);

    /* The index it declared goes with it. */
    if (ctx->graph_id == 1)   /* store-gate-check: allow -- a catalog write, reads no store */
    {
        int         ret;

        resetStringInfo(&sql);
        appendStringInfo(&sql, "DELETE FROM pdb_store_node_indexes WHERE owning_constraint = %s", qname);
        ret = SPI_execute(sql.data, false, 0);
        if (ret != SPI_OK_DELETE)
            elog(ERROR, "DROP CONSTRAINT: removing its index failed: %d", ret);
    }
    pfree(sql.data);

    /* Check if not found and IF EXISTS not specified */
    if (!dc->if_exists && rs->row_count > 0 &&
        !rs->rows[0].nulls[0])
    {
        Datum val = rs->rows[0].values[0];
        Jsonb *jb = DatumGetJsonbP(val);
        JsonbValue key_val;
        JsonbValue *status;

        key_val.type = jbvString;
        key_val.val.string.val = "status";
        key_val.val.string.len = 6;
        status = findJsonbValueFromContainer(&jb->root,
                                              JB_FOBJECT, &key_val);
        if (status && status->type == jbvString &&
            status->val.string.len == 9 &&
            memcmp(status->val.string.val, "not_found", 9) == 0)
        {
            ereport(ERROR,
                    (errcode(ERRCODE_UNDEFINED_OBJECT),
                     errmsg("constraint \"%s\" does not exist",
                            dc->constraint_name)));
        }
    }

    CommandCounterIncrement();
    return rs;
}

/*
 * Execute SHOW CONSTRAINTS: this graph's catalog rows.
 */
static CypherResultSet *
exec_show_constraints(CypherPlanShowConstraints *sc, CypherExecContext *ctx)
{
    StringInfoData sql;

    (void) sc;
    initStringInfo(&sql);

    appendStringInfo(&sql,
        "SELECT jsonb_build_object('graph_id', %d, 'total_constraints', count(*), "
        "  'constraints', COALESCE(jsonb_agg(jsonb_build_object("
        "    'constraint_name', constraint_name, 'entity', entity, 'label', label, "
        "    'kind', kind, 'properties', to_jsonb(properties), 'type', type_name, "
        "    'enforced', true, 'created_at', created_at) ORDER BY constraint_name), "
        "  '[]'::jsonb)) "
        "FROM pdb_declared_constraints WHERE graph_id = %d",
        ctx->graph_id, ctx->graph_id);

    {
        CypherResultSet *rs = exec_spi_to_jsonb_rs(sql.data, true);
        pfree(sql.data);
        return rs;
    }
}

/*
 * Execute SHOW TRANSACTIONS
 * Queries pg_stat_activity for transaction info.
 */
static CypherResultSet *
exec_show_transactions(CypherPlanShowTransactions *st, CypherExecContext *ctx)
{
    StringInfoData sql;

    (void) st;
    (void) ctx;
    initStringInfo(&sql);

    appendStringInfoString(&sql,
        "SELECT jsonb_agg(t) FROM ("
        "SELECT pid AS transaction_id, "
        "usename AS username, "
        "application_name, "
        "COALESCE(host(client_addr), 'local') AS client_address, "
        "COALESCE(client_port, 0) AS client_port, "
        "state AS status, "
        "xact_start AS transaction_start, "
        "EXTRACT(EPOCH FROM (now() - xact_start))::numeric(12,3) AS elapsed_seconds, "
        "query_start, "
        "COALESCE(wait_event_type, '') AS wait_event_type, "
        "COALESCE(wait_event, '') AS wait_event, "
        "backend_type "
        "FROM pg_stat_activity "
        "WHERE backend_type = 'client backend' ");
    /* A restricted session sees its own backend alone: another session's
     * user, application and address are not its to read. */
    if (pdb_session_restricted())
        appendStringInfoString(&sql, "AND pid = pg_backend_pid() ");
    appendStringInfoString(&sql,
        "ORDER BY xact_start NULLS LAST"
        ") t");

    {
        CypherResultSet *rs = exec_spi_to_jsonb_rs(sql.data, true);
        pfree(sql.data);
        return rs;
    }
}

/*
 * The process id a TERMINATE TRANSACTIONS id names.  An id is the
 * transactionId SHOW TRANSACTIONS prints: a client backend's process id in
 * decimal.  Anything else is refused by name, never read as a number it
 * does not hold.
 */
static int
terminate_id_pid(const char *id)
{
    int64       v = 0;
    const char *c;

    for (c = id; *c >= '0' && *c <= '9' && v <= PG_INT32_MAX; c++)
        v = v * 10 + (*c - '0');
    if (c == id || *c != '\0' || v <= 0 || v > PG_INT32_MAX)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("TERMINATE TRANSACTIONS: \"%s\" is not a transaction id", id),
                 errdetail("A transaction id is a transactionId SHOW TRANSACTIONS prints: "
                           "the process id of a client backend.")));
    return (int) v;
}

/* Append the process ids a parameter's value names: a string, an integer
 * or a list of them. */
static void
terminate_param_pids(const char *name, CypherExecContext *ctx,
                     int **pids, int *n, int *cap)
{
    Datum       field = (Datum) 0;
    Jsonb      *jb;
    JsonbIterator *it;
    JsonbValue  v;
    JsonbIteratorToken tok;

    if (!ctx->params_null && DatumGetPointer(ctx->params) != NULL)
        field = cypher_jsonb_get_field(ctx->params, name);
    if (DatumGetPointer(field) == NULL)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("TERMINATE TRANSACTIONS: parameter $%s is not set", name)));

    jb = DatumGetJsonbP(field);
    it = JsonbIteratorInit(&jb->root);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        char       *id;

        if (tok != WJB_ELEM)
        {
            if (tok == WJB_BEGIN_ARRAY || tok == WJB_END_ARRAY)
                continue;
            id = NULL;
        }
        else if (v.type == jbvString)
            id = pnstrdup(v.val.string.val, v.val.string.len);
        else if (v.type == jbvNumeric)
            id = DatumGetCString(DirectFunctionCall1(numeric_out,
                                                     NumericGetDatum(v.val.numeric)));
        else
            id = NULL;
        if (id == NULL)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("TERMINATE TRANSACTIONS: parameter $%s holds no transaction id",
                            name),
                     errdetail("The parameter is a string, an integer or a list of them.")));
        if (*n == *cap)
        {
            *cap *= 2;
            *pids = repalloc(*pids, sizeof(int) * *cap);
        }
        (*pids)[(*n)++] = terminate_id_pid(id);
    }
}

/*
 * Execute TERMINATE TRANSACTIONS: Neo4j's answer per id (transactionId,
 * username, message).  Only a transaction SHOW TRANSACTIONS prints -- a
 * client backend with one open -- is signalled; any other process id is
 * not found.
 */
static CypherResultSet *
exec_terminate_transactions(CypherPlanTerminateTransactions *tt,
                            CypherExecContext *ctx)
{
    StringInfoData sql;
    int         cap = Max(tt->n_ids, 4);
    int        *pids = palloc(sizeof(int) * cap);
    int         n = 0;
    int         i;

    for (i = 0; i < tt->n_ids; i++)
    {
        if (tt->id_param[i] != NULL)
            terminate_param_pids(tt->id_param[i], ctx, &pids, &n, &cap);
        else
        {
            if (n == cap)
            {
                cap *= 2;
                pids = repalloc(pids, sizeof(int) * cap);
            }
            pids[n++] = terminate_id_pid(tt->id_text[i]);
        }
    }
    if (n == 0)
        return exec_spi_to_jsonb_rs("SELECT NULL::jsonb", false);

    initStringInfo(&sql);
    appendStringInfoString(&sql,
        "SELECT jsonb_agg(jsonb_build_object("
        "'transactionId', i.pid::text, 'username', a.usename, "
        "'message', CASE WHEN a.pid IS NULL THEN 'Transaction not found.' "
        "  WHEN pg_terminate_backend(a.pid) THEN 'Transaction terminated.' "
        "  ELSE 'Transaction not found.' END) ORDER BY i.ord) "
        "FROM unnest(ARRAY[");
    for (i = 0; i < n; i++)
        appendStringInfo(&sql, "%s%d", i > 0 ? ", " : "", pids[i]);
    appendStringInfoString(&sql,
        "]::int4[]) WITH ORDINALITY i(pid, ord) "
        "LEFT JOIN pg_stat_activity a "
        "  ON a.pid = i.pid AND a.backend_type = 'client backend' "
        "  AND a.xact_start IS NOT NULL");

    {
        CypherResultSet *rs = exec_spi_to_jsonb_rs(sql.data, false);
        pfree(sql.data);
        pfree(pids);
        return rs;
    }
}

/* ============================================================================
 * INDEX DDL Executors
 * ============================================================================ */

/*
 * Execute CREATE INDEX FOR (n:Label) ON (n.property): refused.  pdb_nodes
 * is a pdb_graph_am table served by the graph store, which cannot build an
 * index; a property a query filters or sorts on is registered as a typed
 * column of its label's type instead.
 */
static CypherResultSet *
exec_create_index(CypherPlanCreateIndex *ci, CypherExecContext *ctx)
{
    StringInfoData sql;
    const char *qlabel = quote_literal_cstr(ci->label);
    const char *qkey = quote_literal_cstr(ci->property_name);
    char       *name;
    const char *qname;
    int         ret;
    CypherResultSet *rs;

    (void) ctx;
    if (ci->index_type == CYP_INDEX_POINT)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("a POINT index is not available on the graph store")));

    /* The name given, or index_<8 hex> of the definition, as Neo4j names an
     * unnamed one. */
    initStringInfo(&sql);
    appendStringInfo(&sql, "SELECT COALESCE(%s, 'index_' || substr(md5(%s || ':' || %s), 1, 8))",
                     ci->index_name ? quote_literal_cstr(ci->index_name) : "NULL::text",
                     qlabel, qkey);
    ret = SPI_execute(sql.data, true, 1);
    if (ret != SPI_OK_SELECT || SPI_processed != 1)
        elog(ERROR, "CREATE INDEX: naming the index failed: %d", ret);
    name = pstrdup(SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1));
    qname = quote_literal_cstr(name);

    /* As for a constraint: the name in use, whatever it defines, or the
     * definition, whatever it is called. */
    resetStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT index_name FROM pdb_store_node_indexes WHERE index_name = %s "
        "OR (index_name IS NOT NULL AND node_type = %s AND prop_key = %s) LIMIT 1",
        qname, qlabel, qkey);
    ret = SPI_execute(sql.data, false, 1);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "CREATE INDEX: reading the indexes failed: %d", ret);
    if (SPI_processed > 0)
    {
        if (!ci->if_not_exists)
            ereport(ERROR,
                    (errcode(ERRCODE_DUPLICATE_OBJECT),
                     errmsg("index \"%s\" already exists",
                            SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1))));
        resetStringInfo(&sql);
        appendStringInfo(&sql, "SELECT jsonb_build_object('status', 'exists', 'index_name', %s)", qname);
        rs = exec_spi_to_jsonb_rs(sql.data, true);
        pfree(sql.data);
        return rs;
    }

    resetStringInfo(&sql);
    appendStringInfo(&sql, "SELECT _pdb_store_declare_node_index(%s, %s, %s, %s)",
                     qname, qlabel, qkey, ci->index_type == CYP_INDEX_TEXT ? "'TEXT'" : "'RANGE'");
    ret = SPI_execute(sql.data, false, 0);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "CREATE INDEX: declaring the index failed: %d", ret);
    CommandCounterIncrement();

    /* One text whatever the settings, so a client's output does not depend
     * on them: the janitor runs that build once this commits, under
     * plexaridb.csr_janitor_build_indexes. */
    ereport(NOTICE,
            (errmsg("index \"%s\" is used from the next store build, which the janitor runs after this commits", name)));

    resetStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT jsonb_build_object('status', 'created', 'index_name', %s, 'label', %s, 'property', %s)",
        qname, qlabel, qkey);
    rs = exec_spi_to_jsonb_rs(sql.data, true);
    pfree(sql.data);
    return rs;
}

/*
 * Execute DROP INDEX name [IF EXISTS]
 * Uses PostgreSQL DROP INDEX directly with the index name.
 */
static CypherResultSet *
exec_drop_index(CypherPlanDropIndex *di, CypherExecContext *ctx)
{
    StringInfoData sql;
    int         ret;

    (void) ctx;
    initStringInfo(&sql);

    /* A declared index first: the pairs go at the next build. */
    appendStringInfo(&sql, "SELECT owning_constraint FROM pdb_store_node_indexes WHERE index_name = %s",
                     quote_literal_cstr(di->index_name));
    ret = SPI_execute(sql.data, false, 1);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "DROP INDEX: reading the indexes failed: %d", ret);
    if (SPI_processed > 0)
    {
        char       *owner = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
        CypherResultSet *rs;

        if (owner != NULL)
            ereport(ERROR,
                    (errcode(ERRCODE_DEPENDENT_OBJECTS_STILL_EXIST),
                     errmsg("index \"%s\" belongs to constraint \"%s\"", di->index_name, owner),
                     errhint("Drop the constraint.")));
        resetStringInfo(&sql);
        appendStringInfo(&sql, "DELETE FROM pdb_store_node_indexes WHERE index_name = %s",
                         quote_literal_cstr(di->index_name));
        ret = SPI_execute(sql.data, false, 0);
        if (ret != SPI_OK_DELETE)
            elog(ERROR, "DROP INDEX: removing the index failed: %d", ret);
        pfree(sql.data);
        CommandCounterIncrement();
        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);
        return rs;
    }
    resetStringInfo(&sql);

    if (di->if_exists)
        appendStringInfo(&sql, "DROP INDEX IF EXISTS %s",
                         quote_identifier(di->index_name));
    else
        appendStringInfo(&sql, "DROP INDEX %s",
                         quote_identifier(di->index_name));

    SPI_exec(sql.data, 0);
    pfree(sql.data);
    CommandCounterIncrement();

    /* Return empty result set (DDL doesn't return rows) */
    {
        CypherResultSet *rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);
        return rs;
    }
}

/*
 * Resolve a YIELD item against a SPI result's tuple descriptor.
 *
 * SQL-backed procedures have a fixed set of output columns, so an
 * unknown YIELD name is always a caller typo — Neo4j rejects it, and
 * silently yielding null hid mistakes like `YIELD centrality` against
 * a procedure whose column is `degree_score`.  A single-column result
 * is the exception: a scalar function names its one column after the
 * function, not the YIELD alias, so that column answers any name.
 */
static int
yield_column_index(TupleDesc tupdesc, const char *item)
{
    int col_idx = SPI_fnumber(tupdesc, item);

    if (col_idx <= 0 && tupdesc->natts == 1)
        return 1;
    if (col_idx <= 0)
    {
        StringInfoData cols;
        int a;

        initStringInfo(&cols);
        for (a = 0; a < tupdesc->natts; a++)
        {
            if (a > 0)
                appendStringInfoString(&cols, ", ");
            appendStringInfoString(&cols,
                NameStr(TupleDescAttr(tupdesc, a)->attname));
        }
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_COLUMN),
                 errmsg("unknown YIELD item \"%s\"", item),
                 errhint("The procedure's output columns are: %s.",
                         cols.data)));
    }
    return col_idx;
}

/*
 * Execute SHOW INDEXES
 * Lists all pdb-related indexes from pg_indexes.
 */
static CypherResultSet *
exec_show_indexes(CypherPlanShowIndexes *si, CypherExecContext *ctx)
{
    StringInfoData sql;

    (void) si;
    (void) ctx;
    initStringInfo(&sql);

    appendStringInfoString(&sql,
        "SELECT jsonb_agg(idx) FROM ("
        "SELECT indexname AS name, "
        "tablename AS table, "
        "indexdef AS definition, "
        "CASE "
        "  WHEN indexdef LIKE '%gin_trgm_ops%' THEN 'TEXT' "
        "  WHEN indexdef LIKE '%gist%' AND indexdef LIKE '%point(%' THEN 'POINT' "
        "  WHEN indexdef LIKE '%gin%' THEN 'GIN' "
        "  WHEN indexdef LIKE '%gist%' THEN 'GIST' "
        "  ELSE 'RANGE' "
        "END AS type "
        "FROM pg_indexes "
        /* The pdb_ tables live in the extension's schema (normally
         * 'plexaridb'), so the filter names that schema beside 'public'. */
        "WHERE schemaname IN ('public', "
        "  (SELECT n.nspname FROM pg_extension e "
        "   JOIN pg_namespace n ON n.oid = e.extnamespace "
        "   WHERE e.extname = 'plexaridb')) "
        "AND (tablename LIKE 'pdb_%' OR indexname LIKE 'idx_pdb_%' "
        "     OR indexname LIKE 'pdb_%') "
        "ORDER BY indexname"
        ") idx");

    {
        CypherResultSet *rs = exec_spi_to_jsonb_rs(sql.data, true);
        pfree(sql.data);
        return rs;
    }
}

/* ============================================================================
 * SHOW FUNCTIONS Executor
 *
 * Returns a JSON array of available Cypher functions (built-in + UDFs).
 * Built-in functions are a hardcoded catalog; UDFs come from pdb_cypher_udfs.
 * ============================================================================ */

static CypherResultSet *
exec_show_functions(CypherPlanShowFunctions *sf, CypherExecContext *ctx)
{
    StringInfoData sql;

    (void) sf;
    (void) ctx;
    initStringInfo(&sql);

    appendStringInfoString(&sql,
        "SELECT jsonb_build_object('functions', "
        "COALESCE(builtin.funcs, '[]'::jsonb)"
        ") FROM "
        "(SELECT jsonb_agg(jsonb_build_object("
        "'name', f.name, 'category', f.category, 'signature', f.signature"
        ") ORDER BY f.category, f.name) AS funcs FROM "
        PDB_CYPHER_FUNCTION_CATALOG
        ") builtin");

    {
        CypherResultSet *rs = exec_spi_to_jsonb_rs(sql.data, true);
        pfree(sql.data);
        return rs;
    }
}

/* ============================================================================
 * SHOW PROCEDURES Executor
 *
 * Returns a JSON array of callable pdb_* PostgreSQL functions (procedures).
 * ============================================================================ */

static CypherResultSet *
exec_show_procedures(CypherPlanShowProcedures *sp, CypherExecContext *ctx)
{
    StringInfoData sql;

    (void) sp;
    (void) ctx;
    initStringInfo(&sql);

    appendStringInfoString(&sql,
        "SELECT jsonb_build_object('procedures', COALESCE(jsonb_agg("
        "jsonb_build_object("
        "'name', n.nspname || '.' || p.proname, "
        "'arguments', pg_get_function_arguments(p.oid), "
        "'return_type', pg_get_function_result(p.oid), "
        "'volatile', "
        "CASE p.provolatile WHEN 'i' THEN 'immutable' "
        "WHEN 's' THEN 'stable' ELSE 'volatile' END"
        ") ORDER BY p.proname), '[]'::jsonb)) "
        "FROM pg_proc p "
        "JOIN pg_namespace n ON p.pronamespace = n.oid "
        "WHERE (n.nspname = 'plexaridb' OR n.nspname = 'public') "
        "  AND p.proname LIKE 'pdb_%'");

    {
        CypherResultSet *rs = exec_spi_to_jsonb_rs(sql.data, true);
        pfree(sql.data);
        return rs;
    }
}

/* ============================================================================
 * SHOW SETTINGS Executor
 *
 * Returns a JSON array of PlexariDB GUC configuration values.
 * ============================================================================ */

static CypherResultSet *
exec_show_settings(CypherPlanShowSettings *ss, CypherExecContext *ctx)
{
    StringInfoData sql;

    (void) ss;
    (void) ctx;
    initStringInfo(&sql);

    appendStringInfoString(&sql,
        "SELECT jsonb_build_object('settings', COALESCE(jsonb_agg("
        "jsonb_build_object("
        "'name', name, "
        "'setting', setting, "
        "'unit', COALESCE(unit, ''), "
        "'description', short_desc, "
        "'default', boot_val, "
        "'min', min_val, "
        "'max', max_val"
        ") ORDER BY name), '[]'::jsonb)) "
        "FROM pg_settings "
        "WHERE name LIKE 'plexaridb.%'");

    {
        CypherResultSet *rs = exec_spi_to_jsonb_rs(sql.data, true);
        pfree(sql.data);
        return rs;
    }
}

/* ============================================================================
 * DATABASE DDL Executors
 * Maps Cypher CREATE/DROP/SHOW DATABASE to pdb_create_graph/pdb_drop_graph.
 * ============================================================================ */

static CypherResultSet *
exec_create_database(CypherPlanCreateDatabase *cd, CypherExecContext *ctx)
{
    StringInfoData sql;
    char       *qname = quote_literal_cstr(cd->db_name);

    (void) ctx;
    initStringInfo(&sql);

    /* The name is a parsed identifier -- a backtick form holds any
     * character, a quote included -- so it is quoted as a SQL literal,
     * not pasted into one.  IF NOT EXISTS: an existing graph is reported,
     * not created (CASE runs pdb_create_graph only in its branch). */
    if (cd->if_not_exists)
        appendStringInfo(&sql,
            "SELECT CASE WHEN g.graph_id IS NOT NULL THEN jsonb_build_object("
            "'database_created', false, 'name', %s::text, 'graph_id', g.graph_id::int)"
            " ELSE jsonb_build_object("
            "'database_created', true, 'name', %s::text, "
            "'graph_id', pdb_create_graph(%s)::int) END"
            " FROM (SELECT max(graph_id) AS graph_id FROM pdb_graphs"
            " WHERE graph_name = %s) g",
            qname, qname, qname, qname);
    else
    {
        /* Without the clause an existing name is the caller's error, said
         * as such rather than as the catalog's unique-key violation. */
        appendStringInfo(&sql,
            "SELECT 1 FROM pdb_graphs WHERE graph_name = %s", qname);
        if (SPI_execute(sql.data, true, 1) == SPI_OK_SELECT && SPI_processed > 0)
            ereport(ERROR,
                    (errcode(ERRCODE_DUPLICATE_OBJECT),
                     errmsg("database \"%s\" already exists", cd->db_name),
                     errhint("Use CREATE DATABASE %s IF NOT EXISTS to accept an existing one.",
                             cd->db_name)));
        resetStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT jsonb_build_object("
            "'database_created', true, "
            "'name', %s::text, "
            "'graph_id', pdb_create_graph(%s)::int"
            ")",
            qname, qname);
    }
    pfree(qname);

    {
        CypherResultSet *rs = exec_spi_to_jsonb_rs(sql.data, false);
        pfree(sql.data);
        return rs;
    }
}

static CypherResultSet *
exec_drop_database(CypherPlanDropDatabase *dd, CypherExecContext *ctx)
{
    StringInfoData sql;
    char       *qname = quote_literal_cstr(dd->db_name);

    (void) ctx;
    initStringInfo(&sql);

    /* The name is quoted as a SQL literal, not pasted into one (see
     * exec_create_database). */
    if (dd->if_exists)
    {
        /* Check if graph exists before dropping */
        appendStringInfo(&sql,
            "SELECT graph_id FROM pdb_graphs WHERE graph_name = %s",
            qname);
        if (SPI_execute(sql.data, true, 1) == SPI_OK_SELECT &&
            SPI_processed > 0)
        {
            pfree(sql.data);
            initStringInfo(&sql);
            appendStringInfo(&sql,
                "SELECT pdb_drop_graph(%s)", qname);
            SPI_execute(sql.data, false, 0);
            CommandCounterIncrement();
        }
        pfree(sql.data);
    }
    else
    {
        appendStringInfo(&sql,
            "SELECT pdb_drop_graph(%s)", qname);
        SPI_execute(sql.data, false, 0);
        pfree(sql.data);
        CommandCounterIncrement();
    }

    /* Return success result */
    {
        StringInfoData ret;
        CypherResultSet *rs;
        initStringInfo(&ret);
        appendStringInfo(&ret,
            "SELECT jsonb_build_object("
            "'database_dropped', true, "
            "'name', %s::text"
            ")",
            qname);
        rs = exec_spi_to_jsonb_rs(ret.data, true);
        pfree(ret.data);
        pfree(qname);
        return rs;
    }
}

/* ============================================================================
 * User-defined Procedure DDL Executors
 *
 * CREATE PROCEDURE inserts a row into pdb_user_procedures.  DROP removes
 * it.  CALL execution looks the row up at runtime — see exec_call.
 * ============================================================================ */

/* Build a `ARRAY[...]::text[]` literal from a C string array.  Caller owns
 * the returned StringInfoData. */
static void
append_text_array_literal(StringInfo out, char **vals, int count)
{
    int i;
    appendStringInfoString(out, "ARRAY[");
    for (i = 0; i < count; i++)
    {
        if (i > 0)
            appendStringInfoChar(out, ',');
        appendStringInfoString(out, quote_literal_cstr(vals[i] ? vals[i] : ""));
    }
    appendStringInfoString(out, "]::text[]");
    if (count == 0)
    {
        /* ARRAY[]::text[] needs explicit cast when empty */
    }
}

static void
append_bool_array_literal(StringInfo out, bool *vals, int count)
{
    int i;
    appendStringInfoString(out, "ARRAY[");
    for (i = 0; i < count; i++)
    {
        if (i > 0)
            appendStringInfoChar(out, ',');
        appendStringInfoString(out, vals[i] ? "true" : "false");
    }
    appendStringInfoString(out, "]::boolean[]");
}

static CypherResultSet *
exec_create_procedure(CypherPlanCreateProcedure *cp, CypherExecContext *ctx)
{
    StringInfoData sql;
    CypherResultSet *rs;
    int ret;

    (void) ctx;
    initStringInfo(&sql);

    /* Upsert: ON CONFLICT replaces the existing declaration, so a
     * procedure can be declared again with a new signature. */
    appendStringInfoString(&sql,
        "INSERT INTO pdb_user_procedures "
        "(proc_name, arg_names, arg_types, arg_nullable, "
        " yield_names, yield_types, yield_nullable, body_rows) "
        "VALUES (");
    appendStringInfoString(&sql, quote_literal_cstr(cp->procedure_name));
    appendStringInfoChar(&sql, ',');
    append_text_array_literal(&sql, cp->arg_names, cp->arg_count);
    appendStringInfoChar(&sql, ',');
    append_text_array_literal(&sql, cp->arg_types, cp->arg_count);
    appendStringInfoChar(&sql, ',');
    append_bool_array_literal(&sql, cp->arg_nullable, cp->arg_count);
    appendStringInfoChar(&sql, ',');
    append_text_array_literal(&sql, cp->yield_names, cp->yield_count);
    appendStringInfoChar(&sql, ',');
    append_text_array_literal(&sql, cp->yield_types, cp->yield_count);
    appendStringInfoChar(&sql, ',');
    append_bool_array_literal(&sql, cp->yield_nullable, cp->yield_count);
    appendStringInfoString(&sql, ",'[]'::jsonb) "
        "ON CONFLICT (proc_name) DO UPDATE SET "
        "arg_names = EXCLUDED.arg_names, "
        "arg_types = EXCLUDED.arg_types, "
        "arg_nullable = EXCLUDED.arg_nullable, "
        "yield_names = EXCLUDED.yield_names, "
        "yield_types = EXCLUDED.yield_types, "
        "yield_nullable = EXCLUDED.yield_nullable, "
        "body_rows = EXCLUDED.body_rows");

    ret = SPI_execute(sql.data, false, 0);
    if (ret != SPI_OK_INSERT)
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("CREATE PROCEDURE: SPI failed (%d)", ret)));
    CommandCounterIncrement();
    pfree(sql.data);

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    return rs;
}

static CypherResultSet *
exec_drop_procedure(CypherPlanDropProcedure *dp, CypherExecContext *ctx)
{
    StringInfoData sql;
    CypherResultSet *rs;
    int ret;

    (void) ctx;

    if (dp->if_exists)
    {
        initStringInfo(&sql);
        appendStringInfo(&sql,
            "DELETE FROM pdb_user_procedures WHERE proc_name = %s",
            quote_literal_cstr(dp->procedure_name));
        ret = SPI_execute(sql.data, false, 0);
        if (ret != SPI_OK_DELETE)
            ereport(ERROR,
                    (errcode(ERRCODE_INTERNAL_ERROR),
                     errmsg("DROP PROCEDURE: SPI failed (%d)", ret)));
        pfree(sql.data);
    }
    else
    {
        /* Without IF EXISTS, missing procedure is an error per spec. */
        initStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT 1 FROM pdb_user_procedures WHERE proc_name = %s",
            quote_literal_cstr(dp->procedure_name));
        ret = SPI_execute(sql.data, true, 1);
        if (ret != SPI_OK_SELECT || SPI_processed == 0)
        {
            pfree(sql.data);
            ereport(ERROR,
                    (errcode(ERRCODE_UNDEFINED_OBJECT),
                     errmsg("SemanticError: UnknownProcedure — "
                            "procedure '%s' does not exist",
                            dp->procedure_name)));
        }
        pfree(sql.data);

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "DELETE FROM pdb_user_procedures WHERE proc_name = %s",
            quote_literal_cstr(dp->procedure_name));
        ret = SPI_execute(sql.data, false, 0);
        if (ret != SPI_OK_DELETE)
            ereport(ERROR,
                    (errcode(ERRCODE_INTERNAL_ERROR),
                     errmsg("DROP PROCEDURE: SPI failed (%d)", ret)));
        pfree(sql.data);
    }
    CommandCounterIncrement();

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    return rs;
}

static CypherResultSet *
exec_show_databases(CypherPlanShowDatabases *sd, CypherExecContext *ctx)
{
    StringInfoData sql;

    (void) sd;
    initStringInfo(&sql);

    if (!pdb_session_restricted())
        appendStringInfoString(&sql,
            "SELECT jsonb_build_object('databases', COALESCE(jsonb_agg("
            "jsonb_build_object("
            "'name', graph_name, "
            "'graph_id', graph_id, "
            "'created_at', created_at::text"
            ") ORDER BY graph_id), '[]'::jsonb)) "
            "FROM pdb_graphs");
    else
    {
        /* A restricted session lists the default graph and each named graph
         * holding a node it sees.  The names are read as the registry's
         * owner (the tenant grant withholds the registry); which graphs are
         * listed is decided as the caller, under the statement's scope and
         * the caller's row security, never inside the owner's read.  A graph
         * with no node the session sees is not listed. */
        int         ret;
        uint64      r;
        uint64      ngraphs;
        int32      *ids;
        char      **names;
        char      **createds;

        ret = pdb_read_as_owner("pdb_graphs",
                                psprintf("SELECT graph_id, graph_name, created_at::text "
                                         "FROM %s ORDER BY graph_id",
                                         pdb_ext_qualified("pdb_graphs")),
                                0, NULL, NULL, 0);
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "SHOW DATABASES: reading the graph registry failed: %d", ret);
        /* The registry's rows are copied out first: rendering the scope may
         * run SPI of its own (an ACL predicate is checked by preparing it). */
        ngraphs = SPI_processed;
        ids = palloc(sizeof(int32) * Max(ngraphs, 1));
        names = palloc(sizeof(char *) * Max(ngraphs, 1));
        createds = palloc(sizeof(char *) * Max(ngraphs, 1));
        for (r = 0; r < ngraphs; r++)
        {
            bool        isnull;

            ids[r] = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[r],
                                                 SPI_tuptable->tupdesc, 1,
                                                 &isnull));
            names[r] = SPI_getvalue(SPI_tuptable->vals[r],
                                    SPI_tuptable->tupdesc, 2);
            createds[r] = SPI_getvalue(SPI_tuptable->vals[r],
                                       SPI_tuptable->tupdesc, 3);
        }
        SPI_freetuptable(SPI_tuptable);

        appendStringInfoString(&sql,
            "SELECT jsonb_build_object('databases', COALESCE(jsonb_agg("
            "jsonb_build_object("
            "'name', g.name, "
            "'graph_id', g.id, "
            "'created_at', g.created"
            ") ORDER BY g.id), '[]'::jsonb)) "
            "FROM (VALUES (NULL::int, NULL::text, NULL::text, false)");
        for (r = 0; r < ngraphs; r++)
        {
            appendStringInfo(&sql, ", (%d, %s, %s, ", ids[r],
                             names[r] != NULL ? quote_literal_cstr(names[r]) : "NULL",
                             createds[r] != NULL ? quote_literal_cstr(createds[r]) : "NULL");
            if (ids[r] == 1)
                appendStringInfoString(&sql, "true)");
            else
            {
                /* A node of this graph the statement sees: the graph's
                 * membership and the statement's scope, by the builder. */
                appendStringInfoString(&sql,
                    "EXISTS (SELECT 1 FROM pdb_nodes n WHERE true");
                cypher_scope_clause_in_graph(&sql, "n", PDB_SCOPE_NODE,
                                             ids[r], ctx);
                appendStringInfoString(&sql, "))");
            }
        }
        appendStringInfoString(&sql,
            ") AS g(id, name, created, visible) WHERE g.visible");
    }

    {
        CypherResultSet *rs = exec_spi_to_jsonb_rs(sql.data, true);
        pfree(sql.data);
        return rs;
    }
}

/* ============================================================================
 * ANALYZE GRAPH Executor
 *
 * Flushes the plan cache and runs PostgreSQL ANALYZE on graph tables.
 * Returns a status JSON like: {"analyzed": true, "cache_flushed": true}
 * ============================================================================ */

static CypherResultSet *
exec_analyze_graph(CypherPlanAnalyzeGraph *ag, CypherExecContext *ctx)
{
    CypherResultSet *rs;
    CypherExecRow row;
    JsonbParseState *state = NULL;
    JsonbValue *result;
    JsonbValue kv;
    int spi_result;
    int64 node_count = 0, edge_count = 0;
    float8 avg_degree = 0.0;

    (void) ag;

    /* Flush the plan cache */
    cypher_plan_cache_reset();

    /* Run ANALYZE on graph tables */
    spi_result = SPI_execute("ANALYZE pdb_nodes", false, 0);
    if (spi_result < 0)
        elog(WARNING, "ANALYZE pdb_nodes failed: %d", spi_result);

    spi_result = SPI_execute("ANALYZE pdb_edges_topology; ANALYZE pdb_edge_payload", false, 0);
    if (spi_result < 0)
        elog(WARNING, "ANALYZE of the edge tables failed: %d", spi_result);

    CHECK_FOR_INTERRUPTS();

    /* Collect graph-level statistics via fast SQL aggregation.
     * These are cheap O(1) or O(V+E) queries that leverage PG indexes. */
    /* The counts are of the rows the statement may see: in the graph it
     * reads (the membership) and admitted by the scoping settings. */
    {
        StringInfoData csql;

        initStringInfo(&csql);
        appendStringInfoString(&csql, "SELECT count(*) FROM pdb_nodes WHERE true");
        cypher_scope_clause(&csql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
        spi_result = SPI_execute(csql.data, true, 0);
        if (spi_result == SPI_OK_SELECT && SPI_processed > 0)
        {
            bool isnull;
            node_count = DatumGetInt64(SPI_getbinval(
                SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
        }
        resetStringInfo(&csql);
        /* A relationship is counted only beside ends the node count above
         * can count.  Unless the junction fast path holds, a policy can
         * hide a node whose relationships the topology still shows, so
         * both ends are joined (cypher_hop_end_join_required); while it
         * holds, every end is visible and the join would only cost. */
        if (cypher_hop_end_join_required())
        {
            appendStringInfoString(&csql,
                "SELECT count(*) FROM pdb_edges e "
                "JOIN pdb_nodes fe ON fe.node_id = e.from_node "
                "JOIN pdb_nodes te ON te.node_id = e.to_node WHERE true");
            cypher_scope_clause(&csql, "e", PDB_SCOPE_EDGE, ctx);
            cypher_scope_clause(&csql, "fe", PDB_SCOPE_NODE, ctx);
            cypher_scope_clause(&csql, "te", PDB_SCOPE_NODE, ctx);
        }
        else
        {
            appendStringInfoString(&csql, "SELECT count(*) FROM pdb_edges WHERE true");
            cypher_scope_clause(&csql, "pdb_edges", PDB_SCOPE_EDGE, ctx);
        }
        spi_result = SPI_execute(csql.data, true, 0);
        pfree(csql.data);
    }
    if (spi_result == SPI_OK_SELECT && SPI_processed > 0)
    {
        bool isnull;
        edge_count = DatumGetInt64(SPI_getbinval(
            SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
    }

    if (node_count > 0)
        avg_degree = (float8)(edge_count * 2) / (float8) node_count;

    /* Build result JSONB */
    pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);

    kv.type = jbvString;
    kv.val.string.val = "analyzed";
    kv.val.string.len = 8;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvBool;
    kv.val.boolean = true;
    pushJsonbValue(&state, WJB_VALUE, &kv);

    kv.type = jbvString;
    kv.val.string.val = "cache_flushed";
    kv.val.string.len = 13;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvBool;
    kv.val.boolean = true;
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* Include graph statistics in the result */
    kv.type = jbvString;
    kv.val.string.val = "node_count";
    kv.val.string.len = 10;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = DatumGetNumeric(DirectFunctionCall1(
        int8_numeric, Int64GetDatum(node_count)));
    pushJsonbValue(&state, WJB_VALUE, &kv);

    kv.type = jbvString;
    kv.val.string.val = "edge_count";
    kv.val.string.len = 10;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = DatumGetNumeric(DirectFunctionCall1(
        int8_numeric, Int64GetDatum(edge_count)));
    pushJsonbValue(&state, WJB_VALUE, &kv);

    kv.type = jbvString;
    kv.val.string.val = "avg_degree";
    kv.val.string.len = 10;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = cypher_float_numeric(avg_degree);
    pushJsonbValue(&state, WJB_VALUE, &kv);

    result = pushJsonbValue(&state, WJB_END_OBJECT, NULL);

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    cypher_row_init(&row, 1);
    row.values[0] = JsonbPGetDatum(JsonbValueToJsonb(result));
    row.nulls[0] = false;
    cypher_rs_add_row(rs, &row);

    return rs;
}

/* ============================================================================
 * USE graph_name — Switch Active Graph Context
 *
 * Two modes:
 *   1. Standalone USE clause: sets ctx->graph_id for all subsequent clauses.
 *      Returns child result (pass-through) or empty set.
 *   2. Per-MATCH IN wrapper: temporarily overrides ctx->graph_id for the
 *      child MATCH plan, then restores.
 * ============================================================================ */

static CypherResultSet *
exec_use_graph(CypherPlanUseGraph *ug, CypherExecContext *ctx)
{
    int             saved_graph_id = ctx->graph_id;
    int             new_graph_id;
    int             spi_ret;
    bool            isnull;
    CypherResultSet *result;

    check_stack_depth();

    /* Resolve graph name → graph_id */
    if (strcmp(ug->graph_name, "default") == 0)
    {
        new_graph_id = 1;
    }
    else
    {
        /* The name is resolved as the registry's owner, which the tenant
         * grant withholds; what the session sees in the graph is decided by
         * the rows' scope and row security, as in any graph. */
        spi_ret = pdb_read_as_owner(
            "pdb_graphs",
            psprintf("SELECT graph_id FROM %s WHERE graph_name = $1",
                     pdb_ext_qualified("pdb_graphs")),
            1,
            (Oid[]) {TEXTOID},
            (Datum[]) {CStringGetTextDatum(ug->graph_name)},
            1);

        if (spi_ret != SPI_OK_SELECT || SPI_processed == 0)
        {
            ereport(ERROR,
                    (errcode(ERRCODE_UNDEFINED_OBJECT),
                     errmsg("graph \"%s\" does not exist", ug->graph_name)));
        }

        new_graph_id = DatumGetInt32(
            SPI_getbinval(SPI_tuptable->vals[0],
                          SPI_tuptable->tupdesc, 1, &isnull));
        if (isnull)
            new_graph_id = 1;
    }

    /* Override graph context */
    ctx->graph_id = new_graph_id;

    /* Execute child plan under new graph context */
    if (ug->base.child)
    {
        result = cypher_exec_plan_inner(ug->base.child, ctx);
        /* Direct call: the dispatcher's seal, applied here instead. */
        cypher_exec_scope_seal(ug->base.child, result, ctx);
    }
    else
        result = NULL;

    /* Per-MATCH IN wrapper: restore original graph context after execution.
     * Standalone USE clause: keep the new graph_id for subsequent clauses. */
    if (ug->restore_after)
        ctx->graph_id = saved_graph_id;

    return result;
}

/* ============================================================================
 * Main Plan Executor Dispatch
 * ============================================================================ */

/* Session-local: OPTIONAL MATCH inputs answered from the lent rows. */
static int64 optional_inputs_reused = 0;

int64
cypher_optional_inputs_reused(void)
{
    return optional_inputs_reused;
}

/* The id of an entity -- an object carrying _id -- into *id; false for
 * any other value.  Reads the container in place. */
static bool
slot_entity_id(JsonbContainer *c, JsonbValue *id)
{
    return JsonContainerIsObject(c) &&
        getKeyJsonValueFromContainer(c, PDB_KEY_SYS_ID,
                                     strlen(PDB_KEY_SYS_ID), id) != NULL;
}

static bool
slot_ids_equal(JsonbValue *a, JsonbValue *b)
{
    if (a->type != b->type)
        return false;
    if (a->type == jbvNumeric)
        return DatumGetBool(DirectFunctionCall2(numeric_eq,
                                                NumericGetDatum(a->val.numeric),
                                                NumericGetDatum(b->val.numeric)));
    if (a->type == jbvString)
        return a->val.string.len == b->val.string.len &&
            memcmp(a->val.string.val, b->val.string.val,
                   a->val.string.len) == 0;
    return false;
}

/*
 * Two values one binding may take: the same entity, by id exactly,
 * whether one side carries its properties or only a stub; a list of the
 * same entities in the same order (a variable-length relationship); or
 * equal values.
 */
static bool
slot_values_same(Datum left, Datum right)
{
    Jsonb      *jl = DatumGetJsonbP(left);
    Jsonb      *jr = DatumGetJsonbP(right);
    JsonbValue  il;
    JsonbValue  ir;
    bool        el = slot_entity_id(&jl->root, &il);
    bool        er = slot_entity_id(&jr->root, &ir);

    if (el || er)
        return el && er && slot_ids_equal(&il, &ir);
    if (JB_ROOT_IS_ARRAY(jl) && !JB_ROOT_IS_SCALAR(jl) &&
        JB_ROOT_IS_ARRAY(jr) && !JB_ROOT_IS_SCALAR(jr) &&
        JB_ROOT_COUNT(jl) == JB_ROOT_COUNT(jr) && JB_ROOT_COUNT(jl) > 0)
    {
        uint32      n = JB_ROOT_COUNT(jl);
        uint32      i;
        bool        entities = true;

        for (i = 0; i < n && entities; i++)
        {
            JsonbValue *vl = getIthJsonbValueFromContainer(&jl->root, i);
            JsonbValue *vr = getIthJsonbValueFromContainer(&jr->root, i);

            if (vl == NULL || vr == NULL ||
                vl->type != jbvBinary || vr->type != jbvBinary ||
                !slot_entity_id(vl->val.binary.data, &il) ||
                !slot_entity_id(vr->val.binary.data, &ir))
                entities = false;
            else if (!slot_ids_equal(&il, &ir))
                return false;
        }
        if (entities)
            return true;
    }
    return cypher_jsonb_compare(left, right) == 0;
}

/*
 * A slot both sides of a Cartesian product fill holds one binding: each
 * side binds its own variables, and a correlated right side carries the
 * left row's own values.  Two different values there are a scope the
 * planner did not close -- a name a WITH dropped, read back as a binding
 * -- and the merge would keep one of them by the order the reorder chose:
 * raise instead (plexaridb.verify_slot_merge).  The two forms of one
 * binding agree (slot_values_same).
 */
static void
cartesian_check_slot(CypherExecContext *ctx, int slot, Datum left, Datum right)
{
    if (!plexaridb_verify_slot_merge || left == right)
        return;
    if (!slot_values_same(left, right))
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("internal error: two bindings for variable \"%s\" in "
                        "one row of a Cartesian product",
                        (ctx->vars && slot < ctx->vars->count)
                        ? ctx->vars->entries[slot].name : "?")));
}

/* One row of a product: the left row's bound slots, then the right row's
 * over them (a slot both bind holds one binding). */
static void
cartesian_add_combined(CypherExecContext *ctx, CypherResultSet *rs,
                       const CypherExecRow *left, const CypherExecRow *right,
                       int slot_count)
{
    CypherExecRow combined;
    int         k;

    CHECK_FOR_INTERRUPTS();
    cypher_row_init(&combined, slot_count);
    for (k = 0; k < left->slot_count && k < slot_count; k++)
    {
        if (!left->nulls[k])
        {
            combined.values[k] = left->values[k];
            combined.nulls[k] = false;
        }
    }
    for (k = 0; k < right->slot_count && k < slot_count; k++)
    {
        if (!right->nulls[k])
        {
            if (!combined.nulls[k])
                cartesian_check_slot(ctx, k, combined.values[k],
                                     right->values[k]);
            combined.values[k] = right->values[k];
            combined.nulls[k] = false;
        }
    }
    cypher_rs_add_row(rs, &combined);
}

/* Left rows a batched product answers from one query. */
#define KEY_PROBE_BATCH_ROWS 4096

typedef struct KeyProbeHit
{
    int64       id;
    int         row;            /* its row in the batch's result */
} KeyProbeHit;

static int
key_probe_hit_cmp(const void *a, const void *b)
{
    int64       x = ((const KeyProbeHit *) a)->id;
    int64       y = ((const KeyProbeHit *) b)->id;

    return (x > y) - (x < y);
}

static int
key_probe_id_cmp(const void *a, const void *b)
{
    int64       x = *(const int64 *) a;
    int64       y = *(const int64 *) b;

    return (x > y) - (x < y);
}

/* Sort ids ascending and drop repeats; the count left. */
static int
key_probe_sort_unique(int64 *ids, int n)
{
    int         i;
    int         m = 0;

    if (n <= 1)
        return n;
    qsort(ids, n, sizeof(int64), key_probe_id_cmp);
    for (i = 0; i < n; i++)
        if (m == 0 || ids[i] != ids[m - 1])
            ids[m++] = ids[i];
    return m;
}

/*
 * A correlated product whose right side is a bare node scan.  The scan
 * runs once a left row, as in the product's loop, with ctx->anchor_batch
 * set: a run that reaches the anchor's kept form records its ids instead
 * of querying (exec_scan_nodes), and a run that takes any other path
 * answers as it always does.  Each chunk's recorded rows are answered by
 * one query of the chunk's text over the union of their ids.  Nothing
 * inside the product writes, so the query reads what each row's own query
 * would have, under the same snapshot.  Rows leave in the loop's order: a
 * left row's right rows, then the next row's; a recorded row's nodes
 * ascending by id, each once, as its own query's index scan returned them.
 */
static CypherResultSet *
exec_cartesian_key_batch(CypherPlanNode *plan, CypherResultSet *left_rs,
                         CypherResultSet *rs, CypherExecContext *ctx)
{
    CypherPlanScanNodes *scan = (CypherPlanScanNodes *) plan->right_child;
    CypherResultSet *saved_feed = ctx->foreach_feed_rs;
    ScanAnchorBatch *saved_batch = ctx->anchor_batch;
    /* Allocated, not on the stack: see exec_call_subquery */
    CypherResultSet *single = palloc(sizeof(CypherResultSet));
    ScanAnchorBatch *ab = palloc0(sizeof(ScanAnchorBatch));
    int         slot_count = ctx->vars->count;
    int         cart_limit = plan->limit_hint;
    int         chunk = Min(left_rs->row_count, KEY_PROBE_BATCH_ROWS);
    CypherResultSet **ran = palloc(sizeof(CypherResultSet *) * chunk);
    int        *first = palloc(sizeof(int) * (chunk + 1));
    bool       *recorded = palloc(sizeof(bool) * chunk);
    int64      *mine = NULL;
    int         mine_cap = 0;
    int         base;
    bool        done = false;

    ab->scan = scan;
    for (base = 0; base < left_rs->row_count && !done; base += chunk)
    {
        int         n = Min(chunk, left_rs->row_count - base);
        int         nrec = 0;
        int         nhits = 0;
        int         r;
        CypherResultSet *batch_rs = NULL;
        KeyProbeHit *hits = NULL;

        if (ab->text)
            pfree(ab->text);
        ab->text = NULL;
        ab->nids = 0;

        /* Each row's run of the scan; a recorded row's ids are
         * ab->ids[first[r] .. first[r + 1]). */
        ctx->anchor_batch = ab;
        for (r = 0; r < n; r++)
        {
            cypher_rs_init(single);
            single->rows = &left_rs->rows[base + r];
            single->row_count = 1;
            ctx->foreach_feed_rs = single;
            ab->recorded = false;
            first[r] = ab->nids;
            ran[r] = cypher_exec_plan(plan->right_child, ctx);
            recorded[r] = ab->recorded;
            if (recorded[r])
                nrec++;
        }
        first[n] = ab->nids;
        ctx->anchor_batch = saved_batch;
        ctx->foreach_feed_rs = saved_feed;

        /* One query for the recorded rows: their ids, sorted and once. */
        if (nrec > 0 && ab->nids > 0)
        {
            int64      *u = palloc(sizeof(int64) * ab->nids);
            int         nu;
            int         ret;
            int         i;

            memcpy(u, ab->ids, sizeof(int64) * ab->nids);
            nu = key_probe_sort_unique(u, ab->nids);
            ret = scan_anchor_execute(ab->text, u, nu);
            pfree(u);
            if (ret == SPI_OK_SELECT)
            {
                nhits = (int) SPI_processed;
                hits = palloc(sizeof(KeyProbeHit) * Max(nhits, 1));
                for (i = 0; i < nhits; i++)
                {
                    bool        isnull;

                    hits[i].id = DatumGetInt64(
                        SPI_getbinval(SPI_tuptable->vals[i],
                                      SPI_tuptable->tupdesc, 1, &isnull));
                    hits[i].row = i;
                }
                batch_rs = palloc0(sizeof(CypherResultSet));
                cypher_rs_init(batch_rs);
                (void) scan_append_spi_rows(batch_rs, scan, slot_count, -1);
                SPI_freetuptable(SPI_tuptable);
                qsort(hits, nhits, sizeof(KeyProbeHit), key_probe_hit_cmp);
            }
        }
        key_probe_batch_rows += nrec;

        for (r = 0; r < n && !done; r++)
        {
            const CypherExecRow *left = &left_rs->rows[base + r];

            if (recorded[r])
            {
                int         cnt = first[r + 1] - first[r];
                int         m;
                int         i;

                if (cnt == 0 || batch_rs == NULL)
                    continue;
                if (cnt > mine_cap)
                {
                    mine_cap = Max(cnt, 8);
                    mine = mine ? repalloc(mine, sizeof(int64) * mine_cap)
                                : palloc(sizeof(int64) * mine_cap);
                }
                memcpy(mine, ab->ids + first[r], sizeof(int64) * cnt);
                m = key_probe_sort_unique(mine, cnt);
                for (i = 0; i < m; i++)
                {
                    KeyProbeHit key;
                    KeyProbeHit *hit;

                    key.id = mine[i];
                    /* cppcheck-suppress uninitvar ;
                     * the comparator reads only the key's id, which is set. */
                    hit = bsearch(&key, hits, nhits, sizeof(KeyProbeHit),
                                  key_probe_hit_cmp);
                    if (hit == NULL)
                        continue;
                    cartesian_add_combined(ctx, rs, left,
                                           &batch_rs->rows[hit->row],
                                           slot_count);
                    if (cart_limit > 0 && rs->row_count >= cart_limit)
                    {
                        done = true;
                        break;
                    }
                }
            }
            else if (ran[r] != NULL)
            {
                int         j;

                for (j = 0; j < ran[r]->row_count; j++)
                {
                    cartesian_add_combined(ctx, rs, left, &ran[r]->rows[j],
                                           slot_count);
                    if (cart_limit > 0 && rs->row_count >= cart_limit)
                    {
                        done = true;
                        break;
                    }
                }
            }
        }
        if (hits)
            pfree(hits);
    }

    if (ab->text)
        pfree(ab->text);
    if (ab->ids)
        pfree(ab->ids);
    pfree(ab);
    if (mine)
        pfree(mine);
    pfree(ran);
    pfree(first);
    pfree(recorded);
    return rs;
}

/*
 * A WITH's scope, sealed on its topmost node (with_scope_seal): null
 * every variable slot below scope_var_count that is not a name the WITH
 * hands on.  The WITH's Project writes its items into the low slots for
 * the DISTINCT and the rows above it inside the WITH, an aggregate's
 * fast paths do the same, and a variable the WITH drops keeps the value the
 * clauses below gave it; past the WITH's top nothing reads those, and a
 * clause that binds a dropped name again must not find them.
 *
 * In place: the rows a WITH's top returns are its own -- its Project's or
 * aggregate's, or the DISTINCT / ORDER BY / SKIP / LIMIT / WHERE views of
 * them; the planner keeps that Project or Aggregate under every seal it
 * does not release (check_scope_seals) -- and a second pass over the same
 * rows (an OPTIONAL MATCH's lent input) changes nothing.  A released seal
 * guards nothing above its WITH, whose Project the planner removed.  The
 * seal is applied where every node's rows leave the dispatcher, and after
 * exec_use_graph's direct call.  The CREATE-chain unroll runs only CREATE
 * nodes, never a WITH's top; the aggregate fast paths that read a WITH's
 * chain of operators in one pass never build its rows, and decide what is
 * bound from the plan.
 *
 * In a subquery expression's body the imported outer names are a base
 * layer (scope_import_base) and keep the feed's values through every WITH
 * (scope_fill_imports).
 */
static void
scope_fill_imports(CypherPlanNode *seal, CypherResultSet *rs,
                   CypherExecContext *ctx);

static void
cypher_exec_scope_seal(CypherPlanNode *plan, CypherResultSet *rs,
                       CypherExecContext *ctx)
{
    bool       *keep;
    int         i;
    int         s;

    /* A WITH's own Project or Aggregate, under its seal: the WHERE, ORDER
     * BY and DISTINCT of the WITH read its rows. */
    if (plan != NULL && plan->scope_seal_top != NULL &&
        plan->scope_seal_top != plan &&
        (plan->tag == CYP_PLAN_PROJECT || plan->tag == CYP_PLAN_AGGREGATE))
        scope_fill_imports(plan->scope_seal_top, rs, ctx);

    if (plan == NULL || !plan->scope_sealed || plan->scope_seal_released ||
        rs == NULL ||
        rs->row_count == 0 || plan->scope_var_count <= 0)
        return;

    keep = palloc0(plan->scope_var_count * sizeof(bool));
    for (i = 0; i < plan->scope_keep_count; i++)
        if (plan->scope_keep[i] >= 0 &&
            plan->scope_keep[i] < plan->scope_var_count)
            keep[plan->scope_keep[i]] = true;

    for (i = 0; i < rs->row_count; i++)
    {
        CypherExecRow *row = &rs->rows[i];
        int         lim = Min(row->slot_count, plan->scope_var_count);

        for (s = 0; s < lim; s++)
            if (!keep[s] && !row->nulls[s])
            {
                row->values[s] = (Datum) 0;
                row->nulls[s] = true;
            }
    }
    pfree(keep);
    scope_fill_imports(plan, rs, ctx);
}

/*
 * The base layer of a subquery expression's body: the outer names it
 * imports (slots below scope_import_count) hold the feed's values in
 * every row a WITH of the body builds.  A WITH's Project writes its items
 * at the low positions before each alias into its own slot, and an
 * aggregating WITH builds rows of its own items only (one even over no
 * input), so either may leave an import's slot holding another item's
 * value, or nothing.  No clause of the body binds an imported name again
 * (the analyzer refuses it), so the feed's value is the only one; it is
 * written whatever the row holds.  The feed is the body's one-row input
 * (a FOREACH inside the body feeds rows that carry the same values).
 */
static void
scope_fill_imports(CypherPlanNode *seal, CypherResultSet *rs,
                   CypherExecContext *ctx)
{
    CypherExecRow *feed;
    int         i;
    int         s;

    if (seal == NULL || !seal->scope_import_base ||
        seal->scope_seal_released || seal->scope_import_count <= 0 ||
        rs == NULL || rs->row_count == 0 || ctx == NULL ||
        ctx->foreach_feed_rs == NULL || ctx->foreach_feed_rs->row_count <= 0)
        return;

    feed = &ctx->foreach_feed_rs->rows[0];
    for (i = 0; i < rs->row_count; i++)
    {
        CypherExecRow *row = &rs->rows[i];
        int         lim = Min(Min(row->slot_count, feed->slot_count),
                              seal->scope_import_count);

        for (s = 0; s < lim; s++)
        {
            row->values[s] = feed->values[s];
            row->nulls[s] = feed->nulls[s];
        }
    }
}

/* Internal dispatch without profiling */
static CypherResultSet *
cypher_exec_plan_inner(CypherPlanNode *plan, CypherExecContext *ctx)
{
    switch (plan->tag)
    {
        case CYP_PLAN_SCAN_NODES:
            return exec_scan_nodes((CypherPlanScanNodes *) plan, ctx);

        case CYP_PLAN_EXPAND:
            return exec_expand((CypherPlanExpand *) plan, ctx);

        case CYP_PLAN_VAR_EXPAND:
            return exec_var_expand((CypherPlanVarExpand *) plan, ctx);

        case CYP_PLAN_FILTER:
            return exec_filter((CypherPlanFilter *) plan, ctx);

        case CYP_PLAN_PROJECT:
            return exec_project((CypherPlanProject *) plan, ctx);

        case CYP_PLAN_AGGREGATE:
            return exec_aggregate((CypherPlanAggregate *) plan, ctx);

        case CYP_PLAN_SORT:
            return exec_sort((CypherPlanSort *) plan, ctx);

        case CYP_PLAN_SKIP:
            return exec_skip((CypherPlanSkip *) plan, ctx);

        case CYP_PLAN_LIMIT:
            return exec_limit((CypherPlanLimit *) plan, ctx);

        case CYP_PLAN_DISTINCT:
            return exec_distinct(plan, ctx);

        case CYP_PLAN_PATH_SELECT:
            return exec_path_select((CypherPlanPathSelect *) plan, ctx);

        case CYP_PLAN_UNWIND:
            return exec_unwind((CypherPlanUnwind *) plan, ctx);

        case CYP_PLAN_LOAD_CSV:
            return exec_load_csv((CypherPlanLoadCsv *) plan, ctx);

        case CYP_PLAN_LOAD_JSONL:
            return exec_load_jsonl((CypherPlanLoadJsonl *) plan, ctx);

        case CYP_PLAN_UNION:
            return exec_union((CypherPlanUnion *) plan, ctx);

        /* CALL uses the same publish idiom as the write tags further
         * down this switch (CYP_PLAN_CREATE_NODE and its siblings)
         * rather than returning directly, because a procedure body is
         * arbitrary and may write
         * (apoc.create.*, apoc.merge.*, any user procedure), so its rows
         * must be published to the snapshot later clauses read, exactly
         * as CREATE's are, or a MATCH after CALL ... YIELD ... WITH
         * would not see the row the procedure wrote.  Unconditional
         * because the engine cannot know whether an arbitrary body
         * wrote -- the same
         * conservative default the planner uses in treating every CALL
         * as mutating.  (CommandCounterIncrement short-circuits when the
         * command id went unused, so a read-only procedure costs
         * nothing.) */
        case CYP_PLAN_CALL:
        {
            CypherResultSet *wrs = exec_call((CypherPlanCall *) plan, ctx);
            CommandCounterIncrement();
            PopActiveSnapshot();
            PushActiveSnapshot(GetTransactionSnapshot());
            return wrs;
        }

        case CYP_PLAN_FOREACH:
            return exec_foreach((CypherPlanForeach *) plan, ctx);

        case CYP_PLAN_CALL_SUBQUERY:
            return exec_call_subquery((CypherPlanCallSubquery *) plan, ctx);

        case CYP_PLAN_WHEN_ELSE:
            return exec_when_else((CypherPlanWhenElse *) plan, ctx);

        case CYP_PLAN_ANN_SEARCH:
            return exec_ann_search((CypherPlanAnnSearch *) plan, ctx);

        case CYP_PLAN_FOREACH_INPUT:
            /*
             * Anchor node for FOREACH inner plans.  Returns the foreach
             * feed row (via the NULL-child fallback in cypher_exec_plan)
             * so that MATCH inside FOREACH sees the iteration variable
             * through a Cartesian product join.
             */
            return cypher_exec_plan(plan->child, ctx);

        case CYP_PLAN_EMPTY:
        {
            /* Dead-predicate elimination: return empty result set.
             * Used when WHERE clause is trivially false (e.g. WHERE false,
             * WHERE 1=0).  Avoids executing any SPI calls or node scans. */
            CypherResultSet *empty_rs = palloc0(sizeof(CypherResultSet));
            cypher_rs_init(empty_rs);
            return empty_rs;
        }

        case CYP_PLAN_PRODUCE_RESULTS:
            return exec_produce_results((CypherPlanProduceResults *) plan, ctx);

        case CYP_PLAN_OPTIONAL:
        {
            /*
             * OPTIONAL MATCH: left outer join.
             * child = input rows (from preceding MATCH)
             * right_child = full optional pattern (includes input plan)
             *
             * For each input row, if the optional pattern produced matching
             * rows, emit them. Otherwise, emit the input row with NULLs
             * for the optional variables.
             */
            CypherResultSet *input_rs = cypher_exec_plan(plan->child, ctx);
            CypherResultSet *matched_rs;
            CypherResultSet *rs;
            const CypherPlanNode *saved_lent_node = ctx->lent_node;
            CypherResultSet *saved_lent_rs = ctx->lent_rs;

            /* A clause before this one that produced no rows leaves
             * nothing to extend: no rows, and the pattern is not run.
             * Only an OPTIONAL MATCH with no clause before it (no input
             * plan) starts from the one empty row below. */
            if (plan->child != NULL &&
                (input_rs == NULL || input_rs->row_count == 0))
            {
                rs = palloc0(sizeof(CypherResultSet));
                cypher_rs_init(rs);
                return rs;
            }

            /* The right branch holds the same input node: lend it the
             * rows instead of running the input again. */
            if (plan->child != NULL && input_rs != NULL)
            {
                ctx->lent_node = plan->child;
                ctx->lent_rs = input_rs;
            }
            matched_rs = cypher_exec_plan(plan->right_child, ctx);
            ctx->lent_node = saved_lent_node;
            ctx->lent_rs = saved_lent_rs;
            int slot_count;
            int i;

            rs = palloc0(sizeof(CypherResultSet));
            cypher_rs_init(rs);
            slot_count = ctx->vars->count;

            /*
             * When OPTIONAL MATCH is the first clause (no preceding MATCH),
             * input_rs is NULL. Synthesize a single seed row of all nulls
             * so the left-outer-join logic emits one null row when nothing
             * matches.
             */
            if (input_rs == NULL || input_rs->row_count == 0)
            {
                if (matched_rs != NULL && matched_rs->row_count > 0)
                {
                    /* Optional pattern matched — return matched rows */
                    return matched_rs;
                }
                else
                {
                    /* Nothing matched — emit one all-null row */
                    CypherExecRow null_row;
                    cypher_row_init(&null_row, slot_count);
                    cypher_rs_add_row(rs, &null_row);
                    return rs;
                }
            }

            /* Hash join: the nested loop below costs O(input × matched
             * × slots) field reads.  Build a hash on input rows keyed by
             * their non-null entity _id tuple; then iterate matched rows
             * once, probing the hash.  O(input + matched × probe).
             *
             * Eligibility: input has > 1 row AND there is at least one
             * "input slot" (a slot non-null in input_rs[0] that holds a
             * JSONB with an _id field).  When false, fall through to
             * the nested loop. */
            int  *input_slot_idxs = NULL;
            int   n_input_slots = 0;
            bool  use_hash = false;

            if (input_rs->row_count > 1 && matched_rs != NULL && matched_rs->row_count > 0)
            {
                CypherExecRow *seed = &input_rs->rows[0];
                /* Join only on real variable slots.  An aggregating WITH
                 * dual-writes each grouping key to its variable slot AND to a
                 * sequential agg-output slot at index >= ctx->vars->count (used
                 * for column rendering).  Downstream Expand/Cartesian rows are
                 * sized to ctx->vars->count and never reproduce those extra
                 * slots, so including them in the join key would mis-key every
                 * probe and null-extend all rows (a sum or count over the
                 * optional pattern would answer 0 once the WITH produced
                 * more than one group). */
                int seed_join_slots = seed->slot_count;
                if (seed_join_slots > ctx->vars->count)
                    seed_join_slots = ctx->vars->count;
                input_slot_idxs = palloc(sizeof(int) *
                                         (seed_join_slots > 0 ? seed_join_slots : 1));
                bool seed_has_scalar = false;

                for (i = 0; i < seed_join_slots; i++)
                {
                    if (seed->nulls[i])
                        continue;
                    /* Probe for _id; if present, slot is an entity. */
                    Datum d = cypher_jsonb_get_field(seed->values[i], PDB_KEY_SYS_ID);
                    if (DatumGetPointer(d) != NULL)
                        input_slot_idxs[n_input_slots++] = i;
                    else
                        seed_has_scalar = true;
                }
                /* The hash key is the entity ids only.  An input that also
                 * carries a SCALAR (UNWIND [..] AS pid, WITH a, a.x AS v)
                 * can have two rows with equal entities and different
                 * scalars; keyed on entities alone, each matched row would
                 * attach to BOTH input rows and the merge would keep the
                 * input's scalar with the other row's optional bindings
                 * (UNWIND [1, 999] AS pid OPTIONAL MATCH (p {id: pid})
                 * would return p for 999).  Such inputs take the nested
                 * loop, which compares every slot by value. */
                if (n_input_slots > 0 && n_input_slots <= 8 && !seed_has_scalar)
                    use_hash = true;
                /* Stricter eligibility: every input row must have all
                 * candidate slots non-null and entity-shaped.  Chained
                 * OPTIONAL MATCH produces rows where some earlier optional
                 * variables are null; the hash path needs a consistent
                 * shape across all input rows or it would miss matches
                 * (mis-key on null-slot rows, causing the unmatched
                 * fallback to fire when a real match exists). */
                if (use_hash)
                {
                    for (int ri = 1; ri < input_rs->row_count && use_hash; ri++)
                    {
                        CypherExecRow *r = &input_rs->rows[ri];
                        for (int s = 0; s < n_input_slots; s++)
                        {
                            int sl = input_slot_idxs[s];
                            if (sl >= r->slot_count || r->nulls[sl])
                            {
                                use_hash = false;
                                break;
                            }
                            Datum d = cypher_jsonb_get_field(r->values[sl], PDB_KEY_SYS_ID);
                            if (DatumGetPointer(d) == NULL)
                            {
                                use_hash = false;
                                break;
                            }
                        }
                    }
                }
            }

            if (use_hash)
            {
                /* Key layout: int64[n_input_slots], padded with zeros. */
                #define OPT_HJ_MAX_SLOTS 8
                typedef struct OptHJEntry
                {
                    int64  key[OPT_HJ_MAX_SLOTS];
                    int    next;       /* head of input-index linked list */
                } OptHJEntry;

                /* Two arrays: hash table + chain storage.  The chain stores
                 * (input_row_index, next_in_chain) so duplicate keys map to
                 * multiple input rows. */
                typedef struct OptHJChain
                {
                    int  input_idx;
                    int  next;         /* -1 terminates */
                } OptHJChain;

                HASHCTL hash_ctl;
                HTAB *ht;
                OptHJChain *chain = palloc(sizeof(OptHJChain) * input_rs->row_count);
                bool *matched_flag = palloc0(sizeof(bool) * input_rs->row_count);
                int64 key_buf[OPT_HJ_MAX_SLOTS];

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64) * OPT_HJ_MAX_SLOTS;
                hash_ctl.entrysize = sizeof(OptHJEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                ht = hash_create("opt_match_inputs",
                                  input_rs->row_count > 16 ? input_rs->row_count : 16,
                                  &hash_ctl,
                                  HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

                /* Build phase: insert each input row into the hash. */
                for (i = 0; i < input_rs->row_count; i++)
                {
                    CypherExecRow *inp = &input_rs->rows[i];
                    bool ok = true;
                    int s;
                    memset(key_buf, 0, sizeof(key_buf));
                    for (s = 0; s < n_input_slots; s++)
                    {
                        int sl = input_slot_idxs[s];
                        if (sl >= inp->slot_count || inp->nulls[sl])
                        { ok = false; break; }
                        Datum d = cypher_jsonb_get_field(inp->values[sl], PDB_KEY_SYS_ID);
                        if (DatumGetPointer(d) == NULL)
                        { ok = false; break; }
                        key_buf[s] = cypher_jsonb_to_int64(d);
                    }
                    if (!ok)
                    {
                        /* This row doesn't have the expected entity shape —
                         * mark as unmatched; the null-extended form is
                         * emitted for it after the probe phase. */
                        chain[i].input_idx = i;
                        chain[i].next = -1;
                        continue;
                    }
                    bool found;
                    OptHJEntry *ent = (OptHJEntry *) hash_search(ht, key_buf,
                                                                 HASH_ENTER, &found);
                    if (!found)
                        ent->next = -1;
                    chain[i].input_idx = i;
                    chain[i].next = ent->next;
                    ent->next = i;
                }

                /* Probe phase: for each matched row, build the key and
                 * walk the input chain emitting merged rows. */
                for (int j = 0; j < matched_rs->row_count; j++)
                {
                    CypherExecRow *mat = &matched_rs->rows[j];
                    int s;
                    bool ok = true;
                    memset(key_buf, 0, sizeof(key_buf));
                    for (s = 0; s < n_input_slots; s++)
                    {
                        int sl = input_slot_idxs[s];
                        if (sl >= mat->slot_count || mat->nulls[sl])
                        { ok = false; break; }
                        Datum d = cypher_jsonb_get_field(mat->values[sl], PDB_KEY_SYS_ID);
                        if (DatumGetPointer(d) == NULL)
                        { ok = false; break; }
                        key_buf[s] = cypher_jsonb_to_int64(d);
                    }
                    if (!ok)
                        continue;

                    bool found;
                    OptHJEntry *ent = (OptHJEntry *) hash_search(ht, key_buf,
                                                                 HASH_FIND, &found);
                    if (!found)
                        continue;
                    for (int link = ent->next; link != -1; link = chain[link].next)
                    {
                        CypherExecRow *inp = &input_rs->rows[chain[link].input_idx];
                        CypherExecRow merged;
                        int m;
                        cypher_row_init(&merged, slot_count);
                        for (m = 0; m < slot_count; m++)
                        {
                            if (m < inp->slot_count && !inp->nulls[m])
                            {
                                merged.values[m] = inp->values[m];
                                merged.nulls[m] = false;
                            }
                            else if (m < mat->slot_count)
                            {
                                merged.values[m] = mat->values[m];
                                merged.nulls[m] = mat->nulls[m];
                            }
                        }
                        cypher_rs_add_row(rs, &merged);
                        matched_flag[chain[link].input_idx] = true;
                    }
                }

                /* Emit null-extended rows for unmatched inputs. */
                for (i = 0; i < input_rs->row_count; i++)
                {
                    if (matched_flag[i])
                        continue;
                    CypherExecRow *inp = &input_rs->rows[i];
                    CypherExecRow null_row;
                    int k;
                    cypher_row_init(&null_row, slot_count);
                    for (k = 0; k < inp->slot_count && k < slot_count; k++)
                    {
                        null_row.values[k] = inp->values[k];
                        null_row.nulls[k] = inp->nulls[k];
                    }
                    cypher_rs_add_row(rs, &null_row);
                }

                hash_destroy(ht);
                pfree(chain);
                pfree(matched_flag);
                pfree(input_slot_idxs);
                return rs;
            }
            if (input_slot_idxs)
                pfree(input_slot_idxs);

            /* Fallback: the O(input × matched × slots) nested loop.
             * Handles the inputs the hash path does not take (no input
             * entity slots, single-row inputs where the build overhead
             * isn't worth it, > OPT_HJ_MAX_SLOTS entity slots, an input
             * that carries a scalar, a row whose slots are null or not
             * entities). */
            for (i = 0; i < input_rs->row_count; i++)
            {
                CypherExecRow *inp = &input_rs->rows[i];
                bool found_match = false;
                int j;

                CHECK_FOR_INTERRUPTS();

                /* Check if any matched row contains this input row's values */
                if (matched_rs != NULL)
                {
                    for (j = 0; j < matched_rs->row_count; j++)
                    {
                        CypherExecRow *mat = &matched_rs->rows[j];
                        bool matches = true;
                        int k;

                        if (j % 1000 == 0)
                            CHECK_FOR_INTERRUPTS();

                        /* Check that all non-null input slots match */
                        for (k = 0; k < inp->slot_count && k < mat->slot_count; k++)
                        {
                            if (inp->nulls[k])
                                continue;
                            if (mat->nulls[k])
                            {
                                matches = false;
                                break;
                            }
                            /* Compare by _id when both are entities; any
                             * other pair (a scalar such as an UNWIND value,
                             * a list, a map) by VALUE.  Skipping non-entity
                             * slots would let a matched row for one UNWIND
                             * value merge onto every other input row. */
                            {
                                Datum id_a = cypher_jsonb_get_field(inp->values[k], PDB_KEY_SYS_ID);
                                Datum id_b = cypher_jsonb_get_field(mat->values[k], PDB_KEY_SYS_ID);

                                if (DatumGetPointer(id_a) && DatumGetPointer(id_b))
                                {
                                    int64 a_id = cypher_jsonb_to_int64(id_a);
                                    int64 b_id = cypher_jsonb_to_int64(id_b);
                                    if (a_id != b_id)
                                    {
                                        matches = false;
                                        break;
                                    }
                                }
                                else if (!DatumGetPointer(id_a) && !DatumGetPointer(id_b) &&
                                         cypher_jsonb_compare(inp->values[k],
                                                              mat->values[k]) != 0)
                                {
                                    /* Neither side is an entity: true
                                     * scalars, compared by value.  A pair
                                     * where only ONE side carries _id is
                                     * an entity against its re-scanned
                                     * form with the properties stripped:
                                     * it is not compared, since comparing
                                     * the two by value would lose real
                                     * matches. */
                                    matches = false;
                                    break;
                                }
                            }
                        }

                        if (matches)
                        {
                            /* Merge: for each slot, prefer the input row's value
                             * (which has full properties from the first MATCH) over
                             * the matched row's value (which may have stripped JSONB
                             * from the re-scan). Only use matched row for slots that
                             * are NULL in the input (i.e., the new optional variables). */
                            CypherExecRow merged;
                            int m;
                            cypher_row_init(&merged, slot_count);
                            for (m = 0; m < slot_count; m++)
                            {
                                /* Input row has this slot with full data → use it */
                                if (m < inp->slot_count && !inp->nulls[m])
                                {
                                    merged.values[m] = inp->values[m];
                                    merged.nulls[m] = false;
                                }
                                /* Matched row has this slot (new optional var) → use it */
                                else if (m < mat->slot_count)
                                {
                                    merged.values[m] = mat->values[m];
                                    merged.nulls[m] = mat->nulls[m];
                                }
                            }
                            cypher_rs_add_row(rs, &merged);
                            found_match = true;
                        }
                    }
                }

                if (!found_match)
                {
                    /* Emit input row with NULLs for optional slots */
                    CypherExecRow null_row;
                    int k;

                    cypher_row_init(&null_row, slot_count);
                    for (k = 0; k < inp->slot_count && k < slot_count; k++)
                    {
                        null_row.values[k] = inp->values[k];
                        null_row.nulls[k] = inp->nulls[k];
                    }
                    cypher_rs_add_row(rs, &null_row);
                }
            }

            return rs;
        }

        case CYP_PLAN_CARTESIAN:
        {
            /* Cartesian product.  Two execution shapes:
             *
             *  - Independent (default): materialize left × right and emit
             *    every pair.
             *  - Correlated NL (when the planner marks correlated_nl):
             *    the right side filters by a variable bound by the left
             *    subtree, so loop over left and re-execute right per row
             *    with ctx->foreach_feed_rs pointing at the current left
             *    row.  Existing inline-prop / scan_where_expr resolution
             *    already reads from foreach_feed_rs to substitute the
             *    correlated values into an indexed-lookup SQL — turns
             *    O(N²) scans into O(N) point lookups.
             *
             * limit_hint provides early termination for either shape. */
            CypherPlanCartesian *cart = (CypherPlanCartesian *) plan;
            CypherResultSet *left_rs;
            CypherResultSet *rs;
            int i;
            int slot_count;
            int cart_limit = plan->limit_hint;  /* -1 = unlimited */
            bool done = false;

            left_rs = cypher_exec_plan(plan->child, ctx);
            rs = palloc0(sizeof(CypherResultSet));
            cypher_rs_init(rs);
            slot_count = ctx->vars->count;

            if (left_rs == NULL)
                return rs;

            /* A bare node scan on the right: its key probes are batched
             * (exec_cartesian_key_batch).  Not under PROFILE, whose
             * per-operator rows would then count the batch's, nor for a
             * sealed scan, whose seal reads the feed row. */
            if (cart->correlated_nl && plexaridb_batch_key_probes &&
                !ctx->profiling && plan->right_child != NULL &&
                plan->right_child->tag == CYP_PLAN_SCAN_NODES &&
                plan->right_child->child == NULL &&
                plan->right_child->right_child == NULL &&
                !plan->right_child->scope_sealed &&
                left_rs->row_count > 1)
                return exec_cartesian_key_batch(plan, left_rs, rs, ctx);

            if (cart->correlated_nl)
            {
                CypherResultSet *saved_feed = ctx->foreach_feed_rs;
                /* Allocated, not on the stack: see exec_call_subquery */
                CypherResultSet *single = palloc(sizeof(CypherResultSet));

                for (i = 0; i < left_rs->row_count && !done; i++)
                {
                    CypherResultSet *right_rs_i;
                    int j;

                    /* Build a single-row feed slice for the right subtree. */
                    cypher_rs_init(single);
                    single->rows = &left_rs->rows[i];
                    single->row_count = 1;
                    ctx->foreach_feed_rs = single;

                    right_rs_i = cypher_exec_plan(plan->right_child, ctx);
                    if (right_rs_i == NULL)
                        continue;

                    for (j = 0; j < right_rs_i->row_count; j++)
                    {
                        CypherExecRow combined;
                        int k;

                        CHECK_FOR_INTERRUPTS();

                        cypher_row_init(&combined, slot_count);

                        for (k = 0;
                             k < left_rs->rows[i].slot_count && k < slot_count;
                             k++)
                        {
                            if (!left_rs->rows[i].nulls[k])
                            {
                                combined.values[k] = left_rs->rows[i].values[k];
                                combined.nulls[k] = false;
                            }
                        }
                        for (k = 0;
                             k < right_rs_i->rows[j].slot_count
                                 && k < slot_count;
                             k++)
                        {
                            if (!right_rs_i->rows[j].nulls[k])
                            {
                                if (!combined.nulls[k])
                                    cartesian_check_slot(ctx, k,
                                        combined.values[k],
                                        right_rs_i->rows[j].values[k]);
                                combined.values[k] = right_rs_i->rows[j].values[k];
                                combined.nulls[k] = false;
                            }
                        }
                        cypher_rs_add_row(rs, &combined);

                        if (cart_limit > 0 && rs->row_count >= cart_limit)
                        {
                            done = true;
                            break;
                        }
                    }
                }
                ctx->foreach_feed_rs = saved_feed;
                return rs;
            }
            else
            {
                CypherResultSet *right_rs =
                    cypher_exec_plan(plan->right_child, ctx);
                int j;

                if (right_rs == NULL)
                    return rs;

                for (i = 0; i < left_rs->row_count && !done; i++)
                {
                    for (j = 0; j < right_rs->row_count; j++)
                    {
                        CypherExecRow combined;
                        int k;

                        CHECK_FOR_INTERRUPTS();

                        cypher_row_init(&combined, slot_count);

                        for (k = 0;
                             k < left_rs->rows[i].slot_count && k < slot_count;
                             k++)
                        {
                            if (!left_rs->rows[i].nulls[k])
                            {
                                combined.values[k] = left_rs->rows[i].values[k];
                                combined.nulls[k] = false;
                            }
                        }
                        for (k = 0;
                             k < right_rs->rows[j].slot_count && k < slot_count;
                             k++)
                        {
                            if (!right_rs->rows[j].nulls[k])
                            {
                                if (!combined.nulls[k])
                                    cartesian_check_slot(ctx, k,
                                        combined.values[k],
                                        right_rs->rows[j].values[k]);
                                combined.values[k] = right_rs->rows[j].values[k];
                                combined.nulls[k] = false;
                            }
                        }

                        cypher_rs_add_row(rs, &combined);

                        if (cart_limit > 0 && rs->row_count >= cart_limit)
                        {
                            done = true;
                            break;
                        }
                    }
                }
                return rs;
            }
        }

        /* Write operations: advance command counter and refresh the active
         * snapshot after each write so subsequent read-only SPI_execute calls
         * can see the changes (read-your-own-writes within CREATE...WITH...MATCH).
         * SPI_execute with read_only=true uses GetActiveSnapshot(), so a
         * fresh snapshot reflecting the new command counter must be pushed. */
        case CYP_PLAN_CREATE_NODE:
        {
            CypherResultSet *wrs = exec_create_node((CypherPlanCreateNode *) plan, ctx);
            CommandCounterIncrement();
            PopActiveSnapshot();
            PushActiveSnapshot(GetTransactionSnapshot());
            /* The clause's flush: re-read what it wrote. */
            cypher_scope_check_written(ctx);
            return wrs;
        }

        case CYP_PLAN_CREATE_EDGE:
        {
            CypherResultSet *wrs = exec_create_edge((CypherPlanCreateEdge *) plan, ctx);
            CommandCounterIncrement();
            PopActiveSnapshot();
            PushActiveSnapshot(GetTransactionSnapshot());
            /* The clause's flush: re-read what it wrote. */
            cypher_scope_check_written(ctx);
            return wrs;
        }

        case CYP_PLAN_DELETE_NODE:
        case CYP_PLAN_DETACH_DELETE:
        {
            CypherResultSet *wrs = exec_delete((CypherPlanDelete *) plan, ctx);
            CommandCounterIncrement();
            PopActiveSnapshot();
            PushActiveSnapshot(GetTransactionSnapshot());
            /* The clause's flush: re-read what it wrote. */
            cypher_scope_check_written(ctx);
            return wrs;
        }

        case CYP_PLAN_SET_PROPERTY:
        {
            CypherResultSet *wrs = exec_set_property((CypherPlanSetProp *) plan, ctx);
            CommandCounterIncrement();
            PopActiveSnapshot();
            PushActiveSnapshot(GetTransactionSnapshot());
            /* The clause's flush: re-read what it wrote. */
            cypher_scope_check_written(ctx);
            return wrs;
        }

        case CYP_PLAN_SET_LABELS:
        {
            CypherResultSet *wrs = exec_set_labels((CypherPlanSetLabels *) plan, ctx);
            CommandCounterIncrement();
            PopActiveSnapshot();
            PushActiveSnapshot(GetTransactionSnapshot());
            /* The clause's flush: re-read what it wrote. */
            cypher_scope_check_written(ctx);
            return wrs;
        }

        case CYP_PLAN_REMOVE_PROPERTY:
        {
            CypherResultSet *wrs = exec_remove_property((CypherPlanRemoveProp *) plan, ctx);
            CommandCounterIncrement();
            PopActiveSnapshot();
            PushActiveSnapshot(GetTransactionSnapshot());
            /* The clause's flush: re-read what it wrote. */
            cypher_scope_check_written(ctx);
            return wrs;
        }

        case CYP_PLAN_REMOVE_LABELS:
        {
            CypherResultSet *wrs = exec_remove_labels((CypherPlanRemoveLabels *) plan, ctx);
            CommandCounterIncrement();
            PopActiveSnapshot();
            PushActiveSnapshot(GetTransactionSnapshot());
            /* The clause's flush: re-read what it wrote. */
            cypher_scope_check_written(ctx);
            return wrs;
        }

        case CYP_PLAN_MERGE_NODE:
        {
            CypherResultSet *wrs = exec_merge_node((CypherPlanMergeNode *) plan, ctx);
            CommandCounterIncrement();
            PopActiveSnapshot();
            PushActiveSnapshot(GetTransactionSnapshot());
            /* The clause's flush: re-read what it wrote. */
            cypher_scope_check_written(ctx);
            return wrs;
        }

        case CYP_PLAN_CREATE_CONSTRAINT:
            return exec_create_constraint(
                (CypherPlanCreateConstraint *) plan, ctx);

        case CYP_PLAN_DROP_CONSTRAINT:
            return exec_drop_constraint(
                (CypherPlanDropConstraint *) plan, ctx);

        case CYP_PLAN_SHOW_CONSTRAINTS:
            return exec_show_constraints(
                (CypherPlanShowConstraints *) plan, ctx);

        case CYP_PLAN_SHOW_TRANSACTIONS:
            return exec_show_transactions(
                (CypherPlanShowTransactions *) plan, ctx);

        case CYP_PLAN_TERMINATE_TRANSACTIONS:
            return exec_terminate_transactions(
                (CypherPlanTerminateTransactions *) plan, ctx);

        case CYP_PLAN_CREATE_INDEX:
            return exec_create_index(
                (CypherPlanCreateIndex *) plan, ctx);

        case CYP_PLAN_DROP_INDEX:
            return exec_drop_index(
                (CypherPlanDropIndex *) plan, ctx);

        case CYP_PLAN_SHOW_INDEXES:
            return exec_show_indexes(
                (CypherPlanShowIndexes *) plan, ctx);

        case CYP_PLAN_SHOW_FUNCTIONS:
            return exec_show_functions(
                (CypherPlanShowFunctions *) plan, ctx);

        case CYP_PLAN_SHOW_PROCEDURES:
            return exec_show_procedures(
                (CypherPlanShowProcedures *) plan, ctx);

        case CYP_PLAN_SHOW_SETTINGS:
            return exec_show_settings(
                (CypherPlanShowSettings *) plan, ctx);

        case CYP_PLAN_CREATE_DATABASE:
            return exec_create_database(
                (CypherPlanCreateDatabase *) plan, ctx);

        case CYP_PLAN_DROP_DATABASE:
            return exec_drop_database(
                (CypherPlanDropDatabase *) plan, ctx);

        case CYP_PLAN_SHOW_DATABASES:
            return exec_show_databases(
                (CypherPlanShowDatabases *) plan, ctx);

        case CYP_PLAN_CREATE_PROCEDURE:
            return exec_create_procedure(
                (CypherPlanCreateProcedure *) plan, ctx);

        case CYP_PLAN_DROP_PROCEDURE:
            return exec_drop_procedure(
                (CypherPlanDropProcedure *) plan, ctx);

        case CYP_PLAN_ANALYZE_GRAPH:
            return exec_analyze_graph(
                (CypherPlanAnalyzeGraph *) plan, ctx);

        case CYP_PLAN_USE_GRAPH:
            return exec_use_graph(
                (CypherPlanUseGraph *) plan, ctx);

        default:
            ereport(ERROR,
                    (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                     errmsg("cypher_exec: unsupported plan node type %d",
                            plan->tag),
                     PDB_ERRDETAIL(PDB_ERR_UNSUPPORTED_FEATURE)));
            return NULL;
    }
}

/* Error context callback for stack traces.
 * PostgreSQL calls this when building an error to append CONTEXT info. */
void
cypher_error_context_callback(void *arg)
{
    CypherExecContext *ctx = (CypherExecContext *) arg;
    char *trace;

    if (ctx->error_stack_depth <= 0)
        return;

    trace = cypher_error_stack_trace(ctx);
    errcontext("Cypher query stack trace: %s (depth %d)",
               trace, ctx->error_stack_depth);
    pfree(trace);
}

/*
 * A node's rows, refreshed from what the statement wrote while it ran
 * (`mark`: where the written set's journal stood when it started): a node
 * that wrote, or one above a write, gives every row the value last
 * published for each node and relationship it holds (in a slot, a path, a
 * list or a map), so every later read sees the write -- rows held across
 * the write included (a join's other input, a collected list).
 */
static void
exec_plan_refresh(CypherExecContext *ctx, int mark, CypherResultSet *result)
{
    if (result != NULL && written_mark(ctx->written) > mark)
        cypher_rs_refresh_written(ctx, result);
}

/* Public entry point with profiling support */
CypherResultSet *
cypher_exec_plan(CypherPlanNode *plan, CypherExecContext *ctx)
{
    CypherResultSet *result;
    int         written_at;

    /* Before anything below runs a plan node, which can reach this
     * function again. */
    check_stack_depth();

    if (plan == NULL)
    {
        if (ctx->foreach_feed_rs != NULL)
            return ctx->foreach_feed_rs;
        return NULL;
    }

    /* An OPTIONAL MATCH's input, reached again from its right branch:
     * the rows it already gave, each row's arrays copied so the branch
     * cannot change the ones the join reads. */
    if (plan == ctx->lent_node && ctx->lent_rs != NULL)
    {
        CypherResultSet *src = ctx->lent_rs;
        CypherResultSet *copy = palloc0(sizeof(CypherResultSet));
        int         i;

        cypher_rs_init(copy);
        if (src->row_count > 0)
            cypher_rs_reserve(copy, src->row_count);
        for (i = 0; i < src->row_count; i++)
        {
            CypherExecRow r = cypher_row_copy(&src->rows[i]);

            cypher_rs_add_row(copy, &r);
        }
        copy->pre_sorted = src->pre_sorted;
        optional_inputs_reused++;
        return copy;
    }

    CHECK_FOR_INTERRUPTS();

    /* Iteratively unroll deep CREATE_NODE/CREATE_EDGE chains so a
     * sequential CREATE with hundreds of clauses doesn't recurse
     * through cypher_exec_plan once per clause, which would exhaust
     * the C stack.  Only kicks in when the chain is
     * long enough to matter; shorter chains fall through to the
     * normal recursive path.  Profiling, error stack, and depth
     * tracking are handled by the wrapping recursive call below
     * after this plan is replaced with the deepest non-CREATE
     * ancestor. */
    if (plan->tag == CYP_PLAN_CREATE_NODE ||
        plan->tag == CYP_PLAN_CREATE_EDGE)
    {
        CypherPlanNode *walk = plan;
        int chain_len = 0;
        while (walk &&
               (walk->tag == CYP_PLAN_CREATE_NODE ||
                walk->tag == CYP_PLAN_CREATE_EDGE))
        {
            walk = walk->child;
            chain_len++;
        }

        if (chain_len >= 16)
        {
            CypherPlanNode **stack;
            CypherResultSet *rs;
            int i;

            stack = palloc(chain_len * sizeof(CypherPlanNode *));
            walk = plan;
            for (i = 0; i < chain_len; i++)
            {
                stack[i] = walk;
                walk = walk->child;
            }

            /* walk now points to the deepest non-CREATE child (or NULL).
             * Run it once to get the initial input rowset.  If NULL,
             * synthesize an empty single-row rs (matching exec_create_node's
             * NULL-child fallback). */
            if (walk != NULL)
                rs = cypher_exec_plan(walk, ctx);
            else if (ctx->foreach_feed_rs != NULL)
                rs = ctx->foreach_feed_rs;
            else
            {
                CypherExecRow empty;
                rs = palloc0(sizeof(CypherResultSet));
                cypher_rs_init(rs);
                cypher_row_init(&empty, ctx->vars->count > 0 ? ctx->vars->count : 1);
                cypher_rs_add_row(rs, &empty);
            }

            /* Apply each CREATE from deepest to shallowest. */
            for (i = chain_len - 1; i >= 0; i--)
            {
                CypherPlanNode *n = stack[i];
                CHECK_FOR_INTERRUPTS();
                if (n->tag == CYP_PLAN_CREATE_NODE)
                    rs = apply_create_node_to_rs(
                        (CypherPlanCreateNode *) n, ctx, rs);
                else
                    rs = apply_create_edge_to_rs(
                        (CypherPlanCreateEdge *) n, ctx, rs);
                if (rs == NULL)
                    break;
                CommandCounterIncrement();
                PopActiveSnapshot();
                PushActiveSnapshot(GetTransactionSnapshot());
                /* Each CREATE's flush, as at its dispatch. */
                cypher_scope_check_written(ctx);
            }
            pfree(stack);
            /* Its rows leave as every node's do. */
            cypher_exec_scope_seal(plan, rs, ctx);
            return rs;
        }
    }

    /* Depth tracking only: the stack-depth check at the top is the real
     * stack-overflow protection.  A fixed depth limit would refuse long
     * sequential CREATE chains, which are legitimate queries. */
    ctx->plan_depth++;
    written_at = written_mark(ctx->written);

    /* Push plan node onto error context stack */
    if (ctx->error_stack_depth < CYPHER_ERROR_STACK_MAX)
        ctx->error_stack[ctx->error_stack_depth] = plan->tag;
    ctx->error_stack_depth++;

    if (ctx->profiling)
    {
        CypherPlanProfile *prof;
        CypherPlanProfile *saved_parent;
        struct timespec ts_start, ts_end;
        MemoryContext prof_old;

        /* Profile nodes must live for the whole query: cypher_exec_plan
         * is re-entered from per-row / temporary memory contexts, and a
         * node allocated there dangles in its parent's child list once
         * that context resets — the sibling append then chases freed
         * pointers, which hangs with runaway memory or crashes. */
        prof_old = MemoryContextSwitchTo(
            ctx->exec_ctx ? ctx->exec_ctx : CurrentMemoryContext);
        prof = palloc0(sizeof(CypherPlanProfile));
        MemoryContextSwitchTo(prof_old);
        prof->tag = plan->tag;

        /* Link into profile tree — O(1) append via the parent's tail */
        saved_parent = ctx->profile_current;
        if (saved_parent)
        {
            if (saved_parent->child == NULL)
                saved_parent->child = prof;
            else
                saved_parent->tail->next = prof;
            saved_parent->tail = prof;
        }
        else
        {
            ctx->profile_root = prof;
        }
        ctx->profile_current = prof;

        clock_gettime(CLOCK_MONOTONIC, &ts_start);
        result = cypher_exec_plan_inner(plan, ctx);
        clock_gettime(CLOCK_MONOTONIC, &ts_end);
        exec_plan_refresh(ctx, written_at, result);

        prof->elapsed_ms = (ts_end.tv_sec - ts_start.tv_sec) * 1000.0 +
                           (ts_end.tv_nsec - ts_start.tv_nsec) / 1e6;
        prof->row_count = result ? result->row_count : 0;

        ctx->profile_current = saved_parent;
        ctx->error_stack_depth--;
        ctx->plan_depth--;
        cypher_exec_scope_seal(plan, result, ctx);
        return result;
    }

    result = cypher_exec_plan_inner(plan, ctx);
    exec_plan_refresh(ctx, written_at, result);
    ctx->error_stack_depth--;
    ctx->plan_depth--;
    cypher_exec_scope_seal(plan, result, ctx);
    return result;
}

/* Build a human-readable stack trace from the error context stack.
 * Returns a palloc'd string like "at ProduceResults > CallSubquery > Filter > ScanNodes" */
char *
cypher_error_stack_trace(CypherExecContext *ctx)
{
    StringInfoData buf;
    int i;
    int depth;

    if (ctx->error_stack_depth <= 0)
        return pstrdup("(no stack trace)");

    initStringInfo(&buf);
    appendStringInfoString(&buf, "at ");

    depth = Min(ctx->error_stack_depth, CYPHER_ERROR_STACK_MAX);
    for (i = 0; i < depth; i++)
    {
        if (i > 0)
            appendStringInfoString(&buf, " > ");
        appendStringInfoString(&buf, cypher_plan_tag_name(ctx->error_stack[i]));
    }

    if (ctx->error_stack_depth > CYPHER_ERROR_STACK_MAX)
        appendStringInfo(&buf, " ... (+%d more)",
                         ctx->error_stack_depth - CYPHER_ERROR_STACK_MAX);

    return buf.data;
}
