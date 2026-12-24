/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_exec_mutate.c - Mutation executors: CREATE, DELETE, SET, REMOVE, MERGE
 */

#include "postgres.h"
#include "access/xact.h"
#include "executor/spi.h"
#include "catalog/pg_type_d.h"
#include "common/hashfn.h"
#include "utils/builtins.h"
#include "utils/jsonb.h"
#include "utils/numeric.h"
#include "utils/memutils.h"
#include "utils/datum.h"
#include "miscadmin.h"
#include "utils/guc.h"
#include "utils/array.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"
#include "access/relation.h"
#include "access/table.h"
#include "access/tableam.h"
#include "access/parallel.h"
#include "catalog/namespace.h"
#include "commands/defrem.h"
#include "executor/tuptable.h"
#include "tenant_guard.h"
#include "commands/trigger.h"
#include "catalog/pg_trigger.h"
#include "utils/acl.h"
#include "utils/rls.h"
#include "catalog/pg_class.h"
#include "executor/executor.h"
#include "nodes/makefuncs.h"
#include "optimizer/optimizer.h"
#include "parser/parse_relation.h"
#include "rewrite/rewriteHandler.h"

#include "cypher_ast.h"
#include "cypher_plan.h"
#include "cypher_exec.h"
#include "cypher_exec_helpers.h"
#include "utils/snapmgr.h"
#include "cypher_merge_lock.h"
#include "plexaridb.h"
#include "pdb_error_codes.h"
#include "graph_constraints.h"

#include <string.h>

/* GUC variables from plexaridb.c */
extern int plexaridb_cypher_max_expansion_depth;
extern int plexaridb_cypher_max_frontier_size;
extern int plexaridb_cypher_max_result_rows;
extern int plexaridb_max_memory_mb;
extern int plexaridb_cypher_max_visited_nodes;
extern int plexaridb_cypher_query_timeout_ms;
extern int plexaridb_cypher_supernode_degree_cap;

#include "portability/instr_time.h"

/* Forward declarations for static helpers */
static Datum strip_system_entity_fields(Datum props);
static void mutate_require_labels(CypherExecContext *ctx, char **labels,
                                  int n, const char *op);
static void mutate_require_type(CypherExecContext *ctx, const char *type,
                                const char *op);
static int16 mutate_edge_type_id(const char *type);
static int delete_probes_begin(void);
static void delete_probes_end(int nest);
static int delete_stmt_run(const char *sql, int64 node_id, const int64 *ids, uint64 n_ids);
static void mutate_require_visible_endpoints(CypherExecContext *ctx,
                                             int64 from_id, int64 to_id,
                                             const char *clause);
static bool set_rhs_is_entity_ref(CypherAstNode *expr,
                                   CypherExecContext *ctx);
static bool topology_node_delete(CypherExecContext *ctx, int64 node_id, bool detach);
static bool topology_node_create(CypherExecContext *ctx, CypherPlanCreateNode *cn, Datum props,
                                 int64 *node_id, Datum *stored);
static void reject_mapped_synced_write(int64 node_id,
                                          CypherExecContext *ctx,
                                          const char *op);
static void reject_mapped_edge_write(CypherExecContext *ctx,
                                        const char *op);
static void apply_set_property_inline(CypherPlanSetProp *sp,
                                       CypherExecRow *row,
                                       CypherExecContext *ctx);
static void apply_set_labels_inline(CypherPlanSetLabels *sl,
                                     CypherExecRow *row,
                                     CypherExecContext *ctx);

/*
 * A property write's new properties, as the SQL expression an UPDATE of
 * pdb_nodes or pdb_edges assigns.  A top-level property set to null is
 * removed, never stored as a JSON null:
 *   PROPS_SET_KEY  SET n.k = v   k set to v, or k removed when v is null;
 *   PROPS_MERGE    SET n += map  the map merged in, its null-valued keys
 *                                removed from the stored properties;
 *   PROPS_REPLACE  SET n = map   the map without its null-valued keys.
 * A null inside a map-valued property is data and is stored as written.
 * MATCH ... SET (per row and batched), FOREACH and MERGE's ON CREATE /
 * ON MATCH all build the expression here; a nested SET n.a.b = v is the
 * one write that does not (scripts/check-null-writes.sh).
 */
typedef enum PropsWriteKind
{
    PROPS_SET_KEY,
    PROPS_SET_KEY_ROWS,
    PROPS_MERGE,
    PROPS_REPLACE
} PropsWriteKind;

/* A written value is null: SQL NULL or the JSON null scalar. */
static bool
prop_value_is_null(Datum value)
{
    Jsonb      *jb;
    JsonbValue  v;

    if (DatumGetPointer(value) == NULL)
        return true;
    jb = DatumGetJsonbP(value);
    return JB_ROOT_IS_SCALAR(jb) && JsonbExtractScalar(&jb->root, &v) &&
        v.type == jbvNull;
}

/*
 * A SET n.k = v's key and value as parameters of a kept plan, numbered
 * from first: props_write_expr fills vals and types and counts them in n.
 */
typedef struct PropsWriteParams
{
    int         first;
    int         n;
    Datum       vals[2];
    Oid         types[2];
} PropsWriteParams;

/*
 * params NULL: the key and value as literals.  Otherwise (PROPS_SET_KEY
 * only) as parameters of the types the literals were taken as: the path a
 * text[] holding the key, the value its jsonb text cast to jsonb, a null's
 * key a text.
 */
static void
props_write_expr(StringInfo out, PropsWriteKind kind, const char *key,
                 Datum value, PropsWriteParams *params)
{
    List       *null_keys = NIL;
    Datum       kept;
    char       *text;
    char       *quoted;
    ListCell   *lc;
    bool        first = true;

    Assert(params == NULL || kind == PROPS_SET_KEY || kind == PROPS_SET_KEY_ROWS);
    if (kind == PROPS_SET_KEY_ROWS)
    {
        /* SET n.k = v with v a row's own, over many rows (set_rows_batch):
         * the key as parameters ($first a text, $first+1 a text[] holding
         * it), the value the column named by key's caller -- SQL NULL for
         * a null value, which removes k, as one row's write does. */
        Assert(params != NULL);
        appendStringInfo(out,
                         "CASE WHEN u.v IS NULL "
                         "THEN COALESCE(properties, '{}'::jsonb) - $%d::text "
                         "ELSE jsonb_set(COALESCE(properties, '{}'::jsonb), $%d::text[], u.v, true) END",
                         params->first, params->first + 1);
        params->vals[0] = CStringGetTextDatum(key);
        params->types[0] = TEXTOID;
        {
            Datum       elem = CStringGetTextDatum(key);

            params->vals[1] = PointerGetDatum(construct_array_builtin(&elem, 1, TEXTOID));
        }
        params->types[1] = TEXTARRAYOID;
        params->n = 2;
        (void) value;
        return;
    }
    if (kind == PROPS_SET_KEY)
    {
        if (prop_value_is_null(value) && params != NULL)
        {
            params->vals[0] = CStringGetTextDatum(key);
            params->types[0] = TEXTOID;
            params->n = 1;
            appendStringInfo(out,
                             "(COALESCE(properties, '{}'::jsonb) - $%d::text)",
                             params->first);
        }
        else if (prop_value_is_null(value))
        {
            quoted = quote_literal_cstr(key);
            appendStringInfo(out,
                             "(COALESCE(properties, '{}'::jsonb) - %s::text)",
                             quoted);
            pfree(quoted);
        }
        else if (params != NULL)
        {
            Datum       elem = CStringGetTextDatum(key);

            text = DatumGetCString(DirectFunctionCall1(jsonb_out, value));
            params->vals[0] = PointerGetDatum(construct_array_builtin(&elem, 1, TEXTOID));
            params->types[0] = TEXTARRAYOID;
            params->vals[1] = CStringGetTextDatum(text);
            params->types[1] = TEXTOID;
            params->n = 2;
            appendStringInfo(out,
                             "jsonb_set(COALESCE(properties, '{}'::jsonb), $%d::text[], $%d::jsonb, true)",
                             params->first, params->first + 1);
            pfree(text);
        }
        else
        {
            char       *qpath = jsonb_path_literal(&key, 1);

            text = DatumGetCString(DirectFunctionCall1(jsonb_out, value));
            quoted = quote_literal_cstr(text);
            appendStringInfo(out,
                             "jsonb_set(COALESCE(properties, '{}'::jsonb), %s, %s::jsonb, true)",
                             qpath, quoted);
            pfree(qpath);
            pfree(quoted);
            pfree(text);
        }
        return;
    }

    kept = strip_null_properties_keys(value,
                                      kind == PROPS_MERGE ? &null_keys : NULL);
    text = DatumGetCString(DirectFunctionCall1(jsonb_out, kept));
    quoted = quote_literal_cstr(text);
    if (kind == PROPS_REPLACE)
        appendStringInfo(out, "%s::jsonb", quoted);
    else
    {
        appendStringInfo(out,
                         "((COALESCE(properties, '{}'::jsonb) || %s::jsonb)",
                         quoted);
        if (null_keys != NIL)
        {
            appendStringInfoString(out, " - ARRAY[");
            foreach(lc, null_keys)
            {
                char       *qkey = quote_literal_cstr((char *) lfirst(lc));

                if (!first)
                    appendStringInfoString(out, ", ");
                appendStringInfoString(out, qkey);
                pfree(qkey);
                first = false;
            }
            appendStringInfoString(out, "]::text[]");
        }
        appendStringInfoChar(out, ')');
    }
    pfree(quoted);
    pfree(text);
    list_free_deep(null_keys);
}

/*
 * properties_set for SET e.k = v, as Neo4j counts it: one for each row that
 * writes a non-null value, whether or not the value is new and whether or
 * not another row wrote the same entity; one for a row whose null removes
 * k, only when k was there to remove (set before the statement, or by an
 * earlier row); nothing for a row that writes nothing.
 *
 * Whether k was there before the write is read from the table, for the ids
 * that may meet a null: one query over all of them, and only when some row
 * writes a null.
 */
typedef struct KeyHolders
{
    int64      *ids;            /* sorted */
    int         n;
} KeyHolders;

typedef struct KeyHeld
{
    int64       id;
    bool        has;
} KeyHeld;

static int
int64_cmp(const void *a, const void *b)
{
    int64       x = *(const int64 *) a;
    int64       y = *(const int64 *) b;

    return x < y ? -1 : x > y ? 1 : 0;
}

/* The ids among ids[0..n) whose stored properties hold key, read before
 * the write.  Ids that are not positive (a node the statement has yet to
 * create) are skipped.
 *
 * The read is not scoped: it runs as the caller, under the caller's row
 * policies and privileges, but not under the statement's graph scope.  A
 * caller must therefore count an id only once its own scoped write (the
 * UPDATE ... RETURNING under cypher_scope_clause) has returned it, which
 * is what set_rows_count's writes[] says, or run only where no scope is
 * active.  What this returns never reaches a row or an answer; it decides a
 * count and nothing else. */
static KeyHolders
key_holders(bool is_edge, const int64 *ids, int n, const char *key)
{
    KeyHolders  h = {NULL, 0};
    Datum      *idd;
    Datum       args[2];
    Oid         types[2] = {INT8ARRAYOID, TEXTOID};
    int         m = 0;
    int         ret;

    if (n <= 0)
        return h;
    idd = palloc_extended(sizeof(Datum) * n, MCXT_ALLOC_HUGE);
    for (int i = 0; i < n; i++)
        if (ids[i] > 0)
            idd[m++] = Int64GetDatum(ids[i]);
    if (m == 0)
    {
        pfree(idd);
        return h;
    }
    args[0] = PointerGetDatum(construct_array_builtin(idd, m, INT8OID));
    args[1] = CStringGetTextDatum(key);
    pfree(idd);
    ret = SPI_execute_with_args(is_edge
                                ? "SELECT edge_id FROM pdb_edges WHERE edge_id = ANY($1) AND properties ? $2"
                                : "SELECT node_id FROM pdb_nodes WHERE node_id = ANY($1) AND properties ? $2",
                                2, types, args, NULL, false, 0);
    if (ret != SPI_OK_SELECT)
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("SET could not read which entities hold \"%s\" (SPI=%d)",
                        key, ret)));
    h.n = (int) SPI_processed;
    h.ids = palloc_extended(sizeof(int64) * Max(h.n, 1), MCXT_ALLOC_HUGE);
    for (int i = 0; i < h.n; i++)
    {
        bool        isnull;

        h.ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                               SPI_tuptable->tupdesc, 1, &isnull));
    }
    SPI_freetuptable(SPI_tuptable);
    qsort(h.ids, h.n, sizeof(int64), int64_cmp);
    return h;
}

static bool
key_holders_has(const KeyHolders *h, int64 id)
{
    return h->n > 0 &&
        bsearch(&id, h->ids, h->n, sizeof(int64), int64_cmp) != NULL;
}

/*
 * The count over rows in their order: writes[i] says the row wrote (its
 * entity was there and the statement may write it), ids[i] is its entity
 * and val_null[i] says it wrote a null.  holders is key_holders over the
 * ids; NULL when no row writes a null.
 */
static int64
set_rows_count(const int64 *ids, const bool *writes, const bool *val_null,
               int n, const KeyHolders *holders)
{
    HTAB       *held;
    HASHCTL     hctl;
    int64       count = 0;

    if (holders == NULL)
    {
        for (int i = 0; i < n; i++)
            if (writes[i])
                count++;
        return count;
    }
    memset(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int64);
    hctl.entrysize = sizeof(KeyHeld);
    hctl.hcxt = CurrentMemoryContext;
    held = hash_create("SET key held", Max(n, 16), &hctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    for (int i = 0; i < n; i++)
    {
        bool        found;
        KeyHeld    *e;

        if (!writes[i])
            continue;
        e = hash_search(held, &ids[i], HASH_ENTER, &found);
        if (!found)
            e->has = key_holders_has(holders, ids[i]);
        if (!val_null[i])
        {
            count++;
            e->has = true;
        }
        else if (e->has)
        {
            count++;
            e->has = false;
        }
    }
    hash_destroy(held);
    return count;
}

/* Would a null written to one entity's top-level key remove nothing?  For
 * a per-row write, read before it (set_rows_count's rule for one row). */
static bool
set_null_removes_nothing(bool is_edge, int64 id, const char *key)
{
    KeyHolders  h = key_holders(is_edge, &id, 1, key);

    return !key_holders_has(&h, id);
}

/*
 * properties_set for SET n += map and SET n = map, as Neo4j counts it: each
 * key the map writes, and each property the write removes -- for =, every
 * old key the map does not write; for +=, every old key the map sets to
 * null.  Removals need the row before the update, so a column counting them
 * is appended to the UPDATE's RETURNING list: a subquery there reads the
 * statement's snapshot, which still holds the old row.  Only when a removal
 * is possible -- always for =, for += only when the map holds a null -- so
 * the common SET n += row pays nothing.  Returns the keys written; sets
 * *removal_col when the column was appended (it is the last one).
 */
static int
set_map_count_returning(StringInfo sql, Datum map, PropsWriteKind kind,
                        bool is_edge, int64 id, bool *removal_col)
{
    Jsonb          *jb = DatumGetJsonbP(map);
    JsonbIterator  *it;
    JsonbValue      v;
    JsonbIteratorToken tok;
    StringInfoData  written, nulled;
    int             nwritten = 0, nnulled = 0;
    char           *key = NULL;

    *removal_col = false;
    if (!JB_ROOT_IS_OBJECT(jb))
        return 0;
    initStringInfo(&written);
    initStringInfo(&nulled);
    it = JsonbIteratorInit(&jb->root);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (tok == WJB_KEY)
            key = pnstrdup(v.val.string.val, v.val.string.len);
        else if (tok == WJB_VALUE && key != NULL)
        {
            StringInfo  into = v.type == jbvNull ? &nulled : &written;
            char       *q = quote_literal_cstr(key);

            appendStringInfo(into, "%s%s", into->len > 0 ? ", " : "", q);
            if (v.type == jbvNull)
                nnulled++;
            else
                nwritten++;
            pfree(q);
            pfree(key);
            key = NULL;
        }
    }
    if (kind == PROPS_REPLACE || nnulled > 0)
    {
        appendStringInfo(sql,
            ", (SELECT count(*) FROM %s o, jsonb_object_keys(COALESCE(o.properties, '{}'::jsonb)) k"
            " WHERE o.%s = " INT64_FORMAT " AND ",
            is_edge ? "pdb_edges" : "pdb_nodes", is_edge ? "edge_id" : "node_id", id);
        if (kind == PROPS_REPLACE)
            appendStringInfo(sql, "k <> ALL (ARRAY[%s]::text[]))", written.data);
        else
            appendStringInfo(sql, "k = ANY (ARRAY[%s]::text[]))", nulled.data);
        *removal_col = true;
    }
    pfree(written.data);
    pfree(nulled.data);
    return nwritten;
}

/* The removal count a RETURNING row carries in its last column, if any. */
static int64
set_map_removed(bool removal_col)
{
    bool        isnull;
    Datum       d;

    if (!removal_col)
        return 0;
    d = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
                      SPI_tuptable->tupdesc->natts, &isnull);
    return isnull ? 0 : DatumGetInt64(d);
}

/*
 * Kept plans of statements whose text names no value -- every value a
 * parameter -- keyed by the text: a MERGE's match by the store's pairs, a
 * batched SET's update.  Generic, since the shape does not depend on the
 * values (with an array parameter a plan is otherwise made again each
 * run), and kept for the session: the plan cache analyses one again for
 * another role, row_security or search_path, and after DDL on what it
 * reads.  NULL past KEPT_TEXT_PLAN_MAX texts, or for a longer text, and
 * the caller runs the text one-shot.
 */
#define KEPT_TEXT_PLAN_MAX 256
typedef struct KeptTextPlan
{
    char        text[1024];     /* hash key: the statement's text */
    SPIPlanPtr  plan;
} KeptTextPlan;

static HTAB *kept_text_plans = NULL;

static SPIPlanPtr
kept_text_plan(const char *sql, int nargs, Oid *types)
{
    KeptTextPlan *entry;
    bool        found;

    if (strlen(sql) >= sizeof(((KeptTextPlan *) NULL)->text))
        return NULL;
    if (kept_text_plans == NULL)
    {
        HASHCTL     hctl;

        memset(&hctl, 0, sizeof(hctl));
        hctl.keysize = sizeof(((KeptTextPlan *) NULL)->text);
        hctl.entrysize = sizeof(KeptTextPlan);
        kept_text_plans = hash_create("kept statement plans", KEPT_TEXT_PLAN_MAX,
                                      &hctl, HASH_ELEM | HASH_STRINGS);
    }
    entry = hash_search(kept_text_plans, sql, HASH_FIND, NULL);
    if (entry != NULL)
        return entry->plan;
    if (hash_get_num_entries(kept_text_plans) >= KEPT_TEXT_PLAN_MAX)
        return NULL;
    {
        /* The text is entered only once its plan is kept, so a prepare
         * that raised (a cancel, a lock timeout) takes no place in the
         * table and the next statement of the text prepares again. */
        SPIPlanPtr  plan = SPI_prepare_cursor(sql, nargs, types,
                                              CURSOR_OPT_GENERIC_PLAN);

        if (plan == NULL || SPI_keepplan(plan) != 0)
            return NULL;
        entry = hash_search(kept_text_plans, sql, HASH_ENTER, &found);
        entry->plan = plan;
    }
    return entry->plan;
}

/*
 * Runs a statement whose values are all parameters: by its kept plan,
 * or one-shot when the table of kept plans is full or the text too long.
 */
static int
kept_text_run(const char *sql, int nargs, Oid *types, Datum *vals)
{
    SPIPlanPtr  plan = kept_text_plan(sql, nargs, types);

    if (plan != NULL)
        return SPI_execute_plan(plan, vals, NULL, false, 0);
    return SPI_execute_with_args(sql, nargs, types, vals, NULL, false, 0);
}

/*
 * Runs a read whose values are all parameters and that reaches a handful
 * of rows, by its kept plan.  Just-in-time compilation is off while the
 * plan is built and run: the plan is generic, and one built while the
 * tables' estimates were high would ask for compilation on every
 * execution for as long as it is kept.  The setting ends with the call.
 */
static int64 kept_point_reads = 0;

/* How many reads this session ran by a kept plan of this kind. */
int64
cypher_kept_point_read_count(void)
{
    return kept_point_reads;
}

int
cypher_kept_point_read(const char *sql, int nargs, Oid *types, Datum *vals)
{
    int         nest = NewGUCNestLevel();
    SPIPlanPtr  plan;
    int         ret;

    (void) set_config_option("jit", "off", PGC_USERSET, PGC_S_SESSION,
                             GUC_ACTION_SAVE, true, 0, false);
    plan = kept_text_plan(sql, nargs, types);
    if (plan != NULL)
    {
        kept_point_reads++;
        ret = SPI_execute_plan(plan, vals, NULL, true, 0);
    }
    else
        ret = SPI_execute_with_args(sql, nargs, types, vals, NULL, true, 0);
    AtEOXact_GUC(true, nest);
    return ret;
}

#define WRITE_PATH_MAX 32

/*
 * The variable and key path a SET or REMOVE target names -- n.k, n.a.b,
 * n[k], n.a[0].b -- into parts, outermost first, a subscript evaluated on
 * the row.  Returns the depth; 0 when the target is no property path of a
 * variable, is deeper than WRITE_PATH_MAX, or a key is null, and the
 * caller passes the row on unwritten.
 */
static int
write_target_path(CypherAstNode *target, CypherExecRow *row,
                  CypherExecContext *ctx, const char **var_name,
                  const char **parts)
{
    CypherAstNode *cur = target;
    int         depth = 0;
    int         lo,
                hi;

    while (cur != NULL &&
           (cur->tag == CYP_AST_PROP_ACCESS || cur->tag == CYP_AST_SUBSCRIPT))
    {
        if (depth >= WRITE_PATH_MAX)
            return 0;
        if (cur->tag == CYP_AST_PROP_ACCESS)
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *) cur;

            parts[depth++] = pa->prop_name;
            cur = pa->expr;
        }
        else
        {
            CypherAstSubscript *sub = (CypherAstSubscript *) cur;

            if (sub->index == NULL)
                return 0;
            if (sub->index->tag == CYP_AST_LITERAL_INT)
                parts[depth++] = psprintf("%lld", (long long)
                                          ((CypherAstLiteralInt *) sub->index)->value);
            else
            {
                char       *key = cypher_jsonb_to_cstring(
                    cypher_eval_expr(sub->index, row, ctx));

                if (key == NULL)
                    return 0;
                parts[depth++] = key;
            }
            cur = sub->expr;
        }
    }
    if (cur == NULL || cur->tag != CYP_AST_IDENT || depth == 0)
        return 0;
    *var_name = ((CypherAstIdent *) cur)->name;
    for (lo = 0, hi = depth - 1; lo < hi; lo++, hi--)
    {
        const char *tmp = parts[lo];

        parts[lo] = parts[hi];
        parts[hi] = tmp;
    }
    return depth;
}

/*
 * REMOVE's expression over base, a jsonb: the key taken out, or for a
 * nested path its last key, the path built by jsonb_path_literal so each
 * key stays one element.  It only ever removes.
 */
static void
remove_path_expr(StringInfo out, const char *base, const char *const *parts,
                 int depth)
{
    char       *quoted;

    if (depth == 1)
    {
        quoted = quote_literal_cstr(parts[0]);
        appendStringInfo(out, "%s - %s", base, quoted);
    }
    else
    {
        quoted = jsonb_path_literal(parts, depth);
        appendStringInfo(out, "%s #- %s", base, quoted);
    }
    pfree(quoted);
}

/*
 * SET's expression for a nested path, n.a.b = v (depth > 1): a jsonb_set
 * chain that makes each prefix an object, then sets the last key.  Every
 * path comes from jsonb_path_literal, so each key stays one element.  A
 * null value lands inside a map-valued property, where a null is data,
 * and is stored as written.  For [a,b,c]:
 *   jsonb_set(jsonb_set(jsonb_set(COALESCE(properties,'{}'),
 *       '{a}', COALESCE(properties#>'{a}', '{}'::jsonb), true),
 *       '{a,b}', COALESCE(properties#>'{a,b}', '{}'::jsonb), true),
 *     '{a,b,c}', V::jsonb, true)
 * jsonb_set with create_missing makes only the final key, so the chain
 * creates each intermediate object first.
 */
static void
nested_set_expr(StringInfo out, const char *const *parts, int depth,
                Datum value)
{
    char       *text = DatumGetPointer(value) == NULL
        ? pstrdup("null")
        : DatumGetCString(DirectFunctionCall1(jsonb_out, value));
    char       *qval = quote_literal_cstr(text);
    char       *qpath;
    int         i;

    for (i = 0; i < depth - 1; i++)
        appendStringInfoString(out, "jsonb_set(");
    appendStringInfoString(out, "jsonb_set(COALESCE(properties, '{}')");
    for (i = 1; i < depth; i++)
    {
        qpath = jsonb_path_literal(parts, i);
        appendStringInfo(out,
                         ", %s, COALESCE(properties#>%s, '{}'::jsonb), true)",
                         qpath, qpath);
        pfree(qpath);
    }
    qpath = jsonb_path_literal(parts, depth);
    appendStringInfo(out, ", %s, %s::jsonb, true)", qpath, qval);
    pfree(qpath);
    pfree(qval);
    pfree(text);
}

/*
 * SET's expression for a key path: one key through props_write_expr (a
 * null removes it), a nested path through nested_set_expr.
 */
static void
set_path_expr(StringInfo out, const char *const *parts, int depth,
              Datum value)
{
    if (depth == 1)
        props_write_expr(out, PROPS_SET_KEY, parts[0], value, NULL);
    else
        nested_set_expr(out, parts, depth, value);
}

/*
 * A SET or REMOVE whose first key is one of the engine's own keys
 * (pdb_is_engine_key) raises: ids are system-assigned, the row's own copy
 * of them must not change under the statement, and the listers hide every
 * engine key, so a user key stored under one would be invisible.
 */
static void
reject_engine_target_key(const char *key, const char *clause)
{
    if (key != NULL)
        pdb_reject_engine_key(key, (int) strlen(key), clause);
}

/*
 * set_rhs_is_entity_ref - Is this SET right-hand side an entity reference?
 *
 * Whole-entity copy (SET n = m) evaluates to the engine's own entity
 * serialization, system fields included; a user-supplied map is
 * something else entirely, and the difference decides whether the
 * reserved-key guard may be relaxed.
 *
 * That decision is made from what the identifier is BOUND to, never
 * from the syntax that produced the value: an alias is an identifier
 * too, so `WITH {_id: 1} AS m ... SET n = m` looks exactly like an
 * entity copy at the AST level while carrying a user payload.  Only
 * CYP_VAR_NODE / CYP_VAR_EDGE slots hold engine-produced entities;
 * CYP_VAR_SCALAR covers WITH-aliased and UNWIND-bound values, which
 * stay under the full reservation: system identity is never writable
 * through a property payload.
 */
static bool
set_rhs_is_entity_ref(CypherAstNode *expr, CypherExecContext *ctx)
{
    CypherAstIdent *ident;
    int             slot;

    if (expr == NULL || expr->tag != CYP_AST_IDENT || ctx == NULL)
        return false;

    ident = (CypherAstIdent *) expr;
    slot = cypher_var_table_lookup(ctx->vars, ident->name);
    if (slot < 0)
        return false;

    return ctx->vars->entries[slot].kind == CYP_VAR_NODE ||
           ctx->vars->entries[slot].kind == CYP_VAR_EDGE;
}

/*
 * strip_system_entity_fields - Drop the reserved system fields from a map.
 *
 * Returns a jsonb Datum with _id/_labels/_type/_start/_end removed.
 * Used on entity-valued SET right-hand sides so that copying an entity
 * copies its USER properties only: under openCypher, SET n = m assigns
 * the property map, while labels, relationship type, and endpoints are
 * structural and never travel through SET.  Non-object inputs pass
 * through untouched — the caller's guard still sees them.
 */
/*
 * Refuse a write that Mapped Graph's next refresh would silently
 * destroy.
 *
 * A registered mapped graph SYNCS rows from source tables into
 * pdb_nodes.  A Cypher write against such a row lands in the copy, never
 * reaches the source table, and is overwritten the next time
 * pdb_mapped_graph_refresh() runs — with no error at any point.  A
 * read right after the write returns the new value, so a check by the
 * writer confirms a write that is already lost.
 *
 * The guard is per ROW, not per graph, and that distinction is
 * load-bearing.  Rows the sync owns are recorded in
 * pdb_mapped_node_map; rows created directly in Cypher are NOT, and
 * they survive refresh perfectly well.  Refusing every write to a
 * registered graph would therefore break a case that works —
 * annotating imported data with native nodes and edges — which is
 * worse than the lost write this guard prevents.
 *
 * The decision reads the row's presence in the map, not the graph's
 * name: it establishes the fact that makes the write unsafe rather than
 * inferring it from the shape of the statement.
 *
 * No-ops cheaply on the common path: pdb_mapped_node_map is empty
 * unless a mapped graph is registered, and the lookup is a single
 * indexed probe on paths that already do SPI work.
 */
/*
 * mutate_read_as_owner -- run a write's lookup as the owner of the
 * extension table it reads.  The mapped provenance tables and the hook
 * registry are the extension's own and no role is granted them; a write
 * only reads them to decide whether to refuse or how to run, and the write
 * itself runs as the caller.
 */
static int
mutate_read_as_owner(const char *query, const char *relname)
{
    Oid             save_userid;
    int             save_sec;
    volatile int    ret = 0;
    int             nest;
    Oid             owner = pdb_rel_owner(relname);

    GetUserIdAndSecContext(&save_userid, &save_sec);
    nest = pdb_owner_search_path_pin();
    if (OidIsValid(owner))
        SetUserIdAndSecContext(owner, save_sec | SECURITY_LOCAL_USERID_CHANGE |
                               SECURITY_RESTRICTED_OPERATION);
    PG_TRY();
    {
        ret = SPI_execute(query, true, 1);
    }
    PG_FINALLY();
    {
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
    return ret;
}

static void
reject_mapped_synced_write(int64 node_id, CypherExecContext *ctx,
                              const char *op)
{
    StringInfoData sql;
    int             ret;
    bool            synced = false;
    char           *src_schema = NULL;
    char           *src_table = NULL;
    char           *graph_name = NULL;

    if (ctx == NULL)
        return;

    /* Short-circuit on the default graph.  Graph 1 holds no copying
     * registration (012's _pdb_mapped_storage_guard refuses one); a topology
     * graph on it writes a value to its source row and has every other write
     * refused by the access method.  So a write to graph 1 never targets a
     * copied row here and must not pay for a lookup.  Without this the guard would run
     * one SPI query per row inside the array fast path, defeating the
     * fast path's whole purpose for the overwhelmingly common case of a
     * native graph. */
    if (ctx->graph_id <= 1)
        return;

    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT m.source_schema, m.source_table, "
        "       COALESCE(g.graph_name, '') "
        "FROM %s m "
        "LEFT JOIN %s g ON g.graph_id = m.graph_id "
        "WHERE m.node_id = %ld AND m.graph_id = %d "
        "  AND m.deleted_at IS NULL LIMIT 1",
        pdb_ext_qualified("pdb_mapped_node_map"),
        pdb_ext_qualified("pdb_mapped_graph_mappings"),
        (long) node_id, ctx->graph_id);

    ret = mutate_read_as_owner(sql.data, "pdb_mapped_node_map");
    pfree(sql.data);

    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        synced = true;
        src_schema = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
        src_table  = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2);
        graph_name = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 3);
    }

    if (!synced)
    {
        SPI_freetuptable(SPI_tuptable);
        return;
    }

    if (pdb_external_graph(ctx->graph_id))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("cannot %s node %ld: graph \"%s\" keeps it in %s.%s",
                        op, (long) node_id,
                        (graph_name && graph_name[0]) ? graph_name : "?",
                        src_schema ? src_schema : "?",
                        src_table ? src_table : "?"),
                 errdetail("A topology graph writes a node's properties to its source row; "
                           "a label is the source table, and this write has no form there."),
                 errhint("Write to the source table.")));

    ereport(ERROR,
            (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
             errmsg("cannot %s node %ld: it is synced from %s.%s by mapped graph \"%s\"",
                    op, (long) node_id,
                    src_schema ? src_schema : "?",
                    src_table ? src_table : "?",
                    (graph_name && graph_name[0]) ? graph_name : "?"),
             errdetail("Mapped Graph registration copies source rows into the graph "
                       "store.  A write here would not reach the source table and "
                       "would be discarded by the next refresh."),
             errhint("Write to the source table instead; the change appears in the "
                     "graph after pdb_mapped_graph_refresh().")));
}

/* {key: value}, a null value clearing the key. */
static Jsonb *
topology_one_key(const char *key, Datum val)
{
    JsonbParseState *st = NULL;
    JsonbValue  k, v;
    Jsonb      *j = DatumGetJsonbP(val);

    pushJsonbValue(&st, WJB_BEGIN_OBJECT, NULL);
    k.type = jbvString;
    k.val.string.val = (char *) key;
    k.val.string.len = strlen(key);
    pushJsonbValue(&st, WJB_KEY, &k);
    if (!JsonbExtractScalar(&j->root, &v))
    {
        v.type = jbvBinary;
        v.val.binary.data = &j->root;
        v.val.binary.len = VARSIZE(j) - VARHDRSZ;
    }
    pushJsonbValue(&st, WJB_VALUE, &v);
    return JsonbValueToJsonb(pushJsonbValue(&st, WJB_END_OBJECT, NULL));
}

/*
 * A node of a topology graph keeps its values in its source table, so a
 * property write goes to its source row (pdb_external_write_node), and the
 * pdb_nodes write the caller would make is skipped.  patch maps each
 * property to its new value, a null clearing it; replace clears the rest.
 *
 * True when the write was the source's, with the row's entity rebuilt from
 * what the source holds afterwards and the row added to rs.  A node outside
 * the statement's scope is left as the scoped UPDATE would leave it.  False
 * when graph is no topology graph or the node no mapped node of it: the
 * caller's own write then runs, and the guards refuse it.
 */
/* What the native write counts: a value set, and a key cleared that the
 * node held, with replace clearing every property the map leaves out. */
static int
topology_props_counted(Datum entity, Jsonb *patch, bool replace)
{
    JsonbIterator *it;
    JsonbValue  v;
    JsonbIteratorToken tok;
    char       *key = NULL;
    int         n = 0;

    it = JsonbIteratorInit(&patch->root);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (tok == WJB_KEY)
            key = pnstrdup(v.val.string.val, v.val.string.len);
        else if (tok == WJB_VALUE && key != NULL)
            n += (v.type != jbvNull ||
                  DatumGetPointer(cypher_jsonb_get_field(entity, key)) != NULL);
    }
    if (!replace)
        return n;
    it = JsonbIteratorInit(&DatumGetJsonbP(entity)->root);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        if (tok == WJB_KEY && !pdb_is_engine_key(v.val.string.val, v.val.string.len))
        {
            key = pnstrdup(v.val.string.val, v.val.string.len);
            if (DatumGetPointer(cypher_jsonb_get_field(JsonbPGetDatum(patch), key)) == NULL)
                n++;
        }
    return n;
}

static bool
topology_props_write(CypherExecContext *ctx, CypherExecRow *row, int slot, int64 node_id,
                     Jsonb *patch, bool replace, CypherResultSet *rs)
{
    int         written;
    StringInfoData sql;
    char       *labels;
    Jsonb      *props;
    CypherExecRow new_row;
    Datum       rebuilt;
    Jsonb      *jb, *copy;
    int         ret;

    if (ctx == NULL || !pdb_external_graph(ctx->graph_id))
        return false;

    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT array_to_string(COALESCE(node_labels, ARRAY[node_type]), ',') "
        "FROM pdb_nodes WHERE node_id = %ld ", (long) node_id);
    cypher_scope_clause(&sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
    ret = SPI_execute(sql.data, false, 0);
    pfree(sql.data);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "the scope read of node %ld failed: %s", (long) node_id,
             SPI_result_code_string(ret));
    if (SPI_processed == 0)
    {
        SPI_freetuptable(SPI_tuptable);
        cypher_rs_add_row(rs, row);
        return true;
    }
    labels = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
    labels = labels != NULL ? pstrdup(labels) : pstrdup("");
    SPI_freetuptable(SPI_tuptable);

    written = topology_props_counted(row->values[slot], patch, replace);
    if (!pdb_external_write_node(ctx->graph_id, node_id, patch, replace, &props))
        return false;

    ctx->counters.properties_set += written;
    cypher_scope_written_node(ctx, node_id);
    new_row = cypher_row_copy(row);
    rebuilt = cypher_build_node_jsonb(node_id, labels,
                                      props != NULL ? JsonbPGetDatum(props) : (Datum) 0,
                                      props == NULL);
    jb = DatumGetJsonbP(rebuilt);
    copy = (Jsonb *) palloc(VARSIZE(jb));
    memcpy(copy, jb, VARSIZE(jb));
    new_row.values[slot] = JsonbPGetDatum(copy);
    new_row.nulls[slot] = false;
    cypher_written_publish(ctx, new_row.values[slot]);
    cypher_rs_add_row(rs, &new_row);
    return true;
}

/* A topology node's property at a nested path, n.a.b or n[k][j]: its
 * source holds columns, and a path inside one is not written. */
static void
topology_refuse_path(CypherExecContext *ctx, int depth)
{
    if (depth > 1 && ctx != NULL && pdb_external_graph(ctx->graph_id))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("a topology graph's properties are its source table's columns, "
                        "and a path inside one is not written"),
                 errhint("Set the whole property, or write the source table.")));
}

/*
 * CREATE of a node in a topology graph inserts its source row
 * (pdb_external_create_node): its one label names the table, and its map
 * the columns, keys included.  *stored is the row's properties as the
 * source holds them, its defaults and its triggers' changes in.  False when
 * graph is no topology graph; a label no mapping holds, or a node of more
 * than one label, is refused, as the access method would refuse the insert.
 */
static bool
topology_node_create(CypherExecContext *ctx, CypherPlanCreateNode *cn, Datum props,
                     int64 *node_id, Datum *stored)
{
    Jsonb      *out;

    if (!pdb_external_graph(ctx->graph_id))
        return false;
    if (cn->label_count != 1 ||
        !pdb_external_create_node(ctx->graph_id, cn->labels[0],
                                  DatumGetPointer(props) != NULL ? DatumGetJsonbP(props) : NULL,
                                  node_id, &out))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("cannot create a node %s in graph %d: a topology graph's node has one "
                        "label, the table that holds it",
                        cn->label_count == 0 ? "with no label" :
                        cn->label_count > 1 ? "with more than one label" :
                        psprintf("labelled %s, which names no table", cn->labels[0]),
                        ctx->graph_id),
                 errhint("Name the label of one of the graph's source tables.")));
    *stored = out != NULL ? JsonbPGetDatum(out) : (Datum) 0;
    return true;
}

/*
 * DELETE and DETACH DELETE of a topology node delete its source row
 * (pdb_external_delete_node), and the graph drops the node and its
 * relationships with it.  The node and its relationships are locked and the
 * statement's scope checked by the caller, as for any node.  A plain DELETE
 * of a node with a relationship raises, as for any node.  False when graph
 * is no topology graph or the node no mapped node of it.
 */
static bool
topology_node_delete(CypherExecContext *ctx, int64 node_id, bool detach)
{
    StringInfoData sql;
    int64      *edges = NULL;
    uint64      nedges, k;

    if (!pdb_external_graph(ctx->graph_id))
        return false;
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT e.edge_id FROM pdb_edges_topology e WHERE e.from_node = %ld",
        (long) node_id);
    cypher_scope_membership(&sql, "e", PDB_SCOPE_EDGE, ctx);
    appendStringInfo(&sql,
        " UNION SELECT e.edge_id FROM pdb_edges_topology e WHERE e.to_node = %ld",
        (long) node_id);
    cypher_scope_membership(&sql, "e", PDB_SCOPE_EDGE, ctx);
    SPI_execute(sql.data, false, 0);
    pfree(sql.data);
    nedges = SPI_processed;
    if (nedges > 0 && !detach)
    {
        SPI_freetuptable(SPI_tuptable);
        ereport(ERROR,
                (errcode(ERRCODE_FOREIGN_KEY_VIOLATION),
                 errmsg("ConstraintVerificationFailed: DeleteConnectedNode — cannot "
                        "delete node %ld because it still has relationships; use DETACH "
                        "DELETE", (long) node_id),
                 PDB_ERRDETAIL(PDB_ERR_CONSTRAINT_FK)));
    }
    if (nedges > 0)
    {
        edges = palloc_extended(sizeof(int64) * nedges, MCXT_ALLOC_HUGE);
        for (k = 0; k < nedges; k++)
        {
            bool    isnull;

            edges[k] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[k],
                                                   SPI_tuptable->tupdesc, 1, &isnull));
        }
    }
    SPI_freetuptable(SPI_tuptable);

    if (!pdb_external_delete_node(ctx->graph_id, node_id, detach))
        return false;
    ctx->counters.nodes_deleted += 1;
    ctx->counters.relationships_deleted += nedges;
    for (k = 0; k < nedges; k++)
        cypher_deleted_set_add_edge(&ctx->deleted, edges[k]);
    return true;
}

/*
 * Edges get the BLANKET rule, not the per-row one.
 *
 * pdb_mapped_node_map records provenance for NODES only — there is no
 * edge counterpart, so there is no way to ask "did the sync create this
 * edge?".  FK-derived edges ARE regenerated by refresh exactly as synced
 * nodes are, so a write to one is lost the same way; without provenance
 * the only safe rule is to refuse edge writes on a registered graph.
 *
 * This is deliberately coarser than the node guard and costs a real
 * capability: edges added directly through Cypher to a registered graph
 * cannot be modified through Cypher either.  Making this precise needs an edge
 * provenance map, which is a schema change.
 *
 * DETACH DELETE is deliberately NOT routed here, and the asymmetry is
 * sound rather than an oversight.  `DELETE r` names a relationship
 * directly, so it can name an FK-derived one.  DETACH DELETE names a
 * NODE and removes whatever hangs off it — and every FK-derived
 * relationship hangs off a synced node, which refuses first.  So DETACH
 * DELETE can only ever reach relationships created directly in Cypher
 * alongside nodes created directly in Cypher, and refusing that would
 * block cleaning up those annotations.  DETACH DELETE on a synced node
 * errors; on a node created in Cypher it removes that node and its own
 * edges and touches nothing synced.
 */
static void
reject_mapped_edge_write(CypherExecContext *ctx, const char *op)
{
    StringInfoData sql;
    int             ret;
    bool            mapped = false;
    char           *graph_name = NULL;

    /* Graph 1 holds no copying registration (012 refuses one), and a
     * topology graph's relationships there are refused by the access method. */
    if (ctx == NULL || ctx->graph_id <= 1)
        return;

    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT graph_name FROM %s "
        "WHERE graph_id = %d LIMIT 1",
        pdb_ext_qualified("pdb_mapped_graph_mappings"), ctx->graph_id);
    ret = mutate_read_as_owner(sql.data, "pdb_mapped_graph_mappings");
    pfree(sql.data);

    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        mapped = true;
        graph_name = SPI_getvalue(SPI_tuptable->vals[0],
                                   SPI_tuptable->tupdesc, 1);
    }

    if (!mapped)
    {
        SPI_freetuptable(SPI_tuptable);
        return;
    }

    ereport(ERROR,
            (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
             errmsg("cannot %s a relationship in mapped graph \"%s\"",
                    op, graph_name ? graph_name : "?"),
             errdetail("Mapped Graph regenerates FK-derived relationships on "
                       "refresh, and does not record per-relationship provenance, "
                       "so a write here cannot be distinguished from one that "
                       "refresh would discard."),
             errhint("If this relationship came from a foreign key, write to the "
                     "source table and refresh.  If you created it yourself, it "
                     "cannot be modified through Cypher on a registered graph: "
                     "Mapped Graph does not record per-relationship provenance, "
                     "so the two cases are indistinguishable here.")));
}

/*
 * An entity copied by SET n = m / n += m keeps only its user properties:
 * every engine key (pdb_is_engine_key) -- the identity fields and any name
 * the engine manages -- is left out, so the write check that follows
 * passes for a copy and still refuses a map naming one.
 */
static Datum
strip_system_entity_fields(Datum props)
{
    Jsonb      *jb;
    JsonbIterator *it;
    JsonbValue  v;
    JsonbIteratorToken r;
    JsonbParseState *state = NULL;
    JsonbValue *result;

    if (DatumGetPointer(props) == NULL)
        return props;

    jb = DatumGetJsonbP(props);
    if (!JsonContainerIsObject(&jb->root))
        return props;

    pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);
    it = JsonbIteratorInit(&jb->root);
    r = JsonbIteratorNext(&it, &v, true);  /* BEGIN_OBJECT */
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_KEY)
        {
            JsonbValue  key_v = v;

            r = JsonbIteratorNext(&it, &v, true);
            if (pdb_is_engine_key(key_v.val.string.val, key_v.val.string.len))
                continue;
            pushJsonbValue(&state, WJB_KEY, &key_v);
            pushJsonbValue(&state, r, r < WJB_BEGIN_ARRAY ? &v : NULL);
        }
        else if (r == WJB_END_OBJECT)
            break;
    }
    result = pushJsonbValue(&state, WJB_END_OBJECT, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* The node insert's plan, kept for the backend (cypher_node_insert). */
static SPIPlanPtr cypher_node_insert_plan = NULL;

/*
 * cypher_node_insert -- the INSERT that creates a Cypher node under the
 * next value of pdb_node_id_seq no node holds, returning its id and stored
 * properties.  The id is drawn as the batch draws them
 * (pdb_tam_next_node_ids: passing over every id a node holds, the store
 * asked directly), and the statement inserts that id: it reads the node
 * table not at all.  A guard over the node table (a NOT EXISTS) would
 * stay in the kept plan as planned when the table was small, a
 * sequential scan, so every node created would read every node added
 * since the build, and a load into a new graph would take time in the
 * square of its rows.  An
 * id another transaction is still inserting is refused by the node key
 * when it commits, which pdb_spi_insert_node_plan_absorbing_duplicate
 * absorbs: the statement inserts nothing (answers 0) and the caller
 * retries with the next id.  A NULL props_text stores '{}'; labels is the
 * text[] the row stores.
 *
 * One plan serves the backend, its values passed as parameters (the
 * properties as text through ::jsonb, the input a literal took).  The plan
 * cache analyses it again when the role or row_security it was analysed
 * under is not the current one, or the search_path differs (pdb_cypher
 * and pdb_cypher_bolt pin theirs, so the unqualified names resolve to the
 * extension's tables), or a relation it reads changes; policies and
 * privileges are checked at each execution.  The caller is connected to
 * SPI.
 */
static uint64
cypher_node_insert(const char *node_type, const char *props_text, int graph_id,
                   Datum labels)
{
    Datum       values[5];
    int64       id;

    pdb_graph_write_rules_check();
    if (cypher_node_insert_plan == NULL)
    {
        Oid         types[5] = {TEXTOID, TEXTOID, INT4OID, TEXTARRAYOID, INT8OID};
        SPIPlanPtr  plan;

        plan = SPI_prepare_cursor(
            "INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels) "
            "VALUES ($5, $1, $2::jsonb, $3, $4) "
            "RETURNING node_id, properties",
            5, types, CURSOR_OPT_GENERIC_PLAN);
        if (plan == NULL || SPI_keepplan(plan) != 0)
            elog(ERROR, "cypher: preparing the node insert failed: %s",
                 SPI_result_code_string(SPI_result));
        cypher_node_insert_plan = plan;
    }
    values[0] = CStringGetTextDatum(node_type);
    values[1] = CStringGetTextDatum(props_text != NULL ? props_text : "{}");
    values[2] = Int32GetDatum(graph_id);
    values[3] = labels;
    pdb_tam_next_node_ids(&id, 1);
    values[4] = Int64GetDatum(id);
    return pdb_spi_insert_node_plan_absorbing_duplicate(cypher_node_insert_plan, values,
                                                        NULL);
}

/* The relationship insert's plans, kept for the backend: without
 * properties and with them (cypher_edge_insert). */
static SPIPlanPtr cypher_edge_insert_plans[2] = {NULL, NULL};

/*
 * cypher_edge_insert_sql -- the statement that creates a Cypher
 * relationship under edge id $1: its topology and its payload in one
 * statement, so the topology's AFTER triggers see the properties,
 * answering the new id.  $2 and $3 are the endpoints, $4 the type and $5
 * the graph.  With properties, $6 carries them as text through ::jsonb
 * (the input a literal took), and '{}' writes no payload.
 */
static const char *
cypher_edge_insert_sql(bool with_props)
{
    if (with_props)
        return "WITH t AS (INSERT INTO pdb_edges_topology "
               "  (edge_id, from_node, to_node, edge_type_id, graph_id) "
               "  VALUES ($1, $2, $3, $4, $5) "
               "  RETURNING edge_id)"
               ", p AS (INSERT INTO pdb_edge_payload (edge_id, properties) "
               "  SELECT t.edge_id, $6::jsonb FROM t WHERE $6::jsonb <> '{}'::jsonb RETURNING 1)"
               " SELECT edge_id FROM t";
    return "WITH t AS (INSERT INTO pdb_edges_topology "
           "  (edge_id, from_node, to_node, edge_type_id, graph_id) "
           "  VALUES ($1, $2, $3, $4, $5) "
           "  RETURNING edge_id)"
           " SELECT edge_id FROM t";
}

/*
 * One relationship, inserted: a new id, the statement above, and its
 * answer checked and freed.  The id comes from pdb_tam_next_edge_id(),
 * which passes over any id a live edge holds, written explicitly or not.
 * A NULL props_text writes no payload.  A row a trigger skipped is an
 * error, not a relationship that was not written.
 *
 * One plan for each form serves the backend, its values passed as
 * parameters.  The plan cache analyses it again when the role or
 * row_security it was analysed under is not the current one, or the
 * search_path differs (pdb_cypher and pdb_cypher_bolt pin theirs, so the
 * unqualified names resolve to the extension's tables), or a relation it
 * names changes; triggers, policies and privileges run at each execution.
 * The caller is connected to SPI.
 */
static int64
cypher_edge_insert(int64 from_id, int64 to_id, int type_id, int graph_id,
                   const char *props_text, const char *clause)
{
    int         form = props_text != NULL ? 1 : 0;
    int64       edge_id = pdb_tam_next_edge_id();
    Datum       values[6];
    int         ret;

    pdb_graph_write_rules_check();
    if (cypher_edge_insert_plans[form] == NULL)
    {
        Oid         types[6] = {INT8OID, INT8OID, INT8OID, INT4OID, INT4OID, TEXTOID};
        SPIPlanPtr  plan;

        plan = SPI_prepare_cursor(cypher_edge_insert_sql(form == 1), form == 1 ? 6 : 5,
                                  types, CURSOR_OPT_GENERIC_PLAN);
        if (plan == NULL || SPI_keepplan(plan) != 0)
            elog(ERROR, "cypher: preparing the relationship insert failed: %s",
                 SPI_result_code_string(SPI_result));
        cypher_edge_insert_plans[form] = plan;
    }
    values[0] = Int64GetDatum(edge_id);
    values[1] = Int64GetDatum(from_id);
    values[2] = Int64GetDatum(to_id);
    values[3] = Int32GetDatum(type_id);
    values[4] = Int32GetDatum(graph_id);
    if (form == 1)
        values[5] = CStringGetTextDatum(props_text);
    ret = SPI_execute_plan(cypher_edge_insert_plans[form], values, NULL, false, 0);
    if (form == 1)
        pfree(DatumGetPointer(values[5]));
    if (ret != SPI_OK_SELECT || SPI_processed != 1)
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("%s: the relationship's insert wrote %llu rows (SPI status %d)",
                        clause, (unsigned long long) SPI_processed, ret)));
    SPI_freetuptable(SPI_tuptable);
    return edge_id;
}

/*
 * The properties the node insert stored, from its RETURNING (the node
 * trigger may have stamped the tenant's tenant_id), copied out of SPI's
 * result: CREATE and MERGE bind the stored row, not the pattern's map.
 * (Datum) 0 when they are null.
 */
static Datum
cypher_stored_node_props(void)
{
    bool        isnull;
    Datum       d = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2, &isnull);

    return isnull ? (Datum) 0 : datumCopy(d, false, -1);
}

/*
 * Under a tenant, removing a node's tenant_id leaves it in place: the node
 * trigger stamps the session's tenant back (tenant_guard.c), so the row's
 * binding keeps it too.
 */
static bool
cypher_remove_keeps_tenant(const CypherExecContext *ctx, const char *prop_name,
                           bool is_edge)
{
    return !is_edge && ctx->scope_tenant &&
        prop_name != NULL && strcmp(prop_name, "tenant_id") == 0;
}

/*
 * A write's node endpoint: true, with its id, when v is a node -- it
 * carries an id and is no relationship.  A scalar, a list, a map without
 * an id, a path and a relationship are none.  A map that carries an id is
 * taken at its word here; whether the statement may write to that node is
 * the scope guard's to say (mutate_require_visible_endpoints).
 *
 * Endpoint identity comes from the builder-owned entity representation:
 * for a statement-created node the slot was written by
 * apply_create_node_to_rs from the inserted row id, and the builders drop
 * user properties with reserved keys, so the read cannot be redirected by
 * a property payload (test/sql/plexaridb_create_endpoints.sql).
 */
static bool
write_node_id(Datum v, int64 *id_out)
{
    Datum       id = cypher_jsonb_get_field(v, PDB_KEY_SYS_ID);

    if (DatumGetPointer(id) == NULL ||
        DatumGetPointer(cypher_jsonb_get_field(v, PDB_KEY_SYS_TYPE)) != NULL)
        return false;
    *id_out = cypher_jsonb_to_int64(id);
    return true;
}

/*
 * The node one end of a CREATE'd relationship names, from the row.  Bound
 * to null it raises, as Neo4j does (the relationship's node is missing),
 * and so does a value that is no node; the statement's abort takes back
 * what its CREATE wrote before.  The end is always named: CREATE names an
 * anonymous node.
 */
static int64
create_endpoint_id(CypherPlanCreateEdge *ce, CypherExecContext *ctx,
                   CypherExecRow *row, const char *var, const char *end)
{
    const char *rel = ce->variable ? ce->variable
        : (ce->edge_type ? ce->edge_type : "");
    int         slot = var ? cypher_var_table_lookup(ctx->vars, var) : -1;
    int64       id = 0;

    if (slot < 0)
        ereport(ERROR,
                (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                 errmsg("CREATE cannot create relationship %s: it names no %s node",
                        rel, end)));
    if (cypher_row_binding(row, slot, true) != CYPHER_BINDING_VALUE)
        ereport(ERROR,
                (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                 errmsg("CREATE cannot create relationship %s: node `%s` is null",
                        rel, var),
                 errhint("A node from OPTIONAL MATCH or LOAD CSV can be null; "
                         "filter the rows with WHERE %s IS NOT NULL.", var)));
    if (!write_node_id(row->values[slot], &id))
        ereport(ERROR,
                (errcode(ERRCODE_DATATYPE_MISMATCH),
                 errmsg("CREATE cannot create relationship %s: `%s` is not a node",
                        rel, var)));
    return id;
}

/* What a value is, for a write's type error. */
static const char *
write_value_kind(Datum v)
{
    Jsonb      *jb;

    if (DatumGetPointer(v) == NULL)
        return "null";
    jb = DatumGetJsonbP(v);
    if (JB_ROOT_IS_SCALAR(jb))
    {
        JsonbValue  sv;

        if (!JsonbExtractScalar(&jb->root, &sv))
            return "a value";
        switch (sv.type)
        {
            case jbvNull:
                return "null";
            case jbvString:
                return "a string";
            case jbvNumeric:
                return "a number";
            case jbvBool:
                return "a boolean";
            default:
                return "a value";
        }
    }
    if (JB_ROOT_IS_ARRAY(jb))
        return "a list";
    if (DatumGetPointer(cypher_jsonb_get_field(v, "_path")) != NULL)
        return "a path";
    if (DatumGetPointer(cypher_jsonb_get_field(v, PDB_KEY_SYS_TYPE)) != NULL)
        return "a relationship";
    if (DatumGetPointer(cypher_jsonb_get_field(v, PDB_KEY_SYS_ID)) != NULL)
        return "a node";
    return "a map";
}

/* A key of a JSON object, against a name. */
static inline bool
write_key_is(const JsonbValue *k, const char *name)
{
    size_t      len = strlen(name);

    return k->type == jbvString && (size_t) k->val.string.len == len &&
        memcmp(k->val.string.val, name, len) == 0;
}

/*
 * Whether a node, a relationship or a path is anywhere in jb, by the shape
 * the builders give them: a node carries `_id` and `_labels`, a
 * relationship `_id`, `_type`, `_start` and `_end`, a path a `_path` list.
 * A nested map that merely names one of those keys is ordinary data.
 */
static bool
write_value_holds_entity(Jsonb *jb)
{
    JsonbIterator *it = JsonbIteratorInit(&jb->root);
    JsonbValue  v;
    JsonbIteratorToken tok;
    bool        has_id = false,
                has_labels = false,
                has_type = false,
                has_start = false,
                has_end = false,
                has_path = false,
                at_path = false;

    check_stack_depth();

    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (tok == WJB_KEY)
        {
            has_id |= write_key_is(&v, PDB_KEY_SYS_ID);
            has_labels |= write_key_is(&v, PDB_KEY_SYS_LABELS);
            has_type |= write_key_is(&v, PDB_KEY_SYS_TYPE);
            has_start |= write_key_is(&v, PDB_KEY_SYS_START);
            has_end |= write_key_is(&v, PDB_KEY_SYS_END);
            at_path = write_key_is(&v, "_path");
            continue;
        }
        if ((tok == WJB_VALUE || tok == WJB_ELEM) && v.type == jbvBinary)
        {
            if (tok == WJB_VALUE && at_path &&
                JsonContainerIsArray(v.val.binary.data))
                has_path = true;
            if (write_value_holds_entity(JsonbValueToJsonb(&v)))
                return true;
        }
        at_path = false;
    }
    return (has_id && has_labels) ||
        (has_id && has_type && has_start && has_end) || has_path;
}

/*
 * NaN and the infinities are values (cypher_make_jsonb_float) but not
 * property values: the properties are stored as JSONB, whose text form, the
 * one pg_dump writes, cannot hold them, so a stored one would not restore.
 * Refused by the property's name, anywhere in the value, lists included.
 */
static void
write_value_nonfinite_check(Jsonb *jb, const char *clause, const char *key)
{
    JsonbIterator *it = JsonbIteratorInit(&jb->root);
    JsonbValue  v;
    JsonbIteratorToken tok;

    while ((tok = JsonbIteratorNext(&it, &v, false)) != WJB_DONE)
        if ((tok == WJB_VALUE || tok == WJB_ELEM) && v.type == jbvNumeric &&
            (numeric_is_nan(v.val.numeric) || numeric_is_inf(v.val.numeric)))
            ereport(ERROR,
                    (errcode(ERRCODE_DATATYPE_MISMATCH),
                     errmsg("TypeError: InvalidPropertyType — property \"%s\" cannot "
                            "hold NaN or an infinity (%s)", key ? key : "", clause),
                     errhint("Store a finite number, or null."),
                     PDB_ERRDETAIL("PDB.TypeError.InvalidPropertyType")));
}

/*
 * One property value a write stores (SET n.p, n[k], an entry of a
 * property map, CREATE's and MERGE's maps).  A node, a relationship or a
 * path anywhere in it is no property value -- stored, it is a map carrying
 * the builders' keys, read back as if it were the entity.  A map stays a
 * property value.  SET n.p and n[k] (list_rule) also refuse a list holding
 * maps or lists (Set1 [10]); a property map's entries do not.
 */
static void
write_prop_value_check(Datum v, const char *clause, const char *key,
                       bool list_rule)
{
    Jsonb      *jb;

    if (DatumGetPointer(v) == NULL)
        return;
    jb = DatumGetJsonbP(v);
    write_value_nonfinite_check(jb, clause, key);
    if (JB_ROOT_IS_SCALAR(jb))
        return;
    if (write_value_holds_entity(jb))
        ereport(ERROR,
                (errcode(ERRCODE_DATATYPE_MISMATCH),
                 errmsg("TypeError: InvalidPropertyType — property \"%s\" cannot "
                        "hold a node, a relationship or a path (%s)",
                        key ? key : "", clause),
                 errhint("Store what identifies it, such as id(n) or n.name."),
                 PDB_ERRDETAIL("PDB.TypeError.InvalidPropertyType")));
    if (list_rule && JB_ROOT_IS_ARRAY(jb))
    {
        JsonbIterator *it = JsonbIteratorInit(&jb->root);
        JsonbValue  elem;
        JsonbIteratorToken tok;

        while ((tok = JsonbIteratorNext(&it, &elem, true)) != WJB_DONE)
            if (tok == WJB_ELEM &&
                (elem.type == jbvObject || elem.type == jbvArray ||
                 elem.type == jbvBinary))
                ereport(ERROR,
                        (errcode(ERRCODE_DATATYPE_MISMATCH),
                         errmsg("TypeError: InvalidPropertyType — "
                                "property value cannot be an "
                                "array containing maps or lists"),
                         PDB_ERRDETAIL("PDB.TypeError.InvalidPropertyType")));
    }
}

/*
 * The right side of SET n = / SET n += (and of MERGE's inline forms): a
 * map -- a node or a relationship the planner saw there is stripped to
 * its properties before this.  Anything else, null included, raises: the
 * stored properties are an object, always.  (Set4 [5] and Set5 [1] are a
 * null target, which stays a no-op.)
 */
static void
write_props_map(Datum v, const char *clause)
{
    if (DatumGetPointer(v) != NULL &&
        JB_ROOT_IS_OBJECT(DatumGetJsonbP(v)) &&
        DatumGetPointer(cypher_jsonb_get_field(v, "_path")) == NULL)
        return;
    ereport(ERROR,
            (errcode(ERRCODE_DATATYPE_MISMATCH),
             errmsg("TypeError: %s needs a map, a node or a relationship, but got %s",
                    clause, write_value_kind(v)),
             PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentType")));
}

/* Every entry of a property map a write stores, through the value check. */
static void
write_props_check(Datum props, const char *clause)
{
    JsonbIterator *it;
    JsonbValue  v;
    JsonbIteratorToken tok;
    char       *key = NULL;

    if (DatumGetPointer(props) == NULL)
        return;
    write_props_map(props, clause);
    it = JsonbIteratorInit(&DatumGetJsonbP(props)->root);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (tok == WJB_KEY)
            key = pnstrdup(v.val.string.val, v.val.string.len);
        else if (tok == WJB_VALUE && v.type == jbvBinary)
            write_prop_value_check(JsonbPGetDatum(JsonbValueToJsonb(&v)),
                                   clause, key, false);
        else if (tok == WJB_VALUE && v.type == jbvNumeric &&
                 (numeric_is_nan(v.val.numeric) || numeric_is_inf(v.val.numeric)))
            write_prop_value_check(JsonbPGetDatum(JsonbValueToJsonb(&v)),
                                   clause, key, false);
    }
}

/*
 * A SET / REMOVE target in the row: false for null -- a no-op, as Neo4j
 * -- and true, with its id, for a node or a relationship.  Anything else
 * (a map, a scalar, a list, a path) raises: skipped, the write did nothing
 * and said nothing.  A map that carries an id is taken at its word; the
 * scope guard decides whether the statement may write to it.
 */
static bool
write_target(CypherExecRow *row, int slot, const char *clause,
             const char *var, int64 *id_out)
{
    Datum       v;
    Datum       id;

    if (cypher_row_binding(row, slot, true) != CYPHER_BINDING_VALUE)
        return false;
    v = row->values[slot];
    id = cypher_jsonb_get_field(v, PDB_KEY_SYS_ID);
    if (DatumGetPointer(id) == NULL)
        ereport(ERROR,
                (errcode(ERRCODE_DATATYPE_MISMATCH),
                 errmsg("TypeError: %s needs a node or a relationship, but `%s` is %s",
                        clause, var ? var : "", write_value_kind(v)),
                 PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentType")));
    *id_out = cypher_jsonb_to_int64(id);
    return true;
}

/* A named path's binding after its last create: the path of the elements'
 * values, in order, on each row (CREATE p = ...). */
static void
create_bind_path(const char *path_var, char **elems, int n,
                 CypherExecContext *ctx, CypherResultSet *rs)
{
    int         slot;
    int         r, i;
    Datum      *vals;

    if (path_var == NULL || n <= 0 || rs == NULL)
        return;
    slot = cypher_var_table_lookup(ctx->vars, path_var);
    if (slot < 0)
        return;
    vals = palloc(sizeof(Datum) * n);
    for (r = 0; r < rs->row_count; r++)
    {
        CypherExecRow *row = &rs->rows[r];
        bool        whole = true;

        row_ensure_slots(row, ctx->vars->count);
        for (i = 0; i < n && whole; i++)
        {
            int         es = cypher_var_table_lookup(ctx->vars, elems[i]);

            if (cypher_row_binding(row, es, true) != CYPHER_BINDING_VALUE)
                whole = false;
            else
                vals[i] = row->values[es];
        }
        if (!whole)
            continue;
        row->values[slot] = cypher_make_path_jsonb(vals, n);
        row->nulls[slot] = false;
    }
    pfree(vals);
}

/* A created node's labels, comma-separated, as its binding names them. */
static char *
create_node_label_csv(const CypherPlanCreateNode *cn)
{
    StringInfoData csv;
    int         li;

    initStringInfo(&csv);
    for (li = 0; li < cn->label_count; li++)
    {
        if (li > 0)
            appendStringInfoChar(&csv, ',');
        appendStringInfoString(&csv, cn->labels[li]);
    }
    return csv.data;
}

/* Its labels as the row stores them: {Person,Manager}, or {""} for a node
 * with none. */
static Datum
create_node_labels_datum(const CypherPlanCreateNode *cn)
{
    Datum      *ld = (Datum *) palloc(sizeof(Datum) * Max(cn->label_count, 1));
    int         i;

    for (i = 0; i < cn->label_count; i++)
        ld[i] = CStringGetTextDatum(cn->labels[i]);
    if (cn->label_count == 0)
        ld[0] = CStringGetTextDatum("");
    return PointerGetDatum(construct_array_builtin(ld, Max(cn->label_count, 1), TEXTOID));
}

/*
 * One node, inserted under the next free value of pdb_node_id_seq: an id
 * another transaction was still inserting is absorbed, and the insert is
 * tried again with the next value; after ten collisions the sequence is
 * moved past the held values.  Answers the
 * id; *stored_props is the properties the insert stored, (Datum) 0 when
 * null.  A NULL props_text stores '{}'.
 */
static int64
create_node_insert_row(const char *create_type, const char *props_text,
                       int graph_id, Datum labels, Datum *stored_props)
{
    int         create_retries;
    bool        isnull;
    int64       new_id;

    for (create_retries = 0; create_retries <= 10; create_retries++)
    {
        uint64      inserted;

        if (create_retries == 10)
        {
            /* Last-ditch: find the smallest unused id > current sequence
             * value (skip pre-existing low explicit ids inserted via
             * pdb_create_node) and resync the sequence to it.  Deliberately
             * does not jump to MAX(node_id) -- that would carry the
             * sequence past boundary ids test/edge data inserts
             * (2147483647), spending the id range on one outlier. */
            SPI_execute("SELECT setval('pdb_node_id_seq', "
                        "  (SELECT MIN(g) FROM "
                        "    generate_series(last_value + 1, last_value + 10000) g "
                        "    LEFT JOIN pdb_nodes n ON n.node_id = g "
                        "    WHERE n.node_id IS NULL)) "
                        "FROM pdb_node_id_seq", false, 0);
        }
        inserted = cypher_node_insert(create_type, props_text, graph_id, labels);
        if (inserted > 0)
        {
            new_id = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                                 SPI_tuptable->tupdesc, 1, &isnull));
            *stored_props = cypher_stored_node_props();
            SPI_freetuptable(SPI_tuptable);
            return new_id;
        }
        /* Nothing inserted: the sequence value collided; the next one */
    }
    ereport(ERROR,
            (errcode(ERRCODE_INTERNAL_ERROR),
             errmsg("cypher CREATE node: INSERT failed after retries and resync")));
    return 0;                   /* keep the compiler quiet */
}

/*
 * A property map the write checks pass unchanged, read in one pass: an
 * object none of whose keys is an engine key (pdb_is_engine_key; the
 * reserved fields are among them) and whose values are all non-null
 * scalars.  pdb_reject_engine_keys and
 * write_props_check raise nothing for it, and strip_null_properties
 * returns it as it is; anything else takes those three.  keys_plain: the
 * keys are known to pass (create_literal_keys_plain), so only the values
 * are read.
 */
static bool
create_props_plain(Datum props, bool keys_plain)
{
    Jsonb      *jb;
    JsonbIterator *it;
    JsonbValue  v;
    JsonbIteratorToken tok;

    if (DatumGetPointer(props) == NULL)
        return false;
    jb = DatumGetJsonbP(props);
    if (!JB_ROOT_IS_OBJECT(jb) || JB_ROOT_IS_SCALAR(jb))
        return false;
    if (keys_plain)
    {
        bool        any_null, any_container;

        pdb_jsonb_object_values(&jb->root, &any_null, &any_container);
        return !any_null && !any_container;
    }
    it = JsonbIteratorInit(&jb->root);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (tok == WJB_KEY)
        {
            if (v.val.string.len == 0 ||
                pdb_is_engine_key(v.val.string.val, v.val.string.len))
                return false;
        }
        else if (tok == WJB_VALUE && (v.type == jbvNull || v.type == jbvBinary))
            return false;
    }
    return true;
}

/* Whether a CREATE's property map is a map literal, without a spread,
 * none of whose keys is empty or an engine key: every map it evaluates to
 * has those keys and no other. */
static bool
create_literal_keys_plain(const CypherAstNode *props)
{
    const CypherAstLiteralMap *map;
    int         i;

    if (props == NULL || props->tag != CYP_AST_LITERAL_MAP)
        return false;
    map = (const CypherAstLiteralMap *) props;
    for (i = 0; i < map->entries.count; i++)
    {
        const CypherAstMapEntry *e = (const CypherAstMapEntry *) map->entries.items[i];

        if (e->is_spread || e->key == NULL || e->key[0] == '\0' ||
            pdb_is_engine_key(e->key, (int) strlen(e->key)))
            return false;
    }
    return true;
}

/* The properties a created node or relationship counts in properties_set:
 * the keys of the map written, nulls already dropped.  (Datum) 0 is none. */
static int
created_property_count(Datum props)
{
    Jsonb      *jb;

    if (DatumGetPointer(props) == NULL)
        return 0;
    jb = DatumGetJsonbP(props);
    return JB_ROOT_IS_OBJECT(jb) ? (int) JB_ROOT_COUNT(jb) : 0;
}

/*
 * Append to an UPDATE of pdb_nodes' RETURNING list how many of the named
 * labels the node had before the UPDATE, each name counted once: a label
 * set on a node that has it, or removed from one that lacks it, changes
 * nothing and so is not counted.  The sub-select reads the row under the
 * snapshot the UPDATE started with, which does not see the UPDATE's own
 * work.  Nor, under READ COMMITTED, does it see a commit the UPDATE waited
 * for: where another transaction made the same change first both count it,
 * and where it made the opposite change this one counts nothing.
 */
static void
append_labels_held(StringInfo sql, const char *label, char **extra, int extra_count)
{
    char *q = quote_literal_cstr(label);
    int i;

    appendStringInfo(sql,
                     ", (SELECT count(DISTINCT named.label) FROM pdb_nodes o, "
                     "unnest(ARRAY[%s",
                     q);
    pfree(q);
    for (i = 0; i < extra_count; i++)
    {
        q = quote_literal_cstr(extra[i]);
        appendStringInfo(sql, ", %s", q);
        pfree(q);
    }
    appendStringInfoString(sql, "]::text[]) AS named(label) WHERE o.node_id = pdb_nodes.node_id "
                                "AND named.label = ANY(o.node_labels))");
}

/* The count append_labels_held() put in column col of the row returned. */
static int64
returned_labels_held(int col)
{
    bool isnull;
    Datum d = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, col, &isnull);

    return isnull ? 0 : DatumGetInt64(d);
}

/* The labels a created node counts in labels_added: each distinct name. */
static int
created_label_count(char **labels, int count)
{
    int         distinct = 0;
    int         i, j;

    for (i = 0; i < count; i++)
    {
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < i; j++)
            if (strcmp(labels[i], labels[j]) == 0)
                break;
        if (j == i)
            distinct++;
    }
    return distinct;
}

static bool create_node_batch_applies(CypherPlanCreateNode *cn, CypherExecContext *ctx,
                                      CypherResultSet *child_rs);
static CypherResultSet *apply_create_node_batch(CypherPlanCreateNode *cn,
                                                CypherExecContext *ctx,
                                                CypherResultSet *child_rs);

CypherResultSet *
apply_create_node_to_rs(CypherPlanCreateNode *cn, CypherExecContext *ctx,
                        CypherResultSet *child_rs)
{
    CypherResultSet *rs;
    int slot_count;
    int i;
    Datum labels = (Datum) 0;   /* the row's node_labels, built at the first */

    if (child_rs == NULL)
        return NULL;
    if (create_node_batch_applies(cn, ctx, child_rs))
        return apply_create_node_batch(cn, ctx, child_rs);

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    slot_count = ctx->vars->count;
    if (slot_count == 0) slot_count = 1;

    for (i = 0; i < child_rs->row_count; i++)
    {
        CypherExecRow *input_row = &child_rs->rows[i];
        CypherExecRow new_row;
        int var_slot = -1;
        int64 new_id;
        Datum stored_props = (Datum) 0;
        char *label;
        char *props_text = NULL;
        Datum props_datum = (Datum) 0;
        bool has_props = false;
        Datum node_jb;

        CHECK_FOR_INTERRUPTS();

        /* A variable in scope names that binding and creates nothing.
         * Bound to null it is still bound: the row goes on with the slot
         * null, and the relationship that names it raises
         * (create_endpoint_id) -- a null never becomes a new node. */
        if (cn->variable)
        {
            var_slot = cypher_var_table_lookup(ctx->vars, cn->variable);
            if (cypher_row_binding(input_row, var_slot, cn->var_bound_before)
                != CYPHER_BINDING_FREE)
            {
                cypher_rs_add_row(rs, input_row);
                continue;
            }
        }

        /* Checked here, not at the clause's dispatch: a chain of CREATE
         * clauses is unrolled into these calls. */
        mutate_require_labels(ctx, cn->labels, cn->label_count, "CREATE");

        /* All its labels, comma-separated, for the binding */
        label = create_node_label_csv(cn);

        /* Evaluate properties */
        if (cn->properties)
        {
            props_datum = cypher_eval_expr(cn->properties, input_row, ctx);
            pdb_reject_engine_keys(props_datum, "CREATE");
            write_props_check(props_datum, "CREATE");
            has_props = (DatumGetPointer(props_datum) != NULL);
            if (has_props)
            {
                /* Cypher: null property values silently drop the
                 * key from the map.  CREATE (n {p: null}) -> node
                 * with no `p`. */
                props_datum = strip_null_properties(props_datum);
                /* Constraints and contracts are checked on the table, for
                 * every label (graph_constraints.c). */
                props_text = DatumGetCString(
                    DirectFunctionCall1(jsonb_out, props_datum));
            }
        }

        /* INSERT via SPI with an inline nextval and RETURNING for
         * collision-safe atomic ID assignment (create_node_insert_row). */
        /* A topology graph's node is a row of its source table. */
        if (!topology_node_create(ctx, cn, has_props ? props_datum : (Datum) 0,
                                  &new_id, &stored_props))
        {
            if (labels == (Datum) 0)
                labels = create_node_labels_datum(cn);
            new_id = create_node_insert_row((cn->label_count > 0) ? cn->labels[0] : "",
                                            props_text, ctx->graph_id, labels,
                                            &stored_props);
        }
        ctx->counters.nodes_created++;
        ctx->counters.properties_set += created_property_count(props_datum);
        ctx->counters.labels_added += created_label_count(cn->labels, cn->label_count);

        /* Membership: a named graph's junction row is written by the
         * insert's own statement trigger (_pdb_node_graphs_maintain, as the
         * table's owner -- the caller may hold no grant on the junction);
         * the default graph's is the row's in_default bit. */

        /* Re-read at the clause's flush while a predicate could hide it. */
        cypher_scope_written_node(ctx, new_id);

        /* Bind the stored row: its properties as the insert left them */
        node_jb = cypher_build_node_jsonb(new_id, label,
                                          stored_props != (Datum) 0 ? stored_props
                                          : has_props ? props_datum : (Datum) 0,
                                          stored_props == (Datum) 0 && !has_props);

        new_row = cypher_row_copy(input_row);
        row_ensure_slots(&new_row, slot_count);

        if (var_slot >= 0 && var_slot < slot_count)
        {
            new_row.values[var_slot] = node_jb;
            new_row.nulls[var_slot] = false;
        }

        cypher_rs_add_row(rs, &new_row);
    }

    create_bind_path(cn->path_var, cn->path_elems, cn->path_elem_count, ctx, rs);
    return rs;
}

CypherResultSet *
exec_create_node(CypherPlanCreateNode *cn, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;

    if (cn->base.child)
        child_rs = cypher_exec_plan(cn->base.child, ctx);
    else if (ctx->foreach_feed_rs != NULL)
        child_rs = ctx->foreach_feed_rs;
    else
    {
        CypherExecRow empty;
        child_rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(child_rs);
        cypher_row_init(&empty, ctx->vars->count > 0 ? ctx->vars->count : 1);
        cypher_rs_add_row(child_rs, &empty);
    }

    return apply_create_node_to_rs(cn, ctx, child_rs);
}

/* ============================================================================
 * CreateEdge: Create a new edge in pdb_edges
 * ============================================================================ */

/*
 * A relationship CREATE over many rows writes them in statements of many
 * rows: one insert per row would parse and plan its text each time, and
 * fire every statement trigger on the topology once per row.  The rows
 * are checked first, in order, as one row's are; their ids are drawn in
 * row order; then the statements write them; then each row's
 * relationship is bound.
 *
 * Checking every row before writing any is the per-row path's answer only
 * when a row's checks read nothing an earlier row wrote, so the batch runs
 * only when nothing reads the graph between the rows:
 *   - no scope and no row-security restriction: an endpoint's visibility
 *     check runs SQL a setting supplies, which can read relationships;
 *   - a property map built from values (create_props_value_only);
 *   - no enabled edge-create hook, and no trigger on the topology or the
 *     payload that is not the extension's: user code that runs per row.
 * A statement closes at 10,000 rows or plexaridb.create_batch_max_kb of
 * property maps.  plexaridb.create_edge_batch off writes one a row.
 */
#define CREATE_EDGE_BATCH_ROWS 10000

/*
 * Functions of values alone: none reads the graph or runs SQL.  A function
 * not named here sends the clause one row at a time.
 */
static const char *const create_value_funcs[] = {
    "abs", "ceil", "coalesce", "date", "datetime", "duration", "exp", "floor",
    "head", "last", "left", "localdatetime", "localtime", "log", "log10",
    "ltrim", "rand", "randomuuid", "range", "replace", "reverse", "right",
    "round", "rtrim", "sign", "size", "split", "sqrt", "substring", "time",
    "timestamp", "toboolean", "tobooleanornull", "tofloat", "tofloatornull",
    "tointeger", "tointegerornull", "tolower", "tostring", "tostringornull",
    "toupper", "trim",
};

static bool create_props_value_only(const CypherAstNode *e, bool *calls);

static bool
create_list_value_only(const CypherAstList *list, bool *calls)
{
    int         i;

    for (i = 0; i < list->count; i++)
        if (!create_props_value_only(list->items[i], calls))
            return false;
    return true;
}

/*
 * Is a property expression built from values alone: literals, parameters,
 * variables, property and map access, operators, CASE, and the functions
 * above over those?  A pattern, a subquery, a comprehension or any other
 * form answers no -- the safe direction.  *calls is set when it calls a
 * function: a name above is a built-in only while no user function
 * shares it (create_udf_shadows).
 */
static bool
create_props_value_only(const CypherAstNode *e, bool *calls)
{
    check_stack_depth();
    if (e == NULL)
        return true;
    switch (e->tag)
    {
        case CYP_AST_LITERAL_INT:
        case CYP_AST_LITERAL_FLOAT:
        case CYP_AST_LITERAL_STRING:
        case CYP_AST_LITERAL_BOOL:
        case CYP_AST_LITERAL_NULL:
        case CYP_AST_PARAM:
        case CYP_AST_IDENT:
            return true;
        case CYP_AST_LITERAL_LIST:
            return create_list_value_only(&((const CypherAstLiteralList *) e)->elements, calls);
        case CYP_AST_LITERAL_MAP:
            return create_list_value_only(&((const CypherAstLiteralMap *) e)->entries, calls);
        case CYP_AST_MAP_ENTRY:
            return create_props_value_only(((const CypherAstMapEntry *) e)->value, calls);
        case CYP_AST_PROP_ACCESS:
            return create_props_value_only(((const CypherAstPropAccess *) e)->expr, calls);
        case CYP_AST_BINARY_OP:
            {
                const CypherAstBinaryOp *b = (const CypherAstBinaryOp *) e;

                return create_props_value_only(b->left, calls) &&
                    create_props_value_only(b->right, calls);
            }
        case CYP_AST_UNARY_OP:
            return create_props_value_only(((const CypherAstUnaryOp *) e)->operand, calls);
        case CYP_AST_FUNC_CALL:
            {
                const CypherAstFuncCall *f = (const CypherAstFuncCall *) e;
                size_t      i;

                if (f->func_name == NULL || f->distinct)
                    return false;
                *calls = true;
                for (i = 0; i < lengthof(create_value_funcs); i++)
                    if (pg_strcasecmp(f->func_name, create_value_funcs[i]) == 0)
                        return create_list_value_only(&f->args, calls);
                return false;
            }
        case CYP_AST_CASE:
            {
                const CypherAstCase *c = (const CypherAstCase *) e;

                return create_props_value_only(c->test_expr, calls) &&
                    create_list_value_only(&c->whens, calls) &&
                    create_props_value_only(c->else_expr, calls);
            }
        case CYP_AST_CASE_WHEN:
            {
                const CypherAstCaseWhen *w = (const CypherAstCaseWhen *) e;

                return create_props_value_only(w->when_expr, calls) &&
                    create_props_value_only(w->then_expr, calls);
            }
        case CYP_AST_SUBSCRIPT:
            {
                const CypherAstSubscript *sub = (const CypherAstSubscript *) e;

                return create_props_value_only(sub->expr, calls) &&
                    create_props_value_only(sub->index, calls);
            }
        case CYP_AST_SLICE:
            {
                const CypherAstSlice *sl = (const CypherAstSlice *) e;

                return create_props_value_only(sl->expr, calls) &&
                    create_props_value_only(sl->start, calls) &&
                    create_props_value_only(sl->end, calls);
            }
        case CYP_AST_TYPE_CAST:
            return create_props_value_only(((const CypherAstTypeCast *) e)->expr, calls);
        default:
            return false;
    }
}

/*
 * A user function under one of the names above: the call dispatches to the
 * built-in, but a call the built-in does not take falls through to the user
 * function, whose body is Cypher that can read the graph.  Read as the
 * registry's owner.  The name is compared regardless of case, which is
 * deliberately wider than cypher_call_udf's exact match: a function that
 * differs from a built-in only in case cannot be called in its place, but
 * counting it as a shadow only sends the clause the slower way, which is
 * always correct.
 */
static bool
create_udf_shadows(void)
{
    Oid         argtypes[1] = {TEXTARRAYOID};
    Datum       args[1];
    Datum       names[lengthof(create_value_funcs)];
    bool        shadows;
    size_t      i;

    if (!OidIsValid(pdb_relid("pdb_cypher_udfs")))
        return false;
    for (i = 0; i < lengthof(create_value_funcs); i++)
        names[i] = CStringGetTextDatum(create_value_funcs[i]);
    args[0] = PointerGetDatum(construct_array_builtin(names,
                                                      (int) lengthof(create_value_funcs),
                                                      TEXTOID));
    if (pdb_read_as_owner("pdb_cypher_udfs",
                          psprintf("SELECT 1 FROM %s WHERE lower(func_name) = ANY ($1) LIMIT 1",
                                   pdb_ext_qualified("pdb_cypher_udfs")),
                          1, argtypes, args, 1) != SPI_OK_SELECT)
        elog(ERROR, "reading the user function registry failed");
    shadows = SPI_processed > 0;
    SPI_freetuptable(SPI_tuptable);
    return shadows;
}

/*
 * An enabled node- or edge-create hook, when the hook registry is
 * installed.  Read as its owner: the hook triggers read it as theirs
 * (SECURITY DEFINER), and a caller may hold no grant on it.  With no
 * registry in the extension's schema, the hook triggers on the table
 * answer: present, a hook may run, and the clause goes one row at a time.
 */
static bool
create_hook_enabled(bool node)
{
    Oid         relid = pdb_relid("pdb_graph_hooks");
    StringInfoData sql;
    bool        enabled;

    if (!OidIsValid(relid))
    {
        Oid         argtypes[1] = {OIDOID};
        Datum       args[1];

        args[0] = ObjectIdGetDatum(pdb_relid(node ? "pdb_nodes" : "pdb_edges_topology"));
        if (SPI_execute_with_args(node
                                  ? "SELECT 1 FROM pg_catalog.pg_trigger WHERE tgrelid = $1 "
                                    "AND tgname IN ('aaa_pdb_node_before_hook', "
                                    "'aab_pdb_node_after_hook') LIMIT 1"
                                  : "SELECT 1 FROM pg_catalog.pg_trigger WHERE tgrelid = $1 "
                                    "AND tgname IN ('aaa_pdb_edge_before_hook', "
                                    "'aab_pdb_edge_after_hook') LIMIT 1",
                                  1, argtypes, args, NULL, true, 1) != SPI_OK_SELECT)
            elog(ERROR, "reading the graph table's triggers failed");
        enabled = SPI_processed > 0;
        SPI_freetuptable(SPI_tuptable);
        return enabled;
    }
    initStringInfo(&sql);
    appendStringInfo(&sql,
                     "SELECT 1 FROM %s.pdb_graph_hooks WHERE enabled AND event_type IN "
                     "(%s) LIMIT 1",
                     quote_identifier(get_namespace_name(get_rel_namespace(relid))),
                     node ? "'before_node_create', 'after_node_create'"
                          : "'before_edge_create', 'after_edge_create'");
    if (mutate_read_as_owner(sql.data, "pdb_graph_hooks") != SPI_OK_SELECT)
        elog(ERROR, "reading the hook registry failed");
    enabled = SPI_processed > 0;
    SPI_freetuptable(SPI_tuptable);
    pfree(sql.data);
    return enabled;
}

/*
 * A trigger on the table that is not the extension's: its function lives
 * outside the extension's schema.  It is user code like a hook, and a
 * statement of many rows runs it otherwise than one statement a row does
 * (a statement trigger once instead of once a row; a row's AFTER trigger
 * at the statement's end instead of before the next row's BEFORE), so the
 * clause goes one row at a time.  A constraint's internal trigger (a
 * foreign key) checks each row the same either way, and a disabled one
 * runs in neither.
 */
static bool
rel_runs_user_trigger(Relation rel)
{
    Oid         nsp = pdb_extension_namespace();
    int         i;

    if (rel->trigdesc == NULL)
        return false;
    for (i = 0; i < rel->trigdesc->numtriggers; i++)
    {
        const Trigger *t = &rel->trigdesc->triggers[i];

        if (t->tgisinternal || t->tgenabled == TRIGGER_DISABLED)
            continue;
        if (get_func_namespace(t->tgfoid) != nsp)
            return true;
    }
    return false;
}

static bool
create_table_runs_user_trigger(const char *table)
{
    Oid         relid = pdb_relid(table);
    Relation    rel;
    bool        user;

    if (!OidIsValid(relid))
        return false;
    rel = relation_open(relid, AccessShareLock);
    pdb_rule_guard_refuse_rel(rel);
    user = rel_runs_user_trigger(rel);
    relation_close(rel, AccessShareLock);
    return user;
}

/*
 * The rows a batch statement takes from lo: at most rows, and at most
 * plexaridb.create_batch_max_kb of property maps -- one statement's arrays
 * stay far below the 1 GB a value may hold, whatever the maps carry.  A row
 * alone over the budget is a statement of its own, as one row's insert
 * would write it.
 */
static int
create_batch_chunk(const Datum *props, const bool *props_null, int lo, int n,
                   int rows)
{
    int64       budget = (int64) plexaridb_create_batch_max_kb * 1024;
    int64       bytes = 0;
    int         m = 0;

    while (lo + m < n && m < rows)
    {
        int64       b = props_null[lo + m] ? 0
            : (int64) VARSIZE_ANY(DatumGetPointer(props[lo + m]));

        if (m > 0 && bytes + b > budget)
            break;
        bytes += b;
        m++;
    }
    return m;
}

static bool
create_edge_batch_applies(CypherPlanCreateEdge *ce, CypherExecContext *ctx,
                          int nrows)
{
    bool        calls = false;

    return plexaridb_create_edge_batch && nrows > 1 &&
        !cypher_exec_scope_active(ctx) &&
        !pdb_session_restricted() &&
        !pdb_row_security_restricts() &&
        create_props_value_only(ce->properties, &calls) &&
        !(calls && create_udf_shadows()) &&
        !create_hook_enabled(false) &&
        !create_table_runs_user_trigger("pdb_edges_topology") &&
        !create_table_runs_user_trigger("pdb_edge_payload");
}

/*
 * A node CREATE over many rows writes them in statements of many rows, as
 * the relationship CREATE does and under the same conditions (the
 * comment above create_edge_batch_applies), with a node-create hook and a
 * trigger on the nodes that is not the extension's in place of their edge
 * forms.  The rows that create a node are checked in order as one row's
 * are; their ids are drawn in row order, passing over every id a node
 * holds (pdb_tam_next_node_ids); then a statement of up to 10,000 rows
 * writes them, in a subtransaction; then each row is bound from what the
 * statement returned.  A statement that meets an id another transaction
 * was still inserting -- the insert waits on the id's mark and refuses --
 * writes nothing, and its rows go one at a time (create_node_insert_row)
 * with the maps already evaluated.  Past the marks a transaction keeps, the
 * meeting is refused at the second commit instead (pdb_tam_tuple_insert).
 * plexaridb.create_node_batch off writes one a row.
 */
#define CREATE_NODE_BATCH_ROWS 10000

static bool
create_node_batch_applies(CypherPlanCreateNode *cn, CypherExecContext *ctx,
                          CypherResultSet *child_rs)
{
    bool        calls = false;
    int         nfree = 0;
    int         var_slot;
    int         i;

    if (!plexaridb_create_node_batch || child_rs->row_count < 2)
        return false;
    var_slot = cn->variable ? cypher_var_table_lookup(ctx->vars, cn->variable) : -1;
    for (i = 0; i < child_rs->row_count && nfree < 2; i++)
        if (!cn->variable ||
            cypher_row_binding(&child_rs->rows[i], var_slot, cn->var_bound_before)
            == CYPHER_BINDING_FREE)
            nfree++;
    return nfree > 1 &&
        !pdb_external_graph(ctx->graph_id) &&
        !cypher_exec_scope_active(ctx) &&
        !pdb_session_restricted() &&
        !pdb_row_security_restricts() &&
        create_props_value_only(cn->properties, &calls) &&
        !(calls && create_udf_shadows()) &&
        !create_hook_enabled(true) &&
        !create_table_runs_user_trigger("pdb_nodes");
}

/* As the relationship batch's: prepared once, generic, schema-qualified,
 * prepared again on a new extension schema.  Two forms: one returning each
 * row's stored properties, and one its id alone, for a caller that does not
 * read them back. */
static SPIPlanPtr create_node_batch_plan[2] = {NULL, NULL};
static Oid  create_node_batch_plan_nsp[2] = {InvalidOid, InvalidOid};

static SPIPlanPtr
create_node_batch_statement(bool with_props)
{
    Oid         nsp = pdb_extension_namespace();
    Oid         types[5] = {INT8ARRAYOID, JSONBARRAYOID, TEXTOID, INT4OID, TEXTARRAYOID};
    int         f = with_props ? 1 : 0;
    StringInfoData sql;
    SPIPlanPtr  plan;

    if (create_node_batch_plan[f] != NULL && nsp == create_node_batch_plan_nsp[f])
        return create_node_batch_plan[f];
    if (create_node_batch_plan[f] != NULL)
        SPI_freeplan(create_node_batch_plan[f]);
    create_node_batch_plan[f] = NULL;
    if (!OidIsValid(nsp))
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_SCHEMA),
                 errmsg("the plexaridb extension's schema is not installed")));
    /* A row without a map stores '{}', as one row's insert does.  A plain
     * INSERT ... RETURNING, answering SPI_OK_INSERT_RETURNING: no CTE, so
     * nothing in it is a data-modifying statement in WITH. */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "INSERT INTO %s.pdb_nodes "
        "  (node_id, node_type, properties, graph_id, node_labels) "
        "  SELECT u.id, $3, COALESCE(u.p, '{}'::pg_catalog.jsonb), $4, $5 "
        "  FROM ROWS FROM (pg_catalog.unnest($1), pg_catalog.unnest($2)) AS u (id, p) "
        "  RETURNING node_id%s",
        quote_identifier(get_namespace_name(nsp)),
        with_props ? ", properties" : "");
    plan = SPI_prepare_cursor(sql.data, 5, types, CURSOR_OPT_GENERIC_PLAN);
    if (plan == NULL || SPI_keepplan(plan) != 0)
        elog(ERROR, "preparing the node batch failed: %s",
             SPI_result_code_string(SPI_result));
    pfree(sql.data);
    create_node_batch_plan[f] = plan;
    create_node_batch_plan_nsp[f] = nsp;
    return plan;
}

typedef struct CreateNodeSlot
{
    int64       id;
    int         k;
} CreateNodeSlot;

static int
create_node_slot_cmp(const void *a, const void *b)
{
    int64       x = ((const CreateNodeSlot *) a)->id;
    int64       y = ((const CreateNodeSlot *) b)->id;

    return x < y ? -1 : x > y ? 1 : 0;
}

/*
 * The node batch written as COPY writes rows, without the statement's plan:
 * the result relation opened from a range table entry that asks the
 * statement's privileges, each row built with the table's defaults, its
 * BEFORE ROW triggers run, its constraints checked, the row and its index
 * entries inserted, its AFTER ROW triggers queued with the statement's
 * transition capture, and the statement triggers around them.  Every
 * trigger of the table runs as the statement runs it; what the plan gave
 * otherwise is asked here: a rule, row security, a trigger that is not the
 * extension's, a CHECK constraint or a generated column declines to the
 * statement.  Writing directly needs PostgreSQL 16 or later (permission
 * infos); on an earlier version, and with
 * plexaridb.create_node_batch_direct off, the batch goes through the
 * statement.
 */
#if PG_VERSION_NUM >= 160000
#define PDB_NODE_BATCH_DIRECT 1
#endif

static int64 create_node_batch_direct_runs = 0;

int64
cypher_create_node_batch_direct_count(void)
{
    return create_node_batch_direct_runs;
}

/* The written columns, the statement's INSERT list. */
static const char *const node_batch_cols[5] =
    {"node_id", "node_type", "properties", "graph_id", "node_labels"};

/*
 * Whether this call writes directly: the switch, then the table's shape,
 * asked at each call (a rule or a trigger created since the clause began
 * is seen), under the lock the insert holds to the transaction's end.
 */
static Oid
create_node_batch_direct_relid(void)
{
#ifdef PDB_NODE_BATCH_DIRECT
    Oid         relid;
    Relation    rel;
    TupleConstr *constr;
    bool        ok;
    int         i;

    /* A tenant's rows go through the statement, as every direct writer's
     * do (check-tenant-stamp.sh); the batch's gate declines one first. */
    if (!plexaridb_create_node_batch_direct || pdb_tenant_active())
        return InvalidOid;
    relid = pdb_relid("pdb_nodes");
    if (!OidIsValid(relid))
        return InvalidOid;
    rel = table_open(relid, RowExclusiveLock);
    constr = rel->rd_att->constr;
    ok = rel->rd_rel->relkind == RELKIND_RELATION &&
        !rel->rd_rel->relrowsecurity && !rel->rd_rel->relforcerowsecurity &&
        rel->rd_rules == NULL &&
        RelationGetNumberOfAttributes(rel) == 9 &&
        !rel_runs_user_trigger(rel);
    if (ok && constr != NULL)
    {
        ok = constr->num_check == 0 && !constr->has_generated_stored;
#if PG_VERSION_NUM >= 180000
        ok = ok && !constr->has_generated_virtual;
#endif
    }
    for (i = 0; ok && i < 5; i++)
        ok = attnameAttNum(rel, node_batch_cols[i], false) != InvalidAttrNumber;
    table_close(rel, NoLock);
    return ok ? relid : InvalidOid;
#else
    return InvalidOid;
#endif
}

#ifdef PDB_NODE_BATCH_DIRECT
/* Two varlenas of one value: the same bytes once each is detoasted, so a
 * trigger's rebuilt row with a short header compares equal. */
static bool
node_batch_varlena_same(Datum a, Datum b)
{
    struct varlena *x, *y;

    if (a == b)
        return true;
    x = PG_DETOAST_DATUM(a);
    y = PG_DETOAST_DATUM(b);
    return VARSIZE(x) == VARSIZE(y) && memcmp(x, y, VARSIZE(x)) == 0;
}

/*
 * Writes the batch; true when every row went in as sent, false when a
 * BEFORE trigger dropped a row or changed its id, type, graph or labels
 * (the caller rolls the subtransaction back and goes a row at a time, as a
 * statement answering other ids does).  stored[k], when asked, is row k's
 * properties as the insert left them, the statement's RETURNING.
 */
static bool
create_node_batch_direct(Oid relid, const int64 *ids, Datum *props,
                         bool *props_null, int m, const char *node_type,
                         int32 graph_id, Datum labels, Datum *stored)
{
    MemoryContext oldcxt = CurrentMemoryContext;
    EState     *estate = CreateExecutorState();
    MemoryContext qcxt = estate->es_query_cxt;
    volatile bool matched = true;

    PG_TRY();
    {
        RangeTblEntry *rte;
        RTEPermissionInfo *perm;
        List       *perminfos = NIL;
        ResultRelInfo *rri;
        Relation    rel;
        TupleDesc   td;
        TransitionCaptureState *tcs;
        TupleTableSlot *slot;
        ExprContext *econtext;
        int         natts;
        int         att[5];
        ExprState **defexpr;
        Datum      *defval;
        bool       *defnull;
        Datum       type_d, empty;
        int         i, k;

        MemoryContextSwitchTo(qcxt);
        rte = makeNode(RangeTblEntry);
        rte->rtekind = RTE_RELATION;
        rte->relid = relid;
        rte->relkind = RELKIND_RELATION;
        rte->rellockmode = RowExclusiveLock;
        perm = addRTEPermissionInfo(&perminfos, rte);
        /* The statement's: INSERT on its five columns, and SELECT on what
         * its RETURNING reads. */
        perm->requiredPerms = ACL_INSERT | ACL_SELECT;
        rel = table_open(relid, NoLock);
        for (i = 0; i < 5; i++)
        {
            att[i] = attnameAttNum(rel, node_batch_cols[i], false);
            perm->insertedCols = bms_add_member(perm->insertedCols,
                                                att[i] - FirstLowInvalidHeapAttributeNumber);
        }
        table_close(rel, NoLock);
        perm->selectedCols = bms_make_singleton(att[0] - FirstLowInvalidHeapAttributeNumber);
        if (stored != NULL)
            perm->selectedCols = bms_add_member(perm->selectedCols,
                                                att[2] - FirstLowInvalidHeapAttributeNumber);
        (void) ExecCheckPermissions(list_make1(rte), perminfos, true);
#if PG_VERSION_NUM >= 180000
        ExecInitRangeTable(estate, list_make1(rte), perminfos, bms_make_singleton(1));
#else
        ExecInitRangeTable(estate, list_make1(rte), perminfos);
#endif
        rri = makeNode(ResultRelInfo);
        ExecInitResultRelation(estate, rri, 1);
        rel = rri->ri_RelationDesc;
        ExecOpenIndices(rri, false);
        td = RelationGetDescr(rel);
        natts = td->natts;

        /* The statement's snapshot and command, as SPI gives a statement
         * that writes. */
        PushActiveSnapshot(GetTransactionSnapshot());
        CommandCounterIncrement();
        UpdateActiveSnapshotCommandId();
        estate->es_snapshot = GetActiveSnapshot();
        estate->es_output_cid = GetCurrentCommandId(true);
        econtext = GetPerTupleExprContext(estate);

        /* The other columns take the table's defaults: one not volatile is
         * evaluated once, as the statement's now() is one value. */
        defexpr = (ExprState **) palloc0(sizeof(ExprState *) * natts);
        defval = (Datum *) palloc0(sizeof(Datum) * natts);
        defnull = (bool *) palloc(sizeof(bool) * natts);
        for (i = 0; i < natts; i++)
        {
            Node       *d;
            Expr       *e;

            defnull[i] = true;
            if (TupleDescAttr(td, i)->attisdropped ||
                i + 1 == att[0] || i + 1 == att[1] || i + 1 == att[2] ||
                i + 1 == att[3] || i + 1 == att[4])
                continue;
            d = build_column_default(rel, i + 1);
            if (d == NULL)
                continue;
            e = expression_planner((Expr *) d);
            if (contain_volatile_functions((Node *) e))
                defexpr[i] = ExecInitExpr(e, NULL);
            else
                defval[i] = ExecEvalExpr(ExecInitExpr(e, NULL), econtext, &defnull[i]);
        }
        type_d = CStringGetTextDatum(node_type);
        empty = DirectFunctionCall1(jsonb_in, CStringGetDatum("{}"));

        slot = table_slot_create(rel, &estate->es_tupleTable);
        AfterTriggerBeginQuery();
        tcs = MakeTransitionCaptureState(rel->trigdesc, relid, CMD_INSERT);
        ExecBSInsertTriggers(estate, rri);
        for (k = 0; k < m; k++)
        {
            List       *recheck = NIL;
            bool        isnull;

            CHECK_FOR_INTERRUPTS();
            /* In the query's memory, as the executor runs a row: a
             * trigger's function is looked up into it on its first call. */
            ExecClearTuple(slot);
            ResetPerTupleExprContext(estate);
            for (i = 0; i < natts; i++)
            {
                if (defexpr[i] != NULL)
                    slot->tts_values[i] = ExecEvalExprSwitchContext(defexpr[i], econtext,
                                                                    &slot->tts_isnull[i]);
                else
                {
                    slot->tts_values[i] = defval[i];
                    slot->tts_isnull[i] = defnull[i];
                }
            }
            slot->tts_values[att[0] - 1] = Int64GetDatum(ids[k]);
            slot->tts_isnull[att[0] - 1] = false;
            slot->tts_values[att[1] - 1] = type_d;
            slot->tts_isnull[att[1] - 1] = false;
            slot->tts_values[att[2] - 1] = props_null[k] ? empty : props[k];
            slot->tts_isnull[att[2] - 1] = false;
            slot->tts_values[att[3] - 1] = Int32GetDatum(graph_id);
            slot->tts_isnull[att[3] - 1] = false;
            slot->tts_values[att[4] - 1] = labels;
            slot->tts_isnull[att[4] - 1] = false;
            ExecStoreVirtualTuple(slot);

            if (rri->ri_TrigDesc != NULL && rri->ri_TrigDesc->trig_insert_before_row)
            {
                Datum       v;

                if (!ExecBRInsertTriggers(estate, rri, slot))
                {
                    matched = false;
                    break;
                }
                MemoryContextSwitchTo(GetPerTupleMemoryContext(estate));
                v = slot_getattr(slot, att[0], &isnull);
                if (isnull || DatumGetInt64(v) != ids[k])
                    matched = false;
                v = slot_getattr(slot, att[1], &isnull);
                if (matched && (isnull || !node_batch_varlena_same(v, type_d)))
                    matched = false;
                v = slot_getattr(slot, att[3], &isnull);
                if (matched && (isnull || DatumGetInt32(v) != graph_id))
                    matched = false;
                v = slot_getattr(slot, att[4], &isnull);
                if (matched && (isnull || !node_batch_varlena_same(v, labels)))
                    matched = false;
                MemoryContextSwitchTo(qcxt);
                if (!matched)
                    break;
            }
            /* As PostgreSQL's own INSERT does once the row triggers have
             * run: the slot names its table, which the constraint checks,
             * the index inserts and a trigger reading tableoid rely on. */
            slot->tts_tableOid = RelationGetRelid(rel);
            if (rel->rd_att->constr != NULL)
                ExecConstraints(rri, slot, estate);
            table_tuple_insert(rel, slot, estate->es_output_cid, 0, NULL);
            if (rri->ri_NumIndices > 0)
                recheck = ExecInsertIndexTuples(rri, slot, estate, false, false,
                                                NULL, NIL, false);
            ExecARInsertTriggers(estate, rri, slot, recheck, tcs);
            list_free(recheck);
            if (stored != NULL)
            {
                Datum       p = slot_getattr(slot, att[2], &isnull);

                MemoryContextSwitchTo(oldcxt);
                stored[k] = isnull ? (Datum) 0 : datumCopy(p, false, -1);
                MemoryContextSwitchTo(qcxt);
            }
        }
        /* A batch going a row at a time is rolled back with its
         * subtransaction, its queued triggers with it. */
        if (matched)
        {
            ExecASInsertTriggers(estate, rri, tcs);
            AfterTriggerEndQuery(estate);
        }
        ExecResetTupleTable(estate->es_tupleTable, false);
        ExecCloseResultRelations(estate);
        ExecCloseRangeTableRelations(estate);
        PopActiveSnapshot();
        if (matched)
            CommandCounterIncrement();
        MemoryContextSwitchTo(oldcxt);
        FreeExecutorState(estate);
    }
    PG_CATCH();
    {
        /* The relations, locks, pins and snapshot go with the caller's
         * subtransaction; the executor's memory goes here. */
        MemoryContextSwitchTo(oldcxt);
        MemoryContextDelete(qcxt);
        PG_RE_THROW();
    }
    PG_END_TRY();
    if (matched)
        create_node_batch_direct_runs++;
    return matched;
}
#endif

/* The batch through the statement: true when it answered each id sent,
 * once (a trigger that changed a row's id goes one row at a time, which
 * binds it). */
static bool
create_node_batch_statement_run(const int64 *ids, Datum *props, bool *props_null,
                                int m, const char *node_type, int32 graph_id,
                                Datum labels, Datum *stored)
{
    SPIPlanPtr  plan = create_node_batch_statement(stored != NULL);
    Datum      *d = (Datum *) palloc_extended(sizeof(Datum) * m, MCXT_ALLOC_HUGE);
    CreateNodeSlot *slots = (CreateNodeSlot *)
        palloc_extended(sizeof(CreateNodeSlot) * m, MCXT_ALLOC_HUGE);
    bool       *seen = (bool *) palloc_extended(sizeof(bool) * m,
                                                MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int         dims[1] = {m};
    int         lbs[1] = {1};
    ArrayType  *id_arr;
    ArrayType  *prop_arr;
    Datum       args[5];
    bool        matched = true;
    int         ret;
    int         i;

    for (i = 0; i < m; i++)
    {
        d[i] = Int64GetDatum(ids[i]);
        slots[i].id = ids[i];
        slots[i].k = i;
    }
    qsort(slots, m, sizeof(CreateNodeSlot), create_node_slot_cmp);
    id_arr = construct_array_builtin(d, m, INT8OID);
    prop_arr = construct_md_array(props, props_null, 1, dims, lbs,
                                  JSONBOID, -1, false, TYPALIGN_INT);
    args[0] = PointerGetDatum(id_arr);
    args[1] = PointerGetDatum(prop_arr);
    args[2] = CStringGetTextDatum(node_type);
    args[3] = Int32GetDatum(graph_id);
    args[4] = labels;

    ret = SPI_execute_plan(plan, args, NULL, false, 0);
    if (ret != SPI_OK_INSERT_RETURNING)
        elog(ERROR, "the node batch answered SPI status %d", ret);
    if (SPI_processed != (uint64) m)
        matched = false;
    for (i = 0; matched && i < m; i++)
    {
        HeapTuple   tup = SPI_tuptable->vals[i];
        bool        isnull;
        CreateNodeSlot key;
        CreateNodeSlot *hit;
        Datum       p;

        key.id = DatumGetInt64(SPI_getbinval(tup, SPI_tuptable->tupdesc, 1, &isnull));
        hit = isnull ? NULL
            /* cppcheck-suppress uninitvar ;
             * the comparator reads only the key's id, which is set. */
            : bsearch(&key, slots, m, sizeof(CreateNodeSlot), create_node_slot_cmp);
        if (hit == NULL || seen[hit->k])
        {
            matched = false;
            break;
        }
        seen[hit->k] = true;
        if (stored == NULL)
            continue;
        p = SPI_getbinval(tup, SPI_tuptable->tupdesc, 2, &isnull);
        stored[hit->k] = isnull ? (Datum) 0 : datumCopy(p, false, -1);
    }
    SPI_freetuptable(SPI_tuptable);
    pfree(id_arr);
    pfree(prop_arr);
    pfree(slots);
    pfree(seen);
    pfree(d);
    return matched;
}

/*
 * Writes m nodes as one statement would, inside a subtransaction: directly
 * where the table allows it (create_node_batch_direct), else through the
 * statement.  stored[k] is row k's properties as stored ((Datum) 0 when
 * null), stored NULL when the caller does not read them.  False, with
 * nothing written, when the node key refused an id another transaction
 * inserted first, or a row did not go in as sent; any other error
 * propagates.
 */
static bool
create_node_batch_insert(const int64 *ids, Datum *props, bool *props_null, int m,
                         const char *node_type, int32 graph_id, Datum labels,
                         Datum *stored)
{
    Oid         direct = create_node_batch_direct_relid();
    MemoryContext oldcxt = CurrentMemoryContext;
    ResourceOwner oldowner = CurrentResourceOwner;
    volatile bool written = false;

    BeginInternalSubTransaction(NULL);
    MemoryContextSwitchTo(oldcxt);
    PG_TRY();
    {
        bool        matched;

#ifdef PDB_NODE_BATCH_DIRECT
        if (OidIsValid(direct))
            matched = create_node_batch_direct(direct, ids, props, props_null, m,
                                               node_type, graph_id, labels, stored);
        else
#endif
            matched = create_node_batch_statement_run(ids, props, props_null, m,
                                                      node_type, graph_id, labels,
                                                      stored);
        if (matched)
            ReleaseCurrentSubTransaction();
        else
            RollbackAndReleaseCurrentSubTransaction();
        MemoryContextSwitchTo(oldcxt);
        CurrentResourceOwner = oldowner;
        written = matched;
    }
    PG_CATCH();
    {
        ErrorData  *edata;

        MemoryContextSwitchTo(oldcxt);
        edata = CopyErrorData();
        FlushErrorState();
        RollbackAndReleaseCurrentSubTransaction();
        MemoryContextSwitchTo(oldcxt);
        CurrentResourceOwner = oldowner;
        if (pdb_error_never_swallowed(edata->sqlerrcode))
            ReThrowError(edata);
        if (edata->sqlerrcode != ERRCODE_UNIQUE_VIOLATION ||
            edata->constraint_name == NULL ||
            strcmp(edata->constraint_name, "pdb_nodes_pkey") != 0)
            ReThrowError(edata);
        FreeErrorData(edata);
        written = false;
    }
    PG_END_TRY();
    return written;
}

static CypherResultSet *
apply_create_node_batch(CypherPlanCreateNode *cn, CypherExecContext *ctx,
                        CypherResultSet *child_rs)
{
    int         n = child_rs->row_count;
    int         slot_count = ctx->vars->count > 0 ? ctx->vars->count : 1;
    int         var_slot = cn->variable
        ? cypher_var_table_lookup(ctx->vars, cn->variable) : -1;
    int        *rowof = (int *) palloc_extended(sizeof(int) * n, MCXT_ALLOC_HUGE);
    int64      *ids = (int64 *) palloc_extended(sizeof(int64) * n, MCXT_ALLOC_HUGE);
    Datum      *props = (Datum *) palloc_extended(sizeof(Datum) * n, MCXT_ALLOC_HUGE);
    bool       *props_null = (bool *) palloc_extended(sizeof(bool) * n, MCXT_ALLOC_HUGE);
    Datum      *stored = (Datum *) palloc_extended(sizeof(Datum) * n,
                                                   MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    const char *create_type = (cn->label_count > 0) ? cn->labels[0] : "";
    char       *label = create_node_label_csv(cn);
    Datum       labels;
    CypherResultSet *rs;
    bool        keys_plain;
    int         k = 0;
    int         i, j, lo, m;

    labels = create_node_labels_datum(cn);
    keys_plain = create_literal_keys_plain(cn->properties);

    /* The rows that create a node, each checked as one row's are. */
    mutate_require_labels(ctx, cn->labels, cn->label_count, "CREATE");
    for (i = 0; i < n; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];

        CHECK_FOR_INTERRUPTS();
        if (cn->variable &&
            cypher_row_binding(row, var_slot, cn->var_bound_before) != CYPHER_BINDING_FREE)
            continue;
        rowof[k] = i;
        props[k] = (Datum) 0;
        props_null[k] = true;
        if (cn->properties)
        {
            Datum       p = cypher_eval_expr(cn->properties, row, ctx);

            if (!create_props_plain(p, keys_plain))
            {
                pdb_reject_engine_keys(p, "CREATE");
                write_props_check(p, "CREATE");
                if (DatumGetPointer(p) != NULL)
                    p = strip_null_properties(p);
            }
            if (DatumGetPointer(p) != NULL)
            {
                props[k] = p;
                props_null[k] = false;
            }
        }
        k++;
    }

    /* The ids in row order, then the rows, a statement at a time. */
    for (lo = 0; lo < k; lo += m)
    {
        m = create_batch_chunk(props, props_null, lo, k, CREATE_NODE_BATCH_ROWS);
        pdb_tam_next_node_ids(ids + lo, m);
        if (create_node_batch_insert(ids + lo, props + lo, props_null + lo, m,
                                     create_type, ctx->graph_id, labels, stored + lo))
            continue;
        for (j = lo; j < lo + m; j++)
        {
            CHECK_FOR_INTERRUPTS();
            ids[j] = create_node_insert_row(create_type,
                                            props_null[j] ? NULL
                                            : DatumGetCString(DirectFunctionCall1(jsonb_out,
                                                                                  props[j])),
                                            ctx->graph_id, labels, &stored[j]);
        }
    }

    /* Each row, in order: its node bound as one row's is, or the row as it
     * came when its variable was bound already. */
    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    for (i = 0, j = 0; i < n; i++)
    {
        CypherExecRow *input_row = &child_rs->rows[i];
        CypherExecRow new_row;

        if (j >= k || rowof[j] != i)
        {
            cypher_rs_add_row(rs, input_row);
            continue;
        }
        ctx->counters.nodes_created++;
        ctx->counters.properties_set +=
            props_null[j] ? 0 : created_property_count(props[j]);
        ctx->counters.labels_added += created_label_count(cn->labels, cn->label_count);
        cypher_scope_written_node(ctx, ids[j]);
        new_row = cypher_row_copy(input_row);
        row_ensure_slots(&new_row, slot_count);
        if (var_slot >= 0 && var_slot < slot_count && !cn->var_unread)
        {
            new_row.values[var_slot] =
                cypher_build_node_jsonb(ids[j], label,
                                        stored[j] != (Datum) 0 ? stored[j]
                                        : !props_null[j] ? props[j] : (Datum) 0,
                                        stored[j] == (Datum) 0 && props_null[j]);
            new_row.nulls[var_slot] = false;
        }
        cypher_rs_add_row(rs, &new_row);
        j++;
    }
    pfree(rowof);
    pfree(ids);
    pfree(props_null);

    create_bind_path(cn->path_var, cn->path_elems, cn->path_elem_count, ctx, rs);
    return rs;
}

/*
 * The batch's statement, prepared once for the backend and kept: a generic
 * plan (its shape does not depend on the arrays), schema-qualified, and
 * prepared again when the extension's schema is another.  It runs under
 * its own statement's snapshot and the caller's privileges.
 */
static SPIPlanPtr create_edge_batch_plan = NULL;
static Oid  create_edge_batch_plan_nsp = InvalidOid;

static SPIPlanPtr
create_edge_batch_statement(void)
{
    Oid         nsp = pdb_extension_namespace();
    Oid         types[6] = {INT8ARRAYOID, INT8ARRAYOID, INT8ARRAYOID,
                            JSONBARRAYOID, INT2OID, INT4OID};
    const char *schema;
    StringInfoData sql;
    SPIPlanPtr  plan;

    if (create_edge_batch_plan != NULL && nsp == create_edge_batch_plan_nsp)
        return create_edge_batch_plan;
    if (create_edge_batch_plan != NULL)
        SPI_freeplan(create_edge_batch_plan);
    create_edge_batch_plan = NULL;
    if (!OidIsValid(nsp))
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_SCHEMA),
                 errmsg("the plexaridb extension's schema is not installed")));
    schema = quote_identifier(get_namespace_name(nsp));
    /* As one row's statement: the topology, then each payload from the
     * topology's answer, so a payload row follows its relationship's. */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "WITH v AS MATERIALIZED ("
        "  SELECT u.id, u.f, u.t, u.p FROM unnest($1, $2, $3, $4) AS u (id, f, t, p)), "
        "t AS (INSERT INTO %s.pdb_edges_topology "
        "  (edge_id, from_node, to_node, edge_type_id, graph_id) "
        "  SELECT v.id, v.f, v.t, $5, $6 FROM v RETURNING edge_id), "
        "p AS (INSERT INTO %s.pdb_edge_payload (edge_id, properties) "
        "  SELECT v.id, v.p FROM v JOIN t ON t.edge_id = v.id "
        "  WHERE v.p IS NOT NULL RETURNING 1) "
        "SELECT count(*) FROM t",
        schema, schema);
    plan = SPI_prepare_cursor(sql.data, 6, types, CURSOR_OPT_GENERIC_PLAN);
    if (plan == NULL || SPI_keepplan(plan) != 0)
        elog(ERROR, "preparing the relationship batch failed: %s",
             SPI_result_code_string(SPI_result));
    pfree(sql.data);
    create_edge_batch_plan = plan;
    create_edge_batch_plan_nsp = nsp;
    return plan;
}

/* Writes n relationships in one statement; payload_null[i] writes none. */
static void
create_edge_batch_insert(const int64 *ids, const int64 *from, const int64 *to,
                         Datum *payload, bool *payload_null, int n,
                         int16 type_id, int32 graph_id)
{
    SPIPlanPtr  plan = create_edge_batch_statement();
    Datum      *d = (Datum *) palloc(sizeof(Datum) * n);
    int         dims[1] = {n};
    int         lbs[1] = {1};
    ArrayType  *arrs[3];
    ArrayType  *props;
    Datum       args[6];
    bool        isnull;
    int64       written;
    int         i, k, ret;

    for (k = 0; k < 3; k++)
    {
        const int64 *src = k == 0 ? ids : k == 1 ? from : to;

        for (i = 0; i < n; i++)
            d[i] = Int64GetDatum(src[i]);
        arrs[k] = construct_array_builtin(d, n, INT8OID);
        args[k] = PointerGetDatum(arrs[k]);
    }
    props = construct_md_array(payload, payload_null, 1, dims, lbs,
                               JSONBOID, -1, false, TYPALIGN_INT);
    args[3] = PointerGetDatum(props);
    args[4] = Int16GetDatum(type_id);
    args[5] = Int32GetDatum(graph_id);

    ret = SPI_execute_plan(plan, args, NULL, false, 0);
    if (ret != SPI_OK_SELECT || SPI_processed != 1)
        elog(ERROR, "the relationship batch answered SPI status %d", ret);
    written = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                          SPI_tuptable->tupdesc, 1, &isnull));
    SPI_freetuptable(SPI_tuptable);
    if (written != n)
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("CREATE: the relationships' insert wrote %lld of %d rows",
                        (long long) written, n)));
    for (k = 0; k < 3; k++)
        pfree(arrs[k]);
    pfree(props);
    pfree(d);
}

static CypherResultSet *
apply_create_edge_batch(CypherPlanCreateEdge *ce, CypherExecContext *ctx,
                        CypherResultSet *child_rs)
{
    int         n = child_rs->row_count;
    int64      *ids = (int64 *) palloc_extended(sizeof(int64) * n, MCXT_ALLOC_HUGE);
    int64      *from = (int64 *) palloc_extended(sizeof(int64) * n, MCXT_ALLOC_HUGE);
    int64      *to = (int64 *) palloc_extended(sizeof(int64) * n, MCXT_ALLOC_HUGE);
    Datum      *props = (Datum *) palloc_extended(sizeof(Datum) * n, MCXT_ALLOC_HUGE);
    bool       *has_props = (bool *) palloc_extended(sizeof(bool) * n, MCXT_ALLOC_HUGE);
    bool       *payload_null = (bool *) palloc_extended(sizeof(bool) * n, MCXT_ALLOC_HUGE);
    int         slot_count = ctx->vars->count > 0 ? ctx->vars->count : 1;
    int         edge_var_slot = ce->variable
        ? cypher_var_table_lookup(ctx->vars, ce->variable) : -1;
    CypherResultSet *rs;
    int16       type_id;
    int         i, lo, m;

    /* Each row's ends and properties, checked as one row's are. */
    for (i = 0; i < n; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];
        int64       src_id, dst_id;

        CHECK_FOR_INTERRUPTS();
        src_id = create_endpoint_id(ce, ctx, row, ce->src_var, "start");
        dst_id = create_endpoint_id(ce, ctx, row, ce->dst_var, "end");
        from[i] = ce->direction == CYP_REL_LEFT ? dst_id : src_id;
        to[i] = ce->direction == CYP_REL_LEFT ? src_id : dst_id;
        mutate_require_type(ctx, ce->edge_type, "CREATE");
        mutate_require_visible_endpoints(ctx, from[i], to[i], "CREATE");
        props[i] = (Datum) 0;
        has_props[i] = false;
        if (ce->properties)
        {
            Datum       p = cypher_eval_expr(ce->properties, row, ctx);

            pdb_reject_engine_keys(p, "CREATE");
            write_props_check(p, "CREATE");
            if (DatumGetPointer(p) != NULL)
            {
                props[i] = strip_null_properties(p);
                has_props[i] = true;
            }
        }
        payload_null[i] = !has_props[i] ||
            JB_ROOT_COUNT(DatumGetJsonbP(props[i])) == 0;
    }

    /* The ids in row order, then the rows, a statement at a time. */
    type_id = mutate_edge_type_id(ce->edge_type);
    for (lo = 0; lo < n; lo += m)
    {
        m = create_batch_chunk(props, payload_null, lo, n, CREATE_EDGE_BATCH_ROWS);
        for (i = lo; i < lo + m; i++)
            ids[i] = pdb_tam_next_edge_id();
        create_edge_batch_insert(ids + lo, from + lo, to + lo, props + lo,
                                 payload_null + lo, m, type_id, ctx->graph_id);
    }

    /* Each row's relationship, bound as one row's is. */
    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    for (i = 0; i < n; i++)
    {
        CypherExecRow new_row;

        ctx->counters.relationships_created++;
        ctx->counters.properties_set +=
            has_props[i] ? created_property_count(props[i]) : 0;
        cypher_scope_written_edge(ctx, ids[i], true);
        new_row = cypher_row_copy(&child_rs->rows[i]);
        row_ensure_slots(&new_row, slot_count);
        if (edge_var_slot >= 0 && edge_var_slot < slot_count)
        {
            new_row.values[edge_var_slot] =
                cypher_build_edge_jsonb(ids[i], from[i], to[i],
                                        ce->edge_type ? ce->edge_type : "",
                                        has_props[i] ? props[i] : (Datum) 0,
                                        !has_props[i]);
            new_row.nulls[edge_var_slot] = false;
        }
        cypher_rs_add_row(rs, &new_row);
    }
    pfree(ids);
    pfree(from);
    pfree(to);
    pfree(payload_null);

    create_bind_path(ce->path_var, ce->path_elems, ce->path_elem_count, ctx, rs);
    return rs;
}

CypherResultSet *
apply_create_edge_to_rs(CypherPlanCreateEdge *ce, CypherExecContext *ctx,
                        CypherResultSet *child_rs)
{
    CypherResultSet *rs;
    int slot_count;
    int i;
    int16 type_id = -1;       /* resolved at the first relationship written */

    if (child_rs == NULL)
        return NULL;
    if (create_edge_batch_applies(ce, ctx, child_rs->row_count))
        return apply_create_edge_batch(ce, ctx, child_rs);

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    slot_count = ctx->vars->count;
    if (slot_count == 0) slot_count = 1;

    for (i = 0; i < child_rs->row_count; i++)
    {
        CypherExecRow *input_row = &child_rs->rows[i];
        CypherExecRow new_row;
        int64 src_id, dst_id;
        int64 from_id, to_id;
        int64 edge_id;
        Datum props_datum = (Datum) 0;
        char *props_text = NULL;
        bool has_props = false;
        Datum edge_jb;
        int edge_var_slot;

        CHECK_FOR_INTERRUPTS();

        /* Both ends, from the row: a null or a value that is no node
         * raises, so no row is dropped with part of its CREATE written */
        src_id = create_endpoint_id(ce, ctx, input_row, ce->src_var, "start");
        dst_id = create_endpoint_id(ce, ctx, input_row, ce->dst_var, "end");

        /* Handle direction: RIGHT means src->dst, LEFT means dst->src */
        if (ce->direction == CYP_REL_LEFT)
        {
            from_id = dst_id;
            to_id = src_id;
        }
        else
        {
            from_id = src_id;
            to_id = dst_id;
        }
        mutate_require_type(ctx, ce->edge_type, "CREATE");
        mutate_require_visible_endpoints(ctx, from_id, to_id, "CREATE");
        if (type_id < 0)
            type_id = mutate_edge_type_id(ce->edge_type);

        /* Evaluate properties */
        if (ce->properties)
        {
            props_datum = cypher_eval_expr(ce->properties, input_row, ctx);
            pdb_reject_engine_keys(props_datum, "CREATE");
            write_props_check(props_datum, "CREATE");
            has_props = (DatumGetPointer(props_datum) != NULL);
            if (has_props)
            {
                props_datum = strip_null_properties(props_datum);
                props_text = DatumGetCString(
                    DirectFunctionCall1(jsonb_out, props_datum));
            }
        }

        edge_id = cypher_edge_insert(from_id, to_id, (int) type_id, ctx->graph_id,
                                     has_props ? props_text : NULL, "CREATE");
        ctx->counters.relationships_created++;
        ctx->counters.properties_set += has_props ? created_property_count(props_datum) : 0;

        /* Scope: the insert's own statement trigger writes the edge's
         * junction rows (_pdb_edge_scope_maintain, as the table's owner),
         * the graphs both endpoints belong to.  Re-read at the clause's
         * flush: under the edge predicate, and for membership in the
         * statement's graph. */
        cypher_scope_written_edge(ctx, edge_id, true);

        /* Build edge JSONB */
        edge_jb = cypher_build_edge_jsonb(edge_id, from_id, to_id,
                                          ce->edge_type ? ce->edge_type : "",
                                          has_props ? props_datum : (Datum) 0,
                                          !has_props);

        new_row = cypher_row_copy(input_row);
        row_ensure_slots(&new_row, slot_count);

        edge_var_slot = ce->variable
            ? cypher_var_table_lookup(ctx->vars, ce->variable) : -1;
        if (edge_var_slot >= 0 && edge_var_slot < slot_count)
        {
            new_row.values[edge_var_slot] = edge_jb;
            new_row.nulls[edge_var_slot] = false;
        }

        cypher_rs_add_row(rs, &new_row);
    }

    create_bind_path(ce->path_var, ce->path_elems, ce->path_elem_count, ctx, rs);
    return rs;
}

CypherResultSet *
exec_create_edge(CypherPlanCreateEdge *ce, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;

    /* As exec_create_node: with nothing below it runs once, and the end
     * it cannot name raises rather than writing nothing */
    if (ce->base.child)
        child_rs = cypher_exec_plan(ce->base.child, ctx);
    else if (ctx->foreach_feed_rs != NULL)
        child_rs = ctx->foreach_feed_rs;
    else
    {
        CypherExecRow empty;

        child_rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(child_rs);
        cypher_row_init(&empty, ctx->vars->count > 0 ? ctx->vars->count : 1);
        cypher_rs_add_row(child_rs, &empty);
    }
    return apply_create_edge_to_rs(ce, ctx, child_rs);
}

/*
 * A write must not leave a node or relationship the statement could not
 * then see.  The labels and the type are the pattern's own, so they are
 * checked here, before the write, against the same lists the reads apply
 * (cypher_exec_scope_labels_admit / _type_admits).  The messages name the
 * setting, never a value the scope hides.
 */
static void
mutate_require_labels(CypherExecContext *ctx, char **labels, int n,
                      const char *op)
{
    if (!cypher_exec_scope_labels_admit(ctx, (const char *const *) labels, n))
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("%s would write a node outside the statement's scope", op),
                 errdetail("The node has no label plexaridb.allowed_labels allows."),
                 errhint("Give the node an allowed label.")));
}

static void
mutate_require_type(CypherExecContext *ctx, const char *type, const char *op)
{
    if (!cypher_exec_scope_type_admits(ctx, type))
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("%s would write a relationship outside the statement's scope", op),
                 errdetail("Its type is not one plexaridb.allowed_edge_types allows."),
                 errhint("Use an allowed relationship type.")));
}

/*
 * The relationship type's id, registered if it is new, in a statement of
 * its own before the insert that uses it.  The insert's RETURNING applies
 * row security's SELECT policies to the new row, and the type policy reads
 * the type table under the insert's snapshot: a type registered inside the
 * insert itself is not in it, so the first relationship of a new, allowed
 * type would be refused.  One plan serves the backend (the plan cache
 * analyses it again for another role or search_path); the function it
 * calls checks and registers at each execution.
 */
static SPIPlanPtr mutate_edge_type_id_plan = NULL;

static int16
mutate_edge_type_id(const char *type)
{
    Datum       args[1];
    bool        isnull;
    int16       id;
    int         ret;

    if (mutate_edge_type_id_plan == NULL)
    {
        Oid         argtypes[1] = {TEXTOID};
        SPIPlanPtr  plan;

        plan = SPI_prepare_cursor("SELECT pdb_edge_type_id($1)", 1, argtypes,
                                  CURSOR_OPT_GENERIC_PLAN);
        if (plan == NULL || SPI_keepplan(plan) != 0)
            elog(ERROR, "cypher: preparing the relationship type lookup failed: %s",
                 SPI_result_code_string(SPI_result));
        mutate_edge_type_id_plan = plan;
    }
    args[0] = CStringGetTextDatum(type != NULL ? type : "");
    ret = SPI_execute_plan(mutate_edge_type_id_plan, args, NULL, false, 1);
    pfree(DatumGetPointer(args[0]));
    if (ret != SPI_OK_SELECT || SPI_processed != 1)
        elog(ERROR, "registering a relationship type failed: SPI status %d", ret);
    id = DatumGetInt16(SPI_getbinval(SPI_tuptable->vals[0],
                                     SPI_tuptable->tupdesc, 1, &isnull));
    if (isnull)
        elog(ERROR, "registering a relationship type returned no id");
    SPI_freetuptable(SPI_tuptable);
    return id;
}

/*
 * A relationship's endpoints are nodes the statement can see.  The ids come
 * from the row, and a row can carry a map with an `_id` it was given rather
 * than a node a scoped read produced: an endpoint the scope hides is no
 * endpoint, and the write is refused.  FOR SHARE holds the endpoints as
 * they were checked until the write commits.
 */
static void
mutate_require_visible_endpoints(CypherExecContext *ctx, int64 from_id,
                                 int64 to_id, const char *clause)
{
    StringInfoData sql;
    uint64      want = (from_id == to_id) ? 1 : 2;
    uint64      got;

    if (!cypher_exec_scope_active(ctx))
        return;
    initStringInfo(&sql);
    appendStringInfo(&sql,
                     "SELECT node_id FROM pdb_nodes WHERE node_id IN (%ld, %ld)",
                     (long) from_id, (long) to_id);
    cypher_scope_filter(&sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
    appendStringInfoString(&sql, " FOR SHARE");
    SPI_execute(sql.data, false, 0);
    got = SPI_processed;
    SPI_freetuptable(SPI_tuptable);
    pfree(sql.data);
    if (got < want)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("%s: a relationship endpoint is not a node this statement can see",
                        clause),
                 errdetail("The endpoints are %ld and %ld; the session's scope hides at least one.",
                           (long) from_id, (long) to_id)));
}

/* ============================================================================
 * Delete: Remove nodes/edges from the database
 * ============================================================================ */

/* A node delete asks the topology for the node's edges by each end, one
 * statement per endpoint index: the topology's access method offers no
 * bitmap scan to combine the two, so a query over both ends at once, or a
 * plan the costs push off the indexes, reads every edge.  The node delete
 * guard keeps its probes on the indexes with enable_seqscan off; the
 * delete path does the same, for its own statements only.  The setting is
 * restored when the node's delete is done, and an error unwinds it with
 * the (sub)transaction. */
/*
 * The rows a write clause wrote, re-read at its flush.
 *
 * A write's new row must be one the statement can see.  The labels and
 * the type are the pattern's and are checked before the write
 * (mutate_require_labels / _type); a predicate depends on what the write
 * leaves, so the rows are re-read under the scope once per clause, after
 * the clause (MERGE's ON CREATE / ON MATCH actions included):
 *   - a node or relationship the clause wrote, while acl_node_predicate or
 *     acl_edge_predicate is set (the tenant's own is held by the stamp);
 *   - a relationship the clause created, while membership is not trivially
 *     true (pdb_scope_clause's rule: the default graph of a one-graph
 *     catalog without row security): it must be a member of the
 *     statement's graph -- an endpoint given by a map can be another
 *     graph's node.
 * Each site registers the ids of the rows it wrote -- returned, or the one
 * id an update by id names when it updated a row -- and only when a check
 * will run.  The flush points: each write dispatch (cypher_exec_plan_inner,
 * the CREATE chain's unrolled loop), the end of a FOREACH or of a CALL
 * body, and each IN TRANSACTIONS batch inside its subtransaction.  A batch
 * that rolls back drops its ids (cypher_exec_save / _restore).
 */
static void
scope_written_add(CypherExecContext *ctx, int64 **ids, int *count, int *alloc,
                  int64 id)
{
    if (*count == *alloc)
    {
        int         n = *alloc > 0 ? *alloc * 2 : 64;

        *ids = *ids == NULL
            ? MemoryContextAlloc(ctx->exec_ctx, sizeof(int64) * n)
            : repalloc(*ids, sizeof(int64) * n);
        *alloc = n;
    }
    (*ids)[(*count)++] = id;
}

void
cypher_scope_written_node(CypherExecContext *ctx, int64 id)
{
    if (cypher_exec_scope_custom_predicate(ctx))
        scope_written_add(ctx, &ctx->written_node_ids, &ctx->written_node_count,
                          &ctx->written_node_alloc, id);
}

void
cypher_scope_written_edge(CypherExecContext *ctx, int64 id, bool created)
{
    if (cypher_exec_scope_edge_predicate(ctx))
        scope_written_add(ctx, &ctx->written_edge_ids, &ctx->written_edge_count,
                          &ctx->written_edge_alloc, id);
    if (created && !(ctx->graph_id == 1 && pdb_use_junction_fastpath()))
        scope_written_add(ctx, &ctx->created_edge_ids, &ctx->created_edge_count,
                          &ctx->created_edge_alloc, id);
}

/* "SELECT 1 FROM <rel> w WHERE w.<id> = ANY ($1) AND (<visible>) IS NOT TRUE
 * LIMIT 1" over the registered ids, by index probes.  A predicate that
 * yields null hides its row from every read, so it hides it here. */
static bool
scope_written_hidden(CypherExecContext *ctx, const char *rel, const char *idcol,
                     PdbScopeKind kind, int64 *ids, int n)
{
    StringInfoData sql;
    Datum      *d = palloc(sizeof(Datum) * n);
    Oid         argtypes[1] = {INT8ARRAYOID};
    Datum       args[1];
    bool        hidden;
    int         nest;
    int         i;

    for (i = 0; i < n; i++)
        d[i] = Int64GetDatum(ids[i]);
    args[0] = PointerGetDatum(construct_array_builtin(d, n, INT8OID));
    initStringInfo(&sql);
    appendStringInfo(&sql, "SELECT 1 FROM %s w WHERE w.%s = ANY ($1) AND (true",
                     rel, idcol);
    cypher_scope_filter(&sql, "w", kind, ctx);
    appendStringInfoString(&sql, ") IS NOT TRUE LIMIT 1");
    nest = delete_probes_begin();
    if (SPI_execute_with_args(sql.data, 1, argtypes, args, NULL, false, 1) != SPI_OK_SELECT)
        elog(ERROR, "re-reading the rows a write wrote failed");
    hidden = SPI_processed > 0;
    SPI_freetuptable(SPI_tuptable);
    delete_probes_end(nest);
    pfree(sql.data);
    pfree(d);
    return hidden;
}

void
cypher_scope_check_written(CypherExecContext *ctx)
{
    if (ctx->written_node_count > 0)
    {
        int         n = ctx->written_node_count;

        ctx->written_node_count = 0;
        if (scope_written_hidden(ctx, "pdb_nodes", "node_id", PDB_SCOPE_NODE,
                                 ctx->written_node_ids, n))
            ereport(ERROR,
                    (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                     errmsg("a write would leave a node outside the statement's scope"),
                     errdetail("The node it writes does not satisfy "
                               "plexaridb.acl_node_predicate."),
                     errhint("Write the properties the predicate requires.")));
    }
    if (ctx->written_edge_count > 0)
    {
        int         n = ctx->written_edge_count;

        ctx->written_edge_count = 0;
        if (scope_written_hidden(ctx, "pdb_edges", "edge_id", PDB_SCOPE_EDGE,
                                 ctx->written_edge_ids, n))
            ereport(ERROR,
                    (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                     errmsg("a write would leave a relationship outside the statement's scope"),
                     errdetail("The relationship it writes does not satisfy "
                               "plexaridb.acl_edge_predicate."),
                     errhint("Write the properties the predicate requires.")));
    }
    if (ctx->created_edge_count > 0)
    {
        int         n = ctx->created_edge_count;
        Datum      *d = palloc(sizeof(Datum) * n);
        Oid         argtypes[2] = {INT8ARRAYOID, INT4OID};
        Datum       args[2];
        bool        outside;
        int         i;

        ctx->created_edge_count = 0;
        for (i = 0; i < n; i++)
            d[i] = Int64GetDatum(ctx->created_edge_ids[i]);
        args[0] = PointerGetDatum(construct_array_builtin(d, n, INT8OID));
        args[1] = Int32GetDatum(ctx->graph_id);
        if (SPI_execute_with_args(
                "SELECT 1 FROM unnest($1) AS c(id) "
                "WHERE NOT pdb_edge_in_graph_id(c.id, $2) LIMIT 1",
                2, argtypes, args, NULL, false, 1) != SPI_OK_SELECT)
            elog(ERROR, "checking the graph of a created relationship failed");
        outside = SPI_processed > 0;
        SPI_freetuptable(SPI_tuptable);
        pfree(d);
        if (outside)
            ereport(ERROR,
                    (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                     errmsg("a relationship endpoint is not in the statement's graph"),
                     errdetail("A relationship is a member of the graphs both its endpoints "
                               "are in; this one would be in none the statement can see."),
                     errhint("Match both endpoints in the statement's graph.")));
    }
}

/*
 * Runs one of a node delete's statements: the node's id is $1 and the ids
 * of the relationships the delete locked are $2.  A statement that names
 * no relationship ids, or at most DELETE_KEPT_IDS_MAX of them, runs by a
 * plan kept under its text.  A longer array runs one-shot and is planned
 * for itself: a generic plan assumes ten elements, and would probe a
 * well-connected node's relationships one id at a time.
 */
#define DELETE_KEPT_IDS_MAX 10
static int
delete_stmt_run(const char *sql, int64 node_id, const int64 *ids, uint64 n_ids)
{
    Oid         types[2] = {INT8OID, INT8ARRAYOID};
    Datum       vals[2];
    Datum      *elems = palloc(sizeof(Datum) * (n_ids > 0 ? n_ids : 1));
    uint64      k;
    int         ret;

    for (k = 0; k < n_ids; k++)
        elems[k] = Int64GetDatum(ids[k]);
    vals[0] = Int64GetDatum(node_id);
    vals[1] = PointerGetDatum(construct_array_builtin(elems, (int) n_ids, INT8OID));
    if (n_ids <= DELETE_KEPT_IDS_MAX || strstr(sql, "$2") == NULL)
        ret = kept_text_run(sql, 2, types, vals);
    else
        ret = SPI_execute_with_args(sql, 2, types, vals, NULL, false, 0);
    pfree(DatumGetPointer(vals[1]));
    pfree(elems);
    return ret;
}

static int
delete_probes_begin(void)
{
    int nest = NewGUCNestLevel();

    (void) set_config_option("enable_seqscan", "off", PGC_USERSET,
                             PGC_S_SESSION, GUC_ACTION_SAVE, true, 0, false);
    /* The statements inside reach one node's rows and run by kept generic
     * plans, which would otherwise ask for compilation on every run when
     * built while the tables' estimates were high. */
    (void) set_config_option("jit", "off", PGC_USERSET,
                             PGC_S_SESSION, GUC_ACTION_SAVE, true, 0, false);
    return nest;
}

static void
delete_probes_end(int nest)
{
    AtEOXact_GUC(true, nest);
}

/*
 * detach_node_removal -- run a statement that may remove a node's row for a
 * DETACH DELETE, and return the rows it processed.  When row security
 * confines the caller (confined), the statement runs inside the store's
 * window for the node (pdb_detach_hidden_push): the caller's DETACH has
 * removed every relationship it can see, so the store's refusal of an edge
 * still naming the node is about one the policies hide, and is raised as
 * the documented DETACH refusal.  The statement itself runs as the caller,
 * so its DELETE privilege, DELETE policy and BEFORE triggers come first.
 * The window is restored, not cleared, so a nested statement's window
 * cannot end the enclosing one.
 */
static uint64
detach_node_removal(const char *query, int64 node_id, bool confined)
{
    PdbDetachHiddenSave save;
    volatile uint64 processed = 0;

    if (!confined)
    {
        delete_stmt_run(query, node_id, NULL, 0);
        processed = SPI_processed;
        SPI_freetuptable(SPI_tuptable);
        return processed;
    }
    save = pdb_detach_hidden_push(node_id);
    PG_TRY();
    {
        delete_stmt_run(query, node_id, NULL, 0);
        processed = SPI_processed;
        SPI_freetuptable(SPI_tuptable);
    }
    PG_FINALLY();
    {
        pdb_detach_hidden_pop(save);
    }
    PG_END_TRY();
    return processed;
}

/*
 * detach_refuse_hidden_member -- for a confined DETACH DELETE whose node
 * stays a row (another graph holds it), refuse while a relationship the
 * caller cannot see is still a member of the statement's graph: the node
 * leaving would leave that relationship unreadable to every role, one
 * tenant changing what another sees.  The answer is one bit about rows
 * the caller cannot see, the bit the store's refusal gives when the node
 * is in no other graph, so it is asked only of a role that holds DELETE
 * on pdb_nodes: a role that may only drop memberships (UPDATE on
 * pdb_nodes, or DELETE on pdb_node_graphs) is not refused and learns
 * nothing.
 */
static void
detach_refuse_hidden_member(int64 node_id, int32 graph_id)
{
    if (pg_class_aclcheck(pdb_relid("pdb_nodes"), GetUserId(), ACL_DELETE) != ACLCHECK_OK)
        return;
    if (graph_store_node_has_edges_in_graph(node_id, graph_id))
        pdb_detach_hidden_refuse();
}

/* One entity a DELETE removes. */
typedef struct DeleteTarget
{
    int64       id;
    bool        is_edge;
} DeleteTarget;

/*
 * What one DELETE value removes, added to tg once each: a node or a
 * relationship itself, a path its relationships and nodes, a list each
 * element; null nothing.  Anything else raises -- skipped, the DELETE did
 * nothing and said nothing.  A map that carries an id is taken at its
 * word; the scope guard decides whether the statement may delete it.
 */
static void
delete_targets(Datum v, DeleteTarget **tg, int *n, int *cap)
{
    Jsonb      *jb;
    Datum       id;
    Datum       path;
    bool        is_edge;
    int64       eid;
    int         k;

    if (DatumGetPointer(v) == NULL || cypher_jsonb_is_null_value(v))
        return;
    check_stack_depth();
    jb = DatumGetJsonbP(v);
    if (JB_ROOT_IS_ARRAY(jb) && !JB_ROOT_IS_SCALAR(jb))
    {
        JsonbIterator *it = JsonbIteratorInit(&jb->root);
        JsonbValue  e;
        JsonbIteratorToken tok;

        while ((tok = JsonbIteratorNext(&it, &e, true)) != WJB_DONE)
            if (tok == WJB_ELEM)
                delete_targets(JsonbPGetDatum(JsonbValueToJsonb(&e)), tg, n, cap);
        return;
    }
    if (JB_ROOT_IS_OBJECT(jb))
    {
        path = cypher_jsonb_get_field(v, "_path");
        if (DatumGetPointer(path) != NULL)
        {
            delete_targets(path, tg, n, cap);
            return;
        }
        id = cypher_jsonb_get_field(v, PDB_KEY_SYS_ID);
        if (DatumGetPointer(id) != NULL)
        {
            eid = cypher_jsonb_to_int64(id);
            is_edge = DatumGetPointer(cypher_jsonb_get_field(v, PDB_KEY_SYS_TYPE)) != NULL;
            for (k = 0; k < *n; k++)
                if ((*tg)[k].id == eid && (*tg)[k].is_edge == is_edge)
                    return;
            if (*n == *cap)
            {
                *cap = *cap > 0 ? *cap * 2 : 8;
                *tg = *tg ? repalloc(*tg, *cap * sizeof(DeleteTarget))
                          : palloc(*cap * sizeof(DeleteTarget));
            }
            (*tg)[*n].id = eid;
            (*tg)[*n].is_edge = is_edge;
            (*n)++;
            return;
        }
    }
    ereport(ERROR,
            (errcode(ERRCODE_DATATYPE_MISMATCH),
             errmsg("TypeError: DELETE needs a node, a relationship or a path, but got %s",
                    write_value_kind(v)),
             PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentType")));
}

/* Appends the ids as a bigint array literal, ARRAY[...]::bigint[]. */
static void
append_id_array(StringInfo sql, const int64 *ids, uint64 n)
{
    uint64      k;

    appendStringInfoString(sql, "ARRAY[");
    for (k = 0; k < n; k++)
        appendStringInfo(sql, "%s%lld", k > 0 ? "," : "", (long long) ids[k]);
    appendStringInfoString(sql, "]::bigint[]");
}

/*
 * Whether node_id is a member of the statement's graph
 * (pdb_node_in_graph_id), read with the statement's own writes visible.
 * The caller holds the node's row lock, so the answer holds until the
 * delete is done.
 */
static bool
delete_node_is_member(CypherExecContext *ctx, int64 node_id)
{
    StringInfoData sql;
    bool        member = false;

    initStringInfo(&sql);
    appendStringInfo(&sql, "SELECT pdb_node_in_graph_id(%ld, %d)",
                     (long) node_id, ctx->graph_id);
    SPI_execute(sql.data, false, 1);
    if (SPI_processed > 0)
    {
        bool        isnull;
        Datum       d = SPI_getbinval(SPI_tuptable->vals[0],
                                      SPI_tuptable->tupdesc, 1, &isnull);

        member = !isnull && DatumGetBool(d);
    }
    SPI_freetuptable(SPI_tuptable);
    pfree(sql.data);
    return member;
}

CypherResultSet *
exec_delete(CypherPlanDelete *del, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    int i, j;
    DeleteTarget *tg = NULL;
    int         ntg = 0,
                captg = 0;

    /* Get input rows — use foreach_feed_rs when inside FOREACH */
    if (del->base.child)
        child_rs = cypher_exec_plan(del->base.child, ctx);
    else if (ctx->foreach_feed_rs != NULL)
        child_rs = ctx->foreach_feed_rs;
    else
        return NULL;

    if (child_rs == NULL)
        return NULL;

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);

    /* Enable deleted-entity access checking for the remainder of this
     * query.  Once DELETE has run, downstream property/label access on
     * the deleted IDs must raise EntityNotFound (DeletedEntityAccess). */
    ctx->check_deleted_access = true;

    for (i = 0; i < child_rs->row_count; i++)
    {
        int pass;

        CHECK_FOR_INTERRUPTS();

        /* What the row deletes: each expression evaluated once, a path
         * or a list taken apart into its nodes and relationships */
        ntg = 0;
        for (j = 0; j < del->expr_count; j++)
            delete_targets(cypher_eval_expr(del->exprs[j]->ast_expr,
                                            &child_rs->rows[i], ctx),
                           &tg, &ntg, &captg);

        /* Two-pass: delete all edges first, then nodes.  In a single
         * DELETE clause `DELETE r, a, b`, the query expects r to be
         * gone by the time a is checked for connected edges
         * (Delete4 [1]).  Without this ordering, plain DELETE on a
         * node fires ConstraintVerificationFailed even though the
         * edge is also in the clause's delete list -- a path's own
         * relationships included. */
        for (pass = 0; pass < 2; pass++)
        {
            bool want_edges = (pass == 0);
        for (j = 0; j < ntg; j++)
        {
            int64 entity_id = tg[j].id;
            bool is_edge = tg[j].is_edge;
            StringInfoData sql;

            /* Two-pass split: edges in pass 0, nodes in pass 1. */
            if (is_edge != want_edges)
                continue;

            /* A synced row deleted here returns on the next refresh, so
             * the delete is as lost as an update would be. */
            if (is_edge)
                reject_mapped_edge_write(ctx, "delete");
            else if (!pdb_external_graph(ctx->graph_id))
                reject_mapped_synced_write(entity_id, ctx, "delete");

            if (is_edge)
            {
                /* DELETE means: remove this graph's membership; when
                 * that was the edge's last membership anywhere, the row
                 * is garbage-collected.  One rule for every graph,
                 * default included — shared rows survive deletes from
                 * the graphs that still hold them.
                 *
                 * The row lock serializes concurrent removers of the
                 * same edge's memberships in different graphs: whoever
                 * runs second sees the first remover's committed scope
                 * deletion, so exactly one of them garbage-collects and
                 * no scopeless row is stranded.
                 *
                 * The edge's own membership removal, under that lock, is
                 * the proof that it was a member of the statement's graph.
                 * A removal that changes nothing (a row can carry a map
                 * with any `_id`) deletes, collects and counts nothing, as
                 * the scoped MATCH ... DELETE of the same id would. */
                {
                    uint64 removed;
                    bool        locked;
                    uint64      owner = pdb_departure_owner();

                    initStringInfo(&sql);
                    appendStringInfo(&sql,
                        "SELECT 1 FROM pdb_edges_topology WHERE edge_id = %ld FOR UPDATE",
                        (long) entity_id);
                    SPI_execute(sql.data, false, 0);
                    /* None: no such edge, one deleted earlier in this
                     * statement, or one row security hides from the
                     * caller. */
                    locked = SPI_processed > 0;
                    SPI_freetuptable(SPI_tuptable);
                    resetStringInfo(&sql);
                    if (!locked)
                    {
                        pfree(sql.data);
                        continue;
                    }

                    /* The edge the row names is one the statement can see:
                     * a row can carry a map with an `_id` it was given.
                     * Read under the row lock just taken, which every
                     * writer of the edge takes first. */
                    if (cypher_exec_scope_active(ctx))
                    {
                        bool        visible;

                        appendStringInfo(&sql,
                            "SELECT 1 FROM pdb_edges WHERE edge_id = %ld",
                            (long) entity_id);
                        cypher_scope_filter(&sql, "pdb_edges", PDB_SCOPE_EDGE, ctx);
                        SPI_execute(sql.data, false, 1);
                        visible = SPI_processed > 0;
                        SPI_freetuptable(SPI_tuptable);
                        resetStringInfo(&sql);
                        if (!visible)
                        {
                            pfree(sql.data);
                            continue;
                        }
                    }

                    if (ctx->graph_id == 1 && pdb_default_graph_alone_for_write()) /* store-gate-check: allow -- the writers' catalog question */
                    {
                        /* Single-graph catalog: the default membership is
                         * provably the row's last, so membership removal
                         * and last-membership GC are one row delete --
                         * the same rule, without the intermediate tuple
                         * version the UPDATE-then-GC form would write.
                         * The membership is still the condition: a row
                         * outside the default graph is no member here.
                         * pdb-edge-delete-ok: Cypher DELETE in the only
                         * graph the row can belong to. */
                        appendStringInfo(&sql,
                            "DELETE FROM pdb_edges_topology WHERE edge_id = %ld AND in_default",
                            (long) entity_id);
                        SPI_execute(sql.data, false, 0);
                        removed = SPI_processed;
                        SPI_freetuptable(SPI_tuptable);
                    }
                    else
                    {
                    /* The membership removal counts entities whose
                     * membership changed: the default graph's bit
                     * cleared, or a named graph's junction row gone. */
                    /* Registered, so the removal is judged after the
                     * collection: a departure from the default graph is
                     * recorded only if the row outlives it, and a
                     * restricted session's row left in no graph is
                     * refused (pdb_departure_settle). */
                    pdb_departure_register(pdb_relid("pdb_edges_topology"), entity_id,
                                           ctx->graph_id == 1, /* store-gate-check: allow -- write-side membership */
                                           owner);
                    if (ctx->graph_id == 1)   /* store-gate-check: allow -- write-side membership:
                        * the default graph IS the in_default bit */
                    {
                        appendStringInfo(&sql,
                            "UPDATE pdb_edges_topology SET in_default = false "
                            "WHERE edge_id = %ld AND in_default",
                            (long) entity_id);
                    }
                    else
                        appendStringInfo(&sql,
                            "DELETE FROM pdb_edge_scope "
                            "WHERE edge_id = %ld AND graph_id = %d",
                            (long) entity_id, ctx->graph_id);
                    SPI_execute(sql.data, false, 0);
                    removed = SPI_processed;
                    SPI_freetuptable(SPI_tuptable);
                    resetStringInfo(&sql);

                    /* A removal nested in this one (a trigger's) may have
                     * taken the row out first and proved it. */
                    if (removed == 0 &&
                        pdb_departure_proven(pdb_relid("pdb_edges_topology"), entity_id,
                                             owner, ctx->graph_id))
                        removed = 1;
                    if (removed > 0)
                    {
                        /* A member that has just left: the collection may
                         * take the row if no other graph holds it. */
                        pdb_departure_prove(pdb_relid("pdb_edges_topology"), entity_id, ctx->graph_id);
                        appendStringInfo(&sql,
                            "SELECT pdb_scope_gc_edge(%ld)",
                            (long) entity_id);
                        SPI_execute(sql.data, false, 0);
                        SPI_freetuptable(SPI_tuptable);
                        pdb_departure_settle(pdb_relid("pdb_edges_topology"), entity_id, owner);
                    }
                    else
                        pdb_departure_forget(pdb_relid("pdb_edges_topology"), entity_id, owner);
                    }

                    pfree(sql.data);
                    if (removed == 0)
                        continue;
                    ctx->counters.relationships_deleted += removed;
                }
                cypher_deleted_set_add_edge(&ctx->deleted, entity_id);
            }
            else
            {
                /* Serialize per entity before any membership change:
                 * the node row lock, then its incident edge rows (the
                 * same node-then-edges order everywhere, so concurrent
                 * deleters cannot deadlock and the last-membership
                 * checks below see committed state). */
                int probe_nest = delete_probes_begin();
                bool        visible;
                int64      *incident = NULL;   /* edge ids locked below */
                uint64      n_incident = 0;
                bool        departing = false; /* rows registered for settling */
                uint64      owner = pdb_departure_owner(); /* this delete's registry token */

                /* The node the row names is one the statement can see: a
                 * row can carry a map with an `_id` it was given.  The scope
                 * is in the locking query's WHERE, so a concurrent update is
                 * re-checked on the version this delete removes.  The query
                 * runs as the caller, so row security judges it too: a node
                 * it does not return (none such, one deleted earlier in this
                 * statement, or one the scope or a policy hides) is left
                 * alone, with the answer an id that does not exist gets. */
                initStringInfo(&sql);
                appendStringInfo(&sql,
                    "SELECT 1 FROM pdb_nodes WHERE node_id = $1");
                cypher_scope_filter(&sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
                appendStringInfoString(&sql, " FOR UPDATE");
                delete_stmt_run(sql.data, entity_id, incident, n_incident);
                visible = SPI_processed > 0;
                SPI_freetuptable(SPI_tuptable);
                resetStringInfo(&sql);
                if (!visible)
                {
                    pfree(sql.data);
                    goto node_delete_done;
                }
                /* The incident edges are locked by ONE statement, in edge-id
                 * order: every deleter locks a shared edge pair (A->B, B->A)
                 * in the same order, so two deleters of A and B cannot
                 * deadlock.  Two lock statements, one per end, would take
                 * A->B first for A's deleter and B->A first for B's. */
                appendStringInfo(&sql,
                    "SELECT t.edge_id FROM pdb_edges_topology t "
                    " WHERE t.edge_id IN (SELECT edge_id FROM pdb_edges_topology "
                    "                      WHERE from_node = $1 "
                    "                     UNION "
                    "                     SELECT edge_id FROM pdb_edges_topology "
                    "                      WHERE to_node = $1) "
                    " ORDER BY t.edge_id FOR UPDATE");
                delete_stmt_run(sql.data, entity_id, incident, n_incident);
                /* The ids are kept for the departure registry: a default-
                 * graph delete by UPDATE registers each incident edge, and
                 * settles it after the collection.  An edge that appears
                 * after this lock is not registered, so its departure is
                 * recorded by the trigger. */
                if (SPI_processed > 0)
                {
                    uint64      k;

                    incident = palloc(sizeof(int64) * SPI_processed);
                    for (k = 0; k < SPI_processed; k++)
                    {
                        bool        isnull;
                        Datum       d = SPI_getbinval(SPI_tuptable->vals[k],
                                                      SPI_tuptable->tupdesc, 1, &isnull);

                        if (!isnull)
                            incident[n_incident++] = DatumGetInt64(d);
                    }
                }
                SPI_freetuptable(SPI_tuptable);
                pfree(sql.data);

                /* The node must be a member of the statement's graph, read
                 * under the locks just taken and before any relationship is
                 * touched: one in no graph, or only in others, is not this
                 * statement's to delete, and DETACH must not take its
                 * relationships either.  A topology graph's node is proven
                 * by its source row instead (topology_node_delete). */
                if (!pdb_external_graph(ctx->graph_id) &&
                    !delete_node_is_member(ctx, entity_id))
                    goto node_delete_done;

                /* Registered now, before any relationship is touched, so
                 * that a removal of the node nested in the steps below (a
                 * trigger's) finds this delete's entry: it proves the node
                 * there and leaves the settle to this delete. */
                if (!pdb_external_graph(ctx->graph_id))
                {
                    pdb_departure_register(pdb_relid("pdb_nodes"), entity_id,
                                           ctx->graph_id == 1, /* store-gate-check: allow -- write-side membership */
                                           owner);
                    departing = true;
                }

                /* DETACH DELETE removes every relationship of the node in
                 * this graph, and one the statement cannot see is not its
                 * to remove: the statement is refused while the node has
                 * one.  One probe per end, under the lock just taken. */
                if (del->detach && cypher_exec_scope_active(ctx))
                {
                    static const char *const probe_ends[2] = {"from_node", "to_node"};
                    int         pe;
                    bool        hidden;

                    initStringInfo(&sql);
                    for (pe = 0; pe < 2; pe++)
                    {
                        if (pe > 0)
                            appendStringInfoString(&sql, " UNION ALL ");
                        appendStringInfo(&sql,
                            "(SELECT 1 FROM pdb_edges e WHERE e.%s = $1",
                            probe_ends[pe]);
                        cypher_scope_membership(&sql, "e", PDB_SCOPE_EDGE, ctx);
                        appendStringInfoString(&sql, " AND NOT (true");
                        cypher_scope_filter(&sql, "e", PDB_SCOPE_EDGE, ctx);
                        appendStringInfoString(&sql, ") LIMIT 1)");
                    }
                    {
                        Oid         id_type = INT8OID;
                        Datum       id_val = Int64GetDatum(entity_id);

                        cypher_kept_point_read(sql.data, 1, &id_type, &id_val);
                    }
                    hidden = SPI_processed > 0;
                    SPI_freetuptable(SPI_tuptable);
                    pfree(sql.data);
                    if (hidden)
                        ereport(ERROR,
                                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                                 errmsg("DETACH DELETE would delete a relationship the statement cannot see"),
                                 errdetail("The node has a relationship the scoping settings "
                                           "(plexaridb.allowed_labels, allowed_edge_types, "
                                           "the ACL predicates, tenant_id) hide."),
                                 errhint("An administrator must remove that relationship "
                                         "before the node can be deleted.")));
                }

                /* A topology graph's node is its source row: the row goes,
                 * and the graph follows it. */
                if (topology_node_delete(ctx, entity_id, del->detach))
                {
                    cypher_deleted_set_add_node(&ctx->deleted, entity_id);
                    goto node_delete_done;
                }
                if (pdb_external_graph(ctx->graph_id) &&
                    !delete_node_is_member(ctx, entity_id))
                    goto node_delete_done;

                if (del->detach)
                {
                    /* Remove this graph's membership of every incident
                     * edge, capturing their IDs: the default graph's bit
                     * cleared, or a named graph's junction rows gone.  The
                     * edge rows go one end at a time (they are locked
                     * above): a self-loop is taken by the first statement
                     * and not seen by the second, its row gone or its bit
                     * already clear, so it is counted once. */
                    static const char *const ends[2] = {"from_node", "to_node"};
                    int end;

                    for (end = 0; end < 2; end++)
                    {
                        initStringInfo(&sql);
                        if (ctx->graph_id == 1 && pdb_default_graph_alone_for_write()) /* store-gate-check: allow -- the writers' catalog question */
                            /* Single-graph catalog: last membership, so the
                             * incident edge rows go now (the same rows
                             * pdb_scope_gc_node would collect below), for a
                             * node proven a member above, and only the
                             * rows in the default graph.
                             * pdb-edge-delete-ok: DETACH DELETE in the only
                             * graph the rows can belong to. */
                            appendStringInfo(&sql,
                                "DELETE FROM pdb_edges_topology "
                                "WHERE %s = $1 AND in_default RETURNING edge_id",
                                ends[end]);
                        else if (ctx->graph_id == 1)   /* store-gate-check: allow -- write-side membership:
                            * the default graph IS the in_default bit */
                        {
                            uint64      k;

                            for (k = 0; k < n_incident; k++)
                                pdb_departure_register(pdb_relid("pdb_edges_topology"),
                                                       incident[k], true, owner);
                            departing = true;
                            /* Only the relationships locked and registered
                             * above: one added since is not this delete's. */
                            appendStringInfo(&sql,
                                "UPDATE pdb_edges_topology SET in_default = false "
                                "WHERE %s = $1 AND in_default AND edge_id = ANY(",
                                ends[end]);
                            appendStringInfoString(&sql, "$2");
                            appendStringInfoString(&sql, ") RETURNING edge_id");
                        }
                        else if (end == 0)
                        {
                            uint64      k;

                            /* Registered, so the membership-removal guard
                             * lets the junction rows go and the settle
                             * below judges what is left. */
                            for (k = 0; k < n_incident; k++)
                                pdb_departure_register(pdb_relid("pdb_edges_topology"),
                                                       incident[k], false, owner);
                            departing = true;
                            /* A named graph's junction rows, both ends in one
                             * statement: IN absorbs a self-loop's duplicate. */
                            appendStringInfo(&sql,
                                "DELETE FROM pdb_edge_scope "
                                "WHERE graph_id = %d "
                                "  AND edge_id IN (SELECT edge_id FROM pdb_edges_topology "
                                "                   WHERE from_node = $1 "
                                "                  UNION ALL "
                                "                  SELECT edge_id FROM pdb_edges_topology "
                                "                   WHERE to_node = $1) "
                                "RETURNING edge_id",
                                ctx->graph_id);
                        }
                        else
                        {
                            pfree(sql.data);
                            break;
                        }
                        delete_stmt_run(sql.data, entity_id, incident, n_incident);
                        if (SPI_processed > 0)
                        {
                            uint64 ndeleted = SPI_processed;
                            SPITupleTable *edge_tuptable = SPI_tuptable;
                            uint64 k;

                            ctx->counters.relationships_deleted += ndeleted;

                            for (k = 0; k < ndeleted; k++)
                            {
                                bool isnull;
                                Datum d = SPI_getbinval(edge_tuptable->vals[k],
                                                        edge_tuptable->tupdesc,
                                                        1, &isnull);
                                if (!isnull)
                                    cypher_deleted_set_add_edge(&ctx->deleted,
                                                                DatumGetInt64(d));
                            }
                            SPI_freetuptable(edge_tuptable);
                        }
                        else
                            SPI_freetuptable(SPI_tuptable);  /* empty: it goes too */
                        pfree(sql.data);
                    }
                }
                else
                {
                    /* Plain DELETE: check that node has no edges visible
                     * in the current graph. */
                    initStringInfo(&sql);
                    appendStringInfo(&sql,
                        "SELECT 1 FROM (SELECT 1 FROM pdb_edges_topology e "
                        "                WHERE e.from_node = $1");
                    cypher_scope_membership(&sql, "e", PDB_SCOPE_EDGE, ctx);
                    appendStringInfo(&sql,
                        " UNION ALL "
                        "SELECT 1 FROM pdb_edges_topology e "
                        " WHERE e.to_node = $1");
                    cypher_scope_membership(&sql, "e", PDB_SCOPE_EDGE, ctx);
                    appendStringInfoString(&sql, ") s LIMIT 1");
                    /* read_only=false so the SELECT sees uncommitted
                     * DELETEs from earlier passes in the same statement
                     * (Delete4 [1]).  read_only=true would use a stable
                     * snapshot from statement start. */
                    delete_stmt_run(sql.data, entity_id, incident, n_incident);
                    if (SPI_processed > 0)
                    {
                        SPI_freetuptable(SPI_tuptable);
                        pfree(sql.data);
                        ereport(ERROR,
                                (errcode(ERRCODE_FOREIGN_KEY_VIOLATION),
                                 errmsg("ConstraintVerificationFailed: "
                                        "DeleteConnectedNode — cannot "
                                        "delete node %ld because it still "
                                        "has relationships; use DETACH "
                                        "DELETE",
                                        (long) entity_id),
                                 PDB_ERRDETAIL(PDB_ERR_CONSTRAINT_FK)));
                    }
                    SPI_freetuptable(SPI_tuptable);
                    pfree(sql.data);
                }

                /* DELETE means: remove this graph's membership (node
                 * and, for the plain arm, any straggler incident scope
                 * in this graph); when that was the node's last
                 * membership anywhere, garbage-collect the row.  A GC'd
                 * node takes its now-scopeless incident edge rows with
                 * it — the maintenance invariant (edge scope never
                 * outlives endpoint co-membership) means they belong to
                 * no graph.  One rule for every graph, default
                 * included; the HTTP path (pdb_delete_node_in_graph)
                 * applies the same rule. */
                {
                    uint64 removed;

                    graph_store_debug_pause_delete_row();
                    initStringInfo(&sql);
                    if (ctx->graph_id == 1 && pdb_default_graph_alone_for_write()) /* store-gate-check: allow -- the writers' catalog question */
                    {
                        /* Single-graph catalog: the default membership is
                         * the row's last; membership removal and GC are
                         * the row delete (incident edges went above in
                         * the DETACH arm, or were proven absent in the
                         * plain arm), with the membership as its
                         * condition. */
                        appendStringInfo(&sql,
                            "DELETE FROM pdb_nodes WHERE node_id = $1 AND in_default");
                        /* A role row security confines does not take this
                         * branch today (pdb_default_graph_alone_for_write
                         * answers no for it); the window keeps the refusal
                         * documented if that changes. */
                        removed = detach_node_removal(sql.data, entity_id,
                                                      del->detach && pdb_row_security_confines());
                        pfree(sql.data);
                        if (removed > 0)
                        {
                            ctx->counters.nodes_deleted += 1;
                            cypher_deleted_set_add_node(&ctx->deleted, entity_id);
                        }
                        goto node_delete_done;
                    }
                    {
                        uint64      k;
                        bool        leaves = (ctx->graph_id == 1); /* store-gate-check: allow -- write-side membership */

                        /* Registered, so the removal is judged after the
                         * collection (pdb_departure_settle). */
                        pdb_departure_register(pdb_relid("pdb_nodes"), entity_id, leaves, owner);
                        for (k = 0; k < n_incident; k++)
                            pdb_departure_register(pdb_relid("pdb_edges_topology"),
                                                   incident[k], leaves, owner);
                        departing = true;
                    }
                    if (ctx->graph_id == 1)   /* store-gate-check: allow -- write-side membership:
                        * the default graph IS the in_default bit */
                    {
                        appendStringInfo(&sql,
                            "UPDATE pdb_nodes SET in_default = false "
                            " WHERE node_id = $1 AND in_default");
                    }
                    else
                        appendStringInfo(&sql,
                            "DELETE FROM pdb_node_graphs "
                            " WHERE node_id = $1 AND graph_id = %d", ctx->graph_id);
                    delete_stmt_run(sql.data, entity_id, incident, n_incident);
                    removed = SPI_processed;
                    SPI_freetuptable(SPI_tuptable);
                    resetStringInfo(&sql);
                    /* A removal nested in this one (a trigger's, during the
                     * DETACH arm above) may have taken the node out first
                     * and proved it. */
                    if (removed == 0 &&
                        pdb_departure_proven(pdb_relid("pdb_nodes"), entity_id, owner, ctx->graph_id))
                        removed = 1;

                    /* The relationships' membership goes only when the
                     * node's removal changed a row. */
                    if (removed > 0)
                    {
                        if (ctx->graph_id == 1)   /* store-gate-check: allow -- write-side membership:
                            * the default graph IS the in_default bit */
                        {
                            /* One end at a time, as the DETACH arm above, and
                             * only the relationships registered above. */
                            appendStringInfo(&sql,
                                "UPDATE pdb_edges_topology SET in_default = false "
                                " WHERE from_node = $1 AND in_default AND edge_id = ANY(");
                            appendStringInfoString(&sql, "$2");
                            appendStringInfoChar(&sql, ')');
                            delete_stmt_run(sql.data, entity_id, incident, n_incident);
                            SPI_freetuptable(SPI_tuptable);
                            resetStringInfo(&sql);
                            appendStringInfo(&sql,
                                "UPDATE pdb_edges_topology SET in_default = false "
                                " WHERE to_node = $1 AND in_default AND edge_id = ANY(");
                            appendStringInfoString(&sql, "$2");
                            appendStringInfoChar(&sql, ')');
                        }
                        else
                            appendStringInfo(&sql,
                                "DELETE FROM pdb_edge_scope "
                                " WHERE graph_id = %d "
                                "   AND edge_id IN (SELECT edge_id FROM pdb_edges_topology "
                                "                    WHERE from_node = $1 "
                                "                   UNION ALL "
                                "                   SELECT edge_id FROM pdb_edges_topology "
                                "                    WHERE to_node = $1)",
                                ctx->graph_id);
                        delete_stmt_run(sql.data, entity_id, incident, n_incident);
                        SPI_freetuptable(SPI_tuptable);
                        resetStringInfo(&sql);
                    }

                    /* The node's own removal above is what proves it left;
                     * only then may the collection take the row. */
                    if (removed > 0)
                    {
                        bool    confined = del->detach && pdb_row_security_confines();

                        /* A relationship the caller cannot see, still in
                         * this graph, refuses the delete whether or not the
                         * node's row goes below. */
                        if (confined)
                            detach_refuse_hidden_member(entity_id, ctx->graph_id);
                        pdb_departure_prove(pdb_relid("pdb_nodes"), entity_id, ctx->graph_id);
                        appendStringInfo(&sql,
                            "SELECT pdb_scope_gc_node($1)");
                        (void) detach_node_removal(sql.data, entity_id, confined);
                        ctx->counters.nodes_deleted += 1;
                        cypher_deleted_set_add_node(&ctx->deleted, entity_id);
                    }
                    pfree(sql.data);
                }
            node_delete_done:
                /* Every row registered above is settled here, whichever
                 * way the delete ended: one left registered would never
                 * be recorded. */
                if (departing)
                {
                    uint64      k;

                    pdb_departure_settle(pdb_relid("pdb_nodes"), entity_id, owner);
                    for (k = 0; k < n_incident; k++)
                        pdb_departure_settle(pdb_relid("pdb_edges_topology"), incident[k], owner);
                }
                if (incident != NULL)
                    pfree(incident);
                delete_probes_end(probe_nest);
            }
        }
        }  /* close two-pass loop */

        /* Pass through rows for potential downstream RETURN */
        cypher_rs_add_row(rs, &child_rs->rows[i]);
    }

    return rs;
}

/* Returns true iff the AST contains no CYP_AST_IDENT references — i.e.,
 * evaluating it on different rows yields the same value.  Conservative:
 * literals, parameters, constant function calls all qualify as
 * row-independent; anything touching an identifier does not.  Used by
 * the exec_set_property fast-path to decide whether SET n.p = expr can
 * batch its UPDATE across all matched rows. */
static bool
expr_is_row_independent(CypherAstNode *expr)
{
    check_stack_depth();

    if (expr == NULL)
        return true;
    if (expr->tag == CYP_AST_IDENT)
        return false;
    /* Recursively walk all child pointer fields exposed via the
     * common shapes used in expression ASTs.  This intentionally only
     * traverses the subset of AST node types that can appear in a SET
     * value expression; structural / clause nodes are excluded by the
     * caller (only sp->value->ast_expr is walked). */
    switch (expr->tag)
    {
        case CYP_AST_PROP_ACCESS:
            return expr_is_row_independent(((CypherAstPropAccess *) expr)->expr);
        case CYP_AST_SUBSCRIPT:
        {
            CypherAstSubscript *s = (CypherAstSubscript *) expr;
            return expr_is_row_independent(s->expr)
                && expr_is_row_independent(s->index);
        }
        case CYP_AST_LITERAL_LIST:
        {
            CypherAstLiteralList *ll = (CypherAstLiteralList *) expr;
            int li;
            for (li = 0; li < ll->elements.count; li++)
                if (!expr_is_row_independent(ll->elements.items[li]))
                    return false;
            return true;
        }
        case CYP_AST_LITERAL_MAP:
        {
            CypherAstLiteralMap *lm = (CypherAstLiteralMap *) expr;
            int li;
            for (li = 0; li < lm->entries.count; li++)
            {
                CypherAstMapEntry *me =
                    (CypherAstMapEntry *) lm->entries.items[li];
                if (!expr_is_row_independent(me->value))
                    return false;
            }
            return true;
        }
        default:
            /* For binary ops, function calls, etc., the AST layout has
             * children at deterministic offsets but varies by tag.  Rather
             * than enumerate every shape, only allow plain literals and the
             * forms enumerated above.  This is conservative: a row-
             * independent function call like timestamp() will be rejected
             * and fall through to the per-row path.  Better to under-batch
             * than batch incorrectly. */
            switch (expr->tag)
            {
                case CYP_AST_LITERAL_INT:
                case CYP_AST_LITERAL_FLOAT:
                case CYP_AST_LITERAL_STRING:
                case CYP_AST_LITERAL_BOOL:
                case CYP_AST_LITERAL_NULL:
                case CYP_AST_PARAM:
                    /* Params come from the query's bound parameters dict,
                     * which doesn't vary per row.  Cypher planner also
                     * hoists string/numeric literals into params via the
                     * literal-normalization pass, so excluding PARAM here
                     * would defeat the fast-path on the common shape
                     * SET n.p = 'foo'. */
                    return true;
                default:
                    return false;
            }
    }
}

/* ============================================================================
 * A MERGE that creates writes the SET above it into its insert.
 *
 * `MERGE (p:L {k: $k}) SET p.x = $x` would insert {k} and then update the
 * new node to {k, x}: a second statement, planned from its text, with the
 * node table's UPDATE triggers.  When the SET items chained directly above a
 * node MERGE write plain values to its variable, the MERGE that creates
 * puts them in its insert, and each of those SETs counts its property and
 * passes the row on instead of updating it.  The node, the row and the
 * counters are what the UPDATE would have left.
 *
 * The SETs offer (merge_fold_top), the MERGE takes the offer when it
 * starts, and when it creates with the items it names the node
 * (merge_folded_node).  It folds only where the UPDATE would have done
 * nothing the insert does not: see merge_fold_permitted.
 * plexaridb.merge_set_on_create off inserts and then updates.
 * ============================================================================ */

/* The variable and key of `v.key = <row-independent value>`, or false. */
static bool
merge_fold_item(const CypherPlanSetProp *sp, const char **var, const char **key)
{
    CypherAstPropAccess *pa;

    if (sp->is_merge || sp->target == NULL || sp->target->ast_expr == NULL ||
        sp->target->ast_expr->tag != CYP_AST_PROP_ACCESS ||
        sp->value == NULL || sp->value->ast_expr == NULL ||
        !expr_is_row_independent(sp->value->ast_expr))
        return false;
    pa = (CypherAstPropAccess *) sp->target->ast_expr;
    if (pa->prop_name == NULL || pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT ||
        pdb_is_engine_key(pa->prop_name, (int) strlen(pa->prop_name)))
        return false;
    *var = ((CypherAstIdent *) pa->expr)->name;
    *key = pa->prop_name;
    return *var != NULL;
}

/*
 * The node MERGE the SET items from top down form a chain over: each a
 * fold item on the MERGE's variable, each the child of the one above, and
 * the last one's child a labelled node MERGE with properties and no ON
 * CREATE (its actions run between the create and the SET).  NULL when not.
 */
static CypherPlanMergeNode *
merge_fold_chain(const CypherPlanSetProp *top)
{
    const CypherPlanSetProp *sp = top;
    const char *var = NULL;

    for (;;)
    {
        const char *v;
        const char *k;
        CypherPlanNode *child;

        if (!merge_fold_item(sp, &v, &k) || (var != NULL && strcmp(var, v) != 0))
            return NULL;
        var = v;
        child = sp->base.child;
        if (child == NULL)
            return NULL;
        if (child->tag == CYP_PLAN_SET_PROPERTY)
        {
            sp = (const CypherPlanSetProp *) child;
            continue;
        }
        if (child->tag == CYP_PLAN_MERGE_NODE)
        {
            CypherPlanMergeNode *mn = (CypherPlanMergeNode *) child;

            if (mn->variable == NULL || strcmp(mn->variable, var) != 0 ||
                mn->path_match != NULL || mn->rel_type != NULL ||
                mn->label_count < 1 || mn->properties == NULL ||
                mn->on_create_count != 0)
                return NULL;
            return mn;
        }
        return NULL;
    }
}

/*
 * The node table's triggers that fire on INSERT or UPDATE and agree on an
 * insert carrying the SET's keys and an insert followed by their update:
 * the mapped guards fire on neither (a fold runs only on the default
 * graph, which their WHEN clauses leave out), the counts, epochs, keys, full text
 * and memberships end the same.  Any other -- a user's trigger, the graph
 * hooks (node update events), auto-embedding (it reads the inserted row),
 * an enabled view tracker -- would see a different sequence, and the MERGE
 * does not fold.
 */
static const char *const merge_fold_known_triggers[] = {
    "aa_pdb_node_tenant_guard",
    "pdb_mapped_node_update_guard",
    "pdb_mapped_node_write_guard",
    "pdb_graph_constraints_nodes_ins",
    "pdb_graph_constraints_nodes_upd",
    "pdb_graph_write_guard_ins",
    "pdb_graph_write_guard_upd",
    "pdb_label_counts_ins",
    "pdb_label_counts_upd",
    "pdb_node_fulltext_ins",
    "pdb_node_fulltext_upd",
    "pdb_node_graphs_maintain",
    "pdb_node_unique_keys_unkept",
    "pdb_nodes_default_membership",
    "pdb_store_node_epoch_ins",
    "pdb_store_node_epoch_upd",
    "pdb_store_prop_epoch_bump",
    "zz_pdb_default_graph_departed_ins",
    "zz_pdb_default_graph_departed_upd",
    "zz_pdb_nodes_embedding_guard",
};

static bool
merge_fold_triggers_known(Oid relid)
{
    Oid         nsp = pdb_extension_namespace();
    Relation    rel = relation_open(relid, AccessShareLock);
    bool        known = true;
    int         i;
    int         j;

    if (rel->trigdesc != NULL)
        for (i = 0; i < rel->trigdesc->numtriggers && known; i++)
        {
            const Trigger *t = &rel->trigdesc->triggers[i];

            if (t->tgisinternal || t->tgenabled == TRIGGER_DISABLED ||
                !(TRIGGER_FOR_INSERT(t->tgtype) || TRIGGER_FOR_UPDATE(t->tgtype)))
                continue;
            known = false;
            if (get_func_namespace(t->tgfoid) == nsp)
                for (j = 0; j < (int) lengthof(merge_fold_known_triggers); j++)
                    if (strcmp(t->tgname, merge_fold_known_triggers[j]) == 0)
                    {
                        known = true;
                        break;
                    }
        }
    relation_close(rel, AccessShareLock);
    return known;
}

/*
 * May this MERGE's create carry the SET's keys?  Only where the UPDATE
 * would have been the caller's plain write of those keys and nothing
 * else: no engine scope, the default graph of a single-graph catalog, no
 * restricted session; the caller holds UPDATE on the node table and row
 * security does not apply to it (an UPDATE policy or grant the insert does
 * not need would otherwise be passed over); every trigger is a known one;
 * and no label requires a property (an insert of the pattern's keys alone
 * is refused when the SET's key is required, and would no longer be).
 */
static bool
merge_fold_permitted(CypherPlanMergeNode *mn, CypherExecContext *ctx)
{
    Oid         relid;
    int         i;

    if (!pdb_ctx_default_graph(ctx) || pdb_session_restricted())
        return false;
    relid = pdb_relid("pdb_nodes");
    if (!OidIsValid(relid) ||
        pg_class_aclcheck(relid, GetUserId(), ACL_UPDATE) != ACLCHECK_OK ||
        check_enable_rls(relid, InvalidOid, true) != RLS_NONE ||
        !merge_fold_triggers_known(relid))
        return false;
    for (i = 0; i < mn->label_count; i++)
        if (pdb_graph_constraints_label_requires(mn->labels[i]))
            return false;
    return true;
}

static bool merge_batch_fold_item(const CypherPlanSetProp *sp, const char *mvar,
                                  const char **var, const char **key);
static bool merge_batch_fold_reads_entity(const CypherPlanSetProp *sp, CypherExecRow *row,
                                          CypherExecContext *ctx);

/*
 * The properties a creating MERGE inserts with the offered SET items
 * applied in clause order (the one nearest the MERGE first, so a later
 * item on the same key wins), or (Datum) 0 when they cannot fold: an item
 * whose value is not a non-null string, number or boolean, or whose key is
 * one of the pattern's own.
 */
static Datum
merge_fold_props(const CypherPlanSetProp *top, CypherPlanMergeNode *mn,
                 Datum props, CypherExecRow *row, CypherExecContext *ctx, bool batch)
{
    const CypherPlanSetProp *items[64];
    const CypherPlanSetProp *sp;
    Jsonb      *pattern = DatumGetJsonbP(props);
    int         n = 0;
    int         i;

    for (sp = top; (const CypherPlanNode *) sp != (const CypherPlanNode *) mn;
         sp = (const CypherPlanSetProp *) sp->base.child)
    {
        if (n == (int) lengthof(items))
            return (Datum) 0;
        items[n++] = sp;
    }
    for (i = n - 1; i >= 0; i--)
    {
        const char *var;
        const char *key;
        Datum       val;
        Jsonb      *vj;
        JsonbValue  v;
        JsonbValue  kv;
        JsonbParseState *st = NULL;
        JsonbValue *obj;

        if (batch ? !merge_batch_fold_item(items[i], mn->variable, &var, &key) ||
            merge_batch_fold_reads_entity(items[i], row, ctx)
            : !merge_fold_item(items[i], &var, &key))
            return (Datum) 0;
        kv.type = jbvString;
        kv.val.string.val = (char *) key;
        kv.val.string.len = strlen(key);
        if (findJsonbValueFromContainer(&pattern->root, JB_FOBJECT, &kv) != NULL)
            return (Datum) 0;
        val = cypher_eval_expr(items[i]->value->ast_expr, row, ctx);
        if (DatumGetPointer(val) == NULL)
            return (Datum) 0;
        vj = DatumGetJsonbP(val);
        if (!JB_ROOT_IS_SCALAR(vj) || !JsonbExtractScalar(&vj->root, &v) ||
            !(v.type == jbvString || v.type == jbvNumeric || v.type == jbvBool))
            return (Datum) 0;
        pushJsonbValue(&st, WJB_BEGIN_OBJECT, NULL);
        pushJsonbValue(&st, WJB_KEY, &kv);
        pushJsonbValue(&st, WJB_VALUE, &v);
        obj = pushJsonbValue(&st, WJB_END_OBJECT, NULL);
        props = DirectFunctionCall2(jsonb_concat, props,
                                    JsonbPGetDatum(JsonbValueToJsonb(obj)));
    }
    return props;
}

/* ============================================================================
 * SetProperty: SET n.prop = val
 * ============================================================================ */

/*
 * The most ids a batched SET passes as a parameter: a generic plan costs
 * "= ANY($1)" at the planner's guess for an array it cannot see (10
 * elements), so a SET over more ids keeps them literal and is planned for
 * their number.
 */
#define SET_KEPT_IDS_MAX 10

/*
 * A batched SET's update with its ids as $1 and its key and value as
 * props_write_expr's parameters ($2 on): the text's kept plan
 * (kept_text_plan), or one-shot.
 */
static int
set_batch_run(const char *sql, const int64 *ids, int n,
              const PropsWriteParams *params)
{
    Datum       vals[3];
    Oid         types[3];
    Datum      *elems = palloc(sizeof(Datum) * n);
    SPIPlanPtr  plan;
    int         i;

    Assert(params->n <= 2);
    for (i = 0; i < n; i++)
        elems[i] = Int64GetDatum(ids[i]);
    vals[0] = PointerGetDatum(construct_array_builtin(elems, n, INT8OID));
    types[0] = INT8ARRAYOID;
    pfree(elems);
    for (i = 0; i < params->n; i++)
    {
        vals[1 + i] = params->vals[i];
        types[1 + i] = params->types[i];
    }
    plan = kept_text_plan(sql, 1 + params->n, types);
    if (plan != NULL)
        return SPI_execute_plan(plan, vals, NULL, false, 0);
    return SPI_execute_with_args(sql, 1 + params->n, types, vals, NULL, false, 0);
}


typedef struct SetValueRefs
{
    const char *names[32];
    int         n;
    bool        declined;       /* a pattern or subquery, or too many names */
} SetValueRefs;

static void set_value_refs(CypherAstNode *e, SetValueRefs *refs);

/*
 * The SET items a MERGE batch writes into its creates.
 *
 * `UNWIND $rows AS r MERGE (p:L {id: r.id}) SET p.name = r.name` over many
 * rows: the batch (merge_defer_*) inserts each new node with the SET's
 * value for its first row beside the pattern, where the per-row fold
 * (merge_fold_props) takes one row and a value naming no variable.  An item
 * folds when its value is built from values alone (create_props_value_only),
 * names no variable the MERGE binds, and reads no node or relationship in
 * the row (an earlier row's SET could have changed it, as the per-row path
 * reads it after).  The node a row creates is the node its SETs would have
 * left; a later row of the same pattern binds it and its SET writes as
 * before.  The MERGE marks the rows it folded (ctx->merge_folded_rows); each
 * SET of the chain counts those and updates the rest (exec_set_property).
 */
static bool
merge_batch_fold_item(const CypherPlanSetProp *sp, const char *mvar,
                      const char **var, const char **key)
{
    CypherAstPropAccess *pa;
    SetValueRefs refs = {{0}, 0, false};
    bool        calls = false;
    int         i;

    if (sp->is_merge || sp->target == NULL || sp->target->ast_expr == NULL ||
        sp->target->ast_expr->tag != CYP_AST_PROP_ACCESS ||
        sp->value == NULL || sp->value->ast_expr == NULL ||
        !create_props_value_only(sp->value->ast_expr, &calls) ||
        (calls && create_udf_shadows()))
        return false;
    pa = (CypherAstPropAccess *) sp->target->ast_expr;
    if (pa->prop_name == NULL || pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT ||
        ((CypherAstIdent *) pa->expr)->name == NULL ||
        pdb_is_engine_key(pa->prop_name, (int) strlen(pa->prop_name)))
        return false;
    set_value_refs(sp->value->ast_expr, &refs);
    if (refs.declined)
        return false;
    for (i = 0; i < refs.n; i++)
        if (mvar == NULL || strcmp(refs.names[i], mvar) == 0)
            return false;
    *var = ((CypherAstIdent *) pa->expr)->name;
    *key = pa->prop_name;
    return true;
}

/* Does the item's value read a node or relationship bound in this row? */
static bool
merge_batch_fold_reads_entity(const CypherPlanSetProp *sp, CypherExecRow *row,
                              CypherExecContext *ctx)
{
    SetValueRefs refs = {{0}, 0, false};
    int         i;

    set_value_refs(sp->value->ast_expr, &refs);
    if (refs.declined)
        return true;
    for (i = 0; i < refs.n; i++)
    {
        int         slot = cypher_var_table_lookup(ctx->vars, refs.names[i]);
        Datum       v;

        if (slot < 0 || cypher_row_binding(row, slot, true) != CYPHER_BINDING_VALUE)
            continue;
        v = row->values[slot];
        if (!JB_ROOT_IS_SCALAR(DatumGetJsonbP(v)) &&
            DatumGetPointer(cypher_jsonb_get_field(v, PDB_KEY_SYS_ID)) != NULL)
            return true;
    }
    return false;
}

/* The node MERGE a chain of batch fold items is over (merge_fold_chain's
 * shape), or NULL. */
static CypherPlanMergeNode *
merge_batch_fold_chain(const CypherPlanSetProp *top)
{
    const CypherPlanSetProp *sp = top;
    CypherPlanMergeNode *mn;
    CypherPlanNode *child;

    for (;;)
    {
        child = sp->base.child;
        if (child == NULL)
            return NULL;
        if (child->tag == CYP_PLAN_MERGE_NODE)
            break;
        if (child->tag != CYP_PLAN_SET_PROPERTY)
            return NULL;
        sp = (const CypherPlanSetProp *) child;
    }
    mn = (CypherPlanMergeNode *) child;
    if (mn->variable == NULL || mn->path_match != NULL || mn->rel_type != NULL ||
        mn->label_count < 1 || mn->properties == NULL || mn->on_create_count != 0)
        return NULL;
    for (sp = top; (const CypherPlanNode *) sp != (const CypherPlanNode *) mn;
         sp = (const CypherPlanSetProp *) sp->base.child)
    {
        const char *v;
        const char *k;

        if (!merge_batch_fold_item(sp, mn->variable, &v, &k) || strcmp(v, mn->variable) != 0)
            return NULL;
    }
    return mn;
}

typedef struct SetSeenNode
{
    int64       id;
    int         rows;
} SetSeenNode;

/* The node id of a row's target, false for null or anything but a node. */
static bool
set_row_node_id(CypherExecRow *row, int slot, int64 *id)
{
    Datum       v;
    Datum       d;

    if (cypher_row_binding(row, slot, true) != CYPHER_BINDING_VALUE)
        return false;
    v = row->values[slot];
    if (DatumGetPointer(cypher_jsonb_get_field(v, PDB_KEY_SYS_TYPE)) != NULL ||
        DatumGetPointer(d = cypher_jsonb_get_field(v, PDB_KEY_SYS_ID)) == NULL)
        return false;
    *id = cypher_jsonb_to_int64(d);
    return true;
}

/* Does the node already hold the value under key, as its UPDATE would write
 * it?  A string, boolean or number of the same text (1 and 1.0 differ: the
 * UPDATE would store the new form); null and every other kind answer no. */
static bool
set_value_unchanged(Datum node, const char *key, Datum val)
{
    Datum       cur = cypher_jsonb_get_field(node, key);
    Jsonb      *a;
    Jsonb      *b;
    JsonbValue  va;
    JsonbValue  vb;

    if (DatumGetPointer(cur) == NULL || DatumGetPointer(val) == NULL)
        return false;
    a = DatumGetJsonbP(cur);
    b = DatumGetJsonbP(val);
    if (!JB_ROOT_IS_SCALAR(a) || !JB_ROOT_IS_SCALAR(b) ||
        !JsonbExtractScalar(&a->root, &va) || !JsonbExtractScalar(&b->root, &vb) ||
        va.type != vb.type)
        return false;
    switch (va.type)
    {
        case jbvString:
            return va.val.string.len == vb.val.string.len &&
                memcmp(va.val.string.val, vb.val.string.val, va.val.string.len) == 0;
        case jbvBool:
            return va.val.boolean == vb.val.boolean;
        case jbvNumeric:
            {
                char       *ta = DatumGetCString(DirectFunctionCall1(numeric_out,
                                                                     NumericGetDatum(va.val.numeric)));
                char       *tb = DatumGetCString(DirectFunctionCall1(numeric_out,
                                                                     NumericGetDatum(vb.val.numeric)));
                bool        same = strcmp(ta, tb) == 0;

                pfree(ta);
                pfree(tb);
                return same;
            }
        default:
            return false;
    }
}

/*
 * SET over the rows of a MERGE batch that folded some (merge_folded_rows):
 * a marked row is counted and passed on as the insert left it, the others
 * set as without the fold, the answer in the rows' order.
 */
static CypherResultSet *exec_set_property_rows(CypherPlanSetProp *sp, CypherExecContext *ctx,
                                               CypherResultSet *child_rs, CypherResultSet *rs);

static CypherResultSet *
set_rows_folded(CypherPlanSetProp *sp, CypherExecContext *ctx,
                CypherResultSet *child_rs, CypherResultSet *rs)
{
    const bool *marks = ctx->merge_folded_rows;
    /* A chain item (merge_batch_fold_chain): v.key on the MERGE's variable. */
    const CypherAstPropAccess *pa = (const CypherAstPropAccess *) sp->target->ast_expr;
    int         slot = cypher_var_table_lookup(ctx->vars,
                                               ((const CypherAstIdent *) pa->expr)->name);
    int         n = child_rs->row_count;
    bool       *pass = palloc_extended(sizeof(bool) * n, MCXT_ALLOC_HUGE);
    CypherResultSet rest;
    CypherResultSet *done = NULL;
    HTAB       *seen;
    HASHCTL     hctl;
    int         i;
    int         j = 0;

    memcpy(pass, marks, sizeof(bool) * n);

    /* Each row as the statement's writes have left it, as the per-row path
     * reads it (an ON MATCH action, an earlier item of the chain). */
    for (i = 0; i < n; i++)
        (void) cypher_row_refresh_written(ctx, &child_rs->rows[i]);

    /* An unmarked row whose node no other unmarked row names, and whose node
     * already holds the value: its UPDATE would leave the node as it is, so
     * it is passed on as one.  The row's node is current -- the MERGE below
     * created it or locked it, this statement's writes are read into it
     * above, and no other row of this SET writes it. */
    memset(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int64);
    hctl.entrysize = sizeof(SetSeenNode);
    hctl.hcxt = CurrentMemoryContext;
    seen = hash_create("SET rows over a MERGE", Max(n, 16), &hctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    for (i = 0; i < n && slot >= 0; i++)
    {
        int64       id;
        SetSeenNode *e;
        bool        found;

        if (marks[i] || !set_row_node_id(&child_rs->rows[i], slot, &id))
            continue;
        e = hash_search(seen, &id, HASH_ENTER, &found);
        e->rows = found ? e->rows + 1 : 1;
    }
    for (i = 0; i < n && slot >= 0; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];
        int64       id;
        SetSeenNode *e;

        if (marks[i] || !set_row_node_id(row, slot, &id) ||
            (e = hash_search(seen, &id, HASH_FIND, NULL)) == NULL || e->rows != 1)
            continue;
        if (set_value_unchanged(row->values[slot], pa->prop_name,
                                cypher_eval_expr(sp->value->ast_expr, row, ctx)))
            pass[i] = true;
    }
    hash_destroy(seen);

    /* The passed rows first: a marked row is the first row of the node it
     * created and an unchanged one the only row of its node, so each write
     * comes before any other row's on that node, and the written set ends
     * with each node's last write. */
    cypher_rs_init(&rest);
    for (i = 0; i < n; i++)
    {
        if (!pass[i])
        {
            cypher_rs_add_row(&rest, &child_rs->rows[i]);
            continue;
        }
        /* A passed row left its node holding the value: a marked row's
         * insert wrote it, an unchanged row found it there.  A null value
         * left the key absent, and a null that removes nothing counts
         * nothing (set_rows_count). */
        if (slot >= 0 &&
            DatumGetPointer(cypher_jsonb_get_field(child_rs->rows[i].values[slot],
                                                   pa->prop_name)) != NULL)
            ctx->counters.properties_set++;
        if (slot >= 0)
            cypher_written_publish(ctx, child_rs->rows[i].values[slot]);
    }
    if (rest.row_count > 0)
    {
        /* Its own SETs see no marks: the rows are other rows now. */
        ctx->merge_folded_rows = NULL;
        done = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(done);
        done = exec_set_property_rows(sp, ctx, &rest, done);
        ctx->merge_folded_rows = (bool *) marks;
        if (done == NULL || done->row_count != rest.row_count)
            elog(ERROR, "SET over a folded MERGE batch: %d rows set of %d",
                 done ? done->row_count : -1, rest.row_count);
    }
    for (i = 0; i < n; i++)
    {
        if (pass[i])
        {
            CypherExecRow new_row = cypher_row_copy(&child_rs->rows[i]);

            cypher_rs_add_row(rs, &new_row);
        }
        else
            cypher_rs_add_row(rs, &done->rows[j++]);
    }
    pfree(pass);
    return rs;
}

/*
 * SET n.k = v over many rows, v a row's own value -- an UNWIND's item, a
 * parameter's field -- in one statement, not one a row.  Row by row, a
 * load such as UNWIND $rows AS r MERGE (p:L {id: r.id}) SET p.name = r.name
 * runs an UPDATE a row, each parsed, planned and firing the node table's
 * statement triggers, which dominates the load's time.
 *
 * The answer is the per-row path's.  Each id is written once, with the
 * value of the last row that names it (the rows run in order, and only k
 * changes); a row passes on the node as its own UPDATE would have left
 * it -- the written properties with k at that row's value -- and counts as
 * its UPDATE would (a node the statement cannot see is passed on
 * unwritten, uncounted).  The per-row path reads each row again after the
 * earlier rows' writes (cypher_row_refresh_written), which changes the
 * value only when it reads a node or relationship; so the batch takes a
 * value naming no variable bound to one in any row, and no pattern or
 * subquery.  Outside every scope, a restricted session, row security, a
 * named or topology graph and a trigger on the nodes that is not the
 * extension's (a statement trigger would fire once, not once a row); nodes
 * only.
 * plexaridb.set_row_batch off writes one a row.
 */

static void
set_value_refs_child(CypherAstNode *child, char **bound, int nbound, void *arg)
{
    (void) bound;
    (void) nbound;
    set_value_refs(child, (SetValueRefs *) arg);
}

/* The names a value reads, a comprehension's own included (a name bound
 * there is looked up in the rows like any other, which can only decline). */
static void
set_value_refs(CypherAstNode *e, SetValueRefs *refs)
{
    int         i;

    if (e == NULL || refs->declined)
        return;
    switch (e->tag)
    {
        case CYP_AST_IDENT:
        {
            const char *name = ((CypherAstIdent *) e)->name;

            for (i = 0; i < refs->n; i++)
                if (strcmp(refs->names[i], name) == 0)
                    return;
            if (refs->n == (int) lengthof(refs->names))
                refs->declined = true;
            else
                refs->names[refs->n++] = name;
            return;
        }
        case CYP_AST_PATTERN:
        case CYP_AST_PATTERN_PATH:
        case CYP_AST_NODE_PATTERN:
        case CYP_AST_REL_PATTERN:
        case CYP_AST_PATTERN_COMP:
        case CYP_AST_EXISTS_SUBQUERY:
        case CYP_AST_COUNT_SUBQUERY:
        case CYP_AST_CALL_SUBQUERY:
        case CYP_AST_COLLECT_SUBQUERY:
            refs->declined = true;
            return;
        default:
            break;
    }
    cypher_ast_expr_children(e, set_value_refs_child, refs);
}

typedef struct SetRowSlot
{
    int64       id;             /* hash key */
    int         last;           /* the last row naming it */
    int         rows;           /* how many do */
    int         ret;            /* its row in the update's answer, -1 none */
} SetRowSlot;

/*
 * The batch's nodes written as store versions, not through the UPDATE: no
 * statement, no row triggers and no transition tables.  Only where no
 * trigger the UPDATE fires would guarantee anything for these rows
 * (pdb_tam_node_versions_gate names them) and every node can take a
 * version as the UPDATE's own steps would take it
 * (pdb_tam_node_versions_prepare): otherwise false, nothing written, and
 * the UPDATE runs.  The gate is the native match's (merge_match_native_ok)
 * and the batch's, asked again after the values were evaluated, since a
 * value can reach SQL that changes them; a key a constraint names (its
 * check sees the statement's end, not one node's) runs the UPDATE, as does
 * one a registry names for a node's type (a property epoch, a typed column
 * or a full-text document to write: _prepare asks).  The
 * snapshot is the one the UPDATE's statement would take.  Each container
 * is the UPDATE's expression applied to the node's: the key removed for a
 * null value, set otherwise.  plexaridb.set_row_version off runs the UPDATE.
 */
static int64 set_row_versions_count = 0;

int64
cypher_set_row_versions_count(void)
{
    return set_row_versions_count;
}

/*
 * What each node a key lookup named must still be, read under the versions'
 * lock and snapshot: a node of label whose property key holds expect[i]
 * (a string or an integer, compared exactly).  Any node that is not makes
 * set_rows_versions write nothing.
 */
typedef struct SetVersionsMatch
{
    const char *label;
    const char *key;
    const Datum *expect;        /* per id, a scalar JSONB */
} SetVersionsMatch;

static bool
set_versions_label_in(const char *csv, const char *label)
{
    size_t      len = strlen(label);
    const char *p = csv;

    while (p != NULL && *p != '\0')
    {
        const char *end = strchr(p, ',');
        size_t      n = end ? (size_t) (end - p) : strlen(p);

        if (n == len && memcmp(p, label, len) == 0)
            return true;
        p = end ? end + 1 : NULL;
    }
    return false;
}

static bool
set_versions_match(const SetVersionsMatch *m, Jsonb **props, char **labels, int n)
{
    int         i;

    size_t      klen = strlen(m->key);

    for (i = 0; i < n; i++)
    {
        Jsonb      *b = DatumGetJsonbP(m->expect[i]);
        JsonbValue  va;
        JsonbValue  vb;

        if (labels[i] == NULL || !set_versions_label_in(labels[i], m->label) ||
            !JB_ROOT_IS_OBJECT(props[i]) || JB_ROOT_IS_SCALAR(props[i]) ||
            getKeyJsonValueFromContainer(&props[i]->root, m->key, (int) klen, &va) == NULL ||
            !JB_ROOT_IS_SCALAR(b) || !JsonbExtractScalar(&b->root, &vb) ||
            va.type != vb.type)
            return false;
        if (va.type == jbvString)
        {
            if (va.val.string.len != vb.val.string.len ||
                memcmp(va.val.string.val, vb.val.string.val, va.val.string.len) != 0)
                return false;
        }
        else if (va.type == jbvNumeric)
        {
            /* The same bytes: the same value at the same scale (a numeric
             * is stored in its one normalized form), so 1 and 1.0 differ,
             * as their text does.  Bytes that differ for one value decline. */
            if (VARSIZE_ANY(va.val.numeric) != VARSIZE_ANY(vb.val.numeric) ||
                memcmp(va.val.numeric, vb.val.numeric, VARSIZE_ANY(va.val.numeric)) != 0)
                return false;
        }
        else
            return false;
    }
    return true;
}

/*
 * An object with key set to a scalar value, or removed for none: the
 * object jsonb_set (create_missing) or jsonb_delete would answer, in one
 * pass over its pairs.  NULL when the value is not a scalar (the caller
 * takes jsonb_set).
 */
static Jsonb *
set_object_key(Jsonb *obj, const char *key, Datum val)
{
    JsonbParseState *st = NULL;
    JsonbIterator *it;
    JsonbValue  k;
    JsonbValue  v;
    JsonbValue  sv;
    JsonbIteratorToken r;
    size_t      klen = strlen(key);

    if (!JB_ROOT_IS_OBJECT(obj) || JB_ROOT_IS_SCALAR(obj))
        return NULL;
    if (DatumGetPointer(val) != NULL)
    {
        Jsonb      *vj = DatumGetJsonbP(val);

        if (!JB_ROOT_IS_SCALAR(vj) || !JsonbExtractScalar(&vj->root, &sv))
            return NULL;
    }

    /* An object of scalars: its pairs come in jsonb's key order (by length,
     * then bytes), so the key goes in its place and the array converts as
     * it stands, as the parse state's sort would leave it. */
    {
        JsonbPair  *pairs = palloc(sizeof(JsonbPair) * (JB_ROOT_COUNT(obj) + 1));
        JsonbValue  o;
        int         np = 0;
        bool        flat = true;
        bool        placed = DatumGetPointer(val) == NULL;

        it = JsonbIteratorInit(&obj->root);
        while ((r = JsonbIteratorNext(&it, &k, true)) != WJB_DONE)
        {
            int         c;

            if (r != WJB_KEY)
                continue;
            r = JsonbIteratorNext(&it, &v, true);
            if (v.type == jbvBinary)
            {
                flat = false;
                break;
            }
            c = k.val.string.len != (int) klen
                ? (k.val.string.len < (int) klen ? -1 : 1)
                : memcmp(k.val.string.val, key, klen);
            if (c == 0)
                continue;       /* the key's old value */
            if (c > 0 && !placed)
            {
                pairs[np].key.type = jbvString;
                pairs[np].key.val.string.val = unconstify(char *, key);
                pairs[np].key.val.string.len = (int) klen;
                /* cppcheck-suppress legacyUninitvar ;
                 * placed starts false only when val is not NULL, and sv was
                 * then extracted from it above. */
                pairs[np].value = sv;
                pairs[np].order = np;
                np++;
                placed = true;
            }
            pairs[np].key = k;
            pairs[np].value = v;
            pairs[np].order = np;
            np++;
        }
        if (flat)
        {
            if (!placed)
            {
                pairs[np].key.type = jbvString;
                pairs[np].key.val.string.val = unconstify(char *, key);
                pairs[np].key.val.string.len = (int) klen;
                pairs[np].value = sv;
                pairs[np].order = np;
                np++;
            }
            o.type = jbvObject;
            o.val.object.nPairs = np;
            o.val.object.pairs = pairs;
            return JsonbValueToJsonb(&o);
        }
        pfree(pairs);
    }

    (void) pushJsonbValue(&st, WJB_BEGIN_OBJECT, NULL);
    it = JsonbIteratorInit(&obj->root);
    while ((r = JsonbIteratorNext(&it, &k, true)) != WJB_DONE)
    {
        if (r != WJB_KEY)
            continue;
        r = JsonbIteratorNext(&it, &v, true);
        if (k.val.string.len == (int) klen && memcmp(k.val.string.val, key, klen) == 0)
            continue;
        (void) pushJsonbValue(&st, WJB_KEY, &k);
        (void) pushJsonbValue(&st, WJB_VALUE, &v);
    }
    if (DatumGetPointer(val) != NULL)
    {
        k.type = jbvString;
        k.val.string.val = unconstify(char *, key);
        k.val.string.len = (int) klen;
        (void) pushJsonbValue(&st, WJB_KEY, &k);
        (void) pushJsonbValue(&st, WJB_VALUE, &sv);
    }
    return JsonbValueToJsonb(pushJsonbValue(&st, WJB_END_OBJECT, NULL));
}

static bool
set_rows_versions(const char *key, const int64 *ids, const Datum *vals, int n,
                  const SetVersionsMatch *match,
                  Jsonb ***props_out, char ***labels_out)
{
    Oid         relid;
    Oid         user = GetUserId();
    Relation    rel;
    Jsonb     **props;
    char      **labels;
    bool        ok;
    int         i;

    if (!plexaridb_set_row_version || n < 1 ||
        XactReadOnly || IsInParallelMode() || RecoveryInProgress() ||
        SessionReplicationRole == SESSION_REPLICATION_ROLE_REPLICA ||
        pdb_tenant_active() || pdb_user_active() || pdb_session_restricted() ||
        pdb_external_any())
        return false;
    relid = pdb_relid("pdb_nodes");
    if (!OidIsValid(relid) || relid != RelnameGetRelid("pdb_nodes") ||
        pg_class_aclcheck(relid, user, ACL_SELECT) != ACLCHECK_OK ||
        pg_class_aclcheck(relid, user, ACL_UPDATE) != ACLCHECK_OK)
        return false;

    /* The UPDATE's lock, first and to the transaction's end: a trigger,
     * constraint or index created after the questions below waits for it. */
    rel = table_open(relid, RowExclusiveLock);
    if (check_enable_rls(relid, InvalidOid, true) != RLS_NONE ||
        pdb_row_security_restricts() ||
        pdb_graph_constraints_node_prop_constrained(key) ||
        !pdb_tam_node_versions_gate(rel))
    {
        table_close(rel, NoLock);
        return false;
    }

    CommandCounterIncrement();
    PushActiveSnapshot(GetTransactionSnapshot());
    props = palloc_extended(sizeof(Jsonb *) * n, MCXT_ALLOC_HUGE);
    labels = palloc_extended(sizeof(char *) * n, MCXT_ALLOC_HUGE);
    ok = pdb_tam_node_versions_prepare(rel, key, ids, n, props, labels);
    if (ok && match != NULL)
        ok = set_versions_match(match, props, labels, n);
    if (ok)
    {
        Datum       keytext = CStringGetTextDatum(key);
        Datum       path = PointerGetDatum(construct_array_builtin(&keytext, 1, TEXTOID));

        for (i = 0; i < n; i++)
        {
            Jsonb      *set = set_object_key(props[i], key, vals[i]);

            props[i] = set != NULL ? set
                : DatumGetJsonbP(DatumGetPointer(vals[i]) == NULL
                                 ? DirectFunctionCall2(jsonb_delete,
                                                       JsonbPGetDatum(props[i]), keytext)
                                 : DirectFunctionCall4(jsonb_set,
                                                       JsonbPGetDatum(props[i]), path,
                                                       vals[i], BoolGetDatum(true)));
        }
        pdb_tam_node_versions_write(rel, key, ids, props, n);
        set_row_versions_count += n;
    }
    PopActiveSnapshot();
    table_close(rel, NoLock);
    if (!ok)
        return false;
    *props_out = props;
    *labels_out = labels;
    return true;
}

static bool
set_rows_batch(CypherPlanSetProp *sp, CypherExecContext *ctx,
               CypherResultSet *child_rs, CypherResultSet *rs)
{
    CypherAstPropAccess *pa;
    const char *var;
    const char *key;
    int         var_slot;
    int         n = child_rs->row_count;
    SetValueRefs refs = {{0}, 0, false};
    int        *ref_slots;
    int64      *row_id;
    Datum      *row_val;
    bool       *row_set;
    HTAB       *byid;
    HASHCTL     hctl;
    int64      *ids;
    Datum      *vals;
    bool       *val_null;
    int         nid = 0;
    int         i, j;
    Datum       args[4];
    Oid         types[4] = {INT8ARRAYOID, JSONBARRAYOID, TEXTOID, TEXTARRAYOID};
    PropsWriteParams params = {.first = 3};
    StringInfoData expr;
    int         dims[1];
    int         lbs[1] = {1};
    StringInfoData sql;
    SPIPlanPtr  plan;
    int         ret;
    uint64      r;
    Jsonb     **vprops = NULL;
    char      **vlabels = NULL;
    bool        versioned = false;
    bool       *row_writes;
    bool       *row_null;
    bool        any_null = false;
    KeyHolders  holders = {NULL, 0};

    if (!plexaridb_set_row_batch || n < 2 || sp->is_merge ||
        sp->target == NULL || sp->target->ast_expr == NULL ||
        sp->target->ast_expr->tag != CYP_AST_PROP_ACCESS ||
        sp->value == NULL || sp->value->ast_expr == NULL)
        return false;
    pa = (CypherAstPropAccess *) sp->target->ast_expr;
    if (pa->prop_name == NULL || pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT)
        return false;
    if (pdb_external_graph(ctx->graph_id) || !pdb_ctx_default_graph(ctx) ||
        cypher_exec_scope_active(ctx) || pdb_session_restricted() ||
        pdb_row_security_restricts() || create_table_runs_user_trigger("pdb_nodes"))
        return false;
    var = ((CypherAstIdent *) pa->expr)->name;
    key = pa->prop_name;
    var_slot = cypher_var_table_lookup(ctx->vars, var);
    if (var_slot < 0)
        return false;
    set_value_refs(sp->value->ast_expr, &refs);
    if (refs.declined)
        return false;
    ref_slots = palloc(sizeof(int) * Max(refs.n, 1));
    for (j = 0; j < refs.n; j++)
        ref_slots[j] = cypher_var_table_lookup(ctx->vars, refs.names[j]);

    /* Every row's target a node (or null), and the value reads none. */
    for (i = 0; i < n; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];
        CypherExecRow *rw;

        if (cypher_row_binding(row, var_slot, true) == CYPHER_BINDING_VALUE &&
            DatumGetPointer(cypher_jsonb_get_field(row->values[var_slot],
                                                   PDB_KEY_SYS_TYPE)) != NULL)
            return false;
        rw = row;
        for (j = 0; j < refs.n; j++)
        {
            Datum       v;
            Jsonb      *jb;

            if (ref_slots[j] < 0 ||
                cypher_row_binding(rw, ref_slots[j], true) != CYPHER_BINDING_VALUE)
                continue;
            v = rw->values[ref_slots[j]];
            jb = DatumGetJsonbP(v);
            if (!JB_ROOT_IS_SCALAR(jb) &&
                DatumGetPointer(cypher_jsonb_get_field(v, PDB_KEY_SYS_ID)) != NULL)
                return false;
        }
    }

    reject_engine_target_key(key, "SET");
    row_id = palloc_extended(sizeof(int64) * n, MCXT_ALLOC_HUGE);
    row_val = palloc_extended(sizeof(Datum) * n, MCXT_ALLOC_HUGE);
    row_set = palloc_extended(sizeof(bool) * n, MCXT_ALLOC_HUGE);
    row_writes = palloc_extended(sizeof(bool) * n, MCXT_ALLOC_HUGE);
    row_null = palloc_extended(sizeof(bool) * n, MCXT_ALLOC_HUGE);
    memset(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int64);
    hctl.entrysize = sizeof(SetRowSlot);
    hctl.hcxt = CurrentMemoryContext;
    byid = hash_create("SET rows by node", Max(n, 16), &hctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    /* Each row checked and its value evaluated, in order, as the per-row
     * path does. */
    for (i = 0; i < n; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];
        SetRowSlot *s;
        bool        found;

        CHECK_FOR_INTERRUPTS();
        row_set[i] = write_target(row, var_slot, "SET", var, &row_id[i]);
        if (!row_set[i])
            continue;
        if (cypher_deleted_set_contains_node(&ctx->deleted, row_id[i]))
            ereport(ERROR,
                    (errcode(ERRCODE_INTEGRITY_CONSTRAINT_VIOLATION),
                     errmsg("cannot set properties on a deleted node")));
        row_val[i] = cypher_eval_expr(sp->value->ast_expr, row, ctx);
        write_prop_value_check(row_val[i], "SET", key, true);
        if (prop_value_is_null(row_val[i]))
            row_val[i] = (Datum) 0;
        s = hash_search(byid, &row_id[i], HASH_ENTER, &found);
        if (!found)
        {
            s->rows = 0;
            s->ret = -1;
            nid++;
        }
        s->last = i;
        s->rows++;
    }

    /* One element per node, its last row's value. */
    ids = palloc_extended(sizeof(int64) * Max(nid, 1), MCXT_ALLOC_HUGE);
    vals = palloc_extended(sizeof(Datum) * Max(nid, 1), MCXT_ALLOC_HUGE);
    val_null = palloc_extended(sizeof(bool) * Max(nid, 1), MCXT_ALLOC_HUGE);
    j = 0;
    for (i = 0; i < n; i++)
    {
        SetRowSlot *s;

        if (!row_set[i])
            continue;
        s = hash_search(byid, &row_id[i], HASH_FIND, NULL);
        if (s->last != i)
            continue;
        ids[j] = row_id[i];
        vals[j] = row_val[i];
        val_null[j] = DatumGetPointer(row_val[i]) == NULL;
        j++;
    }

    /* A null removes the key: count only where it was there, which is read
     * before the write. */
    for (i = 0; i < n; i++)
    {
        row_writes[i] = false;
        row_null[i] = row_set[i] && DatumGetPointer(row_val[i]) == NULL;
        if (row_null[i])
            any_null = true;
    }
    if (any_null)
        holders = key_holders(false, ids, nid, key);

    if (nid > 0 && set_rows_versions(key, ids, vals, nid, NULL, &vprops, &vlabels))
    {
        versioned = true;
        for (j = 0; j < nid; j++)
        {
            SetRowSlot *s = hash_search(byid, &ids[j], HASH_FIND, NULL);

            s->ret = j;
            cypher_scope_written_node(ctx, ids[j]);
        }
    }
    else if (nid > 0)
    {
        Datum      *idd = palloc_extended(sizeof(Datum) * nid, MCXT_ALLOC_HUGE);

        for (i = 0; i < nid; i++)
            idd[i] = Int64GetDatum(ids[i]);
        dims[0] = nid;
        args[0] = PointerGetDatum(construct_array_builtin(idd, nid, INT8OID));
        args[1] = PointerGetDatum(construct_md_array(vals, val_null, 1, dims, lbs,
                                                     JSONBOID, -1, false, TYPALIGN_INT));
        pfree(idd);

        initStringInfo(&expr);
        props_write_expr(&expr, PROPS_SET_KEY_ROWS, key, (Datum) 0, &params);
        args[2] = params.vals[0];
        args[3] = params.vals[1];
        initStringInfo(&sql);
        appendStringInfo(&sql,
            "UPDATE pdb_nodes SET properties = %s "
            "FROM ROWS FROM (unnest($1), unnest($2)) AS u (id, v) "
            "WHERE pdb_nodes.node_id = u.id", expr.data);
        pfree(expr.data);
        cypher_scope_clause(&sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
        appendStringInfoString(&sql,
            " RETURNING pdb_nodes.node_id, "
            "array_to_string(COALESCE(node_labels, ARRAY[node_type]), ','), properties");
        plan = kept_text_plan(sql.data, 4, types);
        ret = plan != NULL
            ? SPI_execute_plan(plan, args, NULL, false, 0)
            : SPI_execute_with_args(sql.data, 4, types, args, NULL, false, 0);
        pfree(sql.data);
        if (ret != SPI_OK_UPDATE_RETURNING)
            ereport(ERROR,
                    (errcode(ERRCODE_INTERNAL_ERROR),
                     errmsg("SET batched UPDATE failed (SPI=%d)", ret)));
        for (r = 0; r < SPI_processed; r++)
        {
            bool        isnull;
            int64       id = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[r],
                                                         SPI_tuptable->tupdesc, 1, &isnull));
            SetRowSlot *s = hash_search(byid, &id, HASH_FIND, NULL);

            if (s != NULL)
                s->ret = (int) r;
            cypher_scope_written_node(ctx, id);
        }
    }

    /* Each row as its own UPDATE would have left it. */
    for (i = 0; i < n; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];
        CypherExecRow new_row;
        SetRowSlot *s;
        char       *labels;
        Datum       props;
        bool        props_null;
        Datum       rebuilt;
        Jsonb      *jb;
        Jsonb      *copy;

        if (!row_set[i] ||
            (s = hash_search(byid, &row_id[i], HASH_FIND, NULL)) == NULL || s->ret < 0)
        {
            cypher_rs_add_row(rs, row);
            continue;
        }
        if (versioned)
        {
            labels = vlabels[s->ret];
            props = JsonbPGetDatum(vprops[s->ret]);
            props_null = false;
        }
        else
        {
            labels = SPI_getvalue(SPI_tuptable->vals[s->ret], SPI_tuptable->tupdesc, 2);
            props = SPI_getbinval(SPI_tuptable->vals[s->ret], SPI_tuptable->tupdesc, 3,
                                  &props_null);
        }
        if (s->rows > 1 && s->last != i)
        {
            /* An earlier row of a node written again: k at this row's value. */
            Datum       base = props_null ? DirectFunctionCall1(jsonb_in, CStringGetDatum("{}"))
                : props;

            if (DatumGetPointer(row_val[i]) == NULL)
                props = DirectFunctionCall2(jsonb_delete, base, CStringGetTextDatum(key));
            else
            {
                /* The key's path from the key itself: args[] is filled only
                 * where the UPDATE ran, not for versions. */
                Datum       keytext = CStringGetTextDatum(key);
                Datum       path = PointerGetDatum(construct_array_builtin(&keytext, 1, TEXTOID));

                props = DirectFunctionCall4(jsonb_set, base, path, row_val[i],
                                            BoolGetDatum(true));
            }
            props_null = false;
        }
        row_writes[i] = true;
        new_row = cypher_row_copy(row);
        rebuilt = cypher_build_node_jsonb(row_id[i], labels ? labels : "", props, props_null);
        jb = DatumGetJsonbP(rebuilt);
        copy = (Jsonb *) palloc(VARSIZE(jb));
        memcpy(copy, jb, VARSIZE(jb));
        new_row.values[var_slot] = JsonbPGetDatum(copy);
        new_row.nulls[var_slot] = false;
        cypher_written_publish(ctx, new_row.values[var_slot]);
        cypher_rs_add_row(rs, &new_row);
    }
    if (nid > 0 && !versioned)
        SPI_freetuptable(SPI_tuptable);
    ctx->counters.properties_set +=
        set_rows_count(row_id, row_writes, row_null, n, any_null ? &holders : NULL);
    hash_destroy(byid);
    return true;
}

/*
 * UNWIND $rows AS r MERGE (n:L {k: r.k}) SET n.p = r.p as passes over the
 * batch, not a row at a time: the rows read, the MERGE's pattern locks
 * taken for the batch, every key looked up under one snapshot in the keys a
 * uniqueness constraint on L.k keeps (pdb_graph_constraints_key_nodes), and
 * the nodes written as store versions (set_rows_versions) with the SET's
 * gates, its per-node checks and its locks.  Only where every row's key
 * names exactly one node: a key no node holds (the row would create), a
 * lookup that cannot answer, more than one node, or a node that is not
 * what the lookup named once it is locked and read, and nothing is
 * written -- the statement runs a row at a time, as without the operator,
 * and takes again the locks taken here.
 *
 * The answer is the per-row path's: each node is written once, with the
 * value of the last row that names it, and every row counts one property
 * set.  The shape: the SET is the statement's last clause (nothing reads
 * the node after it), one SET item, the MERGE one label and one key and
 * nothing else, the UNWIND a parameter or a literal list, the key and the
 * value each a property of the UNWIND's variable -- so evaluating them has
 * no effect a second evaluation would repeat.  plexaridb.merge_batch_operator
 * off runs a row at a time.
 */
static void merge_node_desc(CypherPlanMergeNode *mn, CypherExecContext *ctx, Datum props,
                            CypherMergeLockDesc *d);

static int64 merge_batch_operator_runs = 0;

int64
cypher_merge_batch_operator_count(void)
{
    return merge_batch_operator_runs;
}

/* A literal or parameter, lists and maps of them: nothing evaluating it
 * could change. */
static bool
merge_batch_inert(const CypherAstNode *e)
{
    int         i;

    check_stack_depth();

    if (e == NULL)
        return false;
    switch (e->tag)
    {
        case CYP_AST_LITERAL_INT:
        case CYP_AST_LITERAL_FLOAT:
        case CYP_AST_LITERAL_STRING:
        case CYP_AST_LITERAL_BOOL:
        case CYP_AST_LITERAL_NULL:
        case CYP_AST_PARAM:
            return true;
        case CYP_AST_LITERAL_LIST:
            {
                const CypherAstList *l = &((const CypherAstLiteralList *) e)->elements;

                for (i = 0; i < l->count; i++)
                    if (!merge_batch_inert(l->items[i]))
                        return false;
                return true;
            }
        case CYP_AST_LITERAL_MAP:
            {
                const CypherAstList *l = &((const CypherAstLiteralMap *) e)->entries;

                for (i = 0; i < l->count; i++)
                {
                    const CypherAstMapEntry *me = (const CypherAstMapEntry *) l->items[i];

                    if (me->base.tag != CYP_AST_MAP_ENTRY || me->is_spread ||
                        !merge_batch_inert(me->value))
                        return false;
                }
                return true;
            }
        default:
            return false;
    }
}

/* v.prop for the variable named: the property's name, else NULL. */
static const char *
merge_batch_row_prop(const CypherAstNode *e, const char *var)
{
    const CypherAstPropAccess *pa = (const CypherAstPropAccess *) e;

    if (e == NULL || e->tag != CYP_AST_PROP_ACCESS || pa->prop_name == NULL ||
        pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT ||
        strcmp(((const CypherAstIdent *) pa->expr)->name, var) != 0)
        return NULL;
    return pa->prop_name;
}

/* Is the SET the statement's last clause: the root, or under a result
 * production that projects nothing (no RETURN)? */
static bool
merge_batch_is_last(const CypherPlanSetProp *sp)
{
    const CypherPlanNode *root = cypher_exec_running_plan();

    if (root == (const CypherPlanNode *) sp)
        return true;
    return root != NULL && root->tag == CYP_PLAN_PRODUCE_RESULTS &&
        root->child == (const CypherPlanNode *) sp &&
        ((const CypherPlanProduceResults *) root)->column_count == 0 &&
        !((const CypherPlanProduceResults *) root)->finish;
}

typedef struct MergeBatchKey
{
    char       *canon;          /* "s" or "i", then the value's text */
    int         row;
} MergeBatchKey;

static int
merge_batch_key_cmp(const void *a, const void *b)
{
    int         c = strcmp(((const MergeBatchKey *) a)->canon,
                           ((const MergeBatchKey *) b)->canon);

    if (c != 0)
        return c;
    return ((const MergeBatchKey *) a)->row - ((const MergeBatchKey *) b)->row;
}

/* A value the per-row path folds into a create (merge_fold_props): a
 * non-null string, number or boolean. */
static bool
merge_batch_foldable(Datum v)
{
    Jsonb      *jb;
    JsonbValue  sv;

    if (DatumGetPointer(v) == NULL)
        return false;
    jb = DatumGetJsonbP(v);
    return JB_ROOT_IS_SCALAR(jb) && JsonbExtractScalar(&jb->root, &sv) &&
        (sv.type == jbvString || sv.type == jbvNumeric || sv.type == jbvBool);
}

/*
 * The operator's creates: for absent key j, a node {mkey: the key, key:
 * cvals[j]} of the MERGE's labels, the key's value from its first row
 * (absent_row[j]), written as the deferred creates write theirs
 * (merge_defer_flush): ids drawn in row order, a statement of many rows,
 * one a row if it met an id another transaction was inserting.  Counted as
 * the per-row path counts its creates.
 */
static void
merge_batch_create(CypherPlanMergeNode *mn, CypherExecContext *ctx, const char *mkey,
                   const char *key, const Datum *row_key, const int *absent_row,
                   const Datum *cvals, int nabsent)
{
    int64      *ids = palloc_extended(sizeof(int64) * nabsent, MCXT_ALLOC_HUGE);
    Datum      *props = palloc_extended(sizeof(Datum) * nabsent, MCXT_ALLOC_HUGE);
    bool       *props_null = palloc_extended(sizeof(bool) * nabsent,
                                             MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    Datum      *stored = palloc_extended(sizeof(Datum) * nabsent,
                                         MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    Datum      *ld = palloc(sizeof(Datum) * mn->label_count);
    Datum       labels;
    int         pattern_props = 0;
    int         j, lo, m;

    for (j = 0; j < mn->label_count; j++)
        ld[j] = CStringGetTextDatum(mn->labels[j]);
    labels = PointerGetDatum(construct_array_builtin(ld, mn->label_count, TEXTOID));
    for (j = 0; j < nabsent; j++)
    {
        JsonbParseState *st = NULL;
        JsonbValue  mk;
        JsonbValue  mv;
        JsonbValue  sk;
        JsonbValue  v;

        CHECK_FOR_INTERRUPTS();
        mk.type = jbvString;
        mk.val.string.val = unconstify(char *, mkey);
        mk.val.string.len = (int) strlen(mkey);
        if (!JsonbExtractScalar(&DatumGetJsonbP(row_key[absent_row[j]])->root, &mv))
            elog(ERROR, "a batch MERGE's key is not a scalar");
        if (j == 0)
        {
            Jsonb      *pattern;

            /* As the per-row path checks the pattern it creates from. */
            (void) pushJsonbValue(&st, WJB_BEGIN_OBJECT, NULL);
            (void) pushJsonbValue(&st, WJB_KEY, &mk);
            (void) pushJsonbValue(&st, WJB_VALUE, &mv);
            pattern = JsonbValueToJsonb(pushJsonbValue(&st, WJB_END_OBJECT, NULL));
            pdb_reject_engine_keys(JsonbPGetDatum(pattern), "MERGE");
            write_props_check(JsonbPGetDatum(pattern), "MERGE");
            pattern_props = created_property_count(JsonbPGetDatum(pattern));
            st = NULL;
        }
        /* One object of the two keys, which differ (the operator's shape):
         * the pattern's map with the SET applied, as the concatenation built. */
        sk.type = jbvString;
        sk.val.string.val = unconstify(char *, key);
        sk.val.string.len = (int) strlen(key);
        if (!JsonbExtractScalar(&DatumGetJsonbP(cvals[j])->root, &v))
            elog(ERROR, "a batch MERGE's folded value is not a scalar");
        (void) pushJsonbValue(&st, WJB_BEGIN_OBJECT, NULL);
        (void) pushJsonbValue(&st, WJB_KEY, &mk);
        (void) pushJsonbValue(&st, WJB_VALUE, &mv);
        (void) pushJsonbValue(&st, WJB_KEY, &sk);
        (void) pushJsonbValue(&st, WJB_VALUE, &v);
        props[j] = JsonbPGetDatum(JsonbValueToJsonb(pushJsonbValue(&st, WJB_END_OBJECT, NULL)));
    }
    for (lo = 0; lo < nabsent; lo += m)
    {
        m = create_batch_chunk(props, props_null, lo, nabsent, CREATE_NODE_BATCH_ROWS);
        pdb_tam_next_node_ids(ids + lo, m);
        if (create_node_batch_insert(ids + lo, props + lo, props_null + lo, m,
                                     mn->labels[0], ctx->graph_id, labels, NULL))
            continue;
        for (j = lo; j < lo + m; j++)
        {
            char       *text = DatumGetCString(DirectFunctionCall1(jsonb_out, props[j]));

            CHECK_FOR_INTERRUPTS();
            ids[j] = create_node_insert_row(mn->labels[0], text, ctx->graph_id, labels,
                                            &stored[j]);
            pfree(text);
        }
    }
    for (j = 0; j < nabsent; j++)
    {
        ctx->counters.nodes_created++;
        ctx->counters.properties_set += pattern_props;
        ctx->counters.labels_added += created_label_count(mn->labels, mn->label_count);
        cypher_scope_written_node(ctx, ids[j]);
    }
    pfree(ids);
    pfree(props);
    pfree(props_null);
    pfree(stored);
}

static CypherResultSet *
merge_batch_operator(CypherPlanSetProp *sp, CypherExecContext *ctx)
{
    CypherPlanMergeNode *mn;
    CypherPlanUnwind *uw;
    const CypherAstLiteralMap *pm;
    const CypherAstMapEntry *pe;
    const CypherAstPropAccess *pa;
    const char *label;
    const char *mkey;
    const char *key;
    CypherResultSet *child_rs;
    MergeBatchKey *keys;
    Datum      *row_key;
    int64      *row_id;
    const char **row_canon;
    int64      *ids;
    Datum      *vals;
    Datum      *expect;
    int         n;
    int         nid = 0;
    int         i;
    int         j;
    SetVersionsMatch match;
    CypherMergeLockDesc *descs;
    Jsonb     **vprops = NULL;
    char      **vlabels = NULL;
    int64       set_count = 0;
    int         nabsent = 0;
    int        *absent_row = NULL;
    Datum      *cvals = NULL;

    /* The shape, from the plan alone. */
    if (!plexaridb_merge_batch_operator ||
        !merge_batch_is_last(sp) ||
        ctx->merge_fold_top != NULL || ctx->merge_folded_rows != NULL ||
        sp->is_merge || sp->target == NULL || sp->target->ast_expr == NULL ||
        sp->target->ast_expr->tag != CYP_AST_PROP_ACCESS ||
        sp->value == NULL || sp->value->ast_expr == NULL ||
        sp->base.child == NULL || sp->base.child->tag != CYP_PLAN_MERGE_NODE)
        return NULL;
    mn = merge_batch_fold_chain(sp);
    if (mn == NULL || (CypherPlanNode *) mn != sp->base.child ||
        mn->label_count != 1 || mn->on_match_count != 0 || mn->path_slot >= 0 ||
        mn->base.child == NULL || mn->base.child->tag != CYP_PLAN_UNWIND ||
        mn->properties == NULL || mn->properties->tag != CYP_AST_LITERAL_MAP)
        return NULL;
    uw = (CypherPlanUnwind *) mn->base.child;
    if (uw->base.child != NULL || uw->alias == NULL || uw->list_expr == NULL ||
        !merge_batch_inert(uw->list_expr->ast_expr))
        return NULL;
    pm = (const CypherAstLiteralMap *) mn->properties;
    if (pm->entries.count != 1)
        return NULL;
    pe = (const CypherAstMapEntry *) pm->entries.items[0];
    if (pe->base.tag != CYP_AST_MAP_ENTRY || pe->is_spread || pe->key == NULL ||
        merge_batch_row_prop(pe->value, uw->alias) == NULL ||
        merge_batch_row_prop(sp->value->ast_expr, uw->alias) == NULL)
        return NULL;
    pa = (const CypherAstPropAccess *) sp->target->ast_expr;
    label = mn->labels[0];
    mkey = pe->key;
    key = pa->prop_name;
    if (label == NULL || key == NULL || strcmp(key, mkey) == 0)
        return NULL;

    /* The session's conditions the lookup and the versions share. */
    if (pdb_ctx_graph(ctx) != 1 || !pdb_ctx_default_graph(ctx) ||
        pdb_external_graph(ctx->graph_id) || cypher_exec_scope_active(ctx) ||
        pdb_session_restricted() || pdb_row_security_restricts() ||
        pdb_tenant_active() || pdb_user_active() ||
        XactReadOnly || IsInParallelMode() || RecoveryInProgress() ||
        create_table_runs_user_trigger("pdb_nodes"))
        return NULL;

    /* Pass 1: the rows, each key a string or an exact integer. */
    child_rs = cypher_exec_plan(mn->base.child, ctx);
    if (child_rs == NULL || (n = child_rs->row_count) < 2)
        return NULL;
    keys = palloc_extended(sizeof(MergeBatchKey) * n, MCXT_ALLOC_HUGE);
    row_key = palloc_extended(sizeof(Datum) * n, MCXT_ALLOC_HUGE);
    descs = palloc_extended(sizeof(CypherMergeLockDesc) * n, MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
    {
        Datum       v;
        Jsonb      *jb;
        JsonbValue  sv;

        CHECK_FOR_INTERRUPTS();
        v = cypher_eval_expr(pe->value, &child_rs->rows[i], ctx);
        if (DatumGetPointer(v) == NULL)
            return NULL;
        jb = DatumGetJsonbP(v);
        if (!JB_ROOT_IS_SCALAR(jb) || !JsonbExtractScalar(&jb->root, &sv))
            return NULL;
        if (sv.type == jbvString)
        {
            if (memchr(sv.val.string.val, '\0', sv.val.string.len) != NULL)
                return NULL;
            keys[i].canon = psprintf("s%.*s", sv.val.string.len, sv.val.string.val);
        }
        else if (sv.type == jbvNumeric)
        {
            int64       iv;

            /* by value: 7 and 7.0 are one key */
            if (!cypher_numeric_exact_int64(sv.val.numeric, &iv))
                return NULL;
            keys[i].canon = psprintf("i" INT64_FORMAT, iv);
        }
        else
            return NULL;
        keys[i].row = i;
        row_key[i] = v;

        /* The pattern {mkey: v}, as the MERGE evaluates its map: its lock. */
        {
            JsonbParseState *st = NULL;
            JsonbValue  kv;

            (void) pushJsonbValue(&st, WJB_BEGIN_OBJECT, NULL);
            kv.type = jbvString;
            kv.val.string.val = unconstify(char *, mkey);
            kv.val.string.len = (int) strlen(mkey);
            (void) pushJsonbValue(&st, WJB_KEY, &kv);
            (void) pushJsonbValue(&st, WJB_VALUE, &sv);
            merge_node_desc(mn, ctx,
                            JsonbPGetDatum(JsonbValueToJsonb(pushJsonbValue(&st, WJB_END_OBJECT,
                                                                            NULL))),
                            &descs[i]);
        }
    }

    /* The MERGE's pattern locks for the batch, in its sorted order
     * (merge_lock_rows' order: cypher_merge_lock_all sorts them). */
    cypher_merge_lock_all(descs, n);

    /* Pass 2: each distinct key looked up once, under one snapshot taken
     * after the locks, the statement's own writes in it. */
    qsort(keys, n, sizeof(MergeBatchKey), merge_batch_key_cmp);
    row_id = palloc_extended(sizeof(int64) * n, MCXT_ALLOC_HUGE);
    row_canon = palloc_extended(sizeof(char *) * n, MCXT_ALLOC_HUGE);
    {
        int         nk = 0;
        int        *first = palloc_extended(sizeof(int) * n, MCXT_ALLOC_HUGE);
        bool       *k_str = palloc_extended(sizeof(bool) * n, MCXT_ALLOC_HUGE);
        const char **k_sval = palloc_extended(sizeof(char *) * n, MCXT_ALLOC_HUGE);
        int64      *k_ival = palloc_extended(sizeof(int64) * n, MCXT_ALLOC_HUGE);
        int64      *k_node = palloc_extended(sizeof(int64) * n, MCXT_ALLOC_HUGE);
        bool        answered;

        /* The distinct keys, in their sorted order. */
        for (i = 0; i < n; i++)
        {
            const char *canon = keys[i].canon;

            if (i > 0 && strcmp(keys[i - 1].canon, canon) == 0)
                continue;
            first[nk] = i;
            k_str[nk] = canon[0] == 's';
            k_sval[nk] = k_str[nk] ? canon + 1 : NULL;
            k_ival[nk] = k_str[nk] ? 0 : (int64) strtoll(canon + 1, NULL, 10);
            nk++;
        }
        CommandCounterIncrement();
        PushActiveSnapshot(GetTransactionSnapshot());
        answered = pdb_graph_constraints_key_nodes_each(1, label, mkey, nk, k_str, k_sval,
                                                        k_ival, k_node);
        PopActiveSnapshot();
        if (!answered)
            return NULL;
        absent_row = palloc_extended(sizeof(int) * nk, MCXT_ALLOC_HUGE);
        for (j = 0; j < nk; j++)
        {
            int         end = j + 1 < nk ? first[j + 1] : n;

            if (k_node[j] < 0)
                return NULL;    /* more than one node holds the key */
            if (k_node[j] == 0)
            {
                /* No node holds it: one is created, an id in its stead
                 * until then.  Its first row, as the per-row path's. */
                absent_row[nabsent] = keys[first[j]].row;
                k_node[j] = -(int64) (++nabsent);
            }
            for (i = first[j]; i < end; i++)
            {
                row_id[keys[i].row] = k_node[j];
                row_canon[keys[i].row] = keys[first[j]].canon;
            }
        }
    }

    /* A key no node holds is created as the deferred creates create it:
     * their gates, decided before anything is written. */
    if (nabsent > 0)
    {
        bool        calls = false;

        if (!plexaridb_merge_node_batch || mn->on_create_count != 0 ||
            !create_props_value_only(mn->properties, &calls) ||
            (calls && create_udf_shadows()) || create_hook_enabled(true))
            return NULL;
    }

    {
        HTAB       *byid;
        HASHCTL     hctl;
        Datum      *row_val = palloc_extended(sizeof(Datum) * n, MCXT_ALLOC_HUGE);

        /* Pass 3: the values, checked in row order as the SET checks them. */
        reject_engine_target_key(key, "SET");
        for (i = 0; i < n; i++)
        {
            CHECK_FOR_INTERRUPTS();
            row_val[i] = cypher_eval_expr(sp->value->ast_expr, &child_rs->rows[i], ctx);
            write_prop_value_check(row_val[i], "SET", key, true);
            if (prop_value_is_null(row_val[i]))
                row_val[i] = (Datum) 0;
            /* A row of a created node: a value the per-row path folds
             * into the create (merge_fold_props), or the batch declines. */
            if (row_id[i] < 0 && !merge_batch_foldable(row_val[i]))
                return NULL;
        }

        /* One element per node, its last row's value. */
        memset(&hctl, 0, sizeof(hctl));
        hctl.keysize = sizeof(int64);
        hctl.entrysize = sizeof(SetRowSlot);
        hctl.hcxt = CurrentMemoryContext;
        byid = hash_create("UNWIND MERGE SET rows by node", Max(n, 16), &hctl,
                           HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        for (i = 0; i < n; i++)
        {
            bool        f;
            SetRowSlot *e = hash_search(byid, &row_id[i], HASH_ENTER, &f);

            if (!f)
            {
                nid++;
                e->rows = i;    /* its first row */
            }
            else if (strcmp(row_canon[e->rows], row_canon[i]) != 0)
            {
                /* Two keys naming one node: not a lookup this batch trusts. */
                hash_destroy(byid);
                return NULL;
            }
            e->last = i;
        }
        nid -= nabsent;
        ids = palloc_extended(sizeof(int64) * Max(nid, 1), MCXT_ALLOC_HUGE);
        vals = palloc_extended(sizeof(Datum) * Max(nid, 1), MCXT_ALLOC_HUGE);
        expect = palloc_extended(sizeof(Datum) * Max(nid, 1), MCXT_ALLOC_HUGE);
        if (nabsent > 0)
            cvals = palloc_extended(sizeof(Datum) * nabsent, MCXT_ALLOC_HUGE);
        j = 0;
        for (i = 0; i < n; i++)
        {
            SetRowSlot *e = hash_search(byid, &row_id[i], HASH_FIND, NULL);

            if (e->last != i)
                continue;
            if (row_id[i] < 0)
            {
                cvals[-row_id[i] - 1] = row_val[i];     /* its last row's */
                continue;
            }
            ids[j] = row_id[i];
            vals[j] = row_val[i];
            expect[j] = row_key[i];
            j++;
        }
        hash_destroy(byid);

        /* The SET's count, each row as Neo4j counts it (set_rows_count),
         * whether the key was there read before anything is written.  A
         * node this batch creates starts without it. */
        {
            bool       *writes = palloc_extended(sizeof(bool) * n, MCXT_ALLOC_HUGE);
            bool       *null_vals = palloc_extended(sizeof(bool) * n, MCXT_ALLOC_HUGE);
            bool        any_null = false;
            KeyHolders  holders = {NULL, 0};

            for (i = 0; i < n; i++)
            {
                writes[i] = true;
                null_vals[i] = DatumGetPointer(row_val[i]) == NULL;
                any_null |= null_vals[i];
            }
            if (any_null)
                holders = key_holders(false, ids, nid, key);
            set_count = set_rows_count(row_id, writes, null_vals, n,
                                       any_null ? &holders : NULL);
            pfree(writes);
            pfree(null_vals);
        }
    }

    /* The create branch's checks, before anything is written: the label's
     * privilege, and each created pattern's lock re-taken and its creation
     * noted (cypher_merge_creating). */
    if (nabsent > 0)
    {
        mutate_require_labels(ctx, mn->labels, mn->label_count, "MERGE");
        for (j = 0; j < nabsent; j++)
            cypher_merge_creating(&descs[absent_row[j]]);
    }

    /* Pass 4: the versions, each node first proved the one its key named;
     * nothing is written when they decline. */
    match.label = label;
    match.key = mkey;
    match.expect = expect;
    if (nid > 0 && !set_rows_versions(key, ids, vals, nid, &match, &vprops, &vlabels))
        return NULL;
    for (i = 0; i < nid; i++)
        cypher_scope_written_node(ctx, ids[i]);

    /* Pass 5: the absent keys' nodes, the pattern with the SET's value. */
    if (nabsent > 0)
        merge_batch_create(mn, ctx, mkey, key, row_key, absent_row, cvals, nabsent);
    ctx->counters.properties_set += set_count;
    merge_batch_operator_runs++;
    return child_rs;
}

CypherResultSet *
exec_set_property(CypherPlanSetProp *sp, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    bool        fold_top = false;

    if ((rs = merge_batch_operator(sp, ctx)) != NULL)
        return rs;

    /* The outermost SET of a chain over a node MERGE offers its items to
     * the MERGE's create (merge_fold_chain). */
    if (plexaridb_merge_set_on_create && ctx->merge_fold_top == NULL &&
        (merge_fold_chain(sp) != NULL || merge_batch_fold_chain(sp) != NULL))
    {
        ctx->merge_fold_top = sp;
        ctx->merge_folded_node = 0;
        fold_top = true;
    }
    child_rs = cypher_exec_plan(sp->base.child, ctx);
    if (fold_top)
        ctx->merge_fold_top = NULL;
    if (child_rs == NULL)
    {
        if (fold_top)
        {
            ctx->merge_folded_node = 0;
            ctx->merge_folded_rows = NULL;
            ctx->merge_folded_nrows = 0;
        }
        return NULL;
    }

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);

    /* The MERGE below created its node with this item already written:
     * counted as its UPDATE would count it, the row passed on as the
     * insert left it. */
    if (ctx->merge_folded_node != 0 && child_rs->row_count == 1)
    {
        const char *var;
        const char *key;
        CypherExecRow *r = &child_rs->rows[0];
        int         slot;
        int64       id;

        if (merge_fold_item(sp, &var, &key) &&
            (slot = cypher_var_table_lookup(ctx->vars, var)) >= 0 &&
            cypher_row_binding(r, slot, true) == CYPHER_BINDING_VALUE &&
            write_node_id(r->values[slot], &id) && id == ctx->merge_folded_node)
        {
            CypherExecRow new_row = cypher_row_copy(r);

            /* A null value created the node without the key: nothing was
             * removed, so nothing counts (set_rows_count). */
            if (DatumGetPointer(cypher_jsonb_get_field(new_row.values[slot], key)) != NULL)
                ctx->counters.properties_set++;
            cypher_written_publish(ctx, new_row.values[slot]);
            cypher_rs_add_row(rs, &new_row);
            if (fold_top)
                ctx->merge_folded_node = 0;
            return rs;
        }
    }
    if (fold_top)
        ctx->merge_folded_node = 0;

    /* The MERGE batch below wrote this item into the rows it created. */
    if (ctx->merge_folded_rows != NULL)
    {
        if (ctx->merge_folded_nrows != child_rs->row_count)
            elog(ERROR, "SET over a folded MERGE batch: %d rows, %d marked",
                 child_rs->row_count, ctx->merge_folded_nrows);
        rs = set_rows_folded(sp, ctx, child_rs, rs);
        if (fold_top)
        {
            ctx->merge_folded_rows = NULL;
            ctx->merge_folded_nrows = 0;
        }
        return rs;
    }
    return exec_set_property_rows(sp, ctx, child_rs, rs);
}

static CypherResultSet *
exec_set_property_rows(CypherPlanSetProp *sp, CypherExecContext *ctx,
                       CypherResultSet *child_rs, CypherResultSet *rs)
{
    int         i;

    /* -------------------------------------------------------------------
     * Fast-path: batched UPDATE for SET <var>.<prop> = <constant-expr>
     *
     * Eligibility: target is a single-level n.prop (not n.a.b, not n[i],
     * not full-map SET n = {...}); not the += merge form; value AST is
     * row-independent (contains no IDENT refs); all child rows are the
     * same kind (all nodes or all edges) bound to the same var slot;
     * no row is in the deleted set.
     *
     * Falls through to the per-row loop below when any of the above
     * conditions don't hold (subscripts, dynamic paths, multi-level
     * access, row-dependent values, mixed entity kinds).
     *
     * The per-row path pays trigger and executor setup on every row; this
     * path collapses it to one UPDATE...WHERE id = ANY($ids), paying that
     * setup once.
     * ------------------------------------------------------------------- */
    if (!sp->is_merge && child_rs->row_count > 0 &&
        !pdb_external_graph(ctx->graph_id) &&
        sp->target != NULL && sp->target->ast_expr != NULL &&
        sp->target->ast_expr->tag == CYP_AST_PROP_ACCESS &&
        sp->value != NULL && sp->value->ast_expr != NULL &&
        expr_is_row_independent(sp->value->ast_expr))
    {
        CypherAstPropAccess *pa = (CypherAstPropAccess *) sp->target->ast_expr;
        if (pa->prop_name != NULL)
            pdb_reject_engine_key(pa->prop_name, (int) strlen(pa->prop_name),
                                  "SET");
        if (pa->expr != NULL && pa->expr->tag == CYP_AST_IDENT)
        {
            CypherAstIdent *ident = (CypherAstIdent *) pa->expr;
            int fp_var_slot = cypher_var_table_lookup(ctx->vars, ident->name);
            if (fp_var_slot >= 0)
            {
                /* Scan rows: collect entity_ids, verify same kind, verify
                 * none are deleted.  If any check fails, fall through. */
                bool fp_ok = true;
                bool fp_is_edge_known = false;
                bool fp_is_edge = false;
                int  fp_n = 0;
                int64 *fp_ids = palloc(sizeof(int64) * child_rs->row_count);

                for (i = 0; i < child_rs->row_count; i++)
                {
                    CypherExecRow *r = &child_rs->rows[i];
                    Datum ent, id_d, etype_d;
                    int64 eid;
                    bool ie;
                    if (cypher_row_binding(r, fp_var_slot, true) != CYPHER_BINDING_VALUE)
                    { fp_ok = false; break; }
                    ent = r->values[fp_var_slot];
                    id_d = cypher_jsonb_get_field(ent, PDB_KEY_SYS_ID);
                    if (DatumGetPointer(id_d) == NULL)
                    { fp_ok = false; break; }
                    eid = cypher_jsonb_to_int64(id_d);
                    etype_d = cypher_jsonb_get_field(ent, PDB_KEY_SYS_TYPE);
                    ie = (DatumGetPointer(etype_d) != NULL);
                    if (!fp_is_edge_known)
                    {
                        fp_is_edge = ie;
                        fp_is_edge_known = true;
                    }
                    else if (ie != fp_is_edge)
                    { fp_ok = false; break; }
                    if (ie ? cypher_deleted_set_contains_edge(&ctx->deleted, eid)
                           : cypher_deleted_set_contains_node(&ctx->deleted, eid))
                    {
                        ereport(ERROR,
                                (errcode(ERRCODE_INTEGRITY_CONSTRAINT_VIOLATION),
                                 errmsg("cannot set properties on a deleted %s",
                                        ie ? "relationship" : "node")));
                    }
                    if (ie)
                        reject_mapped_edge_write(ctx, "set properties on");
                    else
                        reject_mapped_synced_write(eid, ctx, "set properties on");
                    fp_ids[fp_n++] = eid;
                }

                if (fp_ok && fp_n > 0)
                {
                    /* Evaluate value once.  Use child_rs->rows[0] as the
                     * row context (any row works since value is row-
                     * independent — verified above).  Validate the value
                     * shape once (array-of-maps rejection, label
                     * constraints for nodes). */
                    Datum fp_val = cypher_eval_expr(sp->value->ast_expr,
                                                     &child_rs->rows[0], ctx);
                    write_prop_value_check(fp_val, "SET", pa->prop_name, true);

                    /* Constraints and contracts are checked on the table
                     * (graph_constraints.c). */

                    /* Outside every scope and over a few ids, the ids, the
                     * key and the value are parameters of a kept plan
                     * (set_batch_run); otherwise literals, so the plan is
                     * made for the ids' real number. */
                    bool fp_kept = fp_n <= SET_KEPT_IDS_MAX &&
                        !cypher_exec_scope_active(ctx);
                    PropsWriteParams fp_params = {.first = 2};
                    char *fp_ids_sql;

                    StringInfoData set_expr;
                    initStringInfo(&set_expr);
                    props_write_expr(&set_expr, PROPS_SET_KEY, pa->prop_name,
                                     fp_val, fp_kept ? &fp_params : NULL);

                    if (fp_kept)
                        fp_ids_sql = pstrdup("$1");
                    else
                    {
                        /* The ids array literal '{id1,id2,...}'. */
                        StringInfoData ids;
                        initStringInfo(&ids);
                        appendStringInfoChar(&ids, '{');
                        for (i = 0; i < fp_n; i++)
                        {
                            if (i > 0)
                                appendStringInfoChar(&ids, ',');
                            appendStringInfo(&ids, "%ld", (long) fp_ids[i]);
                        }
                        appendStringInfoChar(&ids, '}');
                        fp_ids_sql = quote_literal_cstr(ids.data);
                        pfree(ids.data);
                    }

                    StringInfoData fp_sql;
                    initStringInfo(&fp_sql);
                    if (fp_is_edge)
                    {
                        appendStringInfo(&fp_sql,
                            "UPDATE pdb_edges SET properties = %s "
                            "WHERE edge_id = ANY(%s::bigint[])",
                            set_expr.data, fp_ids_sql);
                        cypher_scope_clause(&fp_sql, "pdb_edges", PDB_SCOPE_EDGE, ctx);
                        appendStringInfoString(&fp_sql,
                            " RETURNING edge_id, from_node, to_node, edge_type, properties");
                    }
                    else
                    {
                        appendStringInfo(&fp_sql,
                            "UPDATE pdb_nodes SET properties = %s "
                            "WHERE node_id = ANY(%s::bigint[])",
                            set_expr.data, fp_ids_sql);
                        cypher_scope_clause(&fp_sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
                        appendStringInfoString(&fp_sql,
                            " RETURNING node_id, "
                            "  array_to_string(COALESCE(node_labels, ARRAY[node_type]), ','), "
                            "  properties");
                    }
                    pfree(set_expr.data);
                    pfree(fp_ids_sql);

                    /* A null removes the key: count only where it was
                     * there, which is read before the write. */
                    bool fp_null = prop_value_is_null(fp_val);
                    KeyHolders fp_holders = {NULL, 0};
                    if (fp_null)
                        fp_holders = key_holders(fp_is_edge, fp_ids, fp_n,
                                                 pa->prop_name);
                    bool *fp_writes = palloc0(sizeof(bool) * Max(fp_n, 1));
                    bool *fp_nulls = palloc(sizeof(bool) * Max(fp_n, 1));
                    memset(fp_nulls, fp_null, sizeof(bool) * Max(fp_n, 1));

                    int fp_ret = fp_kept
                        ? set_batch_run(fp_sql.data, fp_ids, fp_n, &fp_params)
                        : SPI_execute(fp_sql.data, false, 0);
                    pfree(fp_sql.data);

                    if (fp_ret != SPI_OK_UPDATE_RETURNING)
                        ereport(ERROR,
                                (errcode(ERRCODE_INTERNAL_ERROR),
                                 errmsg("SET batched UPDATE failed (SPI=%d)", fp_ret)));

                    /* Copy the RETURNING rows into arrays by position:
                     * id, labels or edge fields, properties.  Each child
                     * row below finds its id by a linear search of these
                     * arrays, so the walk costs child rows times returned
                     * rows. */
                    uint64 fp_proc = SPI_processed;
                    Datum *fp_ret_props = palloc(sizeof(Datum) * fp_proc);
                    bool  *fp_ret_pnull = palloc(sizeof(bool)  * fp_proc);
                    int64 *fp_ret_ids   = palloc(sizeof(int64) * fp_proc);
                    char  **fp_ret_labels = NULL;
                    int64 *fp_ret_from = NULL;
                    int64 *fp_ret_to   = NULL;
                    char  **fp_ret_etype = NULL;
                    if (fp_is_edge)
                    {
                        fp_ret_from  = palloc(sizeof(int64) * fp_proc);
                        fp_ret_to    = palloc(sizeof(int64) * fp_proc);
                        fp_ret_etype = palloc(sizeof(char *) * fp_proc);
                    }
                    else
                    {
                        fp_ret_labels = palloc(sizeof(char *) * fp_proc);
                    }
                    for (uint64 rr = 0; rr < fp_proc; rr++)
                    {
                        bool nn;
                        fp_ret_ids[rr] = DatumGetInt64(SPI_getbinval(
                            SPI_tuptable->vals[rr], SPI_tuptable->tupdesc, 1, &nn));
                        if (fp_is_edge)
                        {
                            bool nf, nt;
                            fp_ret_from[rr] = DatumGetInt64(SPI_getbinval(
                                SPI_tuptable->vals[rr], SPI_tuptable->tupdesc, 2, &nf));
                            fp_ret_to[rr] = DatumGetInt64(SPI_getbinval(
                                SPI_tuptable->vals[rr], SPI_tuptable->tupdesc, 3, &nt));
                            fp_ret_etype[rr] = SPI_getvalue(
                                SPI_tuptable->vals[rr], SPI_tuptable->tupdesc, 4);
                            fp_ret_props[rr] = SPI_getbinval(
                                SPI_tuptable->vals[rr], SPI_tuptable->tupdesc, 5, &fp_ret_pnull[rr]);
                        }
                        else
                        {
                            fp_ret_labels[rr] = SPI_getvalue(
                                SPI_tuptable->vals[rr], SPI_tuptable->tupdesc, 2);
                            fp_ret_props[rr] = SPI_getbinval(
                                SPI_tuptable->vals[rr], SPI_tuptable->tupdesc, 3, &fp_ret_pnull[rr]);
                        }
                        /* Re-read at the clause's flush under a predicate. */
                        if (fp_is_edge)
                            cypher_scope_written_edge(ctx, fp_ret_ids[rr], false);
                        else
                            cypher_scope_written_node(ctx, fp_ret_ids[rr]);
                    }

                    /* Walk child rows and rebuild in-memory entity JSONB
                     * for any row whose id was in the RETURNING set.
                     * Rows whose graph_scope filter excluded them pass
                     * through unchanged. */
                    for (i = 0; i < child_rs->row_count; i++)
                    {
                        CypherExecRow *r = &child_rs->rows[i];
                        CypherExecRow new_row = cypher_row_copy(r);
                        int64 eid = fp_ids[i];
                        uint64 hit = (uint64) -1;
                        for (uint64 rr = 0; rr < fp_proc; rr++)
                        {
                            if (fp_ret_ids[rr] == eid)
                            { hit = rr; break; }
                        }
                        if (hit != (uint64) -1)
                        {
                            Datum rebuilt;
                            fp_writes[i] = true;
                            if (fp_is_edge)
                            {
                                rebuilt = cypher_build_edge_jsonb(
                                    eid, fp_ret_from[hit], fp_ret_to[hit],
                                    fp_ret_etype[hit] ? fp_ret_etype[hit] : "",
                                    fp_ret_props[hit], fp_ret_pnull[hit]);
                            }
                            else
                            {
                                rebuilt = cypher_build_node_jsonb(
                                    eid,
                                    fp_ret_labels[hit] ? fp_ret_labels[hit] : "",
                                    fp_ret_props[hit], fp_ret_pnull[hit]);
                            }
                            Jsonb *jb = DatumGetJsonbP(rebuilt);
                            Jsonb *copy = (Jsonb *) palloc(VARSIZE(jb));
                            memcpy(copy, jb, VARSIZE(jb));
                            new_row.values[fp_var_slot] = JsonbPGetDatum(copy);
                            cypher_written_publish(ctx, new_row.values[fp_var_slot]);
                            new_row.nulls[fp_var_slot] = false;
                        }
                        cypher_rs_add_row(rs, &new_row);
                    }
                    ctx->counters.properties_set +=
                        set_rows_count(fp_ids, fp_writes, fp_nulls, fp_n,
                                       fp_null ? &fp_holders : NULL);
                    pfree(fp_writes);
                    pfree(fp_nulls);

                    pfree(fp_ids);
                    pfree(fp_ret_ids);
                    pfree(fp_ret_props);
                    pfree(fp_ret_pnull);
                    if (fp_is_edge)
                    {
                        pfree(fp_ret_from);
                        pfree(fp_ret_to);
                        pfree(fp_ret_etype);
                    }
                    else
                    {
                        pfree(fp_ret_labels);
                    }
                    return rs;
                }
                /* fall through to per-row path */
                pfree(fp_ids);
            }
        }
    }

    if (set_rows_batch(sp, ctx, child_rs, rs))
        return rs;

    for (i = 0; i < child_rs->row_count; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];
        CypherAstNode *target_ast = sp->target->ast_expr;
        const char *var_name;
        const char *prop_name;
        const char *outer_path_parts[WRITE_PATH_MAX];
        int outer_path_depth = 0;
        int var_slot;
        Datum val;
        bool null_noop;
        Datum entity;
        Datum etype_datum;
        int64 entity_id;
        bool is_edge;
        StringInfoData sql;
        int ret;

        CHECK_FOR_INTERRUPTS();

        /* The row as the statement's earlier writes left it: a write
         * over one entity in several rows reads what the earlier rows
         * wrote (cypher_row_refresh_written). */
        (void) cypher_row_refresh_written(ctx, row);

        /* Handle SET n += {map} — property merge */
        if (sp->is_merge && target_ast != NULL && target_ast->tag == CYP_AST_IDENT)
        {
            CypherAstIdent *merge_ident = (CypherAstIdent *) target_ast;
            int merge_slot = cypher_var_table_lookup(ctx->vars, merge_ident->name);
            Datum merge_entity, merge_etype_datum, merge_val;
            int64 merge_entity_id;
            bool merge_is_edge;
            StringInfoData merge_sql;
            int merge_ret;
            int merge_written;
            bool merge_removal_col;

            if (!write_target(row, merge_slot, "SET n +=", merge_ident->name,
                              &merge_entity_id))
            {
                cypher_rs_add_row(rs, row);
                continue;
            }
            merge_entity = row->values[merge_slot];
            merge_etype_datum = cypher_jsonb_get_field(merge_entity, PDB_KEY_SYS_TYPE);
            merge_is_edge = (DatumGetPointer(merge_etype_datum) != NULL);

            if (merge_is_edge ? cypher_deleted_set_contains_edge(&ctx->deleted, merge_entity_id)
                              : cypher_deleted_set_contains_node(&ctx->deleted, merge_entity_id))
                ereport(ERROR,
                        (errcode(ERRCODE_INTEGRITY_CONSTRAINT_VIOLATION),
                         errmsg("cannot set properties on a deleted %s",
                                merge_is_edge ? "relationship" : "node")));

            if (merge_is_edge)
                reject_mapped_edge_write(ctx, "set properties on");
            else if (!pdb_external_graph(ctx->graph_id))
                reject_mapped_synced_write(merge_entity_id, ctx,
                                              "set properties on");

            merge_val = cypher_eval_expr(sp->value->ast_expr, row, ctx);
            if (set_rhs_is_entity_ref(sp->value->ast_expr, ctx))
                merge_val = strip_system_entity_fields(merge_val);
            write_props_map(merge_val, "SET n +=");
            pdb_reject_engine_keys(merge_val, "SET");
            write_props_check(merge_val, "SET n +=");
            if (!merge_is_edge &&
                topology_props_write(ctx, row, merge_slot, merge_entity_id,
                                     DatumGetJsonbP(merge_val), false, rs))
                continue;
            /* UPDATE: merge the map in (props_write_expr), with RETURNING
             * to avoid a separate SELECT for in-memory sync */
            initStringInfo(&merge_sql);
            /* Graph-scoped mutation: scope by junction (pdb_node_graphs /
             * pdb_edge_scope) rather than a per-row graph_id column.
             * Properties are graph-INDEPENDENT (a node has one set of
             * properties in every graph that holds it), so it
             * suffices to verify the row is visible in current_graph and
             * then UPDATE unconditionally on (node_id|edge_id). */
            if (merge_is_edge)
            {
                appendStringInfoString(&merge_sql,
                    "UPDATE pdb_edges SET properties = ");
                props_write_expr(&merge_sql, PROPS_MERGE, NULL, merge_val, NULL);
                appendStringInfo(&merge_sql, " WHERE edge_id = %ld ",
                                 (long) merge_entity_id);
                cypher_scope_clause(&merge_sql, "pdb_edges", PDB_SCOPE_EDGE, ctx);
                appendStringInfoString(&merge_sql,
                    " RETURNING from_node, to_node, edge_type, properties");
            }
            else
            {
                appendStringInfoString(&merge_sql,
                    "UPDATE pdb_nodes SET properties = ");
                props_write_expr(&merge_sql, PROPS_MERGE, NULL, merge_val, NULL);
                appendStringInfo(&merge_sql, " WHERE node_id = %ld ",
                                 (long) merge_entity_id);
                cypher_scope_clause(&merge_sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
                appendStringInfoString(&merge_sql,
                    " RETURNING array_to_string(COALESCE(node_labels, ARRAY[node_type]), ','), properties");
            }
            merge_written = set_map_count_returning(&merge_sql, merge_val, PROPS_MERGE,
                                                    merge_is_edge, merge_entity_id,
                                                    &merge_removal_col);
            merge_ret = SPI_execute(merge_sql.data, false, 0);
            pfree(merge_sql.data);
            if (merge_ret == SPI_OK_UPDATE_RETURNING && SPI_processed > 0)
            {
                ctx->counters.properties_set +=
                    merge_written + set_map_removed(merge_removal_col);
                if (merge_is_edge)
                    cypher_scope_written_edge(ctx, merge_entity_id, false);
                else
                    cypher_scope_written_node(ctx, merge_entity_id);
            }

            /* Rebuild in-memory entity from RETURNING data */
            {
                CypherExecRow new_row;

                new_row = cypher_row_copy(row);
                if (merge_ret == SPI_OK_UPDATE_RETURNING && SPI_processed > 0)
                {
                    bool props_null;

                    if (merge_is_edge)
                    {
                        bool fn_null, tn_null;
                        int64 ret_from = DatumGetInt64(SPI_getbinval(
                            SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
                            1, &fn_null));
                        int64 ret_to = DatumGetInt64(SPI_getbinval(
                            SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
                            2, &tn_null));
                        char *ret_type = SPI_getvalue(
                            SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 3);
                        Datum ret_props = SPI_getbinval(
                            SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
                            4, &props_null);

                        Datum rebuilt = cypher_build_edge_jsonb(merge_entity_id,
                            ret_from, ret_to, ret_type ? ret_type : "",
                            ret_props, props_null);
                        Jsonb *jb = DatumGetJsonbP(rebuilt);
                        Jsonb *copy = (Jsonb *) palloc(VARSIZE(jb));
                        memcpy(copy, jb, VARSIZE(jb));
                        new_row.values[merge_slot] = JsonbPGetDatum(copy);
                        cypher_written_publish(ctx, new_row.values[merge_slot]);
                        new_row.nulls[merge_slot] = false;
                    }
                    else
                    {
                        char *ret_labels = SPI_getvalue(
                            SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
                        Datum ret_props = SPI_getbinval(
                            SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
                            2, &props_null);

                        Datum rebuilt = cypher_build_node_jsonb(merge_entity_id,
                            ret_labels ? ret_labels : "",
                            ret_props, props_null);
                        Jsonb *jb = DatumGetJsonbP(rebuilt);
                        Jsonb *copy = (Jsonb *) palloc(VARSIZE(jb));
                        memcpy(copy, jb, VARSIZE(jb));
                        new_row.values[merge_slot] = JsonbPGetDatum(copy);
                        cypher_written_publish(ctx, new_row.values[merge_slot]);
                        new_row.nulls[merge_slot] = false;
                    }
                }
                cypher_rs_add_row(rs, &new_row);
            }
            /* The row is built from copies: the update's answer goes. */
            SPI_freetuptable(SPI_tuptable);
            continue;
        }

        /* Handle SET n = {map} — full property replacement */
        if (!sp->is_merge && target_ast != NULL && target_ast->tag == CYP_AST_IDENT)
        {
            CypherAstIdent *repl_ident = (CypherAstIdent *) target_ast;
            int repl_slot = cypher_var_table_lookup(ctx->vars, repl_ident->name);
            Datum repl_entity, repl_etype_datum, repl_val;
            int64 repl_entity_id;
            bool repl_is_edge;
            StringInfoData repl_sql;
            int repl_ret;
            int repl_written;
            bool repl_removal_col;

            if (!write_target(row, repl_slot, "SET n =", repl_ident->name,
                              &repl_entity_id))
            {
                cypher_rs_add_row(rs, row);
                continue;
            }
            repl_entity = row->values[repl_slot];
            repl_etype_datum = cypher_jsonb_get_field(repl_entity, PDB_KEY_SYS_TYPE);
            repl_is_edge = (DatumGetPointer(repl_etype_datum) != NULL);

            if (repl_is_edge ? cypher_deleted_set_contains_edge(&ctx->deleted, repl_entity_id)
                              : cypher_deleted_set_contains_node(&ctx->deleted, repl_entity_id))
                ereport(ERROR,
                        (errcode(ERRCODE_INTEGRITY_CONSTRAINT_VIOLATION),
                         errmsg("cannot set properties on a deleted %s",
                                repl_is_edge ? "relationship" : "node")));

            /* SET n = {map} takes this branch, not the fast path above:
             * the fast path requires pa->prop_name, and a whole-entity
             * replace has none.  It rewrites EVERY property at once, so
             * the synced-row guard must run here too. */
            if (repl_is_edge)
                reject_mapped_edge_write(ctx, "set properties on");
            else if (!pdb_external_graph(ctx->graph_id))
                reject_mapped_synced_write(repl_entity_id, ctx,
                                              "set properties on");

            repl_val = cypher_eval_expr(sp->value->ast_expr, row, ctx);
            if (set_rhs_is_entity_ref(sp->value->ast_expr, ctx))
                repl_val = strip_system_entity_fields(repl_val);
            write_props_map(repl_val, "SET n =");
            pdb_reject_engine_keys(repl_val, "SET");
            write_props_check(repl_val, "SET n =");
            if (!repl_is_edge &&
                topology_props_write(ctx, row, repl_slot, repl_entity_id,
                                     DatumGetJsonbP(repl_val), true, rs))
                continue;

            /* Constraints and contracts are checked on the table, for
             * every label (graph_constraints.c). */

            /* UPDATE: replace properties entirely (props_write_expr:
             * SET n = {k: null} stores no k).  Uses RETURNING to avoid a
             * separate SELECT. */
            initStringInfo(&repl_sql);
            if (repl_is_edge)
            {
                appendStringInfoString(&repl_sql,
                    "UPDATE pdb_edges SET properties = ");
                props_write_expr(&repl_sql, PROPS_REPLACE, NULL, repl_val, NULL);
                appendStringInfo(&repl_sql, " WHERE edge_id = %ld ",
                                 (long) repl_entity_id);
                cypher_scope_clause(&repl_sql, "pdb_edges", PDB_SCOPE_EDGE, ctx);
                appendStringInfoString(&repl_sql,
                    " RETURNING from_node, to_node, edge_type, properties");
            }
            else
            {
                appendStringInfoString(&repl_sql,
                    "UPDATE pdb_nodes SET properties = ");
                props_write_expr(&repl_sql, PROPS_REPLACE, NULL, repl_val, NULL);
                appendStringInfo(&repl_sql, " WHERE node_id = %ld ",
                                 (long) repl_entity_id);
                cypher_scope_clause(&repl_sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
                appendStringInfoString(&repl_sql,
                    " RETURNING array_to_string(COALESCE(node_labels, ARRAY[node_type]), ','), properties");
            }
            repl_written = set_map_count_returning(&repl_sql, repl_val, PROPS_REPLACE,
                                                   repl_is_edge, repl_entity_id,
                                                   &repl_removal_col);
            repl_ret = SPI_execute(repl_sql.data, false, 0);
            pfree(repl_sql.data);
            if (repl_ret == SPI_OK_UPDATE_RETURNING && SPI_processed > 0)
            {
                ctx->counters.properties_set +=
                    repl_written + set_map_removed(repl_removal_col);
                if (repl_is_edge)
                    cypher_scope_written_edge(ctx, repl_entity_id, false);
                else
                    cypher_scope_written_node(ctx, repl_entity_id);
            }

            /* Rebuild in-memory entity from RETURNING data */
            {
                CypherExecRow new_row;

                new_row = cypher_row_copy(row);
                if (repl_ret == SPI_OK_UPDATE_RETURNING && SPI_processed > 0)
                {
                    bool props_null;

                    if (repl_is_edge)
                    {
                        bool fn_null, tn_null;
                        int64 ret_from = DatumGetInt64(SPI_getbinval(
                            SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
                            1, &fn_null));
                        int64 ret_to = DatumGetInt64(SPI_getbinval(
                            SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
                            2, &tn_null));
                        char *ret_type = SPI_getvalue(
                            SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 3);
                        Datum ret_props = SPI_getbinval(
                            SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
                            4, &props_null);

                        Datum rebuilt = cypher_build_edge_jsonb(repl_entity_id,
                            ret_from, ret_to, ret_type ? ret_type : "",
                            ret_props, props_null);
                        Jsonb *jb = DatumGetJsonbP(rebuilt);
                        Jsonb *copy = (Jsonb *) palloc(VARSIZE(jb));
                        memcpy(copy, jb, VARSIZE(jb));
                        new_row.values[repl_slot] = JsonbPGetDatum(copy);
                        cypher_written_publish(ctx, new_row.values[repl_slot]);
                        new_row.nulls[repl_slot] = false;
                    }
                    else
                    {
                        char *ret_labels = SPI_getvalue(
                            SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
                        Datum ret_props = SPI_getbinval(
                            SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
                            2, &props_null);

                        Datum rebuilt = cypher_build_node_jsonb(repl_entity_id,
                            ret_labels ? ret_labels : "",
                            ret_props, props_null);
                        Jsonb *jb = DatumGetJsonbP(rebuilt);
                        Jsonb *copy = (Jsonb *) palloc(VARSIZE(jb));
                        memcpy(copy, jb, VARSIZE(jb));
                        new_row.values[repl_slot] = JsonbPGetDatum(copy);
                        cypher_written_publish(ctx, new_row.values[repl_slot]);
                        new_row.nulls[repl_slot] = false;
                    }
                }
                cypher_rs_add_row(rs, &new_row);
            }
            /* The row is built from copies: the update's answer goes. */
            SPI_freetuptable(SPI_tuptable);
            continue;
        }

        /* Target must be a property access or subscript chain:
         * n.prop, n.prop1.prop2, n.items[0], n.data[1].key, n[expr], etc. */
        if (target_ast == NULL ||
            (target_ast->tag != CYP_AST_PROP_ACCESS &&
             target_ast->tag != CYP_AST_SUBSCRIPT))
        {
            elog(NOTICE, "exec_set_property: skipping, tag not prop/subscript");
            cypher_rs_add_row(rs, row);
            continue;
        }

        /* The variable and key path: n.data.a gives n and [data, a],
         * n.prop gives [prop], n.data[0] gives [data, 0], n[k] gives
         * [k's value] (write_target_path). */
        outer_path_depth = write_target_path(target_ast, row, ctx, &var_name,
                                             outer_path_parts);
        if (outer_path_depth == 0)
        {
            cypher_rs_add_row(rs, row);
            continue;
        }
        prop_name = outer_path_parts[0];
        reject_engine_target_key(prop_name, "SET");
        var_slot = cypher_var_table_lookup(ctx->vars, var_name);

        if (!write_target(row, var_slot, "SET", var_name,
                          &entity_id))
        {
            cypher_rs_add_row(rs, row);
            continue;
        }
        entity = row->values[var_slot];

        /* Determine node vs edge early (needed for deleted check) */
        etype_datum = cypher_jsonb_get_field(entity, PDB_KEY_SYS_TYPE);
        is_edge = (DatumGetPointer(etype_datum) != NULL);

        /* Check if entity was deleted earlier in this statement */
        if (is_edge ? cypher_deleted_set_contains_edge(&ctx->deleted, entity_id)
                    : cypher_deleted_set_contains_node(&ctx->deleted, entity_id))
            ereport(ERROR,
                    (errcode(ERRCODE_INTEGRITY_CONSTRAINT_VIOLATION),
                     errmsg("cannot set properties on a deleted %s",
                            is_edge ? "relationship" : "node")));

        /* Evaluate new value */
        val = cypher_eval_expr(sp->value->ast_expr, row, ctx);

        /* A property value: no node, relationship or path in it, and no
         * list holding maps or lists (Set1 [10]) */
        write_prop_value_check(val, "SET", outer_path_depth > 0
                               ? outer_path_parts[0] : prop_name, true);
        if (!is_edge)
        {
            topology_refuse_path(ctx, outer_path_depth);
            if (outer_path_depth == 1 &&
                topology_props_write(ctx, row, var_slot, entity_id,
                                     topology_one_key(prop_name, val), false, rs))
                continue;
        }


        /* Constraints and contracts are checked on the table, for every
         * label (graph_constraints.c). */

        /* UPDATE the database with RETURNING to avoid a separate SELECT
         * for in-memory row sync.  One key: the shared write expression,
         * which removes the key when the value is null.  A deeper path:
         * the nested chain (nested_set_expr), which writes inside a
         * map-valued property, where a null is data. */
        {
            StringInfoData expr;

            initStringInfo(&expr);
            set_path_expr(&expr, outer_path_parts, outer_path_depth, val);

            initStringInfo(&sql);
            if (is_edge)
            {
                appendStringInfo(&sql,
                    "UPDATE pdb_edges SET properties = %s "
                    "WHERE edge_id = %ld ",
                    expr.data,
        (long) entity_id);
                cypher_scope_clause(&sql, "pdb_edges", PDB_SCOPE_EDGE, ctx);
                appendStringInfoString(&sql,
                    " RETURNING from_node, to_node, edge_type, properties");
            }
            else
            {
                appendStringInfo(&sql,
                    "UPDATE pdb_nodes SET properties = %s "
                    "WHERE node_id = %ld ",
                    expr.data,
        (long) entity_id);
                cypher_scope_clause(&sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
                appendStringInfoString(&sql,
                    " RETURNING array_to_string(COALESCE(node_labels, ARRAY[node_type]), ','), properties");
            }
            pfree(expr.data);
        }
        /* A null on a top-level key that removes nothing counts nothing;
         * deeper, a null is data and counts as a value. */
        null_noop = outer_path_depth == 1 && prop_value_is_null(val) &&
            set_null_removes_nothing(is_edge, entity_id, outer_path_parts[0]);
        ret = SPI_execute(sql.data, false, 0);
        pfree(sql.data);
        if (ret == SPI_OK_UPDATE_RETURNING && SPI_processed > 0)
        {
            if (!null_noop)
                ctx->counters.properties_set++;
            if (is_edge)
                cypher_scope_written_edge(ctx, entity_id, false);
            else
                cypher_scope_written_node(ctx, entity_id);
        }

        /* Rebuild in-memory entity from RETURNING data */
        {
            CypherExecRow new_row;

            new_row = cypher_row_copy(row);

            if (ret == SPI_OK_UPDATE_RETURNING && SPI_processed > 0)
            {
                bool props_null;

                if (is_edge)
                {
                    bool fn_null, tn_null;
                    int64 ret_from = DatumGetInt64(SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
                        1, &fn_null));
                    int64 ret_to = DatumGetInt64(SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
                        2, &tn_null));
                    char *ret_type = SPI_getvalue(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 3);
                    Datum ret_props = SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
                        4, &props_null);

                    Datum rebuilt = cypher_build_edge_jsonb(entity_id,
                        ret_from, ret_to, ret_type ? ret_type : "",
                        ret_props, props_null);
                    Jsonb *jb = DatumGetJsonbP(rebuilt);
                    Jsonb *copy = (Jsonb *) palloc(VARSIZE(jb));
                    memcpy(copy, jb, VARSIZE(jb));
                    new_row.values[var_slot] = JsonbPGetDatum(copy);
                    cypher_written_publish(ctx, new_row.values[var_slot]);
                    new_row.nulls[var_slot] = false;
                }
                else
                {
                    char *ret_labels = SPI_getvalue(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
                    Datum ret_props = SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
                        2, &props_null);

                    Datum rebuilt = cypher_build_node_jsonb(entity_id,
                        ret_labels ? ret_labels : "",
                        ret_props, props_null);
                    Jsonb *jb = DatumGetJsonbP(rebuilt);
                    Jsonb *copy = (Jsonb *) palloc(VARSIZE(jb));
                    memcpy(copy, jb, VARSIZE(jb));
                    new_row.values[var_slot] = JsonbPGetDatum(copy);
                    cypher_written_publish(ctx, new_row.values[var_slot]);
                    new_row.nulls[var_slot] = false;
                }
            }

            cypher_rs_add_row(rs, &new_row);
        }
            /* The row is built from copies: the update's answer goes. */
            SPI_freetuptable(SPI_tuptable);

    }

    return rs;
}

/* ============================================================================
 * SetLabels: SET n:Label — update node's node_type column
 * ============================================================================ */

CypherResultSet *
exec_set_labels(CypherPlanSetLabels *sl, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    int i;

    child_rs = cypher_exec_plan(sl->base.child, ctx);
    if (child_rs == NULL)
        return NULL;

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);

    for (i = 0; i < child_rs->row_count; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];
        int var_slot = sl->var_slot;
        Datum entity;
        int64 entity_id;
        StringInfoData sql;
        int ret;

        CHECK_FOR_INTERRUPTS();

        /* The row as the statement's earlier writes left it: a write
         * over one entity in several rows reads what the earlier rows
         * wrote (cypher_row_refresh_written). */
        (void) cypher_row_refresh_written(ctx, row);

        if (!write_target(row, var_slot, "SET", sl->variable,
                          &entity_id))
        {
            cypher_rs_add_row(rs, row);
            continue;
        }
        entity = row->values[var_slot];

        /* Only nodes have labels */
        if (DatumGetPointer(cypher_jsonb_get_field(entity, PDB_KEY_SYS_TYPE)) != NULL)
            ereport(ERROR,
                    (errcode(ERRCODE_WRONG_OBJECT_TYPE),
                     errmsg("cannot set labels on a relationship, "
                            "use SET on node variables instead")));

        /* Check deleted */
        if (cypher_deleted_set_contains_node(&ctx->deleted, entity_id))
            ereport(ERROR,
                    (errcode(ERRCODE_INTEGRITY_CONSTRAINT_VIOLATION),
                     errmsg("cannot set labels on a deleted node")));

        reject_mapped_synced_write(entity_id, ctx, "set labels on");

        /* Add the label to the node_labels array (if not already
         * present); node_type is left as it is. */
        initStringInfo(&sql);
        {
            char *q = quote_literal_cstr(sl->label);
            appendStringInfo(&sql,
                "UPDATE pdb_nodes SET "
                "node_labels = CASE WHEN node_labels @> ARRAY[%s]::text[] "
                "THEN node_labels ELSE array_append(node_labels, %s) END "
                "WHERE node_id = %ld ",
                q,
        q,
        (long) entity_id);
            cypher_scope_clause(&sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
            appendStringInfoString(&sql,
                " RETURNING array_to_string(node_labels, ',')");
            append_labels_held(&sql, sl->label, NULL, 0);
            pfree(q);
        }
        ret = SPI_execute(sql.data, false, 0);
        pfree(sql.data);
        if (ret == SPI_OK_UPDATE_RETURNING && SPI_processed > 0)
        {
            ctx->counters.labels_added += 1 - returned_labels_held(2);
            cypher_scope_written_node(ctx, entity_id);
        }

        /* Update in-memory _labels field from the updated labels */
        {
            CypherExecRow new_row;
            char *updated_labels_csv = NULL;

            if (ret == SPI_OK_UPDATE_RETURNING && SPI_processed > 0)
            {
                updated_labels_csv = SPI_getvalue(SPI_tuptable->vals[0],
                                                   SPI_tuptable->tupdesc, 1);
            }
            SPI_freetuptable(SPI_tuptable);

            /* Build updated node JSONB with new labels */
            {
                Datum id_d = cypher_jsonb_get_field(entity, PDB_KEY_SYS_ID);
                int64 eid = cypher_jsonb_to_int64(id_d);
                char *entity_text;
                Datum props_d;
                bool has_props;

                entity_text = DatumGetCString(
                    DirectFunctionCall1(jsonb_out, entity));

                /* Extract properties by removing sentinel fields */
                initStringInfo(&sql);
                appendStringInfo(&sql,
                    "SELECT %s::jsonb - '" PDB_KEY_SYS_ID "' - '" PDB_KEY_SYS_LABELS "'",
                    quote_literal_cstr(entity_text));
                ret = SPI_execute(sql.data, true, 1);
                pfree(sql.data);
                pfree(entity_text);

                has_props = (ret == SPI_OK_SELECT && SPI_processed > 0);
                if (has_props)
                {
                    bool pn;
                    props_d = SPI_getbinval(SPI_tuptable->vals[0],
                                             SPI_tuptable->tupdesc, 1, &pn);
                    has_props = !pn;
                }

                new_row = cypher_row_copy(row);
                new_row.values[var_slot] = cypher_build_node_jsonb(
                    eid,
                    updated_labels_csv ? updated_labels_csv : sl->label,
                    has_props ? props_d : (Datum) 0, !has_props);
                cypher_written_publish(ctx, new_row.values[var_slot]);
                new_row.nulls[var_slot] = false;
                /* The answer is read (copied where kept): it goes. */
                SPI_freetuptable(SPI_tuptable);
            }

            if (updated_labels_csv)
                pfree(updated_labels_csv);

            cypher_rs_add_row(rs, &new_row);
        }
    }

    return rs;
}

/* ============================================================================
 * RemoveProperty: REMOVE n.prop
 * ============================================================================ */

CypherResultSet *
exec_remove_property(CypherPlanRemoveProp *rp, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    int i;

    child_rs = cypher_exec_plan(rp->base.child, ctx);
    if (child_rs == NULL)
        return NULL;

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);

    for (i = 0; i < child_rs->row_count; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];
        CypherAstNode *target_ast = rp->target->ast_expr;
        const char *var_name;
        const char *parts[WRITE_PATH_MAX];
        int depth;
        int var_slot;
        Datum entity;
        Datum etype_datum;
        bool removes_nothing;
        int64 entity_id;
        bool is_edge;
        StringInfoData sql;
        int ret;

        CHECK_FOR_INTERRUPTS();

        /* The row as the statement's earlier writes left it: a write
         * over one entity in several rows reads what the earlier rows
         * wrote (cypher_row_refresh_written). */
        (void) cypher_row_refresh_written(ctx, row);

        /* n.k, n[k], or a nested n.a.b: the same targets SET takes */
        depth = write_target_path(target_ast, row, ctx, &var_name, parts);
        if (depth == 0)
        {
            cypher_rs_add_row(rs, row);
            continue;
        }
        reject_engine_target_key(parts[0], "REMOVE");
        var_slot = cypher_var_table_lookup(ctx->vars, var_name);

        if (!write_target(row, var_slot, "REMOVE", var_name,
                          &entity_id))
        {
            cypher_rs_add_row(rs, row);
            continue;
        }
        entity = row->values[var_slot];

        etype_datum = cypher_jsonb_get_field(entity, PDB_KEY_SYS_TYPE);
        is_edge = (DatumGetPointer(etype_datum) != NULL);

        /* Check if entity was deleted earlier in this statement */
        if (is_edge ? cypher_deleted_set_contains_edge(&ctx->deleted, entity_id)
                    : cypher_deleted_set_contains_node(&ctx->deleted, entity_id))
            ereport(ERROR,
                    (errcode(ERRCODE_INTEGRITY_CONSTRAINT_VIOLATION),
                     errmsg("cannot remove properties from a deleted %s",
                            is_edge ? "relationship" : "node")));

        if (is_edge)
            reject_mapped_edge_write(ctx, "remove properties from");
        else if (!pdb_external_graph(ctx->graph_id))
            reject_mapped_synced_write(entity_id, ctx,
                                          "remove properties from");
        else
        {
            topology_refuse_path(ctx, depth);
            if (topology_props_write(ctx, row, var_slot, entity_id,
                                     topology_one_key(parts[0],
                                                      DirectFunctionCall1(jsonb_in,
                                                          CStringGetDatum("null"))),
                                     false, rs))
                continue;
        }

        /* REMOVE the key (or the nested path's last key) from the store */
        initStringInfo(&sql);
        if (is_edge)
        {
            appendStringInfoString(&sql, "UPDATE pdb_edges SET properties = ");
            remove_path_expr(&sql, "properties", parts, depth);
            appendStringInfo(&sql, " WHERE edge_id = %ld ", (long) entity_id);
            cypher_scope_clause(&sql, "pdb_edges", PDB_SCOPE_EDGE, ctx);
        }
        else
        {
            appendStringInfoString(&sql, "UPDATE pdb_nodes SET properties = ");
            remove_path_expr(&sql, "properties", parts, depth);
            appendStringInfo(&sql, " WHERE node_id = %ld ", (long) entity_id);
            cypher_scope_clause(&sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
        }
        /* Counted only when the key was there to remove, as SET's null
         * (set_rows_count). */
        removes_nothing = depth == 1 &&
            set_null_removes_nothing(is_edge, entity_id, parts[0]);
        ret = SPI_execute(sql.data, false, 0);
        if (SPI_processed > 0)
        {
            if (!removes_nothing)
                ctx->counters.properties_set++;
            if (is_edge)
                cypher_scope_written_edge(ctx, entity_id, false);
            else
                cypher_scope_written_node(ctx, entity_id);
        }
        SPI_freetuptable(SPI_tuptable);
        pfree(sql.data);

        /* Update in-memory row: remove the key from JSONB (a node's
         * tenant_id under a tenant stays: the store kept it) */
        if (depth == 1 && cypher_remove_keeps_tenant(ctx, parts[0], is_edge))
        {
            CypherExecRow new_row = cypher_row_copy(row);

            cypher_rs_add_row(rs, &new_row);
        }
        else
        {
            CypherExecRow new_row;
            char *entity_text;

            entity_text = DatumGetCString(
                DirectFunctionCall1(jsonb_out, entity));

            initStringInfo(&sql);
            appendStringInfoString(&sql, "SELECT ");
            remove_path_expr(&sql, psprintf("(%s::jsonb)",
                                            quote_literal_cstr(entity_text)),
                             parts, depth);

            ret = SPI_execute(sql.data, true, 1);
            pfree(sql.data);
            pfree(entity_text);

            new_row = cypher_row_copy(row);

            if (ret == SPI_OK_SELECT && SPI_processed > 0)
            {
                bool upd_null;
                Datum updated = SPI_getbinval(SPI_tuptable->vals[0],
                                              SPI_tuptable->tupdesc, 1,
                                              &upd_null);
                if (!upd_null)
                {
                    Jsonb *upd_jb = DatumGetJsonbP(updated);
                    Jsonb *copy = (Jsonb *) palloc(VARSIZE(upd_jb));
                    memcpy(copy, upd_jb, VARSIZE(upd_jb));
                    new_row.values[var_slot] = JsonbPGetDatum(copy);
                    cypher_written_publish(ctx, new_row.values[var_slot]);
                    new_row.nulls[var_slot] = false;
                }
            }
            /* The answer is read (copied where kept): it goes. */
            SPI_freetuptable(SPI_tuptable);

            cypher_rs_add_row(rs, &new_row);
        }
    }

    return rs;
}

/* ============================================================================
 * RemoveLabels: REMOVE n:Label — remove a label from the node's node_labels
 * array.  Errors if removing the label would leave the node with no labels.
 * ============================================================================ */

CypherResultSet *
exec_remove_labels(CypherPlanRemoveLabels *rl, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    int i;

    child_rs = cypher_exec_plan(rl->base.child, ctx);
    if (child_rs == NULL)
        return NULL;

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);

    for (i = 0; i < child_rs->row_count; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];
        int var_slot = rl->var_slot;
        Datum entity;
        int64 entity_id;
        StringInfoData sql;
        int ret;

        CHECK_FOR_INTERRUPTS();

        /* The row as the statement's earlier writes left it: a write
         * over one entity in several rows reads what the earlier rows
         * wrote (cypher_row_refresh_written). */
        (void) cypher_row_refresh_written(ctx, row);

        if (!write_target(row, var_slot, "REMOVE", rl->variable,
                          &entity_id))
        {
            cypher_rs_add_row(rs, row);
            continue;
        }
        entity = row->values[var_slot];

        /* Only nodes have labels */
        if (DatumGetPointer(cypher_jsonb_get_field(entity, PDB_KEY_SYS_TYPE)) != NULL)
            ereport(ERROR,
                    (errcode(ERRCODE_WRONG_OBJECT_TYPE),
                     errmsg("cannot remove labels from a relationship")));

        /* Check deleted */
        if (cypher_deleted_set_contains_node(&ctx->deleted, entity_id))
            ereport(ERROR,
                    (errcode(ERRCODE_INTEGRITY_CONSTRAINT_VIOLATION),
                     errmsg("cannot remove labels from a deleted node")));

        reject_mapped_synced_write(entity_id, ctx, "remove labels from");

        /* Remove the label from node_labels.  Cypher 5 / openCypher
         * allows nodes with zero labels — REMOVE n:Lbl on a single-
         * label node leaves an unlabeled node, not an error.
         *
         * Storage caveat: pdb_nodes.node_type has NOT NULL.  When the
         * array becomes empty node_type is kept as the removed label
         * (so the row stays storable) but treat node_labels=[] as
         * authoritative for Cypher visibility.  cypher_exec.c readers
         * prefer node_labels over node_type when both are
         * present, so the unlabeled-node semantic holds at the query
         * surface even though the underlying row keeps a name. */
        /* Build nested array_remove() to drop primary + extras in one
         * UPDATE.  e.g. REMOVE n:A:B → array_remove(array_remove(node_labels,'A'),'B') */
        initStringInfo(&sql);
        appendStringInfoString(&sql, "UPDATE pdb_nodes SET ");
        {
            StringInfoData expr;
            int li;
            initStringInfo(&expr);
            appendStringInfoString(&expr, "node_labels");
            /* wrap from innermost outward: outer call drops the LAST
             * label (chain order doesn't matter since each removes a
             * distinct value, but build outer-to-inner). */
            {
                /* primary first, extras after */
                StringInfoData inner;
                initStringInfo(&inner);
                appendStringInfoString(&inner, "node_labels");
                {
                    StringInfoData wrap;
                    char *q = quote_literal_cstr(rl->label);
                    initStringInfo(&wrap);
                    appendStringInfo(&wrap, "array_remove(%s, %s)", inner.data, q);
                    pfree(q);
                    pfree(inner.data);
                    inner = wrap;
                }
                for (li = 0; li < rl->extra_label_count; li++)
                {
                    StringInfoData wrap;
                    char *q = quote_literal_cstr(rl->extra_labels[li]);
                    initStringInfo(&wrap);
                    appendStringInfo(&wrap, "array_remove(%s, %s)", inner.data, q);
                    pfree(q);
                    pfree(inner.data);
                    inner = wrap;
                }
                pfree(expr.data);
                expr = inner;
            }
            appendStringInfo(&sql,
                "node_labels = %s, "
                "node_type = COALESCE((%s)[1], node_type) "
                "WHERE node_id = %ld ",
                expr.data,
        expr.data,
        (long) entity_id);
            cypher_scope_clause(&sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
            /* The labels left, and whether they still satisfy the label
             * list -- the overlap the reads test, computed in SQL. */
            appendStringInfoString(&sql,
                " RETURNING array_to_string(node_labels, ','), ");
            cypher_scope_labels_admit_sql(&sql, "node_labels", ctx);
            append_labels_held(&sql, rl->label, rl->extra_labels, rl->extra_label_count);
            pfree(expr.data);
        }
        ret = SPI_execute(sql.data, false, 0);
        pfree(sql.data);

        if (ret != SPI_OK_UPDATE_RETURNING || SPI_processed == 0)
        {
            /* The node is not in this graph, or not one the statement can
             * see: a silent no-op, the row passed on as it was. */
            SPI_freetuptable(SPI_tuptable);
            cypher_rs_add_row(rs, row);
            continue;
        }
        {
            bool        isnull;

            if (!DatumGetBool(SPI_getbinval(SPI_tuptable->vals[0],
                                            SPI_tuptable->tupdesc, 2, &isnull)))
                ereport(ERROR,
                        (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                         errmsg("REMOVE would leave a node outside the statement's scope"),
                         errdetail("The node would keep no label plexaridb.allowed_labels allows."),
                         errhint("Keep an allowed label on the node.")));
        }

        ctx->counters.labels_removed += returned_labels_held(3);
        cypher_scope_written_node(ctx, entity_id);

        /* Update in-memory entity with new labels */
        {
            CypherExecRow new_row;
            char *updated_labels_csv;
            Datum props_d;
            bool has_props;
            char *entity_text;

            updated_labels_csv = SPI_getvalue(SPI_tuptable->vals[0],
                                               SPI_tuptable->tupdesc, 1);
            SPI_freetuptable(SPI_tuptable);

            entity_text = DatumGetCString(
                DirectFunctionCall1(jsonb_out, entity));

            initStringInfo(&sql);
            appendStringInfo(&sql,
                "SELECT %s::jsonb - '" PDB_KEY_SYS_ID "' - '" PDB_KEY_SYS_LABELS "'",
                quote_literal_cstr(entity_text));
            ret = SPI_execute(sql.data, true, 1);
            pfree(sql.data);
            pfree(entity_text);

            has_props = (ret == SPI_OK_SELECT && SPI_processed > 0);
            if (has_props)
            {
                bool pn;
                props_d = SPI_getbinval(SPI_tuptable->vals[0],
                                         SPI_tuptable->tupdesc, 1, &pn);
                has_props = !pn;
            }

            new_row = cypher_row_copy(row);
            new_row.values[var_slot] = cypher_build_node_jsonb(
                entity_id,
                updated_labels_csv ? updated_labels_csv : "",
                has_props ? props_d : (Datum) 0, !has_props);
            cypher_written_publish(ctx, new_row.values[var_slot]);
            new_row.nulls[var_slot] = false;
            /* The answer is read (copied where kept): it goes. */
            SPI_freetuptable(SPI_tuptable);

            if (updated_labels_csv)
                pfree(updated_labels_csv);

            cypher_rs_add_row(rs, &new_row);
        }
    }

    return rs;
}

/*
 * The scope on an inline action's target: the statement's, or -- on the
 * node or relationship a MERGE just created, while its ON CREATE actions
 * run -- membership alone, so an action can bring the row into the scope;
 * the clause's flush re-reads what the actions leave.  Every other
 * variable an action names stays scoped.
 */
static void
mutate_inline_target_scope(StringInfo sql, const char *alias, PdbScopeKind kind,
                           int64 id, CypherExecContext *ctx)
{
    if (id != 0 &&
        id == (kind == PDB_SCOPE_NODE ? ctx->scope_exempt_node : ctx->scope_exempt_edge))
        cypher_scope_membership(sql, alias, kind, ctx);
    else
        cypher_scope_clause(sql, alias, kind, ctx);
}

/* ============================================================================
 * apply_remove_property_inline: Apply a REMOVE n.prop on a single row.
 * Used by MERGE ON CREATE/ON MATCH to apply REMOVE plans inline.
 * ============================================================================ */

static void
apply_remove_property_inline(CypherPlanRemoveProp *rp, CypherExecRow *row,
                              CypherExecContext *ctx)
{
    CypherAstNode *target_ast;
    const char *var_name;
    const char *parts[WRITE_PATH_MAX];
    bool removes_nothing;
    int depth;
    int var_slot;
    Datum entity, etype_datum;
    int64 entity_id;
    bool is_edge;
    StringInfoData sql;
    int ret;

    /* n.k, n[k], or a nested n.a.b: the same targets SET takes */
    target_ast = rp->target->ast_expr;
    depth = write_target_path(target_ast, row, ctx, &var_name, parts);
    if (depth == 0)
        return;
    reject_engine_target_key(parts[0], "REMOVE");
    var_slot = cypher_var_table_lookup(ctx->vars, var_name);

    if (!write_target(row, var_slot, "REMOVE", var_name,
                      &entity_id))
        return;
    entity = row->values[var_slot];

    etype_datum = cypher_jsonb_get_field(entity, PDB_KEY_SYS_TYPE);
    is_edge = (DatumGetPointer(etype_datum) != NULL);

    /* Check if entity was deleted earlier in this statement */
    if (is_edge ? cypher_deleted_set_contains_edge(&ctx->deleted, entity_id)
                : cypher_deleted_set_contains_node(&ctx->deleted, entity_id))
        ereport(ERROR,
                (errcode(ERRCODE_INTEGRITY_CONSTRAINT_VIOLATION),
                 errmsg("cannot remove properties from a deleted %s",
                        is_edge ? "relationship" : "node")));

    /* MERGE ON CREATE/ON MATCH runs through this parallel apply_*_inline
     * family, NOT through exec_*(), so the guard is repeated here: a
     * synced row matched by MERGE and changed by ON MATCH is as lost as
     * any other write to it. */
    if (is_edge)
        reject_mapped_edge_write(ctx, "remove properties from");
    else
        reject_mapped_synced_write(entity_id, ctx, "remove properties from");

    /* REMOVE the key (or the nested path's last key) from the store */
    initStringInfo(&sql);
    if (is_edge)
    {
        appendStringInfoString(&sql, "UPDATE pdb_edges SET properties = ");
        remove_path_expr(&sql, "properties", parts, depth);
        appendStringInfo(&sql, " WHERE edge_id = %ld ", (long) entity_id);
        mutate_inline_target_scope(&sql, "pdb_edges", PDB_SCOPE_EDGE, entity_id, ctx);
    }
    else
    {
        appendStringInfoString(&sql, "UPDATE pdb_nodes SET properties = ");
        remove_path_expr(&sql, "properties", parts, depth);
        appendStringInfo(&sql, " WHERE node_id = %ld ", (long) entity_id);
        mutate_inline_target_scope(&sql, "pdb_nodes", PDB_SCOPE_NODE, entity_id, ctx);
    }
    removes_nothing = depth == 1 &&
        set_null_removes_nothing(is_edge, entity_id, parts[0]);
    ret = SPI_execute(sql.data, false, 0);
    pfree(sql.data);
    if (SPI_processed > 0)
    {
        /* Counted as the REMOVE clause counts it (exec_remove_property). */
        if (!removes_nothing)
            ctx->counters.properties_set++;
        if (is_edge)
            cypher_scope_written_edge(ctx, entity_id, false);
        else
            cypher_scope_written_node(ctx, entity_id);
    }
    SPI_freetuptable(SPI_tuptable);

    /* Update in-memory row: remove the key from JSONB (a node's tenant_id
     * under a tenant stays: the store kept it) */
    if (!(depth == 1 && cypher_remove_keeps_tenant(ctx, parts[0], is_edge)))
    {
        char *entity_text = DatumGetCString(
            DirectFunctionCall1(jsonb_out, entity));

        initStringInfo(&sql);
        appendStringInfoString(&sql, "SELECT ");
        remove_path_expr(&sql, psprintf("(%s::jsonb)",
                                        quote_literal_cstr(entity_text)),
                         parts, depth);

        ret = SPI_execute(sql.data, true, 1);
        pfree(sql.data);
        pfree(entity_text);

        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            bool upd_null;
            Datum updated = SPI_getbinval(SPI_tuptable->vals[0],
                                          SPI_tuptable->tupdesc, 1,
                                          &upd_null);
            if (!upd_null)
            {
                Jsonb *upd_jb = DatumGetJsonbP(updated);
                Jsonb *copy = (Jsonb *) palloc(VARSIZE(upd_jb));
                memcpy(copy, upd_jb, VARSIZE(upd_jb));
                row->values[var_slot] = JsonbPGetDatum(copy);
                cypher_written_publish(ctx, row->values[var_slot]);
                row->nulls[var_slot] = false;
            }
        }
        /* The answer is read (copied where kept): it goes. */
        SPI_freetuptable(SPI_tuptable);
    }
}

/* ============================================================================
 * apply_merge_action_inline: Dispatch a single ON CREATE/ON MATCH plan node.
 * Handles SET property, SET labels and REMOVE property; REMOVE labels
 * raises, and so does any other node type.
 * ============================================================================ */

static void
apply_merge_action_inline(CypherPlanNode *plan, CypherExecRow *row,
                           CypherExecContext *ctx)
{
    /* The row as the statement's earlier writes left it, before the action
     * reads it. */
    (void) cypher_row_refresh_written(ctx, row);
    switch (plan->tag)
    {
        case CYP_PLAN_SET_PROPERTY:
            apply_set_property_inline((CypherPlanSetProp *) plan, row, ctx);
            break;

        case CYP_PLAN_REMOVE_PROPERTY:
            apply_remove_property_inline((CypherPlanRemoveProp *) plan, row, ctx);
            break;

        case CYP_PLAN_SET_LABELS:
            apply_set_labels_inline((CypherPlanSetLabels *) plan, row, ctx);
            break;

        case CYP_PLAN_REMOVE_LABELS:
            /* REMOVE n:Label in an ON CREATE / ON MATCH action is
             * refused; the REMOVE clause handles it (exec_remove_labels). */
            ereport(ERROR,
                    (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                     errmsg("REMOVE of a label is not supported in ON CREATE or ON MATCH"),
                     errdetail("An ON CREATE or ON MATCH action can set properties and "
                               "labels and remove properties."),
                     errhint("Remove the label in a REMOVE clause after the MERGE; "
                             "it applies to every row the MERGE yields.")));
            break;

        default:
            /* The planner builds only the four actions above
             * (plan_merge_set_items); anything else would be dropped
             * unseen. */
            elog(ERROR, "unrecognized MERGE action node type: %d", (int) plan->tag);
            break;
    }

    /* Every node and relationship the row holds, in any slot, path, list
     * or map, takes what the action wrote (it published the new value). */
    (void) cypher_row_refresh_written(ctx, row);
}

/* ============================================================================
 * apply_set_labels_inline: Apply a SET n:Label on a single row.
 * Used by MERGE ON CREATE / ON MATCH (the MERGE plan invokes one
 * SET_LABELS plan node per label).
 * ============================================================================ */

static void
apply_set_labels_inline(CypherPlanSetLabels *sl, CypherExecRow *row,
                        CypherExecContext *ctx)
{
    int var_slot = sl->var_slot;
    Datum entity;
    int64 entity_id;
    StringInfoData sql;
    int ret;
    char *updated_labels_csv = NULL;

    if (!write_target(row, var_slot, "SET", sl->variable,
                      &entity_id))
        return;
    entity = row->values[var_slot];

    if (DatumGetPointer(cypher_jsonb_get_field(entity, PDB_KEY_SYS_TYPE)) != NULL)
        ereport(ERROR,
                (errcode(ERRCODE_WRONG_OBJECT_TYPE),
                 errmsg("cannot set labels on a relationship")));

    if (cypher_deleted_set_contains_node(&ctx->deleted, entity_id))
        ereport(ERROR,
                (errcode(ERRCODE_INTEGRITY_CONSTRAINT_VIOLATION),
                 errmsg("cannot set labels on a deleted node")));

    /* See apply_remove_property_inline: MERGE actions take this path. */
    reject_mapped_synced_write(entity_id, ctx, "set labels on");

    initStringInfo(&sql);
    {
        char *q = quote_literal_cstr(sl->label);
        appendStringInfo(&sql,
            "UPDATE pdb_nodes SET "
            "node_labels = CASE WHEN node_labels @> ARRAY[%s]::text[] "
            "THEN node_labels ELSE array_append(node_labels, %s) END "
            "WHERE node_id = %ld ",
            q,
        q,
        (long) entity_id);
        mutate_inline_target_scope(&sql, "pdb_nodes", PDB_SCOPE_NODE, entity_id, ctx);
        appendStringInfoString(&sql,
            " RETURNING array_to_string(node_labels, ',')");
        append_labels_held(&sql, sl->label, NULL, 0);
        pfree(q);
    }
    ret = SPI_execute(sql.data, false, 0);
    pfree(sql.data);
    if (ret == SPI_OK_UPDATE_RETURNING && SPI_processed > 0)
    {
        ctx->counters.labels_added += 1 - returned_labels_held(2);
        cypher_scope_written_node(ctx, entity_id);
        updated_labels_csv = SPI_getvalue(SPI_tuptable->vals[0],
                                           SPI_tuptable->tupdesc, 1);
    }
    /* The answer is read (copied where kept): it goes. */
    SPI_freetuptable(SPI_tuptable);

    /* Refresh the in-memory entity so subsequent SET-label plan nodes
     * (one per label) see the freshly-updated label set. */
    {
        Datum props_d = (Datum) 0;
        bool has_props = false;
        char *entity_text = DatumGetCString(
            DirectFunctionCall1(jsonb_out, entity));

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT %s::jsonb - '" PDB_KEY_SYS_ID "' - '" PDB_KEY_SYS_LABELS "'",
            quote_literal_cstr(entity_text));
        ret = SPI_execute(sql.data, true, 1);
        pfree(sql.data);
        pfree(entity_text);

        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            bool pn;
            props_d = SPI_getbinval(SPI_tuptable->vals[0],
                                     SPI_tuptable->tupdesc, 1, &pn);
            has_props = !pn;
        }

        row->values[var_slot] = cypher_build_node_jsonb(
            entity_id,
            updated_labels_csv ? updated_labels_csv : sl->label,
            has_props ? props_d : (Datum) 0, !has_props);
        cypher_written_publish(ctx, row->values[var_slot]);
        row->nulls[var_slot] = false;
        SPI_freetuptable(SPI_tuptable);
    }

    if (updated_labels_csv)
        pfree(updated_labels_csv);
}

/* ============================================================================
 * apply_set_property_inline: Apply a SET n.prop = val on a single row.
 * Used by MERGE ON CREATE/ON MATCH to apply SET plans without going
 * through the full result-set-based exec_set_property pipeline.
 * ============================================================================ */

static void
apply_set_property_inline(CypherPlanSetProp *sp, CypherExecRow *row,
                          CypherExecContext *ctx)
{
    CypherAstNode *target_ast;
    const char *var_name;
    const char *parts[WRITE_PATH_MAX];
    int depth;
    int var_slot;
    Datum val, entity, etype_datum;
    int64 entity_id;
    bool is_edge;
    bool null_noop;
    StringInfoData sql;
    int ret;

    target_ast = sp->target->ast_expr;

    /* Handle SET n = {map} — full property replacement (inline for MERGE) */
    if (target_ast != NULL && target_ast->tag == CYP_AST_IDENT)
    {
        CypherAstIdent *repl_ident = (CypherAstIdent *) target_ast;
        int repl_slot = cypher_var_table_lookup(ctx->vars, repl_ident->name);
        Datum repl_entity, repl_etype_datum, repl_val;
        int64 repl_entity_id;
        bool repl_is_edge;
        StringInfoData repl_sql;
        int repl_ret;
        int repl_written;
        bool repl_removal_col;

        if (!write_target(row, repl_slot, sp->is_merge ? "SET n +=" : "SET n =", repl_ident->name,
                          &repl_entity_id))
            return;
        repl_entity = row->values[repl_slot];
        repl_etype_datum = cypher_jsonb_get_field(repl_entity, PDB_KEY_SYS_TYPE);
        repl_is_edge = (DatumGetPointer(repl_etype_datum) != NULL);

        if (repl_is_edge ? cypher_deleted_set_contains_edge(&ctx->deleted, repl_entity_id)
                          : cypher_deleted_set_contains_node(&ctx->deleted, repl_entity_id))
            ereport(ERROR,
                    (errcode(ERRCODE_INTEGRITY_CONSTRAINT_VIOLATION),
                     errmsg("cannot set properties on a deleted %s",
                            repl_is_edge ? "relationship" : "node")));

        /* MERGE ... ON MATCH SET n = {map} reaches here. */
        if (repl_is_edge)
            reject_mapped_edge_write(ctx, "set properties on");
        else
            reject_mapped_synced_write(repl_entity_id, ctx,
                                          "set properties on");

        repl_val = cypher_eval_expr(sp->value->ast_expr, row, ctx);
        if (set_rhs_is_entity_ref(sp->value->ast_expr, ctx))
            repl_val = strip_system_entity_fields(repl_val);
        write_props_map(repl_val, sp->is_merge ? "SET n +=" : "SET n =");
        pdb_reject_engine_keys(repl_val, "SET");
        write_props_check(repl_val, sp->is_merge ? "SET n +=" : "SET n =");

        if (sp->is_merge)
        {
            /* SET n += {map} — property merge (props_write_expr: a null
             * value removes its key), with RETURNING to avoid a separate
             * SELECT */
            initStringInfo(&repl_sql);
            if (repl_is_edge)
            {
                appendStringInfoString(&repl_sql,
                    "UPDATE pdb_edges SET properties = ");
                props_write_expr(&repl_sql, PROPS_MERGE, NULL, repl_val, NULL);
                appendStringInfo(&repl_sql, " WHERE edge_id = %ld ",
                                 (long) repl_entity_id);
                mutate_inline_target_scope(&repl_sql, "pdb_edges", PDB_SCOPE_EDGE, repl_entity_id, ctx);
                appendStringInfoString(&repl_sql,
                    " RETURNING from_node, to_node, edge_type, properties");
            }
            else
            {
                appendStringInfoString(&repl_sql,
                    "UPDATE pdb_nodes SET properties = ");
                props_write_expr(&repl_sql, PROPS_MERGE, NULL, repl_val, NULL);
                appendStringInfo(&repl_sql, " WHERE node_id = %ld ",
                                 (long) repl_entity_id);
                mutate_inline_target_scope(&repl_sql, "pdb_nodes", PDB_SCOPE_NODE, repl_entity_id, ctx);
                appendStringInfoString(&repl_sql,
                    " RETURNING array_to_string(COALESCE(node_labels, ARRAY[node_type]), ','), properties");
            }
            repl_written = set_map_count_returning(&repl_sql, repl_val,
                                                   sp->is_merge ? PROPS_MERGE : PROPS_REPLACE,
                                                   repl_is_edge, repl_entity_id,
                                                   &repl_removal_col);
            repl_ret = SPI_execute(repl_sql.data, false, 0);
            pfree(repl_sql.data);

            /* Rebuild in-memory entity from RETURNING data */
            if (repl_ret == SPI_OK_UPDATE_RETURNING && SPI_processed > 0)
            {
                ctx->counters.properties_set +=
                    repl_written + set_map_removed(repl_removal_col);
                if (repl_is_edge)
                    cypher_scope_written_edge(ctx, repl_entity_id, false);
                else
                    cypher_scope_written_node(ctx, repl_entity_id);
                bool props_null;
                if (repl_is_edge)
                {
                    bool fn_null, tn_null;
                    int64 ret_from = DatumGetInt64(SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &fn_null));
                    int64 ret_to = DatumGetInt64(SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2, &tn_null));
                    char *ret_type = SPI_getvalue(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 3);
                    Datum ret_props = SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 4, &props_null);
                    Datum rebuilt = cypher_build_edge_jsonb(repl_entity_id,
                        ret_from, ret_to, ret_type ? ret_type : "", ret_props, props_null);
                    Jsonb *jb = DatumGetJsonbP(rebuilt);
                    Jsonb *copy = (Jsonb *) palloc(VARSIZE(jb));
                    memcpy(copy, jb, VARSIZE(jb));
                    row->values[repl_slot] = JsonbPGetDatum(copy);
                    cypher_written_publish(ctx, row->values[repl_slot]);
                    row->nulls[repl_slot] = false;
                }
                else
                {
                    char *ret_labels = SPI_getvalue(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
                    Datum ret_props = SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2, &props_null);
                    Datum rebuilt = cypher_build_node_jsonb(repl_entity_id,
                        ret_labels ? ret_labels : "", ret_props, props_null);
                    Jsonb *jb = DatumGetJsonbP(rebuilt);
                    Jsonb *copy = (Jsonb *) palloc(VARSIZE(jb));
                    memcpy(copy, jb, VARSIZE(jb));
                    row->values[repl_slot] = JsonbPGetDatum(copy);
                    cypher_written_publish(ctx, row->values[repl_slot]);
                    row->nulls[repl_slot] = false;
                }
            }
        }
        else
        {
            /* SET n = {map} — full replacement (props_write_expr: a null
             * value stores no key), with RETURNING to avoid a separate
             * SELECT */
            initStringInfo(&repl_sql);
            if (repl_is_edge)
            {
                appendStringInfoString(&repl_sql,
                    "UPDATE pdb_edges SET properties = ");
                props_write_expr(&repl_sql, PROPS_REPLACE, NULL, repl_val, NULL);
                appendStringInfo(&repl_sql, " WHERE edge_id = %ld ",
                                 (long) repl_entity_id);
                mutate_inline_target_scope(&repl_sql, "pdb_edges", PDB_SCOPE_EDGE, repl_entity_id, ctx);
                appendStringInfoString(&repl_sql,
                    " RETURNING from_node, to_node, edge_type, properties");
            }
            else
            {
                appendStringInfoString(&repl_sql,
                    "UPDATE pdb_nodes SET properties = ");
                props_write_expr(&repl_sql, PROPS_REPLACE, NULL, repl_val, NULL);
                appendStringInfo(&repl_sql, " WHERE node_id = %ld ",
                                 (long) repl_entity_id);
                mutate_inline_target_scope(&repl_sql, "pdb_nodes", PDB_SCOPE_NODE, repl_entity_id, ctx);
                appendStringInfoString(&repl_sql,
                    " RETURNING array_to_string(COALESCE(node_labels, ARRAY[node_type]), ','), properties");
            }
            repl_written = set_map_count_returning(&repl_sql, repl_val,
                                                   sp->is_merge ? PROPS_MERGE : PROPS_REPLACE,
                                                   repl_is_edge, repl_entity_id,
                                                   &repl_removal_col);
            repl_ret = SPI_execute(repl_sql.data, false, 0);
            pfree(repl_sql.data);

            /* Rebuild in-memory entity from RETURNING data */
            if (repl_ret == SPI_OK_UPDATE_RETURNING && SPI_processed > 0)
            {
                ctx->counters.properties_set +=
                    repl_written + set_map_removed(repl_removal_col);
                if (repl_is_edge)
                    cypher_scope_written_edge(ctx, repl_entity_id, false);
                else
                    cypher_scope_written_node(ctx, repl_entity_id);
                bool props_null;
                if (repl_is_edge)
                {
                    bool fn_null, tn_null;
                    int64 ret_from = DatumGetInt64(SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &fn_null));
                    int64 ret_to = DatumGetInt64(SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2, &tn_null));
                    char *ret_type = SPI_getvalue(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 3);
                    Datum ret_props = SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 4, &props_null);
                    Datum rebuilt = cypher_build_edge_jsonb(repl_entity_id,
                        ret_from, ret_to, ret_type ? ret_type : "", ret_props, props_null);
                    Jsonb *jb = DatumGetJsonbP(rebuilt);
                    Jsonb *copy = (Jsonb *) palloc(VARSIZE(jb));
                    memcpy(copy, jb, VARSIZE(jb));
                    row->values[repl_slot] = JsonbPGetDatum(copy);
                    cypher_written_publish(ctx, row->values[repl_slot]);
                    row->nulls[repl_slot] = false;
                }
                else
                {
                    char *ret_labels = SPI_getvalue(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
                    Datum ret_props = SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2, &props_null);
                    Datum rebuilt = cypher_build_node_jsonb(repl_entity_id,
                        ret_labels ? ret_labels : "", ret_props, props_null);
                    Jsonb *jb = DatumGetJsonbP(rebuilt);
                    Jsonb *copy = (Jsonb *) palloc(VARSIZE(jb));
                    memcpy(copy, jb, VARSIZE(jb));
                    row->values[repl_slot] = JsonbPGetDatum(copy);
                    cypher_written_publish(ctx, row->values[repl_slot]);
                    row->nulls[repl_slot] = false;
                }
            }
        }
        return;
    }

    /* n.k, n[k], or a nested n.a.b: the same targets MATCH ... SET takes */
    depth = write_target_path(target_ast, row, ctx, &var_name, parts);
    if (depth == 0)
        return;
    reject_engine_target_key(parts[0], "SET");
    var_slot = cypher_var_table_lookup(ctx->vars, var_name);

    if (!write_target(row, var_slot, "SET", var_name,
                      &entity_id))
        return;
    entity = row->values[var_slot];

    etype_datum = cypher_jsonb_get_field(entity, PDB_KEY_SYS_TYPE);
    is_edge = (DatumGetPointer(etype_datum) != NULL);

    /* Check if entity was deleted earlier in this statement */
    if (is_edge ? cypher_deleted_set_contains_edge(&ctx->deleted, entity_id)
                : cypher_deleted_set_contains_node(&ctx->deleted, entity_id))
        ereport(ERROR,
                (errcode(ERRCODE_INTEGRITY_CONSTRAINT_VIOLATION),
                 errmsg("cannot set properties on a deleted %s",
                        is_edge ? "relationship" : "node")));

    /* MERGE ... ON MATCH SET n.prop = v reaches HERE, not the map branch
     * above.  apply_set_property_inline has two write paths, and each
     * needs the guard. */
    if (is_edge)
        reject_mapped_edge_write(ctx, "set properties on");
    else
        reject_mapped_synced_write(entity_id, ctx, "set properties on");

    val = cypher_eval_expr(sp->value->ast_expr, row, ctx);
    write_prop_value_check(val, "SET", parts[0], true);

    /* UPDATE the database with RETURNING to avoid separate SELECT.  One
     * key: a null value removes it (Merge6 [4]); a nested path: the
     * nested chain (set_path_expr). */
    initStringInfo(&sql);
    if (is_edge)
    {
        appendStringInfoString(&sql, "UPDATE pdb_edges SET properties = ");
        set_path_expr(&sql, parts, depth, val);
        appendStringInfo(&sql,
            " WHERE edge_id = %ld ",
            (long) entity_id);
        mutate_inline_target_scope(&sql, "pdb_edges", PDB_SCOPE_EDGE, entity_id, ctx);
        appendStringInfoString(&sql,
            " RETURNING from_node, to_node, edge_type, properties");
    }
    else
    {
        appendStringInfoString(&sql, "UPDATE pdb_nodes SET properties = ");
        set_path_expr(&sql, parts, depth, val);
        appendStringInfo(&sql,
            " WHERE node_id = %ld ",
            (long) entity_id);
        mutate_inline_target_scope(&sql, "pdb_nodes", PDB_SCOPE_NODE, entity_id, ctx);
        appendStringInfoString(&sql,
            " RETURNING array_to_string(COALESCE(node_labels, ARRAY[node_type]), ','), properties");
    }
    /* A null on a top-level key that removes nothing counts nothing. */
    null_noop = depth == 1 && prop_value_is_null(val) &&
        set_null_removes_nothing(is_edge, entity_id, parts[0]);
    ret = SPI_execute(sql.data, false, 0);
    pfree(sql.data);

    /* Rebuild in-memory entity from RETURNING data */
    if (ret == SPI_OK_UPDATE_RETURNING && SPI_processed > 0)
    {
        /* Counted as the SET clause counts n.prop = v. */
        if (!null_noop)
            ctx->counters.properties_set++;
        if (is_edge)
            cypher_scope_written_edge(ctx, entity_id, false);
        else
            cypher_scope_written_node(ctx, entity_id);
        bool props_null;

        if (is_edge)
        {
            bool fn_null, tn_null;
            int64 ret_from = DatumGetInt64(SPI_getbinval(
                SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &fn_null));
            int64 ret_to = DatumGetInt64(SPI_getbinval(
                SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2, &tn_null));
            char *ret_type = SPI_getvalue(
                SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 3);
            Datum ret_props = SPI_getbinval(
                SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 4, &props_null);
            Datum rebuilt = cypher_build_edge_jsonb(entity_id,
                ret_from, ret_to, ret_type ? ret_type : "", ret_props, props_null);
            Jsonb *jb = DatumGetJsonbP(rebuilt);
            Jsonb *copy = (Jsonb *) palloc(VARSIZE(jb));
            memcpy(copy, jb, VARSIZE(jb));
            row->values[var_slot] = JsonbPGetDatum(copy);
            cypher_written_publish(ctx, row->values[var_slot]);
            row->nulls[var_slot] = false;
        }
        else
        {
            char *ret_labels = SPI_getvalue(
                SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
            Datum ret_props = SPI_getbinval(
                SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2, &props_null);
            Datum rebuilt = cypher_build_node_jsonb(entity_id,
                ret_labels ? ret_labels : "", ret_props, props_null);
            Jsonb *jb = DatumGetJsonbP(rebuilt);
            Jsonb *copy = (Jsonb *) palloc(VARSIZE(jb));
            memcpy(copy, jb, VARSIZE(jb));
            row->values[var_slot] = JsonbPGetDatum(copy);
            cypher_written_publish(ctx, row->values[var_slot]);
            row->nulls[var_slot] = false;
        }
    }
    /* The answer is read (copied where kept): it goes. */
    SPI_freetuptable(SPI_tuptable);
}

/*
 * MERGE matches a pattern property by equality, and null equals nothing:
 * a property whose value is null at run time can be neither matched nor
 * created.  Dropped from the pattern, it would make MERGE match any entity
 * of the label (and ON MATCH write it), so it is refused instead.
 */
static void
merge_refuse_null_properties(Datum props, const char *what)
{
    Jsonb      *jb;
    JsonbIterator *it;
    JsonbValue  v;
    JsonbIteratorToken tok;
    char       *key = NULL;

    if (DatumGetPointer(props) == NULL)
        return;
    jb = DatumGetJsonbP(props);
    if (!JsonContainerIsObject(&jb->root))
        return;
    it = JsonbIteratorInit(&jb->root);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (tok == WJB_KEY)
            key = pnstrdup(v.val.string.val, v.val.string.len);
        else if (tok == WJB_VALUE && v.type == jbvNull)
            ereport(ERROR,
                    (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                     errmsg("SemanticError: MergeReadOwnWrites — cannot merge %s "
                            "with a null value for property '%s'",
                            what, key ? key : "")));
    }
}

/* An endpoint of a relationship MERGE: bound by an earlier clause (the
 * planner refuses a relationship MERGE otherwise), and a node.  Bound to
 * null, it is refused before anything is written, never looked up as
 * some arbitrary node. */
static int64
merge_bound_node(CypherPlanMergeNode *mn, CypherExecContext *ctx,
                 CypherExecRow *row, const char *var, Datum *value_out)
{
    int         slot = var ? cypher_var_table_lookup(ctx->vars, var) : -1;
    int64       id = 0;

    if (cypher_row_binding(row, slot, true) != CYPHER_BINDING_VALUE)
        ereport(ERROR,
                (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                 errmsg("MERGE cannot match or create relationship %s: node `%s` is null",
                        mn->rel_variable ? mn->rel_variable : mn->rel_type,
                        var ? var : "")));
    if (!write_node_id(row->values[slot], &id))
        ereport(ERROR,
                (errcode(ERRCODE_DATATYPE_MISMATCH),
                 errmsg("MERGE cannot match or create relationship %s: `%s` is not a node",
                        mn->rel_variable ? mn->rel_variable : mn->rel_type, var)));
    *value_out = row->values[slot];
    return id;
}

/* One output row of a relationship MERGE: the relationship bound to r, the
 * path to p, and the row's ON MATCH or ON CREATE run on it. */
static void
merge_emit_rel_row(CypherPlanMergeNode *mn, CypherExecContext *ctx,
                   CypherExecRow *base, CypherResultSet *rs, int slot_count,
                   Datum start_val, Datum end_val, Datum edge_jb, bool matched)
{
    CypherExecRow row = cypher_row_copy(base);
    int         j;

    row_ensure_slots(&row, slot_count);
    if (mn->rel_variable)
    {
        int         rs_slot = cypher_var_table_lookup(ctx->vars, mn->rel_variable);

        if (rs_slot >= 0 && rs_slot < slot_count)
        {
            row.values[rs_slot] = edge_jb;
            row.nulls[rs_slot] = false;
        }
    }
    /* Cypher's path is [start, rel, end] in the pattern's order (Merge5
     * [10]); the relationship carries its own direction. */
    if (mn->path_slot >= 0 && mn->path_slot < slot_count)
    {
        Datum       elems[3];

        elems[0] = start_val;
        elems[1] = edge_jb;
        elems[2] = end_val;
        row.values[mn->path_slot] = cypher_make_path_jsonb(elems, 3);
        row.nulls[mn->path_slot] = false;
    }
    if (matched)
        for (j = 0; j < mn->on_match_count; j++)
            apply_merge_action_inline(mn->on_match_plans[j], &row, ctx);
    else
        for (j = 0; j < mn->on_create_count; j++)
            apply_merge_action_inline(mn->on_create_plans[j], &row, ctx);
    cypher_rs_add_row(rs, &row);
}

/* The graph a MERGE matches and creates in. */
static int32
merge_graph(CypherExecContext *ctx)
{
    return ctx->graph_id >= 0 ? ctx->graph_id : get_current_graph_id();
}

/* A MERGE pattern as its lock names it (cypher_merge_lock.h). */
static void
merge_node_desc(CypherPlanMergeNode *mn, CypherExecContext *ctx, Datum props,
                CypherMergeLockDesc *d)
{
    memset(d, 0, sizeof(*d));
    d->kind = CYPHER_MERGE_LOCK_NODE;
    d->graph_id = merge_graph(ctx);
    d->label_count = mn->label_count;
    d->labels = (const char *const *) mn->labels;
    d->properties = props;
    d->tenant = ctx->scope_tenant_id;
}

static void
merge_rel_desc(CypherPlanMergeNode *mn, CypherExecContext *ctx,
               int64 start_id, int64 end_id, Datum props,
               CypherMergeLockDesc *d)
{
    memset(d, 0, sizeof(*d));
    d->kind = CYPHER_MERGE_LOCK_RELATIONSHIP;
    d->graph_id = merge_graph(ctx);
    d->rel_type = mn->rel_type;
    d->start_id = start_id;
    d->end_id = end_id;
    d->properties = props;
    d->tenant = ctx->scope_tenant_id;
}

/*
 * MERGE (a)-[r:T {props}]-(b), a and b bound: one row per relationship
 * that matches (each with its own r, path and ON MATCH), or the
 * relationship created and one row (ON CREATE).  `<-` matches and creates
 * from b to a.
 */
static void
merge_relationship_row(CypherPlanMergeNode *mn, CypherExecContext *ctx,
                       CypherExecRow *input_row, CypherResultSet *rs,
                       int slot_count)
{
    Datum       start_val, end_val;
    int64       start_id, end_id, from_id, to_id;
    Datum       rel_props_datum = (Datum) 0;
    bool        has_rel_props = false;
    int         pcap = 8;
    int         np;
    Datum      *pvals = palloc(pcap * sizeof(Datum));
    Oid        *ptypes = palloc(pcap * sizeof(Oid));
    CypherExecRow base;
    StringInfoData sql;
    StringInfoData ep_buf;
    int         ret;
    CypherMergeLockDesc lock;
    int16       rel_type_id;

    start_id = merge_bound_node(mn, ctx, input_row, mn->variable, &start_val);
    end_id = merge_bound_node(mn, ctx, input_row, mn->end_variable, &end_val);
    /* Under a scope, both nodes must be ones the statement can see (an id
     * a row was given is no proof): refused before anything is locked or
     * written. */
    mutate_require_visible_endpoints(ctx, start_id, end_id, "MERGE");
    from_id = (mn->rel_direction == CYP_REL_LEFT) ? end_id : start_id;
    to_id = (mn->rel_direction == CYP_REL_LEFT) ? start_id : end_id;

    base = cypher_row_copy(input_row);
    row_ensure_slots(&base, slot_count);
    if (mn->rel_properties)
    {
        rel_props_datum = cypher_eval_expr(mn->rel_properties, &base, ctx);
        has_rel_props = (DatumGetPointer(rel_props_datum) != NULL);
        if (has_rel_props)
        {
            write_props_check(rel_props_datum, "MERGE");
            pdb_reject_engine_keys(rel_props_datum, "MERGE");
            merge_refuse_null_properties(rel_props_datum, "a relationship");
        }
    }

    /* Serialise concurrent MERGEs of the same relationship: FOR UPDATE
     * locks only rows that exist, so two transactions could both see no
     * match and both create.  The pattern's lock names the endpoints
     * either way round, so (a)-[:T]->(b), (b)<-[:T]-(a) and (a)-[:T]-(b)
     * take the same one. */
    merge_rel_desc(mn, ctx, start_id, end_id,
                   has_rel_props ? rel_props_datum : (Datum) 0, &lock);
    (void) cypher_merge_lock(&lock);

    /* The endpoints: as written, or either way round when undirected
     * (Merge5 [13]).  The node ids, the type and the pattern's properties
     * are parameters, so the two statements' texts are the same for
     * every input row and their plans are kept: under row security a
     * statement over relationships costs far more to plan than to run. */
    initStringInfo(&ep_buf);
    if (mn->rel_direction == CYP_REL_BOTH)
    {
        /* Each way round as its own index probe: an OR of the two has
         * no index path over the topology and reads the whole table. */
        appendStringInfoString(&ep_buf,
                               "e.edge_id IN ("
                               "SELECT u.edge_id FROM pdb_edges_topology u "
                               "WHERE u.from_node = $1 AND u.to_node = $2 "
                               "UNION ALL "
                               "SELECT u.edge_id FROM pdb_edges_topology u "
                               "WHERE u.from_node = $2 AND u.to_node = $1)");
        pvals[0] = Int64GetDatum(start_id);
        pvals[1] = Int64GetDatum(end_id);
    }
    else
    {
        appendStringInfoString(&ep_buf, "e.from_node = $1 AND e.to_node = $2");
        pvals[0] = Int64GetDatum(from_id);
        pvals[1] = Int64GetDatum(to_id);
    }
    ptypes[0] = ptypes[1] = INT8OID;
    pvals[2] = CStringGetTextDatum(mn->rel_type);
    ptypes[2] = TEXTOID;
    np = 3;

    /* Lock first, read second, as two statements.  The topology row is
     * the lock object for the whole edge (every property writer takes it
     * before touching the payload), and the read must run under a
     * snapshot taken AFTER the lock is held: a single locking query would
     * re-check only the locked topology tuple and read the payload as of
     * the statement's start, matching properties another transaction had
     * already replaced. */
    {
        StringInfoData lsql;
        int         lret;

        initStringInfo(&lsql);
        appendStringInfo(&lsql,
                         "SELECT e.edge_id FROM pdb_edges_topology e "
                         "WHERE %s "
                         "AND e.edge_type_id = (SELECT type_id FROM pdb_edge_type_counts "
                         "WHERE edge_type = $3)",
                         ep_buf.data);
        cypher_scope_membership(&lsql, "e", PDB_SCOPE_EDGE, ctx);
        appendStringInfoString(&lsql, " ORDER BY e.edge_id FOR UPDATE");
        lret = kept_text_run(lsql.data, np, ptypes, pvals);
        pfree(lsql.data);
        if (lret < 0)
            ereport(ERROR,
                    (errcode(ERRCODE_INTERNAL_ERROR),
                     errmsg("MERGE: locking the relationship rows failed: %d", lret)));
        /* The rows are locked, not read. */
        SPI_freetuptable(SPI_tuptable);
    }

    /* MERGE matches on the type and every pattern property, scoped by
     * junction so the lookup is right in a named graph. */
    initStringInfo(&sql);
    appendStringInfo(&sql,
                     "SELECT e.edge_id, e.edge_type, e.properties, e.from_node, e.to_node "
                     "FROM pdb_edges e "
                     "WHERE %s "
                     "AND e.edge_type = $3",
                     ep_buf.data);
    cypher_scope_clause(&sql, "e", PDB_SCOPE_EDGE, ctx);
    if (has_rel_props)
    {
        /* The pattern's properties filter: an edge with more properties
         * matches.  Containment narrows (type-exact for scalars); a list
         * or map value must be EQUAL, which containment (arrays as sets)
         * does not decide. */
        Jsonb      *rpj = DatumGetJsonbP(rel_props_datum);

        appendStringInfo(&sql, " AND e.properties @> $%d", np + 1);
        pvals[np] = rel_props_datum;
        ptypes[np++] = JSONBOID;
        if (JsonContainerIsObject(&rpj->root))
        {
            JsonbIterator *rit = JsonbIteratorInit(&rpj->root);
            JsonbValue  rv;
            JsonbIteratorToken rtok;
            char       *rkey = NULL;

            while ((rtok = JsonbIteratorNext(&rit, &rv, true)) != WJB_DONE)
            {
                if (rtok == WJB_KEY)
                    rkey = pnstrdup(rv.val.string.val, rv.val.string.len);
                else if (rtok == WJB_VALUE && rkey != NULL)
                {
                    if (rv.type == jbvBinary)
                    {
                        if (np + 2 > pcap)
                        {
                            pcap *= 2;
                            pvals = repalloc(pvals, pcap * sizeof(Datum));
                            ptypes = repalloc(ptypes, pcap * sizeof(Oid));
                        }
                        appendStringInfo(&sql, " AND e.properties->$%d = $%d",
                                         np + 1, np + 2);
                        pvals[np] = CStringGetTextDatum(rkey);
                        ptypes[np++] = TEXTOID;
                        pvals[np] = JsonbPGetDatum(JsonbValueToJsonb(&rv));
                        ptypes[np++] = JSONBOID;
                    }
                    pfree(rkey);
                    rkey = NULL;
                }
            }
        }
    }
    appendStringInfoString(&sql, " ORDER BY e.edge_id");
    pfree(ep_buf.data);

    ret = kept_text_run(sql.data, np, ptypes, pvals);
    pfree(sql.data);
    pfree(pvals);
    pfree(ptypes);

    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        /* Every relationship that matches, one row each (Merge5 [3]).
         * The SPI tuple table is read into datums first: the ON MATCH
         * actions run SPI themselves. */
        uint64      n = SPI_processed;
        uint64      mi;
        Datum      *edges = palloc(n * sizeof(Datum));

        for (mi = 0; mi < n; mi++)
        {
            bool        isnull;
            int64       edge_id = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[mi],
                                                              SPI_tuptable->tupdesc, 1, &isnull));
            bool        ep_null;
            Datum       eprops = SPI_getbinval(SPI_tuptable->vals[mi],
                                               SPI_tuptable->tupdesc, 3, &ep_null);
            int64       actual_from = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[mi],
                                                                  SPI_tuptable->tupdesc, 4, &isnull));
            int64       actual_to = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[mi],
                                                                SPI_tuptable->tupdesc, 5, &isnull));

            edges[mi] = cypher_build_edge_jsonb(edge_id, actual_from, actual_to,
                                                mn->rel_type, eprops, ep_null);
        }
        SPI_freetuptable(SPI_tuptable);
        for (mi = 0; mi < n; mi++)
            merge_emit_rel_row(mn, ctx, &base, rs, slot_count,
                               start_val, end_val, edges[mi], true);
        pfree(edges);
        return;
    }

    /* Nothing matched: create the relationship, from b to a for `<-`. */
    SPI_freetuptable(SPI_tuptable);
    {
        char       *rel_props_text = NULL;
        int64       edge_id;

        /* Under a transaction snapshot, refused if another transaction
         * created it where the snapshot cannot see it. */
        cypher_merge_creating(&lock);
        rel_type_id = mutate_edge_type_id(mn->rel_type);
        if (has_rel_props)
            rel_props_text = DatumGetCString(DirectFunctionCall1(jsonb_out,
                                                                 rel_props_datum));

        edge_id = cypher_edge_insert(from_id, to_id, (int) rel_type_id, ctx->graph_id,
                                     rel_props_text, "MERGE");
        ctx->counters.relationships_created++;
        ctx->counters.properties_set +=
            has_rel_props ? created_property_count(rel_props_datum) : 0;

        /* Scope: the insert's statement trigger (see the CREATE EDGE path).
         * Re-read at the clause's flush, after the ON CREATE actions, which
         * read it by membership alone (scope_exempt_edge). */
        cypher_scope_written_edge(ctx, edge_id, true);
        ctx->scope_exempt_edge = edge_id;
        merge_emit_rel_row(mn, ctx, &base, rs, slot_count, start_val, end_val,
                           cypher_build_edge_jsonb(edge_id, from_id, to_id, mn->rel_type,
                                                   has_rel_props ? rel_props_datum : (Datum) 0,
                                                   !has_rel_props),
                           false);
        ctx->scope_exempt_edge = 0;
    }
}

/*
 * Every input row's pattern lock, in one sorted order, before the first
 * row: two statements merging the same patterns in different orders take
 * the locks in the same order and do not deadlock each other (a deadlock
 * across statements stays possible; 40P01 is retryable).  The pattern's
 * properties are evaluated here and again for the row; each row takes its
 * own lock again, so a value that differs the second time is still locked.
 * A relationship row whose endpoints the scope hides is refused here, as
 * the row would be, before any lock is taken.
 */
static void
merge_lock_rows(CypherPlanMergeNode *mn, CypherExecContext *ctx,
                CypherResultSet *child_rs, int slot_count)
{
    CypherMergeLockDesc *descs = palloc(sizeof(CypherMergeLockDesc) *
                                        child_rs->row_count);
    int         i;

    for (i = 0; i < child_rs->row_count; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];
        Datum       props = (Datum) 0;

        if (mn->rel_type != NULL)
        {
            Datum       sv, ev;
            int64       sid = merge_bound_node(mn, ctx, row, mn->variable, &sv);
            int64       eid = merge_bound_node(mn, ctx, row, mn->end_variable, &ev);

            /* As the row itself does: refused before anything is locked. */
            mutate_require_visible_endpoints(ctx, sid, eid, "MERGE");
            if (mn->rel_properties)
            {
                CypherExecRow base = cypher_row_copy(row);

                row_ensure_slots(&base, slot_count);
                props = cypher_eval_expr(mn->rel_properties, &base, ctx);
            }
            merge_rel_desc(mn, ctx, sid, eid, props, &descs[i]);
        }
        else
        {
            if (mn->properties)
                props = cypher_eval_expr(mn->properties, row, ctx);
            merge_node_desc(mn, ctx, props, &descs[i]);
        }
    }
    cypher_merge_lock_all(descs, child_rs->row_count);
    pfree(descs);
}

/* One row of a node MERGE: the input row with the node bound (and the
 * single-node path), after the ON MATCH or ON CREATE actions. */
static void
merge_node_emit(CypherPlanMergeNode *mn, CypherExecContext *ctx,
                CypherExecRow *input_row, int var_slot, int slot_count,
                Datum node_jb, bool matched, CypherResultSet *rs)
{
    CypherExecRow new_row = cypher_row_copy(input_row);
    CypherPlanNode **actions = matched ? mn->on_match_plans : mn->on_create_plans;
    int         nactions = matched ? mn->on_match_count : mn->on_create_count;
    int         j;

    row_ensure_slots(&new_row, slot_count);
    if (var_slot >= 0 && var_slot < slot_count)
    {
        new_row.values[var_slot] = node_jb;
        new_row.nulls[var_slot] = false;
    }
    /* Bind named path for single-node MERGE (Merge1 [13]). */
    if (mn->path_slot >= 0 && mn->path_slot < slot_count && mn->rel_type == NULL)
    {
        Datum       elems[1] = {node_jb};

        new_row.values[mn->path_slot] = cypher_make_path_jsonb(elems, 1);
        new_row.nulls[mn->path_slot] = false;
    }
    for (j = 0; j < nactions; j++)
        apply_merge_action_inline(actions[j], &new_row, ctx);
    cypher_rs_add_row(rs, &new_row);
}

/* A path MERGE lock's bound endpoint: the node's id. */
static int64
merge_path_endpoint(CypherExecContext *ctx, CypherExecRow *row, const char *var)
{
    int         slot = cypher_var_table_lookup(ctx->vars, var);
    int64       id = 0;

    if (cypher_row_binding(row, slot, true) != CYPHER_BINDING_VALUE)
        ereport(ERROR,
                (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                 errmsg("MERGE cannot match or create a path through `%s`: the node is null",
                        var)));
    if (!write_node_id(row->values[slot], &id))
        ereport(ERROR,
                (errcode(ERRCODE_DATATYPE_MISMATCH),
                 errmsg("MERGE cannot match or create a path through `%s`: it is not a node",
                        var)));
    return id;
}

/* The row's lock descriptors of a path MERGE (plan_merge_path). */
static CypherMergeLockDesc *
merge_path_descs(CypherPlanMergeNode *mn, CypherExecContext *ctx, CypherExecRow *row,
                 int slot_count)
{
    CypherMergeLockDesc *descs = palloc0(sizeof(CypherMergeLockDesc) *
                                         Max(mn->path_lock_count, 1));
    CypherExecRow base = cypher_row_copy(row);
    int         i;

    row_ensure_slots(&base, slot_count);
    for (i = 0; i < mn->path_lock_count; i++)
    {
        CypherMergePathLock *lk = &mn->path_locks[i];
        CypherMergeLockDesc *d = &descs[i];

        d->graph_id = merge_graph(ctx);
        d->tenant = ctx->scope_tenant_id;
        d->properties = lk->properties ? cypher_eval_expr(lk->properties, &base, ctx)
            : (Datum) 0;
        if (lk->is_rel)
        {
            int64       sid = merge_path_endpoint(ctx, &base, lk->start_var);
            int64       eid = merge_path_endpoint(ctx, &base, lk->end_var);

            mutate_require_visible_endpoints(ctx, sid, eid, "MERGE");
            d->kind = CYPHER_MERGE_LOCK_RELATIONSHIP;
            d->rel_type = lk->rel_type;
            d->start_id = sid;
            d->end_id = eid;
        }
        else
        {
            d->kind = CYPHER_MERGE_LOCK_NODE;
            d->label_count = lk->label_count;
            d->labels = (const char *const *) lk->labels;
        }
    }
    return descs;
}

/* Every input row's locks of a path MERGE, before its first row: one
 * sorted order for the statement, and its gate when the patterns are
 * many (cypher_merge_lock_all).  A pattern names only what the input row
 * binds, so no row's locks wait on the rows before it.  Each row takes
 * its own again, which costs nothing when they are held and is the lock
 * itself when a property expression gives another value the second time. */
static void
merge_path_lock_rows(CypherPlanMergeNode *mn, CypherExecContext *ctx,
                     CypherResultSet *child_rs, int slot_count)
{
    CypherMergeLockDesc *all;
    int         i;

    if (child_rs->row_count <= 1 || mn->path_lock_count <= 0)
        return;
    all = palloc(sizeof(CypherMergeLockDesc) * (Size) child_rs->row_count *
                 mn->path_lock_count);
    for (i = 0; i < child_rs->row_count; i++)
    {
        CypherMergeLockDesc *descs = merge_path_descs(mn, ctx, &child_rs->rows[i],
                                                      slot_count);

        memcpy(&all[(Size) i * mn->path_lock_count], descs,
               sizeof(CypherMergeLockDesc) * mn->path_lock_count);
        pfree(descs);
    }
    cypher_merge_lock_all(all, child_rs->row_count * mn->path_lock_count);
    pfree(all);
}

/*
 * The rows of a path MERGE that matched nothing and wait to be created
 * together.  feed holds them in input order, rowof[j] the input row of the
 * j-th; slots is an open-addressed set of their patterns' keys (zero: an
 * empty slot), and used[] the slots filled, to empty it again.
 */
#define MERGE_PATH_BATCH_ROWS 10000
#define MERGE_PATH_KEY_SLOTS 32768

/* Rows a path MERGE created in a write of more than one row, for the
 * backend: read by pdb_expand_cache_stats(), so a test can tell the rows
 * were written together and not each in its turn. */
static int64 merge_path_batch_rows = 0;

int64
cypher_merge_path_batch_row_count(void)
{
    return merge_path_batch_rows;
}

typedef struct MergePathBatch
{
    CypherResultSet *feed;
    int        *rowof;
    uint64     *slots;
    int        *used;
    int         key_writes;     /* writes made because a key repeated */
    int         deferred;       /* rows deferred so far */
} MergePathBatch;

/*
 * Whether this MERGE may write the paths it creates together.  A row's
 * match must then never depend on a path an earlier row has yet to write,
 * unless the two rows' patterns have the same key (the later row waits for
 * the write, merge_path_key_waits).  That holds when everything a row
 * creates is new and joined only to itself: no element bound before, no
 * variable twice, relationships directed (the plan's path_batch_shape), so
 * a match that uses any of an unwritten path lies wholly inside it and
 * equals the pattern that created it at every position.  No action, whose
 * write a later row's match could read; property maps built from values
 * alone and without a function call, so the map the lock was keyed on is
 * the map the create evaluates again.  And the conditions under which the
 * node and relationship creates write many rows at once, asked here for
 * the whole pattern: never under a scope, a tenant, a restricted session
 * or row security, where each row's create is checked as it is written.
 * plexaridb.merge_path_batch off creates each row's path in its turn.
 */
static bool
merge_path_batch_applies(CypherPlanMergeNode *mn, CypherExecContext *ctx,
                         CypherResultSet *child_rs)
{
    int         i;

    if (!plexaridb_merge_path_batch || !mn->path_batch_shape ||
        child_rs->row_count < 2 ||
        mn->on_match_count != 0 || mn->on_create_count != 0 ||
        !plexaridb_create_node_batch || !plexaridb_create_edge_batch ||
        pdb_external_graph(ctx->graph_id) ||
        cypher_exec_scope_active(ctx) || pdb_tenant_active() ||
        pdb_session_restricted() || pdb_row_security_restricts() ||
        create_hook_enabled(true) || create_hook_enabled(false) ||
        create_table_runs_user_trigger("pdb_nodes") ||
        create_table_runs_user_trigger("pdb_edges_topology") ||
        create_table_runs_user_trigger("pdb_edge_payload"))
        return false;
    for (i = 0; i < mn->path_prop_count; i++)
    {
        bool        calls = false;

        if (!create_props_value_only(mn->path_props[i], &calls) || calls)
            return false;
    }
    return true;
}

/* A row's key: its patterns' lock keys, in the pattern's order.  Never
 * zero. */
static uint64
merge_path_row_key(const CypherMergeLockDesc *descs, int n)
{
    uint64      h = 0;
    int         i;

    for (i = 0; i < n; i++)
        h = hash_combine64(h, cypher_merge_lock_pattern_key(&descs[i]));
    return h != 0 ? h : 1;
}

/* Whether a waiting row has this key; with add, the key joins the set. */
static bool
merge_path_key_waits(MergePathBatch *b, uint64 key, bool add)
{
    uint32      at = (uint32) (key & (MERGE_PATH_KEY_SLOTS - 1));

    while (b->slots[at] != 0)
    {
        if (b->slots[at] == key)
            return true;
        at = (at + 1) & (MERGE_PATH_KEY_SLOTS - 1);
    }
    if (add)
    {
        b->used[b->feed->row_count] = (int) at;
        b->slots[at] = key;
    }
    return false;
}

/*
 * The snapshot a row's match and create run under, pushed for the caller
 * to pop.  Under READ COMMITTED a new one: the match reads what committed
 * while the row waited for its locks, so a creator that held them is seen,
 * not duplicated.  Under REPEATABLE READ the transaction's, which
 * cypher_merge_creating refuses to create under where it hides another
 * creator; a copy carrying the current command, so the match sees what the
 * statement's earlier rows created.
 */
static void
merge_path_push_snapshot(void)
{
    if (!IsolationUsesXactSnapshot())
        PushActiveSnapshot(GetTransactionSnapshot());
    else
    {
        PushCopiedSnapshot(GetActiveSnapshot());
        UpdateActiveSnapshotCommandId();
    }
}

/*
 * Creates the waiting rows' paths, the pattern's CREATE fed all of them:
 * each node position's rows in one statement, then each relationship's.
 * found_of[i] becomes input row i's created row.
 */
static void
merge_path_write_waiting(CypherPlanMergeNode *mn, CypherExecContext *ctx,
                         MergePathBatch *b, CypherResultSet **found_of)
{
    CypherResultSet *saved_feed = ctx->foreach_feed_rs;
    CypherResultSet *volatile made = NULL;
    int         n = b->feed->row_count;
    int         j;

    if (n == 0)
        return;
    merge_path_push_snapshot();
    ctx->foreach_feed_rs = b->feed;
    PG_TRY();
    {
        made = cypher_exec_plan(mn->path_create, ctx);
    }
    PG_FINALLY();
    {
        ctx->foreach_feed_rs = saved_feed;
        PopActiveSnapshot();
    }
    PG_END_TRY();
    if (made == NULL || made->row_count != n)
        elog(ERROR, "a path MERGE created %d rows for %d input rows",
             made != NULL ? made->row_count : 0, n);
    for (j = 0; j < n; j++)
    {
        CypherResultSet *one = palloc0(sizeof(CypherResultSet));

        cypher_rs_init(one);
        cypher_rs_add_row(one, &made->rows[j]);
        found_of[b->rowof[j]] = one;
        b->slots[b->used[j]] = 0;
    }
    if (n > 1)
        merge_path_batch_rows += n;
    b->feed = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(b->feed);
}

/*
 * MERGE of a path (plan_merge_path), per input row: its locks taken, the
 * whole pattern matched over the row; every match is a row (ON MATCH), and
 * when there is none the pattern is created once (ON CREATE), after the
 * snapshot check of each lock's pattern.  The rows before this one were
 * made visible first, so a key repeated in the input matches what an
 * earlier row created.
 *
 * Where the paths may be written together (merge_path_batch_applies), a
 * row that matched nothing waits instead, and the waiting rows are created
 * at once: before the match of a row whose key one of them has, at 10,000
 * rows, and after the last row.  When the keys repeat so often that the
 * writes carry under two rows each, the rest of the rows are created each
 * in its turn.
 */
static CypherResultSet *
exec_merge_path(CypherPlanMergeNode *mn, CypherExecContext *ctx,
                CypherResultSet *child_rs, int slot_count)
{
    CypherResultSet *rs = palloc0(sizeof(CypherResultSet));
    CypherResultSet *saved_feed = ctx->foreach_feed_rs;
    bool        batch;
    CypherResultSet **found_of = NULL;
    MergePathBatch waiting;
    int         i, j, k;

    cypher_rs_init(rs);
    merge_path_lock_rows(mn, ctx, child_rs, slot_count);
    /* Asked once the locks are held: what was committed while this
     * statement waited for them (a trigger, a hook, row security) is seen. */
    batch = merge_path_batch_applies(mn, ctx, child_rs);
    if (batch)
    {
        found_of = (CypherResultSet **)
            palloc_extended(sizeof(CypherResultSet *) * child_rs->row_count,
                            MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        memset(&waiting, 0, sizeof(waiting));
        waiting.feed = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(waiting.feed);
        waiting.rowof = palloc(sizeof(int) * MERGE_PATH_BATCH_ROWS);
        waiting.used = palloc(sizeof(int) * MERGE_PATH_BATCH_ROWS);
        waiting.slots = palloc0(sizeof(uint64) * MERGE_PATH_KEY_SLOTS);
    }
    for (i = 0; i < child_rs->row_count; i++)
    {
        CypherExecRow *input_row = &child_rs->rows[i];
        CypherMergeLockDesc *descs;
        CypherResultSet *feed;
        CypherResultSet *volatile found = NULL;
        CypherExecRow fed;
        volatile bool matched = false;
        volatile bool waits = false;
        uint64      key = 0;

        CHECK_FOR_INTERRUPTS();
        descs = merge_path_descs(mn, ctx, input_row, slot_count);
        cypher_merge_lock_all(descs, mn->path_lock_count);
        if (batch)
        {
            key = merge_path_row_key(descs, mn->path_lock_count);
            if (merge_path_key_waits(&waiting, key, false))
            {
                merge_path_write_waiting(mn, ctx, &waiting, found_of);
                waiting.key_writes++;
                if (waiting.deferred >= 16 &&
                    waiting.key_writes * 2 > waiting.deferred)
                    batch = false;
            }
        }
        CommandCounterIncrement();

        feed = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(feed);
        fed = cypher_row_copy(input_row);
        row_ensure_slots(&fed, slot_count);
        cypher_rs_add_row(feed, &fed);

        merge_path_push_snapshot();
        ctx->foreach_feed_rs = feed;
        PG_TRY();
        {
            found = cypher_exec_plan(mn->path_match, ctx);
            matched = found != NULL && found->row_count > 0;
            if (!matched)
            {
                for (k = 0; k < mn->path_lock_count; k++)
                    cypher_merge_creating(&descs[k]);
                if (batch)
                    waits = true;
                else
                    found = cypher_exec_plan(mn->path_create, ctx);
            }
        }
        PG_FINALLY();
        {
            ctx->foreach_feed_rs = saved_feed;
            PopActiveSnapshot();
        }
        PG_END_TRY();

        pfree(descs);
        if (waits)
        {
            CypherExecRow kept = cypher_row_copy(input_row);

            row_ensure_slots(&kept, slot_count);
            (void) merge_path_key_waits(&waiting, key, true);
            waiting.rowof[waiting.feed->row_count] = i;
            cypher_rs_add_row(waiting.feed, &kept);
            waiting.deferred++;
            if (waiting.feed->row_count >= MERGE_PATH_BATCH_ROWS)
                merge_path_write_waiting(mn, ctx, &waiting, found_of);
            continue;
        }
        if (found_of != NULL)
        {
            /* No action runs where rows wait: the row is as the match or
             * the create left it. */
            found_of[i] = found;
            continue;
        }
        for (j = 0; found != NULL && j < found->row_count; j++)
        {
            CypherExecRow out = cypher_row_copy(&found->rows[j]);
            CypherPlanNode **actions = matched ? mn->on_match_plans : mn->on_create_plans;
            int         nactions = matched ? mn->on_match_count : mn->on_create_count;

            row_ensure_slots(&out, slot_count);
            for (k = 0; k < nactions; k++)
                apply_merge_action_inline(actions[k], &out, ctx);
            cypher_rs_add_row(rs, &out);
        }
    }
    if (found_of != NULL)
    {
        merge_path_write_waiting(mn, ctx, &waiting, found_of);
        for (i = 0; i < child_rs->row_count; i++)
            for (j = 0; found_of[i] != NULL && j < found_of[i]->row_count; j++)
            {
                CypherExecRow out = cypher_row_copy(&found_of[i]->rows[j]);

                row_ensure_slots(&out, slot_count);
                cypher_rs_add_row(rs, &out);
            }
        pfree(found_of);
        pfree(waiting.rowof);
        pfree(waiting.used);
        pfree(waiting.slots);
    }
    return rs;
}

/*
 * A node MERGE's match, all but its id narrowing and order: its scope, its
 * labels and each pattern property by Cypher equality -- a scalar through
 * the exact comparator ('9' is not 9; 9 is 9.0), a list or map by JSON
 * equality (ordered lists, maps by key, numbers numerically at any depth).
 * A null value is refused when planned.  With vals NULL the values are
 * literals; otherwise each is a parameter, $2 on ($1 is the caller's), its
 * text appended to vals and counted in *nvals, cast as the literal is.
 */
static void
merge_match_text(StringInfo sql, CypherPlanMergeNode *mn, const char *label,
                 Datum props, CypherExecContext *ctx, Datum *vals, int *nvals)
{
    appendStringInfoString(sql,
        "SELECT node_id, array_to_string(node_labels, ','), properties FROM pdb_nodes "
        "WHERE true");
    cypher_scope_clause(sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);

    if (mn->label_count > 0)
        append_label_cont_and_list(sql, "node_labels", mn->labels, mn->label_count);
    else if (strlen(label) > 0)
    {
        char *q = quote_literal_cstr(label);
        append_label_cont_and(sql, "node_labels", q);
        pfree(q);
    }

    if (DatumGetPointer(props) != NULL)
    {
        Jsonb *jb = DatumGetJsonbP(props);

        if (JsonContainerIsObject(&jb->root))
        {
            JsonbIterator *it = JsonbIteratorInit(&jb->root);
            JsonbValue v;
            JsonbIteratorToken r;

            r = JsonbIteratorNext(&it, &v, true);  /* WJB_BEGIN_OBJECT */

            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
            {
                if (r == WJB_KEY)
                {
                    char *key = pnstrdup(v.val.string.val, v.val.string.len);
                    JsonbValue val_v;
                    char  kind = 0;
                    char *valtxt = NULL;

                    r = JsonbIteratorNext(&it, &val_v, true);

                    if (val_v.type == jbvString)
                    {
                        kind = 's';
                        valtxt = pnstrdup(val_v.val.string.val, val_v.val.string.len);
                    }
                    else if (val_v.type == jbvNumeric)
                    {
                        kind = 'n';
                        valtxt = DatumGetCString(DirectFunctionCall1(numeric_out,
                                    NumericGetDatum(val_v.val.numeric)));
                    }
                    else if (val_v.type == jbvBool)
                    {
                        kind = 'b';
                        valtxt = pstrdup(val_v.val.boolean ? "true" : "false");
                    }
                    else if (val_v.type == jbvBinary)
                    {
                        Jsonb *vj = JsonbValueToJsonb(&val_v);

                        kind = 'j';
                        valtxt = DatumGetCString(DirectFunctionCall1(
                                     jsonb_out, JsonbPGetDatum(vj)));
                    }

                    if (kind != 0 && vals != NULL)
                    {
                        int paramno = 2 + *nvals;

                        vals[(*nvals)++] = CStringGetTextDatum(valtxt);
                        if (kind == 'j')
                            appendStringInfo(sql,
                                " AND pdb_nodes.properties->%s = $%d::jsonb",
                                quote_literal_cstr(key), paramno);
                        else
                            append_exact_prop_eq_param_sql(sql, "pdb_nodes", key,
                                                           kind, paramno);
                    }
                    else if (kind == 'j')
                        appendStringInfo(sql,
                            " AND pdb_nodes.properties->%s = %s::jsonb",
                            quote_literal_cstr(key), quote_literal_cstr(valtxt));
                    else if (kind != 0)
                        append_exact_prop_cmp_sql(sql, "pdb_nodes", key, CYP_OP_EQ,
                                                  kind, valtxt);
                    if (valtxt)
                        pfree(valtxt);
                    pfree(key);
                }
                else if (r == WJB_END_OBJECT)
                    break;
            }
        }
    }
}

/*
 * The match narrowed to the pairs' nodes (ids, n > 0), under the active
 * snapshot, each locked in id order: the text merge_match_text writes with
 * its values as parameters (the ids $1, the compared values $2 on), its
 * plan kept for the text (kept_text_plan), or one-shot.  The caller's sql
 * holds the text.
 */
static int
merge_match_kept(StringInfo sql, CypherPlanMergeNode *mn, const char *label,
                 Datum props, CypherExecContext *ctx, const int64 *ids, int n)
{
    int         nkeys = 0;
    int         nvals = 0;
    Datum      *vals;
    Oid        *types;
    Datum      *elems;
    SPIPlanPtr  plan;
    int         ret;
    int         i;

    if (DatumGetPointer(props) != NULL &&
        JsonContainerIsObject(&DatumGetJsonbP(props)->root))
        nkeys = JsonContainerSize(&DatumGetJsonbP(props)->root);
    vals = palloc(sizeof(Datum) * (nkeys + 1));
    types = palloc(sizeof(Oid) * (nkeys + 1));

    merge_match_text(sql, mn, label, props, ctx, vals + 1, &nvals);
    appendStringInfoString(sql,
        " AND pdb_nodes.node_id = ANY($1::bigint[]) ORDER BY pdb_nodes.node_id FOR UPDATE");

    elems = palloc(sizeof(Datum) * n);
    for (i = 0; i < n; i++)
        elems[i] = Int64GetDatum(ids[i]);
    vals[0] = PointerGetDatum(construct_array(elems, n, INT8OID, 8, true,
                                              TYPALIGN_DOUBLE));
    pfree(elems);
    types[0] = INT8ARRAYOID;
    for (i = 1; i <= nvals; i++)
        types[i] = TEXTOID;

    plan = kept_text_plan(sql->data, nvals + 1, types);
    if (plan != NULL)
        return SPI_execute_snapshot(plan, vals, NULL, GetActiveSnapshot(),
                                    InvalidSnapshot, false, true, 0);
    plan = SPI_prepare(sql->data, nvals + 1, types);
    if (plan == NULL)
        elog(ERROR, "MERGE: preparing the match failed: %s",
             SPI_result_code_string(SPI_result));
    ret = SPI_execute_snapshot(plan, vals, NULL, GetActiveSnapshot(),
                               InvalidSnapshot, false, true, 0);
    SPI_freeplan(plan);
    return ret;
}

/* Matches a node MERGE found and locked without the statement. */
static int64 merge_match_native_count = 0;

int64
cypher_merge_match_native_count(void)
{
    return merge_match_native_count;
}

/*
 * May this MERGE's match read and lock its nodes directly?  Only where the
 * statement (merge_match_kept) would have been the caller's plain locking
 * read of the node table with conditions that have an exact form here:
 *
 *   - the default graph of a single-graph catalog with no engine scope, so
 *     the text adds no scope condition; no restricted session, no tenant;
 *   - every pattern value a string, number or boolean (containment by one
 *     pair); a list or map is compared by another operator in the text;
 *   - the table is the one the text's name resolves to, the caller holds
 *     SELECT and UPDATE on it, as FOR UPDATE needs, and no row security
 *     applies to it in any form (an owner or a bypass role on a table with
 *     policies takes the statement too);
 *   - the graph is not an external one, whose properties come from source
 *     SQL; the transaction may write, and is not in parallel mode.
 *
 * What the open relation must be is checked by the caller under its lock.
 */
static bool
merge_match_native_ok(Datum props, CypherExecContext *ctx, Oid *relid_out)
{
    Oid         relid;
    Oid         user = GetUserId();

    if (!plexaridb_merge_match_native ||
        !pdb_ctx_default_graph(ctx) || pdb_session_restricted() ||
        pdb_tenant_active() || pdb_external_graph(1) ||
        XactReadOnly || IsInParallelMode())
        return false;

    if (DatumGetPointer(props) != NULL)
    {
        Jsonb      *jb = DatumGetJsonbP(props);
        JsonbIterator *it;
        JsonbValue  v;
        JsonbIteratorToken r;

        if (!JsonContainerIsObject(&jb->root))
            return false;
        it = JsonbIteratorInit(&jb->root);
        while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
            if (r == WJB_VALUE &&
                !(v.type == jbvString || v.type == jbvNumeric || v.type == jbvBool))
                return false;
    }

    relid = pdb_relid("pdb_nodes");
    if (!OidIsValid(relid) || RelnameGetRelid("pdb_nodes") != relid ||
        pg_class_aclcheck(relid, user, ACL_SELECT) != ACLCHECK_OK ||
        pg_class_aclcheck(relid, user, ACL_UPDATE) != ACLCHECK_OK ||
        check_enable_rls(relid, InvalidOid, true) != RLS_NONE)
        return false;
    *relid_out = relid;
    return true;
}

/* The match's conditions on one node row: every label named, by the bytes
 * of the row's labels, and the pattern's pairs contained in its properties.
 * A row without labels carries none; one without properties holds no pair. */
static bool
merge_native_row_matches(TupleTableSlot *slot, AttrNumber labels_att,
                         AttrNumber props_att, char **labels, int nlabels,
                         Datum props)
{
    if (nlabels > 0)
    {
        ArrayType  *arr;
        Datum      *elems;
        bool       *enulls;
        int         nelems;
        int         i, j;

        if (slot->tts_isnull[labels_att - 1])
            return false;
        arr = DatumGetArrayTypeP(slot->tts_values[labels_att - 1]);
        deconstruct_array(arr, TEXTOID, -1, false, TYPALIGN_INT,
                          &elems, &enulls, &nelems);
        for (i = 0; i < nlabels; i++)
        {
            size_t      len = strlen(labels[i]);

            for (j = 0; j < nelems; j++)
                if (!enulls[j] && VARSIZE_ANY_EXHDR(elems[j]) == len &&
                    memcmp(VARDATA_ANY(elems[j]), labels[i], len) == 0)
                    break;
            if (j == nelems)
                return false;
        }
    }
    if (DatumGetPointer(props) != NULL)
    {
        if (slot->tts_isnull[props_att - 1])
            return false;
        if (!DatumGetBool(DirectFunctionCall2(jsonb_contains,
                                              slot->tts_values[props_att - 1],
                                              props)))
            return false;
        /* the gate admits scalars only; a list or map would compare whole */
        if (!inline_containers_equal(DatumGetJsonbP(props),
                                     &DatumGetJsonbP(slot->tts_values[props_att - 1])->root))
            return false;
    }
    return true;
}

/* A node row as the match returns it: the node value MERGE binds, built
 * in the caller's context from the slot before another row is read. */
static Datum
merge_native_row_value(TupleTableSlot *slot, AttrNumber labels_att,
                       AttrNumber props_att)
{
    StringInfoData buf;
    bool        pnull = slot->tts_isnull[props_att - 1];

    initStringInfo(&buf);
    if (!slot->tts_isnull[labels_att - 1])
    {
        ArrayType  *arr = DatumGetArrayTypeP(slot->tts_values[labels_att - 1]);
        Datum      *elems;
        bool       *enulls;
        int         nelems;
        int         j;

        deconstruct_array(arr, TEXTOID, -1, false, TYPALIGN_INT,
                          &elems, &enulls, &nelems);
        for (j = 0; j < nelems; j++)
        {
            if (enulls[j])
                continue;           /* array_to_string skips a null */
            if (buf.len > 0)
                appendStringInfoChar(&buf, ',');
            appendBinaryStringInfo(&buf, VARDATA_ANY(elems[j]),
                                   VARSIZE_ANY_EXHDR(elems[j]));
        }
    }
    return cypher_build_node_jsonb(DatumGetInt64(slot->tts_values[0]), buf.data,
                                   pnull ? (Datum) 0 : slot->tts_values[props_att - 1],
                                   pnull);
}

static int
merge_native_id_cmp(const void *a, const void *b)
{
    int64       x = *(const int64 *) a;
    int64       y = *(const int64 *) b;

    return x < y ? -1 : x > y;
}

/*
 * The match merge_match_kept runs, without the statement: each of the
 * pairs' nodes, in id order, read under the active snapshot, checked
 * against the pattern, and -- a row that passes -- locked through the
 * table's own row lock as FOR UPDATE locks it.  A node the pattern does
 * not match is never locked, so it is never waited for.  After a wait that
 * another transaction's committed change ended, READ COMMITTED checks the
 * latest version and returns that; a transaction snapshot fails to
 * serialize; a node deleted meanwhile is no match under READ COMMITTED.
 *
 * False, with nothing read or locked, where the statement has to run
 * (merge_match_native_ok, or a table the store does not serve as written).
 * Otherwise *out holds the matches' node values, *nout of them.
 */
static bool
merge_match_native(CypherPlanMergeNode *mn, const char *label, Datum props,
                   CypherExecContext *ctx, const int64 *ids, int n,
                   Datum **out, int *nout)
{
    Oid         relid;
    Relation    rel;
    TupleTableSlot *slot;
    TupleTableSlot *lockslot;
    GsDeltaView *view;
    AttrNumber  props_att;
    AttrNumber  labels_att;
    Form_pg_attribute lattr;
    char      **labels = mn->labels;
    int         nlabels = mn->label_count;
    char       *one_label[1];
    int64      *sorted;
    Snapshot    snap = GetActiveSnapshot();
    int         flags = TUPLE_LOCK_FLAG_LOCK_UPDATE_IN_PROGRESS;
    int         i;

    if (!merge_match_native_ok(props, ctx, &relid))
        return false;

    rel = table_open(relid, RowShareLock);
    props_att = get_attnum(relid, "properties");
    labels_att = get_attnum(relid, "node_labels");
    if (rel->rd_rel->relam != get_am_oid("pdb_graph_am", true) ||
        pdb_tam_relation_kind(rel) != PDB_TAM_KIND_NODE ||
        rel->rd_rel->relhasrules ||
        props_att == InvalidAttrNumber || labels_att == InvalidAttrNumber)
    {
        table_close(rel, RowShareLock);
        return false;
    }
    lattr = TupleDescAttr(RelationGetDescr(rel), labels_att - 1);
    if (OidIsValid(lattr->attcollation) &&
        !get_collation_isdeterministic(lattr->attcollation))
    {
        table_close(rel, RowShareLock);
        return false;
    }

    if (nlabels == 0 && label[0] != '\0')
    {
        one_label[0] = (char *) label;
        labels = one_label;
        nlabels = 1;
    }
    if (!IsolationUsesXactSnapshot())
        flags |= TUPLE_LOCK_FLAG_FIND_LAST_VERSION;

    sorted = palloc(sizeof(int64) * n);
    memcpy(sorted, ids, sizeof(int64) * n);
    qsort(sorted, n, sizeof(int64), merge_native_id_cmp);

    *out = palloc(sizeof(Datum) * n);
    *nout = 0;
    slot = MakeSingleTupleTableSlot(RelationGetDescr(rel), &TTSOpsVirtual);
    lockslot = table_slot_create(rel, NULL);
    view = graph_store_delta_view_open(snap);

    for (i = 0; i < n; i++)
    {
        ItemPointerData tid;
        TM_FailureData tmfd;
        TM_Result   res;
        Datum       value;

        if (i > 0 && sorted[i] == sorted[i - 1])
            continue;
        if (!pdb_tam_fetch_node_row(view, sorted[i], slot))
            continue;
        if (!merge_native_row_matches(slot, labels_att, props_att, labels, nlabels, props))
            continue;
        value = merge_native_row_value(slot, labels_att, props_att);
        tid = slot->tts_tid;

        /* the row just read, under snap, nothing written since: the lock
         * is handed it rather than reading it again */
        (void) GetCurrentCommandId(true);   /* marked used, as tuple_lock's caller marks it */
        if (plexaridb_merge_lock_read_row)
            res = pdb_tam_node_lock_read(rel, slot, snap, lockslot, LockTupleExclusive,
                                         LockWaitBlock, flags, &tmfd);
        else
            res = table_tuple_lock(rel, &tid, snap, lockslot, GetCurrentCommandId(true),
                                   LockTupleExclusive, LockWaitBlock, flags, &tmfd);
        switch (res)
        {
            case TM_Ok:
                if (tmfd.traversed)
                {
                    /* another transaction's committed version: the row
                     * the pattern is checked against, and the one bound */
                    slot_getallattrs(lockslot);
                    if (!merge_native_row_matches(lockslot, labels_att, props_att,
                                                  labels, nlabels, props))
                        continue;
                    value = merge_native_row_value(lockslot, labels_att, props_att);
                }
                break;
            case TM_Updated:
                if (IsolationUsesXactSnapshot())
                    ereport(ERROR,
                            (errcode(ERRCODE_T_R_SERIALIZATION_FAILURE),
                             errmsg("could not serialize access due to concurrent update")));
                elog(ERROR, "MERGE: unexpected row lock status: %u", res);
                break;
            case TM_Deleted:
                if (IsolationUsesXactSnapshot())
                    ereport(ERROR,
                            (errcode(ERRCODE_T_R_SERIALIZATION_FAILURE),
                             errmsg("could not serialize access due to concurrent update")));
                continue;
            case TM_SelfModified:
            case TM_WouldBlock:
                continue;
            default:
                elog(ERROR, "MERGE: unexpected row lock status: %u", res);
        }
        (*out)[(*nout)++] = value;
    }

    graph_store_delta_view_close(view);
    ExecDropSingleTupleTableSlot(lockslot);
    ExecDropSingleTupleTableSlot(slot);
    table_close(rel, NoLock);       /* held to the transaction's end, as the statement's */
    pfree(sorted);
    merge_match_native_count++;
    return true;
}

/*
 * The nodes a MERGE over many rows creates, written in statements of many
 * rows (create_node_batch_insert), not one a row.  A row that matches
 * nothing holds its node: a placeholder keeps its place in the answer, and
 * a later row of the same pattern binds that node, as its match would have
 * found it -- the rows' patterns have one set of keys, so a node holds a
 * row's pattern exactly when its map equals the pattern (numbers by value,
 * as the match compares them).  A row whose keys differ, and the clause's
 * end, write what is held first; then each placeholder is the row the
 * per-row path gives.  Only a MERGE whose creates no action follows (no ON
 * CREATE or ON MATCH: an action's write could change what a later row
 * matches), with labels and a properties map that reads no graph, under
 * create_node_batch's conditions.  plexaridb.merge_node_batch off creates
 * one a row.  The SET items chained above it are written into the creates
 * where they fold (merge_batch_fold_chain): a held node keeps its pattern
 * for matching and is inserted with the items' values for its first row.
 */
typedef struct MergeHeld
{
    Datum       props;          /* the pattern, the node's map */
    uint32      hash;
    int         next;           /* bucket chain */
    int64       id;
    Datum       stored;
    Datum       insert;         /* the pattern with the folded items, or 0 */
} MergeHeld;

typedef struct MergePlaceholder
{
    int         rs_row;         /* its row in the answer */
    int         held;
    int         input;          /* its input row */
    bool        matched;        /* bound by a later row */
} MergePlaceholder;

typedef struct MergeDefer
{
    Jsonb      *keys;           /* the first held pattern: the key set */
    MergeHeld  *held;
    int         nheld, capheld;
    int        *buckets;
    int         nbuckets;
    MergePlaceholder *ph;
    int         nph, capph;
    int         written;        /* held nodes written so far */
    char       *label_csv;
    const char *node_type;
    Datum       labels;
    const CypherPlanSetProp *fold;  /* the SET items to fold, or NULL */
    bool       *folded;         /* per answer row: created with them */
    int         capfolded;
    int         nfolded;
} MergeDefer;

static bool
merge_defer_applies(CypherPlanMergeNode *mn, CypherExecContext *ctx,
                    CypherResultSet *child_rs, const CypherPlanSetProp *fold_offer)
{
    bool        calls = false;

    return plexaridb_merge_node_batch && child_rs->row_count > 1 &&
        (fold_offer == NULL || merge_batch_fold_chain(fold_offer) == mn) &&
        mn->rel_type == NULL && mn->path_match == NULL &&
        mn->label_count >= 1 && mn->properties != NULL &&
        mn->on_create_count == 0 && mn->on_match_count == 0 &&
        !pdb_external_graph(ctx->graph_id) &&
        !cypher_exec_scope_active(ctx) &&
        !pdb_session_restricted() &&
        !pdb_row_security_restricts() &&
        create_props_value_only(mn->properties, &calls) &&
        !(calls && create_udf_shadows()) &&
        !create_hook_enabled(true) &&
        !create_table_runs_user_trigger("pdb_nodes");
}

static MergeDefer *
merge_defer_begin(CypherPlanMergeNode *mn, int nrows)
{
    MergeDefer *d = palloc0(sizeof(MergeDefer));
    Datum      *ld = palloc(sizeof(Datum) * mn->label_count);
    StringInfoData csv;
    int         i;

    initStringInfo(&csv);
    for (i = 0; i < mn->label_count; i++)
    {
        if (i > 0)
            appendStringInfoChar(&csv, ',');
        appendStringInfoString(&csv, mn->labels[i]);
        ld[i] = CStringGetTextDatum(mn->labels[i]);
    }
    d->label_csv = csv.data;
    d->node_type = mn->labels[0];
    d->labels = PointerGetDatum(construct_array_builtin(ld, mn->label_count, TEXTOID));
    d->nbuckets = 1024;
    while (d->nbuckets < nrows && d->nbuckets < (1 << 20))
        d->nbuckets <<= 1;
    d->buckets = palloc_extended(sizeof(int) * d->nbuckets, MCXT_ALLOC_HUGE);
    memset(d->buckets, -1, sizeof(int) * d->nbuckets);
    return d;
}

/* The same keys, in the order the maps keep them. */
static bool
merge_defer_same_keys(Jsonb *a, Jsonb *b)
{
    JsonbIterator *ia, *ib;
    JsonbValue  va, vb;
    JsonbIteratorToken ta, tb;

    if (!JB_ROOT_IS_OBJECT(a) || !JB_ROOT_IS_OBJECT(b) ||
        JB_ROOT_COUNT(a) != JB_ROOT_COUNT(b))
        return false;
    ia = JsonbIteratorInit(&a->root);
    ib = JsonbIteratorInit(&b->root);
    for (;;)
    {
        ta = JsonbIteratorNext(&ia, &va, true);
        tb = JsonbIteratorNext(&ib, &vb, true);
        if (ta != tb)
            return false;
        if (ta == WJB_DONE)
            return true;
        if (ta == WJB_KEY &&
            (va.val.string.len != vb.val.string.len ||
             memcmp(va.val.string.val, vb.val.string.val, va.val.string.len) != 0))
            return false;
    }
}

/* May this row's pattern be answered by what is held?  Its keys are the
 * held ones' (the first row held sets them). */
static bool
merge_defer_fits(MergeDefer *d, Datum props)
{
    return d->keys == NULL || merge_defer_same_keys(d->keys, DatumGetJsonbP(props));
}

static int
merge_defer_find(MergeDefer *d, Datum props, uint32 *hash_out)
{
    uint32      h = DatumGetUInt32(DirectFunctionCall1(jsonb_hash, props));
    int         k;

    *hash_out = h;
    for (k = d->buckets[h & (d->nbuckets - 1)]; k >= 0; k = d->held[k].next)
        if (d->held[k].hash == h &&
            compareJsonbContainers(&DatumGetJsonbP(d->held[k].props)->root,
                                   &DatumGetJsonbP(props)->root) == 0)
            return k;
    return -1;
}

static void
merge_defer_placeholder(MergeDefer *d, CypherResultSet *rs, CypherExecRow *input_row,
                        int input, int held, bool matched)
{
    CypherExecRow ph = cypher_row_copy(input_row);

    if (d->nph == d->capph)
    {
        d->capph = d->capph ? d->capph * 2 : 64;
        d->ph = d->ph ? repalloc_huge(d->ph, sizeof(MergePlaceholder) * d->capph)
            : palloc_extended(sizeof(MergePlaceholder) * d->capph, MCXT_ALLOC_HUGE);
    }
    d->ph[d->nph].rs_row = rs->row_count;
    d->ph[d->nph].held = held;
    d->ph[d->nph].input = input;
    d->ph[d->nph].matched = matched;
    d->nph++;
    cypher_rs_add_row(rs, &ph);
}

/* A node held for this row's pattern; its placeholder in the answer. */
static void
merge_defer_hold(MergeDefer *d, CypherResultSet *rs, CypherExecRow *input_row,
                 int input, Datum props, uint32 hash)
{
    int         k;

    if (d->nheld == d->capheld)
    {
        d->capheld = d->capheld ? d->capheld * 2 : 64;
        d->held = d->held ? repalloc_huge(d->held, sizeof(MergeHeld) * d->capheld)
            : palloc_extended(sizeof(MergeHeld) * d->capheld, MCXT_ALLOC_HUGE);
    }
    k = d->nheld++;
    d->held[k].props = props;
    d->held[k].hash = hash;
    d->held[k].id = 0;
    d->held[k].stored = (Datum) 0;
    d->held[k].insert = (Datum) 0;
    d->held[k].next = d->buckets[hash & (d->nbuckets - 1)];
    d->buckets[hash & (d->nbuckets - 1)] = k;
    if (d->keys == NULL)
        d->keys = DatumGetJsonbP(props);
    merge_defer_placeholder(d, rs, input_row, input, k, false);
}

/*
 * What is held, written: the ids drawn in row order, a statement of many
 * rows, one a row if it met an id another transaction was inserting
 * (create_node_batch_insert); then every placeholder made the row the
 * per-row path gives, and the held set emptied.
 */
static void
merge_defer_flush(MergeDefer *d, CypherPlanMergeNode *mn, CypherExecContext *ctx,
                  CypherResultSet *child_rs, CypherResultSet *rs, int var_slot,
                  int slot_count)
{
    int         n = d->nheld - d->written;
    int         lo, m, j, i;

    if (n > 0)
    {
        int64      *ids = palloc_extended(sizeof(int64) * n, MCXT_ALLOC_HUGE);
        Datum      *props = palloc_extended(sizeof(Datum) * n, MCXT_ALLOC_HUGE);
        bool       *props_null = palloc_extended(sizeof(bool) * n,
                                                 MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        Datum      *stored = palloc_extended(sizeof(Datum) * n,
                                             MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (j = 0; j < n; j++)
        {
            MergeHeld  *h = &d->held[d->written + j];

            props[j] = h->insert != (Datum) 0 ? h->insert : h->props;
        }
        for (lo = 0; lo < n; lo += m)
        {
            m = create_batch_chunk(props, props_null, lo, n, CREATE_NODE_BATCH_ROWS);
            pdb_tam_next_node_ids(ids + lo, m);
            if (create_node_batch_insert(ids + lo, props + lo, props_null + lo, m,
                                         d->node_type, ctx->graph_id, d->labels,
                                         stored + lo))
                continue;
            for (j = lo; j < lo + m; j++)
            {
                char       *text = DatumGetCString(DirectFunctionCall1(jsonb_out, props[j]));

                CHECK_FOR_INTERRUPTS();
                ids[j] = create_node_insert_row(d->node_type, text, ctx->graph_id,
                                                d->labels, &stored[j]);
                pfree(text);
            }
        }
        for (j = 0; j < n; j++)
        {
            MergeHeld  *h = &d->held[d->written + j];

            h->id = ids[j];
            h->stored = stored[j];
            ctx->counters.nodes_created++;
            ctx->counters.properties_set += created_property_count(h->props);
            ctx->counters.labels_added += created_label_count(mn->labels, mn->label_count);
            cypher_scope_written_node(ctx, h->id);
        }
        pfree(ids);
        pfree(props);
        pfree(props_null);
        pfree(stored);
        d->written = d->nheld;
    }
    /* An answer row a mark: a MERGE that matches several nodes answers
     * more rows than its input. */
    if (d->fold != NULL && d->capfolded < rs->row_count)
    {
        int         cap = Max(rs->row_count, d->capfolded * 2);

        d->folded = d->folded == NULL
            ? palloc_extended(sizeof(bool) * cap, MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO)
            : repalloc_huge(d->folded, sizeof(bool) * cap);
        memset(d->folded + d->capfolded, 0, sizeof(bool) * (cap - d->capfolded));
        d->capfolded = cap;
    }
    for (i = 0; i < d->nph; i++)
    {
        MergePlaceholder *p = &d->ph[i];
        MergeHeld  *h = &d->held[p->held];
        CypherResultSet one;
        Datum       node_jb;

        node_jb = cypher_build_node_jsonb(h->id, d->label_csv,
                                          h->stored != (Datum) 0 ? h->stored
                                          : h->insert != (Datum) 0 ? h->insert : h->props,
                                          false);
        if (h->insert != (Datum) 0 && !p->matched)
        {
            d->folded[p->rs_row] = true;
            d->nfolded++;
        }
        /* No action runs (merge_defer_applies), so no exemption is held. */
        cypher_rs_init(&one);
        merge_node_emit(mn, ctx, &child_rs->rows[p->input], var_slot, slot_count,
                        node_jb, p->matched, &one);
        rs->rows[p->rs_row] = one.rows[0];
    }
    /* Held nodes are in the table now: a later row's match finds them. */
    d->nph = 0;
    d->nheld = 0;
    d->written = 0;
    d->keys = NULL;
    memset(d->buckets, -1, sizeof(int) * d->nbuckets);
}

/* ============================================================================
 * MergeNode: MERGE (n:Label {props}) — find or create
 * Supports ON CREATE SET and ON MATCH SET via CypherPlanMergeNode.
 * ============================================================================ */

CypherResultSet *
exec_merge_node(CypherPlanMergeNode *mn, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    int slot_count;
    int i;
    const CypherPlanSetProp *fold_offer = NULL;
    MergeDefer *defer = NULL;

    /* The SET items above, offered for the create; taken now, so nothing
     * in this MERGE's input sees the offer. */
    if (ctx->merge_fold_top != NULL &&
        (merge_fold_chain(ctx->merge_fold_top) == mn ||
         merge_batch_fold_chain(ctx->merge_fold_top) == mn))
    {
        fold_offer = ctx->merge_fold_top;
        ctx->merge_fold_top = NULL;
    }

    /* Get input rows or create a single empty row */
    if (mn->base.child)
        child_rs = cypher_exec_plan(mn->base.child, ctx);
    else if (ctx->foreach_feed_rs != NULL)
        child_rs = ctx->foreach_feed_rs;
    else
    {
        CypherExecRow empty;
        child_rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(child_rs);
        cypher_row_init(&empty, ctx->vars->count > 0 ? ctx->vars->count : 1);
        cypher_rs_add_row(child_rs, &empty);
    }

    if (child_rs == NULL)
        return NULL;

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    slot_count = ctx->vars->count;
    if (slot_count == 0) slot_count = 1;

    if (mn->path_match != NULL)
        return exec_merge_path(mn, ctx, child_rs, slot_count);

    /* A relationship of a type the statement cannot see would never be
     * matched by the next MERGE: refused once for the clause, before any
     * lock. */
    if (mn->rel_type != NULL && child_rs->row_count > 0)
        mutate_require_type(ctx, mn->rel_type, "MERGE");

    if (child_rs->row_count > 1)
        merge_lock_rows(mn, ctx, child_rs, slot_count);
    if (merge_defer_applies(mn, ctx, child_rs, fold_offer))
    {
        defer = merge_defer_begin(mn, child_rs->row_count);
        if (fold_offer != NULL && merge_fold_permitted(mn, ctx))
        {
            defer->fold = fold_offer;
        }
    }

    for (i = 0; i < child_rs->row_count; i++)
    {
        CypherExecRow *input_row = &child_rs->rows[i];
        int var_slot = -1;
        const char *label;
        Datum props_datum = (Datum) 0;
        bool has_props = false;
        StringInfoData sql;
        int ret = SPI_OK_SELECT;
        bool ran = false;
        Datum *native_jbs = NULL;
        int native_n = 0;
        Datum node_jb;
        CypherMergeLockDesc lock;

        CHECK_FOR_INTERRUPTS();

        if (mn->variable)
            var_slot = cypher_var_table_lookup(ctx->vars, mn->variable);

        /* A bound start node that names a deleted entity.  Only a
         * relationship MERGE names a bound node: the analyzer refuses a
         * bound name standing alone, so a node MERGE's slot is never a
         * binding to check. */
        if (cypher_row_binding(input_row, var_slot, mn->rel_type != NULL)
            == CYPHER_BINDING_VALUE)
        {
            Datum bound_val = input_row->values[var_slot];
            {
                Datum mid = cypher_jsonb_get_field(bound_val, PDB_KEY_SYS_ID);
                if (DatumGetPointer(mid) != NULL)
                {
                    int64 merge_id = cypher_jsonb_to_int64(mid);
                    Datum mtype = cypher_jsonb_get_field(bound_val, PDB_KEY_SYS_TYPE);
                    bool merge_is_edge = (DatumGetPointer(mtype) != NULL);

                    if (merge_is_edge
                        ? cypher_deleted_set_contains_edge(&ctx->deleted, merge_id)
                        : cypher_deleted_set_contains_node(&ctx->deleted, merge_id))
                        ereport(ERROR,
                                (errcode(ERRCODE_INTEGRITY_CONSTRAINT_VIOLATION),
                                 errmsg("cannot merge on a deleted %s",
                                        merge_is_edge ? "relationship" : "node")));
                }
            }
        }

        /* (a)-[r:T]-(b): both nodes are bound (the planner refuses any
         * other relationship MERGE); nothing about them is looked up or
         * created here. */
        if (mn->rel_type != NULL)
        {
            merge_relationship_row(mn, ctx, input_row, rs, slot_count);
            continue;
        }

        label = (mn->label_count > 0) ? mn->labels[0] : "";

        /* Build all-labels comma-separated string for multi-label JSONB */
        {
            StringInfoData merge_labels_csv;
            int li;

            initStringInfo(&merge_labels_csv);
            for (li = 0; li < mn->label_count; li++)
            {
                if (li > 0)
                    appendStringInfoChar(&merge_labels_csv, ',');
                appendStringInfoString(&merge_labels_csv, mn->labels[li]);
            }
            if (mn->label_count == 0)
                appendStringInfoString(&merge_labels_csv, label);
            label = merge_labels_csv.data;
        }

        /* Evaluate match properties */
        if (mn->properties)
        {
            props_datum = cypher_eval_expr(mn->properties, input_row, ctx);
            pdb_reject_engine_keys(props_datum, "MERGE");
            write_props_check(props_datum, "MERGE");
            has_props = (DatumGetPointer(props_datum) != NULL);
            /* A null value can neither be matched nor created; dropped,
             * the MERGE would match any node of the label.  A MERGE that
             * creates is checked on the table (graph_constraints.c); one
             * that matches writes nothing. */
            if (has_props)
                merge_refuse_null_properties(props_datum, "a node");
        }

        /* Serialise concurrent MERGEs of the same pattern: FOR UPDATE
         * locks only rows that exist, so two transactions could both see
         * no match and both create.  The pattern's lock: the labels in
         * any order, the properties by value, in this graph. */
        merge_node_desc(mn, ctx, has_props ? props_datum : (Datum) 0, &lock);
        (void) cypher_merge_lock(&lock);

        /* Bare MERGE (no labels, no properties, no relationship)
         * matches every node in the graph.  Per openCypher: when the
         * match succeeds, all matches are returned (no create needed).
         * Emit one row per matching node and skip the find-or-create
         * single-match path (Match8 [2]). */
        if (mn->rel_type == NULL && mn->label_count == 0 &&
            !has_props && strlen(label) == 0)
        {
            StringInfoData bsql;
            int bret;
            uint64 bj;

            initStringInfo(&bsql);
            appendStringInfoString(&bsql,
                "SELECT node_id, array_to_string(node_labels, ','), properties "
                "FROM pdb_nodes WHERE true");
            cypher_scope_clause(&bsql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
            appendStringInfoString(&bsql, " FOR UPDATE");
            bret = SPI_execute(bsql.data, false, 0);
            pfree(bsql.data);

            if (bret == SPI_OK_SELECT && SPI_processed > 0)
            {
                uint64 bare_matches = SPI_processed;
                Datum *match_jbs = palloc(bare_matches * sizeof(Datum));

                for (bj = 0; bj < bare_matches; bj++)
                {
                    bool bisnull;
                    int64 bnid;
                    char *bntype;
                    Datum bnprops;
                    bool bnprops_null;

                    bnid = DatumGetInt64(
                        SPI_getbinval(SPI_tuptable->vals[bj],
                                      SPI_tuptable->tupdesc, 1, &bisnull));
                    bntype = SPI_getvalue(SPI_tuptable->vals[bj],
                                          SPI_tuptable->tupdesc, 2);
                    bnprops = SPI_getbinval(SPI_tuptable->vals[bj],
                                             SPI_tuptable->tupdesc, 3,
                                             &bnprops_null);
                    match_jbs[bj] = cypher_build_node_jsonb(bnid,
                        bntype ? bntype : "", bnprops, bnprops_null);
                    if (bntype)
                        pfree(bntype);
                }
                SPI_freetuptable(SPI_tuptable);

                for (bj = 0; bj < bare_matches; bj++)
                {
                    CypherExecRow bare_row = cypher_row_copy(input_row);
                    row_ensure_slots(&bare_row, slot_count);
                    if (var_slot >= 0 && var_slot < slot_count)
                    {
                        bare_row.values[var_slot] = match_jbs[bj];
                        bare_row.nulls[var_slot] = false;
                    }
                    if (mn->path_slot >= 0 && mn->path_slot < slot_count)
                    {
                        Datum belems[1] = {match_jbs[bj]};
                        bare_row.values[mn->path_slot] =
                            cypher_make_path_jsonb(belems, 1);
                        bare_row.nulls[mn->path_slot] = false;
                    }
                    {
                        int oj;
                        for (oj = 0; oj < mn->on_match_count; oj++)
                            apply_merge_action_inline(mn->on_match_plans[oj],
                                                      &bare_row, ctx);
                    }
                    cypher_rs_add_row(rs, &bare_row);
                }
                pfree(match_jbs);
                continue;
            }
        }

        /* A row of the held patterns' keys: one an earlier row holds a node
         * for binds it; another row's keys write what is held first. */
        if (defer != NULL && has_props)
        {
            uint32      h;
            int         k;

            if (!merge_defer_fits(defer, props_datum))
                merge_defer_flush(defer, mn, ctx, child_rs, rs, var_slot, slot_count);
            else if ((k = merge_defer_find(defer, props_datum, &h)) >= 0)
            {
                merge_defer_placeholder(defer, rs, input_row, i, k, true);
                continue;
            }
        }

        /* Try to find an existing matching node.
         *
         * A node added to graph X via pdb_add_node_to_graph keeps its
         * original provenance column (often 1 = default) but IS a member
         * of X; filtering on the column would miss it and MERGE would
         * silently create a duplicate.
         *
         * An indexed key among the properties: the nodes the store's pairs
         * name, as a MATCH's scan reads them (scan_pairs_resolve_append),
         * every condition of the text staying as the check.  The pairs answer
         * under the active snapshot, with every node the query can match
         * under it: the base's matches, and the nodes of the label touched
         * since the build that hold the value, numbers compared by value as
         * the query compares them.  So the pairs and the query take one
         * snapshot, taken here,
         * after the pattern's lock, as SPI_execute would take it for the
         * query alone: the command counter advanced first, so the nodes this
         * statement wrote are in it, and a MERGE that waited on the lock sees
         * what the one before it committed.  The pairs' nodes are a list
         * for the kept plan wherever the store may narrow
         * (pdb_ctx_store_narrows): the kept text is merge_match_text's, scope
         * clause included, so beside a named graph it tests each listed
         * node's membership.  The direct read (merge_match_native) tests
         * nothing of the kind and keeps its own single-graph condition. */
        {
            const char *plabel = mn->label_count == 1 ? mn->labels[0]
                : (mn->label_count == 0 && label[0] != '\0' ? label : NULL);
            bool        pinned = false;
            bool        narrows = false;
            bool        named = false;
            bool        asked;
            int64      *pair_ids = NULL;
            int         npair = 0;

            /* The store's pairs where they may narrow, or a uniqueness
             * constraint's keys in the default graph: both narrow a text
             * that keeps its scope clause, under the one snapshot pinned
             * here. */
            if (plexaridb_merge_key_pairs && has_props && plabel != NULL &&
                pdb_ctx_graph(ctx) == 1)
                narrows = pdb_ctx_store_narrows(ctx);
            /* Inside a named graph the store's nodes of every graph narrow
             * the kept plan, whose text tests the graph's membership; the
             * constraint's keys, the default graph's, are not asked. */
            if (plexaridb_merge_key_pairs && has_props && plabel != NULL)
                named = pdb_ctx_store_narrows_named(ctx);
            if (plexaridb_merge_key_pairs && has_props && plabel != NULL &&
                (named ||
                 (pdb_ctx_graph(ctx) == 1 &&
                  (narrows || plexaridb_constraint_key_lookup))))
            {
                CommandCounterIncrement();
                PushActiveSnapshot(GetTransactionSnapshot());
                pinned = true;
            }

            initStringInfo(&sql);
            asked = pinned && (narrows || named);
            if (asked &&
                scan_pairs_resolve_ids(plabel, props_datum, true, named, &pair_ids, &npair))
            {
                /* Unscoped, with the pairs' nodes as a list: none, and the
                 * text would end "AND false" -- no row, no lock -- so it is
                 * not run; some, and the text with its values as parameters
                 * runs through a plan kept for it. */
                if (npair > 0 &&
                    !merge_match_native(mn, label, props_datum, ctx, pair_ids, npair,
                                        &native_jbs, &native_n))
                {
                    ret = merge_match_kept(&sql, mn, label, props_datum, ctx,
                                           pair_ids, npair);
                    ran = true;
                }
                if (pair_ids)
                    pfree(pair_ids);
            }
            else
            {
                merge_match_text(&sql, mn, label, has_props ? props_datum : (Datum) 0,
                                 ctx, NULL, NULL);
                /* Asked above and unanswered, neither the pairs nor a
                 * constraint's keys would append anything.  Not asked: the
                 * store may not narrow here, and the keys may. */
                if (pinned && !asked)
                    (void) scan_pairs_resolve_append_ex(&sql, "pdb_nodes.node_id", NULL, plabel,
                                                        props_datum, NULL,
                                                        false, true, false);

                /* Every match, each locked (in id order, so two statements
                 * lock them alike): a MERGE that matches gives one row per
                 * match, as MATCH would, with ON MATCH on each. */
                appendStringInfoString(&sql, " ORDER BY pdb_nodes.node_id FOR UPDATE");

                if (pinned)
                {
                    SPIPlanPtr  plan = SPI_prepare(sql.data, 0, NULL);

                    if (plan == NULL)
                        elog(ERROR, "MERGE: preparing the match failed: %s",
                             SPI_result_code_string(SPI_result));
                    ret = SPI_execute_snapshot(plan, NULL, NULL, GetActiveSnapshot(),
                                               InvalidSnapshot, false, true, 0);
                    SPI_freeplan(plan);
                }
                else
                    ret = SPI_execute(sql.data, false, 0);
                ran = true;
            }
            if (pinned)
                PopActiveSnapshot();
        }
        pfree(sql.data);

        if (native_n > 0)
        {
            int         mj;

            for (mj = 0; mj < native_n; mj++)
                merge_node_emit(mn, ctx, input_row, var_slot, slot_count,
                                native_jbs[mj], true, rs);
            pfree(native_jbs);
            continue;
        }
        if (ran && ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            uint64      nmatch = SPI_processed;
            Datum      *match_jbs = palloc(nmatch * sizeof(Datum));
            uint64      mj;

            /* Built before any ON MATCH runs: its SETs reuse SPI's result. */
            for (mj = 0; mj < nmatch; mj++)
            {
                bool        isnull;
                int64       nid;
                char       *ntype;
                Datum       nprops;
                bool        nprops_null;

                nid = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[mj],
                                                  SPI_tuptable->tupdesc, 1, &isnull));
                ntype = SPI_getvalue(SPI_tuptable->vals[mj], SPI_tuptable->tupdesc, 2);
                nprops = SPI_getbinval(SPI_tuptable->vals[mj],
                                       SPI_tuptable->tupdesc, 3, &nprops_null);
                match_jbs[mj] = cypher_build_node_jsonb(nid, ntype ? ntype : "",
                                                        nprops, nprops_null);
                if (ntype)
                    pfree(ntype);
            }
            SPI_freetuptable(SPI_tuptable);
            for (mj = 0; mj < nmatch; mj++)
                merge_node_emit(mn, ctx, input_row, var_slot, slot_count,
                                match_jbs[mj], true, rs);
            pfree(match_jbs);
            continue;
        }
        else
        {
            /* Not found — create new node (same as exec_create_node) */
            int64 new_id = 0;
            Datum merge_stored_props = (Datum) 0;
            char *props_text = NULL;
            Datum insert_props = props_datum;
            bool  folded = false;

            /* The match's empty answer goes. */
            if (ran)
                SPI_freetuptable(SPI_tuptable);

            /* Nothing visible matched.  A node outside the label list would
             * never be matched by the next MERGE either: refused here, on
             * the create branch only -- a pattern with a hidden label still
             * matches a node that also carries an allowed one. */
            mutate_require_labels(ctx, mn->labels, mn->label_count, "MERGE");

            /* Under a transaction snapshot, refused if another transaction
             * created it where the snapshot cannot see it. */
            cypher_merge_creating(&lock);

            /* Held, and written with the others (merge_defer_flush). */
            if (defer != NULL && has_props && merge_defer_fits(defer, props_datum))
            {
                uint32      h;

                (void) merge_defer_find(defer, props_datum, &h);
                merge_defer_hold(defer, rs, input_row, i, props_datum, h);
                if (defer->fold != NULL)
                {
                    Datum       fp = merge_fold_props(defer->fold, mn, props_datum,
                                                      input_row, ctx, true);

                    if (DatumGetPointer(fp) != NULL)
                        defer->held[defer->nheld - 1].insert = fp;
                }
                continue;
            }

            /* The SET items above written with the pattern's keys
             * (merge_fold_props), where the update would add nothing. */
            if (fold_offer != NULL && child_rs->row_count == 1 && has_props &&
                merge_fold_permitted(mn, ctx))
            {
                Datum       fp = merge_fold_props(fold_offer, mn, props_datum,
                                                  input_row, ctx, false);

                if (DatumGetPointer(fp) != NULL)
                {
                    insert_props = fp;
                    folded = true;
                }
            }
            if (has_props)
                props_text = DatumGetCString(
                    DirectFunctionCall1(jsonb_out, insert_props));

            /* The row's node_labels: the pattern's labels, or the one
             * label it names, or none ({}). */
            {
                Datum      *ld = (Datum *) palloc(sizeof(Datum) * Max(mn->label_count, 1));
                int         nl = 0;
                int         li;
                const char *primary_label;
                Datum       labels;
                int         merge_retries;

                primary_label = (mn->label_count > 0) ? mn->labels[0] : label;
                for (li = 0; li < mn->label_count; li++)
                    ld[nl++] = CStringGetTextDatum(mn->labels[li]);
                if (mn->label_count == 0 && strlen(label) > 0)
                    ld[nl++] = CStringGetTextDatum(label);
                labels = nl > 0
                    ? PointerGetDatum(construct_array_builtin(ld, nl, TEXTOID))
                    : PointerGetDatum(construct_empty_array(TEXTOID));

                /* The insert takes the next id; a collision with an
                 * explicit node id inserts nothing and retries with the
                 * next value (cypher_node_insert). */
                for (merge_retries = 0; merge_retries < 10; merge_retries++)
                {
                    uint64 inserted;

                    inserted = cypher_node_insert(primary_label, props_text,
                                                  ctx->graph_id, labels);

                    if (inserted > 0)
                    {
                        bool isnull;
                        new_id = DatumGetInt64(
                            SPI_getbinval(SPI_tuptable->vals[0],
                                          SPI_tuptable->tupdesc, 1, &isnull));
                        merge_stored_props = cypher_stored_node_props();
                        SPI_freetuptable(SPI_tuptable);
                        ctx->counters.nodes_created++;
                        ctx->counters.properties_set +=
                            has_props ? created_property_count(props_datum) : 0;
                        ctx->counters.labels_added += mn->label_count > 0
                            ? created_label_count(mn->labels, mn->label_count) : nl;
                        break;
                    }
                    /* Nothing inserted: the sequence value collided, retry
                     * with the next value */
                }
                if (merge_retries >= 10)
                    ereport(ERROR,
                            (errcode(ERRCODE_INTERNAL_ERROR),
                             errmsg("MERGE failed: unable to allocate node ID after %d retries",
                                    merge_retries)));
                pfree(ld);

                /* Membership: the insert's statement trigger (see the
                 * CREATE node path). */
            }

            /* The node MERGE creates must be one the statement can see, or
             * the next MERGE would create another.  Its labels were checked
             * before the insert; a predicate depends on what the clause
             * leaves, so the node is re-read at the clause's flush, after
             * its ON CREATE actions -- which read it by membership alone
             * (scope_exempt_node), so they can bring it into the scope. */
            cypher_scope_written_node(ctx, new_id);
            ctx->scope_exempt_node = new_id;
            if (folded)
                ctx->merge_folded_node = new_id;

            node_jb = cypher_build_node_jsonb(new_id, label,
                                              merge_stored_props != (Datum) 0 ? merge_stored_props
                                              : has_props ? insert_props : (Datum) 0,
                                              merge_stored_props == (Datum) 0 && !has_props);
        }

        merge_node_emit(mn, ctx, input_row, var_slot, slot_count, node_jb,
                        false, rs);
        ctx->scope_exempt_node = 0;
    }
    if (defer != NULL)
        merge_defer_flush(defer, mn, ctx, child_rs, rs,
                          mn->variable ? cypher_var_table_lookup(ctx->vars, mn->variable) : -1,
                          slot_count);
    /* For the SETs above: which rows were created with their items; every
     * row is a node this MERGE created or locked, read as it is now. */
    if (fold_offer != NULL && rs->row_count > 1 &&
        merge_batch_fold_chain(fold_offer) == mn &&
        (defer != NULL ? defer->fold != NULL : merge_fold_permitted(mn, ctx)))
    {
        bool       *marks;

        if (defer != NULL && defer->folded != NULL && defer->capfolded >= rs->row_count)
            marks = defer->folded;
        else
            marks = palloc_extended(sizeof(bool) * rs->row_count,
                                    MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        ctx->merge_folded_rows = marks;
        ctx->merge_folded_nrows = rs->row_count;
    }

    return rs;
}
