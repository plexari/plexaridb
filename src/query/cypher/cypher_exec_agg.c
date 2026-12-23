/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_exec_agg.c - the Aggregate plan operator and its fast paths
 *
 * exec_aggregate() evaluates a Cypher aggregation: count, sum, avg,
 * collect, percentileCont and the rest, the apoc.agg functions, with or
 * without grouping keys and DISTINCT.  Its general form pulls every row
 * from its child operators and accumulates them in a hash table keyed by
 * the grouping key; the comments below call that the general executor.
 *
 * Before the general executor runs, exec_aggregate() tries fast paths for
 * common shapes, in a fixed order: counts and degrees read from the graph
 * store's runs, grouped counts pushed into one SQL statement, and whole
 * label or relationship-type counts read from the count store.  Each is a
 * tier in the glossary's sense: it declines (returns NULL) when it cannot
 * answer exactly, and the next one, finally the general executor, answers
 * instead.  Several of them serve friend-of-friend shapes ("fof" below):
 * a person's friends, their friends minus the person and the direct
 * friends, and what those people are linked to.
 */

#include "postgres.h"
#include "common/int.h"
#include "executor/spi.h"
#include "catalog/pg_type_d.h"
#include "utils/builtins.h"
#include "utils/datum.h"
#include "utils/jsonb.h"
#include "utils/memutils.h"
#include "common/hashfn.h"
#include "miscadmin.h"

void pdb_log_agg_sql(const char *site, const char *sql);


#include "cypher_ast.h"
#include "cypher_plan.h"
#include "cypher_exec.h"
#include "cypher_visibility.h"
#include "cypher_exec_helpers.h"
#include "plexaridb.h"
#include "pdb_error_codes.h"

#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>

/* GUC variables from plexaridb.c */
extern int plexaridb_cypher_max_expansion_depth;
extern bool ast_expr_references_var(CypherAstNode *expr, const char *var_name);
extern int plexaridb_cypher_max_frontier_size;
extern int plexaridb_cypher_max_result_rows;
extern int plexaridb_max_memory_mb;
extern int plexaridb_cypher_max_visited_nodes;
extern int plexaridb_cypher_query_timeout_ms;
extern int plexaridb_cypher_supernode_degree_cap;

#include "portability/instr_time.h"

/* Every hash table a fast path builds is freed through this, never by
 * hash_destroy directly (scripts/check-agg-hash-drop.sh enforces it): the
 * pointer is nulled with the free, so a decline label reached after the
 * success path's cleanup frees nothing twice.  A late decline, such as a
 * touched node found mid-walk, can jump to a label after the tables are
 * already gone.  Freeing them a second time corrupts the memory context:
 * glibc aborts at the next context reset, or the freed context header is
 * handed to two later contexts and a hash table dies under another
 * context's reset. */
#define agg_hash_drop(h) \
    do { if ((h) != NULL) { hash_destroy(h); (h) = NULL; } } while (0)

/* A run's neighbor ids may be absent from the base and read through
 * GS_RUN_ID rather than at an address, so a hash probe by id takes the
 * id's value, never a pointer into the run. */
static inline void *
gs_hash_id(HTAB *h, int64 id, HASHACTION action, bool *found)
{
    return hash_search(h, &id, action, found);
}

/* ============================================================================
 * Aggregate: GROUP BY + aggregation functions
 * ============================================================================ */

/* The aggregate function names, lowercased.  The analyzer asks this list
 * too (through exec_is_agg_func_name), so it is the one copy. */
static const char *exec_agg_func_names[] = {
    "count", "sum", "avg", "min", "max", "collect",
    "stdev", "stdevp", "percentiledisc", "percentilecont",
    "apoc.agg.first", "apoc.agg.last", "apoc.agg.nth", "apoc.agg.slice",
    "apoc.agg.median", "apoc.agg.product", "apoc.agg.percentiles",
    "apoc.agg.statistics", "apoc.agg.maxitems", "apoc.agg.minitems",
    NULL
};

bool
exec_is_agg_func_name(const char *name)
{
    const char **p;
    char lower[64];
    int i, len;

    if (name == NULL)
        return false;

    len = strlen(name);
    if (len >= 64)
        return false;

    for (i = 0; i < len; i++)
        lower[i] = (name[i] >= 'A' && name[i] <= 'Z')
                    ? name[i] + ('a' - 'A')
                    : name[i];
    lower[len] = '\0';

    for (p = exec_agg_func_names; *p != NULL; p++)
    {
        if (strcmp(lower, *p) == 0)
            return true;
    }
    return false;
}

/*
 * The aggregate calls inside an expression, found through the shared
 * expression walk (cypher_ast_expr_children) so that every node kind the
 * analyzer counts as holding an aggregate is looked through here too.  An
 * aggregate's own arguments are not searched.
 */
typedef struct AggFinder
{
    CypherAstFuncCall **out;
    int        *count;
    int         cap;
} AggFinder;

static void
agg_finder_visit(CypherAstNode *expr, AggFinder *f);

static void
agg_finder_child(CypherAstNode *child, char **bound, int nbound, void *arg)
{
    (void) bound;
    (void) nbound;
    agg_finder_visit(child, (AggFinder *) arg);
}

static void
agg_finder_visit(CypherAstNode *expr, AggFinder *f)
{
    if (expr == NULL || *f->count >= f->cap)
        return;
    if (expr->tag == CYP_AST_FUNC_CALL &&
        exec_is_agg_func_name(((CypherAstFuncCall *) expr)->func_name))
    {
        f->out[(*f->count)++] = (CypherAstFuncCall *) expr;
        return;
    }
    cypher_ast_expr_children(expr, agg_finder_child, f);
}

/* The first aggregate call inside expr (expr itself when it is one), or
 * NULL. */
static CypherAstFuncCall *
find_nested_agg_func(CypherAstNode *expr)
{
    CypherAstFuncCall *first = NULL;
    int         n = 0;
    AggFinder   f;

    f.out = &first;
    f.count = &n;
    f.cap = 1;
    agg_finder_visit(expr, &f);
    return first;
}

/* Every aggregate call inside expr, in walk order, up to cap. */
void
cypher_find_aggregates(CypherAstNode *expr, CypherAstFuncCall **out,
                       int *count, int cap)
{
    AggFinder   f;

    f.out = out;
    f.count = count;
    f.cap = cap;
    agg_finder_visit(expr, &f);
}

/*
 * Helper: get aggregate function name from expression, lowercased.
 * cypher_agg_accumulate/finalize compare with lowercase names,
 * so the name is normalized here.
 *
 * Returns a palloc'd copy so each aggregate state owns its name.  A
 * static buffer would cross-contaminate concurrent states in the same
 * query (e.g. `RETURN count(x) AS a, sum(y) AS b`).
 */
static const char *
get_agg_func_name(CypherAstNode *expr)
{
    const char *raw = NULL;
    char buf[64];
    int i, len;

    if (expr == NULL)
        return pstrdup("count");

    if (expr->tag == CYP_AST_FUNC_CALL &&
        exec_is_agg_func_name(((CypherAstFuncCall *) expr)->func_name))
    {
        CypherAstFuncCall *fc = (CypherAstFuncCall *) expr;
        raw = fc->func_name;
    }
    else
    {
        /* Outer expression isn't itself an aggregate function — find
         * the inner aggregate (size(collect(x)) → "collect"). */
        CypherAstFuncCall *nested = find_nested_agg_func(expr);
        if (nested)
            raw = nested->func_name;
    }

    if (raw == NULL)
        return pstrdup("count");

    len = strlen(raw);
    if (len >= (int) sizeof(buf))
        len = (int) sizeof(buf) - 1;

    for (i = 0; i < len; i++)
        buf[i] = (raw[i] >= 'A' && raw[i] <= 'Z')
                   ? raw[i] + ('a' - 'A')
                   : raw[i];
    buf[len] = '\0';

    return pstrdup(buf);
}

/*
 * Helper: if a function is percentileCont/percentileDisc and has a second arg,
 * evaluate args[1] (the percentile parameter) and store it in the agg state.
 * Must be called after cypher_agg_init and before first accumulate call.
 * row can be any representative row (percentile param is constant).
 */
static void
maybe_set_percentile(CypherAggState *state, CypherAstNode *expr,
                     CypherExecRow *row, CypherExecContext *ctx)
{
    CypherAstFuncCall *fc = NULL;

    /* The aggregate call itself: under a wrapper (toString(percentileCont(x,
     * 0.9))) the wrapper's arguments are not the aggregate's. */
    if (expr)
        fc = find_nested_agg_func(expr);

    /* apoc.agg.* constant parameters (captured once, before the first
     * accumulate): nth(v, offset), slice(v, from[, length]),
     * percentiles/statistics(v[, list]), maxItems/minItems(i, v[, limit]). */
    switch (state->kind)
    {
        case CYPHER_AGG_APOC_NTH:
            if (fc && fc->args.count >= 2 && row)
                state->agg_p1 = cypher_jsonb_to_int64(
                    cypher_eval_expr(fc->args.items[1], row, ctx));
            return;
        case CYPHER_AGG_APOC_SLICE:
            if (fc && fc->args.count >= 2 && row)
                state->agg_p1 = cypher_jsonb_to_int64(
                    cypher_eval_expr(fc->args.items[1], row, ctx));
            if (fc && fc->args.count >= 3 && row)
                state->agg_p2 = cypher_jsonb_to_int64(
                    cypher_eval_expr(fc->args.items[2], row, ctx));
            return;
        case CYPHER_AGG_APOC_PERCENTILES:
        case CYPHER_AGG_APOC_STATISTICS:
            if (fc && fc->args.count >= 2 && row)
            {
                Datum lst = cypher_eval_expr(fc->args.items[1], row, ctx);
                if (DatumGetPointer(lst) != NULL)
                {
                    state->pct_list = lst;
                    state->pct_list_set = true;
                }
            }
            return;
        case CYPHER_AGG_APOC_MAXITEMS:
        case CYPHER_AGG_APOC_MINITEMS:
            if (fc && fc->args.count >= 3 && row)
                state->agg_p1 = cypher_jsonb_to_int64(
                    cypher_eval_expr(fc->args.items[2], row, ctx));
            return;
        default:
            break;
    }

    if (strcmp(state->func_name, "percentilecont") != 0 &&
        strcmp(state->func_name, "percentiledisc") != 0)
        return;

    if (fc && fc->args.count >= 2 && row)
    {
        Datum pct_datum = cypher_eval_expr(fc->args.items[1], row, ctx);
        double pct = cypher_jsonb_to_float8(pct_datum);
        cypher_agg_set_percentile(state, pct);
    }
    else
    {
        /* Default to median if no percentile parameter given */
        cypher_agg_set_percentile(state, 0.5);
    }
}

/*
 * Evaluate the per-row input for an aggregate call.  maxItems/minItems
 * take TWO per-row arguments (item, value); they are packed into a
 * 2-element jsonb array so the single-Datum accumulate API holds.
 * is_null reflects the VALUE argument for *Items (a null value never
 * competes), the single argument otherwise.
 */
static void
agg_eval_input(CypherAstFuncCall *fc, CypherExecRow *row,
               CypherExecContext *ctx, Datum *val_out, bool *null_out)
{
    char lname[32];
    int li, ln = (int) strlen(fc->func_name);

    if (ln > 31) ln = 31;
    for (li = 0; li < ln; li++)
        lname[li] = (fc->func_name[li] >= 'A' && fc->func_name[li] <= 'Z')
            ? fc->func_name[li] + ('a' - 'A') : fc->func_name[li];
    lname[ln] = '\0';

    if ((strcmp(lname, "apoc.agg.maxitems") == 0 ||
         strcmp(lname, "apoc.agg.minitems") == 0) &&
        fc->args.count >= 2)
    {
        Datum item = cypher_eval_expr(fc->args.items[0], row, ctx);
        Datum pval = cypher_eval_expr(fc->args.items[1], row, ctx);
        Datum pair[2];
        bool  vnull = (DatumGetPointer(pval) == NULL) ||
                      cypher_jsonb_is_null_value(pval);

        if (DatumGetPointer(item) == NULL)
            item = cypher_make_jsonb_null();
        if (DatumGetPointer(pval) == NULL)
            pval = cypher_make_jsonb_null();
        pair[0] = item;
        pair[1] = pval;
        *val_out = cypher_make_jsonb_array(pair, 2);
        *null_out = vnull;
        return;
    }

    if (fc->args.count > 0)
    {
        *val_out = cypher_eval_expr(fc->args.items[0], row, ctx);
        *null_out = (DatumGetPointer(*val_out) == NULL) ||
                    cypher_jsonb_is_null_value(*val_out);
    }
    else
    {
        *val_out = cypher_make_jsonb_int(1);
        *null_out = false;
    }
}

/*
 * Helper: check if an aggregate expression is count(*).
 * The parser stores count(*) as a func_call with a single "*" identifier arg,
 * which this function detects.
 */
static bool
is_count_star(CypherAstNode *expr)
{
    CypherAstFuncCall *fc;
    CypherAstIdent *ident;

    if (expr == NULL)
        return false;

    /* The aggregate call itself, under any wrapper (toString(count(*)),
     * CASE ... count(*) ...): a wrapping call is not the aggregate. */
    fc = find_nested_agg_func(expr);
    if (fc == NULL || pg_strcasecmp(fc->func_name, "count") != 0)
        return false;

    /* count(*) is parsed as count with one arg: identifier "*" */
    if (fc->args.count == 1 &&
        fc->args.items[0]->tag == CYP_AST_IDENT)
    {
        ident = (CypherAstIdent *) fc->args.items[0];
        if (strcmp(ident->name, "*") == 0)
            return true;
    }

    /* Also handle count() with no args */
    if (fc->args.count == 0)
        return true;

    return false;
}

/* ============================================================================
 * Keys of any length.
 *
 * A grouping or DISTINCT key is a serialized byte string -- the canonical
 * form of agg_group_key_append, or an entity's id and kind -- and the
 * hash keys on all of its bytes: a fixed buffer would merge two keys that
 * agree in their first bytes.  Tables come from agg_key_table_create and
 * are entered with agg_key_enter; an entry type starts with its AggKey.
 * ============================================================================ */
typedef struct AggKey
{
    char   *data;
    int     len;
} AggKey;

static void agg_group_key_append(StringInfo key_str, Datum gv);

static uint32
agg_key_hash(const void *key, Size keysize)
{
    const AggKey *k = (const AggKey *) key;

    return hash_bytes((const unsigned char *) k->data, k->len);
}

static int
agg_key_match(const void *key1, const void *key2, Size keysize)
{
    const AggKey *a = (const AggKey *) key1;
    const AggKey *b = (const AggKey *) key2;

    if (a->len != b->len)
        return 1;
    return memcmp(a->data, b->data, a->len);
}

static HTAB *
agg_key_table_create(const char *name, long nelem, Size entrysize)
{
    HASHCTL ctl;

    memset(&ctl, 0, sizeof(ctl));
    ctl.keysize = sizeof(AggKey);
    ctl.entrysize = entrysize;
    ctl.hash = agg_key_hash;
    ctl.match = agg_key_match;
    ctl.hcxt = CurrentMemoryContext;
    return hash_create(name, nelem, &ctl,
                       HASH_ELEM | HASH_FUNCTION | HASH_COMPARE | HASH_CONTEXT);
}

/* Find or enter the entry of key (data, len).  A new entry's key bytes
 * are copied into cxt, the context the table was made in, so the
 * caller's buffer may go; the copy is NUL-terminated (a canonical key
 * holds no NUL: a JSON string cannot). */
static void *
agg_key_enter(HTAB *table, MemoryContext cxt, const char *data, int len,
              bool *found)
{
    AggKey  probe;
    AggKey *entry;

    probe.data = (char *) data;
    probe.len = len;
    entry = (AggKey *) hash_search(table, &probe, HASH_ENTER, found);
    if (!*found)
    {
        entry->data = MemoryContextAlloc(cxt, len + 1);
        memcpy(entry->data, data, len);
        entry->data[len] = '\0';   /* a canonical key reads as a string */
        entry->len = len;
    }
    return entry;
}

/* An entity's DISTINCT identity: its id, read in place (no JSONB
 * materialised per row), tagged with its kind -- bit 62 for a
 * relationship (_type present) -- so a node and a relationship sharing
 * an id are two entries.  false for anything else, and for ids at or
 * beyond 2^62, which the tag cannot carry. */
static bool
distinct_entity_key(Datum val, int64 *key_out)
{
    int64 id;

    if (cypher_jsonb_get_field_int64(val, PDB_KEY_SYS_ID, &id) &&
        id >= 0 && id < (INT64CONST(1) << 62))
    {
        Jsonb      *j = DatumGetJsonbP(val);
        JsonbValue  key;

        key.type = jbvString;
        key.val.string.val = PDB_KEY_SYS_TYPE;
        key.val.string.len = (int) strlen(PDB_KEY_SYS_TYPE);
        if (findJsonbValueFromContainer(&j->root, JB_FOBJECT, &key) != NULL)
            id |= INT64CONST(1) << 62;
        *key_out = id;
        return true;
    }
    return false;
}

/* Enter val into a DISTINCT set made by agg_key_table_create; true when
 * it was there already.  An entity keys by its identity, anything else by
 * the canonical grouping key -- the string "9" and the number 9 apart, 9
 * and 9.0 together, as grouping keys them. */
static bool
distinct_seen(HTAB *set, MemoryContext cxt, Datum val)
{
    StringInfoData kb;
    int64 ekey;
    bool  found;

    initStringInfo(&kb);
    if (distinct_entity_key(val, &ekey))
    {
        appendStringInfoChar(&kb, 'E');
        appendBinaryStringInfo(&kb, (const char *) &ekey, sizeof(ekey));
    }
    else
    {
        appendStringInfoChar(&kb, 'V');
        agg_group_key_append(&kb, val);
    }
    (void) agg_key_enter(set, cxt, kb.data, kb.len, &found);
    pfree(kb.data);
    return found;
}

/* Helper: evaluate aggregate value from a row, handling count(*) and args */
static void
eval_agg_value(CypherPlanAggregate *agg, int agg_idx, CypherExecRow *row,
               CypherExecContext *ctx, Datum *val_out, bool *null_out)
{
    CypherAstNode *ast = agg->agg_items[agg_idx].expr->ast_expr;
    CypherAstFuncCall *call = ast ? find_nested_agg_func(ast) : NULL;

    /* count(*) counts the row; any other aggregate -- bare or under a
     * wrapper (head(collect(x)), toString(count(x))) -- takes its own
     * call's input, never the wrapper's. */
    if (is_count_star(ast) || call == NULL)
    {
        *val_out = cypher_make_jsonb_int(1);
        *null_out = false;
    }
    else
        agg_eval_input(call, row, ctx, val_out, null_out);
}

/* Hash-based aggregate group entry */
typedef struct AggGroupHashEntry {
    AggKey  key;                         /* serialized group key */
    int     group_idx;                   /* index into groups array */
} AggGroupHashEntry;

/* Per-group aggregation data */
typedef struct AggGroupData {
    CypherAggState *states;         /* array of agg states */
    Datum          *group_vals;     /* group key values for output */
    HTAB          **distinct_sets;  /* per-agg DISTINCT tracking (NULL if n/a) */
    HTAB          **nested_dsets;   /* per nested aggregate of a wrapped
                                     * item (indexed by state offset):
                                     * DISTINCT tracking, NULL if n/a */
    CypherExecRow   first_row;     /* representative child row for CASE eval */
} AggGroupData;

/* Source ID → group index mapping for aggregate pushdown */
typedef struct SrcGroupHashEntry {
    int64   src_id;         /* hash key */
    int     group_idx;
    int     multiplicity;   /* how many input rows have this src_id */
} SrcGroupHashEntry;

/* ============================================================================
 * Filter-to-SQL translation: translate simple predicates on the expand's
 * destination variable to SQL WHERE clause fragments for pushdown.
 * node_alias is the alias under which the caller's SQL joins the
 * destination's pdb_nodes row; the fragment reads its properties through
 * that alias, so the caller must name the alias it actually joins.
 * Returns palloc'd SQL fragment or NULL if not translatable.
 * ============================================================================ */

static char *
try_translate_filter_to_sql(CypherExprPlan *predicate, const char *dst_var_name,
                            const char *node_alias)
{
    CypherAstNode *ast;
    CypherAstBinaryOp *binop;
    CypherAstPropAccess *prop;
    CypherAstIdent *ident;
    StringInfoData frag;

    if (predicate == NULL || predicate->ast_expr == NULL)
        return NULL;

    ast = predicate->ast_expr;
    if (ast->tag != CYP_AST_BINARY_OP)
        return NULL;

    binop = (CypherAstBinaryOp *) ast;

    switch (binop->op)
    {
        case CYP_OP_EQ:
        case CYP_OP_NEQ:
        case CYP_OP_LT:
        case CYP_OP_GT:
        case CYP_OP_LTE:
        case CYP_OP_GTE:
            break;
        default:
            return NULL;
    }

    /* Left side must be dst_var.property */
    if (binop->left->tag != CYP_AST_PROP_ACCESS)
        return NULL;

    prop = (CypherAstPropAccess *) binop->left;
    if (prop->expr == NULL || prop->expr->tag != CYP_AST_IDENT)
        return NULL;

    ident = (CypherAstIdent *) prop->expr;
    if (strcmp(ident->name, dst_var_name) != 0)
        return NULL;

    /* Right side must be a string or integer literal, rendered by the
     * exact comparator: a string compares only with strings and a number
     * only with numbers, as the evaluator compares them (the text of the
     * number 3 is no match for the string '3'). */
    initStringInfo(&frag);
    if (binop->right->tag == CYP_AST_LITERAL_STRING)
        append_exact_prop_cmp_sql(&frag, node_alias, prop->prop_name, binop->op, 's',
                                  ((CypherAstLiteralString *) binop->right)->value);
    else if (binop->right->tag == CYP_AST_LITERAL_INT)
    {
        char num[32];

        snprintf(num, sizeof(num), INT64_FORMAT,
                 ((CypherAstLiteralInt *) binop->right)->value);
        append_exact_prop_cmp_sql(&frag, node_alias, prop->prop_name, binop->op, 'n',
                                  num);
    }
    else
    {
        pfree(frag.data);
        return NULL;
    }

    return frag.data;
}

/* ============================================================================
 * Destination-Grouped Aggregate Pushdown: when ALL group keys are property
 * accesses on the expand's destination variable, push the entire GROUP BY
 * into a single SQL query. This avoids materializing intermediate rows.
 *
 * Example: MATCH (post)-[:HAS_TAG]->(tag:Tag) WHERE tag.name <> 'X'
 *          RETURN tag.name, count(*)
 * Becomes: SELECT (n.properties->>'name'), count(*)
 *          FROM pdb_edges e JOIN pdb_nodes n ON n.node_id = e.to_node
 *          WHERE e.from_node IN (...) AND e.edge_type = 'HAS_TAG'
 *          AND n.node_type = 'Tag' AND (n.properties->>'name') <> 'X'
 *          GROUP BY (n.properties->>'name')
 * ============================================================================ */

/* ============================================================================
 * CSR-topology emission for the tree pushdown.
 *
 * When the store is loaded and fresh, the pushed SQL's hops come from
 * batched pdb_csr_expand() calls over mapped memory instead of
 * pdb_edges self-joins over the heap.  The heap route spends nearly
 * all its time on per-row index probes, one per frontier edge; the
 * CSR streams the same adjacency from mapped runs.
 *
 * Emission shape: one MATERIALIZED CTE per chain hop (lvl_0 innermost),
 * each batching ALL of the previous level's distinct neighbors through
 * a single SRF call; multiplicity is recovered by joining the levels
 * back on their shared node column (the SRF would also expand duplicate
 * array entries, but DISTINCT + join-back does the same work once).
 * Column contract: the neighbor is to_node for dir 0 and from_node for
 * dir 1 -- the source echoes in the opposite column.
 * ============================================================================ */
static bool
agg_csr_topo_usable(CypherPlanExpand **chain, int chain_count,
                    CypherPlanExpand **siblings, int sibling_count)
{
    int i;

    if (!plexaridb_expand_csr_topology)
        return false;
    /* The store's expansions refuse a caller under row security; the heap
     * emission below runs under its policies (the caller declines under a
     * scope).  Nor may they serve while a row can be outside the graph:
     * the store expansion answers by a relationship's own bit, and its
     * levels do not all join the far end, so the heap emission, which
     * joins every end with its membership, answers instead
     * (cypher_hop_end_join_required). */
    if (pdb_row_security_restricts() || cypher_hop_end_join_required())
        return false;
    if (!graph_store_is_loaded())
        return false;
    /* The dst_type argument reads the base's node types: the node epoch. */
    if (!graph_store_edge_overlay_ready() || graph_store_segments_edge_pending() != 0 ||
        !graph_store_node_epoch_fresh())
        return false;
    for (i = 0; i < chain_count; i++)
    {
        if (graph_store_get_edge_type_id(chain[i]->edge_types[0]) < 0)
            return false;
        /* The SRF carries no edge properties -- edge filters need the heap. */
        if (chain[i]->edge_inline_props || chain[i]->edge_where_expr)
            return false;
    }
    for (i = 0; i < sibling_count; i++)
    {
        if (graph_store_get_edge_type_id(siblings[i]->edge_types[0]) < 0)
            return false;
        if (siblings[i]->edge_inline_props || siblings[i]->edge_where_expr)
            return false;
    }
    return true;
}

/* One SELECT arm of a level CTE: normalized (src, nbr) columns from a
 * single SRF call, with the hop's dst-node filters JOINed in when
 * present.  exclude_self is the BOTH-shape dir-1 arm: a self-loop
 * appears in both direction lists but must match the undirected
 * pattern once, so the incoming arm drops it. */
static void
append_csr_level_select(StringInfo sql, const char *ealias,
                        const char *node_alias,
                        CypherPlanExpand *hop, int dir_flag,
                        const char *src_expr, bool exclude_self,
                        CypherExecContext *ctx)
{
    char       *q = quote_literal_cstr(hop->edge_types[0]);
    const char *scol = (dir_flag == 0) ? "from_node" : "to_node";
    const char *ncol = (dir_flag == 0) ? "to_node" : "from_node";
    /* Label elision: a single dst label, nothing else on the node, and
     * the store's build verified the label clean -- the SRF filters by
     * the node type id the store carries in mapped memory, and the
     * pdb_nodes join, the bulk of the tier's cost, disappears. */
    const char *single_label =
        (hop->dst_label_count == 1) ? hop->dst_labels[0]
        : (hop->dst_label_count == 0 ? hop->dst_label : NULL);
    bool        elide_label =
        (single_label != NULL &&
         !hop->dst_inline_props && !hop->dst_where_expr &&
         graph_store_node_label_elidable(single_label, NULL));
    bool        need_node_join =
        (!elide_label &&
         (hop->dst_label_count > 0 || hop->dst_label != NULL ||
          hop->dst_inline_props || hop->dst_where_expr));

    if (elide_label)
    {
        char *ql = quote_literal_cstr(single_label);

        graph_store_record_label_elision();

        appendStringInfo(sql,
            "SELECT %s.%s AS src, %s.%s AS nbr FROM pdb_csr_expand(%s, %s, %d, %s) %s",
            ealias, scol, ealias, ncol, src_expr, q, dir_flag, ql, ealias);
        pfree(ql);
    }
    else
        appendStringInfo(sql,
            "SELECT %s.%s AS src, %s.%s AS nbr FROM pdb_csr_expand(%s, %s, %d) %s",
            ealias, scol, ealias, ncol, src_expr, q, dir_flag, ealias);
    pfree(q);

    if (need_node_join)
    {
        appendStringInfo(sql,
            " JOIN pdb_nodes %s ON %s.node_id = %s.%s",
            node_alias, node_alias, ealias, ncol);
        cypher_scope_clause_declined(sql, node_alias, PDB_SCOPE_NODE, ctx);
        if (hop->dst_label_count > 0)
        {
            char lab[40];

            snprintf(lab, sizeof(lab), "%s.node_labels", node_alias);
            append_label_filter(sql, lab, hop->dst_labels,
                                hop->dst_label_count);
        }
        else if (hop->dst_label != NULL)
        {
            char *ql = quote_literal_cstr(hop->dst_label);

            append_label_cont_and_alias(sql, node_alias, ql);
            pfree(ql);
        }
        if (hop->dst_inline_props)
            append_inline_props_sql(sql, node_alias, hop->dst_inline_props,
                                    ctx->vars->count, ctx);
        if (hop->dst_where_expr)
            append_composite_where_sql(sql, node_alias, hop->dst_where_expr);
    }
    if (exclude_self)
        appendStringInfo(sql, " %s %s.from_node <> %s.to_node",
                         need_node_join ? "AND" : "WHERE", ealias, ealias);
}

/*
 * True when every sort hint orders an aggregate column -- a count or a sum
 * the SQL computes, an integer that is never null -- so a tier that groups
 * its keys as text (->>) can order and limit in SQL as the Sort above
 * would.  A hint on a group key (text order is not Cypher's) or an
 * expression key cannot: such a tier emits no ORDER BY and no LIMIT and
 * returns its groups without pre_sorted, and the Sort above orders them.
 */
static bool
agg_hints_on_aggregates_only(const CypherPlanAggregate *agg)
{
    int j;

    for (j = 0; j < agg->sort_hint_count; j++)
        if (agg->sort_hints[j].slot_index < agg->group_count ||
            agg->sort_hints[j].slot_index >= agg->group_count + agg->agg_count)
            return false;
    return agg->sort_hint_count > 0;
}

static bool
build_tree_pushdown_sql_csr(StringInfo sql, CypherPlanAggregate *agg,
                            CypherPlanExpand **siblings, int sibling_count,
                            CypherPlanExpand **chain, int chain_count,
                            int64 source_id,
                            const char **group_prop_names,
                            bool root_grouped,
                            const bool *agg_is_distinct_tgt,
                            CypherExecContext *ctx)
{
    int i, j;
    int K = chain_count - 1;
    bool tgt_label_elided_out = false;   /* set where the tgt CTE is built */

    appendStringInfoString(sql, "WITH ");
    for (i = 0; i < chain_count; i++)
    {
        CypherPlanExpand *hop = chain[chain_count - 1 - i];
        char ealias[24];
        char nalias[24];
        char src_expr[64];

        snprintf(ealias, sizeof(ealias), "e_chain_%d", i);
        snprintf(nalias, sizeof(nalias), "n_chain_%d", i);
        appendStringInfo(sql, "%slvl_%d AS MATERIALIZED (",
                         i ? ", " : "", i);
        if (i == 0)
        {
            snprintf(src_expr, sizeof(src_expr), "ARRAY[%lld]::bigint[]",
                     (long long) source_id);
            if (hop->direction == CYP_REL_BOTH)
            {
                append_csr_level_select(sql, ealias, nalias, hop, 0,
                                        src_expr, false, ctx);
                appendStringInfoString(sql, " UNION ALL ");
                append_csr_level_select(sql, ealias, nalias, hop, 1,
                                        src_expr, true, ctx);
            }
            else
                append_csr_level_select(sql, ealias, nalias, hop,
                    hop->direction == CYP_REL_RIGHT ? 0 : 1,
                    src_expr, false, ctx);
        }
        else
        {
            snprintf(src_expr, sizeof(src_expr),
                     "(SELECT array_agg(DISTINCT nbr) FROM lvl_%d)", i - 1);
            append_csr_level_select(sql, ealias, nalias, hop,
                hop->direction == CYP_REL_RIGHT ? 0 : 1,
                src_expr, false, ctx);
        }
        appendStringInfoString(sql, ")");
    }

    /* Filter-applying siblings: batched levels rooted at lvl_K */
    for (i = 1; i < sibling_count; i++)
    {
        CypherPlanExpand *sib = siblings[i];
        char ealias[24];
        char nalias[24];
        char src_expr[64];

        snprintf(ealias, sizeof(ealias), "ef_sib_%d", i);
        snprintf(nalias, sizeof(nalias), "nf_sib_%d", i);
        snprintf(src_expr, sizeof(src_expr),
                 "(SELECT array_agg(DISTINCT nbr) FROM lvl_%d)", K);
        appendStringInfo(sql, ", sib_lvl_%d AS MATERIALIZED (", i);
        append_csr_level_select(sql, ealias, nalias, sib,
            sib->direction == CYP_REL_RIGHT ? 0 : 1,
            src_expr, false, ctx);
        appendStringInfoString(sql, ")");
    }

    /* roots: join levels back on the shared node column for multiplicity */
    appendStringInfo(sql,
        ", roots AS MATERIALIZED (SELECT lvl_%d.nbr AS root_id, "
        "count(*) AS mult FROM lvl_0", K);
    for (i = 1; i < chain_count; i++)
        appendStringInfo(sql, " JOIN lvl_%d ON lvl_%d.src = lvl_%d.nbr",
                         i, i, i - 1);
    for (i = 1; i < sibling_count; i++)
        appendStringInfo(sql, " JOIN sib_lvl_%d ON sib_lvl_%d.src = lvl_%d.nbr",
                         i, i, K);
    appendStringInfoString(sql, " GROUP BY 1)");

    /* Target sibling as one batched call from the distinct roots.  With a
     * clean single label and no other dst filters, the SRF's dst_type
     * filter (the store's node type ids) replaces stage 2's pdb_nodes
     * label join. */
    {
        CypherPlanExpand *sib = siblings[0];
        int tdir = (sib->direction == CYP_REL_RIGHT) ? 0 : 1;
        const char *scol = (tdir == 0) ? "from_node" : "to_node";
        const char *ncol = (tdir == 0) ? "to_node" : "from_node";
        char *q = quote_literal_cstr(sib->edge_types[0]);
        const char *tgt_single_label =
            (sib->dst_label_count == 1) ? sib->dst_labels[0]
            : (sib->dst_label_count == 0 ? sib->dst_label : NULL);
        bool tgt_label_elided =
            (tgt_single_label != NULL &&
             !sib->dst_inline_props && !sib->dst_where_expr &&
             graph_store_node_label_elidable(tgt_single_label, NULL));

        if (tgt_label_elided)
        {
            char *ql = quote_literal_cstr(tgt_single_label);

            graph_store_record_label_elision();

            appendStringInfo(sql,
                ", tgt AS MATERIALIZED (SELECT e_sib_0.%s AS src, e_sib_0.%s AS nbr "
                "FROM pdb_csr_expand((SELECT array_agg(DISTINCT root_id) FROM roots), "
                "%s, %d, %s) e_sib_0)",
                scol, ncol, q, tdir, ql);
            pfree(ql);
        }
        else
            appendStringInfo(sql,
                ", tgt AS MATERIALIZED (SELECT e_sib_0.%s AS src, e_sib_0.%s AS nbr "
                "FROM pdb_csr_expand((SELECT array_agg(DISTINCT root_id) FROM roots), "
                "%s, %d) e_sib_0)",
                scol, ncol, q, tdir);
        pfree(q);
        tgt_label_elided_out = tgt_label_elided;
    }

    /* Stage 2 -- the twin of the heap emission's tail in
     * try_aggregate_tree_pushdown: same
     * select list, filters, GROUP BY, ORDER BY, LIMIT, only the FROM
     * differs.  Keep the two in sync.
     *
     * Shape A groups on the target's props (alias n_sib_0); shape B
     * (root-grouped) groups on the ROOT's props (alias n_root)
     * and may count DISTINCT target ids.  agg_expr() below is the one
     * place that decides what each agg item aggregates. */
    {
        const char *galias = root_grouped ? "n_root" : "n_sib_0";
        CypherPlanExpand *sib = siblings[0];
        bool tgt_has_filters =
            (!tgt_label_elided_out &&
             (sib->dst_label_count > 0 || sib->dst_label != NULL ||
              sib->dst_inline_props || sib->dst_where_expr));

        appendStringInfoString(sql, " SELECT ");
        for (j = 0; j < agg->group_count; j++)
        {
            char *q = quote_literal_cstr(group_prop_names[j]);

            if (j > 0) appendStringInfoString(sql, ", ");
            appendStringInfo(sql, "(%s.properties->>%s)", galias, q);
            pfree(q);
        }
        for (j = 0; j < agg->agg_count; j++)
        {
            if (agg_is_distinct_tgt && agg_is_distinct_tgt[j])
                appendStringInfoString(sql, ", count(DISTINCT tgt.nbr)::bigint");
            else
                appendStringInfoString(sql, ", sum(r.mult)::bigint");
        }

        appendStringInfoString(sql,
            " FROM roots r JOIN tgt ON tgt.src = r.root_id");
        if (root_grouped)
        {
            appendStringInfoString(sql,
                " JOIN pdb_nodes n_root ON n_root.node_id = r.root_id");
            cypher_scope_clause_declined(sql, "n_root", PDB_SCOPE_NODE, ctx);
        }
        if (!root_grouped || tgt_has_filters)
        {
            appendStringInfoString(sql,
                " JOIN pdb_nodes n_sib_0 ON n_sib_0.node_id = tgt.nbr");
            cypher_scope_clause_declined(sql, "n_sib_0", PDB_SCOPE_NODE, ctx);

            if (sib->dst_label_count > 0)
                append_label_filter(sql, "n_sib_0.node_labels",
                                    sib->dst_labels, sib->dst_label_count);
            else if (sib->dst_label)
            {
                char *q = quote_literal_cstr(sib->dst_label);

                append_label_cont_and(sql, "n_sib_0.node_labels", q);
                pfree(q);
            }
            if (sib->dst_inline_props)
                append_inline_props_sql(sql, "n_sib_0", sib->dst_inline_props,
                                        ctx->vars->count, ctx);
            if (sib->dst_where_expr)
                append_composite_where_sql(sql, "n_sib_0", sib->dst_where_expr);
        }

        appendStringInfoString(sql, " GROUP BY ");
        for (j = 0; j < agg->group_count; j++)
        {
            char *q = quote_literal_cstr(group_prop_names[j]);

            if (j > 0) appendStringInfoString(sql, ", ");
            appendStringInfo(sql, "(%s.properties->>%s)", galias, q);
            pfree(q);
        }

        /* ORDER BY and LIMIT only over aggregate columns: the group keys
         * are text here (see agg_hints_on_aggregates_only). */
        if (agg_hints_on_aggregates_only(agg))
        {
            appendStringInfoString(sql, " ORDER BY ");
            for (j = 0; j < agg->sort_hint_count; j++)
            {
                int a = agg->sort_hints[j].slot_index - agg->group_count;

                if (j > 0) appendStringInfoString(sql, ", ");
                if (agg_is_distinct_tgt && agg_is_distinct_tgt[a])
                    appendStringInfoString(sql, "count(DISTINCT tgt.nbr)");
                else
                    appendStringInfoString(sql, "sum(r.mult)");
                if (!agg->sort_hints[j].ascending)
                    appendStringInfoString(sql, " DESC");
            }
            if (agg->limit_hint > 0)
                appendStringInfo(sql, " LIMIT %d", agg->limit_hint);
        }
    }

    return true;
}

/*
 * Does the scan test its node's labels?  A tier that starts its walk from
 * the node an id() predicate names applies none of the scan's tests to it,
 * so it may start there only when the scan has none to apply: no label
 * (and, checked by the caller, no inline map).  Otherwise the walk would
 * start from a node of another label, where the general executor finds
 * no row.
 */
static bool
scan_names_a_label(const CypherPlanScanNodes *scan)
{
    return scan->label_count > 0 || scan->label_or_group_count > 0 ||
        (scan->label != NULL && scan->label[0] != '\0');
}

/* ============================================================================
 * Multi-pattern (tree) aggregate pushdown.
 *
 * For aggregate queries whose plan tree has the shape:
 *
 *   Aggregate(group_keys=[target.<prop>], aggs=[count(*)])
 *     Expand sibling[0]    (src_var = ROOT, dst_var = target)   ← aggregate target
 *     Expand sibling[1..S] (src_var = ROOT, dst_var = X_i)      ← filter siblings
 *       Expand chain[0]    (dst_var = ROOT)                     ← produces ROOT
 *       Expand chain[1..C]                                       ← chain to point source
 *         ScanNodes(point-source via inline_props)
 *
 * Emit the entire pattern as one SQL query with chain JOINs producing
 * ROOT, then sibling JOINs branching from ROOT, GROUP BY target.<prop>,
 * ORDER BY count DESC LIMIT N.  Letting PG plan the whole shape at
 * once avoids the per-Expand SPI round-trips that the default operator
 * pipeline would do.
 *
 * Eligibility, kept narrow so the SQL matches the general executor:
 *  - The group keys are properties of sibling[0]'s destination with
 *    non-DISTINCT counts (shape A), or properties of the root with
 *    count(*) or count of the target, DISTINCT or not (shape B).
 *  - 1-4 siblings (sibling[0] is the target; the others filter).
 *  - 1-6 chain hops below the siblings' shared source variable, each
 *    with one relationship type, no two the same.
 *  - Two hops of one MATCH clause, sibling or chain, never share a
 *    relationship type (relationship uniqueness is not rendered).
 *  - Chain hops are directed; only the innermost may be undirected.
 *  - No path_slot, sample_limit or anti_join on any hop.
 *  - The default graph (graph_id 1) and no active scope.
 *  - ScanNodes: node_id_filter set, or an inline {id: N} alone that the
 *    hot-column probe resolves to one node holding the PROPERTY
 *    (scan_inline_id_node)
 * ============================================================================ */
/* A hop whose DESTINATION variable is already bound earlier in the same
 * pattern is a CONSTRAINT ("...and it must be that same node"), not a
 * fresh expansion.  This tier compiles the chain into grouped SQL that
 * enumerates each hop's destinations, so such a hop silently drops the
 * constraint and aggregates over a superset: in (post)-[:HAS_CREATOR]->(f)
 * with f bound by an earlier KNOWS hop, the hop would count every post of
 * the forum rather than only the posts f created.  Detect and decline;
 * the general executor pairs correctly.
 *
 * "Earlier" means bound by a hop the aggregate tier has already
 * collected (a prior hop's src or dst), or by the root scan variable. */
static bool
agg_hop_dst_already_bound(CypherPlanExpand *e,
                          CypherPlanExpand **collected, int collected_count,
                          const char *scan_var)
{
    int k;

    if (e->dst_var == NULL)
        return false;

    if (scan_var != NULL && strcmp(e->dst_var, scan_var) == 0)
        return true;

    for (k = 0; k < collected_count; k++)
    {
        CypherPlanExpand *o = collected[k];

        if (o == e)
            continue;
        if (o->src_var != NULL && strcmp(o->src_var, e->dst_var) == 0)
            return true;
        if (o->dst_var != NULL && strcmp(o->dst_var, e->dst_var) == 0)
            return true;
    }
    return false;
}

/* The exec-time half of the bound-destination defense: a variable
 * already bound in the EXECUTED input rows is a CONSTRAINT the pushdown
 * SQL never renders, and plan-level name checks cannot see a binding
 * that arrives through rows — a cartesian hidden below a var-expand,
 * or a WITH-carried node.  Rendering such a hop enumerates every
 * destination of the source set: a count(DISTINCT c) whose c an
 * earlier MATCH bound to one node would count every creator of the
 * frontier.  Returns true when some input row binds the variable; the
 * caller then declines to the general executor, which pairs correctly. */
static bool
agg_input_binds_var(CypherResultSet *rs, CypherExecContext *ctx,
                    const char *var)
{
    int slot;
    int i;

    if (var == NULL || rs == NULL)
        return false;
    slot = cypher_var_table_lookup(ctx->vars, var);
    if (slot < 0)
        return false;
    for (i = 0; i < rs->row_count; i++)
        if (slot < rs->rows[i].slot_count && !rs->rows[i].nulls[slot])
            return true;
    return false;
}


static bool count_types_overlap(char **a, int na, char **b, int nb);
static bool count_reuse_slots(const CypherPlanExpand *exp, int *slots, int *n,
                              int cap);
static bool count_row_reuse_ids(const CypherExecRow *row, const int *slots,
                                int n, int64 *ids);

/* The slot an emitted GROUP KEY lands in.  An aliased key lands in the
 * alias variable's slot; an un-aliased key whose expression is a BARE
 * IDENT lands in THAT variable's slot -- the consumer of
 * `RETURN m, count(d)` reads m through m's own slot, and the positional
 * slot j agrees with it only when the key's variable happens to sit at
 * slot j (with vars (a, m, d) a positional write lands in a's slot and
 * m reads null).  Anything else keeps the positional default, which
 * its consumers read. */
static int
agg_group_key_slot(CypherPlanAggregate *agg, int j, CypherExecContext *ctx,
                   int slot_count)
{
    const char *nm = agg->group_keys[j].alias;

    if (nm == NULL)
    {
        CypherAstNode *gast = agg->group_keys[j].expr
            ? agg->group_keys[j].expr->ast_expr : NULL;

        if (gast != NULL && gast->tag == CYP_AST_IDENT)
            nm = ((CypherAstIdent *) gast)->name;
    }
    if (nm != NULL)
    {
        int vs = cypher_var_table_lookup(ctx->vars, nm);

        if (vs >= 0 && vs < slot_count)
            return vs;
    }
    return j;
}

static CypherResultSet *
try_aggregate_tree_pushdown(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
#define MAX_SIBLINGS 4
#define MAX_CHAIN    6
    CypherPlanExpand *siblings[MAX_SIBLINGS];
    int sibling_count = 0;
    CypherPlanExpand *chain[MAX_CHAIN];
    int chain_count = 0;
    CypherPlanNode *walk;
    CypherPlanExpand *target;          /* sibling[0] — the aggregate target */
    CypherPlanScanNodes *scan = NULL;
    const char *root_var;              /* the shared variable that siblings root at */
    int64 source_id = -1;
    const char **group_prop_names = NULL;
    bool root_grouped = false;         /* shape B: group keys on ROOT */
    bool *agg_is_distinct_tgt = NULL;  /* per agg item: count(DISTINCT target) */
    int i, j;
    StringInfoData sql;
    int ret;
    CypherResultSet *rs;
    int slot_count;
    int total_cols;

    if (agg->base.child == NULL || agg->base.child->tag != CYP_PLAN_EXPAND)
        return NULL;

    /* Walk top-down: collect siblings (consecutive Expands sharing same src_var) */
    walk = agg->base.child;
    while (walk != NULL && walk->tag == CYP_PLAN_EXPAND
           && sibling_count < MAX_SIBLINGS)
    {
        CypherPlanExpand *e = (CypherPlanExpand *) walk;

        /* Common Expand exclusions */
        if (e->edge_type_count != 1) return NULL;
        if (e->path_slot >= 0) return NULL;
        if (e->sample_limit > 0) return NULL;
        if (e->anti_join_count > 0) return NULL;
        if (e->spatial_box) return NULL;
        if (e->dst_id_subquery_sql || e->dst_id_subquery_sql_param_name) return NULL;
        if (e->edge_already_bound) return NULL;
        if (e->triadic_src_var) return NULL;
        if (e->same_src_dst) return NULL;
        /* Bound-destination hop: a constraint this tier cannot express. */
        if (agg_hop_dst_already_bound(e, siblings, sibling_count, NULL))
            return NULL;
        /* Siblings must be directed (RIGHT/LEFT).  An undirected sibling
         * would need a UNION ALL, which this emitter does not write. */
        if (e->direction != CYP_REL_RIGHT && e->direction != CYP_REL_LEFT)
            return NULL;
        if (e->src_var == NULL || e->dst_var == NULL)
            return NULL;

        if (sibling_count == 0)
        {
            /* First sibling defines the root variable */
            root_var = e->src_var;
            siblings[sibling_count++] = e;
            walk = walk->child;
            continue;
        }

        /* Subsequent: if src_var == root_var, this is another sibling.
         * Otherwise, this is the start of the chain that produces root_var. */
        if (strcmp(e->src_var, root_var) == 0)
        {
            siblings[sibling_count++] = e;
            walk = walk->child;
            continue;
        }

        /* Not a sibling — break and start chain collection */
        break;
    }

    /* Need at least 1 sibling (the aggregate target).  More are optional
     * filter-applying expansions. */
    if (sibling_count < 1)
        return NULL;
    target = siblings[0];

    /* Now collect the chain: each hop produces the prior hop's src_var
     * (or for the first chain hop, produces root_var). */
    {
        const char *expected_dst = root_var;
        while (walk != NULL && walk->tag == CYP_PLAN_EXPAND
               && chain_count < MAX_CHAIN)
        {
            CypherPlanExpand *e = (CypherPlanExpand *) walk;

            /* Common exclusions */
            if (e->edge_type_count != 1) return NULL;
            if (e->path_slot >= 0) return NULL;
            if (e->sample_limit > 0) return NULL;
            if (e->anti_join_count > 0) return NULL;
            if (e->spatial_box) return NULL;
            if (e->dst_id_subquery_sql || e->dst_id_subquery_sql_param_name) return NULL;
            if (e->edge_already_bound) return NULL;
            if (e->triadic_src_var) return NULL;
            if (e->same_src_dst) return NULL;
            if (e->src_var == NULL || e->dst_var == NULL)
                return NULL;
            /* Bound-destination hop (see agg_hop_dst_already_bound).
             * expected_dst is this hop's legitimate chain link, so it is
             * excluded from the "already bound" test by construction --
             * only OTHER collected hops count. */
            if (strcmp(e->dst_var, expected_dst) == 0)
            {
                if (agg_hop_dst_already_bound(e, chain, chain_count, NULL))
                    return NULL;
            }
            else if (agg_hop_dst_already_bound(e, siblings, sibling_count, NULL))
                return NULL;

            /* Chain check: this hop's dst_var must equal expected_dst */
            if (strcmp(e->dst_var, expected_dst) != 0)
                return NULL;

            /* Direction: BOTH only allowed at innermost (verified below) */
            if (e->direction == CYP_REL_BOTH)
            {
                if (e->base.child == NULL ||
                    e->base.child->tag != CYP_PLAN_SCAN_NODES)
                    return NULL;
            }
            else if (e->direction != CYP_REL_RIGHT &&
                     e->direction != CYP_REL_LEFT)
                return NULL;

            chain[chain_count++] = e;
            expected_dst = e->src_var;
            walk = walk->child;
        }
    }

    /* Need ScanNodes at the bottom */
    if (walk == NULL || walk->tag != CYP_PLAN_SCAN_NODES)
        return NULL;
    scan = (CypherPlanScanNodes *) walk;

    /* Need at least 1 chain hop.  When chain_count == 0, the
     * sibling root IS the ScanNodes — that's the simple single-hop
     * shape that try_dst_grouped_pushdown already handles correctly. */
    if (chain_count < 1)
        return NULL;

    /* Reject ScanNodes with pushed WHERE / id-subquery / spatial / sort
     * hints, or a pattern predicate (an anti-join): the walk starts at the
     * source's id and tests none of them */
    if (scan->scan_where_expr) return NULL;
    if (scan->id_subquery_sql || scan->id_subquery_sql_param_name) return NULL;
    if (scan->spatial_box) return NULL;
    if (scan->anti_join_count > 0) return NULL;
    if (scan->sort_hint_count > 0 || scan->skip_hint > 0 ||
        scan->limit_hint > 0) return NULL;

    /* Point-source filter required: id(source) = N, or an inline {id: N}
     * the hot-column probe resolves to exactly one node holding the
     * PROPERTY (the map's value is never a node id).  Any other inline map
     * declines: this walk applies no property test to the source. */
    if (scan->inline_props != NULL)
    {
        if (scan->node_id_filter >= 0 ||
            !scan_inline_id_node(scan, ctx, &source_id))
            return NULL;
    }
    else if (scan->node_id_filter >= 0)
    {
        if (scan_names_a_label(scan))
            return NULL;    /* the walk would not test the label */
        source_id = scan->node_id_filter;
    }
    if (source_id < 0)
        return NULL;  /* couldn't resolve point source */

    /* Two supported agg shapes:
     *
     *   A (target-grouped, such as counting the other tags of a
     *     friend's posts by tag name): every group key is a prop of the
     *     target sibling's dst, every agg a non-DISTINCT count.
     *   B (root-grouped, such as counting a friend's posts per forum):
     *     every group key is a prop of the chain ROOT, every agg
     *     count(*) / count(target_dst) / count(DISTINCT target_dst).
     *     B is emitted only in CSR mode (there is no heap emission for
     *     it); when CSR mode cannot serve, the tier declines to the
     *     general executor.
     */
    if (agg->group_count == 0 || target->dst_var == NULL)
        return NULL;
    group_prop_names = palloc(agg->group_count * sizeof(char *));
    {
        const char *group_var = NULL;

        for (j = 0; j < agg->group_count; j++)
        {
            CypherAstNode *gast = agg->group_keys[j].expr->ast_expr;
            CypherAstPropAccess *gprop;
            CypherAstIdent *gident;
            if (gast == NULL || gast->tag != CYP_AST_PROP_ACCESS) {
                pfree(group_prop_names); return NULL;
            }
            gprop = (CypherAstPropAccess *) gast;
            if (gprop->expr == NULL || gprop->expr->tag != CYP_AST_IDENT) {
                pfree(group_prop_names); return NULL;
            }
            gident = (CypherAstIdent *) gprop->expr;
            if (group_var == NULL)
                group_var = gident->name;
            else if (strcmp(gident->name, group_var) != 0) {
                pfree(group_prop_names); return NULL;
            }
            group_prop_names[j] = gprop->prop_name;
        }
        if (strcmp(group_var, target->dst_var) == 0)
            root_grouped = false;
        else if (strcmp(group_var, root_var) == 0)
            root_grouped = true;
        else {
            pfree(group_prop_names); return NULL;
        }
    }
    agg_is_distinct_tgt = palloc0(agg->agg_count * sizeof(bool));
    for (j = 0; j < agg->agg_count; j++)
    {
        CypherAstNode *ast = agg->agg_items[j].expr->ast_expr;
        CypherAstFuncCall *fc;
        if (ast == NULL || ast->tag != CYP_AST_FUNC_CALL) {
            pfree(group_prop_names); return NULL;
        }
        fc = (CypherAstFuncCall *) ast;
        if (pg_strcasecmp(fc->func_name, "count") != 0) {
            pfree(group_prop_names); return NULL;
        }
        if (fc->distinct)
        {
            /* count(DISTINCT target_dst) — root-grouped shape only */
            if (!root_grouped ||
                fc->args.count != 1 ||
                fc->args.items[0]->tag != CYP_AST_IDENT ||
                strcmp(((CypherAstIdent *) fc->args.items[0])->name,
                       target->dst_var) != 0) {
                pfree(group_prop_names); return NULL;
            }
            agg_is_distinct_tgt[j] = true;
        }
        else if (!is_count_star(ast))
        {
            if (fc->args.count == 1 &&
                fc->args.items[0]->tag == CYP_AST_IDENT)
            {
                CypherAstIdent *id_arg = (CypherAstIdent *) fc->args.items[0];
                /* count(target_var) is fine; count(other_var) bails */
                if (strcmp(id_arg->name, target->dst_var) != 0) {
                    pfree(group_prop_names); return NULL;
                }
            }
            else { pfree(group_prop_names); return NULL; }
        }
    }

    /* Distinct edge_types WITHIN the chain (edge-uniqueness along a
     * single path). */
    for (i = 0; i < chain_count; i++)
        for (j = i + 1; j < chain_count; j++)
            if (strcmp(chain[i]->edge_types[0], chain[j]->edge_types[0]) == 0)
            {
                pfree(group_prop_names); return NULL;
            }

    /* Relationship uniqueness between the siblings, and between a sibling
     * and the chain: hops of one MATCH clause never bind one relationship
     * twice, and the joins below never exclude it.  Siblings of different
     * clauses (two HAS_TAG hops a MATCH apart) match independently; two
     * of one clause that could share a type decline. */
    for (i = 0; i < sibling_count; i++)
    {
        for (j = i + 1; j < sibling_count; j++)
            if (siblings[i]->pattern_seq == siblings[j]->pattern_seq &&
                count_types_overlap(siblings[i]->edge_types,
                                    siblings[i]->edge_type_count,
                                    siblings[j]->edge_types,
                                    siblings[j]->edge_type_count))
            {
                pfree(group_prop_names); return NULL;
            }
        for (j = 0; j < chain_count; j++)
            if (siblings[i]->pattern_seq == chain[j]->pattern_seq &&
                count_types_overlap(siblings[i]->edge_types,
                                    siblings[i]->edge_type_count,
                                    chain[j]->edge_types,
                                    chain[j]->edge_type_count))
            {
                pfree(group_prop_names); return NULL;
            }
    }

    /* Only the default graph, and no scope to apply. */
    if (ctx->graph_id != 1) { pfree(group_prop_names); return NULL; }
    if (cypher_exec_scope_active(ctx))
        { pfree(group_prop_names); return NULL; }


    /* ----------------------------------------------------------------
     * SQL emission.
     *
     * Aliases:
     *   - Chain: e_chain_0 (innermost, closest to ScanNodes),
     *            e_chain_1, ..., e_chain_{chain_count-1} (outermost,
     *            produces ROOT node).  Likewise n_chain_0..N for nodes.
     *   - The "ROOT node" is the dst of the outermost chain hop
     *     (n_chain_{chain_count-1}).
     *   - Siblings: e_sib_0 (target), e_sib_1, ..., e_sib_{S-1}.
     *     Sibling dst node aliases: n_sib_0 (target), n_sib_1, ...
     * ---------------------------------------------------------------- */
    initStringInfo(&sql);

    /* CSR-topology mode: batched pdb_csr_expand levels instead of heap
     * self-joins, when agg_csr_topo_usable allows it and the store is
     * fresh.  Otherwise the heap emission below runs. */
    if (agg_csr_topo_usable(chain, chain_count, siblings, sibling_count) &&
        build_tree_pushdown_sql_csr(&sql, agg, siblings, sibling_count,
                                    chain, chain_count, source_id,
                                    group_prop_names, root_grouped,
                                    agg_is_distinct_tgt, ctx))
    {
        graph_store_record_csr_topo_hit();
        goto tree_sql_ready;
    }
    resetStringInfo(&sql);

    /* The root-grouped shape has no heap emission: decline to the
     * general executor when the CSR emission cannot serve it. */
    if (root_grouped)
    {
        pfree(sql.data);
        pfree(group_prop_names);
        return NULL;
    }

    /* ----------------------------------------------------------------
     * Two-stage SQL with a CTE:
     *
     * Stage 1 (CTE `roots`): materialize the ROOT variable's node_id
     * with multiplicity.  Chain JOINs from the point source through
     * to the ROOT node, plus any filter-applying sibling JOINs
     * (siblings[1..S]), GROUP BY the ROOT id.
     *
     * Stage 2 (outer SELECT): aggregate over the target sibling
     * (siblings[0]) joined with the CTE's root ids, weighting by
     * the CTE's mult column.
     *
     * This CTE-based shape beats a single big JOIN because PG's
     * planner picks a much better join order when the inner pattern is
     * materialized first.
     * ---------------------------------------------------------------- */

    /* ============ Stage 0: src_edges CTE — materialized source-filtered edges ============
     *
     * Without this fence CTE, PG's planner picks a poor join order
     * for the multi-hop chain: it starts from the most-constrained
     * destination node (e.g. a tag with few rows) and walks UP the chain
     * via many loops over every KNOWS edge, accumulating an enormous
     * number of intermediate rows.
     *
     * Forcing src_edges as a MATERIALIZED CTE pins PG to start from
     * the edge relation and walk down naturally, avoiding the bad plan.
     *
     * ============ Stage 1: roots CTE — per-root multiplicity ============
     *
     * MATERIALIZED again, so PG can't inline it back into a single big
     * JOIN.  Aggregates chain + filter-siblings by root_id with
     * count(*) = multiplicity. */
    appendStringInfoString(&sql, "WITH src_edges AS MATERIALIZED (SELECT * FROM pdb_edges WHERE ");
    {
        CypherPlanExpand *innermost = chain[chain_count - 1];
        char *q = quote_literal_cstr(innermost->edge_types[0]);
        if (innermost->direction == CYP_REL_BOTH)
            appendStringInfo(&sql,
                "(from_node = %lld OR to_node = %lld) AND edge_type = %s",
                (long long) source_id, (long long) source_id, q);
        else if (innermost->direction == CYP_REL_RIGHT)
            appendStringInfo(&sql,
                "from_node = %lld AND edge_type = %s",
                (long long) source_id, q);
        else
            appendStringInfo(&sql,
                "to_node = %lld AND edge_type = %s",
                (long long) source_id, q);
        cypher_scope_clause_declined(&sql, "pdb_edges", PDB_SCOPE_EDGE, ctx);
        pfree(q);
    }
    appendStringInfoString(&sql, "), roots AS MATERIALIZED (SELECT ");

    /* Determine ROOT alias: it's the dst of the OUTERMOST chain hop,
     * i.e. chain[0]'s dst (chain[0] is collected as the first hop
     * walking down from the siblings; in inner-to-outer SQL emission
     * the outermost chain hop becomes n_chain_{chain_count-1}). */
    appendStringInfo(&sql, "n_chain_%d.node_id AS root_id, count(*) AS mult",
                     chain_count - 1);

    /* FROM src_edges (the materialized source-filtered edges CTE).
     * The source/edge_type/graph_id filters were applied inside the
     * src_edges CTE — no trailing WHERE needed. */
    appendStringInfoString(&sql, " FROM src_edges e_chain_0");

    /* Walk chain inner→outer, JOINing dst nodes and next edges */
    for (i = 0; i < chain_count; i++)
    {
        CypherPlanExpand *hop = chain[chain_count - 1 - i];
        int e_idx = i;
        int n_idx = i;

        {
            char scope_n[24];

            snprintf(scope_n, sizeof(scope_n), "n_chain_%d", n_idx);
            if (hop->direction == CYP_REL_BOTH)
                appendStringInfo(&sql,
                    " JOIN pdb_nodes n_chain_%d ON n_chain_%d.node_id = "
                    "(CASE WHEN e_chain_%d.from_node = %lld "
                    " THEN e_chain_%d.to_node ELSE e_chain_%d.from_node END)",
                    n_idx, n_idx, e_idx, (long long) source_id,
                    e_idx, e_idx);
            else
            {
                const char *dst_col = (hop->direction == CYP_REL_RIGHT) ?
                                      "to_node" : "from_node";
                appendStringInfo(&sql,
                    " JOIN pdb_nodes n_chain_%d ON n_chain_%d.node_id = "
                    "e_chain_%d.%s",
                    n_idx, n_idx, e_idx, dst_col);
            }
            cypher_scope_clause_declined(&sql, scope_n, PDB_SCOPE_NODE, ctx);
        }

        if (hop->dst_label_count > 0)
        {
            char alias[24];
            snprintf(alias, sizeof(alias), "n_chain_%d.node_labels", n_idx);
            append_label_filter(&sql, alias, hop->dst_labels,
                                hop->dst_label_count);
        }
        else if (hop->dst_label != NULL)
        {
            char *q = quote_literal_cstr(hop->dst_label);
            {
                char _al[32];   /* "n_chain_" + an int: cannot truncate */

                snprintf(_al, sizeof(_al), "n_chain_%d", n_idx);
                append_label_cont_and_alias(&sql, _al, q);
            }
            pfree(q);
        }
        if (hop->dst_inline_props)
        {
            char alias[16];
            snprintf(alias, sizeof(alias), "n_chain_%d", n_idx);
            append_inline_props_sql(&sql, alias, hop->dst_inline_props,
                                    ctx->vars->count, ctx);
        }
        if (hop->dst_where_expr)
        {
            char alias[16];
            snprintf(alias, sizeof(alias), "n_chain_%d", n_idx);
            append_composite_where_sql(&sql, alias, hop->dst_where_expr);
        }

        if (i + 1 < chain_count)
        {
            CypherPlanExpand *next_hop = chain[chain_count - 1 - (i + 1)];
            int next_e = e_idx + 1;
            const char *next_src_col;

            if (next_hop->direction == CYP_REL_RIGHT)
                next_src_col = "from_node";
            else if (next_hop->direction == CYP_REL_LEFT)
                next_src_col = "to_node";
            else
            {
                pfree(group_prop_names); pfree(sql.data); return NULL;
            }

            {
                char *q = quote_literal_cstr(next_hop->edge_types[0]);
                char scope_e[24];

                snprintf(scope_e, sizeof(scope_e), "e_chain_%d", next_e);
                appendStringInfo(&sql,
                    " JOIN pdb_edges e_chain_%d ON e_chain_%d.%s = n_chain_%d.node_id "
                    "AND e_chain_%d.edge_type = %s",
                    next_e, next_e, next_src_col, n_idx,
                    next_e, q);
                cypher_scope_clause_declined(&sql, scope_e, PDB_SCOPE_EDGE, ctx);
                pfree(q);
            }
        }
    }

    /* Filter-applying siblings (siblings[1..S]) — JOIN'd at the root */
    {
        char root_alias[24];
        snprintf(root_alias, sizeof(root_alias), "n_chain_%d", chain_count - 1);

        for (i = 1; i < sibling_count; i++)
        {
            CypherPlanExpand *sib = siblings[i];
            const char *sib_src_col, *sib_dst_col;

            if (sib->direction == CYP_REL_RIGHT)
            {
                sib_src_col = "from_node"; sib_dst_col = "to_node";
            }
            else
            {
                sib_src_col = "to_node"; sib_dst_col = "from_node";
            }

            {
                char *q = quote_literal_cstr(sib->edge_types[0]);
                char scope_e[24];
                char scope_n[24];

                snprintf(scope_e, sizeof(scope_e), "ef_sib_%d", i);
                snprintf(scope_n, sizeof(scope_n), "nf_sib_%d", i);
                appendStringInfo(&sql,
                    " JOIN pdb_edges ef_sib_%d ON ef_sib_%d.%s = %s.node_id "
                    "AND ef_sib_%d.edge_type = %s",
                    i, i, sib_src_col, root_alias,
                    i, q);
                cypher_scope_clause_declined(&sql, scope_e, PDB_SCOPE_EDGE, ctx);
                pfree(q);

                appendStringInfo(&sql,
                    " JOIN pdb_nodes nf_sib_%d ON nf_sib_%d.node_id = ef_sib_%d.%s",
                    i, i, i, sib_dst_col);
                cypher_scope_clause_declined(&sql, scope_n, PDB_SCOPE_NODE, ctx);
            }

            if (sib->dst_label_count > 0)
            {
                char alias[24];
                snprintf(alias, sizeof(alias), "nf_sib_%d.node_labels", i);
                append_label_filter(&sql, alias, sib->dst_labels,
                                    sib->dst_label_count);
            }
            else if (sib->dst_label)
            {
                char *q = quote_literal_cstr(sib->dst_label);
                {
                    char _al[32];   /* "nf_sib_" + an int: cannot truncate */

                    snprintf(_al, sizeof(_al), "nf_sib_%d", i);
                    append_label_cont_and_alias(&sql, _al, q);
                }
                pfree(q);
            }
            if (sib->dst_inline_props)
            {
                char alias[16];
                snprintf(alias, sizeof(alias), "nf_sib_%d", i);
                append_inline_props_sql(&sql, alias, sib->dst_inline_props,
                                        ctx->vars->count, ctx);
            }
            if (sib->dst_where_expr)
            {
                char alias[16];
                snprintf(alias, sizeof(alias), "nf_sib_%d", i);
                append_composite_where_sql(&sql, alias, sib->dst_where_expr);
            }
            if (sib->edge_inline_props)
            {
                char alias[16];
                snprintf(alias, sizeof(alias), "ef_sib_%d", i);
                append_inline_props_sql(&sql, alias, sib->edge_inline_props,
                                        ctx->vars->count, ctx);
            }
            if (sib->edge_where_expr)
            {
                char alias[16];
                snprintf(alias, sizeof(alias), "ef_sib_%d", i);
                append_composite_where_sql(&sql, alias, sib->edge_where_expr);
            }
        }
    }

    /* GROUP BY root_id (so mult counts multiplicity per root) */
    appendStringInfo(&sql, " GROUP BY n_chain_%d.node_id)",
                     chain_count - 1);

    /* ============ Stage 2: outer SELECT aggregating target sibling ============ */
    appendStringInfoString(&sql, " SELECT ");
    for (j = 0; j < agg->group_count; j++)
    {
        char *q = quote_literal_cstr(group_prop_names[j]);
        if (j > 0) appendStringInfoString(&sql, ", ");
        appendStringInfo(&sql, "(n_sib_0.properties->>%s)", q);
        pfree(q);
    }
    for (j = 0; j < agg->agg_count; j++)
        appendStringInfoString(&sql, ", sum(r.mult)::bigint");

    /* FROM the CTE + target sibling JOIN */
    {
        CypherPlanExpand *sib = target;
        const char *sib_src_col, *sib_dst_col;

        if (sib->direction == CYP_REL_RIGHT)
        {
            sib_src_col = "from_node"; sib_dst_col = "to_node";
        }
        else
        {
            sib_src_col = "to_node"; sib_dst_col = "from_node";
        }

        {
            char *q = quote_literal_cstr(sib->edge_types[0]);
            appendStringInfo(&sql,
                " FROM roots r"
                " JOIN pdb_edges e_sib_0 ON e_sib_0.%s = r.root_id "
                "AND e_sib_0.edge_type = %s",
                sib_src_col, q);
            cypher_scope_clause_declined(&sql, "e_sib_0", PDB_SCOPE_EDGE, ctx);
            appendStringInfo(&sql,
                " JOIN pdb_nodes n_sib_0 ON n_sib_0.node_id = e_sib_0.%s",
                sib_dst_col);
            cypher_scope_clause_declined(&sql, "n_sib_0", PDB_SCOPE_NODE, ctx);
            pfree(q);
        }

        /* Target sibling's dst filters */
        if (sib->dst_label_count > 0)
            append_label_filter(&sql, "n_sib_0.node_labels",
                                sib->dst_labels, sib->dst_label_count);
        else if (sib->dst_label)
        {
            char *q = quote_literal_cstr(sib->dst_label);
            append_label_cont_and(&sql, "n_sib_0.node_labels", q);
            pfree(q);
        }
        if (sib->dst_inline_props)
            append_inline_props_sql(&sql, "n_sib_0", sib->dst_inline_props,
                                    ctx->vars->count, ctx);
        if (sib->dst_where_expr)
            append_composite_where_sql(&sql, "n_sib_0", sib->dst_where_expr);
        if (sib->edge_inline_props)
            append_inline_props_sql(&sql, "e_sib_0", sib->edge_inline_props,
                                    ctx->vars->count, ctx);
        if (sib->edge_where_expr)
            append_composite_where_sql(&sql, "e_sib_0", sib->edge_where_expr);
    }

    /* GROUP BY */
    appendStringInfoString(&sql, " GROUP BY ");
    for (j = 0; j < agg->group_count; j++)
    {
        char *q = quote_literal_cstr(group_prop_names[j]);
        if (j > 0) appendStringInfoString(&sql, ", ");
        appendStringInfo(&sql, "(n_sib_0.properties->>%s)", q);
        pfree(q);
    }

    /* ORDER BY and LIMIT only over aggregate columns: the group keys
     * are text here (see agg_hints_on_aggregates_only). */
    if (agg_hints_on_aggregates_only(agg))
    {
        appendStringInfoString(&sql, " ORDER BY ");
        for (j = 0; j < agg->sort_hint_count; j++)
        {
            if (j > 0) appendStringInfoString(&sql, ", ");
            appendStringInfoString(&sql, "sum(r.mult)");
            if (!agg->sort_hints[j].ascending)
                appendStringInfoString(&sql, " DESC");
        }
        if (agg->limit_hint > 0)
            appendStringInfo(&sql, " LIMIT %d", agg->limit_hint);
    }

    /* Execute */
tree_sql_ready:
    pdb_log_agg_sql("agg", sql.data);
    ret = SPI_execute(sql.data, true, 0);
    pfree(sql.data);
    if (ret != SPI_OK_SELECT)
    {
        pfree(group_prop_names);
        return NULL;
    }

    /* Build result rows (same shape as try_dst_grouped_pushdown's output) */
    total_cols = agg->group_count + agg->agg_count;
    slot_count = total_cols;
    if (ctx->vars->count > slot_count) slot_count = ctx->vars->count;

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);

    for (i = 0; i < (int) SPI_processed; i++)
    {
        CypherExecRow out_row;
        bool isnull;
        cypher_row_init(&out_row, slot_count);

        for (j = 0; j < agg->group_count; j++)
        {
            int target_slot = j;
            char *val_str;

            if (agg->group_keys[j].alias)
            {
                int var_slot = cypher_var_table_lookup(
                    ctx->vars, agg->group_keys[j].alias);
                if (var_slot >= 0 && var_slot < slot_count)
                    target_slot = var_slot;
            }
            val_str = SPI_getvalue(SPI_tuptable->vals[i],
                                   SPI_tuptable->tupdesc, j + 1);
            if (val_str == NULL)
                out_row.nulls[target_slot] = true;
            else
            {
                Datum jb = DirectFunctionCall1(jsonb_in,
                    CStringGetDatum(psprintf("\"%s\"", val_str)));
                out_row.values[target_slot] = jb;
                out_row.nulls[target_slot] = false;
                pfree(val_str);
            }
        }
        for (j = 0; j < agg->agg_count; j++)
        {
            int target_slot = agg->group_count + j;
            int64 cnt;
            if (agg->agg_items[j].alias)
            {
                int var_slot = cypher_var_table_lookup(
                    ctx->vars, agg->agg_items[j].alias);
                if (var_slot >= 0 && var_slot < slot_count)
                    target_slot = var_slot;
            }
            cnt = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                SPI_tuptable->tupdesc, agg->group_count + j + 1, &isnull));
            if (isnull)
                out_row.nulls[target_slot] = true;
            else
            {
                Datum jb = DirectFunctionCall1(jsonb_in,
                    CStringGetDatum(psprintf("%lld", (long long) cnt)));
                out_row.values[target_slot] = jb;
                out_row.nulls[target_slot] = false;
            }
        }
        cypher_rs_add_row(rs, &out_row);
    }

    pfree(group_prop_names);
    rs->pre_sorted = agg_hints_on_aggregates_only(agg);
    return rs;
#undef MAX_SIBLINGS
#undef MAX_CHAIN
}

static void agg_group_key_append(StringInfo key_str, Datum gv);

static CypherResultSet *
try_dst_grouped_pushdown(CypherPlanAggregate *agg, CypherPlanExpand *exp,
                         CypherPlanFilter *interposed_filter,
                         char *filter_sql, CypherExecContext *ctx)
{
    const char **group_prop_names;
    CypherResultSet *grandchild_rs;
    CypherResultSet *rs;
    int src_slot, i, j;
    int total_cols;
    bool has_distinct = false;
    bool key_sorted = false;    /* a sort hint targets a group-key slot */
    bool sort_pushed = false;   /* the aggregate-only ORDER BY went to SQL */
    StringInfoData in_list;
    bool in_first;
    HTAB *seen_ids;
    HASHCTL ictl;
    int   reuse_slots[8];
    int   reuse_n = 0;
    typedef struct { int64 src_id; int n; int64 ids[8]; } ReuseKey;
    typedef struct { ReuseKey key; int64 mult; } ReuseEntry;
    HTAB *reuse_mult = NULL;

    /* An SQL tier: the scope builder applies the statement's scope, and
     * it declines where only the general executor may answer. */
    if (cypher_exec_scope_row_path_only(ctx))
        return NULL;

    if (agg->group_count == 0 || exp->dst_var == NULL || exp->src_var == NULL)
        return NULL;

    /* Check all group keys are dst_var.property */
    group_prop_names = palloc(agg->group_count * sizeof(char *));
    for (j = 0; j < agg->group_count; j++)
    {
        CypherAstNode *gast = agg->group_keys[j].expr->ast_expr;
        CypherAstPropAccess *gprop;
        CypherAstIdent *gident;

        if (gast == NULL || gast->tag != CYP_AST_PROP_ACCESS)
        {
            pfree(group_prop_names);
            return NULL;
        }
        gprop = (CypherAstPropAccess *) gast;
        if (gprop->expr == NULL || gprop->expr->tag != CYP_AST_IDENT)
        {
            pfree(group_prop_names);
            return NULL;
        }
        gident = (CypherAstIdent *) gprop->expr;
        if (strcmp(gident->name, exp->dst_var) != 0)
        {
            pfree(group_prop_names);
            return NULL;
        }
        group_prop_names[j] = gprop->prop_name;
    }

    /* All aggregates must be count(*) or count(dst_var) */
    for (j = 0; j < agg->agg_count; j++)
    {
        CypherAstNode *ast = agg->agg_items[j].expr->ast_expr;
        CypherAstFuncCall *fc;

        if (ast == NULL || ast->tag != CYP_AST_FUNC_CALL)
        {
            pfree(group_prop_names);
            return NULL;
        }
        fc = (CypherAstFuncCall *) ast;
        if (pg_strcasecmp(fc->func_name, "count") != 0)
        {
            pfree(group_prop_names);
            return NULL;
        }
        if (fc->distinct)
            has_distinct = true;

        if (!is_count_star(ast))
        {
            if (fc->args.count == 1 &&
                fc->args.items[0]->tag == CYP_AST_IDENT)
            {
                CypherAstIdent *ident =
                    (CypherAstIdent *) fc->args.items[0];
                if (strcmp(ident->name, exp->dst_var) != 0)
                {
                    pfree(group_prop_names);
                    return NULL;
                }
            }
            else
            {
                pfree(group_prop_names);
                return NULL;
            }
        }
    }

    /* Relationship uniqueness: the relationships the input rows arrived
     * by through this clause's hops below are excluded from the hop, per
     * row (the join below); a DISTINCT count over the excluded rows has
     * no multiplied form, and declines. */
    if (!count_reuse_slots(exp, reuse_slots, &reuse_n, 8) ||
        (reuse_n > 0 && has_distinct))
    {
        pfree(group_prop_names);
        return NULL;
    }

    /* Execute grandchild plan to get source node IDs */
    grandchild_rs = cypher_exec_plan(exp->base.child, ctx);
    if (grandchild_rs == NULL || grandchild_rs->row_count == 0)
    {
        pfree(group_prop_names);
        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);
        return rs;
    }

    src_slot = cypher_var_table_lookup(ctx->vars, exp->src_var);
    if (src_slot < 0)
    {
        pfree(group_prop_names);
        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);
        return rs;
    }

    /* A destination or edge variable bound in the input rows is a
     * constraint the SQL below never renders (it would invent groups
     * the binding excludes). */
    if (agg_input_binds_var(grandchild_rs, ctx, exp->dst_var) ||
        agg_input_binds_var(grandchild_rs, ctx, exp->edge_var))
    {
        pfree(group_prop_names);
        return NULL;
    }

    /* Build src_id → multiplicity map.
     *
     * When grandchild_rs has multiple rows reaching the same src_id (via
     * different earlier-MATCH paths), Cypher's bag semantics for count(*)
     * means each path contributes a separate row to the final aggregate.
     * Two options exist:
     *   (a) bail and let row-by-row aggregation handle it (correct but
     *       slow on high-fanout patterns)
     *   (b) track multiplicity per src and emit SQL that multiplies the
     *       per-src count by the multiplicity via a JOIN against a
     *       VALUES clause.
     *
     * Path (b) is correct for count(*) and count(dst_var) — both grow
     * linearly with multiplicity.  For count(DISTINCT dst_var), the
     * dedup happens across the multiplied stream, so multiplicity DOES
     * matter for non-distinct destinations but bails on distinct.
     *
     * On multipath inputs, the inline aggregation avoids row-by-row
     * SPI dispatch by folding the per-source multiplicity into the
     * aggregate in a single pass. */
    typedef struct { int64 src_id; int64 mult; } SrcMultEntry;
    HASHCTL mctl;
    HTAB *src_mult;
    bool multipath_seen = false;
    SrcMultEntry *me;

    memset(&mctl, 0, sizeof(mctl));
    mctl.keysize = sizeof(int64);
    mctl.entrysize = sizeof(SrcMultEntry);
    mctl.hcxt = CurrentMemoryContext;
    src_mult = hash_create("dst_grp_src_mult", 64, &mctl,
                           HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    if (reuse_n > 0)
    {
        memset(&mctl, 0, sizeof(mctl));
        mctl.keysize = sizeof(ReuseKey);
        mctl.entrysize = sizeof(ReuseEntry);
        mctl.hcxt = CurrentMemoryContext;
        reuse_mult = hash_create("dst_grp_reuse_mult", 64, &mctl,
                                 HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    }

    /* seen_ids and in_list feed the single-path SQL emission below,
     * which takes the sources as an IN list when no source repeats. */
    memset(&ictl, 0, sizeof(ictl));
    ictl.keysize = sizeof(int64);
    ictl.entrysize = sizeof(int64);
    ictl.hcxt = CurrentMemoryContext;
    seen_ids = hash_create("dst_grp_ids", 64, &ictl,
                           HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    initStringInfo(&in_list);
    in_first = true;

    for (i = 0; i < grandchild_rs->row_count; i++)
    {
        Datum src_jb, id_datum;
        int64 src_id;
        bool found;

        if (src_slot >= grandchild_rs->rows[i].slot_count ||
            grandchild_rs->rows[i].nulls[src_slot])
            continue;

        src_jb = grandchild_rs->rows[i].values[src_slot];
        id_datum = cypher_jsonb_get_field(src_jb, PDB_KEY_SYS_ID);
        if (DatumGetPointer(id_datum) == NULL)
            continue;

        src_id = cypher_jsonb_to_int64(id_datum);

        /* the row's own relationships of this clause, kept beside its
         * source: the hop may not bind them again */
        if (reuse_mult != NULL)
        {
            ReuseKey    rk;
            ReuseEntry *re;
            bool        rfound;

            memset(&rk, 0, sizeof(rk));
            rk.src_id = src_id;
            rk.n = reuse_n;
            if (!count_row_reuse_ids(&grandchild_rs->rows[i], reuse_slots,
                                     reuse_n, rk.ids))
            {
                agg_hash_drop(reuse_mult);
                agg_hash_drop(src_mult);
                agg_hash_drop(seen_ids);
                pfree(group_prop_names);
                pfree(in_list.data);
                return NULL;
            }
            re = hash_search(reuse_mult, &rk, HASH_ENTER, &rfound);
            if (!rfound)
                re->mult = 0;
            re->mult++;
            multipath_seen = true;
        }

        /* Track multiplicity */
        me = hash_search(src_mult, &src_id, HASH_ENTER, &found);
        if (!found)
            me->mult = 1;
        else
        {
            me->mult++;
            multipath_seen = true;
        }

        /* Build seen_ids + in_list for the single-path path */
        hash_search(seen_ids, &src_id, HASH_ENTER, &found);
        if (!found)
        {
            if (!in_first)
                appendStringInfoChar(&in_list, ',');
            appendStringInfo(&in_list, "%ld", (long) src_id);
            in_first = false;
        }
    }
    agg_hash_drop(seen_ids);

    if (in_list.len == 0)
    {
        agg_hash_drop(src_mult);
        pfree(group_prop_names);
        pfree(in_list.data);
        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);
        return rs;
    }

    /* DISTINCT aggregates need the dedup to apply across the multiplied
     * stream — multiplicity-weighted SUM doesn't preserve DISTINCT.  In
     * the multipath case, decline to the general executor.  Single-path
     * is fine. */
    if (multipath_seen && has_distinct)
    {
        agg_hash_drop(src_mult);
        pfree(group_prop_names);
        pfree(in_list.data);
        return NULL;
    }

    /* Build and execute SQL with GROUP BY on destination properties */
    {
        StringInfoData sql;
        int ret;
        const char *dst_col, *src_col;

        total_cols = agg->group_count + agg->agg_count;

        if (exp->direction == CYP_REL_RIGHT)
        {
            dst_col = "e.to_node";
            src_col = "e.from_node";
        }
        else
        {
            dst_col = "e.from_node";
            src_col = "e.to_node";
        }

        initStringInfo(&sql);

        /* Multipath path: emit a JOIN against an inline (src_id, mult)
         * VALUES table and replace count(*) with sum(mult).  Same
         * shape as the single-path SQL but multiplies each per-src
         * count by its multiplicity from the grandchild bag. */
        if (multipath_seen)
        {
            HASH_SEQ_STATUS seq;
            bool first_val = true;

            appendStringInfoString(&sql, "WITH src_mult(src_id, excl, mult) AS (VALUES ");
            if (reuse_mult != NULL)
            {
                ReuseEntry *re;
                int         k;

                hash_seq_init(&seq, reuse_mult);
                while ((re = (ReuseEntry *) hash_seq_search(&seq)) != NULL)
                {
                    if (!first_val)
                        appendStringInfoChar(&sql, ',');
                    appendStringInfo(&sql, "(%ld::bigint,ARRAY[",
                                     (long) re->key.src_id);
                    for (k = 0; k < re->key.n; k++)
                        appendStringInfo(&sql, "%s%ld", k > 0 ? "," : "",
                                         (long) re->key.ids[k]);
                    appendStringInfo(&sql, "]::bigint[],%ld::bigint)",
                                     (long) re->mult);
                    first_val = false;
                }
            }
            else
            {
                hash_seq_init(&seq, src_mult);
                while ((me = (SrcMultEntry *) hash_seq_search(&seq)) != NULL)
                {
                    if (!first_val)
                        appendStringInfoChar(&sql, ',');
                    appendStringInfo(&sql, "(%ld::bigint,'{}'::bigint[],%ld::bigint)",
                                     (long) me->src_id, (long) me->mult);
                    first_val = false;
                }
            }
            appendStringInfoString(&sql, ") SELECT ");
        }
        else
        {
            appendStringInfoString(&sql, "SELECT ");
        }

        for (j = 0; j < agg->group_count; j++)
        {
            char *q = quote_literal_cstr(group_prop_names[j]);
            if (j > 0)
                appendStringInfoString(&sql, ", ");
            /* -> not ->>: the arrow keeps the key's jsonb type.  ->> is
             * a text cast, under which {k: 7} would group as the string
             * "7".  SQL NULL (missing) and json null arrive as separate
             * groups; the builder below folds them into Cypher's one
             * null group. */
            appendStringInfo(&sql, "(n.properties->%s)", q);
            pfree(q);
        }

        for (j = 0; j < agg->agg_count; j++)
        {
            const char *count_expr;
            if (multipath_seen)
                count_expr = "sum(sm.mult)::bigint";
            else if (has_distinct &&
                     !is_count_star(agg->agg_items[j].expr->ast_expr))
                count_expr = "count(DISTINCT n.node_id)";
            else
                count_expr = "count(*)";
            appendStringInfo(&sql, ", %s", count_expr);
        }

        if (multipath_seen)
        {
            appendStringInfo(&sql,
                " FROM src_mult sm"
                " JOIN pdb_edges e ON %s = sm.src_id"
                " AND e.edge_id <> ALL (sm.excl)",
                src_col);
            cypher_scope_clause(&sql, "e", PDB_SCOPE_EDGE, ctx);
            appendStringInfo(&sql,
                " JOIN pdb_nodes n ON n.node_id = %s", dst_col);
            cypher_scope_clause(&sql, "n", PDB_SCOPE_NODE, ctx);
            appendStringInfoString(&sql, " WHERE TRUE");
        }
        else
        {
            appendStringInfo(&sql,
                " FROM pdb_edges e JOIN pdb_nodes n ON n.node_id = %s",
                dst_col);
            cypher_scope_clause(&sql, "n", PDB_SCOPE_NODE, ctx);
            appendStringInfo(&sql,
                " WHERE %s IN (%s)", src_col, in_list.data);
            cypher_scope_clause(&sql, "e", PDB_SCOPE_EDGE, ctx);
        }

        append_edge_type_filter(&sql, "e", exp->edge_types, exp->edge_type_count);
        if (exp->dst_label_count > 0)
            append_label_filter(&sql, "n.node_labels", exp->dst_labels, exp->dst_label_count);
        else if (exp->dst_label)
        {
            char *q = quote_literal_cstr(exp->dst_label);
            append_label_cont_and(&sql, "n.node_labels", q);
            pfree(q);
        }
        if (filter_sql)
            appendStringInfoString(&sql, filter_sql);

        /* Inline property filter on destination node (e.g., {name: "Charlie"}) */
        if (exp->dst_inline_props)
            append_inline_props_sql(&sql, "n", exp->dst_inline_props,
                                    ctx->vars->count, ctx);

        /* Inline property filter on edge (e.g., -[:R {weight: 1}]->) */
        append_inline_props_sql(&sql, "e", exp->edge_inline_props,
                                ctx->vars->count, ctx);

        /* WHERE clauses pushed onto the Expand's dst/edge by the planner
         * (e.g. WHERE otherTag.name <> 'X' on a second MATCH clause).
         * Without these, predicates like `<>` silently drop on the floor —
         * the seed tag would appear in the aggregate group and inflate
         * counts.  filter_sql above only carries the *interposed*-Filter
         * predicate; dst_where_expr / edge_where_expr ride along on the
         * Expand itself and need separate translation. */
        if (exp->dst_where_expr)
            append_composite_where_sql(&sql, "n", exp->dst_where_expr);
        if (exp->edge_where_expr)
            append_composite_where_sql(&sql, "e", exp->edge_where_expr);

        appendStringInfoString(&sql, " GROUP BY ");
        for (j = 0; j < agg->group_count; j++)
        {
            char *q = quote_literal_cstr(group_prop_names[j]);
            if (j > 0)
                appendStringInfoString(&sql, ", ");
            appendStringInfo(&sql, "(n.properties->%s)", q);
            pfree(q);
        }

        /* ORDER BY pushdown -- AGGREGATE columns only.  A hint on a
         * GROUP-KEY slot is not pushed: the key is exact jsonb, and
         * jsonb's type order differs from Cypher's, so the parent Sort
         * orders in C.  The LIMIT is never pushed: the builder below may
         * FOLD the two null-flavor groups into one, moving a summed
         * count past a boundary SQL already cut. */
        for (j = 0; j < agg->sort_hint_count; j++)
            if (agg->sort_hints[j].slot_index >= 0 &&
                agg->sort_hints[j].slot_index < agg->group_count)
                key_sorted = true;
        if (agg->sort_hint_count > 0 && !key_sorted)
        {
            appendStringInfoString(&sql, " ORDER BY ");
            for (j = 0; j < agg->sort_hint_count; j++)
            {
                if (j > 0)
                    appendStringInfoString(&sql, ", ");
                /* Aggregate column.  multipath uses sum(sm.mult);
                 * single-path uses count(*). */
                if (multipath_seen)
                    appendStringInfoString(&sql, "sum(sm.mult)");
                else
                    appendStringInfoString(&sql, "count(*)");
                if (!agg->sort_hints[j].ascending)
                    appendStringInfoString(&sql, " DESC");
            }
            sort_pushed = true;
        }

        pfree(in_list.data);
        pfree(group_prop_names);
        agg_hash_drop(src_mult);

        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);

        pdb_log_agg_sql("try_dst_grouped_pushdown", sql.data);
        ret = SPI_execute(sql.data, true, 0);
        pfree(sql.data);

        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            /* The keys arrive as exact jsonb.  Canonicalize each row's
             * key tuple (agg_group_key_append: json null appends
             * NOTHING, so it and SQL NULL canonicalize identically)
             * and fold rows with equal tuples -- Cypher has ONE null
             * group where the jsonb GROUP BY made two.  Summing every
             * count column is exact for the fold: a node carries
             * exactly one null flavor per key, so the folded sets are
             * disjoint (plain, sum(mult), and count(DISTINCT) alike).
             * First-seen order is preserved; a fold under a pushed
             * aggregate ORDER BY moves the summed row's rank, so the
             * pre-sorted claim is withdrawn when one happens. */
            int slot_count = total_cols;
            int nrows = (int) SPI_processed;
            int ngroups = 0;
            bool merged_any = false;
            Datum *gkeys;       /* [group][key j]: jsonb copy, 0 = null */
            int64 *gsums;       /* [group][agg j] */
            HTAB *kh;
            MemoryContext kcxt = CurrentMemoryContext;
            typedef struct DGKeyEntry { AggKey key; int idx; } DGKeyEntry;

            if (ctx->vars->count > slot_count)
                slot_count = ctx->vars->count;

            gkeys = palloc0(sizeof(Datum) * (Size) nrows * agg->group_count);
            gsums = palloc0(sizeof(int64) * (Size) nrows * agg->agg_count);
            kh = agg_key_table_create("dst_grouped_fold", 64,
                                      sizeof(DGKeyEntry));

            for (i = 0; i < nrows; i++)
            {
                StringInfoData ks;
                DGKeyEntry *ke;
                bool found;
                bool isnull;
                int  idx;

                initStringInfo(&ks);
                for (j = 0; j < agg->group_count; j++)
                {
                    Datum kd = SPI_getbinval(SPI_tuptable->vals[i],
                                             SPI_tuptable->tupdesc,
                                             j + 1, &isnull);

                    if (!isnull)
                        agg_group_key_append(&ks, kd);
                    appendStringInfoChar(&ks, '\x01');
                }
                ke = agg_key_enter(kh, kcxt, ks.data, ks.len, &found);
                pfree(ks.data);
                if (!found)
                {
                    ke->idx = ngroups++;
                    for (j = 0; j < agg->group_count; j++)
                    {
                        StringInfoData one;
                        Datum kd = SPI_getbinval(SPI_tuptable->vals[i],
                                                 SPI_tuptable->tupdesc,
                                                 j + 1, &isnull);

                        /* null-effective (SQL null or json null) keeps
                         * the zero Datum = the null group key */
                        initStringInfo(&one);
                        if (!isnull)
                            agg_group_key_append(&one, kd);
                        if (one.len > 0)
                            gkeys[ke->idx * agg->group_count + j] =
                                PointerGetDatum(DatumGetJsonbPCopy(kd));
                        pfree(one.data);
                    }
                }
                else
                    merged_any = true;
                idx = ke->idx;
                for (j = 0; j < agg->agg_count; j++)
                {
                    int64 cnt = DatumGetInt64(
                        SPI_getbinval(SPI_tuptable->vals[i],
                                      SPI_tuptable->tupdesc,
                                      agg->group_count + j + 1,
                                      &isnull));

                    gsums[idx * agg->agg_count + j] += isnull ? 0 : cnt;
                }
            }
            agg_hash_drop(kh);

            for (i = 0; i < ngroups; i++)
            {
                CypherExecRow out_row;

                cypher_row_init(&out_row, slot_count);
                for (j = 0; j < agg->group_count; j++)
                {
                    int target_slot = agg_group_key_slot(agg, j, ctx,
                                                         slot_count);
                    Datum kv = gkeys[i * agg->group_count + j];
                    Datum outv =
                        kv != (Datum) 0 ? kv : cypher_make_jsonb_null();

                    /* Dual-write: positional + the resolved slot. */
                    if (j < slot_count)
                    {
                        out_row.values[j] = outv;
                        out_row.nulls[j] = false;
                    }
                    out_row.values[target_slot] = outv;
                    out_row.nulls[target_slot] = false;
                }
                for (j = 0; j < agg->agg_count; j++)
                {
                    int target_slot = agg->group_count + j;

                    if (agg->agg_items[j].alias)
                    {
                        int var_slot = cypher_var_table_lookup(ctx->vars,
                                                               agg->agg_items[j].alias);
                        if (var_slot >= 0 && var_slot < slot_count)
                            target_slot = var_slot;
                    }
                    out_row.values[target_slot] =
                        cypher_make_jsonb_int(gsums[i * agg->agg_count + j]);
                    out_row.nulls[target_slot] = false;
                }
                cypher_rs_add_row(rs, &out_row);
            }
            pfree(gkeys);
            pfree(gsums);

            if (sort_pushed && !merged_any)
                rs->pre_sorted = true;
        }

        return rs;
    }
}

/* ============================================================================
 * Aggregate Pushdown: when Aggregate(count) sits on top of Expand (optionally
 * with a Filter in between), bypass the expand and run a single
 * COUNT ... GROUP BY query via SPI. This avoids materializing every individual
 * destination row just to count them.
 *
 * Handles: Aggregate(Expand) and Aggregate(Filter(Expand))
 *
 * Example: count(DISTINCT post) over forum→CONTAINER_OF→post becomes
 *   SELECT e.from_node, count(DISTINCT e.to_node)
 *   FROM pdb_edges e WHERE e.from_node IN (...) GROUP BY e.from_node
 * ============================================================================ */

/* One result row carrying the same count in every aggregate slot (and
 * alias slot) -- the shape every count pushdown returns. */
static CypherResultSet *
count_result_row(CypherPlanAggregate *agg, CypherExecContext *ctx, int64 cnt)
{
    Datum count_datum = cypher_make_jsonb_int(cnt);
    CypherExecRow out_row;
    CypherResultSet *rs;
    int total_cols = agg->agg_count;
    int j;

    if (ctx->vars->count > total_cols)
        total_cols = ctx->vars->count;
    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    cypher_row_init(&out_row, total_cols);
    for (j = 0; j < agg->agg_count; j++)
    {
        int target_slot = agg->group_count + j;

        out_row.values[target_slot] = count_datum;
        out_row.nulls[target_slot] = false;
        if (agg->agg_items[j].alias)
        {
            int alias_slot = cypher_var_table_lookup(ctx->vars,
                                                     agg->agg_items[j].alias);

            if (alias_slot >= 0 && alias_slot < total_cols)
            {
                out_row.values[alias_slot] = count_datum;
                out_row.nulls[alias_slot] = false;
            }
        }
    }
    cypher_rs_add_row(rs, &out_row);
    return rs;
}

/* The aggregate list is exactly one count.  *distinct_out says whether
 * it is count(DISTINCT x); *arg_out names its argument ("*", or a var). */
static bool
agg_is_single_count(CypherPlanAggregate *agg, bool *distinct_out,
                    const char **arg_out)
{
    CypherAstNode *ast;
    CypherAstFuncCall *fc;

    if (agg->group_count != 0 || agg->agg_count != 1)
        return false;
    ast = agg->agg_items[0].expr ? agg->agg_items[0].expr->ast_expr : NULL;
    if (ast == NULL || ast->tag != CYP_AST_FUNC_CALL)
        return false;
    fc = (CypherAstFuncCall *) ast;
    if (pg_strcasecmp(fc->func_name, "count") != 0 || fc->args.count != 1 ||
        fc->args.items[0]->tag != CYP_AST_IDENT)
        return false;
    *distinct_out = fc->distinct;
    *arg_out = ((CypherAstIdent *) fc->args.items[0])->name;
    return true;
}

/* ============================================================================
 * count(DISTINCT dst) counted in the trail emitter.
 *
 * Without it, the Aggregate above a var-length expansion re-derives
 * every destination's identity from a row the emitter builds only to
 * carry it, once per path.  This tier
 * runs the expansion in distinct-destination mode: the emitter marks
 * destination ordinals, adds their node ids to the set handed to it
 * here, and returns no rows; when no destination filter needs the node
 * rows, it does not fetch them.  Rows the expansion still emits -- a
 * source served by an emission path that does not count natively --
 * are folded into the same set by their destination's identity, so
 * the count is exact whatever mix of paths served it.
 * ============================================================================ */
static CypherResultSet *
try_count_distinct_dst(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
    CypherPlanNode *n = agg->base.child;
    CypherPlanVarExpand *vexp;
    CypherResultSet *child_rs;
    HASHCTL dctl;
    HTAB   *set;
    bool    distinct;
    const char *arg;
    int64   cnt;
    int     k;

    if (!plexaridb_count_distinct_dst_in_emitter || n == NULL)
        return NULL;
    if (n->tag == CYP_PLAN_FILTER)
    {
        /* only the Filter that carries the emitter's decided quantifier
         * and nothing else: with no rows it has nothing to evaluate */
        CypherPlanFilter *f = (CypherPlanFilter *) n;
        CypherAstNode *pa = f->predicate ? f->predicate->ast_expr : NULL;

        n = f->base.child;
        if (n == NULL || n->tag != CYP_PLAN_VAR_EXPAND || f->limit_hint > 0)
            return NULL;
        vexp = (CypherPlanVarExpand *) n;
        if (vexp->edge_quant == 0 || vexp->edge_quant_expr == NULL ||
            pa != vexp->edge_quant_expr)
            return NULL;
    }
    else if (n->tag == CYP_PLAN_VAR_EXPAND)
        vexp = (CypherPlanVarExpand *) n;
    else
        return NULL;
    if (!agg_is_single_count(agg, &distinct, &arg) || !distinct ||
        vexp->dst_var == NULL || strcmp(arg, vexp->dst_var) != 0 ||
        vexp->dst_slot < 0)
        return NULL;
    if (vexp->limit_hint > 0 || vexp->target_node_id >= 0 ||
        vexp->same_src_dst || vexp->dedup_dst_global ||
        vexp->path_semantics != 0 || vexp->shortest_mode != 0 ||
        vexp->path_slot >= 0)
        return NULL;
    if (cypher_exec_scope_active(ctx))
        return NULL;

    memset(&dctl, 0, sizeof(dctl));
    dctl.keysize = sizeof(int64);
    dctl.entrysize = sizeof(int64);
    dctl.hcxt = CurrentMemoryContext;
    set = hash_create("count_distinct_dst", 1024, &dctl,
                      HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    ctx->count_dst_vexp = (void *) vexp;
    ctx->count_dst_set = set;
    child_rs = cypher_exec_plan(agg->base.child, ctx);
    ctx->count_dst_vexp = NULL;
    ctx->count_dst_set = NULL;

    /* fold any rows the expansion still emitted (the key is the
     * entity key: a node's id below 2^62) */
    if (child_rs != NULL)
    {
        for (k = 0; k < child_rs->row_count; k++)
        {
            Datum val;
            bool  is_null;
            int64 key;

            if ((k & 0xFFFF) == 0)
                CHECK_FOR_INTERRUPTS();
            eval_agg_value(agg, 0, &child_rs->rows[k], ctx, &val, &is_null);
            if (is_null)
                continue;
            /* the emitter's set holds node ids: a destination is a node */
            if (!distinct_entity_key(val, &key))
                ereport(ERROR,
                        (errcode(ERRCODE_INTERNAL_ERROR),
                         errmsg("count(DISTINCT) over the emitter's set met a value that is no node")));
            (void) hash_search(set, &key, HASH_ENTER, NULL);
        }
    }
    cnt = hash_get_num_entries(set);
    agg_hash_drop(set);
    pdb_log_agg_sql("count_distinct_dst", "(emitter ordinals, no rows)");
    return count_result_row(agg, ctx, cnt);
}

/* ============================================================================
 * Counts the store proves, without rows.
 *
 * (1) Frontier count: Aggregate(count(DISTINCT dst)) over a var-expand
 *     the level loop serves = the frontier size.
 * (2) Edge-type count: MATCH ()-[r:T]->() RETURN count(*) from the
 *     store's per-type edge count, directed and unconstrained (or with
 *     endpoint labels the store records as the type's only endpoint
 *     node type), when fused_csr_topology_eligible() says the store is
 *     current.
 * (3) Chained hop count: the Expand's input is executed (any plan),
 *     its source ids and multiplicities go into ONE pdb_csr_expand call,
 *     and the count is summed -- no destination row is built.
 * All three sit behind plexaridb.count_store_paths (off: the general
 * executor answers).
 * ============================================================================ */
/* Whether the AND tree e is one of the conjuncts of within (the same
 * node: a pushed predicate and the Filter that keeps it share it). */
static bool
conjunct_in(CypherAstNode *e, CypherAstNode *within)
{
    check_stack_depth();

    if (within == NULL)
        return false;
    if (e == within)
        return true;
    if (within->tag == CYP_AST_BINARY_OP &&
        ((CypherAstBinaryOp *) within)->op == CYP_OP_AND)
        return conjunct_in(e, ((CypherAstBinaryOp *) within)->left) ||
               conjunct_in(e, ((CypherAstBinaryOp *) within)->right);
    return false;
}

/* Whether every conjunct of e is a conjunct of within. */
static bool
conjuncts_within(CypherAstNode *e, CypherAstNode *within)
{
    check_stack_depth();

    if (e == NULL)
        return false;
    if (conjunct_in(e, within))
        return true;
    if (e->tag == CYP_AST_BINARY_OP &&
        ((CypherAstBinaryOp *) e)->op == CYP_OP_AND)
        return conjuncts_within(((CypherAstBinaryOp *) e)->left, within) &&
               conjuncts_within(((CypherAstBinaryOp *) e)->right, within);
    return false;
}

static CypherResultSet *
try_count_frontier_pushdown(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
    CypherPlanVarExpand *vexp;
    CypherResultSet *child_rs;
    bool  distinct;
    const char *arg;
    int64 cnt = 0;

    if (!plexaridb_count_store_paths || agg->base.child == NULL)
        return NULL;
    if (agg->base.child->tag == CYP_PLAN_FILTER &&
        plexaridb_count_frontier_record_filter)
    {
        /* A predicate over a caller's parameter is pushed into the
         * expansion AND kept in a Filter above it (the planner strips
         * only literals).  When every conjunct of that Filter is one the
         * expansion carries, the count below decides all of them, or
         * declines. */
        CypherPlanFilter *f = (CypherPlanFilter *) agg->base.child;
        CypherAstNode *pa = f->predicate ? f->predicate->ast_expr : NULL;
        CypherPlanNode *c = f->base.child;

        if (c == NULL || c->tag != CYP_PLAN_VAR_EXPAND || f->limit_hint > 0 ||
            pa == NULL ||
            !conjuncts_within(pa, ((CypherPlanVarExpand *) c)->dst_where_expr))
            return NULL;
        vexp = (CypherPlanVarExpand *) c;
    }
    else if (agg->base.child->tag == CYP_PLAN_VAR_EXPAND)
        vexp = (CypherPlanVarExpand *) agg->base.child;
    else
        return NULL;
    if (!agg_is_single_count(agg, &distinct, &arg) || !distinct ||
        vexp->dst_var == NULL || strcmp(arg, vexp->dst_var) != 0)
        return NULL;
    if (!vexp->dedup_dst_global || vexp->base.child == NULL)
        return NULL;
    /* Static gates first; the input runs only when the shape qualifies
     * (a decline after running it would still be correct, but the
     * general executor would then run the input a second time). */
    if (cypher_exec_scope_active(ctx) ||
        !pdb_ctx_default_graph(ctx) ||
        !fused_csr_edges_overlayable())
        return NULL;
    /* The gate checks the edges alone, not the node epoch, and admits
     * pending edge ops: the level walk aborts before reading the run of
     * a node the pending edge ops touch, and under a stale node epoch
     * it checks each label-filtered arrival against the view's touched
     * nodes and aborts on one, so the count is exact or declined. */
    child_rs = cypher_exec_plan(vexp->base.child, ctx);
    if (child_rs == NULL)
        return NULL;
    if (child_rs->row_count == 0)
        return count_result_row(agg, ctx, 0);
    if (!native_frontier_count(vexp, child_rs, ctx, &cnt))
        return NULL;            /* the general executor re-runs the input */
    pdb_log_agg_sql("count_frontier", "(level loop, no rows)");
    graph_store_record_count_store();
    return count_result_row(agg, ctx, cnt);
}

/* Whether every stored edge of the type has an endpoint of the label on
 * that side: the store records exactly one node type on that side of the
 * edge type, and it is the label's node type, which the store's build
 * verified clean (graph_store_node_label_elidable).  A NULL label is
 * always implied. */
static bool
count_endpoint_label_implied(const char *edge_type, bool dst_side,
                             const char *label)
{
    const char *names[4];
    int16 tid = 0;
    int   n;

    if (label == NULL)
        return true;
    if (!graph_store_node_label_elidable(label, &tid))
        return false;
    n = graph_store_edge_endpoint_type_names(edge_type, dst_side, names, 4);
    return (n == 1 && strcmp(names[0], label) == 0);
}

/* ============================================================================
 * Degree counts — a count grouped by the SOURCE of one typed hop is
 * the source's degree in that (type, direction): the length of a
 * typed run range on the store, not one row per edge.
 *
 *   Aggregate(group by src | src.prop | id(src); count(*)/count(src)/
 *             count(dst)/count(edge); count(DISTINCT dst))
 *     Expand(one type, any direction)
 *       ScanNodes(type-clean label, bare)   |   any executed input
 *
 * The source set is every store node of the label (shape a) or the
 * distinct sources of the executed input with multiplicity (shape b,
 * collected as the chained count collects them).  Per source: entries
 * in the typed range, minus half the self-loop entries for BOTH (an
 * undirected self-loop is two entries and one match); a destination
 * label is honoured through the endpoint proof or a per-neighbour type
 * check; count(DISTINCT dst) counts distinct neighbour ids in the
 * range, and under a property key it serves only from shape a with no
 * plain count beside it.  A node key emits one row per source (top-k
 * by count first when the aggregate carries sort/limit hints —
 * boundary ties included, the Sort above finishes); a property key
 * groups through degree_prop_group_serve (the label's hot column, or
 * a batched fetch of the key values) under the canonical key
 * serialization, so the key keeps its value identity and NULL
 * semantics.  Exactness under pending writes: a source whose run the
 * pending edge ops touch declines the tier, shape a also declines
 * under any touched node, and a node written since the build without
 * pending edges has no edges and contributes no group either way.
 * ============================================================================ */
/*
 * Relationship uniqueness for a count that adds per-source degrees.  A
 * MATCH binds each relationship once, so the hop counted by degree must
 * not reuse a relationship an earlier hop of the same clause bound in the
 * input row: per row, every such relationship the hop's degree counts
 * again is subtracted (count_reuse_of_row).  count_reuse_slots collects
 * the relationship slots to read -- the hops of the clause below
 * (clause_hops_below: through Filters and either side of a
 * CartesianProduct) whose types could be the hop's -- and answers false
 * when one of them keeps no relationship the row can be read for (a walk
 * of the clause, a hop without a slot, more than cap hops): the tier
 * declines.
 */
static bool
count_types_overlap(char **a, int na, char **b, int nb)
{
    int         i, j;

    if (na == 0 || nb == 0)
        return true;
    for (i = 0; i < na; i++)
        for (j = 0; j < nb; j++)
            if (a[i] != NULL && b[j] != NULL && strcmp(a[i], b[j]) == 0)
                return true;
    return false;
}

static bool
count_reuse_slots(const CypherPlanExpand *exp, int *slots, int *n, int cap)
{
    CypherPlanNode *hops[64];
    int         nh = clause_hops_below(exp->base.child, exp->pattern_seq,
                                       hops, 64);
    int         h;

    *n = 0;
    if (nh > 64)
        return false;
    for (h = 0; h < nh; h++)
    {
        if (hops[h]->tag == CYP_PLAN_EXPAND)
        {
            CypherPlanExpand *e = (CypherPlanExpand *) hops[h];

            if (!count_types_overlap(e->edge_types, e->edge_type_count,
                                     exp->edge_types, exp->edge_type_count))
                continue;
            if (e->edge_slot < 0 || *n >= cap)
                return false;
            slots[(*n)++] = e->edge_slot;
            continue;
        }
        {
            CypherPlanVarExpand *v = (CypherPlanVarExpand *) hops[h];

            if (count_types_overlap(v->edge_types, v->edge_type_count,
                                    exp->edge_types, exp->edge_type_count))
                return false;
        }
    }
    return true;
}

/* The ids of one input row's relationships (count_reuse_slots), which a
 * tier joining the hop's edges excludes from it; false when one cannot be
 * read from the row. */
static bool
count_row_reuse_ids(const CypherExecRow *row, const int *slots, int n,
                    int64 *ids)
{
    int         k;

    for (k = 0; k < n; k++)
        if (slots[k] >= row->slot_count || row->nulls[slots[k]] ||
            DatumGetPointer(row->values[slots[k]]) == NULL ||
            !cypher_jsonb_get_field_int64(row->values[slots[k]],
                                          PDB_KEY_SYS_ID, &ids[k]))
            return false;
    return true;
}

/*
 * How many relationships of one input row (count_reuse_slots) the hop's
 * degree from src_id counts again: of the hop's type, leaving the source
 * the hop's way (want_dir 0 out, 1 in, -1 either -- an undirected
 * self-loop once, as degree_of_run counts it) and, under dst_check,
 * ending at a node of type dst_tid.  -1 when a relationship cannot be
 * read from the row.
 */
static int64
count_reuse_of_row(const CypherExecRow *row, const int *slots, int n,
                   int64 src_id, const char *type, int8 want_dir,
                   bool dst_check, int16 dst_tid, const int16 *ntypes)
{
    int64       reuse = 0;
    int         k;

    for (k = 0; k < n; k++)
    {
        Datum       e;
        JsonbValue  key;
        JsonbValue *tv;
        int64       s, t, far;

        if (slots[k] >= row->slot_count || row->nulls[slots[k]] ||
            DatumGetPointer(row->values[slots[k]]) == NULL)
            return -1;
        e = row->values[slots[k]];
        if (!cypher_jsonb_get_field_int64(e, PDB_KEY_SYS_START, &s) ||
            !cypher_jsonb_get_field_int64(e, PDB_KEY_SYS_END, &t))
            return -1;
        key.type = jbvString;
        key.val.string.val = PDB_KEY_SYS_TYPE;
        key.val.string.len = (int) strlen(PDB_KEY_SYS_TYPE);
        tv = findJsonbValueFromContainer(&DatumGetJsonbP(e)->root,
                                         JB_FOBJECT, &key);
        if (tv == NULL || tv->type != jbvString)
            return -1;
        if (tv->val.string.len != (int) strlen(type) ||
            memcmp(tv->val.string.val, type, tv->val.string.len) != 0)
            continue;
        if (want_dir == 0)
        {
            if (s != src_id)
                continue;
            far = t;
        }
        else if (want_dir == 1)
        {
            if (t != src_id)
                continue;
            far = s;
        }
        else if (s == src_id)
            far = t;
        else if (t == src_id)
            far = s;
        else
            continue;
        if (dst_check)
        {
            int32       fi = graph_store_node_index(far);

            if (fi < 0 || ntypes == NULL || ntypes[fi] != dst_tid)
                continue;
        }
        reuse++;
    }
    return reuse;
}

typedef struct DegPair
{
    int64 id;       /* source node id (hash key for shape b) */
    int64 mult;     /* input multiplicity (1 for shape a) */
    int64 deg;      /* per-source count of matched entries */
    int64 ddeg;     /* distinct destinations (when requested) */
    Datum row_jb;   /* shape b node key: the input row's src datum */
    int32 nidx;     /* the source's node index, carried from
                     * the walk (-1 = unresolved) so the hot-column
                     * arm of degree_prop_group_serve never
                     * re-derives it by id bsearch */
} DegPair;

/* The canonical form of a value inside a container: equal values (by
 * Cypher's equivalence: 9 and 9.0 one, '9' another) serialize alike at
 * any depth.  Numbers are trimmed of trailing zeros, strings and map
 * keys are length-prefixed (no content can mimic a delimiter), map keys
 * come in jsonb's own order, and a nested node or relationship keys by
 * identity as at the top. */
static void agg_canon_container(StringInfo out, JsonbContainer *c);

static void
agg_canon_value(StringInfo out, JsonbValue *v)
{
    switch (v->type)
    {
        case jbvNull:
            appendStringInfoChar(out, 'Z');
            break;
        case jbvBool:
            appendStringInfoString(out, v->val.boolean ? "Bt" : "Bf");
            break;
        case jbvNumeric:
        {
            Datum trimmed = DirectFunctionCall1(numeric_trim_scale,
                                NumericGetDatum(v->val.numeric));
            char *num = DatumGetCString(DirectFunctionCall1(numeric_out,
                                                            trimmed));

            appendStringInfo(out, "N%s;", num);
            pfree(num);
            break;
        }
        case jbvString:
            appendStringInfo(out, "S%d:", v->val.string.len);
            appendBinaryStringInfo(out, v->val.string.val, v->val.string.len);
            break;
        case jbvBinary:
            agg_canon_container(out, v->val.binary.data);
            break;
        default:
            appendStringInfoChar(out, '?');
            break;
    }
}

/*
 * A node or relationship inside a container: its identity, as at the top
 * level; false for any other object.  It is kept out of line so that its
 * locals do not enlarge the stack frame of agg_canon_container, which
 * recurses once per level of a nested value.
 */
pg_noinline static bool
agg_canon_entity(StringInfo out, JsonbContainer *c)
{
    JsonbValue  k;
    JsonbValue *idv;

    k.type = jbvString;
    k.val.string.val = PDB_KEY_SYS_ID;
    k.val.string.len = (int) strlen(PDB_KEY_SYS_ID);
    idv = findJsonbValueFromContainer(c, JB_FOBJECT, &k);
    if (idv != NULL && idv->type == jbvNumeric)
    {
        char *num = DatumGetCString(DirectFunctionCall1(numeric_out,
                            NumericGetDatum(idv->val.numeric)));
        char *end;
        long long eid = strtoll(num, &end, 10);

        if (*num != '\0' && *end == '\0')
        {
            JsonbValue t;

            t.type = jbvString;
            t.val.string.val = PDB_KEY_SYS_TYPE;
            t.val.string.len = (int) strlen(PDB_KEY_SYS_TYPE);
            appendStringInfo(out, "%s%lld",
                             findJsonbValueFromContainer(c, JB_FOBJECT, &t)
                             ? "#E:" : "#N:", eid);
            pfree(num);
            return true;
        }
        pfree(num);
    }
    return false;
}

static void
agg_canon_container(StringInfo out, JsonbContainer *c)
{
    JsonbIterator     *it;
    JsonbValue         v;
    JsonbIteratorToken tok;

    check_stack_depth();

    if (JsonContainerIsObject(c) && agg_canon_entity(out, c))
        return;

    it = JsonbIteratorInit(c);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        switch (tok)
        {
            case WJB_BEGIN_ARRAY:
                if (!v.val.array.rawScalar)
                    appendStringInfoChar(out, '[');
                break;
            case WJB_END_ARRAY:
                if (!JsonContainerIsScalar(c))
                    appendStringInfoChar(out, ']');
                break;
            case WJB_BEGIN_OBJECT:
                appendStringInfoChar(out, '{');
                break;
            case WJB_END_OBJECT:
                appendStringInfoChar(out, '}');
                break;
            case WJB_KEY:
                appendStringInfo(out, "K%d:", v.val.string.len);
                appendBinaryStringInfo(out, v.val.string.val,
                                       v.val.string.len);
                break;
            case WJB_VALUE:
            case WJB_ELEM:
                agg_canon_value(out, &v);
                appendStringInfoChar(out, ',');
                break;
            default:
                break;
        }
    }
}

/* Canonical group-key serialization -- shared by the generic
 * exec_aggregate hash and the degree tier's property grouping so the
 * two paths cannot drift: the serialization IS the grouping semantics,
 * so it keys by value identity, never display text (the string "1"
 * and the number 1 stay apart; 1 and 1.0 merge).  Appends
 * type-prefixed, value-canonical text ("S:" strings, "B:" booleans,
 * "N:" trim_scale numerics, "J:" containers); appends NOTHING for
 * SQL-null or json-null (Cypher's p.k is null for both: one group). */
static void
agg_group_key_append(StringInfo key_str, Datum gv)
{
    Jsonb *jb;
    JsonbValue sv;
    bool handled = false;

    if (DatumGetPointer(gv) == NULL)
        return;
    jb = DatumGetJsonbP(gv);
    if (JsonContainerIsScalar(&jb->root))
    {
        JsonbIterator *it = JsonbIteratorInit(&jb->root);
        JsonbIteratorToken tok;

        while ((tok = JsonbIteratorNext(&it, &sv, true)) != WJB_DONE)
        {
            if (tok != WJB_VALUE && tok != WJB_ELEM)
                continue;
            if (sv.type == jbvNull)
                handled = true;         /* keys as missing: nothing */
            else if (sv.type == jbvString)
            {
                appendStringInfoString(key_str, "S:");
                appendBinaryStringInfo(key_str, sv.val.string.val,
                                       sv.val.string.len);
                handled = true;
            }
            else if (sv.type == jbvBool)
            {
                appendStringInfoString(key_str,
                                       sv.val.boolean ? "B:t" : "B:f");
                handled = true;
            }
            else if (sv.type == jbvNumeric)
            {
                Datum trimmed = DirectFunctionCall1(numeric_trim_scale,
                                    NumericGetDatum(sv.val.numeric));
                char *num = DatumGetCString(
                    DirectFunctionCall1(numeric_out, trimmed));

                appendStringInfoString(key_str, "N:");
                appendStringInfoString(key_str, num);
                pfree(num);
                handled = true;
            }
            if (handled)
                break;
        }
    }
    if (!handled && JB_ROOT_IS_OBJECT(jb))
    {
        int64 eid;

        /* A node or relationship groups by identity (id plus kind, the
         * same rule DISTINCT applies): two representations of one
         * entity are one group, and the key costs no serialization of
         * the value -- grouping many rows by a node (RETURN tag,
         * count(*)) would otherwise pay a full jsonb_out per row.  The
         * prefix is disjoint from the scalar ones. */
        if (cypher_jsonb_get_field_int64(gv, PDB_KEY_SYS_ID, &eid))
        {
            bool is_edge =
                DatumGetPointer(cypher_jsonb_get_field(gv, PDB_KEY_SYS_TYPE))
                != NULL;

            appendStringInfo(key_str, "%s%lld", is_edge ? "#E:" : "#N:",
                             (long long) eid);
            handled = true;
        }
    }
    if (!handled)
    {
        appendStringInfoString(key_str, "J:");
        agg_canon_container(key_str, &jb->root);
    }
}

/* The canonical value key for code outside this file: DISTINCT and the
 * row-set operators key a non-entity value exactly as grouping does. */
void
cypher_value_canonical_key(StringInfo key_str, Datum v)
{
    agg_group_key_append(key_str, v);
}

/* One grouped-output row for the degree tier's property arm. */
static void
degree_prop_emit_row(CypherResultSet *rs, CypherPlanAggregate *agg,
                     CypherExecContext *ctx, int slot_count, int kslot,
                     Datum key_jb, int64 cnt)
{
    CypherExecRow out_row;
    int j;

    cypher_row_init(&out_row, slot_count);
    out_row.values[0] = key_jb;
    out_row.nulls[0] = false;
    if (kslot >= 0 && kslot < slot_count)
    {
        out_row.values[kslot] = key_jb;
        out_row.nulls[kslot] = false;
    }
    for (j = 0; j < agg->agg_count; j++)
    {
        int target_slot = agg->group_count + j;

        out_row.values[target_slot] = cypher_make_jsonb_int(cnt);
        out_row.nulls[target_slot] = false;
        if (agg->agg_items[j].alias)
        {
            int as = cypher_var_table_lookup(ctx->vars,
                                             agg->agg_items[j].alias);

            if (as >= 0 && as < slot_count)
            {
                out_row.values[as] = out_row.values[target_slot];
                out_row.nulls[as] = false;
            }
        }
    }
    cypher_rs_add_row(rs, &out_row);
}

/* One merged group for the ordered property-arm emission.  The
 * key never needs jsonb until it is EMITTED: integer groups carry the
 * raw value, jb groups their canonical serialization (whose bytes are
 * order-preserving within a rank: "S:" strings by memcmp, "B:f" <
 * "B:t"), and the null group is its own rank-90 bucket -- matching
 * cypher_jsonb_compare (string 20 < bool 30 < number 40 < null 90;
 * containers decline the ordered path). */
typedef struct DegOrdGroup
{
    bool  is_null;
    bool  is_int;
    int8  rank;
    int64 ival;
    const char *ktxt;
    Datum key_jb;
    int64 sum;
} DegOrdGroup;

static CypherPlanAggregate *deg_ord_agg = NULL;

static int
deg_ord_cmp(const void *pa, const void *pb)
{
    const DegOrdGroup *a = (const DegOrdGroup *) pa;
    const DegOrdGroup *b = (const DegOrdGroup *) pb;
    int j;

    for (j = 0; j < deg_ord_agg->sort_hint_count; j++)
    {
        CypherSortSpec *spec = &deg_ord_agg->sort_hints[j];
        int c = 0;

        if (spec->slot_index >= deg_ord_agg->group_count)
        {
            c = (a->sum < b->sum) ? -1 : (a->sum > b->sum) ? 1 : 0;
        }
        else
        {
            int8 ra = a->is_null ? 90 : a->is_int ? 40 : a->rank;
            int8 rb = b->is_null ? 90 : b->is_int ? 40 : b->rank;

            if (ra != rb)
                c = (ra < rb) ? -1 : 1;
            else if (a->is_null)
                c = 0;
            else if (a->is_int)
                c = (a->ival < b->ival) ? -1
                  : (a->ival > b->ival) ? 1 : 0;
            else
                c = strcmp(a->ktxt, b->ktxt);
        }
        if (c != 0)
            return spec->ascending ? c : -c;
    }
    return 0;
}

/* Bounded worst-first selection under deg_ord_cmp — keeps the best K
 * of a stream in sorted order, so a small LIMIT over a label's groups
 * costs one compare per rejected candidate instead of materializing
 * and sorting every group to emit a handful.  deg_ord_agg must be
 * set. */
#define DEG_TOPK_MAX 1024

static void
deg_topk_insert(DegOrdGroup *best, int *bn, int K, const DegOrdGroup *cand)
{
    int lo, hi;

    if (*bn == K && deg_ord_cmp(&best[*bn - 1], cand) <= 0)
        return;                     /* not better than the current worst */
    lo = 0;
    hi = *bn;
    while (lo < hi)
    {
        int mid = (lo + hi) / 2;

        if (deg_ord_cmp(&best[mid], cand) <= 0)
            lo = mid + 1;
        else
            hi = mid;
    }
    if (*bn < K)
        (*bn)++;
    if (*bn - lo - 1 > 0)
        memmove(&best[lo + 1], &best[lo],
                (size_t) (*bn - lo - 1) * sizeof(DegOrdGroup));
    best[lo] = *cand;
}

/* qsort comparator state for the node-key top-k (backend-local) */
static bool deg_sort_distinct = false;
static bool deg_sort_asc = false;

static int
deg_pair_cmp(const void *pa, const void *pb)
{
    const DegPair *a = (const DegPair *) pa;
    const DegPair *b = (const DegPair *) pb;
    int64 va = deg_sort_distinct ? a->ddeg : a->deg * a->mult;
    int64 vb = deg_sort_distinct ? b->ddeg : b->deg * b->mult;

    if (va != vb)
        return deg_sort_asc ? (va < vb ? -1 : 1) : (va > vb ? -1 : 1);
    return (a->id < b->id) ? -1 : (a->id > b->id) ? 1 : 0;
}

/* Bounded worst-first selection under deg_pair_cmp — deg_topk_insert's
 * selector cut for DegPair.  Keeps the best K of a stream sorted; most
 * candidates reject on one compare. */
static void
deg_pair_topk_insert(DegPair *best, int *bn, int K, const DegPair *cand)
{
    int lo, hi;

    if (*bn == K && deg_pair_cmp(&best[*bn - 1], cand) <= 0)
        return;
    lo = 0;
    hi = *bn;
    while (lo < hi)
    {
        int mid = (lo + hi) / 2;

        if (deg_pair_cmp(&best[mid], cand) <= 0)
            lo = mid + 1;
        else
            hi = mid;
    }
    if (*bn < K)
        (*bn)++;
    if (*bn - lo - 1 > 0)
        memmove(&best[lo + 1], &best[lo],
                (size_t) (*bn - lo - 1) * sizeof(DegPair));
    best[lo] = *cand;
}

/* Counting fast paths ("tallies") after node writes.  A tally walks the
 * base's runs and reads node types and columns by CSR index; the base is
 * exact for every node that is not touched.  When nodes have been
 * written since the base was built (a stale node epoch), a tier's gate
 * loads the touched nodes, and too many decline the tier.  Every node
 * whose type, implied label or column the tally reads -- and every
 * neighbor a degree counts -- is checked against them, and a touched one
 * sets the flag the tier consults before it serves, so the general
 * executor answers instead.  The set is per backend and reloaded by each
 * tier's gate. */
static int32 *agg_touched_idx = NULL;
static int32  agg_touched_n = 0;
static bool   agg_touched_hit = false;
/* The edge-touched set (both ends of every pending edge op): a tally
 * that reads such a node's run sets the same flag. */
static int32 *agg_etouched_idx = NULL;
static int32  agg_etouched_n = 0;

static bool
agg_touched_begin(void)
{
    int32 *idx = NULL;
    int32  n = 0;

    agg_touched_hit = false;
    if (agg_touched_idx)
        pfree(agg_touched_idx);      /* TopMemoryContext: valid across queries */
    agg_touched_idx = NULL;
    agg_touched_n = 0;
    if (agg_etouched_idx)
        pfree(agg_etouched_idx);
    agg_etouched_idx = NULL;
    agg_etouched_n = 0;
    /* The edge-touched set, when the delta holds edge ops */
    if (graph_store_delta_edge_count() != 0)
    {
        if (!native_etouched_load(&idx, &n))
            return false;       /* too many nodes with pending edge ops, or
                                 * an edge-property version pending: the
                                 * counters show the decline (a log line
                                 * here would put the delta's state into
                                 * a test's expected output) */
        if (n > 0)
        {
            agg_etouched_idx = MemoryContextAlloc(TopMemoryContext,
                                                  (size_t) n * sizeof(int32));
            memcpy(agg_etouched_idx, idx, (size_t) n * sizeof(int32));
            agg_etouched_n = n;
        }
        if (idx)
            pfree(idx);
        idx = NULL;
        n = 0;
    }
    if (graph_store_node_epoch_fresh())
        return true;
    if (!native_touched_load(&idx, &n))
        return false;           /* too many touched nodes */
    if (n > 0)
    {
        /* The set outlives the query context the loader used (a tier's
         * gate runs before its child, whose execution may reset that
         * context); keep the copy where the next gate can free it. */
        agg_touched_idx = MemoryContextAlloc(TopMemoryContext,
                                             (size_t) n * sizeof(int32));
        memcpy(agg_touched_idx, idx, (size_t) n * sizeof(int32));
        agg_touched_n = n;
    }
    if (idx)
        pfree(idx);
    return true;
}

/* A tally is about to read this node's run -- if the view's edge ops
 * touch it, the run is not its adjacency and the tier declines. */
static inline void
agg_run_of_idx(int32 idx)
{
    if (agg_etouched_n > 0 && idx >= 0 &&
        native_arr_touched(agg_etouched_idx, agg_etouched_n, idx))
        agg_touched_hit = true;
}

static inline void
agg_run_of_id(int64 id)
{
    int32 idx;

    if (graph_store_delta_edge_count() == 0)
        return;
    idx = graph_store_node_index(id);
    if (idx >= 0)
        agg_run_of_idx(idx);
    else if (graph_store_edge_touched(id, -1))
        agg_touched_hit = true;     /* written since the build, with
                                     * pending edges of its own -- no run
                                     * to read, and "no run" is not "no
                                     * edges" */
}

static inline void
agg_touched_arrival(int32 idx)
{
    if (agg_touched_n > 0 && idx >= 0 &&
        native_arr_touched(agg_touched_idx, agg_touched_n, idx))
        agg_touched_hit = true;
}

/* One direction's matched-entry count within a run, and (optionally)
 * a cursor over its matched neighbour INDICES in run order.  A typed-
 * run store keeps each (type, dir) sub-run sorted by neighbour index,
 * which is what makes the distinct merge below a two-pointer walk. */
static int32
degree_dir_entries(int16 *types, int8 *dirs, int64 base, int32 cnt,
                   int16 type_id, int8 dir, bool dst_check, int16 dst_tid,
                   const int32 *nbr_idx_base, const int16 *ntypes,
                   int32 *match_idx /* may be NULL */, int32 *match_n)
{
    int32 lo = 0, hi = cnt;
    int32 k, n = 0;
    bool  band_proved = false;
    /* A set left by an earlier query is inert once the store is
     * rebuilt; only a stale node epoch makes the base's types suspect. */
    bool  touched_live = (agg_touched_n > 0 &&
                          !graph_store_node_epoch_fresh());

    /* The any-type wildcard (type_id < 0, an untyped hop) must NOT
     * consult the range: a bsearch for type -1 returns a valid EMPTY
     * range (nothing is typed -1), not a failure -- the defaults scan
     * the whole run. */
    if (type_id >= 0)
    {
        bool typed = graph_store_typed_run_range(base, cnt, type_id, dir,
                                                 &lo, &hi);

        /* On a store whose runs are sorted by neighbor type, a labeled
         * degree is the neighbor-type sub-band -- its LENGTH when no
         * cursor is wanted, and a band-bounded iteration otherwise
         * (membership IS the label check; the type/dir check below
         * stays).  Any miss falls back to the per-entry check. */
        if (typed && dst_check && dst_tid > 0)
        {
            int32 lo2, hi2;

            if (graph_store_typed_ntype_range(base, lo, hi, dst_tid,
                                              &lo2, &hi2))
            {
                /* Under a touched set the band's length is
                 * not proof (a member may be relabelled): iterate. */
                if (match_idx == NULL && !touched_live)
                {
                    if (match_n)
                        *match_n = hi2 - lo2;
                    return hi2 - lo2;
                }
                lo = lo2;
                hi = hi2;
                band_proved = true;
            }
        }
    }
    for (k = lo; k < hi; k++)
    {
        /* A second check: the range is authoritative on a typed-run
         * store; the per-entry checks keep a store without typed runs
         * correct.  type_id < 0 is
         * the any-type wildcard (the range call is skipped above and
         * the defaults scan the whole run). */
        if ((type_id >= 0 && types[k] != type_id) || dirs[k] != dir)
            continue;
        /* A touched neighbor's type (and the label an edge type
         * implies for it) is not the base's -- the tally declines */
        if (touched_live)
        {
            if (nbr_idx_base == NULL)
                agg_touched_hit = true;
            else
                agg_touched_arrival(nbr_idx_base[base + k]);
        }
        if (dst_check && !band_proved)
        {
            int32 ni = nbr_idx_base[base + k];

            if (ni < 0 || ntypes[ni] != dst_tid)
                continue;
        }
        if (match_idx)
            match_idx[n] = nbr_idx_base[base + k];
        n++;
    }
    if (match_n)
        *match_n = n;
    return n;
}

/* The typed-range walk for one source run.  Returns false when the
 * store cannot prove the count (missing type/dir/index arrays, or an
 * unsorted store asked for DISTINCT).  Exported: the COUNT{}/EXISTS{}
 * degree tier shares these exact semantics. */
bool
degree_of_run(int64 *nbrs, int16 *types, int8 *dirs, int64 base,
              int32 cnt, int16 type_id, int8 want_dir, int32 self_idx,
              bool need_distinct, bool dst_check, int16 dst_tid,
              const int32 *nbr_idx_base, const int16 *ntypes,
              int64 *deg_out, int64 *ddeg_out)
{
    int64 deg = 0, ddeg = 0;

    (void) nbrs;
    *deg_out = 0;
    *ddeg_out = 0;
    if (cnt <= 0)
        return true;
    if (types == NULL || dirs == NULL)
        return false;
    if ((dst_check || need_distinct) &&
        (nbr_idx_base == NULL || ntypes == NULL))
        return false;
    /* DISTINCT leans on the per-(type,dir) neighbour-index sort. */
    if (need_distinct && !graph_store_typed_runs_flag())
        return false;
    /* The sort is per (type, dir): a wildcard type cannot merge
     * distinct across sub-runs. */
    if (need_distinct && type_id < 0)
        return false;

    if (want_dir >= 0)
    {
        deg = degree_dir_entries(types, dirs, base, cnt, type_id,
                                 want_dir, dst_check, dst_tid,
                                 nbr_idx_base, ntypes, NULL, NULL);
        if (need_distinct)
        {
            /* One sorted list: distinct = drops of adjacent repeats
             * (multi-edges to the same neighbour sit together). */
            int32 *mi = palloc(sizeof(int32) * cnt);
            int32  n = 0, k;

            degree_dir_entries(types, dirs, base, cnt, type_id,
                               want_dir, dst_check, dst_tid,
                               nbr_idx_base, ntypes, mi, &n);
            for (k = 0; k < n; k++)
                if (k == 0 || mi[k] != mi[k - 1])
                    ddeg++;
            pfree(mi);
        }
    }
    else
    {
        /* BOTH: an undirected pattern matches each edge once, and every
         * edge is exactly one entry in this run (out at its source, in
         * at its destination) EXCEPT a self-loop, which is both.  So
         * count out + in and subtract the self-loop double-count; for
         * DISTINCT, merge the two sorted index lists (a reciprocal pair
         * puts the same neighbour in both directions). */
        int32 *mo = palloc(sizeof(int32) * cnt);
        int32 *mi = palloc(sizeof(int32) * cnt);
        int32  no = 0, ni = 0, a = 0, b = 0;
        int64  self_entries = 0;
        int32  k;

        degree_dir_entries(types, dirs, base, cnt, type_id, 0,
                           dst_check, dst_tid, nbr_idx_base, ntypes,
                           mo, &no);
        degree_dir_entries(types, dirs, base, cnt, type_id, 1,
                           dst_check, dst_tid, nbr_idx_base, ntypes,
                           mi, &ni);
        for (k = 0; k < no; k++)
            if (mo[k] == self_idx)
                self_entries++;
        for (k = 0; k < ni; k++)
            if (mi[k] == self_idx)
                self_entries++;
        deg = (int64) no + ni - self_entries / 2;
        if (need_distinct)
        {
            /* The merge must follow the order the store WROTE.  A store
             * with neighbor-type runs sorts each (type, dir) sub-run
             * by (neighbor type, neighbor index); comparing indices
             * alone lets equal neighbors from the two directions slip
             * past each other (a reciprocal pair beside a second
             * neighbor type would count 3 for 2).  Keyed on the FILE
             * flag, never the reader GUC -- the order is in the data.
             * The ntype key mirrors the build's: unplaceable entries
             * (idx < 0) compare as type 0. */
            bool  nt_ord = graph_store_ntype_runs_flag();
            int32 nn = nt_ord ? (int32) graph_store_node_count() : 0;
            int32 last = -1;

            while (a < no || b < ni)
            {
                int32 v;
                bool  take_a;

                if (a >= no)
                    take_a = false;
                else if (b >= ni)
                    take_a = true;
                else if (nt_ord)
                {
                    int16 ta = (mo[a] >= 0 && mo[a] < nn)
                                   ? ntypes[mo[a]] : 0;
                    int16 tb = (mi[b] >= 0 && mi[b] < nn)
                                   ? ntypes[mi[b]] : 0;

                    take_a = (ta != tb) ? (ta < tb) : (mo[a] <= mi[b]);
                }
                else
                    take_a = (mo[a] <= mi[b]);
                v = take_a ? mo[a++] : mi[b++];
                if (v != last)
                {
                    ddeg++;
                    last = v;
                }
            }
        }
        pfree(mo);
        pfree(mi);
    }

    *deg_out = deg;
    *ddeg_out = ddeg;
    return true;
}

/* The property-key grouping the degree tier and the grouped-meet tier
 * share.  Takes per-node degree pairs and does everything after the
 * walk: grouping by the label's hot column (fetch_tid >= 0 selects the
 * column; "the hot-column arm" below), or a batched or label-scan fetch
 * of the key values ("the fetch arm"; fetch_label enables the
 * label-scan form past 65536 ids), the canonical-key filter, and
 * ordered or unordered emission honoring sort hints.  Frees pairs.
 * Returns rs, or NULL on an SPI failure or a late decline; the caller
 * then declines to the general executor. */
static CypherResultSet *
degree_prop_group_serve(CypherResultSet *rs, CypherPlanAggregate *agg,
                        CypherExecContext *ctx, DegPair *pairs, int npairs,
                        const char *key_prop, const char *fetch_label,
                        int16 fetch_tid, const char *filter_canon,
                        bool filter_keep_equal, bool shared_key_unsound)
{
    int i, j;

        typedef struct IntGroup { int64 val; int64 sum; } IntGroup;
        typedef struct JbGroup
        {
            AggKey key;         /* canonical, NUL-terminated */
            Datum key_jb;
            int64 sum;
            int8  rank;         /* 20 strings, 30 bools (containers
                                 * decline the ordered emission) */
            int8  nz;           /* nonzero contributors (capped
                                 * at 2 -- 2 = the sum is unsound) */
        } JbGroup;
        typedef struct DegById { int64 id; int64 d; } DegById;
        bool have_container = false;
        bool shared_key_seen = false;
        int  null_nz = 0;       /* nonzero null-group sources */

        int slot_count = agg->group_count + agg->agg_count;
        int kslot = -1;
        HTAB *ig = NULL;
        HTAB *jg;
        MemoryContext jg_cxt;
        HASHCTL hctl2;
        int64 *fetch_ids;
        int64 *fetch_degs;
        int    nfetch = 0;
        int64  null_sum = 0;
        bool   have_null_group = false;

        if (ctx->vars->count > slot_count)
            slot_count = ctx->vars->count;
        if (agg->group_keys[0].alias)
            kslot = cypher_var_table_lookup(ctx->vars,
                                            agg->group_keys[0].alias);

        fetch_ids = palloc(sizeof(int64) * npairs);
        fetch_degs = palloc(sizeof(int64) * npairs);

        /* The hot-column arm.  A distinct sum needs per-SOURCE
         * contribution tracking in ONE hash -- a key split between the
         * int groups and the canonical groups could hide a shared key --
         * so the unsound-on-share mode takes the fetch arm whole. */
        if (!shared_key_unsound &&
            fetch_tid >= 0 && fused_csr_edges_overlayable() &&
            native_hot_epoch_fresh())
        {
            int hslot = graph_store_hot_prop_lookup(key_prop, fetch_tid);
            PdbHotCol hcolv = {0};
            bool hcol = (hslot >= 0) &&
                graph_store_hot_prop_col(hslot, &hcolv);

            if (hcol)
            {
                /* Uniqueness-proved no-hash top-k.  A proven-
                 * unique key column makes every pair its own group
                 * (pair ids are distinct by construction in all three
                 * producers), so an ordered limited emission is one
                 * bounded selection pass — no group hash, no full
                 * sort.  A sentinel value (missing/string under the
                 * int column) falls back to the grouping below with
                 * the pairs unchanged; filtered emissions and the
                 * shared-key-unsound mode never enter (the hot-column
                 * arm's gate above already excludes the latter). */
                if (filter_canon == NULL &&
                    graph_store_hot_prop_unique(hslot) &&
                    agg->limit_hint > 0 &&
                    agg->limit_hint <= DEG_TOPK_MAX &&
                    agg->sort_hint_count > 0)
                {
                    bool reps = true;
                    int  sj;

                    for (sj = 0; sj < agg->sort_hint_count; sj++)
                        if (agg->sort_hints[sj].slot_index < 0 ||
                            agg->sort_hints[sj].slot_index >=
                                agg->group_count + agg->agg_count)
                            reps = false;
                    if (reps)
                    {
                        int K = agg->limit_hint;
                        DegOrdGroup *best =
                            palloc(sizeof(DegOrdGroup) * K);
                        int  bn = 0;
                        bool aborted = false;

                        deg_ord_agg = agg;
                        for (i = 0; i < npairs; i++)
                        {
                            int32 unidx = pairs[i].nidx;
                            DegOrdGroup cand;

                            if ((i & 0xFFFF) == 0)
                                CHECK_FOR_INTERRUPTS();
                            if (unidx < 0 ||
                                pdb_hotcol_at(&hcolv, unidx) ==
                                    PDB_HOT_PROP_SENTINEL)
                            {
                                aborted = true;
                                break;
                            }
                            cand.is_null = false;
                            cand.is_int = true;
                            cand.rank = 40;
                            cand.ival = pdb_hotcol_at(&hcolv, unidx);
                            cand.ktxt = NULL;
                            cand.key_jb = (Datum) 0;
                            cand.sum = pairs[i].deg * pairs[i].mult;
                            deg_topk_insert(best, &bn, K, &cand);
                        }
                        deg_ord_agg = NULL;
                        if (!aborted)
                        {
                            if (agg_touched_hit) return NULL;
                            graph_store_record_count_store();
                            for (i = 0; i < bn; i++)
                                degree_prop_emit_row(rs, agg, ctx,
                                    slot_count, kslot,
                                    cypher_make_jsonb_int(best[i].ival),
                                    best[i].sum);
                            rs->pre_sorted = true;
                            pfree(best);
                            pfree(pairs);
                            pfree(fetch_ids);
                            pfree(fetch_degs);
                            return rs;
                        }
                        pfree(best);
                    }
                }

                memset(&hctl2, 0, sizeof(hctl2));
                hctl2.keysize = sizeof(int64);
                hctl2.entrysize = sizeof(IntGroup);
                hctl2.hcxt = CurrentMemoryContext;
                ig = hash_create("degree_prop_int_groups", 4096, &hctl2,
                                 HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < npairs; i++)
                {
                    int32 nidx = pairs[i].nidx;    /* carried from the
                                                    * walk */
                    int64 d = pairs[i].deg * pairs[i].mult;
                    int64 v = (nidx >= 0)
                        ? pdb_hotcol_at(&hcolv, nidx)
                        : PDB_HOT_PROP_SENTINEL;

                    if ((i & 0xFFFF) == 0)
                        CHECK_FOR_INTERRUPTS();
                    if (v == PDB_HOT_PROP_SENTINEL)
                    {
                        fetch_ids[nfetch] = pairs[i].id;
                        fetch_degs[nfetch] = d;
                        nfetch++;
                    }
                    else
                    {
                        bool found;
                        IntGroup *g = hash_search(ig, &v, HASH_ENTER,
                                                  &found);

                        if (!found)
                            g->sum = 0;
                        g->sum += d;
                    }
                }
                if (agg_touched_hit) return NULL;
                graph_store_record_count_store();
            }
        }
        if (ig == NULL)
        {
            /* The fetch arm: every pair through the batched fetch. */
            for (i = 0; i < npairs; i++)
            {
                fetch_ids[nfetch] = pairs[i].id;
                fetch_degs[nfetch] = pairs[i].deg * pairs[i].mult;
                nfetch++;
            }
        }
        pfree(pairs);

        jg_cxt = CurrentMemoryContext;
        jg = agg_key_table_create("degree_prop_jb_groups", 1024,
                                  sizeof(JbGroup));

        if (nfetch > 0)
        {
            HTAB *deg_by_id;
            ArrayType *ids_arr;
            Datum *d1;
            Oid argtypes[1] = { INT8ARRAYOID };
            Datum args[1];
            StringInfoData sql;
            char *qp = quote_literal_cstr(key_prop);
            int ret;

            memset(&hctl2, 0, sizeof(hctl2));
            hctl2.keysize = sizeof(int64);
            hctl2.entrysize = sizeof(DegById);
            hctl2.hcxt = CurrentMemoryContext;
            deg_by_id = hash_create("degree_prop_deg_by_id",
                                    nfetch > 16 ? nfetch : 16, &hctl2,
                                    HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            for (i = 0; i < nfetch; i++)
            {
                bool found;
                DegById *e = hash_search(deg_by_id, &fetch_ids[i],
                                         HASH_ENTER, &found);

                if (!found)
                    e->d = 0;
                e->d += fetch_degs[i];
            }

            initStringInfo(&sql);
            if (fetch_label != NULL && nfetch > 65536)
            {
                /* Label-scale fetch: at this size an = ANY(array) is
                 * one index probe per id, scattered across the heap.
                 * One label scan and a C-side membership skip is
                 * linear. */
                char *lq = quote_literal_cstr(fetch_label);

                appendStringInfo(&sql,
                    "SELECT n.node_id, n.properties->%s FROM pdb_nodes n "
                    "WHERE ", qp);
                append_label_cont_bare_q(&sql, "n.node_labels", lq);
                cypher_scope_clause_declined(&sql, "n", PDB_SCOPE_NODE, ctx);
                pfree(lq);
                pfree(qp);
                pdb_log_agg_sql("try_count_degree_pushdown", sql.data);
                ret = SPI_execute(sql.data, true, 0);
                (void) argtypes;
                (void) args;
                (void) ids_arr;
                (void) d1;
            }
            else
            {
                d1 = palloc(sizeof(Datum) * nfetch);
                for (i = 0; i < nfetch; i++)
                    d1[i] = Int64GetDatum(fetch_ids[i]);
                ids_arr = construct_array(d1, nfetch, INT8OID, 8, true,
                                          'd');
                args[0] = PointerGetDatum(ids_arr);

                appendStringInfo(&sql,
                    "SELECT n.node_id, n.properties->%s FROM pdb_nodes n "
                    "WHERE n.node_id = ANY($1)", qp);
                pfree(qp);
                pdb_log_agg_sql("try_count_degree_pushdown", sql.data);
                ret = SPI_execute_with_args(sql.data, 1, argtypes, args,
                                            NULL, true, 0);
            }
            pfree(sql.data);
            if (ret != SPI_OK_SELECT)
            {
                agg_hash_drop(deg_by_id);
                if (ig)
                    agg_hash_drop(ig);
                agg_hash_drop(jg);
                return NULL;
            }
            for (i = 0; i < (int) SPI_processed; i++)
            {
                bool isnull;
                int64 nid = DatumGetInt64(
                    SPI_getbinval(SPI_tuptable->vals[i],
                                  SPI_tuptable->tupdesc, 1, &isnull));
                Datum kd;
                DegById *e;
                StringInfoData ks;
                bool found;
                JbGroup *g;

                if ((i & 0xFFFF) == 0)
                    CHECK_FOR_INTERRUPTS();
                e = hash_search(deg_by_id, &nid, HASH_FIND, NULL);
                if (e == NULL)
                    continue;
                kd = SPI_getbinval(SPI_tuptable->vals[i],
                                   SPI_tuptable->tupdesc, 2, &isnull);
                initStringInfo(&ks);
                if (!isnull)
                    agg_group_key_append(&ks, kd);
                if (ks.len == 0)
                {
                    /* SQL null, json null, missing: ONE null group */
                    null_sum += e->d;
                    have_null_group = true;
                    if (e->d > 0 && ++null_nz >= 2)
                        shared_key_seen = true;
                    pfree(ks.data);
                    continue;
                }
                g = agg_key_enter(jg, jg_cxt, ks.data, ks.len, &found);
                pfree(ks.data);
                if (!found)
                {
                    g->key_jb = PointerGetDatum(DatumGetJsonbPCopy(kd));
                    g->sum = 0;
                    g->rank = (g->key.data[0] == 'S') ? 20
                            : (g->key.data[0] == 'B') ? 30 : 10;
                    g->nz = 0;
                    if (g->key.data[0] == 'J')
                        have_container = true;
                }
                g->sum += e->d;
                if (e->d > 0 && g->nz < 2 && ++g->nz >= 2)
                    shared_key_seen = true;
            }
            agg_hash_drop(deg_by_id);
        }
        pfree(fetch_ids);
        pfree(fetch_degs);

        /* Two nonzero sources landed in one group -- a distinct sum
         * would need the UNION of their neighbor sets.  Decline to the
         * general executor, which pairs correctly. */
        if (shared_key_unsound && shared_key_seen)
        {
            if (ig)
                agg_hash_drop(ig);
            agg_hash_drop(jg);
            return NULL;
        }

        /* A pushed `key OP literal` on the group key -- applied on
         * canonical key text (value identity, both arms).  A null key
         * passes neither operator (Cypher: null <> x is null). */
        if (filter_canon != NULL)
        {
            HASH_SEQ_STATUS fseq;

            if (ig != NULL)
            {
                IntGroup *g;

                hash_seq_init(&fseq, ig);
                while ((g = (IntGroup *) hash_seq_search(&fseq)) != NULL)
                {
                    char cb[64];
                    bool eq;

                    snprintf(cb, sizeof(cb), "N:%lld",
                             (long long) g->val);
                    eq = (strcmp(cb, filter_canon) == 0);
                    if (eq != filter_keep_equal)
                        (void) hash_search(ig, &g->val, HASH_REMOVE, NULL);
                }
            }
            {
                JbGroup *g;

                hash_seq_init(&fseq, jg);
                while ((g = (JbGroup *) hash_seq_search(&fseq)) != NULL)
                {
                    bool eq = (strcmp(g->key.data, filter_canon) == 0);

                    if (eq != filter_keep_equal)
                        (void) hash_search(jg, &g->key, HASH_REMOVE, NULL);
                }
            }
            have_null_group = false;
        }

        /* Emission.  With representable sort hints (every spec
         * slot-indexed, no container keys) the groups are ORDERED here
         * -- an int/serialized-text sort that materializes jsonb only
         * for the rows actually emitted, honoring LIMIT -- and the
         * rows return pre_sorted (the contract: a hinted Aggregate must
         * order or decline; unrepresentable hints emit unordered
         * WITHOUT pre_sorted and the generic Sort serves). */
        {
            HASH_SEQ_STATUS seq;
            bool ordered = (agg->sort_hint_count > 0) && !have_container;
            int  total;

            for (j = 0; ordered && j < agg->sort_hint_count; j++)
                if (agg->sort_hints[j].slot_index < 0 ||
                    agg->sort_hints[j].slot_index >=
                        agg->group_count + agg->agg_count)
                    ordered = false;

            /* A canonical numeric key ("N:...") must order NUMERICALLY
             * -- text order puts "N:101025" before "N:8919" and a
             * LIMIT keeps the wrong ties.  The hot-column arm's int
             * groups are numeric already; integral fetched keys are
             * parsed into the
             * int rank below; a non-integral numeric bails to the
             * unordered emission and the generic Sort serves. */
            if (ordered)
            {
                JbGroup *g;

                hash_seq_init(&seq, jg);
                while ((g = (JbGroup *) hash_seq_search(&seq)) != NULL)
                {
                    if (g->key.data[0] == 'N' && g->key.data[1] == ':')
                    {
                        char *endp;

                        (void) strtoll(g->key.data + 2, &endp, 10);
                        if (*endp != '\0')
                            ordered = false;
                    }
                }
            }

            total = (ig ? (int) hash_get_num_entries(ig) : 0) +
                    (int) hash_get_num_entries(jg) +
                    (have_null_group ? 1 : 0);

            if (ordered && total > 0)
            {
                /* A small LIMIT selects, it does not sort — the groups
                 * stream through the bounded selector and only the
                 * survivors materialize, where a full qsort would order
                 * every group of the label.  Without a small limit
                 * every group materializes and is qsorted. */
                bool bounded = (agg->limit_hint > 0 &&
                                agg->limit_hint <= DEG_TOPK_MAX &&
                                agg->limit_hint < total);
                int  K = bounded ? agg->limit_hint : total;
                DegOrdGroup *og = palloc(sizeof(DegOrdGroup) * K);
                DegOrdGroup cand;
                int n = 0, emit_n;

                deg_ord_agg = agg;
                if (ig != NULL)
                {
                    IntGroup *g;

                    hash_seq_init(&seq, ig);
                    while ((g = (IntGroup *) hash_seq_search(&seq)) != NULL)
                    {
                        cand.is_null = false;
                        cand.is_int = true;
                        cand.rank = 40;
                        cand.ival = g->val;
                        cand.ktxt = NULL;
                        cand.key_jb = (Datum) 0;
                        cand.sum = g->sum;
                        if (bounded)
                            deg_topk_insert(og, &n, K, &cand);
                        else
                            og[n++] = cand;
                    }
                }
                {
                    JbGroup *g;

                    hash_seq_init(&seq, jg);
                    while ((g = (JbGroup *) hash_seq_search(&seq)) != NULL)
                    {
                        cand.is_null = false;
                        cand.is_int = false;
                        cand.rank = g->rank;
                        cand.ival = 0;
                        cand.ktxt = g->key.data;
                        cand.key_jb = g->key_jb;
                        cand.sum = g->sum;
                        /* Integral numeric canonicals join the int rank
                         * (the pre-scan bailed non-integral ones out of
                         * the ordered path). */
                        if (g->key.data[0] == 'N' && g->key.data[1] == ':')
                        {
                            char *endp;
                            long long v = strtoll(g->key.data + 2, &endp, 10);

                            if (*endp == '\0')
                            {
                                cand.is_int = true;
                                cand.rank = 40;
                                cand.ival = (int64) v;
                            }
                        }
                        if (bounded)
                            deg_topk_insert(og, &n, K, &cand);
                        else
                            og[n++] = cand;
                    }
                }
                if (have_null_group)
                {
                    cand.is_null = true;
                    cand.is_int = false;
                    cand.rank = 90;
                    cand.ival = 0;
                    cand.ktxt = NULL;
                    cand.key_jb = (Datum) 0;
                    cand.sum = null_sum;
                    if (bounded)
                        deg_topk_insert(og, &n, K, &cand);
                    else
                        og[n++] = cand;
                }

                if (!bounded)
                    qsort(og, n, sizeof(DegOrdGroup), deg_ord_cmp);
                deg_ord_agg = NULL;

                emit_n = (agg->limit_hint > 0 && agg->limit_hint < n)
                    ? agg->limit_hint : n;
                for (i = 0; i < emit_n; i++)
                {
                    Datum kj = og[i].is_null ? cypher_make_jsonb_null()
                             : og[i].is_int
                                 ? cypher_make_jsonb_int(og[i].ival)
                                 : og[i].key_jb;

                    degree_prop_emit_row(rs, agg, ctx, slot_count, kslot,
                                         kj, og[i].sum);
                }
                pfree(og);
                rs->pre_sorted = true;
            }
            else
            {
                if (ig != NULL)
                {
                    IntGroup *g;

                    hash_seq_init(&seq, ig);
                    while ((g = (IntGroup *) hash_seq_search(&seq)) != NULL)
                        degree_prop_emit_row(rs, agg, ctx, slot_count,
                                             kslot,
                                             cypher_make_jsonb_int(g->val),
                                             g->sum);
                }
                {
                    JbGroup *g;

                    hash_seq_init(&seq, jg);
                    while ((g = (JbGroup *) hash_seq_search(&seq)) != NULL)
                        degree_prop_emit_row(rs, agg, ctx, slot_count,
                                             kslot, g->key_jb, g->sum);
                }
                if (have_null_group)
                    degree_prop_emit_row(rs, agg, ctx, slot_count, kslot,
                                         cypher_make_jsonb_null(),
                                         null_sum);
            }
            if (ig)
                agg_hash_drop(ig);
            agg_hash_drop(jg);
        }
    return rs;
}

/* The two-hop degree arm.  The forum-count shape one hop lower:
 *   (...)-(friend)<-[:HAS_MEMBER]-(forum:Forum)-[:CONTAINER_OF]->(post:Post)
 *   RETURN forum.id, forum.title, count(DISTINCT post) ORDER BY ... LIMIT 20
 * The tuple-key arm below needs the forum ROWS executed to read its keys
 * (every forum of every friend, materialized with properties -- most of
 * the query's work) although the aggregate keeps 20 of them.  This
 * arm takes the executed rows one hop lower (the friends), walks the
 * middle hop in the store to the distinct forums, reads each forum's
 * distinct typed degree from its run, selects the top-k superset under
 * the count sort, and fetches key properties for the emitted forums
 * only.
 *
 * Exactness needs what the executed rows gave the tuple-key arm for
 * free: that two forums never share a key tuple (a shared tuple is one
 * group whose count is a set union).  So at least one key must be a
 * registered store column of the forum type that the store has proved
 * UNIQUE (graph_store_hot_prop_unique); that key is read from the
 * column, the rest are fetched for the emitted pairs.  Without the
 * proof the arm declines and the tuple-key arm decides.
 *
 * Returns NULL when it does not serve; a late decline (a missing key, a
 * sentinel) also returns NULL, and the general executor answers,
 * re-executing the child. */
static CypherResultSet *
try_count_degree_two_hop(CypherPlanAggregate *agg, CypherPlanExpand *exp,
                         CypherExecContext *ctx)
{
    typedef struct HopSrc { int64 id; } HopSrc;
    typedef struct HopDst { int64 id; int32 nidx; } HopDst;
    typedef struct KeyJb { int64 id; Datum jb; } KeyJb;
    CypherPlanExpand *mid;
    int16 type_id, dst_tid = 0, mid_type, mid_dst_tid = 0;
    int8  want_dir, mid_dir;
    bool  dst_check = false, mid_dst_check = false;
    const char *dst_label, *mid_dst_label;
    const int32 *nbr_idx_base;
    const int16 *ntypes;
    PdbHotCol ucol = {0};           /* the proved-unique key column */
    int   ucol_key = -1;            /* which group key it serves */
    PdbHotCol kcol[8];              /* every key served from a column */
    CypherResultSet *child_rs, *rs;
    int   src_slot, fslot, pslot;
    HASHCTL hctl;
    HTAB *srcs, *dsts, *jbs = NULL;
    HASH_SEQ_STATUS seq;
    HopSrc *hs;
    HopDst *hd;
    DegPair *pairs;
    int   npairs = 0, emit_n;
    int   i, j, g, k;
    int   var_count, total_out, slot_count;
    int   n_src = 0, n_fetch = 0;

    if (!plexaridb_count_store_paths)
        return NULL;
    if (agg->group_count < 1 || agg->group_count > 8 || agg->agg_count < 1)
        return NULL;
    if (exp->base.child == NULL || exp->base.child->tag != CYP_PLAN_EXPAND)
        return NULL;
    mid = (CypherPlanExpand *) exp->base.child;
    /* Relationship uniqueness: the walk binds the middle and the terminal
     * hop's relationships without the ones the rows below arrived by, nor
     * each other's; a DISTINCT count has no reuse term to subtract. */
    if (hops_below_may_share_edge(exp->base.child, exp->pattern_seq,
                                  exp->edge_types, exp->edge_type_count) ||
        hops_below_may_share_edge(mid->base.child, mid->pattern_seq,
                                  mid->edge_types, mid->edge_type_count))
        return NULL;
    /* The terminal hop: exactly the tuple-key arm's admission. */
    if (exp->src_var == NULL || exp->dst_var == NULL ||
        exp->edge_type_count != 1 || exp->same_src_dst ||
        exp->dst_inline_props != NULL || exp->dst_where_expr != NULL ||
        exp->edge_inline_props || exp->edge_where_expr ||
        exp->dst_id_subquery_sql || exp->dst_id_subquery_sql_param_name ||
        exp->anti_join_count > 0 || exp->triadic_src_var ||
        exp->spatial_box ||
        exp->sample_limit > 0 || exp->edge_already_bound ||
        exp->dst_label_count > 1 || exp->path_slot >= 0)
        return NULL;
    /* The middle hop: a plain single-type expand whose dst is the
     * terminal's src, nothing on its edge or destination the store
     * cannot see, and nothing above reads it (an aggregate boundary
     * projects only its keys and aggregates, gated below). */
    if (mid->src_var == NULL || mid->dst_var == NULL ||
        strcmp(mid->dst_var, exp->src_var) != 0 ||
        mid->edge_type_count != 1 || mid->same_src_dst ||
        mid->dst_inline_props != NULL || mid->dst_where_expr != NULL ||
        mid->edge_inline_props || mid->edge_where_expr ||
        mid->dst_id_subquery_sql || mid->dst_id_subquery_sql_param_name ||
        mid->anti_join_count > 0 || mid->triadic_src_var ||
        mid->spatial_box ||
        mid->sample_limit > 0 || mid->edge_already_bound ||
        mid->dst_label_count > 1 || mid->path_slot >= 0 ||
        mid->direction == CYP_REL_BOTH)
        return NULL;
    /* Every key: exp->src.prop */
    for (g = 0; g < agg->group_count; g++)
    {
        CypherAstNode *gast = agg->group_keys[g].expr
            ? agg->group_keys[g].expr->ast_expr : NULL;
        CypherAstPropAccess *pa;

        if (gast == NULL || gast->tag != CYP_AST_PROP_ACCESS)
            return NULL;
        pa = (CypherAstPropAccess *) gast;
        if (pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT ||
            strcmp(((CypherAstIdent *) pa->expr)->name, exp->src_var) != 0 ||
            pa->prop_name == NULL)
            return NULL;
    }
    /* Every aggregate: count(DISTINCT exp->dst) */
    for (j = 0; j < agg->agg_count; j++)
    {
        CypherAstNode *ast = agg->agg_items[j].expr
            ? agg->agg_items[j].expr->ast_expr : NULL;
        CypherAstFuncCall *fc;

        if (ast == NULL || ast->tag != CYP_AST_FUNC_CALL)
            return NULL;
        fc = (CypherAstFuncCall *) ast;
        if (pg_strcasecmp(fc->func_name, "count") != 0 || !fc->distinct ||
            fc->args.count != 1 || fc->args.items[0] == NULL ||
            fc->args.items[0]->tag != CYP_AST_IDENT ||
            strcmp(((CypherAstIdent *) fc->args.items[0])->name,
                   exp->dst_var) != 0)
            return NULL;
    }
    /* The scope, graph and store gates every store-counting tier applies. */
    if (cypher_exec_scope_active(ctx) ||
        ctx->graph_id != 1 || !pdb_use_junction_fastpath())
        return NULL;
    if (!graph_store_ensure_loaded() || !fused_csr_edges_overlayable() ||
        !native_hot_epoch_fresh() || !agg_touched_begin())
        return NULL;
    type_id = graph_store_get_edge_type_id(exp->edge_types[0]);
    mid_type = graph_store_get_edge_type_id(mid->edge_types[0]);
    if (type_id < 0 || mid_type < 0)
        return NULL;
    want_dir = (exp->direction == CYP_REL_RIGHT) ? 0
             : (exp->direction == CYP_REL_LEFT)  ? 1 : -1;
    mid_dir = (mid->direction == CYP_REL_RIGHT) ? 0 : 1;
    nbr_idx_base = graph_store_neighbor_indices_base();
    ntypes = graph_store_node_type_ids_base();
    if (nbr_idx_base == NULL || ntypes == NULL)
        return NULL;
    dst_label = (exp->dst_label_count == 1) ? exp->dst_labels[0]
                                            : exp->dst_label;
    if (dst_label != NULL &&
        !count_endpoint_label_implied(exp->edge_types[0],
                                      exp->direction != CYP_REL_LEFT,
                                      dst_label))
    {
        if (exp->direction == CYP_REL_BOTH)
            return NULL;
        if (!graph_store_node_label_elidable(dst_label, &dst_tid))
            return NULL;
        dst_check = true;
    }
    /* The forum type is the unique column's type: the middle hop's
     * destination label must name exactly one store type. */
    mid_dst_label = (mid->dst_label_count == 1) ? mid->dst_labels[0]
                                                : mid->dst_label;
    if (mid_dst_label == NULL ||
        !graph_store_node_label_elidable(mid_dst_label, &mid_dst_tid))
        return NULL;
    mid_dst_check = !count_endpoint_label_implied(mid->edge_types[0],
                                                  mid->direction != CYP_REL_LEFT,
                                                  mid_dst_label);
    /* A proved-unique key column of that type, and every other key
     * that the store also carries. */
    for (g = 0; g < agg->group_count; g++)
    {
        CypherAstPropAccess *pa = (CypherAstPropAccess *)
            agg->group_keys[g].expr->ast_expr;
        int slot = graph_store_hot_prop_lookup(pa->prop_name, mid_dst_tid);

        memset(&kcol[g], 0, sizeof(kcol[g]));
        if (slot >= 0)
            (void) graph_store_hot_prop_col(slot, &kcol[g]);
        if (kcol[g].vals != NULL && ucol.vals == NULL &&
            graph_store_hot_prop_unique(slot))
        {
            ucol = kcol[g];
            ucol_key = g;
        }
    }
    if (ucol.vals == NULL)
        return NULL;
    src_slot = cypher_var_table_lookup(ctx->vars, mid->src_var);
    if (src_slot < 0)
        return NULL;

    child_rs = cypher_exec_plan(mid->base.child, ctx);
    if (child_rs == NULL || child_rs->row_count == 0)
    {
        graph_store_record_count_store();
        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);
        return rs;
    }
    /* A bound forum or post is a constraint the degrees cannot see. */
    fslot = cypher_var_table_lookup(ctx->vars, exp->src_var);
    pslot = cypher_var_table_lookup(ctx->vars, exp->dst_var);
    for (i = 0; i < child_rs->row_count; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];

        if ((fslot >= 0 && fslot < row->slot_count && !row->nulls[fslot]) ||
            (pslot >= 0 && pslot < row->slot_count && !row->nulls[pslot]))
            return NULL;
    }
    /* Distinct sources (the friends). */
    memset(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int64);
    hctl.entrysize = sizeof(HopSrc);
    hctl.hcxt = CurrentMemoryContext;
    srcs = hash_create("count_degree_two_hop_src", 1024, &hctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    for (i = 0; i < child_rs->row_count; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];
        int64 sid;

        if ((i & 0xFFFF) == 0)
            CHECK_FOR_INTERRUPTS();
        if (src_slot >= row->slot_count || row->nulls[src_slot] ||
            DatumGetPointer(row->values[src_slot]) == NULL ||
            !cypher_jsonb_get_field_int64(row->values[src_slot],
                                          PDB_KEY_SYS_ID, &sid))
            continue;
        (void) hash_search(srcs, &sid, HASH_ENTER, NULL);
    }
    n_src = hash_get_num_entries(srcs);
    /* The middle hop in the store: distinct forums. */
    memset(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int64);
    hctl.entrysize = sizeof(HopDst);
    hctl.hcxt = CurrentMemoryContext;
    dsts = hash_create("count_degree_two_hop_dst", 4096, &hctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    hash_seq_init(&seq, srcs);
    while ((hs = hash_seq_search(&seq)) != NULL)
    {
        int64 *nbrs; int16 *types; int64 *eids; int8 *dirs;
        int32 cnt; int64 base;
        int32 k_lo = 0, k_hi;

        agg_run_of_id(hs->id);
        if (!graph_store_get_neighbor_run(hs->id, &nbrs, &types,
                                          &eids, &dirs, &cnt, &base))
            continue;
        CHECK_FOR_INTERRUPTS();
        k_hi = cnt;
        (void) graph_store_typed_run_range(base, cnt, mid_type, mid_dir,
                                           &k_lo, &k_hi);
        for (k = k_lo; k < k_hi; k++)
        {
            int32 ni;
            bool found;

            if (types[k] != mid_type || dirs[k] != mid_dir)
                continue;
            ni = nbr_idx_base[base + k];
            if (ni < 0)
            {
                hash_seq_term(&seq);
                goto decline;
            }
            agg_touched_arrival(ni);
            if (mid_dst_check && ntypes[ni] != mid_dst_tid)
                continue;
            hd = gs_hash_id(dsts, GS_RUN_ID(nbrs, base, k), HASH_ENTER, &found);
            if (!found)
                hd->nidx = ni;
        }
    }
    agg_hash_drop(srcs);
    srcs = NULL;
    /* Degrees per forum, the unique key from its column. */
    pairs = palloc(sizeof(DegPair) *
                   (hash_get_num_entries(dsts) > 0
                    ? hash_get_num_entries(dsts) : 1));
    hash_seq_init(&seq, dsts);
    while ((hd = hash_seq_search(&seq)) != NULL)
    {
        int64 *nbrs; int16 *types; int64 *eids; int8 *dirs;
        int32 cnt; int64 base;
        int64 deg = 0, ddeg = 0;

        if ((npairs & 0x3FF) == 0)
            CHECK_FOR_INTERRUPTS();
        agg_touched_arrival(hd->nidx);
        if (pdb_hotcol_at(&ucol, hd->nidx) == PDB_HOT_PROP_SENTINEL)
        {
            hash_seq_term(&seq);
            goto decline;       /* an unorderable or missing key */
        }
        agg_run_of_idx(hd->nidx);
        if (!graph_store_neighbor_run_at(hd->nidx, &nbrs, &types,
                                         &eids, &dirs, &cnt, &base))
            continue;
        if (!degree_of_run(nbrs, types, dirs, base, cnt, type_id,
                           want_dir, hd->nidx, true,
                           dst_check, dst_tid, nbr_idx_base, ntypes,
                           &deg, &ddeg))
        {
            hash_seq_term(&seq);
            goto decline;
        }
        if (ddeg == 0)
            continue;
        pairs[npairs].id = hd->id;
        pairs[npairs].mult = 1;
        pairs[npairs].deg = ddeg;
        pairs[npairs].ddeg = ddeg;
        pairs[npairs].row_jb = (Datum) 0;
        pairs[npairs].nidx = hd->nidx;
        npairs++;
    }
    agg_hash_drop(dsts);
    dsts = NULL;

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    if (npairs == 0)
    {
        pfree(pairs);
        if (plexaridb_log_expand_sql)
            elog(LOG, "pdb_agg_tier[two_hop]: sources=%d forums=0 emitted=0 fetched=0",
                 n_src);
        if (agg_touched_hit) goto decline;
        graph_store_record_degree_two_hop();
        graph_store_record_count_store();
        return rs;
    }
    /* Under a count sort with a limit: the k best plus boundary ties
     * (the Sort/Limit above re-finishes), as the tuple-key arm. */
    emit_n = npairs;
    if (agg->agg_count == 1 && agg->limit_hint > 0 &&
        agg->sort_hint_count > 0 &&
        agg->sort_hints[0].slot_index >= agg->group_count &&
        agg->limit_hint < npairs)
    {
        bool asc = agg->sort_hints[0].ascending;
        int  kk = agg->limit_hint;
        DegPair *best = palloc(sizeof(DegPair) * kk);
        int   bn = 0;
        int64 kth;
        int   w = 0;

        deg_sort_distinct = true;
        deg_sort_asc = asc;
        for (i = 0; i < npairs; i++)
            deg_pair_topk_insert(best, &bn, kk, &pairs[i]);
        kth = best[kk - 1].ddeg;
        for (i = 0; i < npairs; i++)
        {
            if (asc ? (pairs[i].ddeg <= kth) : (pairs[i].ddeg >= kth))
            {
                DegPair tmp = pairs[w];
                pairs[w] = pairs[i];
                pairs[i] = tmp;
                w++;
            }
        }
        emit_n = w;
        pfree(best);
    }
    /* Keys the store does not carry: fetched for the emitted forums. */
    for (g = 0; g < agg->group_count; g++)
        if (kcol[g].vals == NULL)
            n_fetch++;
    if (n_fetch > 0)
    {
        StringInfoData sql;
        int ret;

        memset(&hctl, 0, sizeof(hctl));
        hctl.keysize = sizeof(int64);
        hctl.entrysize = sizeof(KeyJb);
        hctl.hcxt = CurrentMemoryContext;
        jbs = hash_create("count_degree_two_hop_jb", 64, &hctl,
                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        initStringInfo(&sql);
        appendStringInfoString(&sql,
            "SELECT node_id, array_to_string(node_labels, ','), "
            "properties FROM pdb_nodes WHERE node_id IN (");
        for (i = 0; i < emit_n; i++)
        {
            if (i > 0)
                appendStringInfoChar(&sql, ',');
            appendStringInfo(&sql, "%lld", (long long) pairs[i].id);
        }
        appendStringInfoChar(&sql, ')');
        pdb_log_agg_sql("try_count_degree_two_hop", sql.data);
        ret = SPI_execute(sql.data, true, 0);
        pfree(sql.data);
        if (ret != SPI_OK_SELECT)
        {
            pfree(pairs);
            agg_hash_drop(jbs);
            return NULL;
        }
        for (i = 0; i < (int) SPI_processed; i++)
        {
            bool isnull, pnull;
            int64 nid = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            char *nl = SPI_getvalue(SPI_tuptable->vals[i],
                                    SPI_tuptable->tupdesc, 2);
            Datum np = SPI_getbinval(SPI_tuptable->vals[i],
                                     SPI_tuptable->tupdesc, 3, &pnull);
            KeyJb *kj = hash_search(jbs, &nid, HASH_ENTER, NULL);

            kj->jb = cypher_build_node_jsonb(nid, nl ? nl : "", np, pnull);
        }
    }
    if (plexaridb_log_expand_sql)
        elog(LOG, "pdb_agg_tier[two_hop]: sources=%d forums=%d emitted=%d fetched=%d",
             n_src, npairs, emit_n, n_fetch > 0 ? emit_n : 0);
    var_count = ctx->vars->count;
    total_out = agg->group_count + agg->agg_count;
    slot_count = var_count + total_out;
    for (i = 0; i < emit_n; i++)
    {
        CypherExecRow out_row;
        KeyJb *kj = NULL;

        if (jbs != NULL)
        {
            kj = hash_search(jbs, &pairs[i].id, HASH_FIND, NULL);
            if (kj == NULL)
            {
                pfree(pairs);
                agg_hash_drop(jbs);
                return NULL;    /* the row vanished: decline */
            }
        }
        cypher_row_init(&out_row, slot_count);
        out_row.agg_output_base = var_count;
        out_row.agg_output_count = total_out;
        for (g = 0; g < agg->group_count; g++)
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *)
                agg->group_keys[g].expr->ast_expr;
            int   kslot = agg_group_key_slot(agg, g, ctx, var_count);
            Datum kv;

            if (kcol[g].vals != NULL)
            {
                int64 v = pdb_hotcol_at(&kcol[g], pairs[i].nidx);

                if (v == PDB_HOT_PROP_SENTINEL)
                {
                    pfree(pairs);
                    if (jbs) agg_hash_drop(jbs);
                    return NULL;    /* a missing key: the null group's rules */
                }
                kv = cypher_make_jsonb_int(v);
            }
            else
            {
                kv = cypher_jsonb_get_field(kj->jb, pa->prop_name);
                if (DatumGetPointer(kv) == NULL)
                {
                    pfree(pairs);
                    agg_hash_drop(jbs);
                    return NULL;
                }
            }
            out_row.values[var_count + g] = kv;
            out_row.nulls[var_count + g] = false;
            if (kslot >= 0 && kslot < var_count)
            {
                out_row.values[kslot] = kv;
                out_row.nulls[kslot] = false;
            }
        }
        for (j = 0; j < agg->agg_count; j++)
        {
            int target_slot = var_count + agg->group_count + j;

            out_row.values[target_slot] = cypher_make_jsonb_int(pairs[i].ddeg);
            out_row.nulls[target_slot] = false;
            if (agg->agg_items[j].alias)
            {
                int as = cypher_var_table_lookup(ctx->vars,
                                                 agg->agg_items[j].alias);

                if (as >= 0 && as < var_count)
                {
                    out_row.values[as] = out_row.values[target_slot];
                    out_row.nulls[as] = false;
                }
            }
        }
        cypher_rs_add_row(rs, &out_row);
    }
    pfree(pairs);
    if (jbs)
        agg_hash_drop(jbs);
    (void) ucol_key;
    if (agg_touched_hit) goto decline;
    graph_store_record_degree_two_hop();
    graph_store_record_count_store();
    return rs;

decline:
    if (srcs)
        agg_hash_drop(srcs);
    if (dsts)
        agg_hash_drop(dsts);
    return NULL;
}

/* A distinct count over an EXECUTED source, grouped by that source's
 * property tuple (any number of `src.prop` keys), served from degrees.
 * For example (...)<-[:HAS_MEMBER]-(forum)-[:CONTAINER_OF]
 * ->(post:Post) RETURN forum.id, forum.title, count(DISTINCT post) ...
 * LIMIT 20, where the general executor builds one row per post of every
 * forum.
 *
 * The source rows come from the executed child; each distinct source
 * contributes its DISTINCT typed degree once (a DISTINCT count of one
 * hop's destinations is the same set whatever the source's
 * multiplicity), and the key tuple is read from the source's own row
 * datum, so nothing is fetched.  Two nonzero sources sharing a tuple
 * would need a set union: the arm declines LATE and the general
 * executor answers; a missing key value declines the same way.  Under a
 * count sort with a limit the emission is the node-key path's top-k
 * superset (the Sort/Limit above finishes).  Returns NULL when it does
 * not serve. */
static CypherResultSet *
try_count_degree_tuple_key(CypherPlanAggregate *agg, CypherPlanExpand *exp,
                           CypherExecContext *ctx)
{
    typedef struct TupleSrc { int64 id; Datum jb; } TupleSrc;
    typedef struct TupleKey { AggKey key; int64 first_id; } TupleKey;
    MemoryContext keys_cxt = CurrentMemoryContext;
    int16 type_id, dst_tid = 0;
    int8  want_dir;
    bool  dst_check = false;
    const char *dst_label;
    const int32 *nbr_idx_base = NULL;
    const int16 *ntypes = NULL;
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    int   src_slot;
    HASHCTL hctl;
    HTAB *srcs, *keys;
    HASH_SEQ_STATUS seq;
    TupleSrc *se;
    DegPair *pairs;
    int   npairs = 0, emit_n;
    int   i, j, g;
    int   var_count, total_out, slot_count;

    if (!plexaridb_count_store_paths)
        return NULL;
    if (agg->group_count < 1 || agg->agg_count < 1)
        return NULL;
    /* Relationship uniqueness: the degree counts the hop's relationships
     * without the ones the executed rows arrived by; a DISTINCT count has
     * no reuse term to subtract. */
    if (hops_below_may_share_edge(exp->base.child, exp->pattern_seq,
                                  exp->edge_types, exp->edge_type_count))
        return NULL;
    if (exp->src_var == NULL || exp->dst_var == NULL ||
        exp->edge_type_count != 1 || exp->same_src_dst ||
        exp->dst_inline_props != NULL || exp->dst_where_expr != NULL ||
        exp->edge_inline_props || exp->edge_where_expr ||
        exp->dst_id_subquery_sql || exp->dst_id_subquery_sql_param_name ||
        exp->anti_join_count > 0 || exp->triadic_src_var ||
        exp->spatial_box ||
        exp->sample_limit > 0 || exp->edge_already_bound ||
        exp->dst_label_count > 1 || exp->path_slot >= 0)
        return NULL;
    /* Every key: src.prop */
    for (g = 0; g < agg->group_count; g++)
    {
        CypherAstNode *gast = agg->group_keys[g].expr
            ? agg->group_keys[g].expr->ast_expr : NULL;
        CypherAstPropAccess *pa;

        if (gast == NULL || gast->tag != CYP_AST_PROP_ACCESS)
            return NULL;
        pa = (CypherAstPropAccess *) gast;
        if (pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT ||
            strcmp(((CypherAstIdent *) pa->expr)->name, exp->src_var) != 0 ||
            pa->prop_name == NULL)
            return NULL;
    }
    /* Every aggregate: count(DISTINCT dst) */
    for (j = 0; j < agg->agg_count; j++)
    {
        CypherAstNode *ast = agg->agg_items[j].expr
            ? agg->agg_items[j].expr->ast_expr : NULL;
        CypherAstFuncCall *fc;

        if (ast == NULL || ast->tag != CYP_AST_FUNC_CALL)
            return NULL;
        fc = (CypherAstFuncCall *) ast;
        if (pg_strcasecmp(fc->func_name, "count") != 0 || !fc->distinct ||
            fc->args.count != 1 || fc->args.items[0] == NULL ||
            fc->args.items[0]->tag != CYP_AST_IDENT ||
            strcmp(((CypherAstIdent *) fc->args.items[0])->name,
                   exp->dst_var) != 0)
            return NULL;
    }
    /* The scope, graph and store gates every store-counting tier applies. */
    if (cypher_exec_scope_active(ctx) ||
        ctx->graph_id != 1 || !pdb_use_junction_fastpath())
        return NULL;
    if (!graph_store_ensure_loaded() || !fused_csr_edges_overlayable() ||
        !agg_touched_begin())
        return NULL;
    type_id = graph_store_get_edge_type_id(exp->edge_types[0]);
    if (type_id < 0)
        return NULL;
    want_dir = (exp->direction == CYP_REL_RIGHT) ? 0
             : (exp->direction == CYP_REL_LEFT)  ? 1 : -1;
    dst_label = (exp->dst_label_count == 1) ? exp->dst_labels[0]
                                            : exp->dst_label;
    if (dst_label != NULL &&
        !count_endpoint_label_implied(exp->edge_types[0],
                                      exp->direction != CYP_REL_LEFT,
                                      dst_label))
    {
        if (exp->direction == CYP_REL_BOTH)
            return NULL;
        if (!graph_store_node_label_elidable(dst_label, &dst_tid))
            return NULL;
        dst_check = true;
    }
    nbr_idx_base = graph_store_neighbor_indices_base();
    ntypes = graph_store_node_type_ids_base();
    if (dst_check && (nbr_idx_base == NULL || ntypes == NULL))
        return NULL;
    src_slot = cypher_var_table_lookup(ctx->vars, exp->src_var);
    if (src_slot < 0)
        return NULL;

    child_rs = cypher_exec_plan(exp->base.child, ctx);
    if (child_rs == NULL || child_rs->row_count == 0)
    {
        graph_store_record_count_store();
        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);
        return rs;
    }
    /* A bound destination is a constraint the degree cannot see. */
    {
        int dslot = cypher_var_table_lookup(ctx->vars, exp->dst_var);

        if (dslot >= 0)
            for (i = 0; i < child_rs->row_count; i++)
                if (dslot < child_rs->rows[i].slot_count &&
                    !child_rs->rows[i].nulls[dslot])
                    return NULL;
    }
    /* Distinct sources, the first row's datum kept for the keys. */
    memset(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int64);
    hctl.entrysize = sizeof(TupleSrc);
    hctl.hcxt = CurrentMemoryContext;
    srcs = hash_create("count_degree_tuple_src", 1024, &hctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    for (i = 0; i < child_rs->row_count; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];
        int64 sid;
        bool found;

        if ((i & 0xFFFF) == 0)
            CHECK_FOR_INTERRUPTS();
        if (src_slot >= row->slot_count || row->nulls[src_slot] ||
            DatumGetPointer(row->values[src_slot]) == NULL ||
            !cypher_jsonb_get_field_int64(row->values[src_slot],
                                          PDB_KEY_SYS_ID, &sid))
            continue;
        se = hash_search(srcs, &sid, HASH_ENTER, &found);
        if (!found)
            se->jb = row->values[src_slot];
    }
    /* Degrees, and the key tuples with the late decline. */
    keys = agg_key_table_create("count_degree_tuple_key", 1024,
                                sizeof(TupleKey));
    pairs = palloc(sizeof(DegPair) *
                   (hash_get_num_entries(srcs) > 0
                    ? hash_get_num_entries(srcs) : 1));
    hash_seq_init(&seq, srcs);
    while ((se = hash_seq_search(&seq)) != NULL)
    {
        int64 *nbrs; int16 *types; int64 *eids; int8 *dirs;
        int32 cnt; int64 base;
        int64 deg = 0, ddeg = 0;
        int32 snidx;
        StringInfoData ks;
        bool  found;

        if ((npairs & 0x3FF) == 0)
            CHECK_FOR_INTERRUPTS();
        agg_run_of_id(se->id);
        if (!graph_store_get_neighbor_run(se->id, &nbrs, &types,
                                          &eids, &dirs, &cnt, &base))
            continue;   /* absent or edge-less: no group */
        snidx = graph_store_node_index(se->id);
        agg_touched_arrival(snidx);
        if (!degree_of_run(nbrs, types, dirs, base, cnt, type_id,
                           want_dir, snidx, true,
                           dst_check, dst_tid, nbr_idx_base, ntypes,
                           &deg, &ddeg))
        {
            hash_seq_term(&seq);
            goto decline;
        }
        if (ddeg == 0)
            continue;   /* the pattern matches no row for this source */
        initStringInfo(&ks);
        for (g = 0; g < agg->group_count; g++)
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *)
                agg->group_keys[g].expr->ast_expr;
            Datum kv = cypher_jsonb_get_field(se->jb, pa->prop_name);

            if (DatumGetPointer(kv) == NULL)
            {
                pfree(ks.data);
                hash_seq_term(&seq);
                goto decline;   /* a missing key: the null group's rules */
            }
            agg_group_key_append(&ks, kv);
            appendStringInfoChar(&ks, '\x01');
        }
        (void) agg_key_enter(keys, keys_cxt, ks.data, ks.len, &found);
        pfree(ks.data);
        if (found)
        {
            hash_seq_term(&seq);
            goto decline;       /* a shared tuple would need a set union */
        }
        pairs[npairs].id = se->id;
        pairs[npairs].mult = 1;
        pairs[npairs].deg = ddeg;
        pairs[npairs].ddeg = ddeg;
        pairs[npairs].row_jb = se->jb;
        pairs[npairs].nidx = snidx;
        npairs++;
    }
    agg_hash_drop(keys);
    agg_hash_drop(srcs);

    /* The tables are gone; the decline label below would free them
     * again -- a double free whose abort surfaces only at the next
     * context reset.  Decline here, without the label. */
    if (agg_touched_hit)
    {
        pfree(pairs);
        return NULL;
    }
    graph_store_record_count_store();
    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    if (npairs == 0)
    {
        pfree(pairs);
        return rs;
    }
    /* Under a count sort with a limit: the k best plus boundary ties
     * (the Sort/Limit above re-finishes), as the node-key path. */
    emit_n = npairs;
    if (agg->agg_count == 1 && agg->limit_hint > 0 &&
        agg->sort_hint_count > 0 &&
        agg->sort_hints[0].slot_index >= agg->group_count &&
        agg->limit_hint < npairs)
    {
        bool asc = agg->sort_hints[0].ascending;
        int  k = agg->limit_hint;
        DegPair *best = palloc(sizeof(DegPair) * k);
        int   bn = 0;
        int64 kth;
        int   w = 0;

        deg_sort_distinct = true;
        deg_sort_asc = asc;
        for (i = 0; i < npairs; i++)
            deg_pair_topk_insert(best, &bn, k, &pairs[i]);
        kth = best[k - 1].ddeg;
        for (i = 0; i < npairs; i++)
        {
            if (asc ? (pairs[i].ddeg <= kth) : (pairs[i].ddeg >= kth))
            {
                DegPair tmp = pairs[w];
                pairs[w] = pairs[i];
                pairs[i] = tmp;
                w++;
            }
        }
        emit_n = w;
        pfree(best);
    }
    var_count = ctx->vars->count;
    total_out = agg->group_count + agg->agg_count;
    slot_count = var_count + total_out;
    for (i = 0; i < emit_n; i++)
    {
        CypherExecRow out_row;

        cypher_row_init(&out_row, slot_count);
        out_row.agg_output_base = var_count;
        out_row.agg_output_count = total_out;
        for (g = 0; g < agg->group_count; g++)
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *)
                agg->group_keys[g].expr->ast_expr;
            Datum kv = cypher_jsonb_get_field(pairs[i].row_jb, pa->prop_name);
            int kslot = agg_group_key_slot(agg, g, ctx, var_count);

            out_row.values[var_count + g] = kv;
            out_row.nulls[var_count + g] = false;
            if (kslot >= 0 && kslot < var_count)
            {
                out_row.values[kslot] = kv;
                out_row.nulls[kslot] = false;
            }
        }
        for (j = 0; j < agg->agg_count; j++)
        {
            int target_slot = var_count + agg->group_count + j;

            out_row.values[target_slot] = cypher_make_jsonb_int(pairs[i].ddeg);
            out_row.nulls[target_slot] = false;
            if (agg->agg_items[j].alias)
            {
                int as = cypher_var_table_lookup(ctx->vars,
                                                 agg->agg_items[j].alias);

                if (as >= 0 && as < var_count)
                {
                    out_row.values[as] = out_row.values[target_slot];
                    out_row.nulls[as] = false;
                }
            }
        }
        cypher_rs_add_row(rs, &out_row);
    }
    pfree(pairs);
    return rs;

decline:
    agg_hash_drop(keys);
    agg_hash_drop(srcs);
    pfree(pairs);
    return NULL;
}

static CypherResultSet *
try_count_degree_pushdown(CypherPlanAggregate *agg, CypherPlanExpand *exp,
                          CypherPlanScanNodes *scan,
                          CypherPlanFilter *interposed_filter,
                          CypherExecContext *ctx)
{
    const char *key_prop = NULL;    /* NULL = node key */
    bool  key_is_id = false;        /* id(src) — the node-key
                                     * arm with the id as the datum */
    bool  need_distinct = false;
    bool  has_plain = false;        /* any non-distinct count */
    bool  scan_shape;
    int16 type_id, src_tid = 0, dst_tid = 0;
    int8  want_dir;
    bool  dst_check = false;
    const char *dst_label;
    int   j, i;
    DegPair *pairs = NULL;
    int   npairs = 0;
    int   reuse_slots[8];
    int   reuse_n = 0;
    CypherResultSet *rs;
    const int32 *nbr_idx_base = NULL;
    const int16 *ntypes = NULL;

    if (!plexaridb_count_store_paths)
        return NULL;
    if (interposed_filter != NULL)
        return NULL;
    /* An executed source under property-tuple keys with DISTINCT
     * counts only.  Its own declines fall through to the
     * single-key arms below (which decline the same shapes for their
     * own reasons), never to a wrong answer. */
    if (scan == NULL)
    {
        CypherResultSet *trs = try_count_degree_two_hop(agg, exp, ctx);

        if (trs == NULL)
            trs = try_count_degree_tuple_key(agg, exp, ctx);
        if (trs != NULL)
            return trs;
    }
    if (agg->group_count != 1 || agg->agg_count < 1)
        return NULL;
    /* A degree counts every neighbour: a constraint on the neighbour or
     * the edge (a pushed WHERE included) is the general executor's. */
    if (exp->src_var == NULL || exp->dst_var == NULL ||
        exp->edge_type_count != 1 || exp->same_src_dst ||
        exp->dst_inline_props != NULL || exp->dst_where_expr != NULL ||
        exp->edge_inline_props || exp->edge_where_expr ||
        exp->dst_id_subquery_sql || exp->dst_id_subquery_sql_param_name ||
        exp->anti_join_count > 0 || exp->triadic_src_var ||
        exp->spatial_box ||
        exp->sample_limit > 0 || exp->edge_already_bound)
        return NULL;
    if (exp->dst_label_count > 1)
        return NULL;

    /* The one group key: src, src.prop, or id(src) (the cheapest key
     * of all: the walk already holds every pair's id) */
    {
        CypherAstNode *gast = agg->group_keys[0].expr
            ? agg->group_keys[0].expr->ast_expr : NULL;

        if (gast == NULL)
            return NULL;
        if (gast->tag == CYP_AST_IDENT)
        {
            if (strcmp(((CypherAstIdent *) gast)->name, exp->src_var) != 0)
                return NULL;
        }
        else if (gast->tag == CYP_AST_PROP_ACCESS)
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *) gast;

            if (pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT ||
                strcmp(((CypherAstIdent *) pa->expr)->name,
                       exp->src_var) != 0 || pa->prop_name == NULL)
                return NULL;
            key_prop = pa->prop_name;
        }
        else if (gast->tag == CYP_AST_FUNC_CALL)
        {
            CypherAstFuncCall *kfc = (CypherAstFuncCall *) gast;

            if (kfc->func_name == NULL ||
                pg_strcasecmp(kfc->func_name, "id") != 0 ||
                kfc->distinct ||
                kfc->args.count != 1 || kfc->args.items[0] == NULL ||
                kfc->args.items[0]->tag != CYP_AST_IDENT ||
                strcmp(((CypherAstIdent *) kfc->args.items[0])->name,
                       exp->src_var) != 0)
                return NULL;
            key_is_id = true;
        }
        else
            return NULL;
    }

    /* Aggregates: counts of the hop's own variables only */
    for (j = 0; j < agg->agg_count; j++)
    {
        CypherAstNode *ast = agg->agg_items[j].expr
            ? agg->agg_items[j].expr->ast_expr : NULL;
        CypherAstFuncCall *fc;

        if (ast == NULL || ast->tag != CYP_AST_FUNC_CALL)
            return NULL;
        fc = (CypherAstFuncCall *) ast;
        if (pg_strcasecmp(fc->func_name, "count") != 0 ||
            fc->args.count != 1 || fc->args.items[0] == NULL ||
            fc->args.items[0]->tag != CYP_AST_IDENT)
            return NULL;
        {
            const char *an = ((CypherAstIdent *) fc->args.items[0])->name;
            bool is_dst = (strcmp(an, exp->dst_var) == 0);

            if (!is_dst && strcmp(an, "*") != 0 &&
                strcmp(an, exp->src_var) != 0 &&
                (exp->edge_var == NULL || strcmp(an, exp->edge_var) != 0))
                return NULL;
            if (fc->distinct)
            {
                /* DISTINCT dst only.  Under the NODE key the per-source
                 * set size is the answer; under a property key it is a
                 * SUM of per-source set sizes, exact exactly when no
                 * two sources share a key value -- the group server
                 * declines late when one does (a shared key would need
                 * a set union).  Shape b keeps the node-key rule
                 * (checked after the source shape below). */
                if (!is_dst)
                    return NULL;
                need_distinct = true;
            }
            else
                has_plain = true;
        }
    }

    /* The scope, graph and store gates every store-counting tier applies. */
    if (cypher_exec_scope_active(ctx) ||
        ctx->graph_id != 1 || !pdb_use_junction_fastpath())
        return NULL;
    /* Attach eagerly in a fresh backend: the type-clean proof lives in
     * the store, and a session that has not attached it would decline
     * every query silently. */
    if (!graph_store_ensure_loaded() || !fused_csr_edges_overlayable() ||
        !agg_touched_begin())
        return NULL;
    type_id = graph_store_get_edge_type_id(exp->edge_types[0]);
    if (type_id < 0)
        return NULL;

    want_dir = (exp->direction == CYP_REL_RIGHT) ? 0
             : (exp->direction == CYP_REL_LEFT)  ? 1 : -1;

    /* Destination label: implied by the endpoint proof, or checked per
     * neighbour against a type-clean label. */
    dst_label = (exp->dst_label_count == 1) ? exp->dst_labels[0]
                                            : exp->dst_label;
    if (dst_label != NULL &&
        !count_endpoint_label_implied(exp->edge_types[0],
                                      exp->direction != CYP_REL_LEFT,
                                      dst_label))
    {
        if (exp->direction == CYP_REL_BOTH)
            return NULL;    /* the proof side is ambiguous undirected */
        if (!graph_store_node_label_elidable(dst_label, &dst_tid))
            return NULL;
        dst_check = true;
    }
    nbr_idx_base = graph_store_neighbor_indices_base();
    ntypes = graph_store_node_type_ids_base();
    if (dst_check && (nbr_idx_base == NULL || ntypes == NULL))
        return NULL;

    /* Source shape */
    scan_shape = (scan != NULL &&
                  cypher_scan_keeps_label(scan) &&
                  scan->label_or_group_count == 0 &&
                  scan->label_count <= 1 &&
                  scan->label != NULL);
    if (scan_shape)
    {
        if (!graph_store_node_label_elidable(scan->label, &src_tid))
            return NULL;
        if (ntypes == NULL)
            return NULL;
    }
    else if (scan != NULL)
        return NULL;    /* a constrained scan: general executor */

    /* Distinct-under-a-property-key is served only from the label scan
     * (unique sources, mult 1); an executed input's multiplicities
     * would double per-source set sizes.  Mixed flavors decline too:
     * the property path collapses each pair to its DISTINCT degree, and
     * a plain count sharing the query would receive it (count(x) beside
     * count(DISTINCT x) would answer the distinct count). */
    if (need_distinct && key_prop != NULL && (!scan_shape || has_plain))
        return NULL;

    if (scan_shape)
    {
        int32 nnodes = graph_store_node_count();
        int32 idx;
        int   cap = 1024;

        pairs = palloc(sizeof(DegPair) * cap);
        if (agg_touched_n > 0) { pfree(pairs); return NULL; }   /* a whole-label scan cannot overlay */
        for (idx = 0; idx < nnodes; idx++)
        {
            int64 *nbrs; int16 *types; int64 *eids; int8 *dirs;
            int32 cnt; int64 base;
            int64 deg = 0, ddeg = 0;

            if ((idx & 0xFFFF) == 0)
                CHECK_FOR_INTERRUPTS();
            if (ntypes[idx] != src_tid)
                continue;
            agg_run_of_idx(idx);
            if (!graph_store_neighbor_run_at(idx, &nbrs, &types, &eids,
                                             &dirs, &cnt, &base))
            {
                pfree(pairs);
                return NULL;    /* store unusable mid-walk */
            }
            if (cnt == 0)
                continue;
            if (!degree_of_run(nbrs, types, dirs, base, cnt, type_id,
                               want_dir, idx,
                               need_distinct, dst_check, dst_tid,
                               nbr_idx_base, ntypes, &deg, &ddeg))
            {
                pfree(pairs);
                return NULL;
            }
            if (deg == 0)
                continue;
            if (npairs == cap)
            {
                cap *= 2;
                pairs = repalloc(pairs, sizeof(DegPair) * cap);
            }
            pairs[npairs].id = graph_store_node_id_at(idx);
            pairs[npairs].mult = 1;
            pairs[npairs].deg = deg;
            pairs[npairs].ddeg = ddeg;
            pairs[npairs].row_jb = (Datum) 0;
            pairs[npairs].nidx = idx;
            npairs++;
        }
    }
    else
    {
        /* Executed input: distinct sources with multiplicity, the
         * first row's datum kept for node-key output. */
        CypherResultSet *child_rs;
        int src_slot = cypher_var_table_lookup(ctx->vars, exp->src_var);
        HASHCTL hctl;
        HTAB *mult;
        typedef struct { int64 id; int64 n; int64 reuse; Datum jb; } SrcEntry;
        SrcEntry *se;
        HASH_SEQ_STATUS seq;

        if (src_slot < 0)
            return NULL;
        /* relationship uniqueness: the slots of the clause's hops below,
         * or a decline; a DISTINCT degree cannot subtract a reuse */
        if (!count_reuse_slots(exp, reuse_slots, &reuse_n, 8) ||
            (reuse_n > 0 && need_distinct))
            return NULL;
        child_rs = cypher_exec_plan(exp->base.child, ctx);
        if (child_rs == NULL || child_rs->row_count == 0)
        {
            graph_store_record_count_store();
            rs = palloc0(sizeof(CypherResultSet));
            cypher_rs_init(rs);
            return rs;
        }
        /* A bound destination is a constraint the degree cannot see --
         * the same guard as the chained count applies. */
        {
            int dslot = exp->dst_var
                ? cypher_var_table_lookup(ctx->vars, exp->dst_var) : -1;

            if (dslot >= 0)
                for (i = 0; i < child_rs->row_count; i++)
                    if (dslot < child_rs->rows[i].slot_count &&
                        !child_rs->rows[i].nulls[dslot])
                        return NULL;
        }
        memset(&hctl, 0, sizeof(hctl));
        hctl.keysize = sizeof(int64);
        hctl.entrysize = sizeof(SrcEntry);
        hctl.hcxt = CurrentMemoryContext;
        mult = hash_create("count_degree_src", 256, &hctl,
                           HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        for (i = 0; i < child_rs->row_count; i++)
        {
            CypherExecRow *row = &child_rs->rows[i];
            int64 sid;
            bool found;

            if (src_slot >= row->slot_count || row->nulls[src_slot] ||
                DatumGetPointer(row->values[src_slot]) == NULL ||
                !cypher_jsonb_get_field_int64(row->values[src_slot],
                                              PDB_KEY_SYS_ID, &sid))
                continue;
            se = hash_search(mult, &sid, HASH_ENTER, &found);
            if (!found)
            {
                se->n = 0;
                se->reuse = 0;
                se->jb = row->values[src_slot];
            }
            se->n++;
            if (reuse_n > 0)
            {
                int64 r = count_reuse_of_row(row, reuse_slots, reuse_n, sid,
                                             exp->edge_types[0], want_dir,
                                             dst_check, dst_tid, ntypes);

                if (r < 0)
                {
                    agg_hash_drop(mult);
                    return NULL;
                }
                se->reuse += r;
            }
        }
        npairs = 0;
        pairs = palloc(sizeof(DegPair) *
                       (hash_get_num_entries(mult) > 0
                        ? hash_get_num_entries(mult) : 1));
        hash_seq_init(&seq, mult);
        while ((se = hash_seq_search(&seq)) != NULL)
        {
            int64 *nbrs; int16 *types; int64 *eids; int8 *dirs;
            int32 cnt; int64 base;
            int64 deg = 0, ddeg = 0;
            int32 snidx;

            agg_run_of_id(se->id);
            if (!graph_store_get_neighbor_run(se->id, &nbrs, &types,
                                              &eids, &dirs, &cnt, &base))
                continue;   /* absent or edge-less: no group */
            snidx = graph_store_node_index(se->id);
            agg_touched_arrival(snidx);
            if (!degree_of_run(nbrs, types, dirs, base, cnt, type_id,
                               want_dir, snidx,
                               need_distinct,
                               dst_check, dst_tid, nbr_idx_base, ntypes,
                               &deg, &ddeg))
            {
                hash_seq_term(&seq);
                agg_hash_drop(mult);
                pfree(pairs);
                return NULL;
            }
            /* the matches a source's rows keep: its degree per row, less
             * the relationships those rows arrived by (folded into one
             * multiplicity, as every reader takes deg * mult) */
            if (se->reuse > 0)
            {
                deg = deg * se->n - se->reuse;
                se->n = 1;
            }
            if (deg == 0)
                continue;
            pairs[npairs].id = se->id;
            pairs[npairs].mult = se->n;
            pairs[npairs].deg = deg;
            pairs[npairs].ddeg = ddeg;
            pairs[npairs].row_jb = se->jb;
            pairs[npairs].nidx = snidx;
            npairs++;
        }
        agg_hash_drop(mult);
    }

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    if (npairs == 0)
    {
        if (agg_touched_hit) return NULL;
        graph_store_record_count_store();
        if (pairs)
            pfree(pairs);
        return rs;
    }

    if (key_prop == NULL)
    {
        if (agg_touched_hit) return NULL;
        graph_store_record_count_store();
        /* NODE key: one row per source.  With one count aggregate under
         * sort-on-count + limit, emit only the top k plus boundary ties
         * (the unchanged Sort/Limit above finishes).  The partitioned
         * row layout (see exec_aggregate) -- outputs at
         * [var_count, ...), var-slot dual writes for downstream
         * readers; a positional write into the var range would land in
         * another variable's slot. */
        int emit_n = npairs;
        int var_count = ctx->vars->count;
        int total_out = agg->group_count + agg->agg_count;
        int slot_count = var_count + total_out;
        int kslot = -1;

        kslot = agg_group_key_slot(agg, 0, ctx, var_count);

        if (agg->agg_count == 1 && agg->limit_hint > 0 &&
            agg->sort_hint_count > 0 &&
            agg->sort_hints[0].slot_index >= agg->group_count &&
            agg->limit_hint < npairs)
        {
            /* The plan's Sort/Limit above re-finishes (pre_sorted
             * stays unset), so the emission contract is a SUPERSET:
             * the k best by value plus every value-tie of the kth.  A
             * bounded selection finds the kth value and one partition
             * pass moves the superset to the front — no sort of every
             * source.  (k >= npairs emits the full set with no
             * ordering work: the superset is everything.) */
            bool asc = agg->sort_hints[0].ascending;
            int  k = agg->limit_hint;
            DegPair *best = palloc(sizeof(DegPair) * k);
            int   bn = 0;
            int64 kth;
            int   w = 0;

            deg_sort_distinct = need_distinct;
            deg_sort_asc = asc;
            for (i = 0; i < npairs; i++)
            {
                if ((i & 0xFFFF) == 0)
                    CHECK_FOR_INTERRUPTS();
                deg_pair_topk_insert(best, &bn, k, &pairs[i]);
            }
            kth = need_distinct ? best[k - 1].ddeg
                                : best[k - 1].deg * best[k - 1].mult;
            for (i = 0; i < npairs; i++)
            {
                int64 v = need_distinct ? pairs[i].ddeg
                                        : pairs[i].deg * pairs[i].mult;

                if (asc ? (v <= kth) : (v >= kth))
                {
                    DegPair tmp = pairs[w];

                    pairs[w] = pairs[i];
                    pairs[i] = tmp;
                    w++;
                }
            }
            emit_n = w;
            pfree(best);
        }

        /* Node datums: from the input rows (shape b) or one batched
         * fetch (shape a). */
        {
            HASHCTL jctl;
            HTAB *jb_by_id = NULL;
            typedef struct { int64 id; Datum jb; } JbEntry;

            /* The id key needs no node fetch at all — the walk
             * already holds every emitted pair's id. */
            if (scan_shape && !key_is_id)
            {
                StringInfoData sql;
                int ret;

                memset(&jctl, 0, sizeof(jctl));
                jctl.keysize = sizeof(int64);
                jctl.entrysize = sizeof(JbEntry);
                jctl.hcxt = CurrentMemoryContext;
                jb_by_id = hash_create("count_degree_jb", 1024, &jctl,
                                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                initStringInfo(&sql);
                appendStringInfoString(&sql,
                    "SELECT node_id, array_to_string(node_labels, ','), "
                    "properties FROM pdb_nodes WHERE node_id IN (");
                for (i = 0; i < emit_n; i++)
                {
                    if (i > 0)
                        appendStringInfoChar(&sql, ',');
                    appendStringInfo(&sql, "%lld", (long long) pairs[i].id);
                }
                appendStringInfoChar(&sql, ')');
                pdb_log_agg_sql("try_count_degree_pushdown", sql.data);
                ret = SPI_execute(sql.data, true, 0);
                pfree(sql.data);
                if (ret != SPI_OK_SELECT)
                {
                    pfree(pairs);
                    return NULL;
                }
                for (i = 0; i < (int) SPI_processed; i++)
                {
                    bool isnull, pnull;
                    int64 nid = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                            SPI_tuptable->tupdesc, 1, &isnull));
                    char *nl = SPI_getvalue(SPI_tuptable->vals[i],
                                            SPI_tuptable->tupdesc, 2);
                    Datum np = SPI_getbinval(SPI_tuptable->vals[i],
                                             SPI_tuptable->tupdesc, 3, &pnull);
                    JbEntry *je = hash_search(jb_by_id, &nid, HASH_ENTER, NULL);

                    je->jb = cypher_build_node_jsonb(nid, nl ? nl : "",
                                                     np, pnull);
                }
            }

            for (i = 0; i < emit_n; i++)
            {
                CypherExecRow out_row;
                Datum jb = pairs[i].row_jb;

                cypher_row_init(&out_row, slot_count);
                if (key_is_id)
                    jb = cypher_make_jsonb_int(pairs[i].id);
                else if (scan_shape)
                {
                    bool found;
                    JbEntry *je = hash_search(jb_by_id, &pairs[i].id,
                                              HASH_FIND, &found);

                    jb = found ? je->jb : (Datum) 0;
                }
                if (jb == (Datum) 0)
                    continue;   /* vanished between store and heap: skip */
                out_row.agg_output_base = var_count;
                out_row.agg_output_count = total_out;
                out_row.values[var_count] = jb;
                out_row.nulls[var_count] = false;
                if (kslot >= 0 && kslot < var_count)
                {
                    out_row.values[kslot] = jb;
                    out_row.nulls[kslot] = false;
                }
                for (j = 0; j < agg->agg_count; j++)
                {
                    CypherAstFuncCall *fc = (CypherAstFuncCall *)
                        agg->agg_items[j].expr->ast_expr;
                    int64 v = fc->distinct ? pairs[i].ddeg
                                           : pairs[i].deg * pairs[i].mult;
                    int target_slot = var_count + agg->group_count + j;

                    out_row.values[target_slot] = cypher_make_jsonb_int(v);
                    out_row.nulls[target_slot] = false;
                    if (agg->agg_items[j].alias)
                    {
                        int as = cypher_var_table_lookup(ctx->vars,
                                                         agg->agg_items[j].alias);

                        if (as >= 0 && as < var_count)
                        {
                            out_row.values[as] = out_row.values[target_slot];
                            out_row.nulls[as] = false;
                        }
                    }
                }
                cypher_rs_add_row(rs, &out_row);
            }
            if (jb_by_id)
                agg_hash_drop(jb_by_id);
        }
        pfree(pairs);
        return rs;
    }

    /* PROPERTY key: served by degree_prop_group_serve (the hot-column
     * arm or the batched-or-label-scan fetch arm, canonical keys,
     * ordered emission), which the grouped-meet tier shares.  For a
     * distinct count the server sums the DISTINCT degree (unique
     * sources, mult 1) and declines late when two nonzero sources
     * share a key. */
    if (need_distinct && key_prop != NULL)
        for (i = 0; i < npairs; i++)
        {
            pairs[i].deg = pairs[i].ddeg;
            pairs[i].mult = 1;
        }
    {
        CypherResultSet *out;

        out = degree_prop_group_serve(rs, agg, ctx, pairs, npairs, key_prop,
                                      scan_shape ? (scan->label_count == 1
                                                    ? scan->labels[0]
                                                    : scan->label) : NULL,
                                      scan_shape ? src_tid : (int16) -1,
                                      NULL, false,
                                      need_distinct && key_prop != NULL);
        /* A late decline (shared key, SPI failure) must not read as a
         * serve on the shared counter: tests that interleave reads and
         * writes assert on that counter. */
        if (agg_touched_hit) return NULL;
        if (out != NULL)
            graph_store_record_count_store();
        return out;
    }
}

/* Grouped meet.  Aggregate(one key o.prop, counts of the mid var or *)
 * over an anchored two-hop chain of single typed edges aggregates
 * DURING the walk -- per-far-node pair counts in a node hash -- then
 * hands the pairs to the shared group server, degree_prop_group_serve
 * (key resolution, canonical filter, ordered emission).  The chain
 * tier walks the same pairs and then materializes one row per pair
 * for the general executor, which costs several times the walk; this
 * tier never materializes a pair. */
static CypherResultSet *
try_grouped_meet_pushdown(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
    typedef struct MeetCnt { int64 id; int64 c; } MeetCnt;

    CypherPlanExpand *exp_o, *exp_t;
    CypherPlanScanNodes *scan;
    CypherPlanNode *n1, *n2, *n3;
    const char *key_prop = NULL;
    const char *ovar;
    int16 type_o, type_t;
    int8  dir_o, dir_t;
    int16 otid = -1, ttid = -1;
    int16 fetch_tid = -1;
    const char *fetch_label = NULL;
    char  filter_buf[96];
    const char *filter_canon = NULL;
    bool  filter_keep_equal = false;
    const int16 *ntypes;
    CypherResultSet *anchor_rs;
    CypherResultSet *rs;
    HTAB *cnt;
    HASHCTL hctl;
    DegPair *pairs;
    int npairs = 0;
    int i, j, aslot;

    if (!plexaridb_count_store_paths)
        return NULL;
    if (agg->group_count != 1 || agg->agg_count < 1)
        return NULL;
    n1 = agg->base.child;
    if (n1 == NULL || n1->tag != CYP_PLAN_EXPAND)
        return NULL;
    exp_o = (CypherPlanExpand *) n1;
    n2 = n1->child;
    if (n2 == NULL || n2->tag != CYP_PLAN_EXPAND)
        return NULL;
    exp_t = (CypherPlanExpand *) n2;
    n3 = n2->child;
    if (n3 == NULL || n3->tag != CYP_PLAN_SCAN_NODES)
        return NULL;
    scan = (CypherPlanScanNodes *) n3;

    if (exp_o->src_var == NULL || exp_o->dst_var == NULL ||
        exp_t->src_var == NULL || exp_t->dst_var == NULL ||
        strcmp(exp_o->src_var, exp_t->dst_var) != 0)
        return NULL;
    ovar = exp_o->dst_var;

    if (exp_o->edge_type_count != 1 || exp_t->edge_type_count != 1 ||
        exp_o->direction == CYP_REL_BOTH ||
        exp_t->direction == CYP_REL_BOTH ||
        exp_o->same_src_dst || exp_t->same_src_dst ||
        exp_o->path_slot >= 0 || exp_t->path_slot >= 0 ||
        exp_o->dst_inline_props || exp_t->dst_inline_props ||
        exp_t->dst_where_expr ||
        exp_o->edge_inline_props || exp_t->edge_inline_props ||
        exp_o->edge_where_expr || exp_t->edge_where_expr ||
        exp_o->dst_id_subquery_sql || exp_t->dst_id_subquery_sql ||
        exp_o->dst_id_subquery_sql_param_name ||
        exp_t->dst_id_subquery_sql_param_name ||
        exp_o->anti_join_count > 0 || exp_t->anti_join_count > 0 ||
        exp_o->triadic_src_var || exp_t->triadic_src_var ||
        exp_o->spatial_box || exp_t->spatial_box ||
        exp_o->sample_limit > 0 || exp_t->sample_limit > 0 ||
        exp_o->edge_already_bound || exp_t->edge_already_bound ||
        exp_o->dst_label_count > 1 || exp_t->dst_label_count > 1)
        return NULL;

    /* group key: ovar.prop (never the node-id alias) */
    {
        CypherAstNode *gast = agg->group_keys[0].expr
            ? agg->group_keys[0].expr->ast_expr : NULL;
        CypherAstPropAccess *pa;

        if (gast == NULL || gast->tag != CYP_AST_PROP_ACCESS)
            return NULL;
        pa = (CypherAstPropAccess *) gast;
        if (pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT ||
            strcmp(((CypherAstIdent *) pa->expr)->name, ovar) != 0 ||
            pa->prop_name == NULL ||
            strcmp(pa->prop_name, PDB_KEY_SYS_ID) == 0)
            return NULL;
        key_prop = pa->prop_name;
    }
    /* aggs: count(mid var), count(far var), or count(*); no DISTINCT */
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
        if (!is_count_star(ast))
        {
            if (!(fc->args.count == 1 &&
                  fc->args.items[0]->tag == CYP_AST_IDENT &&
                  (strcmp(((CypherAstIdent *) fc->args.items[0])->name,
                          exp_t->dst_var) == 0 ||
                   strcmp(((CypherAstIdent *) fc->args.items[0])->name,
                          ovar) == 0)))
                return NULL;
        }
    }
    /* pushed dst filter on the far hop: key_prop OP literal only */
    if (exp_o->dst_where_expr != NULL)
    {
        CypherAstNode *w = exp_o->dst_where_expr;
        CypherAstBinaryOp *bop;
        CypherAstPropAccess *pa;

        if (w->tag != CYP_AST_BINARY_OP)
            return NULL;
        bop = (CypherAstBinaryOp *) w;
        if (bop->op != CYP_OP_EQ && bop->op != CYP_OP_NEQ)
            return NULL;
        if (bop->left == NULL || bop->left->tag != CYP_AST_PROP_ACCESS)
            return NULL;
        pa = (CypherAstPropAccess *) bop->left;
        if (pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT ||
            strcmp(((CypherAstIdent *) pa->expr)->name, ovar) != 0 ||
            pa->prop_name == NULL ||
            strcmp(pa->prop_name, key_prop) != 0)
            return NULL;
        if (bop->right && bop->right->tag == CYP_AST_LITERAL_INT)
            snprintf(filter_buf, sizeof(filter_buf), "N:%lld",
                     (long long)
                     ((CypherAstLiteralInt *) bop->right)->value);
        else if (bop->right && bop->right->tag == CYP_AST_LITERAL_STRING)
        {
            CypherAstLiteralString *ls =
                (CypherAstLiteralString *) bop->right;

            if (strlen(ls->value) > sizeof(filter_buf) - 3)
                return NULL;
            snprintf(filter_buf, sizeof(filter_buf), "S:%s", ls->value);
        }
        else if (bop->right && bop->right->tag == CYP_AST_PARAM)
        {
            /* lit_normalize rewrites literals to _pdb_lit params for
             * plan-cache reuse -- resolve and canonicalize the same
             * way agg_group_key_append would. */
            JsonbValue v;

            if (!resolve_param_value(bop->right, &v))
                return NULL;
            if (v.type == jbvNumeric)
            {
                Datum trimmed = DirectFunctionCall1(numeric_trim_scale,
                                    NumericGetDatum(v.val.numeric));
                char *num = DatumGetCString(
                    DirectFunctionCall1(numeric_out, trimmed));

                if (strlen(num) > sizeof(filter_buf) - 3)
                {
                    pfree(num);
                    return NULL;
                }
                snprintf(filter_buf, sizeof(filter_buf), "N:%s", num);
                pfree(num);
            }
            else if (v.type == jbvString)
            {
                if (v.val.string.len > (int) sizeof(filter_buf) - 3)
                    return NULL;
                snprintf(filter_buf, sizeof(filter_buf), "S:%.*s",
                         v.val.string.len, v.val.string.val);
            }
            else
                return NULL;
        }
        else
            return NULL;
        filter_canon = filter_buf;
        filter_keep_equal = (bop->op == CYP_OP_EQ);
    }
    /* the scope, graph and store gates */
    if (cypher_exec_scope_active(ctx) ||
        !pdb_ctx_default_graph(ctx) ||
        !fused_csr_edges_overlayable() || !agg_touched_begin())
        return NULL;
    ntypes = graph_store_node_type_ids_base();
    if (ntypes == NULL)
        return NULL;
    type_t = graph_store_get_edge_type_id(exp_t->edge_types[0]);
    type_o = graph_store_get_edge_type_id(exp_o->edge_types[0]);
    if (type_t < 0 || type_o < 0)
        return NULL;
    dir_t = (exp_t->direction == CYP_REL_RIGHT) ? 0 : 1;
    dir_o = (exp_o->direction == CYP_REL_RIGHT) ? 0 : 1;
    {
        const char *lt = exp_t->dst_label_count == 1
            ? exp_t->dst_labels[0] : exp_t->dst_label;
        const char *lo = exp_o->dst_label_count == 1
            ? exp_o->dst_labels[0] : exp_o->dst_label;

        if (lt != NULL && !graph_store_node_label_elidable(lt, &ttid))
            return NULL;
        if (lo != NULL)
        {
            if (!graph_store_node_label_elidable(lo, &otid))
                return NULL;
            fetch_label = lo;
            fetch_tid = otid;
        }
    }
    /* anchored scans only: the walk cost scales with the anchor set */
    if (scan->variable == NULL ||
        (scan->node_id_filter < 0 && scan->inline_props == NULL &&
         scan->id_list_filter == NULL))
        return NULL;
    anchor_rs = cypher_exec_plan((CypherPlanNode *) scan, ctx);
    if (anchor_rs == NULL)
        return NULL;
    aslot = cypher_var_table_lookup(ctx->vars, scan->variable);
    if (aslot < 0)
        return NULL;

    memset(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int64);
    hctl.entrysize = sizeof(MeetCnt);
    hctl.hcxt = CurrentMemoryContext;
    cnt = hash_create("grouped_meet_counts", 4096, &hctl,
                      HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    for (i = 0; i < anchor_rs->row_count; i++)
    {
        int64 aid;
        int64 *nb1; int16 *ty1; int64 *e1; int8 *dr1; int32 c1; int64 b1;
        int32 k1;

        if (aslot >= anchor_rs->rows[i].slot_count ||
            anchor_rs->rows[i].nulls[aslot] ||
            DatumGetPointer(anchor_rs->rows[i].values[aslot]) == NULL)
            continue;
        if (!cypher_jsonb_get_field_int64(anchor_rs->rows[i].values[aslot],
                                          PDB_KEY_SYS_ID, &aid))
            continue;
        agg_run_of_id(aid);
        if (!graph_store_get_neighbor_run(aid, &nb1, &ty1, &e1, &dr1,
                                          &c1, &b1))
            continue;
        for (k1 = 0; k1 < c1; k1++)
        {
            int64 mid;
            int64 *nb2; int16 *ty2; int64 *e2; int8 *dr2; int32 c2;
            int64 b2;
            int32 k2;

            if ((k1 & 63) == 0)
                CHECK_FOR_INTERRUPTS();
            if (ty1[k1] != type_t || dr1[k1] != dir_t)
                continue;
            mid = GS_RUN_ID(nb1, b1, k1);
            if (agg_touched_n > 0) agg_touched_arrival(graph_store_node_index(mid));
            if (ttid >= 0)
            {
                int32 midx = graph_store_node_index(mid);

                if (midx < 0 || ntypes[midx] != ttid)
                    continue;
            }
            agg_run_of_id(mid);
            if (!graph_store_get_neighbor_run(mid, &nb2, &ty2, &e2, &dr2,
                                              &c2, &b2))
                continue;
            for (k2 = 0; k2 < c2; k2++)
            {
                int64 far;
                bool found;
                MeetCnt *mc;

                if (ty2[k2] != type_o || dr2[k2] != dir_o)
                    continue;
                /* Relationship uniqueness: the pattern's two rels must
                 * be DISTINCT edges when they are of one MATCH clause,
                 * which only ever collides when the far node is the
                 * anchor reached back over the same edge; across
                 * clauses a relationship may be bound again. */
                if (e2[k2] == e1[k1] &&
                    exp_o->pattern_seq == exp_t->pattern_seq)
                    continue;
                far = GS_RUN_ID(nb2, b2, k2);
                if (agg_touched_n > 0) agg_touched_arrival(graph_store_node_index(far));
                if (otid >= 0)
                {
                    int32 fx = graph_store_node_index(far);

                    if (fx < 0 || ntypes[fx] != otid)
                        continue;
                }
                mc = hash_search(cnt, &far, HASH_ENTER, &found);
                if (!found)
                    mc->c = 0;
                mc->c++;
            }
        }
    }

    {
        HASH_SEQ_STATUS seq;
        MeetCnt *mc;
        int n = (int) hash_get_num_entries(cnt);

        pairs = palloc(sizeof(DegPair) * (n > 0 ? n : 1));
        hash_seq_init(&seq, cnt);
        while ((mc = (MeetCnt *) hash_seq_search(&seq)) != NULL)
        {
            pairs[npairs].id = mc->id;
            pairs[npairs].mult = 1;
            pairs[npairs].deg = mc->c;
            pairs[npairs].ddeg = 0;
            pairs[npairs].row_jb = (Datum) 0;
            pairs[npairs].nidx = graph_store_node_index(mc->id);
            npairs++;
        }
        agg_hash_drop(cnt);
    }

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    if (agg_touched_hit) return NULL;
    graph_store_record_count_store();
    return degree_prop_group_serve(rs, agg, ctx, pairs, npairs, key_prop,
                                   fetch_label, fetch_tid,
                                   filter_canon, filter_keep_equal, false);
}

/* Two-hop pair counts.  count(*) over an anchored
 * (m)-[h1]-(x)-[h2]-(y) pattern is, under relationship uniqueness,
 *   sum over hop-1 edges r1:(m--x) of (deg_h2(x) - [r1 matches h2])
 * -- one anchor-run walk plus a degree read per neighbor, where
 * enumeration explodes on a single high-degree neighbor at hop 1.  At
 * hop 1 an undirected self-loop is one match; hop 2 reads degrees
 * through the exported wildcard degree_of_run (BOTH = out + in -
 * self/2); and the same-edge term is subtracted exactly when the
 * arriving edge satisfies hop 2 at x -- pair counting over adjacency
 * runs otherwise counts an edge re-entered as its own second hop. */
static CypherResultSet *
try_twohop_pair_count(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
    CypherPlanExpand *exp_y, *exp_x;
    CypherPlanScanNodes *scan;
    CypherPlanNode *n1, *n2, *n3;
    int16 t1 = -1, t2 = -1;     /* -1 = untyped */
    bool  dead_type = false;
    CypherRelDir d1, d2;
    CypherResultSet *anchor_rs;
    const int32 *nbr_idx_base;
    const int16 *ntypes;
    int64 total = 0;
    int i, j, aslot;

    if (!plexaridb_count_store_paths)
        return NULL;
    if (agg->group_count != 0 || agg->agg_count < 1)
        return NULL;
    n1 = agg->base.child;
    if (n1 == NULL || n1->tag != CYP_PLAN_EXPAND)
        return NULL;
    exp_y = (CypherPlanExpand *) n1;
    n2 = n1->child;
    if (n2 == NULL || n2->tag != CYP_PLAN_EXPAND)
        return NULL;
    exp_x = (CypherPlanExpand *) n2;
    n3 = n2->child;
    if (n3 == NULL || n3->tag != CYP_PLAN_SCAN_NODES)
        return NULL;
    scan = (CypherPlanScanNodes *) n3;

    if (exp_x->src_var == NULL || exp_x->dst_var == NULL ||
        exp_y->src_var == NULL ||
        strcmp(exp_y->src_var, exp_x->dst_var) != 0)
        return NULL;
    if (exp_x->edge_type_count > 1 || exp_y->edge_type_count > 1 ||
        exp_x->same_src_dst || exp_y->same_src_dst ||
        exp_x->path_slot >= 0 || exp_y->path_slot >= 0 ||
        exp_x->dst_label != NULL || exp_x->dst_label_count > 0 ||
        exp_y->dst_label != NULL || exp_y->dst_label_count > 0 ||
        exp_x->dst_inline_props || exp_y->dst_inline_props ||
        exp_x->dst_where_expr || exp_y->dst_where_expr ||
        exp_x->edge_inline_props || exp_y->edge_inline_props ||
        exp_x->edge_where_expr || exp_y->edge_where_expr ||
        exp_x->dst_id_subquery_sql || exp_y->dst_id_subquery_sql ||
        exp_x->dst_id_subquery_sql_param_name ||
        exp_y->dst_id_subquery_sql_param_name ||
        exp_x->anti_join_count > 0 || exp_y->anti_join_count > 0 ||
        exp_x->triadic_src_var || exp_y->triadic_src_var ||
        exp_x->spatial_box || exp_y->spatial_box ||
        exp_x->sample_limit > 0 || exp_y->sample_limit > 0 ||
        exp_x->edge_already_bound || exp_y->edge_already_bound)
        return NULL;
    /* aggs: count(*) / count(x) / count(y), never DISTINCT */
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
        if (!is_count_star(ast))
        {
            if (!(fc->args.count == 1 &&
                  fc->args.items[0]->tag == CYP_AST_IDENT &&
                  (strcmp(((CypherAstIdent *) fc->args.items[0])->name,
                          exp_x->dst_var) == 0 ||
                   (exp_y->dst_var != NULL &&
                    strcmp(((CypherAstIdent *) fc->args.items[0])->name,
                           exp_y->dst_var) == 0))))
                return NULL;
        }
    }
    /* the scope, graph and store gates */
    if (cypher_exec_scope_active(ctx) ||
        !pdb_ctx_default_graph(ctx) ||
        !fused_csr_edges_overlayable() || !agg_touched_begin())
        return NULL;
    if (exp_x->edge_type_count == 1)
    {
        t1 = graph_store_get_edge_type_id(exp_x->edge_types[0]);
        if (t1 < 0)
            dead_type = true;   /* the store holds no edge of the type: zero */
    }
    if (exp_y->edge_type_count == 1)
    {
        t2 = graph_store_get_edge_type_id(exp_y->edge_types[0]);
        if (t2 < 0)
            dead_type = true;
    }
    d1 = exp_x->direction;
    d2 = exp_y->direction;
    nbr_idx_base = graph_store_neighbor_indices_base();
    ntypes = graph_store_node_type_ids_base();
    if (d2 == CYP_REL_BOTH && nbr_idx_base == NULL)
        return NULL;    /* the BOTH degree needs the index surface */
    /* anchored scans only: the walk scales with the anchor set */
    if (scan->variable == NULL ||
        (scan->node_id_filter < 0 && scan->inline_props == NULL &&
         scan->id_list_filter == NULL))
        return NULL;
    anchor_rs = cypher_exec_plan((CypherPlanNode *) scan, ctx);
    if (anchor_rs == NULL)
        return NULL;
    aslot = cypher_var_table_lookup(ctx->vars, scan->variable);
    if (aslot < 0)
        return NULL;

    for (i = 0; !dead_type && i < anchor_rs->row_count; i++)
    {
        int64 aid;
        int64 *nb1; int16 *ty1; int64 *e1; int8 *dr1; int32 c1; int64 b1;
        int32 k1;

        if (aslot >= anchor_rs->rows[i].slot_count ||
            anchor_rs->rows[i].nulls[aslot] ||
            DatumGetPointer(anchor_rs->rows[i].values[aslot]) == NULL)
            continue;
        if (!cypher_jsonb_get_field_int64(anchor_rs->rows[i].values[aslot],
                                          PDB_KEY_SYS_ID, &aid))
            continue;
        agg_run_of_id(aid);
        if (!graph_store_get_neighbor_run(aid, &nb1, &ty1, &e1, &dr1,
                                          &c1, &b1))
            continue;
        for (k1 = 0; k1 < c1; k1++)
        {
            int64 x;
            int64 *nb2; int16 *ty2; int64 *e2v; int8 *dr2; int32 c2;
            int64 b2;
            int64 deg = 0, ddeg = 0;
            bool  r1_matches_h2;

            if ((k1 & 255) == 0)
                CHECK_FOR_INTERRUPTS();
            if (t1 >= 0 && ty1[k1] != t1)
                continue;
            if (d1 == CYP_REL_RIGHT && dr1[k1] != 0)
                continue;
            if (d1 == CYP_REL_LEFT && dr1[k1] != 1)
                continue;
            x = GS_RUN_ID(nb1, b1, k1);
            /* An undirected self-loop is ONE hop-1 match: skip its
             * in-half */
            if (d1 == CYP_REL_BOTH && dr1[k1] == 1 && x == aid)
                continue;
            agg_run_of_id(x);
            if (!graph_store_get_neighbor_run(x, &nb2, &ty2, &e2v, &dr2,
                                              &c2, &b2))
                continue;
            if (!degree_of_run(nb2, ty2, dr2, b2, c2, t2,
                               (int8) (d2 == CYP_REL_BOTH ? -1
                                       : d2 == CYP_REL_RIGHT ? 0 : 1),
                               graph_store_node_index(x),
                               false, false, 0,
                               nbr_idx_base, ntypes, &deg, &ddeg))
                return NULL;
            /* relationship uniqueness: subtract the arriving edge when
             * it satisfies hop 2 at x -- and only when the hops are of
             * one MATCH clause; across clauses a relationship may be
             * bound again.  Its direction bit flips across the edge; a
             * self-loop at the anchor carries both bits. */
            r1_matches_h2 = (exp_x->pattern_seq == exp_y->pattern_seq);
            if (t2 >= 0 && ty1[k1] != t2)
                r1_matches_h2 = false;
            if (r1_matches_h2 && d2 != CYP_REL_BOTH)
            {
                int8 dir_at_x = (x == aid) ? (int8) -1
                               : (dr1[k1] == 0 ? (int8) 1 : (int8) 0);
                int8 want = (d2 == CYP_REL_RIGHT) ? (int8) 0 : (int8) 1;

                if (dir_at_x >= 0 && dir_at_x != want)
                    r1_matches_h2 = false;
            }
            total += deg - (r1_matches_h2 ? 1 : 0);
        }
    }

    if (agg_touched_hit) return NULL;
    graph_store_record_count_store();
    return count_result_row(agg, ctx, total);
}

/* Does a prior trail edge (u -- v, direction bit bit_at_u in
 * u's run) count in the hop degree at the frontier y?  Incidence
 * first — the edge is only excludable where it is an entry; the bit
 * flips across the edge; a self-loop carries both bits.  The type
 * needs no check: every trail edge already passed the window's one
 * uniform type constraint. */
static inline bool
trail_prior_counts_at(int64 y, int64 u, int64 v, int8 bit_at_u, int8 want)
{
    int8 bit_at_y;

    if (y != u && y != v)
        return false;
    if (want < 0 || u == v)
        return true;
    bit_at_y = (y == u) ? bit_at_u : (int8) (1 - bit_at_u);
    return bit_at_y == want;
}

/* Exact-window trail counts.  count over an anchored -[*k..k]- with k
 * in {2,3} is, under relationship uniqueness, a degree sum over the
 * trails one hop SHORTER:
 *   trails(k) = sum over (k-1)-trails ending at y of
 *     ( deg_hop(y) - #{ prior trail edges counting in that degree } )
 * -- the last hop's fanout is never walked, so the work is the
 * (k-1)-trails, often orders of magnitude fewer than the k-trails.
 * An undirected self-loop is one match at every enumerated hop, the
 * frontier reads degrees through degree_of_run, and
 * try_twohop_pair_count's arriving-edge subtraction generalizes to the
 * whole trail prefix. */
static CypherResultSet *
try_trail_window_count(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
    CypherPlanVarExpand *vexp;
    CypherPlanScanNodes *scan;
    CypherPlanNode *n1, *n2;
    int16 t = -1;               /* -1 = untyped */
    bool  dead_type = false;
    int8  want;                 /* uniform per-hop bit; -1 = BOTH */
    int   depth;
    CypherResultSet *anchor_rs;
    const int32 *nbr_idx_base;
    const int16 *ntypes;
    int64 total = 0;
    int i, j, aslot;

    if (!plexaridb_count_store_paths)
        return NULL;
    if (agg->group_count != 0 || agg->agg_count < 1)
        return NULL;
    n1 = agg->base.child;
    if (n1 == NULL || n1->tag != CYP_PLAN_VAR_EXPAND)
        return NULL;
    vexp = (CypherPlanVarExpand *) n1;
    n2 = n1->child;
    if (n2 == NULL || n2->tag != CYP_PLAN_SCAN_NODES)
        return NULL;
    scan = (CypherPlanScanNodes *) n2;

    if (vexp->min_hops != vexp->max_hops ||
        (vexp->min_hops != 2 && vexp->min_hops != 3))
        return NULL;
    depth = vexp->min_hops;
    if (vexp->src_var == NULL || vexp->dst_var == NULL)
        return NULL;
    /* Bare expansion only: anything that constrains or observes the
     * interior rows must see them enumerated. */
    if (vexp->edge_type_count > 1 ||
        vexp->dst_label != NULL || vexp->dst_label_count > 0 ||
        vexp->target_node_id >= 0 ||
        vexp->dst_inline_props || vexp->dst_where_expr ||
        vexp->edge_inline_props || vexp->edge_where_expr ||
        vexp->node_filter_expr ||
        vexp->limit_hint > 0 ||
        vexp->path_var != NULL || vexp->path_slot >= 0 ||
        vexp->same_src_dst || vexp->dedup_dst_global ||
        vexp->path_semantics != 0 || vexp->shortest_mode != 0)
        return NULL;
    /* aggs: count(*) / count(dst) / count(edge list), never DISTINCT */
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
        if (!is_count_star(ast))
        {
            if (!(fc->args.count == 1 &&
                  fc->args.items[0]->tag == CYP_AST_IDENT &&
                  (strcmp(((CypherAstIdent *) fc->args.items[0])->name,
                          vexp->dst_var) == 0 ||
                   (vexp->edge_var != NULL &&
                    strcmp(((CypherAstIdent *) fc->args.items[0])->name,
                           vexp->edge_var) == 0))))
                return NULL;
        }
    }
    /* the scope, graph and store gates */
    if (cypher_exec_scope_active(ctx) ||
        !pdb_ctx_default_graph(ctx) ||
        !fused_csr_edges_overlayable() || !agg_touched_begin())
        return NULL;
    if (vexp->edge_type_count == 1)
    {
        t = graph_store_get_edge_type_id(vexp->edge_types[0]);
        if (t < 0)
            dead_type = true;   /* the store holds no edge of the type: zero */
    }
    want = (vexp->direction == CYP_REL_BOTH) ? (int8) -1
         : (vexp->direction == CYP_REL_RIGHT) ? (int8) 0 : (int8) 1;
    nbr_idx_base = graph_store_neighbor_indices_base();
    ntypes = graph_store_node_type_ids_base();
    if (want < 0 && nbr_idx_base == NULL)
        return NULL;    /* the BOTH degree needs the index surface */
    /* anchored scans only: the walk scales with the anchor set */
    if (scan->variable == NULL ||
        (scan->node_id_filter < 0 && scan->inline_props == NULL &&
         scan->id_list_filter == NULL))
        return NULL;
    anchor_rs = cypher_exec_plan((CypherPlanNode *) scan, ctx);
    if (anchor_rs == NULL)
        return NULL;
    aslot = cypher_var_table_lookup(ctx->vars, scan->variable);
    if (aslot < 0)
        return NULL;

    for (i = 0; !dead_type && i < anchor_rs->row_count; i++)
    {
        int64 aid;
        int64 *nb1; int16 *ty1; int64 *e1v; int8 *dr1; int32 c1; int64 b1;
        int32 k1;

        if (aslot >= anchor_rs->rows[i].slot_count ||
            anchor_rs->rows[i].nulls[aslot] ||
            DatumGetPointer(anchor_rs->rows[i].values[aslot]) == NULL)
            continue;
        if (!cypher_jsonb_get_field_int64(anchor_rs->rows[i].values[aslot],
                                          PDB_KEY_SYS_ID, &aid))
            continue;
        agg_run_of_id(aid);
        if (!graph_store_get_neighbor_run(aid, &nb1, &ty1, &e1v, &dr1,
                                          &c1, &b1))
            continue;
        for (k1 = 0; k1 < c1; k1++)
        {
            int64 x;

            if ((k1 & 255) == 0)
                CHECK_FOR_INTERRUPTS();
            if (t >= 0 && ty1[k1] != t)
                continue;
            if (want >= 0 && dr1[k1] != want)
                continue;
            x = GS_RUN_ID(nb1, b1, k1);
            /* An undirected self-loop is ONE hop match */
            if (want < 0 && dr1[k1] == 1 && x == aid)
                continue;
            if (depth == 2)
            {
                int64 *nbf; int16 *tyf; int64 *evf; int8 *drf;
                int32 cf; int64 bf;
                int64 deg = 0, ddeg = 0;

                agg_run_of_id(x);
                if (!graph_store_get_neighbor_run(x, &nbf, &tyf, &evf,
                                                  &drf, &cf, &bf))
                    continue;
                if (!degree_of_run(nbf, tyf, drf, bf, cf, t, want,
                                   graph_store_node_index(x),
                                   false, false, 0,
                                   nbr_idx_base, ntypes, &deg, &ddeg))
                    return NULL;
                total += deg
                    - (trail_prior_counts_at(x, aid, x, dr1[k1], want)
                       ? 1 : 0);
                continue;
            }
            /* depth 3: enumerate hop 2, degree-read hop 3 */
            {
                int64 *nb2; int16 *ty2; int64 *e2v; int8 *dr2;
                int32 c2; int64 b2;
                int32 k2;

                agg_run_of_id(x);
                if (!graph_store_get_neighbor_run(x, &nb2, &ty2, &e2v,
                                                  &dr2, &c2, &b2))
                    continue;
                for (k2 = 0; k2 < c2; k2++)
                {
                    int64 y;
                    int64 *nbf; int16 *tyf; int64 *evf; int8 *drf;
                    int32 cf; int64 bf;
                    int64 deg = 0, ddeg = 0;

                    if ((k2 & 255) == 0)
                        CHECK_FOR_INTERRUPTS();
                    if (t >= 0 && ty2[k2] != t)
                        continue;
                    if (want >= 0 && dr2[k2] != want)
                        continue;
                    y = GS_RUN_ID(nb2, b2, k2);
                    if (want < 0 && dr2[k2] == 1 && y == x)
                        continue;
                    if (e2v[k2] == e1v[k1])
                        continue;       /* trail: never re-walk e1 */
                    agg_run_of_id(y);
                    if (!graph_store_get_neighbor_run(y, &nbf, &tyf,
                                                      &evf, &drf,
                                                      &cf, &bf))
                        continue;
                    if (!degree_of_run(nbf, tyf, drf, bf, cf, t, want,
                                       graph_store_node_index(y),
                                       false, false, 0,
                                       nbr_idx_base, ntypes,
                                       &deg, &ddeg))
                        return NULL;
                    total += deg
                        - (trail_prior_counts_at(y, aid, x, dr1[k1],
                                                 want) ? 1 : 0)
                        - (trail_prior_counts_at(y, x, y, dr2[k2],
                                                 want) ? 1 : 0);
                }
            }
        }
    }

    pdb_log_agg_sql("trail_window_count", "(degree sum, no rows)");
    if (agg_touched_hit) return NULL;
    graph_store_record_count_store();
    return count_result_row(agg, ctx, total);
}

/* ============================================================================
 * Predicated distinct frontier.
 *
 * count(DISTINCT f) under ALL(x IN r WHERE pred) only needs
 * REACHABILITY over the qualifying-edge subgraph: walk the CSR level
 * by level, qualify each level's candidate edge ids with ONE SQL, and
 * step only through survivors.  The general executor enumerates every
 * trail and materializes every edge list to answer the same number.
 *
 * The predicate renderer below REPLACES the Filter, so it is strict:
 * it emits only forms whose SQL three-valued result provably equals
 * the Cypher evaluation (typeof-guarded comparisons, jsonb equality,
 * IS [NOT] NULL, AND/OR/NOT), and anything else returns false and the
 * tier declines.  The fail-soft pushdown renderer is deliberately not
 * reused: it drops clauses it cannot render, which is fine under a
 * residual Filter and wrong without one.
 * ============================================================================ */

/* One scalar literal, possibly lit-normalized into a _pdb_lit param. */
static bool
w102_scalar(CypherAstNode *n, JsonbValue *v)
{
    switch (n ? n->tag : CYP_AST_LITERAL_NULL)
    {
        case CYP_AST_LITERAL_INT:
            v->type = jbvNumeric;
            v->val.numeric = DatumGetNumeric(DirectFunctionCall1(
                int8_numeric,
                Int64GetDatum(((CypherAstLiteralInt *) n)->value)));
            return true;
        case CYP_AST_LITERAL_FLOAT:
            v->type = jbvNumeric;
            v->val.numeric =
                cypher_float_numeric(((CypherAstLiteralFloat *) n)->value);
            return true;
        case CYP_AST_LITERAL_STRING:
        {
            CypherAstLiteralString *ls = (CypherAstLiteralString *) n;

            v->type = jbvString;
            v->val.string.val = ls->value;
            v->val.string.len = (int) strlen(ls->value);
            return true;
        }
        case CYP_AST_LITERAL_BOOL:
            v->type = jbvBool;
            v->val.boolean = ((CypherAstLiteralBool *) n)->value;
            return true;
        case CYP_AST_PARAM:
            return resolve_param_value(n, v) &&
                   (v->type == jbvNumeric || v->type == jbvString ||
                    v->type == jbvBool);
        default:
            return false;
    }
}

/* x.prop with x the quantifier variable; writes the property name. */
static bool
w102_prop_of(CypherAstNode *n, const char *xvar, const char **prop_out)
{
    CypherAstPropAccess *pa;

    if (n == NULL || n->tag != CYP_AST_PROP_ACCESS)
        return false;
    pa = (CypherAstPropAccess *) n;
    if (pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT ||
        strcmp(((CypherAstIdent *) pa->expr)->name, xvar) != 0 ||
        pa->prop_name == NULL)
        return false;
    *prop_out = pa->prop_name;
    return true;
}

static bool
w102_render_pred(StringInfo sql, CypherAstNode *expr, const char *xvar,
                 const char *alias)
{
    check_stack_depth();

    if (expr == NULL)
        return false;
    if (expr->tag == CYP_AST_BINARY_OP)
    {
        CypherAstBinaryOp *bop = (CypherAstBinaryOp *) expr;
        const char *prop;
        JsonbValue  v;
        char       *qp, *numtxt;

        if (bop->op == CYP_OP_AND || bop->op == CYP_OP_OR)
        {
            appendStringInfoChar(sql, '(');
            if (!w102_render_pred(sql, bop->left, xvar, alias))
                return false;
            appendStringInfoString(sql,
                bop->op == CYP_OP_AND ? " AND " : " OR ");
            if (!w102_render_pred(sql, bop->right, xvar, alias))
                return false;
            appendStringInfoChar(sql, ')');
            return true;
        }
        if (bop->op != CYP_OP_EQ && bop->op != CYP_OP_NEQ &&
            bop->op != CYP_OP_LT && bop->op != CYP_OP_GT &&
            bop->op != CYP_OP_LTE && bop->op != CYP_OP_GTE)
            return false;
        if (!w102_prop_of(bop->left, xvar, &prop) ||
            !w102_scalar(bop->right, &v))
            return false;
        qp = quote_literal_cstr(prop);

        if (bop->op == CYP_OP_EQ || bop->op == CYP_OP_NEQ)
        {
            const char *cmp = (bop->op == CYP_OP_EQ) ? "=" : "<>";

            /* Cypher equality across types is FALSE (never null), and
             * null only for a missing/null property — exactly jsonb
             * equality for string/bool.  Numbers compare NUMERICALLY
             * (1 and 1.0 are one value though their texts differ),
             * with the mismatch arm pinned to FALSE/TRUE by hand. */
            if (v.type == jbvNumeric)
            {
                numtxt = DatumGetCString(DirectFunctionCall1(
                             numeric_out, NumericGetDatum(v.val.numeric)));
                appendStringInfo(sql,
                    "(CASE WHEN %s.properties->%s IS NULL THEN NULL "
                    "WHEN jsonb_typeof(%s.properties->%s) = 'number' "
                    "THEN (%s.properties->>%s)::numeric %s %s::numeric "
                    "ELSE %s END)",
                    alias, qp, alias, qp, alias, qp, cmp, quote_literal_cstr(numtxt),
                    bop->op == CYP_OP_EQ ? "FALSE" : "TRUE");
            }
            else if (v.type == jbvString)
                appendStringInfo(sql,
                    "(%s.properties->%s %s to_jsonb(%s::text))",
                    alias, qp, cmp,
                    quote_literal_cstr(pnstrdup(v.val.string.val,
                                                v.val.string.len)));
            else        /* bool */
                appendStringInfo(sql,
                    "(%s.properties->%s %s to_jsonb(%s))",
                    alias, qp, cmp, v.val.boolean ? "true" : "false");
            return true;
        }

        /* Order comparisons: Cypher yields NULL across types and for
         * missing properties; strings compare by code point (the row
         * evaluator's strcmp) = COLLATE "C". */
        {
            const char *cmp = (bop->op == CYP_OP_LT) ? "<"
                            : (bop->op == CYP_OP_GT) ? ">"
                            : (bop->op == CYP_OP_LTE) ? "<=" : ">=";

            if (v.type == jbvNumeric)
            {
                numtxt = DatumGetCString(DirectFunctionCall1(
                             numeric_out, NumericGetDatum(v.val.numeric)));
                appendStringInfo(sql,
                    "(CASE WHEN jsonb_typeof(%s.properties->%s) = 'number' "
                    "THEN (%s.properties->>%s)::numeric %s %s::numeric "
                    "ELSE NULL END)",
                    alias, qp, alias, qp, cmp, quote_literal_cstr(numtxt));
            }
            else if (v.type == jbvString)
                appendStringInfo(sql,
                    "(CASE WHEN jsonb_typeof(%s.properties->%s) = 'string' "
                    "THEN (%s.properties->>%s) COLLATE \"C\" %s %s "
                    "ELSE NULL END)",
                    alias, qp, alias, qp, cmp,
                    quote_literal_cstr(pnstrdup(v.val.string.val,
                                                v.val.string.len)));
            else
                return false;   /* ordered bool comparison: decline */
            return true;
        }
    }
    if (expr->tag == CYP_AST_UNARY_OP)
    {
        CypherAstUnaryOp *uop = (CypherAstUnaryOp *) expr;
        const char *prop;

        if (uop->op == CYP_UNARY_NOT)
        {
            /* SQL and Cypher share three-valued NOT, and every leaf
             * this renderer emits carries Cypher's exact truth value
             * (null included) — plain negation is sound. */
            appendStringInfoString(sql, "(NOT ");
            if (!w102_render_pred(sql, uop->operand, xvar, alias))
                return false;
            appendStringInfoChar(sql, ')');
            return true;
        }
        if ((uop->op == CYP_UNARY_IS_NULL ||
             uop->op == CYP_UNARY_IS_NOT_NULL) &&
            w102_prop_of(uop->operand, xvar, &prop))
        {
            appendStringInfo(sql, "((%s.properties->>%s) IS %s)",
                             alias,
                             quote_literal_cstr(prop),
                             uop->op == CYP_UNARY_IS_NULL ? "NULL"
                                                          : "NOT NULL");
            return true;
        }
        return false;
    }
    return false;
}

/* Which quantifier the frontier serves.  The walk is shared; only
 * edge-class policy differs (see try_predicated_frontier). */
typedef enum W102Quant
{
    W102_ALL,
    W102_ANY,
    W102_NONE,
    W102_SINGLE
} W102Quant;

/* Arrival bookkeeping for the anchor re-entry rule: per neighbor, up
 * to two DISTINCT arrival edge ids per class (two are enough — the
 * pair test never needs more).  e1/e2 hold the walk class (ALL: true,
 * NONE: false, ANY: any class); t1/t2 hold strictly-true arrivals and
 * f1/f2 strictly-false ones where the quantifier needs the split. */
typedef struct W102Arrival
{
    int64 node_id;              /* hash key */
    int64 e1;
    int64 e2;                   /* 0 = unset */
    int64 t1;
    int64 t2;
    int64 f1;
    int64 f2;
} W102Arrival;

typedef struct W102Seen
{
    int64 node_id;              /* hash key; presence = counted */
} W102Seen;

/* Record an edge into a distinct pair / test for a stored edge other
 * than the given one. */
static inline void
w102_pair_add(int64 *p1, int64 *p2, int64 e)
{
    if (*p1 == 0)
        *p1 = e;
    else if (*p2 == 0 && *p1 != e)
        *p2 = e;
}

static inline bool
w102_pair_has_other(int64 p1, int64 p2, int64 e)
{
    return (p1 != 0 && p1 != e) || (p2 != 0 && p2 != e);
}

/* ============================================================================
 * Classification in C over the store's hot edge-property pairs.
 *
 * When every AND term of the quantifier predicate is `x.prop OP
 * int-literal` on a hot-registered, clean edge property of the walk's
 * single type, one C pass classifies each candidate edge into
 * strictly-true / strictly-false / null: under a clean meta, absence
 * from the sorted pairs IS the missing property (Cypher null), and
 * presence is an exact int value.  Both class hashes fill in the one
 * pass, so SINGLE's second SPI round-trip disappears with the first.
 * Only predicates the SPI renderer also serves are attempted, so the
 * two arms answer identically by construction.
 * ============================================================================ */
/* W126NativePred / w126_compile_pred are shared with the trail emitter's
 * sole-reader verdicts (declared in cypher_exec.h). */
bool
w126_compile_pred(CypherAstNode *expr, const char *xvar, int16 etype_id,
                  W126NativePred *np)
{
    CypherAstBinaryOp *bop;
    const char *prop;
    JsonbValue  v;
    int64 lit;
    int   slot;

    check_stack_depth();

    if (expr == NULL || expr->tag != CYP_AST_BINARY_OP || etype_id < 0)
        return false;
    bop = (CypherAstBinaryOp *) expr;
    if (bop->op == CYP_OP_AND)
        return w126_compile_pred(bop->left, xvar, etype_id, np) &&
               w126_compile_pred(bop->right, xvar, etype_id, np);
    if (bop->op != CYP_OP_EQ && bop->op != CYP_OP_NEQ &&
        bop->op != CYP_OP_LT && bop->op != CYP_OP_GT &&
        bop->op != CYP_OP_LTE && bop->op != CYP_OP_GTE)
        return false;
    if (np->n >= W126_TERMS_MAX)
        return false;
    if (!w102_prop_of(bop->left, xvar, &prop) ||
        !w102_scalar(bop->right, &v))
        return false;
    /* integral int64 literals only: the pair values are exact ints
     * (a float literal keeps the SPI arm, whose numeric SQL is
     * already proven) */
    if (v.type != jbvNumeric)
        return false;
    {
        char *txt = DatumGetCString(DirectFunctionCall1(
            numeric_out, NumericGetDatum(v.val.numeric)));
        char *endp;
        long long ll = strtoll(txt, &endp, 10);
        bool  ok = (*endp == '\0');

        pfree(txt);
        if (!ok)
            return false;
        lit = (int64) ll;
    }
    slot = graph_store_hot_eprop_lookup(prop, etype_id);
    if (slot < 0)
        return false;       /* unregistered or dirty meta: SPI serves */
    if (!graph_store_hot_eprop_pairs(slot, &np->eids[np->n],
                                     &np->vals[np->n], &np->len[np->n]))
        return false;
    np->op[np->n] = (int) bop->op;
    np->cmp[np->n] = lit;
    np->n++;
    return true;
}

static inline int64
w126_ehot_find(const int64 *eids, int64 n, int64 eid)
{
    int64 lo = 0, hi = n - 1;

    while (lo <= hi)
    {
        int64 mid = lo + ((hi - lo) >> 1);

        if (eids[mid] == eid)
            return mid;
        if (eids[mid] < eid)
            lo = mid + 1;
        else
            hi = mid - 1;
    }
    return -1;
}

/* One pass, both classes: false dominates null dominates true (the
 * Cypher AND lattice); a null-classed edge lands in neither hash. */
static void
w126_classify_fill(const W126NativePred *np, const int64 *ids, int nids,
                   HTAB *qual_true, HTAB *qual_false)
{
    int i, t;

    for (i = 0; i < nids; i++)
    {
        bool any_null = false, any_false = false;
        bool found;

        if ((i & 0xFFFF) == 0)
            CHECK_FOR_INTERRUPTS();
        for (t = 0; t < np->n; t++)
        {
            int64 at = w126_ehot_find(np->eids[t], np->len[t], ids[i]);
            int64 v, c;
            bool  r = false;

            if (at < 0)
            {
                any_null = true;
                continue;
            }
            v = np->vals[t][at];
            /* the pairs carry SENTINEL entries for covered edges whose
             * value is missing/non-int — same null semantics as
             * absence (the chain family's check, shared) */
            if (v == PDB_HOT_PROP_SENTINEL)
            {
                any_null = true;
                continue;
            }
            c = np->cmp[t];
            switch (np->op[t])
            {
                case CYP_OP_EQ:  r = (v == c); break;
                case CYP_OP_NEQ: r = (v != c); break;
                case CYP_OP_LT:  r = (v < c);  break;
                case CYP_OP_GT:  r = (v > c);  break;
                case CYP_OP_LTE: r = (v <= c); break;
                case CYP_OP_GTE: r = (v >= c); break;
                default: break;
            }
            if (!r)
                any_false = true;
        }
        if (any_false)
        {
            if (qual_false)
                (void) hash_search(qual_false, &ids[i], HASH_ENTER,
                                   &found);
        }
        else if (!any_null)
        {
            if (qual_true)
                (void) hash_search(qual_true, &ids[i], HASH_ENTER,
                                   &found);
        }
    }
}

/* Qualify candidate edge ids against the rendered predicate: one SQL,
 * result loaded into a hash set.  Returns false on SPI failure. */
#define W102_QUALIFY_CHUNK 65536

static bool
w102_qualify(const int64 *ids, int nids, const char *pred_sql,
             CypherExecContext *ctx, HTAB *qual)
{
    int off;

    if (nids == 0)
        return true;
    /* Chunked — a deep level's candidate set runs to millions
     * of ids, and one IN-list of that size is neither parseable nor
     * plannable; each chunk is the same statement over a slice. */
    for (off = 0; off < nids; off += W102_QUALIFY_CHUNK)
    {
        StringInfoData sql;
        int    n = Min(W102_QUALIFY_CHUNK, nids - off);
        int    i;
        int    ret;
        uint64 r;

        initStringInfo(&sql);
        appendStringInfoString(&sql,
            "SELECT e.edge_id FROM pdb_edges e WHERE e.edge_id IN (");
        for (i = 0; i < n; i++)
            appendStringInfo(&sql, "%s%ld", i ? "," : "",
                             (long) ids[off + i]);
        appendStringInfo(&sql, ") AND (%s)", pred_sql);
        cypher_scope_clause_declined(&sql, "e", PDB_SCOPE_EDGE, ctx);

        pdb_log_agg_sql("predicated_frontier", sql.data);
        ret = SPI_execute(sql.data, true, 0);
        pfree(sql.data);
        if (ret != SPI_OK_SELECT)
        {
            SPI_freetuptable(SPI_tuptable);
            return false;
        }
        for (r = 0; r < SPI_processed; r++)
        {
            bool  isnull;
            int64 eid = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[r],
                                      SPI_tuptable->tupdesc, 1, &isnull));
            bool  found;

            if (!isnull)
                (void) hash_search(qual, &eid, HASH_ENTER, &found);
        }
        SPI_freetuptable(SPI_tuptable);
    }
    return true;
}

/* ============================================================================
 * The deep walk (levels 2..K) for the single-state quantifiers.
 *
 * ALL and NONE walk one class of edge, so reachability on the
 * classified subgraph IS trail-reachability for every destination
 * but the anchor (a shortest path is simple).  The anchor is decided
 * afterwards by the standard exact search for a closed trail of
 * length <= K through it, over edges the walk already classified:
 * undirected -- multi-source layered BFS from the anchor's neighbors
 * in G-a, each node labeled (root anchor-edge, layer); a qualifying
 * self-loop is length 1 (level 1 handles it), two distinct anchor
 * edges into one neighbor are length 2, and two DIFFERENT roots
 * meeting across an edge at layers d and d' close a cycle of length
 * d + d' + 3.  Directed -- BFS along the pattern's direction in G-a,
 * closing when a node at layer d owns a qualifying edge back to the
 * anchor (length d + 2).  At K = 2 this is exactly the arrivals-pair
 * rule of the two-level code, which stays verbatim for max <= 2.
 * ============================================================================ */
#define W127_DEEP_MAX 8

typedef struct W127Label
{
    int64 node_id;      /* hash key */
    int64 root;         /* the anchor edge this node was first reached from */
    int32 layer;        /* distance from that neighbor (0 = the neighbor) */
} W127Label;

/* Collect every type/dir-matching edge out of `nodes` to an unvisited
 * non-anchor node (the closed-trail search classifies the cross edges
 * it needs itself), classify the deduped ids into the class hashes,
 * then step to unvisited non-anchor destinations of the walk class.
 * Returns false on SPI failure.  *next/ *next_n receive the new
 * level's nodes. */
static bool
w127_expand_level(int64 aid, const int64 *nodes, int32 nn,
                  HTAB *visited, HTAB *qual, HTAB *qualf, HTAB *walk_class,
                  HTAB *resset, int16 t, int8 want,
                  bool use_native, const W126NativePred *np,
                  bool need_true, bool need_false,
                  const char *pred_sql, const char *predf_sql,
                  CypherExecContext *ctx, long budget, long *visited_n,
                  int64 **next, int32 *next_n)
{
    int64 *eids, *dsts, *uids;
    int32  cnt = 0, cap = 1024, ucount = 0;
    int32  i, k;
    HTAB  *cset;
    HASHCTL hctl;
    bool   found;

    eids = palloc(cap * sizeof(int64));
    dsts = palloc(cap * sizeof(int64));
    for (i = 0; i < nn; i++)
    {
        int64 *nb; int16 *ty; int64 *ev; int8 *dr; int32 c; int64 b;

        agg_run_of_id(nodes[i]);
        if (!graph_store_get_neighbor_run(nodes[i], &nb, &ty, &ev, &dr,
                                          &c, &b))
            continue;
        for (k = 0; k < c; k++)
        {
            if ((k & 255) == 0)
                CHECK_FOR_INTERRUPTS();
            if (t >= 0 && ty[k] != t)
                continue;
            if (want >= 0 && dr[k] != want)
                continue;
            if (want < 0 && dr[k] == 1 && GS_RUN_ID(nb, b, k) == nodes[i])
                continue;       /* undirected self-loop: one entry */
            /* Only an edge to an UNVISITED non-anchor node can
             * change the count, so only those classify (exact: an
             * edge is examined from its frontier endpoint once, and
             * by the time the other endpoint is frontier this one is
             * visited).  Re-entry is the closed-trail search's, which
             * classifies its own edges. */
            if (GS_RUN_ID(nb, b, k) == aid ||
                gs_hash_id(visited, GS_RUN_ID(nb, b, k), HASH_FIND, &found) != NULL)
                continue;
            if (cnt == cap)
            {
                cap *= 2;
                eids = repalloc(eids, cap * sizeof(int64));
                dsts = repalloc(dsts, cap * sizeof(int64));
            }
            eids[cnt] = ev[k];
            dsts[cnt] = GS_RUN_ID(nb, b, k);
            cnt++;
        }
    }
    /* dedup for classification (a parallel pair to one new node, or
     * the same edge seen from two frontier nodes) */
    MemSet(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int64);
    hctl.entrysize = sizeof(int64);
    hctl.hcxt = CurrentMemoryContext;
    cset = hash_create("w127_ids", 4096, &hctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    uids = palloc((cnt > 0 ? cnt : 1) * sizeof(int64));
    for (k = 0; k < cnt; k++)
    {
        bool f;

        (void) hash_search(cset, &eids[k], HASH_ENTER, &f);
        if (!f)
            uids[ucount++] = eids[k];
    }
    agg_hash_drop(cset);
    if (use_native)
        w126_classify_fill(np, uids, ucount,
                           need_true ? qual : NULL,
                           need_false ? qualf : NULL);
    else if ((need_true &&
              !w102_qualify(uids, ucount, pred_sql, ctx, qual)) ||
             (need_false &&
              !w102_qualify(uids, ucount, predf_sql, ctx, qualf)))
    {
        pfree(uids);
        pfree(eids);
        pfree(dsts);
        return false;
    }
    pfree(uids);

    *next = palloc((cnt > 0 ? cnt : 1) * sizeof(int64));
    *next_n = 0;
    for (k = 0; k < cnt; k++)
    {
        W102Arrival *ar;
        bool vfound;

        if (dsts[k] == aid)
            continue;           /* the closed-trail search owns re-entry */
        if (hash_search(walk_class, &eids[k], HASH_FIND, &found) == NULL)
            continue;
        ar = (W102Arrival *) hash_search(visited, &dsts[k], HASH_ENTER,
                                         &vfound);
        if (vfound)
            continue;
        ar->e1 = ar->e2 = 0;
        ar->t1 = ar->t2 = 0;
        ar->f1 = ar->f2 = 0;
        (void) hash_search(resset, &dsts[k], HASH_ENTER, &found);
        (*next)[(*next_n)++] = dsts[k];
        if (++(*visited_n) > budget)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("var-length traversal visited more than "
                            "plexaridb.cypher_max_visited_nodes (%d) "
                            "nodes; the result would be silently "
                            "incomplete",
                            plexaridb_cypher_max_visited_nodes)));
    }
    pfree(eids);
    pfree(dsts);
    return true;
}

/* The closed-trail search described above.  `level1` holds the
 * anchor's walk-class neighbors, whose arrivals entries carry their
 * distinct anchor edges (e1/e2).  The search classifies the edges it
 * examines ITSELF, lazily per layer, into a local class hash (the walk
 * classifies no cross edge between visited nodes); it stops at the
 * first hit, so on a graph with a short cycle through
 * the anchor that is the first layer.  Returns false on SPI failure
 * (the caller declines); *hit_out says whether a closed trail of
 * length <= K exists. */
static bool
w127_closed_trail(int64 aid, const int64 *level1, int32 n1,
                  HTAB *arrivals, bool class_false, int16 t, int8 want,
                  int K, bool use_native, const W126NativePred *np,
                  const char *class_sql, CypherExecContext *ctx,
                  bool *hit_out)
{
    HTAB   *labels, *lc, *lseen;
    HASHCTL hctl;
    int64  *cur, *next;
    int32   cn = 0, nn, i, k;
    int     d;
    bool    found;
    bool    hit = false;
    bool    ok = true;

    *hit_out = false;
    if (K < 2 || n1 == 0)
        return true;
    MemSet(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int64);
    hctl.entrysize = sizeof(W127Label);
    hctl.hcxt = CurrentMemoryContext;
    labels = hash_create("w127_labels", 1024, &hctl,
                         HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    MemSet(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int64);
    hctl.entrysize = sizeof(int64);
    hctl.hcxt = CurrentMemoryContext;
    lc = hash_create("w127_lclass", 1024, &hctl,
                     HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    lseen = hash_create("w127_lseen", 1024, &hctl,
                        HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    cur = palloc(n1 * sizeof(int64));
    for (i = 0; i < n1; i++)
    {
        W102Arrival *ar = (W102Arrival *)
            hash_search(arrivals, &level1[i], HASH_FIND, &found);
        W127Label *lb;
        bool lfound;

        if (ar == NULL)
            continue;
        if (want < 0 && ar->e2 != 0)
        {
            hit = true;         /* parallel pair: a closed trail of 2 */
            break;
        }
        lb = (W127Label *) hash_search(labels, &level1[i], HASH_ENTER,
                                       &lfound);
        if (lfound)
            continue;
        lb->root = ar->e1;
        lb->layer = 0;
        cur[cn++] = level1[i];
    }
    /* a node at layer d sits at depth d+1: a directed return from it
     * closes at length d+2, so layers through K-2 expand; the
     * undirected meeting keeps its own explicit d+d'+3 <= K check */
    for (d = 0; ok && !hit && cn > 0 && d + 2 <= K; d++)
    {
        int64 *ceid, *cy, *cx, *uids;
        int32  cc = 0, ccap = 1024, un = 0;
        int32  ncap = 1;

        /* pass 1: every type- and direction-matching edge out of this
         * layer */
        ceid = palloc(ccap * sizeof(int64));
        cy = palloc(ccap * sizeof(int64));
        cx = palloc(ccap * sizeof(int64));
        for (i = 0; i < cn; i++)
        {
            int64 x = cur[i];
            int64 *nb; int16 *ty; int64 *ev; int8 *dr; int32 c; int64 b;

            agg_run_of_id(x);
            if (!graph_store_get_neighbor_run(x, &nb, &ty, &ev, &dr,
                                              &c, &b))
                continue;
            for (k = 0; k < c; k++)
            {
                if ((k & 255) == 0)
                    CHECK_FOR_INTERRUPTS();
                if (t >= 0 && ty[k] != t)
                    continue;
                if (want >= 0 && dr[k] != want)
                    continue;
                if (want < 0 && dr[k] == 1 && GS_RUN_ID(nb, b, k) == x)
                    continue;
                if (GS_RUN_ID(nb, b, k) == x)
                    continue;   /* a self-loop never closes through a */
                if (cc == ccap)
                {
                    ccap *= 2;
                    ceid = repalloc(ceid, ccap * sizeof(int64));
                    cy = repalloc(cy, ccap * sizeof(int64));
                    cx = repalloc(cx, ccap * sizeof(int64));
                }
                ceid[cc] = ev[k];
                cy[cc] = GS_RUN_ID(nb, b, k);
                cx[cc] = x;
                cc++;
            }
        }
        /* classify the ids this search has not classified yet */
        uids = palloc((cc > 0 ? cc : 1) * sizeof(int64));
        for (k = 0; k < cc; k++)
        {
            bool f;

            (void) hash_search(lseen, &ceid[k], HASH_ENTER, &f);
            if (!f)
                uids[un++] = ceid[k];
        }
        if (use_native)
            w126_classify_fill(np, uids, un,
                               class_false ? NULL : lc,
                               class_false ? lc : NULL);
        else if (!w102_qualify(uids, un, class_sql, ctx, lc))
            ok = false;
        pfree(uids);

        /* pass 2: the labeling / meeting / return logic */
        next = palloc(ncap * sizeof(int64));
        nn = 0;
        for (k = 0; ok && !hit && k < cc; k++)
        {
            int64 x = cx[k], y = cy[k];
            W127Label *xl, *yl;
            bool lf;

            if (hash_search(lc, &ceid[k], HASH_FIND, &found) == NULL)
                continue;       /* out of class or null */
            xl = (W127Label *) hash_search(labels, &x, HASH_FIND, &found);
            if (xl == NULL)
                continue;
            if (y == aid)
            {
                /* directed: a qualifying edge back into the anchor
                 * closes a cycle of length d + 2 */
                if (want >= 0 && d + 2 <= K)
                    hit = true;
                continue;
            }
            yl = (W127Label *) hash_search(labels, &y, HASH_ENTER, &lf);
            if (!lf)
            {
                yl->root = xl->root;
                yl->layer = d + 1;
                if (nn == ncap)
                {
                    ncap *= 2;
                    next = repalloc(next, ncap * sizeof(int64));
                }
                next[nn++] = y;
            }
            else if (want < 0 && yl->root != xl->root &&
                     d + yl->layer + 3 <= K)
                hit = true;     /* two roots meet: a cycle through a */
        }
        pfree(ceid);
        pfree(cy);
        pfree(cx);
        pfree(cur);
        cur = next;
        cn = nn;
    }
    pfree(cur);
    agg_hash_drop(labels);
    agg_hash_drop(lc);
    agg_hash_drop(lseen);
    *hit_out = hit;
    return ok;
}

static CypherResultSet *
try_predicated_frontier(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
    CypherPlanFilter *filt;
    CypherPlanVarExpand *vexp;
    CypherPlanScanNodes *scan;
    CypherPlanNode *n1, *n2, *n3;
    CypherAstNode *fast;
    CypherAstQuantifiedExpr *q;
    bool  distinct;
    const char *arg;
    int16 t = -1;
    bool  dead_type = false;
    int8  want;
    W102Quant qk;
    bool  need_true, need_false;
    W126NativePred np;
    bool  use_native = false;
    StringInfoData pred;
    StringInfoData predf;
    CypherResultSet *anchor_rs;
    HTAB *resset, *qual, *qualf, *arrivals;
    HASHCTL hctl;
    int64 total;
    int   i, aslot;

    if (!plexaridb_count_store_paths)
        return NULL;
    if (!agg_is_single_count(agg, &distinct, &arg) || !distinct)
        return NULL;
    n1 = agg->base.child;
    if (n1 == NULL || n1->tag != CYP_PLAN_FILTER)
        return NULL;
    filt = (CypherPlanFilter *) n1;
    n2 = n1->child;
    if (n2 == NULL || n2->tag != CYP_PLAN_VAR_EXPAND)
        return NULL;
    vexp = (CypherPlanVarExpand *) n2;
    n3 = n2->child;
    if (n3 == NULL || n3->tag != CYP_PLAN_SCAN_NODES)
        return NULL;
    scan = (CypherPlanScanNodes *) n3;

    if (vexp->dst_var == NULL || strcmp(arg, vexp->dst_var) != 0)
        return NULL;
    if (vexp->edge_var == NULL)
        return NULL;
    /* Windows past two hops serve for the single-state quantifiers
     * (checked once the quantifier is known below) */
    if (vexp->min_hops > 1 ||
        vexp->max_hops < 1 || vexp->max_hops > W127_DEEP_MAX)
        return NULL;
    if (vexp->edge_type_count > 1 ||
        vexp->dst_label != NULL || vexp->dst_label_count > 0 ||
        vexp->target_node_id >= 0 ||
        vexp->dst_inline_props || vexp->dst_where_expr ||
        vexp->edge_inline_props || vexp->edge_where_expr ||
        vexp->node_filter_expr ||
        vexp->limit_hint > 0 ||
        vexp->path_var != NULL || vexp->path_slot >= 0 ||
        vexp->same_src_dst ||
        vexp->path_semantics != 0 || vexp->shortest_mode != 0)
        return NULL;
    /* the filter: ALL/ANY/NONE/SINGLE(x IN r WHERE <strict pred>) */
    fast = filt->predicate ? filt->predicate->ast_expr : NULL;
    if (fast == NULL || fast->tag != CYP_AST_QUANTIFIED_EXPR)
        return NULL;
    q = (CypherAstQuantifiedExpr *) fast;
    if (q->quantifier == NULL)
        return NULL;
    if (pg_strcasecmp(q->quantifier, "all") == 0)
        qk = W102_ALL;
    else if (pg_strcasecmp(q->quantifier, "any") == 0)
        qk = W102_ANY;
    else if (pg_strcasecmp(q->quantifier, "none") == 0)
        qk = W102_NONE;
    else if (pg_strcasecmp(q->quantifier, "single") == 0)
        qk = W102_SINGLE;
    else
        return NULL;
    /* ANY/SINGLE carry per-path state: a product-state BFS past depth
     * 2 can accept an edge-repeating path (a-e(true)-x-e-a-f-y), so
     * they keep the two-level envelope. */
    if (vexp->max_hops > 2 && qk != W102_ALL && qk != W102_NONE)
        return NULL;
    if (q->variable == NULL || q->list_expr == NULL ||
        q->list_expr->tag != CYP_AST_IDENT ||
        strcmp(((CypherAstIdent *) q->list_expr)->name,
               vexp->edge_var) != 0 ||
        q->where_expr == NULL)
        return NULL;
    initStringInfo(&pred);
    if (!w102_render_pred(&pred, q->where_expr, q->variable, "e"))
    {
        pfree(pred.data);
        return NULL;
    }
    /* Classes the walk needs.  The rendered predicate's three-valued
     * SQL result equals the Cypher evaluation (the strict renderer's
     * contract), so IS FALSE marks exactly the strictly-false edges. */
    need_true = (qk != W102_NONE);
    need_false = (qk == W102_NONE || qk == W102_SINGLE);
    initStringInfo(&predf);
    if (need_false)
        appendStringInfo(&predf, "(%s) IS FALSE", pred.data);
    /* the scope, graph and store gates */
    if (cypher_exec_scope_active(ctx) ||
        !pdb_ctx_default_graph(ctx) ||
        !fused_csr_edges_overlayable() || !agg_touched_begin())
        return NULL;
    if (vexp->edge_type_count == 1)
    {
        t = graph_store_get_edge_type_id(vexp->edge_types[0]);
        if (t < 0)
            dead_type = true;
    }
    /* Classification in C when the whole predicate compiles against
     * clean hot pairs of the walk's single type; every miss
     * keeps the SPI arm (untyped walks have no per-type pairs). */
    np.n = 0;
    use_native = (t >= 0) &&
        w126_compile_pred(q->where_expr, q->variable, t, &np);
    want = (vexp->direction == CYP_REL_BOTH) ? (int8) -1
         : (vexp->direction == CYP_REL_RIGHT) ? (int8) 0 : (int8) 1;
    /* anchored scans only */
    if (scan->variable == NULL ||
        (scan->node_id_filter < 0 && scan->inline_props == NULL &&
         scan->id_list_filter == NULL))
        return NULL;
    anchor_rs = cypher_exec_plan((CypherPlanNode *) scan, ctx);
    if (anchor_rs == NULL)
        return NULL;
    aslot = cypher_var_table_lookup(ctx->vars, scan->variable);
    if (aslot < 0)
        return NULL;

    MemSet(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int64);
    hctl.entrysize = sizeof(W102Seen);
    hctl.hcxt = CurrentMemoryContext;
    resset = hash_create("w102_result", 4096, &hctl,
                         HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    for (i = 0; i < anchor_rs->row_count; i++)
    {
        int64 aid;
        int64 *nb1; int16 *ty1; int64 *e1v; int8 *dr1; int32 c1; int64 b1;
        int32 k1;
        int64 *cand;            /* candidate edge ids, this level */
        int64 *cdst;            /* their destinations */
        int32 ccount, ccap;
        bool  anchor_in = false;
        bool  found;
        int64 *frontier;
        int32 fcount = 0;

        if (aslot >= anchor_rs->rows[i].slot_count ||
            anchor_rs->rows[i].nulls[aslot] ||
            DatumGetPointer(anchor_rs->rows[i].values[aslot]) == NULL)
            continue;
        if (!cypher_jsonb_get_field_int64(anchor_rs->rows[i].values[aslot],
                                          PDB_KEY_SYS_ID, &aid))
            continue;
        /* min-0 vacuous truth is per-quantifier: all([]) and none([])
         * are true, any([]) and single([]) are false. */
        if (vexp->min_hops == 0 && (qk == W102_ALL || qk == W102_NONE))
            anchor_in = true;
        if (dead_type)
        {
            if (anchor_in)
                (void) hash_search(resset, &aid, HASH_ENTER, &found);
            continue;
        }
        agg_run_of_id(aid);
        if (!graph_store_get_neighbor_run(aid, &nb1, &ty1, &e1v, &dr1,
                                          &c1, &b1))
            continue;

        MemSet(&hctl, 0, sizeof(hctl));
        hctl.keysize = sizeof(int64);
        hctl.entrysize = sizeof(int64);
        hctl.hcxt = CurrentMemoryContext;
        qual = hash_create("w102_qual", 1024, &hctl,
                           HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        qualf = hash_create("w102_qualf", 1024, &hctl,
                            HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        MemSet(&hctl, 0, sizeof(hctl));
        hctl.keysize = sizeof(int64);
        hctl.entrysize = sizeof(W102Arrival);
        hctl.hcxt = CurrentMemoryContext;
        arrivals = hash_create("w102_arrivals", 1024, &hctl,
                               HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

        /* ---- level 1: the anchor's run ---- */
        ccap = 64;
        cand = palloc(ccap * sizeof(int64));
        cdst = palloc(ccap * sizeof(int64));
        ccount = 0;
        for (k1 = 0; k1 < c1; k1++)
        {
            if ((k1 & 255) == 0)
                CHECK_FOR_INTERRUPTS();
            if (t >= 0 && ty1[k1] != t)
                continue;
            if (want >= 0 && dr1[k1] != want)
                continue;
            /* An undirected self-loop is ONE hop match */
            if (want < 0 && dr1[k1] == 1 && GS_RUN_ID(nb1, b1, k1) == aid)
                continue;
            if (ccount == ccap)
            {
                ccap *= 2;
                cand = repalloc(cand, ccap * sizeof(int64));
                cdst = repalloc(cdst, ccap * sizeof(int64));
            }
            cand[ccount] = e1v[k1];
            cdst[ccount] = GS_RUN_ID(nb1, b1, k1);
            ccount++;
        }
        if (use_native)
            w126_classify_fill(&np, cand, ccount,
                               need_true ? qual : NULL,
                               need_false ? qualf : NULL);
        else if ((need_true &&
             !w102_qualify(cand, ccount, pred.data, ctx, qual)) ||
            (need_false &&
             !w102_qualify(cand, ccount, predf.data, ctx, qualf)))
        {
            agg_hash_drop(qual);
            agg_hash_drop(qualf);
            agg_hash_drop(arrivals);
            agg_hash_drop(resset);
            pfree(pred.data);
            pfree(predf.data);
            return NULL;        /* the general executor serves */
        }
        frontier = palloc((ccount > 0 ? ccount : 1) * sizeof(int64));
        for (k1 = 0; k1 < ccount; k1++)
        {
            W102Arrival *ar;
            bool afound;
            bool in_true, in_false;
            bool walks, counts;

            in_true = need_true &&
                hash_search(qual, &cand[k1], HASH_FIND, &found) != NULL;
            in_false = need_false &&
                hash_search(qualf, &cand[k1], HASH_FIND, &found) != NULL;
            switch (qk)
            {
                case W102_ALL:
                    walks = counts = in_true;
                    break;
                case W102_NONE:
                    walks = counts = in_false;
                    break;
                case W102_ANY:
                    /* every edge extends a path; only true ones make
                     * a one-hop path count */
                    walks = true;
                    counts = in_true;
                    break;
                case W102_SINGLE:
                default:
                    /* a null edge makes the whole path null — prune */
                    walks = in_true || in_false;
                    counts = in_true;
                    break;
            }
            if (!walks && !counts)
                continue;
            /* the count is GLOBAL across anchors; the frontier is
             * per-anchor (a dst another anchor already counted still
             * expands for this one) — the arrivals hash doubles as
             * this anchor's visited set.  A walkable self-loop ENTERS
             * the frontier: for ANY/SINGLE a loop edge can supply the
             * witness a direct edge lacks (a-loop-a-e-x), so pruning
             * it here loses destinations (for ALL/NONE the extra
             * expansion changes nothing — every dst it reaches is
             * already served one hop shorter). */
            if (cdst[k1] == aid)
            {
                if (counts)
                    anchor_in = true;   /* one-hop self-loop path */
            }
            else if (counts)
                (void) hash_search(resset, &cdst[k1], HASH_ENTER,
                                   &found);
            if (walks)
            {
                ar = (W102Arrival *) hash_search(arrivals, &cdst[k1],
                                                 HASH_ENTER, &afound);
                if (!afound)
                {
                    ar->e1 = ar->e2 = 0;
                    ar->t1 = ar->t2 = 0;
                    ar->f1 = ar->f2 = 0;
                    frontier[fcount++] = cdst[k1];
                }
                w102_pair_add(&ar->e1, &ar->e2, cand[k1]);
                if (in_true)
                    w102_pair_add(&ar->t1, &ar->t2, cand[k1]);
                if (in_false)
                    w102_pair_add(&ar->f1, &ar->f2, cand[k1]);
            }
        }
        pfree(cand);
        pfree(cdst);

        /* ---- levels 2..K for ALL/NONE ---- */
        if (vexp->max_hops >= 3)
        {
            HTAB  *walk_class = (qk == W102_NONE) ? qualf : qual;
            int64 *cur = frontier;
            int32  cn = fcount;
            bool   cur_is_frontier = true;
            long   budget = (plexaridb_cypher_max_visited_nodes > 0)
                ? (long) plexaridb_cypher_max_visited_nodes : 4000000L;
            long   visited_n = fcount;
            int    level;
            bool   ok = true;

            for (level = 2; ok && level <= vexp->max_hops && cn > 0;
                 level++)
            {
                int64 *next = NULL;
                int32  nn = 0;

                ok = w127_expand_level(aid, cur, cn, arrivals, qual, qualf,
                                       walk_class, resset, t, want,
                                       use_native, &np, need_true,
                                       need_false, pred.data, predf.data,
                                       ctx, budget, &visited_n,
                                       &next, &nn);
                if (!cur_is_frontier)
                    pfree(cur);
                cur = next;
                cn = nn;
                cur_is_frontier = false;
            }
            if (cur != NULL && !cur_is_frontier)
                pfree(cur);
            if (!ok)
            {
                pfree(frontier);
                agg_hash_drop(qual);
                agg_hash_drop(qualf);
                agg_hash_drop(arrivals);
                agg_hash_drop(resset);
                pfree(pred.data);
                pfree(predf.data);
                return NULL;        /* the general executor serves */
            }
            if (!anchor_in)
            {
                bool ct_hit = false;

                if (!w127_closed_trail(aid, frontier, fcount, arrivals,
                                       qk == W102_NONE, t, want,
                                       vexp->max_hops, use_native, &np,
                                       qk == W102_NONE ? predf.data
                                                       : pred.data,
                                       ctx, &ct_hit))
                {
                    pfree(frontier);
                    agg_hash_drop(qual);
                    agg_hash_drop(qualf);
                    agg_hash_drop(arrivals);
                    agg_hash_drop(resset);
                    pfree(pred.data);
                    pfree(predf.data);
                    return NULL;    /* the general executor serves */
                }
                if (ct_hit)
                    anchor_in = true;
            }
        }
        /* ---- level 2 ---- */
        else if (vexp->max_hops == 2 && fcount > 0)
        {
            int32 f2;
            HTAB *cset;
            int64 *c2dst, *c2from;
            int64 *c2ids;
            int32 c2count = 0, c2cap = 256;
            int32 idcount = 0;

            MemSet(&hctl, 0, sizeof(hctl));
            hctl.keysize = sizeof(int64);
            hctl.entrysize = sizeof(int64);
            hctl.hcxt = CurrentMemoryContext;
            cset = hash_create("w102_l2ids", 4096, &hctl,
                               HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            c2ids = palloc(c2cap * sizeof(int64));
            c2dst = palloc(c2cap * sizeof(int64));
            c2from = palloc(c2cap * sizeof(int64));

            for (f2 = 0; f2 < fcount; f2++)
            {
                int64 x = frontier[f2];
                int64 *nb2; int16 *ty2; int64 *e2v; int8 *dr2;
                int32 c2; int64 b2;
                int32 k2;

                agg_run_of_id(x);
                if (!graph_store_get_neighbor_run(x, &nb2, &ty2, &e2v,
                                                  &dr2, &c2, &b2))
                    continue;
                for (k2 = 0; k2 < c2; k2++)
                {
                    int64 y;

                    if ((k2 & 255) == 0)
                        CHECK_FOR_INTERRUPTS();
                    if (t >= 0 && ty2[k2] != t)
                        continue;
                    if (want >= 0 && dr2[k2] != want)
                        continue;
                    y = GS_RUN_ID(nb2, b2, k2);
                    if (want < 0 && dr2[k2] == 1 && y == x)
                        continue;
                    /* a non-anchor self-loop is a real second hop for
                     * ANY/SINGLE (x uncounted via a false arrival can
                     * gain its witness from its own loop); for
                     * ALL/NONE any frontier x is already counted and
                     * the resset prune below drops it */
                    /* only NEW destinations and anchor re-entry matter */
                    if (y != aid &&
                        hash_search(resset, &y, HASH_FIND, &found) != NULL)
                        continue;
                    if (y == aid && anchor_in)
                        continue;
                    if (c2count == c2cap)
                    {
                        c2cap *= 2;
                        c2ids = repalloc(c2ids, c2cap * sizeof(int64));
                        c2dst = repalloc(c2dst, c2cap * sizeof(int64));
                        c2from = repalloc(c2from, c2cap * sizeof(int64));
                    }
                    c2ids[c2count] = e2v[k2];
                    c2dst[c2count] = y;
                    c2from[c2count] = x;
                    c2count++;
                }
            }
            /* dedup ids for the SQL (an edge between two frontier
             * nodes appears in both runs) */
            {
                int64 *uids = palloc((c2count > 0 ? c2count : 1)
                                     * sizeof(int64));
                int32 k;

                for (k = 0; k < c2count; k++)
                {
                    bool f;

                    if (qk == W102_ANY && c2dst[k] != aid)
                    {
                        W102Arrival *fa = (W102Arrival *)
                            hash_search(arrivals, &c2from[k],
                                        HASH_FIND, &found);

                        /* a witnessed source counts every step, so
                         * its non-re-entry edges need no class (only
                         * skipped occurrences stay out of the dedup
                         * set — the same edge from an unwitnessed
                         * source still qualifies) */
                        if (fa != NULL && fa->t1 != 0)
                            continue;
                    }
                    (void) hash_search(cset, &c2ids[k], HASH_ENTER, &f);
                    if (!f)
                        uids[idcount++] = c2ids[k];
                }
                if (use_native)
                    w126_classify_fill(&np, uids, idcount,
                                       need_true ? qual : NULL,
                                       need_false ? qualf : NULL);
                else if ((need_true &&
                     !w102_qualify(uids, idcount, pred.data, ctx,
                                   qual)) ||
                    (need_false &&
                     !w102_qualify(uids, idcount, predf.data, ctx,
                                   qualf)))
                {
                    agg_hash_drop(cset);
                    agg_hash_drop(qual);
                    agg_hash_drop(qualf);
                    agg_hash_drop(arrivals);
                    agg_hash_drop(resset);
                    pfree(pred.data);
                    pfree(predf.data);
                    return NULL;
                }
                pfree(uids);
            }
            {
                int32 k;

                for (k = 0; k < c2count; k++)
                {
                    W102Arrival *fa = (W102Arrival *)
                        hash_search(arrivals, &c2from[k], HASH_FIND,
                                    &found);
                    bool in_true, in_false;
                    bool counts2 = false;

                    if (fa == NULL)
                        continue;       /* not reachable: no arrival */
                    in_true = need_true &&
                        hash_search(qual, &c2ids[k], HASH_FIND,
                                    &found) != NULL;
                    in_false = need_false &&
                        hash_search(qualf, &c2ids[k], HASH_FIND,
                                    &found) != NULL;
                    if (c2dst[k] == aid)
                    {
                        /* re-entry: a return edge with a DISTINCT
                         * arrival edge completing the quantifier's
                         * acceptance */
                        switch (qk)
                        {
                            case W102_ALL:
                                if (in_true &&
                                    w102_pair_has_other(fa->e1, fa->e2,
                                                        c2ids[k]))
                                    anchor_in = true;
                                break;
                            case W102_NONE:
                                if (in_false &&
                                    w102_pair_has_other(fa->e1, fa->e2,
                                                        c2ids[k]))
                                    anchor_in = true;
                                break;
                            case W102_ANY:
                                /* witness on either edge of the pair */
                                if ((in_true &&
                                     w102_pair_has_other(fa->e1, fa->e2,
                                                         c2ids[k])) ||
                                    w102_pair_has_other(fa->t1, fa->t2,
                                                        c2ids[k]))
                                    anchor_in = true;
                                break;
                            case W102_SINGLE:
                            default:
                                /* exactly one true: the pair is one
                                 * true + one false */
                                if ((in_true &&
                                     w102_pair_has_other(fa->f1, fa->f2,
                                                         c2ids[k])) ||
                                    (in_false &&
                                     w102_pair_has_other(fa->t1, fa->t2,
                                                         c2ids[k])))
                                    anchor_in = true;
                                break;
                        }
                        continue;
                    }
                    switch (qk)
                    {
                        case W102_ALL:
                            counts2 = in_true;
                            break;
                        case W102_NONE:
                            counts2 = in_false;
                            break;
                        case W102_ANY:
                            counts2 = in_true || fa->t1 != 0;
                            break;
                        case W102_SINGLE:
                        default:
                            counts2 = (in_true && fa->f1 != 0) ||
                                      (in_false && fa->t1 != 0);
                            break;
                    }
                    if (counts2)
                        (void) hash_search(resset, &c2dst[k],
                                           HASH_ENTER, &found);
                }
            }
            agg_hash_drop(cset);
            pfree(c2ids);
            pfree(c2dst);
            pfree(c2from);
        }
        if (anchor_in)
            (void) hash_search(resset, &aid, HASH_ENTER, &found);
        pfree(frontier);
        agg_hash_drop(qual);
        agg_hash_drop(qualf);
        agg_hash_drop(arrivals);
    }

    total = hash_get_num_entries(resset);
    agg_hash_drop(resset);
    pfree(pred.data);
    pfree(predf.data);
    if (use_native)
        graph_store_record_native_eclass();
    pdb_log_agg_sql("predicated_frontier",
                    use_native ? "(filtered level walk, native class)"
                               : "(filtered level walk)");
    if (agg_touched_hit) return NULL;
    graph_store_record_count_store();
    return count_result_row(agg, ctx, total);
}

/* ============================================================================
 * Frontier co-tag grouping — invert the pipeline at the tag.
 *
 * The shape counts the other tags of posts that carry tag T and were
 * created by people within a few KNOWS hops of the anchor, for example:
 *   MATCH (p)-[:KNOWS*1..2]-(f)<-[:HAS_CREATOR]-(post)-[:HAS_TAG]->(t {name})
 *   WITH DISTINCT post ... MATCH (post)-[:HAS_TAG]->(other)
 *   RETURN other.name, count(post)
 * Run top-down (friends → their posts → keep those tagged T → group the
 * survivors' OTHER tags), it expands every frontier post to keep a small
 * fraction of them.  The tag knows its posts: walk T's incoming
 * run, probe each post's creator against the frontier hash, group
 * the survivors' outgoing tag runs in C, fetch names once, merge BY
 * NAME (the Cypher group key is the property), emit ordered.
 * ============================================================================ */

/* var.prop <> scalar — the strict NEQ arm shared by both filters. */
static bool
w103_prop_neq(CypherAstNode *expr, const char *var,
              const char **prop_out, JsonbValue *lit_out,
              CypherAstNode **rhs_out)
{
    CypherAstBinaryOp *bop;
    CypherAstPropAccess *pa;

    if (expr == NULL || expr->tag != CYP_AST_BINARY_OP)
        return false;
    bop = (CypherAstBinaryOp *) expr;
    if (bop->op != CYP_OP_NEQ)
        return false;
    if (bop->left == NULL || bop->left->tag != CYP_AST_PROP_ACCESS)
        return false;
    pa = (CypherAstPropAccess *) bop->left;
    if (pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT ||
        strcmp(((CypherAstIdent *) pa->expr)->name, var) != 0 ||
        pa->prop_name == NULL)
        return false;
    if (!w102_scalar(bop->right, lit_out))
        return false;
    *prop_out = pa->prop_name;
    *rhs_out = bop->right;
    return true;
}

/* One elidable label's clean type id; no label = -1 (no filter). */
static bool
w103_label_tid(const char *label, int16 *tid_out)
{
    *tid_out = -1;
    if (label == NULL)
        return true;
    return graph_store_node_label_elidable(label, tid_out);
}

typedef struct W103Group
{
    int64 node_id;              /* hash key: the group tag NODE */
    int64 cnt;
} W103Group;

typedef struct W103Name
{
    char  *name;
    int64  cnt;
} W103Name;

static CypherPlanAggregate *w103_sort_agg = NULL;

static int
w103_name_cmp(const void *pa, const void *pb)
{
    const W103Name *a = (const W103Name *) pa;
    const W103Name *b = (const W103Name *) pb;
    int j;

    for (j = 0; j < w103_sort_agg->sort_hint_count; j++)
    {
        CypherSortSpec *spec = &w103_sort_agg->sort_hints[j];
        int c;

        if (spec->slot_index >= w103_sort_agg->group_count)
            c = (a->cnt < b->cnt) ? -1 : (a->cnt > b->cnt) ? 1 : 0;
        else
            c = strcmp(a->name, b->name);
        if (c != 0)
            return spec->ascending ? c : -c;
    }
    return 0;
}

/* A projection item that hands `name` on unchanged: the bare variable
 * under its own name.  A tier that reads a chain of plan operators across
 * a WITH matches names on both sides of it; a rename or a computed item
 * makes the name above it another value, and the tier must decline. */
static bool
agg_item_passes(const CypherProjectItem *it, const char *name)
{
    CypherAstNode *e = it->expr ? it->expr->ast_expr : NULL;

    return name != NULL && e != NULL && e->tag == CYP_AST_IDENT &&
           strcmp(((CypherAstIdent *) e)->name, name) == 0 &&
           (it->alias == NULL || strcmp(it->alias, name) == 0);
}

static CypherResultSet *
try_frontier_cotag(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
    CypherPlanProject *prj_post;
    CypherPlanExpand *exp_grp, *exp_tag, *exp_cre;
    CypherPlanVarExpand *vexp;
    CypherPlanScanNodes *scan;
    CypherPlanNode *n;
    CypherAstNode *gk;
    CypherAstPropAccess *gpa;
    const char *gvar, *gprop;
    const char *gf_prop = NULL;         /* the group filter's prop */
    JsonbValue  gf_lit;
    CypherAstNode *gf_rhs = NULL;
    const char *ff_prop = NULL;         /* the frontier filter's prop */
    JsonbValue  ff_lit;
    CypherAstNode *ff_rhs = NULL;
    const char *post_var, *fvar;
    int16 t_knows = -1, t_creator = -1, t_tag = -1;
    int16 tid_person = -1, tid_post = -1, tid_grp = -1, tid_atag = -1;
    int   hot_slot = -1;
    PdbHotCol hot_col = {0};
    bool  ff_lit_is_int = false;
    int64 ff_lit_int = 0;
    const int16 *ntypes;
    CypherResultSet *anchor_rs;
    CypherResultSet *rs;
    HASHCTL hctl;
    HTAB *frontier = NULL;      /* result members (post creators probe) */
    HTAB *groups = NULL;
    HTAB *posts = NULL;
    int   i, aslot;

    if (!plexaridb_count_store_paths)
        return NULL;
    /* Aggregate: one property group key, one non-distinct count */
    if (agg->group_count != 1 || agg->agg_count != 1)
        return NULL;
    gk = agg->group_keys[0].expr ? agg->group_keys[0].expr->ast_expr : NULL;
    if (gk == NULL || gk->tag != CYP_AST_PROP_ACCESS)
        return NULL;
    gpa = (CypherAstPropAccess *) gk;
    if (gpa->expr == NULL || gpa->expr->tag != CYP_AST_IDENT ||
        gpa->prop_name == NULL)
        return NULL;
    gvar = ((CypherAstIdent *) gpa->expr)->name;
    gprop = gpa->prop_name;
    {
        CypherAstNode *ca = agg->agg_items[0].expr
            ? agg->agg_items[0].expr->ast_expr : NULL;
        CypherAstFuncCall *fc;

        if (ca == NULL || ca->tag != CYP_AST_FUNC_CALL)
            return NULL;
        fc = (CypherAstFuncCall *) ca;
        if (pg_strcasecmp(fc->func_name, "count") != 0 || fc->distinct)
            return NULL;
        if (!is_count_star(ca) &&
            !(fc->args.count == 1 &&
              fc->args.items[0]->tag == CYP_AST_IDENT))
            return NULL;        /* the ident is pinned to post_var below */
    }

    /* the pipeline, top-down */
    n = agg->base.child;
    if (n == NULL || n->tag != CYP_PLAN_EXPAND)
        return NULL;
    exp_grp = (CypherPlanExpand *) n;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_DISTINCT)
        return NULL;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_PROJECT)
        return NULL;
    prj_post = (CypherPlanProject *) n;
    if (prj_post->item_count != 1 || prj_post->return_star)
        return NULL;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_EXPAND)
        return NULL;
    exp_tag = (CypherPlanExpand *) n;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_EXPAND)
        return NULL;
    exp_cre = (CypherPlanExpand *) n;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_VAR_EXPAND)
        return NULL;
    vexp = (CypherPlanVarExpand *) n;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_SCAN_NODES)
        return NULL;
    scan = (CypherPlanScanNodes *) n;

    /* exp_grp: (post)-[:T]->(other), the group hop */
    if (exp_grp->src_var == NULL || exp_grp->dst_var == NULL ||
        strcmp(exp_grp->dst_var, gvar) != 0 ||
        exp_grp->direction != CYP_REL_RIGHT ||
        exp_grp->edge_type_count != 1 ||
        exp_grp->same_src_dst || exp_grp->path_slot >= 0 ||
        exp_grp->dst_label_count > 1 ||
        exp_grp->dst_inline_props || exp_grp->edge_inline_props ||
        exp_grp->edge_where_expr ||
        exp_grp->dst_id_subquery_sql ||
        exp_grp->dst_id_subquery_sql_param_name ||
        exp_grp->anti_join_count > 0 || exp_grp->triadic_src_var ||
        exp_grp->spatial_box ||
        exp_grp->sample_limit > 0 || exp_grp->edge_already_bound)
        return NULL;
    post_var = exp_grp->src_var;
    /* The WITH between hands the post on under its own name, so the name
     * the group hop reads is the binding the tag hop made. */
    if (!agg_item_passes(&prj_post->items[0], post_var))
        return NULL;
    if (exp_grp->dst_where_expr != NULL)
    {
        if (!w103_prop_neq(exp_grp->dst_where_expr, gvar,
                           &gf_prop, &gf_lit, &gf_rhs))
            return NULL;
        /* one name fetch serves both the key and the filter */
        if (strcmp(gf_prop, gprop) != 0)
            return NULL;
    }
    /* the count argument must be the deduped post (or star) */
    {
        CypherAstFuncCall *fc = (CypherAstFuncCall *)
            agg->agg_items[0].expr->ast_expr;

        if (!is_count_star((CypherAstNode *) fc) &&
            strcmp(((CypherAstIdent *) fc->args.items[0])->name,
                   post_var) != 0)
            return NULL;
    }

    /* exp_tag: (post)-[:T]->(anchor tag {name}), pins the post set */
    if (exp_tag->src_var == NULL || exp_tag->dst_var == NULL ||
        strcmp(exp_tag->src_var, post_var) != 0 ||
        exp_tag->direction != CYP_REL_RIGHT ||
        exp_tag->edge_type_count != 1 ||
        exp_tag->dst_inline_props == NULL ||
        exp_tag->dst_where_expr != NULL ||
        exp_tag->same_src_dst || exp_tag->path_slot >= 0 ||
        exp_tag->dst_label_count > 1 ||
        exp_tag->edge_inline_props || exp_tag->edge_where_expr ||
        exp_tag->dst_id_subquery_sql ||
        exp_tag->dst_id_subquery_sql_param_name ||
        exp_tag->anti_join_count > 0 || exp_tag->triadic_src_var ||
        exp_tag->spatial_box ||
        exp_tag->sample_limit > 0 || exp_tag->edge_already_bound)
        return NULL;

    /* exp_cre: (f)<-[:T]-(post) — the creator hop, LEFT from f */
    if (exp_cre->src_var == NULL || exp_cre->dst_var == NULL ||
        strcmp(exp_cre->dst_var, post_var) != 0 ||
        exp_cre->direction != CYP_REL_LEFT ||
        exp_cre->edge_type_count != 1 ||
        exp_cre->dst_inline_props || exp_cre->dst_where_expr ||
        exp_cre->same_src_dst || exp_cre->path_slot >= 0 ||
        exp_cre->dst_label_count > 1 ||
        exp_cre->edge_inline_props || exp_cre->edge_where_expr ||
        exp_cre->dst_id_subquery_sql ||
        exp_cre->dst_id_subquery_sql_param_name ||
        exp_cre->anti_join_count > 0 || exp_cre->triadic_src_var ||
        exp_cre->spatial_box ||
        exp_cre->sample_limit > 0 || exp_cre->edge_already_bound)
        return NULL;
    fvar = exp_cre->src_var;

    /* vexp: the frontier window */
    if (vexp->dst_var == NULL || strcmp(vexp->dst_var, fvar) != 0 ||
        vexp->min_hops > 1 ||
        (vexp->max_hops != 1 && vexp->max_hops != 2) ||
        vexp->edge_type_count != 1 ||
        vexp->dst_label_count > 1 ||
        vexp->target_node_id >= 0 ||
        vexp->dst_inline_props ||
        vexp->edge_inline_props || vexp->edge_where_expr ||
        vexp->node_filter_expr ||
        vexp->limit_hint > 0 ||
        vexp->path_var != NULL || vexp->path_slot >= 0 ||
        vexp->same_src_dst ||
        vexp->path_semantics != 0 || vexp->shortest_mode != 0)
        return NULL;
    if (vexp->dst_where_expr != NULL &&
        !w103_prop_neq(vexp->dst_where_expr, fvar,
                       &ff_prop, &ff_lit, &ff_rhs))
        return NULL;

    /* the scope, graph and store gates */
    if (cypher_exec_scope_active(ctx) ||
        !pdb_ctx_default_graph(ctx) ||
        !fused_csr_edges_overlayable() || !agg_touched_begin() ||
        !native_hot_epoch_fresh())      /* the hot column it reads */
        return NULL;
    /* types and labels the store can prove */
    t_knows = graph_store_get_edge_type_id(vexp->edge_types[0]);
    t_creator = graph_store_get_edge_type_id(exp_cre->edge_types[0]);
    t_tag = graph_store_get_edge_type_id(exp_tag->edge_types[0]);
    if (strcmp(exp_grp->edge_types[0], exp_tag->edge_types[0]) != 0)
        return NULL;            /* one tag type binds posts to tags */
    if (t_knows < 0 || t_creator < 0 || t_tag < 0)
        return NULL;
    /* Same-path sibling-rel exclusion (openCypher TCK Match4, scenario
     * 7) attaches to the var-length segment for the pattern's OTHER
     * rels; with the KNOWS type disjoint from both, an excluded edge can
     * never be a KNOWS edge and the exclusion is vacuous.  Shared types
     * keep the general executor. */
    if (vexp->sibling_rel_slot_count > 0 &&
        (t_knows == t_creator || t_knows == t_tag))
        return NULL;            /* types the store never saw: the
                                 * general executor answers the empty
                                 * result cheaply */
    /* The creator and the tag hops of one clause, of one type, could bind
     * one relationship, which the walk never excludes. */
    if (t_creator == t_tag && exp_cre->pattern_seq == exp_tag->pattern_seq)
        return NULL;
    if (!w103_label_tid((vexp->dst_label_count == 1)
                        ? vexp->dst_labels[0] : vexp->dst_label,
                        &tid_person) ||
        !w103_label_tid((exp_cre->dst_label_count == 1)
                        ? exp_cre->dst_labels[0] : exp_cre->dst_label,
                        &tid_post) ||
        !w103_label_tid((exp_grp->dst_label_count == 1)
                        ? exp_grp->dst_labels[0] : exp_grp->dst_label,
                        &tid_grp) ||
        !w103_label_tid((exp_tag->dst_label_count == 1)
                        ? exp_tag->dst_labels[0] : exp_tag->dst_label,
                        &tid_atag))
        return NULL;
    ntypes = graph_store_node_type_ids_base();
    if (ntypes == NULL &&
        (tid_person >= 0 || tid_post >= 0 || tid_grp >= 0 || tid_atag >= 0))
        return NULL;
    /* the frontier exclusion needs a CLEAN hot column */
    if (ff_prop != NULL)
    {
        if (tid_person < 0)
            return NULL;        /* the column is per node type */
        hot_slot = graph_store_hot_prop_lookup(ff_prop, tid_person);
        if (hot_slot < 0)
            return NULL;
        if (!graph_store_hot_prop_col(hot_slot, &hot_col))
            return NULL;
        if (ff_lit.type == jbvNumeric)
        {
            char *txt = DatumGetCString(DirectFunctionCall1(
                            numeric_out, NumericGetDatum(ff_lit.val.numeric)));

            if (strchr(txt, '.') == NULL && strchr(txt, 'e') == NULL &&
                strchr(txt, 'E') == NULL)
            {
                ff_lit_is_int = true;
                ff_lit_int = strtoll(txt, NULL, 10);
            }
            pfree(txt);
        }
    }
    /* anchored scans only */
    if (scan->variable == NULL ||
        (scan->node_id_filter < 0 && scan->inline_props == NULL &&
         scan->id_list_filter == NULL))
        return NULL;
    /* the direction bit for the frontier walk */
    {
        int8 want = (vexp->direction == CYP_REL_BOTH) ? (int8) -1
                  : (vexp->direction == CYP_REL_RIGHT) ? (int8) 0 : (int8) 1;

        anchor_rs = cypher_exec_plan((CypherPlanNode *) scan, ctx);
        if (anchor_rs == NULL)
            return NULL;
        aslot = cypher_var_table_lookup(ctx->vars, scan->variable);
        if (aslot < 0)
            return NULL;

        MemSet(&hctl, 0, sizeof(hctl));
        hctl.keysize = sizeof(int64);
        hctl.entrysize = sizeof(W102Seen);
        hctl.hcxt = CurrentMemoryContext;
        frontier = hash_create("w103_frontier", 32768, &hctl,
                               HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

        for (i = 0; i < anchor_rs->row_count; i++)
        {
            int64 aid;
            int64 *nb1; int16 *ty1; int64 *e1v; int8 *dr1;
            int32 c1; int64 b1; int32 *cx1 = NULL;
            int32 k1;
            bool  anchor_in = false;
            bool  found;
            int64 *lvl1;
            int32  l1count = 0;
            HTAB  *arrivals;

            if (aslot >= anchor_rs->rows[i].slot_count ||
                anchor_rs->rows[i].nulls[aslot] ||
                DatumGetPointer(anchor_rs->rows[i].values[aslot]) == NULL)
                continue;
            if (!cypher_jsonb_get_field_int64(
                    anchor_rs->rows[i].values[aslot], PDB_KEY_SYS_ID, &aid))
                continue;
            if (vexp->min_hops == 0)
                anchor_in = true;
            /* every run below is read under the view (a touched
             * node's copy of the band), where a touched node declined */
            if (!graph_store_get_neighbor_band_view(aid, t_knows, (int8) want, &nb1, &ty1,
                                                    &e1v, &dr1, &c1, &b1, &cx1))
                continue;

            MemSet(&hctl, 0, sizeof(hctl));
            hctl.keysize = sizeof(int64);
            hctl.entrysize = sizeof(W102Arrival);
            hctl.hcxt = CurrentMemoryContext;
            arrivals = hash_create("w103_arrivals", 1024, &hctl,
                                   HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            lvl1 = palloc((c1 > 0 ? c1 : 1) * sizeof(int64));

            for (k1 = 0; k1 < c1; k1++)
            {
                W102Arrival *ar;
                bool afound;
                int64 x;

                if ((k1 & 255) == 0)
                    CHECK_FOR_INTERRUPTS();
                if (ty1[k1] != t_knows)
                    continue;
                if (want >= 0 && dr1[k1] != want)
                    continue;
                x = GS_RUN_ID(nb1, b1, k1);
                if (want < 0 && dr1[k1] == 1 && x == aid)
                    continue;   /* one match per undirected loop */
                if (x == aid)
                {
                    anchor_in = true;   /* qualifying self-loop */
                    continue;
                }
                ar = (W102Arrival *) hash_search(arrivals, &x,
                                                 HASH_ENTER, &afound);
                if (!afound)
                {
                    ar->e1 = e1v[k1];
                    ar->e2 = 0;
                    lvl1[l1count++] = x;
                }
                else if (ar->e2 == 0 && ar->e1 != e1v[k1])
                    ar->e2 = e1v[k1];
            }
            /* level-1 members join the RESULT if the label admits them;
             * they EXPAND regardless (path interiors are unlabeled) */
            for (k1 = 0; k1 < l1count; k1++)
            {
                int64 x = lvl1[k1];
                int32 xi = graph_store_node_index(x);
                agg_touched_arrival(xi);
                if (xi < 0)
                    agg_touched_hit = true;     /* written since the build:
                                                 * no type or exclusion column here */

                if (xi >= 0 &&
                    (tid_person < 0 || ntypes[xi] == tid_person))
                    (void) hash_search(frontier, &x, HASH_ENTER, &found);
            }
            if (vexp->max_hops == 2)
            {
                for (k1 = 0; k1 < l1count; k1++)
                {
                    int64 x = lvl1[k1];
                    int64 *nb2; int16 *ty2; int64 *e2v; int8 *dr2;
                    int32 c2; int64 b2; int32 *cx2 = NULL;
                    int32 k2;
                    W102Arrival *ar;
                    bool afound;

                    if (!graph_store_get_neighbor_band_view(x, t_knows, (int8) want, &nb2, &ty2,
                                                            &e2v, &dr2, &c2, &b2, &cx2))
                        continue;
                    ar = (W102Arrival *) hash_search(arrivals, &x,
                                                     HASH_FIND, &afound);
                    for (k2 = 0; k2 < c2; k2++)
                    {
                        int64 y;
                        int32 yi;

                        if ((k2 & 255) == 0)
                            CHECK_FOR_INTERRUPTS();
                        if (ty2[k2] != t_knows)
                            continue;
                        if (want >= 0 && dr2[k2] != want)
                            continue;
                        y = GS_RUN_ID(nb2, b2, k2);
                        if (want < 0 && dr2[k2] == 1 && y == x)
                            continue;
                        if (y == x)
                            continue;
                        if (y == aid)
                        {
                            /* anchor re-entry: a distinct return */
                            if (!anchor_in && ar != NULL &&
                                (ar->e2 != 0 || ar->e1 != e2v[k2]))
                                anchor_in = true;
                            continue;
                        }
                        yi = graph_store_node_index(y);
                        agg_touched_arrival(yi);
                        if (yi < 0)
                            agg_touched_hit = true;     /* as at level 1 */
                        if (yi >= 0 &&
                            (tid_person < 0 || ntypes[yi] == tid_person))
                            (void) hash_search(frontier, &y,
                                               HASH_ENTER, &found);
                    }
                }
            }
            if (anchor_in)
            {
                int32 ai = graph_store_node_index(aid);
                agg_touched_arrival(ai);

                if (ai >= 0 &&
                    (tid_person < 0 || ntypes[ai] == tid_person))
                    (void) hash_search(frontier, &aid, HASH_ENTER,
                                       &found);
            }
            pfree(lvl1);
            agg_hash_drop(arrivals);
        }
    }

    /* frontier exclusion: hot-column reads; SENTINEL members are
     * ambiguous (missing = Cypher null = drop; non-numeric = Cypher
     * true = keep) and resolve through ONE batched jsonb SQL */
    if (ff_prop != NULL && hash_get_num_entries(frontier) > 0)
    {
        HASH_SEQ_STATUS seq;
        W102Seen *m;
        int64 *drop;
        int32  ndrop = 0;
        int64 *amb;
        int32  namb = 0;
        int32  nf = (int32) hash_get_num_entries(frontier);
        bool   found;

        drop = palloc(nf * sizeof(int64));
        amb = palloc(nf * sizeof(int64));
        hash_seq_init(&seq, frontier);
        while ((m = (W102Seen *) hash_seq_search(&seq)) != NULL)
        {
            int32 mi = graph_store_node_index(m->node_id);
            int64 hv;
            agg_touched_arrival(mi);

            if (mi < 0)
            {
                drop[ndrop++] = m->node_id;
                continue;
            }
            hv = pdb_hotcol_at(&hot_col, mi);
            if (hv == PDB_HOT_PROP_SENTINEL)
                amb[namb++] = m->node_id;
            else if (ff_lit_is_int && hv == ff_lit_int)
                drop[ndrop++] = m->node_id;
            else if (!ff_lit_is_int && ff_lit.type == jbvNumeric)
                ;               /* integral value vs fractional literal:
                                 * never equal, keep */
            /* string/bool literal vs integral value: NEQ true, keep */
        }
        if (namb > 0)
        {
            /* the ambiguous few: drop those whose Cypher predicate is
             * NOT true (false or null) */
            StringInfoData sql;
            StringInfoData prd;
            int  k, ret;
            uint64 r;

            initStringInfo(&prd);
            if (!w102_render_pred(&prd, vexp->dst_where_expr, fvar, "n"))
            {
                /* the NEQ arm always renders; defensive */
                pfree(prd.data);
                agg_hash_drop(frontier);
                return NULL;
            }
            initStringInfo(&sql);
            appendStringInfoString(&sql,
                "SELECT n.node_id FROM pdb_nodes n WHERE n.node_id IN (");
            for (k = 0; k < namb; k++)
                appendStringInfo(&sql, "%s%ld", k ? "," : "",
                                 (long) amb[k]);
            appendStringInfo(&sql,
                ") AND NOT COALESCE((%s), false)", prd.data);
            cypher_scope_clause_declined(&sql, "n", PDB_SCOPE_NODE, ctx);
            pdb_log_agg_sql("frontier_cotag", sql.data);
            ret = SPI_execute(sql.data, true, 0);
            pfree(sql.data);
            pfree(prd.data);
            if (ret != SPI_OK_SELECT)
            {
                SPI_freetuptable(SPI_tuptable);
                agg_hash_drop(frontier);
                return NULL;
            }
            for (r = 0; r < SPI_processed; r++)
            {
                bool  isnull;
                int64 nid = DatumGetInt64(SPI_getbinval(
                                SPI_tuptable->vals[r],
                                SPI_tuptable->tupdesc, 1, &isnull));

                if (!isnull)
                    drop[ndrop++] = nid;
            }
            SPI_freetuptable(SPI_tuptable);
        }
        for (i = 0; i < ndrop; i++)
            (void) hash_search(frontier, &drop[i], HASH_REMOVE, &found);
        pfree(drop);
        pfree(amb);
    }

    /* anchor-tag set: one SQL over label + inline props */
    {
        StringInfoData sql;
        int   ret;
        uint64 r;
        int64 *tags;
        int32  ntags = 0, tcap = 8;
        const char *atag_label = (exp_tag->dst_label_count == 1)
            ? exp_tag->dst_labels[0] : exp_tag->dst_label;

        initStringInfo(&sql);
        appendStringInfoString(&sql,
            "SELECT n.node_id FROM pdb_nodes n WHERE true");
        if (atag_label != NULL)
        {
            char *ql = quote_literal_cstr(atag_label);

            append_label_cont_and_nocast(&sql, "n.node_labels", ql);
            pfree(ql);
        }
        append_inline_props_sql(&sql, "n", exp_tag->dst_inline_props,
                                0, ctx);
        cypher_scope_clause_declined(&sql, "n", PDB_SCOPE_NODE, ctx);
        pdb_log_agg_sql("frontier_cotag", sql.data);
        ret = SPI_execute(sql.data, true, 0);
        pfree(sql.data);
        if (ret != SPI_OK_SELECT)
        {
            SPI_freetuptable(SPI_tuptable);
            agg_hash_drop(frontier);
            return NULL;
        }
        tags = palloc(tcap * sizeof(int64));
        for (r = 0; r < SPI_processed; r++)
        {
            bool  isnull;
            int64 tid = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[r],
                            SPI_tuptable->tupdesc, 1, &isnull));

            if (isnull)
                continue;
            if (ntags == tcap)
            {
                tcap *= 2;
                tags = repalloc(tags, tcap * sizeof(int64));
            }
            tags[ntags++] = tid;
        }
        SPI_freetuptable(SPI_tuptable);

        /* posts of the anchor tags, deduped, creator-probed, grouped */
        MemSet(&hctl, 0, sizeof(hctl));
        hctl.keysize = sizeof(int64);
        hctl.entrysize = sizeof(W102Seen);
        hctl.hcxt = CurrentMemoryContext;
        posts = hash_create("w103_posts", 8192, &hctl,
                            HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        MemSet(&hctl, 0, sizeof(hctl));
        hctl.keysize = sizeof(int64);
        hctl.entrysize = sizeof(W103Group);
        hctl.hcxt = CurrentMemoryContext;
        groups = hash_create("w103_groups", 8192, &hctl,
                             HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

        for (i = 0; i < ntags; i++)
        {
            int64 *nbt; int16 *tyt; int64 *evt; int8 *drt;
            int32 ct; int64 bt; int32 *cxt = NULL;
            int32 kt;

            /* The tag's incoming band, read under the view.  Read from
             * the base alone, a post written since the build would be
             * missing, and nothing would decline when its creator is a
             * level-2 person (whose run the walk does not read): the
             * count would come out short. */
            if (!graph_store_get_neighbor_band_view(tags[i], t_tag, 1, &nbt, &tyt,
                                                    &evt, &drt, &ct, &bt, &cxt))
                continue;
            for (kt = 0; kt < ct; kt++)
            {
                int64 post;
                int32 pi;
                bool  found, member;
                int64 *nbp; int16 *typ; int64 *evp; int8 *drp;
                int32 cp; int64 bp;
                int32 kp;
                W103Group *g;

                if ((kt & 255) == 0)
                    CHECK_FOR_INTERRUPTS();
                if (tyt[kt] != t_tag || drt[kt] != 1)
                    continue;   /* incoming = a post tagging this tag */
                post = GS_RUN_ID(nbt, bt, kt);
                pi = cxt ? cxt[kt] : graph_store_node_index(post);
                agg_touched_arrival(pi);
                if (pi < 0)
                {
                    /* a post written since the build: its type from its
                     * record (-1: none current, or a type the base never
                     * met -- not a post of the label) */
                    if (tid_post >= 0 && graph_store_view_node_type_id(post) != tid_post)
                        continue;
                }
                else if (tid_post >= 0 && ntypes[pi] != tid_post)
                    continue;
                (void) hash_search(posts, &post, HASH_ENTER, &found);
                if (found)
                    continue;   /* WITH DISTINCT post */
                /* its whole run under the view: the creator and the tags */
                if (!graph_store_get_neighbor_run_view(post, &nbp, &typ,
                                                       &evp, &drp, &cp, &bp))
                    continue;
                member = false;
                for (kp = 0; kp < cp && !member; kp++)
                    if (typ[kp] == t_creator && drp[kp] == 0 &&
                        gs_hash_id(frontier, GS_RUN_ID(nbp, bp, kp), HASH_FIND,
                                    &found) != NULL)
                        member = true;
                if (!member)
                    continue;
                /* the survivor's tag run: one increment per edge */
                for (kp = 0; kp < cp; kp++)
                {
                    int64 gt;
                    int32 gi;

                    if (typ[kp] != t_tag || drp[kp] != 0)
                        continue;
                    gt = GS_RUN_ID(nbp, bp, kp);
                    gi = graph_store_node_index(gt);
                    agg_touched_arrival(gi);
                    if (gi < 0)
                    {
                        /* a tag written since the build: typed by its record */
                        if (tid_grp >= 0 && graph_store_view_node_type_id(gt) != tid_grp)
                            continue;
                    }
                    else if (tid_grp >= 0 && ntypes[gi] != tid_grp)
                        continue;
                    g = (W103Group *) hash_search(groups, &gt,
                                                  HASH_ENTER, &found);
                    if (!found)
                        g->cnt = 0;
                    g->cnt++;
                }
            }
        }
        pfree(tags);
    }

    /* names: one fetch; merge BY NAME; drop null and the filtered name */
    {
        int32 ngroups = (int32) hash_get_num_entries(groups);
        StringInfoData sql;
        int   ret;
        uint64 r;
        HASH_SEQ_STATUS seq;
        W103Group *g;
        HTAB *bynames;
        HASHCTL nctl;
        W103Name *arr;
        int32 nnames = 0;
        char *drop_name = NULL;
        int   slot_count = agg->group_count + agg->agg_count;
        int   kslot = -1;
        bool  found;

        if (gf_rhs != NULL && gf_lit.type == jbvString)
            drop_name = pnstrdup(gf_lit.val.string.val,
                                 gf_lit.val.string.len);

        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);
        if (ctx->vars->count > slot_count)
            slot_count = ctx->vars->count;
        if (agg->group_keys[0].alias)
            kslot = cypher_var_table_lookup(ctx->vars,
                                            agg->group_keys[0].alias);

        if (ngroups > 0)
        {
            typedef struct W103ByName
            {
                char  key[NAMEDATALEN * 4];
                int64 cnt;
            } W103ByName;
            HTAB *idname;
            typedef struct W103IdName
            {
                int64 node_id;
                char *name;
            } W103IdName;
            HASHCTL ictl;

            MemSet(&ictl, 0, sizeof(ictl));
            ictl.keysize = sizeof(int64);
            ictl.entrysize = sizeof(W103IdName);
            ictl.hcxt = CurrentMemoryContext;
            idname = hash_create("w103_idname", 8192, &ictl,
                                 HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

            initStringInfo(&sql);
            appendStringInfo(&sql,
                "SELECT n.node_id, n.properties->>%s FROM pdb_nodes n "
                "WHERE n.node_id IN (",
                quote_literal_cstr(gprop));
            {
                bool first = true;

                hash_seq_init(&seq, groups);
                while ((g = (W103Group *) hash_seq_search(&seq)) != NULL)
                {
                    appendStringInfo(&sql, "%s%ld", first ? "" : ",",
                                     (long) g->node_id);
                    first = false;
                }
            }
            appendStringInfoChar(&sql, ')');
            cypher_scope_clause_declined(&sql, "n", PDB_SCOPE_NODE, ctx);
            pdb_log_agg_sql("frontier_cotag", sql.data);
            ret = SPI_execute(sql.data, true, 0);
            pfree(sql.data);
            if (ret != SPI_OK_SELECT)
            {
                SPI_freetuptable(SPI_tuptable);
                agg_hash_drop(groups);
                agg_hash_drop(posts);
                agg_hash_drop(frontier);
                return NULL;
            }
            for (r = 0; r < SPI_processed; r++)
            {
                bool  isnull;
                int64 nid = DatumGetInt64(SPI_getbinval(
                                SPI_tuptable->vals[r],
                                SPI_tuptable->tupdesc, 1, &isnull));
                char *nm = SPI_getvalue(SPI_tuptable->vals[r],
                                        SPI_tuptable->tupdesc, 2);
                W103IdName *e;

                e = (W103IdName *) hash_search(idname, &nid,
                                               HASH_ENTER, &found);
                e->name = nm;   /* NULL = missing property */
            }
            SPI_freetuptable(SPI_tuptable);

            MemSet(&nctl, 0, sizeof(nctl));
            nctl.keysize = sizeof(((W103ByName *) 0)->key);
            nctl.entrysize = sizeof(W103ByName);
            nctl.hcxt = CurrentMemoryContext;
            bynames = hash_create("w103_bynames", 4096, &nctl,
                                  HASH_ELEM | HASH_STRINGS | HASH_CONTEXT);

            hash_seq_init(&seq, groups);
            while ((g = (W103Group *) hash_seq_search(&seq)) != NULL)
            {
                W103IdName *e = (W103IdName *)
                    hash_search(idname, &g->node_id, HASH_FIND, &found);
                W103ByName *bn;

                if (e == NULL || e->name == NULL)
                    continue;   /* null key: the NEQ filter drops it */
                if (drop_name != NULL && strcmp(e->name, drop_name) == 0)
                    continue;
                if (strlen(e->name) >=
                    sizeof(((W103ByName *) 0)->key))
                {
                    /* a name too long for the merge key: decline late
                     * (nothing emitted yet) */
                    agg_hash_drop(bynames);
                    agg_hash_drop(idname);
                    agg_hash_drop(groups);
                    agg_hash_drop(posts);
                    agg_hash_drop(frontier);
                    return NULL;
                }
                bn = (W103ByName *) hash_search(bynames, e->name,
                                                HASH_ENTER, &found);
                if (!found)
                    bn->cnt = 0;
                bn->cnt += g->cnt;
            }

            nnames = (int32) hash_get_num_entries(bynames);
            arr = palloc(sizeof(W103Name) * (nnames > 0 ? nnames : 1));
            {
                HASH_SEQ_STATUS nseq;
                W103ByName *bn;
                int32 k = 0;

                hash_seq_init(&nseq, bynames);
                while ((bn = (W103ByName *) hash_seq_search(&nseq)) != NULL)
                {
                    arr[k].name = pstrdup(bn->key);
                    arr[k].cnt = bn->cnt;
                    k++;
                }
            }
            if (agg->sort_hint_count > 0)
            {
                w103_sort_agg = agg;
                qsort(arr, nnames, sizeof(W103Name), w103_name_cmp);
                w103_sort_agg = NULL;
            }
            {
                int32 emit_n = (agg->limit_hint > 0 &&
                                agg->limit_hint < nnames)
                    ? agg->limit_hint : nnames;
                int32 k;

                for (k = 0; k < emit_n; k++)
                    degree_prop_emit_row(rs, agg, ctx, slot_count, kslot,
                                         cypher_make_jsonb_string(
                                             arr[k].name),
                                         arr[k].cnt);
            }
            agg_hash_drop(bynames);
            agg_hash_drop(idname);
        }
        rs->pre_sorted = (agg->sort_hint_count > 0);
        agg_hash_drop(groups);
        agg_hash_drop(posts);
        agg_hash_drop(frontier);
        if (drop_name)
            pfree(drop_name);
    }

    pdb_log_agg_sql("frontier_cotag", "(tag-first walk)");
    if (agg_touched_hit) return NULL;
    graph_store_record_count_store();
    return rs;
}

/* ============================================================================
 * Grouped sums of CASE-on-a-column over the distinct pairs of a
 * two-hop chain, such as counting a friend's posts per tag in and before
 * a date window.
 *
 *   Aggregate(keys = [g], aggs = sum(v_1) .. sum(v_k))
 *     Project(g, v_i := CASE WHEN <m.key op int [AND ...]> THEN int ELSE int END)
 *       Distinct
 *         Project(g, m)
 *           Expand((m)-[:T2]-(g))
 *             Expand((s)-[:T1]-(m))
 *               <any child binding s>
 *
 * Row by row this builds one (post, tag) row per pair with the posts'
 * properties, dedups them, evaluates each CASE per row through the
 * expression evaluator and groups by the tag's text.  The shape needs
 * none of that: the two hops are typed runs, the pair set is a hash,
 * the CASE conditions are comparisons against a clean int64 column of
 * m's type read by CSR index, and the sums are integers.  Only the group
 * nodes are fetched, once, for the rows.
 *
 * The answer is exact when the store serves every read: no node written
 * since the build (native_hot_epoch_fresh), labels the store can elide,
 * and the default graph with the junction fast path on (no scope clause
 * is emitted); anything else declines to the general executor.  A
 * sentinel column value (missing or non-numeric) makes every comparison
 * null, so the CASE takes its ELSE, exactly as the evaluator does.
 * ============================================================================ */

#define W207_CASE_MAX 4
#define W207_COND_MAX 4
#define W207_MAX_VISITS 20000000

typedef struct W207Cond
{
    PdbHotCol col;
    uint8     op;               /* 1 GE, 2 GT, 3 LE, 4 LT, 5 EQ */
    int64     val;
} W207Cond;

typedef struct W207Case
{
    int      cond_n;
    W207Cond cond[W207_COND_MAX];
    int64    then_val;
    int64    else_val;
} W207Case;

typedef struct W207Pair
{
    int64 m;
    int64 g;
} W207Pair;

typedef struct W207Group
{
    int64 g;                    /* hash key */
    int64 sum[W207_CASE_MAX];
} W207Group;

/* An exact int64 from an integer literal or a parameter holding one. */
static bool
w207_int64(CypherAstNode *e, int64 *out)
{
    JsonbValue v;

    if (e == NULL)
        return false;
    if (e->tag == CYP_AST_LITERAL_INT)
    {
        *out = ((CypherAstLiteralInt *) e)->value;
        return true;
    }
    if (e->tag != CYP_AST_PARAM || !resolve_param_value(e, &v) ||
        v.type != jbvNumeric)
        return false;
    {
        char *s = DatumGetCString(DirectFunctionCall1(numeric_out,
                                      NumericGetDatum(v.val.numeric)));
        char *end;
        long long ll;
        bool ok;

        if (strchr(s, '.') != NULL || strchr(s, 'e') != NULL ||
            strchr(s, 'E') != NULL)
        {
            pfree(s);
            return false;
        }
        errno = 0;
        ll = strtoll(s, &end, 10);
        ok = !(errno == ERANGE || *end != '\0' || end == s);
        pfree(s);
        if (ok)
            *out = (int64) ll;
        return ok;
    }
}

/* One comparison `m.key op int` (the property on the left) against a
 * clean column of m's type, appended to the case. */
static bool
w207_compile_cond(CypherAstNode *e, const char *mvar, int16 tid_m,
                  W207Case *c)
{
    CypherAstBinaryOp *b;
    CypherAstPropAccess *pa;
    W207Cond *cd;
    int slot;

    check_stack_depth();

    if (e == NULL || e->tag != CYP_AST_BINARY_OP)
        return false;
    b = (CypherAstBinaryOp *) e;
    if (b->op == CYP_OP_AND)
        return w207_compile_cond(b->left, mvar, tid_m, c) &&
               w207_compile_cond(b->right, mvar, tid_m, c);
    if (c->cond_n >= W207_COND_MAX)
        return false;
    cd = &c->cond[c->cond_n];
    switch (b->op)
    {
        case CYP_OP_GTE: cd->op = 1; break;
        case CYP_OP_GT:  cd->op = 2; break;
        case CYP_OP_LTE: cd->op = 3; break;
        case CYP_OP_LT:  cd->op = 4; break;
        case CYP_OP_EQ:  cd->op = 5; break;
        default: return false;
    }
    if (b->left == NULL || b->left->tag != CYP_AST_PROP_ACCESS)
        return false;
    pa = (CypherAstPropAccess *) b->left;
    if (pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT ||
        pa->prop_name == NULL ||
        strcmp(((CypherAstIdent *) pa->expr)->name, mvar) != 0)
        return false;
    slot = graph_store_hot_prop_lookup(pa->prop_name, tid_m);
    if (slot < 0 || !graph_store_hot_prop_col(slot, &cd->col))
        return false;
    if (!w207_int64(b->right, &cd->val))
        return false;
    c->cond_n++;
    return true;
}

/* `CASE WHEN <conds> THEN int ELSE int END` on m's columns. */
static bool
w207_compile_case(CypherAstNode *e, const char *mvar, int16 tid_m,
                  W207Case *c)
{
    CypherAstCase *cs;
    CypherAstCaseWhen *w;

    memset(c, 0, sizeof(*c));
    if (e == NULL || e->tag != CYP_AST_CASE)
        return false;
    cs = (CypherAstCase *) e;
    if (cs->test_expr != NULL || cs->whens.count != 1 ||
        cs->else_expr == NULL ||
        cs->whens.items[0]->tag != CYP_AST_CASE_WHEN)
        return false;
    w = (CypherAstCaseWhen *) cs->whens.items[0];
    if (!w207_compile_cond(w->when_expr, mvar, tid_m, c) || c->cond_n == 0)
        return false;
    return w207_int64(w->then_expr, &c->then_val) &&
           w207_int64(cs->else_expr, &c->else_val);
}

static inline int64
w207_case_value(const W207Case *c, int32 mi)
{
    int q;

    for (q = 0; q < c->cond_n; q++)
    {
        const W207Cond *cd = &c->cond[q];
        int64 hv = pdb_hotcol_at(&cd->col, mi);
        bool  ok;

        if (hv == PDB_HOT_PROP_SENTINEL)
            return c->else_val;     /* null: the WHEN is not true */
        switch (cd->op)
        {
            case 1: ok = hv >= cd->val; break;
            case 2: ok = hv >  cd->val; break;
            case 3: ok = hv <= cd->val; break;
            case 4: ok = hv <  cd->val; break;
            default: ok = hv == cd->val; break;
        }
        if (!ok)
            return c->else_val;
    }
    return c->then_val;
}

/* A plain hop: one type, directed, a single elidable destination label,
 * nothing else on it. */
static bool
w207_plain_hop(CypherPlanExpand *e, int16 *tid_out, int16 *etype_out,
               int8 *want_out, const char **why)
{
    const char *lbl;

    *why = NULL;
    if (e->src_var == NULL || e->dst_var == NULL)
        *why = "hop: unnamed endpoint";
    else if (e->edge_type_count != 1)
        *why = "hop: edge types";
    else if (e->direction == CYP_REL_BOTH)
        *why = "hop: undirected";
    else if (e->same_src_dst || e->path_slot >= 0)
        *why = "hop: self-loop or path";
    else if (e->dst_label_count > 1)
        *why = "hop: labels";
    else if (e->dst_inline_props || e->edge_inline_props ||
             e->dst_where_expr || e->edge_where_expr)
        *why = "hop: predicate";
    else if (e->dst_id_subquery_sql || e->dst_id_subquery_sql_param_name ||
             e->anti_join_count > 0 || e->triadic_src_var ||
             e->spatial_box)
        *why = "hop: subquery, anti-join, triadic or spatial";
    else if (e->sample_limit > 0 || e->edge_already_bound ||
             e->dst_already_bound || e->limit_hint > 0)
        *why = "hop: sample, bound edge or end, or limit";
    if (*why != NULL)
        return false;
    /* a sort hint on the hop (an ORDER BY on the group's property
     * pushed below the aggregate) orders nothing this tier keeps: the
     * Sort above sorts its output as it does the hash aggregate's */
    lbl = (e->dst_label_count == 1) ? e->dst_labels[0] : e->dst_label;
    if (lbl == NULL || !graph_store_node_label_elidable(lbl, tid_out))
    {
        *why = "hop: label not elidable";
        return false;
    }
    *etype_out = (int16) graph_store_get_edge_type_id(e->edge_types[0]);
    if (*etype_out < 0)
    {
        *why = "hop: edge type unknown";
        return false;
    }
    *want_out = (e->direction == CYP_REL_RIGHT) ? 0 : 1;
    return true;
}

static bool
w207_ident_is(CypherAstNode *e, const char *name)
{
    return e != NULL && e->tag == CYP_AST_IDENT &&
           ((CypherAstIdent *) e)->name != NULL &&
           strcmp(((CypherAstIdent *) e)->name, name) == 0;
}

/* A decline is logged only past the pipeline match: the cheap gates
 * run on every aggregate and would fill the log for every other tier's
 * query. */
#define W207_DECLINE(why) \
    do { pdb_log_agg_sql("pair_case_sums/declined", (why)); return NULL; } while (0)

static CypherResultSet *
try_pair_case_sums(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
    CypherPlanNode *n;
    CypherPlanProject *p2, *p1;
    CypherPlanExpand *e2, *e1;
    const char *gvar, *mvar, *svar;
    int16 tid_g, tid_m, t1, t2;
    int8  want1, want2;
    W207Case cases[W207_CASE_MAX];
    int   case_of_agg[W207_CASE_MAX];
    int   ncase = 0, j, i, gid;
    const int16 *ntypes;
    CypherResultSet *child_rs, *rs;
    HASHCTL hctl;
    HTAB *srcs, *pairs, *groups;
    HASH_SEQ_STATUS seq;
    W207Group *grp;
    int64 visits = 0;
    int   sslot, kslot, slot_count;
    bool  over_budget = false;

    if (!plexaridb_count_store_paths || cypher_exec_scope_active(ctx))
        return NULL;
    /* A restricted session (label or edge-type visibility, an ACL
     * predicate) stays with the general executor, where the predicates
     * apply; the walk below reads every node and edge of the base. */
    if (cypher_exec_scope_active(ctx))
        return NULL;
    gid = ctx->graph_id;
    if (gid < 0)
        gid = get_current_graph_id();
    if (gid != 1 || !pdb_use_junction_fastpath())
        return NULL;
    if (!fused_csr_edges_overlayable() || !agg_touched_begin())
        return NULL;

    /* the aggregate: one node group key, integer sums of projected
     * aliases; the general executor serves an ordered or limited
     * emission */
    if (agg->group_count != 1 || agg->agg_count < 1 ||
        agg->agg_count > W207_CASE_MAX ||
        agg->sort_hint_count > 0 || agg->limit_hint > 0)
        return NULL;
    if (agg->group_keys[0].expr == NULL ||
        agg->group_keys[0].expr->ast_expr == NULL ||
        agg->group_keys[0].expr->ast_expr->tag != CYP_AST_IDENT)
        return NULL;
    gvar = ((CypherAstIdent *) agg->group_keys[0].expr->ast_expr)->name;
    if (gvar == NULL)
        return NULL;

    /* the pipeline, top-down */
    n = agg->base.child;
    if (n == NULL || n->tag != CYP_PLAN_PROJECT)
        return NULL;
    p2 = (CypherPlanProject *) n;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_DISTINCT)
        return NULL;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_PROJECT)
        return NULL;
    p1 = (CypherPlanProject *) n;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_EXPAND)
        return NULL;
    e2 = (CypherPlanExpand *) n;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_EXPAND)
        return NULL;
    e1 = (CypherPlanExpand *) n;
    if (e1->base.child == NULL)
        return NULL;

    /* e2: (m)-[:T2]-(g); e1: (s)-[:T1]-(m); distinct types (the trail
     * rule between two hops of one type is not enforced here) */
    if (e2->dst_var == NULL || strcmp(e2->dst_var, gvar) != 0 || e2->src_var == NULL)
        W207_DECLINE("hop vars");
    mvar = e2->src_var;
    if (e1->dst_var == NULL || strcmp(e1->dst_var, mvar) != 0 || e1->src_var == NULL)
        W207_DECLINE("hop vars");
    svar = e1->src_var;
    if (strcmp(svar, mvar) == 0 || strcmp(svar, gvar) == 0 ||
        strcmp(mvar, gvar) == 0)
        W207_DECLINE("hop vars");
    {
        const char *why = NULL;

        if (!w207_plain_hop(e2, &tid_g, &t2, &want2, &why) ||
            !w207_plain_hop(e1, &tid_m, &t1, &want1, &why))
            W207_DECLINE(why);
        if (t1 == t2)
            W207_DECLINE("hop: one type on both hops");
        /* nor with a hop of the clause in e1's executed input, whose
         * relationships the pair walk never excludes */
        if (hops_below_may_share_edge(e1->base.child, e1->pattern_seq,
                                      e1->edge_types, e1->edge_type_count) ||
            hops_below_may_share_edge(e1->base.child, e2->pattern_seq,
                                      e2->edge_types, e2->edge_type_count))
            W207_DECLINE("hop: a hop below may bind the same relationship");
    }

    /* p1: exactly (g, m) under their own names */
    if (p1->item_count != 2 || p1->return_star)
        W207_DECLINE("pair projection");
    for (j = 0; j < 2; j++)
    {
        CypherAstNode *ie = p1->items[j].expr ? p1->items[j].expr->ast_expr : NULL;
        const char *al = p1->items[j].alias;

        if (ie == NULL || al == NULL || !w207_ident_is(ie, al) ||
            (strcmp(al, gvar) != 0 && strcmp(al, mvar) != 0))
            W207_DECLINE("pair projection");
    }
    if (strcmp(p1->items[0].alias, p1->items[1].alias) == 0)
        W207_DECLINE("pair projection");

    /* p2: g under its own name, every other item a CASE on m's columns;
     * each sum names one of them */
    if (p2->item_count < 2 || p2->item_count > W207_CASE_MAX + 1 ||
        p2->return_star)
        W207_DECLINE("case projection");
    for (j = 0; j < p2->item_count; j++)
    {
        CypherAstNode *ie = p2->items[j].expr ? p2->items[j].expr->ast_expr : NULL;
        const char *al = p2->items[j].alias;

        if (ie == NULL || al == NULL)
            W207_DECLINE("case projection");
        if (w207_ident_is(ie, gvar))
        {
            if (strcmp(al, gvar) != 0)
                W207_DECLINE("case projection");
            continue;
        }
        if (ncase >= W207_CASE_MAX ||
            !w207_compile_case(ie, mvar, tid_m, &cases[ncase]))
            W207_DECLINE("case compile");
        ncase++;
    }
    if (ncase == 0)
        W207_DECLINE("no case");
    for (j = 0; j < agg->agg_count; j++)
    {
        CypherAstNode *ae = agg->agg_items[j].expr ? agg->agg_items[j].expr->ast_expr : NULL;
        CypherAstFuncCall *fc;
        const char *arg;
        int k, c = 0;

        if (ae == NULL || ae->tag != CYP_AST_FUNC_CALL)
            W207_DECLINE("sum shape");
        fc = (CypherAstFuncCall *) ae;
        if (fc->func_name == NULL || pg_strcasecmp(fc->func_name, "sum") != 0 ||
            fc->distinct || fc->args.count != 1 ||
            fc->args.items[0]->tag != CYP_AST_IDENT)
            W207_DECLINE("sum shape");
        arg = ((CypherAstIdent *) fc->args.items[0])->name;
        case_of_agg[j] = -1;
        for (k = 0; k < p2->item_count; k++)
        {
            CypherAstNode *ie = p2->items[k].expr->ast_expr;

            if (w207_ident_is(ie, gvar))
                continue;
            if (strcmp(p2->items[k].alias, arg) == 0)
                case_of_agg[j] = c;
            c++;
        }
        if (case_of_agg[j] < 0)
            W207_DECLINE("sum shape");
    }
    if (!native_hot_epoch_fresh())
        W207_DECLINE("epoch");
    ntypes = graph_store_node_type_ids_base();
    if (ntypes == NULL)
        W207_DECLINE("store");

    /* the child binds s */
    child_rs = cypher_exec_plan(e1->base.child, ctx);
    if (child_rs == NULL)
        W207_DECLINE("child");
    sslot = cypher_var_table_lookup(ctx->vars, svar);
    if (sslot < 0)
        W207_DECLINE("child");

    MemSet(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int64);
    hctl.entrysize = sizeof(int64);
    hctl.hcxt = CurrentMemoryContext;
    srcs = hash_create("w207_srcs", 1024, &hctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    MemSet(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(W207Pair);
    hctl.entrysize = sizeof(W207Pair);
    hctl.hcxt = CurrentMemoryContext;
    pairs = hash_create("w207_pairs", 8192, &hctl,
                        HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    MemSet(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int64);
    hctl.entrysize = sizeof(W207Group);
    hctl.hcxt = CurrentMemoryContext;
    groups = hash_create("w207_groups", 4096, &hctl,
                         HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    for (i = 0; i < child_rs->row_count && !over_budget; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];
        int64 sid;
        bool  found;
        int64 *nb1; int16 *ty1; int64 *ev1; int8 *dr1;
        int32 c1; int64 b1;
        int32 k1;

        if (sslot >= row->slot_count || row->nulls[sslot] ||
            DatumGetPointer(row->values[sslot]) == NULL ||
            !cypher_jsonb_get_field_int64(row->values[sslot],
                                          PDB_KEY_SYS_ID, &sid))
            continue;
        (void) hash_search(srcs, &sid, HASH_ENTER, &found);
        if (found)
            continue;
        agg_run_of_id(sid);
        if (!graph_store_get_neighbor_run(sid, &nb1, &ty1, &ev1, &dr1,
                                          &c1, &b1))
            continue;
        for (k1 = 0; k1 < c1 && !over_budget; k1++)
        {
            int64 m;
            int32 mi;
            int64 *nb2; int16 *ty2; int64 *ev2; int8 *dr2;
            int32 c2; int64 b2;
            int32 k2;
            int64 cv[W207_CASE_MAX];
            bool  cv_done = false;

            if ((k1 & 255) == 0)
                CHECK_FOR_INTERRUPTS();
            if (ty1[k1] != t1 || dr1[k1] != want1)
                continue;
            if (++visits > W207_MAX_VISITS)
            {
                over_budget = true;
                break;
            }
            m = GS_RUN_ID(nb1, b1, k1);
            mi = graph_store_node_index(m);
            agg_touched_arrival(mi);
            if (mi < 0 || ntypes[mi] != tid_m)
                continue;
            agg_run_of_id(m);
            if (!graph_store_get_neighbor_run(m, &nb2, &ty2, &ev2, &dr2,
                                              &c2, &b2))
                continue;
            for (k2 = 0; k2 < c2; k2++)
            {
                int64 g;
                int32 gi;
                W207Pair pr;
                int q;

                if (ty2[k2] != t2 || dr2[k2] != want2)
                    continue;
                if (++visits > W207_MAX_VISITS)
                {
                    over_budget = true;
                    break;
                }
                g = GS_RUN_ID(nb2, b2, k2);
                gi = graph_store_node_index(g);
                agg_touched_arrival(gi);
                if (gi < 0 || ntypes[gi] != tid_g)
                    continue;
                pr.m = m;
                pr.g = g;
                (void) hash_search(pairs, &pr, HASH_ENTER, &found);
                if (found)
                    continue;       /* WITH DISTINCT g, m */
                if (!cv_done)
                {
                    for (q = 0; q < ncase; q++)
                        cv[q] = w207_case_value(&cases[q], mi);
                    cv_done = true;
                }
                grp = (W207Group *) hash_search(groups, &g, HASH_ENTER,
                                                &found);
                if (!found)
                    memset(grp->sum, 0, sizeof(grp->sum));
                /* the CASE values are the statement's integers: an
                 * INTEGER sum past int64 is an overflow */
                for (q = 0; q < ncase; q++)
                    if (pg_add_s64_overflow(grp->sum[q], cv[q], &grp->sum[q]))
                        cypher_integer_overflow();
            }
        }
    }
    agg_hash_drop(srcs);
    agg_hash_drop(pairs);
    if (over_budget)
    {
        agg_hash_drop(groups);
        pdb_log_agg_sql("pair_case_sums", "(declined: over the visit budget)");
        return NULL;
    }

    /* the group nodes, fetched once; the rows in the aggregate's layout */
    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    slot_count = agg->group_count + agg->agg_count;
    if (ctx->vars->count > slot_count)
        slot_count = ctx->vars->count;
    kslot = cypher_var_table_lookup(ctx->vars, agg->group_keys[0].alias
                                    ? agg->group_keys[0].alias : gvar);
    {
        int32   ngroups = (int32) hash_get_num_entries(groups);
        Datum  *datums;
        int32   nd = 0;
        ArrayType *arr;
        Oid     argtypes[1] = { INT8ARRAYOID };
        Datum   args[1];
        int     ret;
        uint64  r;

        if (ngroups == 0)
        {
            agg_hash_drop(groups);
            pdb_log_agg_sql("pair_case_sums", "(pair walk, no groups)");
            if (agg_touched_hit) W207_DECLINE("touched arrival");
            graph_store_record_count_store();
            return rs;
        }
        datums = palloc(sizeof(Datum) * ngroups);
        hash_seq_init(&seq, groups);
        while ((grp = (W207Group *) hash_seq_search(&seq)) != NULL)
            datums[nd++] = Int64GetDatum(grp->g);
        arr = construct_array(datums, nd, INT8OID, 8, true, 'd');
        args[0] = PointerGetDatum(arr);
        ret = SPI_execute_with_args(
            "SELECT node_id, array_to_string(node_labels, ','), properties "
            "FROM pdb_nodes WHERE node_id = ANY($1)",
            1, argtypes, args, NULL, true, 0);
        if (ret != SPI_OK_SELECT)
        {
            SPI_freetuptable(SPI_tuptable);
            agg_hash_drop(groups);
            pfree(datums);
            W207_DECLINE("fetch");
        }
        for (r = 0; r < SPI_processed; r++)
        {
            bool  isnull, pnull, found;
            int64 nid = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[r],
                                      SPI_tuptable->tupdesc, 1, &isnull));
            char *lbl = SPI_getvalue(SPI_tuptable->vals[r],
                                     SPI_tuptable->tupdesc, 2);
            Datum pd = SPI_getbinval(SPI_tuptable->vals[r],
                                     SPI_tuptable->tupdesc, 3, &pnull);
            Datum jb;
            CypherExecRow out;

            if (isnull)
                continue;
            grp = (W207Group *) hash_search(groups, &nid, HASH_FIND, &found);
            if (grp == NULL)
                continue;
            jb = cypher_build_node_jsonb(nid, lbl ? lbl : "",
                                         pnull ? (Datum) 0
                                               : PointerGetDatum(DatumGetJsonbPCopy(pd)),
                                         pnull);
            cypher_row_init(&out, slot_count);
            out.values[0] = jb;
            out.nulls[0] = false;
            if (kslot >= 0 && kslot < slot_count)
            {
                out.values[kslot] = jb;
                out.nulls[kslot] = false;
            }
            for (j = 0; j < agg->agg_count; j++)
            {
                int target = agg->group_count + j;

                out.values[target] = cypher_make_jsonb_int(grp->sum[case_of_agg[j]]);
                out.nulls[target] = false;
                if (agg->agg_items[j].alias)
                {
                    int as = cypher_var_table_lookup(ctx->vars,
                                                     agg->agg_items[j].alias);

                    if (as >= 0 && as < slot_count)
                    {
                        out.values[as] = out.values[target];
                        out.nulls[as] = false;
                    }
                }
            }
            cypher_rs_add_row(rs, &out);
            if (lbl)
                pfree(lbl);
        }
        SPI_freetuptable(SPI_tuptable);
        pfree(datums);
        pfree(arr);
    }
    agg_hash_drop(groups);
    pdb_log_agg_sql("pair_case_sums", "(pair walk, column-read cases)");
    if (agg_touched_hit) W207_DECLINE("touched arrival");
    graph_store_record_count_store();
    return rs;
}

/* ============================================================================
 * The friend-of-friend interest meet: rank the anchor's friends of
 * friends by the interests they share with the anchor.
 *
 *   MATCH (p:L {id: lit})-[:K]-(:L)-[:K]-(fof:L)
 *   WHERE fof.<idprop> <> lit2 AND NOT (p)-[:K]-(fof)
 *   WITH DISTINCT p, fof
 *   MATCH (fof)-[:I]->(t:TagL)<-[:I]-(p)
 *   RETURN fof.<idprop>, fof.<prop1>, fof.<prop2>, count(t)
 *   ORDER BY count DESC, <idprop> ASC LIMIT k
 *
 * Every phase is a set the CSR holds: the friend set is one run, the
 * fof frontier is a level walk MINUS that set (the NOT-pattern
 * anti-join is exactly the subtraction), the anchor's interest
 * multiset is one run, and each fof's score is its interest run
 * probed against that multiset.  The general executor pays per-node SPI
 * fetches and a row per (fof, tag, anchor-tag) instead.
 *
 * Exactness notes: the 2-hop trail readmits the anchor only through
 * a SECOND parallel p--friend edge (e1 != e2); the id-NEQ excludes
 * through the CLEAN hot column, sentinel members (missing or
 * non-numeric id) resolved by ONE batched jsonb SQL evaluating the
 * evaluator-exact NEQ (present, not json null, not numerically equal:
 * a non-number passes); a kept sentinel with a non-numeric id declines
 * LATE (its sort key leaves int64) — nothing emitted; group keys are
 * the (id, prop1, prop2) TRIPLE, so nodes sharing an id value merge
 * only when the fetched props agree; names are fetched for candidate
 * groups once, scores summed before the (count DESC, id ASC) sort.
 * ============================================================================ */
typedef struct W110Cand
{
    int32 idx;          /* node index (hash key) */
    int64 score;
    int64 hot_id;       /* PDB_HOT_PROP_SENTINEL until resolved */
    int64 node_id;
} W110Cand;

typedef struct W110Row
{
    int64 node_id;
    int64 score;
    int64 id_val;
    Datum id_jb;        /* emitted id (jsonb) */
    Datum p1_jb;        /* group key 1 value (jsonb or null) */
    Datum p2_jb;        /* group key 2 value (jsonb or null) */
    bool  p1_null;
    bool  p2_null;
    bool  merged_away;
} W110Row;

static int
w110_row_cmp(const void *a, const void *b)
{
    const W110Row *x = (const W110Row *) a;
    const W110Row *y = (const W110Row *) b;

    if (x->score != y->score)
        return (x->score > y->score) ? -1 : 1;      /* count DESC */
    if (x->id_val != y->id_val)
        return (x->id_val < y->id_val) ? -1 : 1;    /* id ASC */
    return 0;
}

/* Both-direction typed entries of one run, for a loop in the caller:
 * returns the [lo,hi) of the whole run; the caller checks the type of
 * each entry again and accepts either direction. */
static CypherResultSet *
try_fof_meet_pushdown(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
    CypherPlanNode *n;
    CypherPlanExpand *exp_close, *exp_tag, *exp2, *exp1;
    CypherPlanProject *proj;
    CypherPlanFilter *fil;
    CypherPlanScanNodes *scan;
    const char *pvar, *fofvar, *tvar, *midvar;
    const char *idprop = NULL, *prop1 = NULL, *prop2 = NULL;
    CypherAstNode *neq_ast = NULL, *notpat_ast = NULL;
    int64 neq_lit = 0;
    int16 t_knows, t_int;
    int16 tid_person = -1, tid_mid = -1, tid_fof = -1, tid_tag = -1;
    const int32 *nbr_idx_base;
    const int16 *ntypes;
    PdbHotCol hot_col = {0};
    int   hot_slot;
    CypherResultSet *anchor_rs, *rs;
    int64 p_id;
    int32 p_idx;
    int   aslot;
    HTAB *fset = NULL, *cand = NULL, *tmap = NULL;
    HASHCTL hctl;
    typedef struct { int32 idx; int cnt; } W110F;
    typedef struct { int32 idx; int cnt; } W110T;
    W110F *fe;
    W110T *te;
    W110Cand *ce;
    HASH_SEQ_STATUS seq;
    int   i, k;
    int   nsent = 0;

    if (!plexaridb_count_store_paths)
        return NULL;
    if (agg->group_count != 3 || agg->agg_count != 1)
        return NULL;
    if (agg->sort_hint_count != 2 || agg->limit_hint <= 0)
        return NULL;
    /* hints: count DESC, then group key 0 ASC */
    if (agg->sort_hints[0].slot_index < agg->group_count ||
        agg->sort_hints[0].ascending ||
        agg->sort_hints[1].slot_index != 0 ||
        !agg->sort_hints[1].ascending)
        return NULL;

    /* the one aggregate: non-distinct count(tagvar) */
    {
        CypherAstNode *ast = agg->agg_items[0].expr
            ? agg->agg_items[0].expr->ast_expr : NULL;
        CypherAstFuncCall *fc2;

        if (ast == NULL || ast->tag != CYP_AST_FUNC_CALL)
            return NULL;
        fc2 = (CypherAstFuncCall *) ast;
        if (pg_strcasecmp(fc2->func_name, "count") != 0 ||
            fc2->distinct || fc2->args.count != 1 ||
            fc2->args.items[0]->tag != CYP_AST_IDENT)
            return NULL;
        tvar = ((CypherAstIdent *) fc2->args.items[0])->name;
    }

    /* three group keys: PROP_ACCESS over one variable */
    {
        const char *gvar = NULL;
        const char *props[3];

        for (i = 0; i < 3; i++)
        {
            CypherAstNode *gast = agg->group_keys[i].expr
                ? agg->group_keys[i].expr->ast_expr : NULL;
            CypherAstPropAccess *pa2;

            if (gast == NULL || gast->tag != CYP_AST_PROP_ACCESS)
                return NULL;
            pa2 = (CypherAstPropAccess *) gast;
            if (pa2->expr == NULL || pa2->expr->tag != CYP_AST_IDENT)
                return NULL;
            if (gvar == NULL)
                gvar = ((CypherAstIdent *) pa2->expr)->name;
            else if (strcmp(gvar, ((CypherAstIdent *) pa2->expr)->name) != 0)
                return NULL;
            props[i] = pa2->prop_name;
        }
        fofvar = gvar;
        idprop = props[0];
        prop1 = props[1];
        prop2 = props[2];
    }

    /* the plan shape */
    n = agg->base.child;
    if (n == NULL || n->tag != CYP_PLAN_EXPAND)
        return NULL;
    exp_close = (CypherPlanExpand *) n;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_EXPAND)
        return NULL;
    exp_tag = (CypherPlanExpand *) n;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_DISTINCT)
        return NULL;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_PROJECT)
        return NULL;
    proj = (CypherPlanProject *) n;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_FILTER)
        return NULL;
    fil = (CypherPlanFilter *) n;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_EXPAND)
        return NULL;
    exp2 = (CypherPlanExpand *) n;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_EXPAND)
        return NULL;
    exp1 = (CypherPlanExpand *) n;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_SCAN_NODES)
        return NULL;
    scan = (CypherPlanScanNodes *) n;
    if (n->child != NULL)
        return NULL;

    pvar = scan->variable;
    if (pvar == NULL)
        return NULL;

    /* the projection carries exactly (p, fof), each under its own name:
     * a swap or a rename makes the names above other values */
    if (proj->item_count != 2 || proj->return_star ||
        strcmp(pvar, fofvar) == 0 ||
        !((agg_item_passes(&proj->items[0], pvar) &&
           agg_item_passes(&proj->items[1], fofvar)) ||
          (agg_item_passes(&proj->items[0], fofvar) &&
           agg_item_passes(&proj->items[1], pvar))))
        return NULL;

    /* chain hops: one type, undirected, clean */
    if (exp1->edge_type_count != 1 || exp2->edge_type_count != 1 ||
        strcmp(exp1->edge_types[0], exp2->edge_types[0]) != 0 ||
        exp1->direction != CYP_REL_BOTH || exp2->direction != CYP_REL_BOTH ||
        exp1->src_var == NULL || strcmp(exp1->src_var, pvar) != 0 ||
        exp1->dst_var == NULL || exp2->src_var == NULL ||
        strcmp(exp2->src_var, exp1->dst_var) != 0 ||
        exp2->dst_var == NULL || strcmp(exp2->dst_var, fofvar) != 0)
        return NULL;
    midvar = exp1->dst_var;
    (void) midvar;

    /* interest hops: one shared type, fof->t then t<-p (edge p->t) */
    if (exp_tag->edge_type_count != 1 || exp_close->edge_type_count != 1 ||
        strcmp(exp_tag->edge_types[0], exp_close->edge_types[0]) != 0 ||
        exp_tag->direction != CYP_REL_RIGHT ||
        exp_close->direction != CYP_REL_LEFT ||
        exp_tag->src_var == NULL || strcmp(exp_tag->src_var, fofvar) != 0 ||
        exp_tag->dst_var == NULL || strcmp(exp_tag->dst_var, tvar) != 0 ||
        exp_close->src_var == NULL || strcmp(exp_close->src_var, tvar) != 0 ||
        exp_close->dst_var == NULL || strcmp(exp_close->dst_var, pvar) != 0)
        return NULL;

    /* clean expands (exp2 may carry the pushed NEQ as dst_where) */
    {
        CypherPlanExpand *exps[4];

        exps[0] = exp1; exps[1] = exp2; exps[2] = exp_tag; exps[3] = exp_close;
        for (i = 0; i < 4; i++)
        {
            CypherPlanExpand *e = exps[i];

            if (e->same_src_dst || e->edge_inline_props ||
                e->edge_where_expr || e->dst_inline_props ||
                e->dst_id_subquery_sql || e->dst_id_subquery_sql_param_name ||
                e->anti_join_count > 0 || e->triadic_src_var ||
                e->spatial_box ||
                e->sample_limit > 0 || e->path_slot >= 0 ||
                e->edge_already_bound || e->dst_label_count > 1)
                return NULL;
            if (e->dst_where_expr != NULL && e != exp2)
                return NULL;
        }
    }

    /* The NEQ and the NOT-pattern: either both in the Filter's AND, or
     * the NEQ pushed into exp2's dst_where with the Filter holding the
     * NOT-pattern alone. */
    {
        CypherAstNode *fast = fil->predicate ? fil->predicate->ast_expr : NULL;

        if (fast == NULL)
            return NULL;
        if (fast->tag == CYP_AST_BINARY_OP &&
            ((CypherAstBinaryOp *) fast)->op == CYP_OP_AND)
        {
            CypherAstBinaryOp *bo2 = (CypherAstBinaryOp *) fast;

            if (bo2->left && bo2->left->tag == CYP_AST_BINARY_OP)
            {
                neq_ast = bo2->left;
                notpat_ast = bo2->right;
            }
            else
            {
                neq_ast = bo2->right;
                notpat_ast = bo2->left;
            }
            if (exp2->dst_where_expr != NULL)
                return NULL;
        }
        else
        {
            notpat_ast = fast;
            neq_ast = exp2->dst_where_expr;    /* already a bare AST node */
        }
        if (neq_ast == NULL || notpat_ast == NULL)
            return NULL;
    }

    /* NEQ: fof.<idprop> <> <int literal> */
    {
        CypherAstBinaryOp *bo2;
        CypherAstPropAccess *pa2;

        if (neq_ast->tag != CYP_AST_BINARY_OP)
            return NULL;
        bo2 = (CypherAstBinaryOp *) neq_ast;
        if (bo2->op != CYP_OP_NEQ ||
            bo2->left == NULL || bo2->left->tag != CYP_AST_PROP_ACCESS ||
            bo2->right == NULL)
            return NULL;
        /* the planner normalizes literals to _pdb_lit params */
        if (bo2->right->tag == CYP_AST_LITERAL_INT)
            neq_lit = ((CypherAstLiteralInt *) bo2->right)->value;
        else
        {
            JsonbValue pv;

            /* by value: 42.0 is 42 */
            if (!resolve_param_value(bo2->right, &pv) ||
                pv.type != jbvNumeric ||
                !cypher_numeric_exact_int64(pv.val.numeric, &neq_lit))
                return NULL;
        }
        pa2 = (CypherAstPropAccess *) bo2->left;
        if (pa2->expr == NULL || pa2->expr->tag != CYP_AST_IDENT ||
            strcmp(((CypherAstIdent *) pa2->expr)->name, fofvar) != 0 ||
            strcmp(pa2->prop_name, idprop) != 0)
            return NULL;
    }

    /* NOT (p)-[:K]-(fof), single undirected hop over the chain type */
    {
        CypherAstUnaryOp *uo;
        CypherAstExistsSubquery *es;
        CypherAstNode *pat;
        CypherAstPatternPath *pp;
        CypherAstNodePattern *np1, *np2;
        CypherAstRelPattern *rp;

        if (notpat_ast->tag != CYP_AST_UNARY_OP)
            return NULL;
        uo = (CypherAstUnaryOp *) notpat_ast;
        if (uo->op != CYP_UNARY_NOT || uo->operand == NULL ||
            uo->operand->tag != CYP_AST_EXISTS_SUBQUERY)
            return NULL;
        es = (CypherAstExistsSubquery *) uo->operand;
        if (!es->is_pattern_predicate || es->where != NULL ||
            es->inner_query != NULL || es->pattern == NULL)
            return NULL;
        pat = es->pattern;
        if (pat->tag == CYP_AST_PATTERN)
        {
            CypherAstPattern *p2 = (CypherAstPattern *) pat;

            if (p2->paths.count != 1)
                return NULL;
            pat = p2->paths.items[0];
        }
        if (pat->tag != CYP_AST_PATTERN_PATH)
            return NULL;
        pp = (CypherAstPatternPath *) pat;
        if (pp->elements.count != 3 ||
            pp->elements.items[0]->tag != CYP_AST_NODE_PATTERN ||
            pp->elements.items[1]->tag != CYP_AST_REL_PATTERN ||
            pp->elements.items[2]->tag != CYP_AST_NODE_PATTERN)
            return NULL;
        np1 = (CypherAstNodePattern *) pp->elements.items[0];
        np2 = (CypherAstNodePattern *) pp->elements.items[2];
        rp = (CypherAstRelPattern *) pp->elements.items[1];
        if (rp->direction != CYP_REL_BOTH || rp->var_length ||
            rp->types.count != 1 || rp->properties != NULL ||
            rp->min_hops != NULL || rp->max_hops != NULL)
            return NULL;
        {
            CypherAstNode *tn = rp->types.items[0];
            const char *tname = (tn->tag == CYP_AST_LITERAL_STRING)
                ? ((CypherAstLiteralString *) tn)->value
                : (tn->tag == CYP_AST_IDENT)
                  ? ((CypherAstIdent *) tn)->name : NULL;

            if (tname == NULL || strcmp(tname, exp1->edge_types[0]) != 0)
                return NULL;
        }
        if (np1->variable == NULL || np2->variable == NULL ||
            np1->labels.count != 0 || np2->labels.count != 0 ||
            np1->label_or_groups.count != 0 || np2->label_or_groups.count != 0 ||
            np1->properties != NULL || np2->properties != NULL)
            return NULL;
        if (!((strcmp(np1->variable, pvar) == 0 &&
               strcmp(np2->variable, fofvar) == 0) ||
              (strcmp(np1->variable, fofvar) == 0 &&
               strcmp(np2->variable, pvar) == 0)))
            return NULL;
    }

    /* labels: mid + fof persons, tag; scan label elidable for the hot
     * column's node type */
    if (!w103_label_tid((exp1->dst_label_count == 1)
                        ? exp1->dst_labels[0] : exp1->dst_label, &tid_mid) ||
        !w103_label_tid((exp2->dst_label_count == 1)
                        ? exp2->dst_labels[0] : exp2->dst_label, &tid_fof) ||
        !w103_label_tid((exp_tag->dst_label_count == 1)
                        ? exp_tag->dst_labels[0] : exp_tag->dst_label,
                        &tid_tag) ||
        !w103_label_tid((scan->label_count == 1)
                        ? scan->labels[0] : scan->label, &tid_person))
        return NULL;
    if (tid_person < 0 || tid_fof < 0)
        return NULL;            /* the hot id column is per node type */
    if (exp_close->dst_label != NULL || exp_close->dst_label_count > 0)
        return NULL;            /* p is bound; a label here re-checks */

    /* the scope, graph and store gates every store-counting tier applies */
    if (cypher_exec_scope_active(ctx) ||
        !pdb_ctx_default_graph(ctx) ||
        !fused_csr_edges_overlayable() || !native_hot_epoch_fresh() ||
        !agg_touched_begin())
        return NULL;
    t_knows = graph_store_get_edge_type_id(exp1->edge_types[0]);
    t_int = graph_store_get_edge_type_id(exp_tag->edge_types[0]);
    if (t_knows < 0 || t_int < 0)
        return NULL;
    nbr_idx_base = graph_store_neighbor_indices_base();
    ntypes = graph_store_node_type_ids_base();
    if (nbr_idx_base == NULL || ntypes == NULL)
        return NULL;
    hot_slot = graph_store_hot_prop_lookup(idprop, tid_fof);
    if (hot_slot < 0)
        return NULL;
    if (!graph_store_hot_prop_col(hot_slot, &hot_col))
        return NULL;

    /* anchored scans only.  A single-key {id: lit} anchor resolves
     * through the hot-id probe (pdb_hot_id_probe_resolve: the label's
     * clean `id` column proves the candidates from the store, where
     * the generic scan exec's GIN probe rechecks every node holding
     * that value under any key); anything else goes through the
     * plan. */
    if (scan->node_id_filter < 0 && scan->inline_props == NULL &&
        scan->id_list_filter == NULL)
        return NULL;
    {
        bool resolved = false;
        bool empty_anchor = false;

        if (scan->inline_props != NULL && scan->scan_where_expr == NULL &&
            scan->node_id_filter < 0 && scan->id_list_filter == NULL &&
            scan->label_or_group_count == 0)
        {
            CypherExecRow dummy;
            Datum props_datum;
            int dslot_count = ctx->vars->count > 0 ? ctx->vars->count : 1;

            cypher_row_init(&dummy, dslot_count);
            props_datum = cypher_eval_expr(scan->inline_props, &dummy, ctx);
            if (DatumGetPointer(props_datum) != NULL)
            {
                Jsonb *pj = DatumGetJsonbP(props_datum);
                int64 probe_id2;
                int64 *rids = NULL;
                int    nrids = 0;
                const char *probe_label = (scan->label_count == 1)
                    ? scan->labels[0] : scan->label;

                if (JB_ROOT_IS_OBJECT(pj) &&
                    JsonContainerSize(&pj->root) == 1 &&
                    probe_label != NULL &&
                    inline_map_id_value(props_datum, &probe_id2) &&
                    pdb_hot_id_probe_resolve(probe_label, probe_id2,
                                             &rids, &nrids))
                {
                    if (nrids == 1)
                    {
                        p_id = rids[0];
                        resolved = true;
                    }
                    else if (nrids == 0)
                    {
                        resolved = true;
                        empty_anchor = true;
                    }
                    else
                    {
                        pfree(rids);
                        return NULL;    /* multi-anchor */
                    }
                    if (rids)
                        pfree(rids);
                }
            }
        }
        if (resolved && empty_anchor)
        {
            rs = palloc0(sizeof(CypherResultSet));
            cypher_rs_init(rs);
            pdb_log_agg_sql("fof_meet", "(no anchor)");
            graph_store_record_fof_meet();
            graph_store_record_count_store();
            return rs;
        }
        if (!resolved)
        {
            anchor_rs = cypher_exec_plan((CypherPlanNode *) scan, ctx);
            if (anchor_rs == NULL)
                return NULL;
            if (anchor_rs->row_count == 0)
            {
                rs = palloc0(sizeof(CypherResultSet));
                cypher_rs_init(rs);
                pdb_log_agg_sql("fof_meet", "(no anchor)");
                graph_store_record_fof_meet();
                graph_store_record_count_store();
                return rs;
            }
            if (anchor_rs->row_count != 1)
                return NULL;    /* multi-anchor: general executor */
            aslot = cypher_var_table_lookup(ctx->vars, pvar);
            if (aslot < 0 || aslot >= anchor_rs->rows[0].slot_count ||
                anchor_rs->rows[0].nulls[aslot] ||
                !cypher_jsonb_get_field_int64(anchor_rs->rows[0].values[aslot],
                                              PDB_KEY_SYS_ID, &p_id))
                return NULL;
        }
    }
    p_idx = graph_store_node_index(p_id);
    agg_touched_arrival(p_idx);
    if (p_idx < 0)
        return NULL;

    /* ---- the walk ----
     * A source the view's edge ops touch reads its adjacency as the
     * view's copy (base -1, arrivals by id), so a touched source does
     * not decline: under a steady stream of new friendships and likes
     * most sources are touched.  An arrival the base does not hold
     * still declines: its type and column are not in the base. */
    memset(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int32);
    hctl.entrysize = sizeof(W110F);
    hctl.hcxt = CurrentMemoryContext;
    fset = hash_create("w110_friends", 4096, &hctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    {
        int64 *nbrs; int16 *types; int64 *eids; int8 *dirs;
        int32 cnt; int64 base; int32 *cnx = NULL;

        int8 d8;
        if (!graph_store_neighbor_band_at_view(p_idx, t_knows, (int8) -1, &nbrs, &types, &eids,
                                         &dirs, &cnt, &base, &cnx))
            goto bail;
        for (d8 = 0; d8 <= 1; d8++)
        {
            int32 lo = 0, hi = cnt;

            (void) graph_store_typed_run_range(base, cnt, t_knows, d8,
                                               &lo, &hi);
            for (k = lo; k < hi; k++)
            {
                int32 fidx;
                bool found;

                if (types[k] != t_knows || dirs[k] != d8)
                    continue;   /* a store without typed runs */
                fidx = (base >= 0) ? nbr_idx_base[base + k]
                             : (cnx ? cnx[k] : graph_store_node_index(nbrs[k]));
                agg_touched_arrival(fidx);
                if (fidx < 0)
                    goto bail;
                fe = (W110F *) hash_search(fset, &fidx, HASH_ENTER, &found);
                if (!found)
                    fe->cnt = 0;
                fe->cnt++;      /* parallel p--friend edges */
            }
        }
    }

    memset(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int32);
    hctl.entrysize = sizeof(W110Cand);
    hctl.hcxt = CurrentMemoryContext;
    cand = hash_create("w110_cand", 32768, &hctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    hash_seq_init(&seq, fset);
    while ((fe = (W110F *) hash_seq_search(&seq)) != NULL)
    {
        int64 *nbrs; int16 *types; int64 *eids; int8 *dirs;
        int32 cnt; int64 base; int32 *cnx = NULL;

        CHECK_FOR_INTERRUPTS();
        if (tid_mid >= 0 && ntypes[fe->idx] != tid_mid)
            continue;           /* the anonymous mid is labelled */
        int8 d8;
        if (!graph_store_neighbor_band_at_view(fe->idx, t_knows, (int8) -1, &nbrs, &types, &eids,
                                         &dirs, &cnt, &base, &cnx))
        {
            hash_seq_term(&seq);
            goto bail;
        }
        for (d8 = 0; d8 <= 1; d8++)
        {
        int32 lo = 0, hi = cnt;

        (void) graph_store_typed_run_range(base, cnt, t_knows, d8, &lo, &hi);
        for (k = lo; k < hi; k++)
        {
            int32 cidx;
            bool found;

            if (types[k] != t_knows || dirs[k] != d8)
                continue;
            cidx = (base >= 0) ? nbr_idx_base[base + k]
                             : (cnx ? cnx[k] : graph_store_node_index(nbrs[k]));
            agg_touched_arrival(cidx);
            if (cidx < 0)
            {
                hash_seq_term(&seq);
                goto bail;
            }
            if (cidx == p_idx && fe->cnt < 2)
                continue;       /* trail: e2 must differ from e1 */
            if (hash_search(fset, &cidx, HASH_FIND, NULL) != NULL)
                continue;       /* the anti-join: a direct friend */
            if (ntypes[cidx] != tid_fof)
                continue;
            {
                int64 hv = pdb_hotcol_at(&hot_col, cidx);

                if (hv != PDB_HOT_PROP_SENTINEL && hv == neq_lit)
                    continue;   /* the id-NEQ exclusion */
                ce = (W110Cand *) hash_search(cand, &cidx, HASH_ENTER,
                                              &found);
                if (!found)
                {
                    ce->score = 0;
                    ce->hot_id = hv;
                    ce->node_id = graph_store_node_id_at(cidx);
                    if (hv == PDB_HOT_PROP_SENTINEL)
                        nsent++;
                }
            }
        }
        }
    }

    /* sentinel resolution: ONE SQL evaluating the exact NEQ (present,
     * not json null, not numerically equal -- the evaluator's truth)
     * and returning the id for ordering.  A KEPT member whose id
     * leaves int64 declines late (nothing emitted).  The store keeps
     * no integer column for a property holding a number that is not an
     * exact int64, so today the members asked about here have no id or
     * one that is not a number; the test of the text before the cast
     * is what keeps the cast from raising if that ever changes. */
    if (nsent > 0)
    {
        StringInfoData sql;
        bool first = true;
        int  ret;
        int  r;
        HTAB *keep;
        typedef struct { int64 node_id; int64 idv; } W110Keep;
        W110Keep *ke;

        memset(&hctl, 0, sizeof(hctl));
        hctl.keysize = sizeof(int64);
        hctl.entrysize = sizeof(W110Keep);
        hctl.hcxt = CurrentMemoryContext;
        keep = hash_create("w110_sent", 256, &hctl,
                           HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        initStringInfo(&sql);
        appendStringInfo(&sql,
                         "SELECT n.node_id, CASE WHEN jsonb_typeof(n.properties->%s)"
                         " = 'number' AND n.properties->>%s ~ '^-?[0-9]{1,18}$' THEN"
                         " (n.properties->>%s)::bigint END FROM pdb_nodes n "
                         "WHERE n.node_id IN (",
                         quote_literal_cstr(idprop), quote_literal_cstr(idprop),
                         quote_literal_cstr(idprop));
        hash_seq_init(&seq, cand);
        while ((ce = (W110Cand *) hash_seq_search(&seq)) != NULL)
        {
            if (ce->hot_id != PDB_HOT_PROP_SENTINEL)
                continue;
            appendStringInfo(&sql, "%s%ld", first ? "" : ",",
                             (long) ce->node_id);
            first = false;
        }
        appendStringInfo(&sql,
            ") AND jsonb_typeof(n.properties->%s) <> 'null' "
            "AND NOT n.properties @> jsonb_build_object(%s, %ld::numeric)",
            quote_literal_cstr(idprop), quote_literal_cstr(idprop),
            (long) neq_lit);
        cypher_scope_clause_declined(&sql, "n", PDB_SCOPE_NODE, ctx);
        pdb_log_agg_sql("fof_meet", sql.data);
        ret = SPI_execute(sql.data, true, 0);
        pfree(sql.data);
        if (ret != SPI_OK_SELECT)
            goto bail;
        for (r = 0; r < (int) SPI_processed; r++)
        {
            bool nid_null, iv_null;
            int64 nid = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[r],
                            SPI_tuptable->tupdesc, 1, &nid_null));
            Datum ivd = SPI_getbinval(SPI_tuptable->vals[r],
                            SPI_tuptable->tupdesc, 2, &iv_null);
            bool found;

            if (iv_null)
            {
                /* a KEPT member whose id is not an int64-sortable
                 * number: the sort key leaves the hot column's order */
                SPI_freetuptable(SPI_tuptable);
                goto bail;
            }
            ke = (W110Keep *) hash_search(keep, &nid, HASH_ENTER, &found);
            ke->idv = DatumGetInt64(ivd);
        }
        SPI_freetuptable(SPI_tuptable);
        hash_seq_init(&seq, cand);
        while ((ce = (W110Cand *) hash_seq_search(&seq)) != NULL)
        {
            if (ce->hot_id != PDB_HOT_PROP_SENTINEL)
                continue;
            ke = (W110Keep *) hash_search(keep, &ce->node_id, HASH_FIND,
                                          NULL);
            if (ke == NULL)
                ce->score = -1;         /* excluded by the NEQ */
            else
                ce->hot_id = ke->idv;
        }
        agg_hash_drop(keep);
    }

    /* the anchor's interest multiset */
    memset(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int32);
    hctl.entrysize = sizeof(W110T);
    hctl.hcxt = CurrentMemoryContext;
    tmap = hash_create("w110_tags", 1024, &hctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    {
        int64 *nbrs; int16 *types; int64 *eids; int8 *dirs;
        int32 cnt; int64 base; int32 *cnx = NULL;
        if (!graph_store_neighbor_band_at_view(p_idx, t_int, 0, &nbrs, &types, &eids,
                                         &dirs, &cnt, &base, &cnx))
            goto bail;
        {
        int32 lo = 0, hi = cnt;

        (void) graph_store_typed_run_range(base, cnt, t_int, 0, &lo, &hi);
        for (k = lo; k < hi; k++)
        {
            int32 tidx;
            bool found;

            if (types[k] != t_int || dirs[k] != 0)
                continue;       /* outgoing interest edges */
            tidx = (base >= 0) ? nbr_idx_base[base + k]
                             : (cnx ? cnx[k] : graph_store_node_index(nbrs[k]));
            agg_touched_arrival(tidx);
            if (tidx < 0)
                goto bail;
            if (tid_tag >= 0 && ntypes[tidx] != tid_tag)
                continue;
            te = (W110T *) hash_search(tmap, &tidx, HASH_ENTER, &found);
            if (!found)
                te->cnt = 0;
            te->cnt++;
        }
        }
    }

    /* score each candidate */
    hash_seq_init(&seq, cand);
    while ((ce = (W110Cand *) hash_seq_search(&seq)) != NULL)
    {
        int64 *nbrs; int16 *types; int64 *eids; int8 *dirs;
        int32 cnt; int64 base; int32 *cnx = NULL;

        CHECK_FOR_INTERRUPTS();
        if (ce->score < 0)
            continue;           /* excluded sentinel */
        if (!graph_store_neighbor_band_at_view(ce->idx, t_int, 0, &nbrs, &types, &eids,
                                         &dirs, &cnt, &base, &cnx))
        {
            hash_seq_term(&seq);
            goto bail;
        }
        {
        int32 lo = 0, hi = cnt;

        (void) graph_store_typed_run_range(base, cnt, t_int, 0, &lo, &hi);
        for (k = lo; k < hi; k++)
        {
            int32 tidx;

            if (types[k] != t_int || dirs[k] != 0)
                continue;
            tidx = (base >= 0) ? nbr_idx_base[base + k]
                             : (cnx ? cnx[k] : graph_store_node_index(nbrs[k]));
            agg_touched_arrival(tidx);
            if (tidx < 0)
            {
                hash_seq_term(&seq);
                goto bail;
            }
            te = (W110T *) hash_search(tmap, &tidx, HASH_FIND, NULL);
            /* the anchor itself as a candidate: its own interest edge
             * is among the anchor's, and two hops of one clause never
             * bind one relationship */
            if (te != NULL)
                ce->score += te->cnt -
                    ((ce->idx == p_idx &&
                      exp_close->pattern_seq == exp_tag->pattern_seq) ? 1 : 0);
        }
        }
    }

    /* collect, merge same-id triples, sort, truncate, fetch, emit */
    {
        W110Row *rows;
        int nrows = 0, cap;
        HTAB *dup;
        typedef struct { int64 idv; int n; } W110Dup;
        W110Dup *de;
        bool have_dup = false;
        StringInfoData sql;
        int ret, r, emit_n;
        int slot_count;

        cap = (int) hash_get_num_entries(cand) + 1;
        rows = palloc(sizeof(W110Row) * cap);
        memset(&hctl, 0, sizeof(hctl));
        hctl.keysize = sizeof(int64);
        hctl.entrysize = sizeof(W110Dup);
        hctl.hcxt = CurrentMemoryContext;
        dup = hash_create("w110_dup", 4096, &hctl,
                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        hash_seq_init(&seq, cand);
        while ((ce = (W110Cand *) hash_seq_search(&seq)) != NULL)
        {
            bool found;

            if (ce->score <= 0)
                continue;       /* no shared tag: the inner MATCH is empty */
            rows[nrows].node_id = ce->node_id;
            rows[nrows].score = ce->score;
            rows[nrows].id_val = ce->hot_id;
            rows[nrows].id_jb = (Datum) 0;
            rows[nrows].p1_jb = (Datum) 0;
            rows[nrows].p2_jb = (Datum) 0;
            rows[nrows].p1_null = true;
            rows[nrows].p2_null = true;
            rows[nrows].merged_away = false;
            de = (W110Dup *) hash_search(dup, &ce->hot_id, HASH_ENTER,
                                         &found);
            if (!found)
                de->n = 0;
            de->n++;
            if (de->n > 1)
                have_dup = true;
            nrows++;
        }
        agg_hash_drop(dup);

        /* groups merge only when the FULL key triple matches; equal ids
         * are the only candidates.  Rare enough that the late decline
         * keeps this tier honest without carrying prop-merge machinery
         * (the general executor computes merged groups exactly). */
        if (have_dup)
        {
            pfree(rows);
            goto bail;
        }

        qsort(rows, nrows, sizeof(W110Row), w110_row_cmp);
        emit_n = (agg->limit_hint < nrows) ? agg->limit_hint : nrows;

        /* names for the EMITTED rows only, one SQL */
        if (emit_n > 0)
        {
            initStringInfo(&sql);
            appendStringInfo(&sql,
                "SELECT n.node_id, n.properties->%s, n.properties->%s "
                "FROM pdb_nodes n WHERE n.node_id IN (",
                quote_literal_cstr(prop1), quote_literal_cstr(prop2));
            for (i = 0; i < emit_n; i++)
                appendStringInfo(&sql, "%s%ld", i ? "," : "",
                                 (long) rows[i].node_id);
            appendStringInfoChar(&sql, ')');
            cypher_scope_clause_declined(&sql, "n", PDB_SCOPE_NODE, ctx);
            pdb_log_agg_sql("fof_meet", sql.data);
            ret = SPI_execute(sql.data, true, 0);
            pfree(sql.data);
            if (ret != SPI_OK_SELECT)
            {
                pfree(rows);
                goto bail;
            }
            for (r = 0; r < (int) SPI_processed; r++)
            {
                bool n1_null, n2_null;
                int64 nid = DatumGetInt64(SPI_getbinval(
                                SPI_tuptable->vals[r],
                                SPI_tuptable->tupdesc, 1, &n1_null));
                Datum d1 = SPI_getbinval(SPI_tuptable->vals[r],
                                SPI_tuptable->tupdesc, 2, &n1_null);
                Datum d2 = SPI_getbinval(SPI_tuptable->vals[r],
                                SPI_tuptable->tupdesc, 3, &n2_null);

                for (i = 0; i < emit_n; i++)
                {
                    if (rows[i].node_id != nid)
                        continue;
                    if (!n1_null)
                    {
                        rows[i].p1_jb = datumCopy(d1, false, -1);
                        rows[i].p1_null = false;
                    }
                    if (!n2_null)
                    {
                        rows[i].p2_jb = datumCopy(d2, false, -1);
                        rows[i].p2_null = false;
                    }
                    break;
                }
            }
            SPI_freetuptable(SPI_tuptable);
        }

        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);
        slot_count = agg->group_count + agg->agg_count;
        if (ctx->vars->count > slot_count)
            slot_count = ctx->vars->count;
        for (i = 0; i < emit_n; i++)
        {
            CypherExecRow out_row;
            int j;

            cypher_row_init(&out_row, slot_count);
            out_row.values[0] = cypher_make_jsonb_int(rows[i].id_val);
            out_row.nulls[0] = false;
            out_row.values[1] = rows[i].p1_jb;
            out_row.nulls[1] = rows[i].p1_null;
            out_row.values[2] = rows[i].p2_jb;
            out_row.nulls[2] = rows[i].p2_null;
            out_row.values[3] = cypher_make_jsonb_int(rows[i].score);
            out_row.nulls[3] = false;
            for (j = 0; j < agg->group_count; j++)
            {
                if (agg->group_keys[j].alias)
                {
                    int gs = cypher_var_table_lookup(ctx->vars,
                                agg->group_keys[j].alias);

                    if (gs >= 0 && gs < slot_count)
                    {
                        out_row.values[gs] = out_row.values[j];
                        out_row.nulls[gs] = out_row.nulls[j];
                    }
                }
            }
            if (agg->agg_items[0].alias)
            {
                int as = cypher_var_table_lookup(ctx->vars,
                            agg->agg_items[0].alias);

                if (as >= 0 && as < slot_count)
                {
                    out_row.values[as] = out_row.values[3];
                    out_row.nulls[as] = false;
                }
            }
            cypher_rs_add_row(rs, &out_row);
        }
        rs->pre_sorted = true;
        pfree(rows);
    }

    agg_hash_drop(fset);
    agg_hash_drop(cand);
    agg_hash_drop(tmap);
    pdb_log_agg_sql("fof_meet", "(set walk, no rows)");
    if (agg_touched_hit) goto bail;
    graph_store_record_fof_meet();
    graph_store_record_count_store();
    return rs;

bail:
    if (fset)
        agg_hash_drop(fset);
    if (cand)
        agg_hash_drop(cand);
    if (tmap)
        agg_hash_drop(tmap);
    return NULL;
}

/* The fof anti-join COUNT -- try_fof_meet_pushdown's frontier phase
 * with the meet cut off.  count(DISTINCT fof) over
 *   (p {id: lit})-[:T]-(f)-[:T]-(fof)
 *   WHERE NOT (p)-[:T]-(fof) AND fof.id <> lit
 * is the size of the frontier minus the friend set, under the trail
 * rule at the anchor and the id-NEQ through the clean hot column
 * (sentinel members resolved by ONE batched SQL -- kept = passes the
 * exact NEQ; a count needs no id back).  A bare fof takes its node
 * type from the chain type's endpoint proof when both sides prove
 * the same single clean type.  Every deviation declines to the
 * general executor. */
static CypherResultSet *
try_fof_anti_count(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
    CypherPlanNode *n;
    CypherPlanExpand *exp2, *exp1;
    CypherPlanFilter *fil;
    CypherPlanScanNodes *scan;
    const char *pvar, *fofvar, *arg;
    const char *idprop = NULL;
    CypherAstNode *neq_ast = NULL, *notpat_ast = NULL;
    int64 neq_lit = 0;
    bool  distinct;
    int16 t_knows;
    int16 tid_fof = -1, tid_mid = -1, tid_person = -1;
    const int32 *nbr_idx_base;
    const int16 *ntypes;
    PdbHotCol hot_col = {0};
    int   hot_slot;
    int64 p_id = 0;
    int32 p_idx;
    HTAB *fset = NULL, *cand = NULL;
    HASHCTL hctl;
    typedef struct { int32 idx; int cnt; } W118F;
    typedef struct { int32 idx; int64 hot_id; int64 node_id; } W118C;
    W118F *fe;
    W118C *ce;
    HASH_SEQ_STATUS seq;
    int   i, k;
    int   nsent = 0;
    int64 kept_sent = 0;
    int64 cnt64;

    if (!plexaridb_count_store_paths)
        return NULL;
    if (!agg_is_single_count(agg, &distinct, &arg) || !distinct)
        return NULL;

    /* the plan shape: Filter <- Expand <- Expand <- anchored Scan */
    n = agg->base.child;
    if (n == NULL || n->tag != CYP_PLAN_FILTER)
        return NULL;
    fil = (CypherPlanFilter *) n;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_EXPAND)
        return NULL;
    exp2 = (CypherPlanExpand *) n;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_EXPAND)
        return NULL;
    exp1 = (CypherPlanExpand *) n;
    n = n->child;
    if (n == NULL || n->tag != CYP_PLAN_SCAN_NODES)
        return NULL;
    scan = (CypherPlanScanNodes *) n;
    if (n->child != NULL)
        return NULL;

    pvar = scan->variable;
    if (pvar == NULL)
        return NULL;
    if (exp2->dst_var == NULL || strcmp(arg, exp2->dst_var) != 0)
        return NULL;
    fofvar = exp2->dst_var;

    /* chain hops: one shared type, undirected, scan -> f -> fof */
    if (exp1->edge_type_count != 1 || exp2->edge_type_count != 1 ||
        strcmp(exp1->edge_types[0], exp2->edge_types[0]) != 0 ||
        exp1->direction != CYP_REL_BOTH || exp2->direction != CYP_REL_BOTH ||
        exp1->src_var == NULL || strcmp(exp1->src_var, pvar) != 0 ||
        exp1->dst_var == NULL || exp2->src_var == NULL ||
        strcmp(exp2->src_var, exp1->dst_var) != 0)
        return NULL;

    /* clean expands (exp2 may carry the pushed NEQ as dst_where) */
    {
        CypherPlanExpand *exps[2];

        exps[0] = exp1;
        exps[1] = exp2;
        for (i = 0; i < 2; i++)
        {
            CypherPlanExpand *e = exps[i];

            if (e->same_src_dst || e->edge_inline_props ||
                e->edge_where_expr || e->dst_inline_props ||
                e->dst_id_subquery_sql || e->dst_id_subquery_sql_param_name ||
                e->anti_join_count > 0 || e->triadic_src_var ||
                e->spatial_box ||
                e->sample_limit > 0 || e->path_slot >= 0 ||
                e->edge_already_bound || e->dst_label_count > 1)
                return NULL;
            if (e->dst_where_expr != NULL && e != exp2)
                return NULL;
        }
    }

    /* The NEQ and the NOT-pattern, decomposed as in
     * try_fof_meet_pushdown: both in the Filter AND, or the NEQ pushed
     * into exp2's dst_where. */
    {
        CypherAstNode *fast = fil->predicate ? fil->predicate->ast_expr : NULL;

        if (fast == NULL)
            return NULL;
        if (fast->tag == CYP_AST_BINARY_OP &&
            ((CypherAstBinaryOp *) fast)->op == CYP_OP_AND)
        {
            CypherAstBinaryOp *bo2 = (CypherAstBinaryOp *) fast;

            if (bo2->left && bo2->left->tag == CYP_AST_BINARY_OP)
            {
                neq_ast = bo2->left;
                notpat_ast = bo2->right;
            }
            else
            {
                neq_ast = bo2->right;
                notpat_ast = bo2->left;
            }
            if (exp2->dst_where_expr != NULL)
                return NULL;
        }
        else
        {
            notpat_ast = fast;
            neq_ast = exp2->dst_where_expr;
        }
        if (neq_ast == NULL || notpat_ast == NULL)
            return NULL;
    }

    /* NEQ: fof.<idprop> <> <int literal / _pdb_lit param> */
    {
        CypherAstBinaryOp *bo2;
        CypherAstPropAccess *pa2;

        if (neq_ast->tag != CYP_AST_BINARY_OP)
            return NULL;
        bo2 = (CypherAstBinaryOp *) neq_ast;
        if (bo2->op != CYP_OP_NEQ ||
            bo2->left == NULL || bo2->left->tag != CYP_AST_PROP_ACCESS ||
            bo2->right == NULL)
            return NULL;
        if (bo2->right->tag == CYP_AST_LITERAL_INT)
            neq_lit = ((CypherAstLiteralInt *) bo2->right)->value;
        else
        {
            JsonbValue pv;

            /* by value: 42.0 is 42 */
            if (!resolve_param_value(bo2->right, &pv) ||
                pv.type != jbvNumeric ||
                !cypher_numeric_exact_int64(pv.val.numeric, &neq_lit))
                return NULL;
        }
        pa2 = (CypherAstPropAccess *) bo2->left;
        if (pa2->expr == NULL || pa2->expr->tag != CYP_AST_IDENT ||
            strcmp(((CypherAstIdent *) pa2->expr)->name, fofvar) != 0 ||
            pa2->prop_name == NULL)
            return NULL;
        idprop = pa2->prop_name;
    }

    /* NOT (p)-[:T]-(fof), single undirected hop over the chain type */
    {
        CypherAstUnaryOp *uo;
        CypherAstExistsSubquery *es;
        CypherAstNode *pat;
        CypherAstPatternPath *pp;
        CypherAstNodePattern *np1, *np2;
        CypherAstRelPattern *rp;

        if (notpat_ast->tag != CYP_AST_UNARY_OP)
            return NULL;
        uo = (CypherAstUnaryOp *) notpat_ast;
        if (uo->op != CYP_UNARY_NOT || uo->operand == NULL ||
            uo->operand->tag != CYP_AST_EXISTS_SUBQUERY)
            return NULL;
        es = (CypherAstExistsSubquery *) uo->operand;
        if (!es->is_pattern_predicate || es->where != NULL ||
            es->inner_query != NULL || es->pattern == NULL)
            return NULL;
        pat = es->pattern;
        if (pat->tag == CYP_AST_PATTERN)
        {
            CypherAstPattern *p2 = (CypherAstPattern *) pat;

            if (p2->paths.count != 1)
                return NULL;
            pat = p2->paths.items[0];
        }
        if (pat->tag != CYP_AST_PATTERN_PATH)
            return NULL;
        pp = (CypherAstPatternPath *) pat;
        if (pp->elements.count != 3 ||
            pp->elements.items[0]->tag != CYP_AST_NODE_PATTERN ||
            pp->elements.items[1]->tag != CYP_AST_REL_PATTERN ||
            pp->elements.items[2]->tag != CYP_AST_NODE_PATTERN)
            return NULL;
        np1 = (CypherAstNodePattern *) pp->elements.items[0];
        np2 = (CypherAstNodePattern *) pp->elements.items[2];
        rp = (CypherAstRelPattern *) pp->elements.items[1];
        if (rp->direction != CYP_REL_BOTH || rp->var_length ||
            rp->types.count != 1 || rp->properties != NULL ||
            rp->min_hops != NULL || rp->max_hops != NULL)
            return NULL;
        {
            CypherAstNode *tn = rp->types.items[0];
            const char *tname = (tn->tag == CYP_AST_LITERAL_STRING)
                ? ((CypherAstLiteralString *) tn)->value
                : (tn->tag == CYP_AST_IDENT)
                  ? ((CypherAstIdent *) tn)->name : NULL;

            if (tname == NULL || strcmp(tname, exp1->edge_types[0]) != 0)
                return NULL;
        }
        if (np1->variable == NULL || np2->variable == NULL ||
            np1->labels.count != 0 || np2->labels.count != 0 ||
            np1->label_or_groups.count != 0 || np2->label_or_groups.count != 0 ||
            np1->properties != NULL || np2->properties != NULL)
            return NULL;
        if (!((strcmp(np1->variable, pvar) == 0 &&
               strcmp(np2->variable, fofvar) == 0) ||
              (strcmp(np1->variable, fofvar) == 0 &&
               strcmp(np2->variable, pvar) == 0)))
            return NULL;
    }

    /* labels: mid and fof bare or elidable; a BARE fof takes its node
     * type from the endpoint proof (both sides of the chain type must
     * prove the same ONE clean type). */
    if (!w103_label_tid((exp1->dst_label_count == 1)
                        ? exp1->dst_labels[0] : exp1->dst_label, &tid_mid) ||
        !w103_label_tid((exp2->dst_label_count == 1)
                        ? exp2->dst_labels[0] : exp2->dst_label, &tid_fof) ||
        !w103_label_tid((scan->label_count == 1)
                        ? scan->labels[0] : scan->label, &tid_person))
        return NULL;
    if (tid_fof < 0)
    {
        const char *ns[4], *nd[4];
        int  cs = graph_store_edge_endpoint_type_names(exp1->edge_types[0],
                                                       false, ns, 4);
        int  cd = graph_store_edge_endpoint_type_names(exp1->edge_types[0],
                                                       true, nd, 4);
        int16 tid0 = -1;

        if (cs != 1 || cd != 1 || strcmp(ns[0], nd[0]) != 0 ||
            !graph_store_node_label_elidable(ns[0], &tid0) || tid0 < 0)
            return NULL;
        tid_fof = tid0;
    }
    if (tid_person < 0)
        return NULL;            /* the anchor probe needs the label */

    /* the scope, graph and store gates every store-counting tier applies */
    if (cypher_exec_scope_active(ctx) ||
        !pdb_ctx_default_graph(ctx) ||
        !fused_csr_edges_overlayable() || !native_hot_epoch_fresh() ||
        !agg_touched_begin())
        return NULL;
    t_knows = graph_store_get_edge_type_id(exp1->edge_types[0]);
    if (t_knows < 0)
        return NULL;
    nbr_idx_base = graph_store_neighbor_indices_base();
    ntypes = graph_store_node_type_ids_base();
    if (nbr_idx_base == NULL || ntypes == NULL)
        return NULL;
    hot_slot = graph_store_hot_prop_lookup(idprop, tid_fof);
    if (hot_slot < 0)
        return NULL;
    if (!graph_store_hot_prop_col(hot_slot, &hot_col))
        return NULL;

    /* anchored scans only, resolved as try_fof_meet_pushdown does
     * (the hot-id probe for a single-key {id: lit} anchor) */
    if (scan->node_id_filter < 0 && scan->inline_props == NULL &&
        scan->id_list_filter == NULL)
        return NULL;
    {
        bool resolved = false;
        bool empty_anchor = false;

        if (scan->inline_props != NULL && scan->scan_where_expr == NULL &&
            scan->node_id_filter < 0 && scan->id_list_filter == NULL &&
            scan->label_or_group_count == 0)
        {
            CypherExecRow dummy;
            Datum props_datum;
            int dslot_count = ctx->vars->count > 0 ? ctx->vars->count : 1;

            cypher_row_init(&dummy, dslot_count);
            props_datum = cypher_eval_expr(scan->inline_props, &dummy, ctx);
            if (DatumGetPointer(props_datum) != NULL)
            {
                Jsonb *pj = DatumGetJsonbP(props_datum);
                int64 probe_id2;
                int64 *rids = NULL;
                int    nrids = 0;
                const char *probe_label = (scan->label_count == 1)
                    ? scan->labels[0] : scan->label;

                if (JB_ROOT_IS_OBJECT(pj) &&
                    JsonContainerSize(&pj->root) == 1 &&
                    probe_label != NULL &&
                    inline_map_id_value(props_datum, &probe_id2) &&
                    pdb_hot_id_probe_resolve(probe_label, probe_id2,
                                             &rids, &nrids))
                {
                    if (nrids == 1)
                    {
                        p_id = rids[0];
                        resolved = true;
                    }
                    else if (nrids == 0)
                    {
                        resolved = true;
                        empty_anchor = true;
                    }
                    else
                    {
                        pfree(rids);
                        return NULL;    /* multi-anchor */
                    }
                    if (rids)
                        pfree(rids);
                }
            }
        }
        if (resolved && empty_anchor)
        {
            pdb_log_agg_sql("fof_anti_count", "(no anchor)");
            graph_store_record_fof_anti_count();
            graph_store_record_count_store();
            return count_result_row(agg, ctx, 0);
        }
        if (!resolved)
        {
            CypherResultSet *anchor_rs;
            int aslot;

            anchor_rs = cypher_exec_plan((CypherPlanNode *) scan, ctx);
            if (anchor_rs == NULL)
                return NULL;
            if (anchor_rs->row_count == 0)
            {
                pdb_log_agg_sql("fof_anti_count", "(no anchor)");
                graph_store_record_fof_anti_count();
                graph_store_record_count_store();
                return count_result_row(agg, ctx, 0);
            }
            if (anchor_rs->row_count != 1)
                return NULL;    /* multi-anchor: general executor */
            aslot = cypher_var_table_lookup(ctx->vars, pvar);
            if (aslot < 0 || aslot >= anchor_rs->rows[0].slot_count ||
                anchor_rs->rows[0].nulls[aslot] ||
                !cypher_jsonb_get_field_int64(anchor_rs->rows[0].values[aslot],
                                              PDB_KEY_SYS_ID, &p_id))
                return NULL;
        }
    }
    p_idx = graph_store_node_index(p_id);
    agg_touched_arrival(p_idx);
    if (p_idx < 0)
        return NULL;

    /* ---- the walk: friend set, then frontier minus it ---- */
    memset(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int32);
    hctl.entrysize = sizeof(W118F);
    hctl.hcxt = CurrentMemoryContext;
    fset = hash_create("w118_friends", 4096, &hctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    {
        int64 *nbrs; int16 *types; int64 *eids; int8 *dirs;
        int32 cnt; int64 base; int32 *cnx = NULL;
        int8 d8;
        if (!graph_store_neighbor_band_at_view(p_idx, t_knows, (int8) -1, &nbrs, &types, &eids,
                                         &dirs, &cnt, &base, &cnx))
            goto bail;
        for (d8 = 0; d8 <= 1; d8++)
        {
            int32 lo = 0, hi = cnt;

            (void) graph_store_typed_run_range(base, cnt, t_knows, d8,
                                               &lo, &hi);
            for (k = lo; k < hi; k++)
            {
                int32 fidx;
                bool found;

                if (types[k] != t_knows || dirs[k] != d8)
                    continue;
                fidx = (base >= 0) ? nbr_idx_base[base + k]
                             : (cnx ? cnx[k] : graph_store_node_index(nbrs[k]));
                agg_touched_arrival(fidx);
                if (fidx < 0)
                    goto bail;
                fe = (W118F *) hash_search(fset, &fidx, HASH_ENTER, &found);
                if (!found)
                    fe->cnt = 0;
                fe->cnt++;
            }
        }
    }

    memset(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int32);
    hctl.entrysize = sizeof(W118C);
    hctl.hcxt = CurrentMemoryContext;
    cand = hash_create("w118_cand", 32768, &hctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    hash_seq_init(&seq, fset);
    while ((fe = (W118F *) hash_seq_search(&seq)) != NULL)
    {
        int64 *nbrs; int16 *types; int64 *eids; int8 *dirs;
        int32 cnt; int64 base; int32 *cnx = NULL;
        int8 d8;

        CHECK_FOR_INTERRUPTS();
        if (tid_mid >= 0 && ntypes[fe->idx] != tid_mid)
            continue;           /* the labelled mid */
        if (!graph_store_neighbor_band_at_view(fe->idx, t_knows, (int8) -1, &nbrs, &types, &eids,
                                         &dirs, &cnt, &base, &cnx))
        {
            hash_seq_term(&seq);
            goto bail;
        }
        for (d8 = 0; d8 <= 1; d8++)
        {
            int32 lo = 0, hi = cnt;

            (void) graph_store_typed_run_range(base, cnt, t_knows, d8,
                                               &lo, &hi);
            for (k = lo; k < hi; k++)
            {
                int32 cidx;
                bool found;

                if (types[k] != t_knows || dirs[k] != d8)
                    continue;
                cidx = (base >= 0) ? nbr_idx_base[base + k]
                             : (cnx ? cnx[k] : graph_store_node_index(nbrs[k]));
                agg_touched_arrival(cidx);
                if (cidx < 0)
                {
                    hash_seq_term(&seq);
                    goto bail;
                }
                if (cidx == p_idx && fe->cnt < 2)
                    continue;   /* trail: e2 must differ from e1 */
                if (hash_search(fset, &cidx, HASH_FIND, NULL) != NULL)
                    continue;   /* the anti-join: a direct friend */
                if (ntypes[cidx] != tid_fof)
                    continue;
                {
                    int64 hv = pdb_hotcol_at(&hot_col, cidx);

                    if (hv != PDB_HOT_PROP_SENTINEL && hv == neq_lit)
                        continue;   /* the id-NEQ exclusion */
                    ce = (W118C *) hash_search(cand, &cidx, HASH_ENTER,
                                               &found);
                    if (!found)
                    {
                        ce->hot_id = hv;
                        ce->node_id = graph_store_node_id_at(cidx);
                        if (hv == PDB_HOT_PROP_SENTINEL)
                            nsent++;
                    }
                }
            }
        }
    }

    /* sentinel resolution: ONE SQL evaluating the exact NEQ (present,
     * not json null, not numerically equal -- the evaluator's truth);
     * kept = the row count, no id needed back. */
    if (nsent > 0)
    {
        StringInfoData sql;
        bool first = true;
        int  ret;

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT n.node_id FROM pdb_nodes n WHERE n.node_id IN (");
        hash_seq_init(&seq, cand);
        while ((ce = (W118C *) hash_seq_search(&seq)) != NULL)
        {
            if (ce->hot_id != PDB_HOT_PROP_SENTINEL)
                continue;
            appendStringInfo(&sql, "%s%ld", first ? "" : ",",
                             (long) ce->node_id);
            first = false;
        }
        appendStringInfo(&sql,
            ") AND jsonb_typeof(n.properties->%s) <> 'null' "
            "AND NOT n.properties @> jsonb_build_object(%s, %ld::numeric)",
            quote_literal_cstr(idprop), quote_literal_cstr(idprop),
            (long) neq_lit);
        cypher_scope_clause_declined(&sql, "n", PDB_SCOPE_NODE, ctx);
        pdb_log_agg_sql("fof_anti_count", sql.data);
        ret = SPI_execute(sql.data, true, 0);
        pfree(sql.data);
        if (ret != SPI_OK_SELECT)
            goto bail;
        kept_sent = (int64) SPI_processed;
    }

    cnt64 = (int64) hash_get_num_entries(cand) - nsent + kept_sent;
    agg_hash_drop(fset);
    agg_hash_drop(cand);
    pdb_log_agg_sql("fof_anti_count", "(set walk, no rows)");
    if (agg_touched_hit) goto bail;
    graph_store_record_fof_anti_count();
    graph_store_record_count_store();
    return count_result_row(agg, ctx, cnt64);

bail:
    if (fset)
        agg_hash_drop(fset);
    if (cand)
        agg_hash_drop(cand);
    return NULL;
}

/*
 * The typed count for a caller row security or the engine's scope
 * restricts.  The tally by type cannot answer: it counts relationships
 * whose ends the caller may not see.  The store's runs can, under the
 * caller's masks (one verdict a node, by the caller's own policies and
 * scope): a relationship counts when its type and both its ends are
 * admitted.
 *
 * The masks are verdicts on the base's rows, so this answers only where
 * the base is the caller's snapshot of the graph: nothing pending or
 * folded beside it (the base alone), no node written since its build and
 * a build older than the snapshot (the label tally's licence), not on a
 * standby, and no projection in force.  Both labels must be ones the
 * store proves from the type alone, as the unrestricted tally requires;
 * a pattern end without a label is left to the SQL form.  The masks are
 * taken only where no policy runs on a node's own row, so nothing here
 * raises where the SQL form would not.  Any refusal returns NULL, and the
 * SQL form, which is the reference for the count, answers.
 */
static CypherResultSet *
count_edge_type_masked(CypherPlanAggregate *agg, CypherPlanExpand *exp,
                       CypherPlanScanNodes *scan, CypherExecContext *ctx)
{
    struct GsVisibility *vis;
    GsMasks    *m;
    const char *src_label, *dst_label;
    int16       tid = -1;
    int64       cnt = 0;
    bool        counted;

    if (!plexaridb_expand_csr_topology || pdb_gds_projection_in_force ||
        RecoveryInProgress() || pdb_ctx_graph(ctx) != 1)
        return NULL;
    /* The scan must stand for every node of its label: nothing pushed into
     * it that this count would not apply. */
    if (!cypher_scan_keeps_label(scan))
        return NULL;
    vis = cypher_exec_visibility(ctx);
    if (vis == NULL ||
        !cypher_visibility_store_base_alone(vis) ||
        !graph_store_node_tally_ready_filtered(vis))
        return NULL;
    src_label = (scan->label_count == 1) ? scan->labels[0] : scan->label;
    dst_label = (exp->dst_label_count == 1) ? exp->dst_labels[0] : exp->dst_label;
    if (src_label == NULL || dst_label == NULL)
        return NULL;
    /* Where the labels are not proved there is nothing to build masks for. */
    if (!count_endpoint_label_implied(exp->edge_types[0],
                                      exp->direction == CYP_REL_LEFT, src_label) ||
        !count_endpoint_label_implied(exp->edge_types[0],
                                      exp->direction == CYP_REL_RIGHT, dst_label))
        return NULL;
    m = gs_visibility_masks_by_verdict(vis);
    if (m == NULL)
        return NULL;
    /* The licence again, the type's id and the labels' proof, all read
     * after the masks: each is of the base then loaded, and the count
     * refuses unless that is still the base the masks are of.  Asked
     * before, they could be of a base replaced while the masks were built. */
    counted = graph_store_node_tally_ready_filtered(vis) &&
        (tid = graph_store_get_edge_type_id(exp->edge_types[0])) >= 0 &&
        /* The scan is the relationship's from side for RIGHT, to side for LEFT. */
        count_endpoint_label_implied(exp->edge_types[0],
                                     exp->direction == CYP_REL_LEFT, src_label) &&
        count_endpoint_label_implied(exp->edge_types[0],
                                     exp->direction == CYP_REL_RIGHT, dst_label) &&
        graph_store_masked_type_count(m, tid, &cnt);
    gs_visibility_masks_free(m);
    if (!counted)
        return NULL;
    pdb_log_agg_sql("count_edge_type", "(the store's runs under the caller's masks, no SQL)");
    cypher_visibility_count_served();
    graph_store_record_count_store();
    return count_result_row(agg, ctx, cnt);
}

static CypherResultSet *
try_count_edge_type_pushdown(CypherPlanAggregate *agg, CypherPlanExpand *exp,
                             CypherPlanScanNodes *scan,
                             CypherPlanFilter *interposed_filter,
                             CypherExecContext *ctx)
{
    bool  distinct;
    const char *arg;
    const char *src_label, *dst_label;
    int16 tid;
    int64 cnt;

    if (!plexaridb_count_store_paths || interposed_filter != NULL)
        return NULL;
    if (!agg_is_single_count(agg, &distinct, &arg) || distinct)
        return NULL;
    if (exp->direction == CYP_REL_BOTH || exp->edge_type_count != 1)
        return NULL;
    if (exp->same_src_dst || exp->edge_inline_props || exp->edge_where_expr ||
        exp->dst_inline_props || exp->dst_where_expr ||
        exp->dst_id_subquery_sql || exp->dst_id_subquery_sql_param_name ||
        exp->anti_join_count > 0 || exp->triadic_src_var ||
        exp->spatial_box ||
        exp->sample_limit > 0 || exp->edge_already_bound ||
        exp->dst_label_count > 1)
        return NULL;
    if (scan->inline_props || scan->scan_where_expr || scan->node_id_filter >= 0 ||
        scan->id_list_filter || scan->node_id_param_name ||
        scan->id_subquery_sql || scan->id_subquery_sql_param_name ||
        scan->spatial_box || scan->anti_join_count > 0 ||
        scan->label_or_group_count > 0 || scan->label_count > 1)
        return NULL;
    if (cypher_exec_scope_active(ctx) || pdb_row_security_restricts())
        return count_edge_type_masked(agg, exp, scan, ctx);
    if (ctx->graph_id != 1 || !pdb_use_junction_fastpath() ||
        !fused_csr_topology_eligible())  /* a precomputed tally by type:
                                           * a relabel changes it and no
                                           * arrival check can see it */
        return NULL;
    tid = graph_store_get_edge_type_id(exp->edge_types[0]);
    if (tid < 0)
        return NULL;
    cnt = graph_store_edge_type_edge_count(tid);
    if (cnt < 0)
        return NULL;            /* the store keeps no per-type count */
    src_label = (scan->label_count == 1) ? scan->labels[0] : scan->label;
    dst_label = (exp->dst_label_count == 1) ? exp->dst_labels[0] : exp->dst_label;
    /* The scan is the edge's from side for RIGHT, to side for LEFT. */
    if (!count_endpoint_label_implied(exp->edge_types[0],
                                      exp->direction == CYP_REL_LEFT, src_label) ||
        !count_endpoint_label_implied(exp->edge_types[0],
                                      exp->direction == CYP_REL_RIGHT, dst_label))
        return NULL;
    pdb_log_agg_sql("count_edge_type", "(the count store's tally, no SQL)");
    graph_store_record_count_store();
    return count_result_row(agg, ctx, cnt);
}

/* The chained tier's terminal count read off the CSR instead of the
 * SQL label join.  The SQL materializes every candidate edge through
 * pdb_csr_expand and probes pdb_nodes per candidate for the label —
 * one heap probe per edge at friend-of-friend scale, for a count the
 * store holds in memory (typed runs, node-type ids, one bitmap).
 * Serves at most ONE destination label, itself either implied by the
 * edge tally's endpoint proof (no per-neighbor check) or elidable to a
 * node type (checked against the node-type array).  DISTINCT dedupes
 * globally through a bitmap over node indexes; non-distinct sums
 * matched entries weighted by source multiplicity — exactly the SQL's
 * sum(m.mult).  Returns false on any gate the store cannot prove
 * (a source it cannot place, missing index/type arrays, a matched
 * neighbor without an index under DISTINCT or a label check); the
 * caller falls through to the SQL unchanged. */
typedef struct ChainWalkSrc
{
    int32 idx;
    int64 mult;
} ChainWalkSrc;

static int
chain_walk_src_cmp(const void *a, const void *b)
{
    int32 ai = ((const ChainWalkSrc *) a)->idx;
    int32 bi = ((const ChainWalkSrc *) b)->idx;

    return (ai > bi) - (ai < bi);
}

static bool
chained_count_csr_walk(CypherPlanExpand *exp,
                       const int64 *ids, const int64 *mults, int nids,
                       bool distinct, int64 *out)
{
    int16 type_id;
    int8  want_dir;
    const char *dst_label;
    bool  dst_check = false;
    int16 dst_tid = 0;
    const int32 *nbr_idx_base = NULL;
    const int16 *ntypes = NULL;
    uint8 *bitmap = NULL;
    ChainWalkSrc *srcs = NULL;
    int32 nnodes = 0;
    int64 cnt64 = 0;
    bool  functional = false;   /* dedup provably a no-op */
    bool  bands_ok = false;     /* ntype sub-bands readable */
    bool  fast_used = false;    /* any no-iteration path served */
    int   i;

    if (exp->dst_label_count > 1)
        return false;
    dst_label = (exp->dst_label_count == 1) ? exp->dst_labels[0]
                                            : exp->dst_label;
    if (dst_label != NULL &&
        !count_endpoint_label_implied(exp->edge_types[0],
                                      exp->direction == CYP_REL_RIGHT,
                                      dst_label))
    {
        if (!graph_store_node_label_elidable(dst_label, &dst_tid))
            return false;
        dst_check = true;
    }
    type_id = graph_store_get_edge_type_id(exp->edge_types[0]);
    if (type_id < 0)
        return false;
    want_dir = (exp->direction == CYP_REL_RIGHT) ? 0 : 1;

    /* What the store proves.  functional = the store proves no node carries
     * two edges of the type on the NEIGHBOR's side (want_dir 1 walks
     * incoming entries, so neighbors are edge SOURCES), making every
     * matched entry a distinct destination -- dedup is a no-op and the
     * bitmap is never built.  bands_ok = one neighbor type's sub-band
     * is a bisect, so a labeled count needs no per-entry type reads. */
    functional = distinct &&
        graph_store_edge_type_functional(type_id, want_dir == 1);
    bands_ok = graph_store_ntype_runs_ready();

    if (dst_check || distinct)
    {
        nbr_idx_base = graph_store_neighbor_indices_base();
        if (nbr_idx_base == NULL)
            return false;
    }
    if (dst_check)
    {
        ntypes = graph_store_node_type_ids_base();
        if (ntypes == NULL)
            return false;
    }
    if (distinct)
    {
        nnodes = graph_store_node_count();
        if (nnodes <= 0)
            return false;
        if (!functional)
            bitmap = palloc0(((Size) nnodes + 7) / 8);
    }

    /* Walk in node-index order: the run arrays are laid out by index,
     * so a sorted walk streams them instead of hopping (a var-length
     * expansion's frontier arrives in BFS order, the row-fed set in hash
     * order -- both effectively random). */
    srcs = palloc(sizeof(ChainWalkSrc) * nids);
    for (i = 0; i < nids; i++)
    {
        int32 idx = graph_store_node_index(ids[i]);

        if (idx < 0)
            goto bail;          /* a source the store cannot place */
        srcs[i].idx = idx;
        srcs[i].mult = mults[i];
    }
    qsort(srcs, nids, sizeof(ChainWalkSrc), chain_walk_src_cmp);

    for (i = 0; i < nids; i++)
    {
        int64 *nbrs; int16 *types; int64 *eids; int8 *dirs;
        int32 cnt; int64 base;
        int32 lo, hi, k;

        bool  typed;
        bool  band_proved = false;

        CHECK_FOR_INTERRUPTS();
        if (!graph_store_neighbor_run_at(srcs[i].idx, &nbrs, &types, &eids,
                                         &dirs, &cnt, &base))
            goto bail;
        if (cnt == 0)
            continue;
        lo = 0;
        hi = cnt;
        typed = graph_store_typed_run_range(base, cnt, type_id, want_dir,
                                            &lo, &hi);

        /* Reads that skip the per-entry walk -- only where the typed range is
         * authoritative (the sub-band bisect and range-length reads
         * are meaningless over an unsorted run). */
        if (typed)
        {
            if (dst_check && bands_ok)
            {
                int32 lo2, hi2;

                if (graph_store_typed_ntype_range(base, lo, hi, dst_tid,
                                                  &lo2, &hi2))
                {
                    if (!distinct)
                    {
                        /* plain labeled: the sub-band length, weighted */
                        cnt64 += (int64) (hi2 - lo2) * srcs[i].mult;
                        fast_used = true;
                        continue;
                    }
                    if (functional)
                    {
                        /* labeled distinct, provably duplicate-free */
                        cnt64 += (int64) (hi2 - lo2);
                        fast_used = true;
                        continue;
                    }
                    /* labeled distinct, dedup still needed: iterate
                     * ONLY the sub-band; its membership IS the label
                     * check. */
                    lo = lo2;
                    hi = hi2;
                    band_proved = true;
                }
            }
            else if (!dst_check && distinct && functional)
            {
                /* bare (or endpoint-implied) distinct, duplicate-free:
                 * the typed range length is the answer */
                cnt64 += (int64) (hi - lo);
                fast_used = true;
                continue;
            }
        }

        for (k = lo; k < hi; k++)
        {
            /* A second check: the range is authoritative on a
             * typed-run store; the per-entry checks keep a store without
             * typed runs correct. */
            if (types[k] != type_id || dirs[k] != want_dir)
                continue;
            if (dst_check || distinct)
            {
                int32 ni = nbr_idx_base[base + k];

                if (ni < 0 || (distinct && ni >= nnodes))
                    goto bail;  /* neighbor the store cannot place */
                if (dst_check && !band_proved && ntypes[ni] != dst_tid)
                    continue;
                if (distinct)
                {
                    if (bitmap != NULL)
                    {
                        if (bitmap[ni >> 3] & (uint8) (1 << (ni & 7)))
                            continue;
                        bitmap[ni >> 3] |= (uint8) (1 << (ni & 7));
                    }
                    cnt64++;
                    continue;
                }
            }
            cnt64 += srcs[i].mult;
        }
    }
    if (fast_used)
        graph_store_record_functional_count();
    pfree(srcs);
    if (bitmap)
        pfree(bitmap);
    *out = cnt64;
    return true;

bail:
    if (srcs)
        pfree(srcs);
    if (bitmap)
        pfree(bitmap);
    return false;
}

static CypherResultSet *
try_count_chained_pushdown(CypherPlanAggregate *agg, CypherPlanExpand *exp,
                           CypherPlanFilter *interposed_filter,
                           CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    bool  distinct;
    const char *arg;
    char *filter_sql = NULL;
    int   src_slot, i, ret;
    HASHCTL hctl;
    HTAB *mult;
    typedef struct { int64 id; int64 n; } MultEntry;
    int64 *ids, *mults;
    int    nids = 0;
    HASH_SEQ_STATUS seq;
    MultEntry *me;
    StringInfoData sql;
    Oid   argtypes[2] = { INT8ARRAYOID, INT8ARRAYOID };
    Datum args[2];
    ArrayType *ids_arr, *mults_arr;
    Datum *d1, *d2;
    bool  need_dst_join;
    const char *src_col, *dst_col;
    int64 cnt = 0;

    if (!plexaridb_count_store_paths)
        return NULL;
    if (!agg_is_single_count(agg, &distinct, &arg))
        return NULL;
    if (exp->direction == CYP_REL_BOTH || exp->edge_type_count != 1 ||
        exp->src_var == NULL || exp->base.child == NULL)
        return NULL;
    if (distinct && (exp->dst_var == NULL || strcmp(arg, exp->dst_var) != 0))
        return NULL;            /* count(DISTINCT src/edge): decline */
    /* The walk adds each source's edges of the last hop, blind to the edge
     * a row arrived by: when a prior hop of the clause could bind the same
     * edge, the general executor counts with relationship uniqueness. */
    if (hops_below_may_share_edge(exp->base.child, exp->pattern_seq,
                                  exp->edge_types, exp->edge_type_count))
        return NULL;
    if (exp->same_src_dst || exp->edge_inline_props || exp->edge_where_expr ||
        exp->dst_id_subquery_sql || exp->dst_id_subquery_sql_param_name ||
        exp->anti_join_count > 0 || exp->triadic_src_var ||
        exp->spatial_box ||
        exp->sample_limit > 0 || exp->edge_already_bound)
        return NULL;
    if (cypher_exec_scope_active(ctx) ||
        ctx->graph_id != 1 || !pdb_use_junction_fastpath() ||
        !fused_csr_topology_eligible() ||   /* precomputed tallies: see
                                             * try_count_edge_type_pushdown */
        graph_store_get_edge_type_id(exp->edge_types[0]) < 0)
        return NULL;
    if (interposed_filter != NULL)
    {
        if (exp->dst_var == NULL)
            return NULL;
        filter_sql = try_translate_filter_to_sql(interposed_filter->predicate,
                                                 exp->dst_var, "dst");
        if (filter_sql == NULL)
            return NULL;
    }
    src_slot = cypher_var_table_lookup(ctx->vars, exp->src_var);
    if (src_slot < 0)
        return NULL;

    /* Under DISTINCT the walk's global bitmap never reads source
     * multiplicity, so a var-expand child that
     * native_frontier_fusable_chain accepts feeds the tier its frontier
     * as ids -- the child's rows are never built.  A plain count keeps
     * the general executor: it weighs each source by its trail
     * multiplicity, which the frontier set does not carry.  Any refusal
     * below falls through to the row-fed collection, which runs the
     * anchor scan a second time. */
    ids = NULL;
    mults = NULL;
    if (distinct && exp->base.child->tag == CYP_PLAN_VAR_EXPAND)
    {
        CypherPlanVarExpand *fvexp = (CypherPlanVarExpand *) exp->base.child;
        CypherPlanExpand *fchain[1];
        void *fhandle = NULL;

        fchain[0] = exp;
        if (fvexp->base.child != NULL &&
            native_frontier_fusable_chain(fchain, 1, fvexp, ctx, &fhandle))
        {
            CypherResultSet *anchor_rs;
            bool bound = false;
            int  bslots[2];
            int  b;

            anchor_rs = cypher_exec_plan(fvexp->base.child, ctx);
            if (anchor_rs == NULL)
                return NULL;
            if (anchor_rs->row_count == 0)
                return count_result_row(agg, ctx, 0);
            /* A destination bound in the anchor rows -- the chain
             * hop's or the var-expand's own -- is a CONSTRAINT (see
             * the bound-destination check below); the frontier walk
             * cannot honor it. */
            bslots[0] = exp->dst_var
                ? cypher_var_table_lookup(ctx->vars, exp->dst_var) : -1;
            bslots[1] = fvexp->dst_var
                ? cypher_var_table_lookup(ctx->vars, fvexp->dst_var) : -1;
            for (b = 0; b < 2 && !bound; b++)
                if (bslots[b] >= 0)
                    for (i = 0; i < anchor_rs->row_count; i++)
                        if (bslots[b] < anchor_rs->rows[i].slot_count &&
                            !anchor_rs->rows[i].nulls[bslots[b]])
                        {
                            bound = true;
                            break;
                        }
            if (!bound)
            {
                int *frows = NULL;

                if (native_frontier_collect(fhandle, fvexp, anchor_rs,
                                            ctx, &ids, &frows, &nids, NULL))
                {
                    if (frows)
                        pfree(frows);
                    if (nids == 0)
                        return count_result_row(agg, ctx, 0);
                    mults = palloc(sizeof(int64) * nids);
                    for (i = 0; i < nids; i++)
                        mults[i] = 1;
                    graph_store_record_chain_frontier_fused();
                }
                else
                    ids = NULL;
            }
        }
    }

    if (ids == NULL)
    {
    child_rs = cypher_exec_plan(exp->base.child, ctx);
    if (child_rs == NULL)
        return NULL;
    if (child_rs->row_count == 0)
        return count_result_row(agg, ctx, 0);

    /* A destination variable already BOUND by the input is a CONSTRAINT
     * ("...and it must be that same node"), not a fresh expansion; this
     * tier counts every edge of the source and would drop it,
     * overcounting a bound-pair count and a back-linked chain alike (the
     * class agg_hop_dst_already_bound documents).  Detect at exec time:
     * the dst slot non-null in any input row. */
    {
        int dslot = exp->dst_var
            ? cypher_var_table_lookup(ctx->vars, exp->dst_var) : -1;

        if (dslot >= 0)
            for (i = 0; i < child_rs->row_count; i++)
                if (dslot < child_rs->rows[i].slot_count &&
                    !child_rs->rows[i].nulls[dslot])
                    return NULL;
    }

    /* Source ids with multiplicity: every input row contributes its
     * source's edges once more. */
    memset(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int64);
    hctl.entrysize = sizeof(MultEntry);
    hctl.hcxt = CurrentMemoryContext;
    mult = hash_create("count_chained_src", 256, &hctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    for (i = 0; i < child_rs->row_count; i++)
    {
        CypherExecRow *row = &child_rs->rows[i];
        int64 sid;
        bool found;

        if (src_slot >= row->slot_count || row->nulls[src_slot] ||
            DatumGetPointer(row->values[src_slot]) == NULL ||
            !cypher_jsonb_get_field_int64(row->values[src_slot],
                                          PDB_KEY_SYS_ID, &sid))
            continue;
        me = hash_search(mult, &sid, HASH_ENTER, &found);
        if (!found)
            me->n = 0;
        me->n++;
    }
    nids = (int) hash_get_num_entries(mult);
    if (nids == 0)
    {
        agg_hash_drop(mult);
        return count_result_row(agg, ctx, 0);
    }
    ids = palloc(sizeof(int64) * nids);
    mults = palloc(sizeof(int64) * nids);
    i = 0;
    hash_seq_init(&seq, mult);
    while ((me = hash_seq_search(&seq)) != NULL && i < nids)
    {
        ids[i] = me->id;
        mults[i] = me->n;
        i++;
    }
    agg_hash_drop(mult);
    }                           /* end row-fed collection */

    if (exp->direction == CYP_REL_RIGHT)
    {
        src_col = "c.from_node";
        dst_col = "c.to_node";
    }
    else
    {
        src_col = "c.to_node";
        dst_col = "c.from_node";
    }
    need_dst_join = (filter_sql != NULL || exp->dst_label != NULL ||
                     exp->dst_label_count > 0 || exp->dst_inline_props != NULL ||
                     exp->dst_where_expr != NULL);

    /* Predicate-free shapes (at most one provable label) read
     * the count off the CSR; any gate the store cannot prove falls
     * through to the SQL below. */
    if (filter_sql == NULL && exp->dst_inline_props == NULL &&
        exp->dst_where_expr == NULL &&
        chained_count_csr_walk(exp, ids, mults, nids, distinct, &cnt))
    {
        pdb_log_agg_sql("count_chained_native", "(csr walk, no SQL)");
        graph_store_record_chained_native();
        graph_store_record_count_store();
        return count_result_row(agg, ctx, cnt);
    }

    initStringInfo(&sql);
    {
        char *q = quote_literal_cstr(exp->edge_types[0]);

        if (distinct)
            appendStringInfo(&sql,
                "SELECT count(DISTINCT %s) FROM pdb_csr_expand($1, %s, %d) c "
                "JOIN unnest($1, $2) AS m(src, mult) ON m.src = %s",
                dst_col, q, exp->direction == CYP_REL_RIGHT ? 0 : 1, src_col);
        else
            appendStringInfo(&sql,
                "SELECT coalesce(sum(m.mult), 0)::bigint "
                "FROM pdb_csr_expand($1, %s, %d) c "
                "JOIN unnest($1, $2) AS m(src, mult) ON m.src = %s",
                q, exp->direction == CYP_REL_RIGHT ? 0 : 1, src_col);
        pfree(q);
    }
    if (need_dst_join)
    {
        appendStringInfo(&sql, " JOIN pdb_nodes dst ON dst.node_id = %s", dst_col);
        if (exp->dst_label_count > 0)
            append_label_filter(&sql, "dst.node_labels", exp->dst_labels,
                                exp->dst_label_count);
        else if (exp->dst_label)
        {
            char *ql = quote_literal_cstr(exp->dst_label);

            append_label_cont_and(&sql, "dst.node_labels", ql);
            pfree(ql);
        }
        if (exp->dst_inline_props)
            append_inline_props_sql(&sql, "dst", exp->dst_inline_props,
                                    ctx->vars->count, ctx);
        if (exp->dst_where_expr)
            append_composite_where_sql(&sql, "dst", exp->dst_where_expr);
        if (filter_sql)
            appendStringInfoString(&sql, filter_sql);
    }

    d1 = palloc(sizeof(Datum) * nids);
    d2 = palloc(sizeof(Datum) * nids);
    for (i = 0; i < nids; i++)
    {
        d1[i] = Int64GetDatum(ids[i]);
        d2[i] = Int64GetDatum(mults[i]);
    }
    ids_arr = construct_array(d1, nids, INT8OID, 8, true, 'd');
    mults_arr = construct_array(d2, nids, INT8OID, 8, true, 'd');
    args[0] = PointerGetDatum(ids_arr);
    args[1] = PointerGetDatum(mults_arr);

    pdb_log_agg_sql("count_chained", sql.data);
    graph_store_record_count_store();
    ret = SPI_execute_with_args(sql.data, 2, argtypes, args, NULL, true, 0);
    pfree(sql.data);
    if (ret != SPI_OK_SELECT || SPI_processed == 0)
        return NULL;
    {
        bool isnull;
        Datum d = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
                                1, &isnull);

        cnt = isnull ? 0 : DatumGetInt64(d);
    }
    return count_result_row(agg, ctx, cnt);
}

/* ============================================================================
 * COUNT match pushdown
 *
 * When the plan is Aggregate(count, no groups) → [Filter] → Expand → ScanNodes,
 * generate a single SQL with JOINs instead of executing the grandchild ScanNodes,
 * building an IN-list of all source IDs, and sending a GROUP BY query.
 *
 * This avoids:
 *   1. Materializing all source nodes from ScanNodes
 *   2. Building a potentially huge IN-list of source node IDs
 *   3. Two SPI round-trips (scan + count)
 *
 * Example: MATCH (n:Person)-[:KNOWS]->(m) RETURN count(*)
 * Becomes: SELECT count(*) FROM pdb_edges e
 *          JOIN pdb_nodes src ON src.node_id = e.from_node AND src.graph_id = 1
 *            AND src.node_labels @> ARRAY['Person']::text[]
 *          WHERE e.graph_id = 1 AND e.edge_type = 'KNOWS'
 *
 * Handles: directed (RIGHT/LEFT) only; an undirected hop declines.
 * Handles: count(*), count(dst_var), count(edge_var), count(DISTINCT ...)
 * Handles: source labels, inline props, scan_where_expr, spatial filters
 * Handles: edge types, dst labels, dst inline props, edge/dst where exprs
 * ============================================================================ */
static CypherResultSet *
try_count_match_pushdown(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
    CypherPlanNode *agg_child;
    CypherPlanFilter *interposed_filter = NULL;
    CypherPlanExpand *exp;
    CypherPlanScanNodes *scan;
    CypherResultSet *rs;
    StringInfoData sql;
    int j, ret;
    int total_cols;
    bool has_distinct = false;
    const char *distinct_col = NULL;    /* what count(DISTINCT v) counts */
    const char *count_expr;
    char *filter_sql = NULL;

    /* An SQL tier: the scope builder applies the statement's scope, and
     * it declines where only the general executor may answer. */
    if (cypher_exec_scope_row_path_only(ctx))
        return NULL;

    if (agg->base.child == NULL)
        return NULL;

    /* Only handle: no group keys (pure count) */
    if (agg->group_count > 0)
        return NULL;

    /* Walk through optional Filter to reach Expand */
    agg_child = agg->base.child;
    if (agg_child->tag == CYP_PLAN_FILTER)
    {
        interposed_filter = (CypherPlanFilter *) agg_child;
        agg_child = interposed_filter->base.child;
    }
    if (agg_child == NULL || agg_child->tag != CYP_PLAN_EXPAND)
        return NULL;

    exp = (CypherPlanExpand *) agg_child;

    /* Only handle directed expands (RIGHT or LEFT) */
    if (exp->direction == CYP_REL_BOTH)
        return NULL;

    /* Expand's child must be ScanNodes directly (no interposed Filter/Project)
     * for the JOIN emission below; any other input goes through the
     * chained count (executed input, CSR SRF, no rows). */
    if (exp->base.child == NULL || exp->base.child->tag != CYP_PLAN_SCAN_NODES)
        return try_count_chained_pushdown(agg, exp, interposed_filter, ctx);

    /* Constraints the JOIN below never renders: the destination-id
     * subquery, the per-source sample, and the bound-edge and triadic
     * forms (which a ScanNodes input cannot produce). */
    if (exp->dst_id_subquery_sql || exp->dst_id_subquery_sql_param_name ||
        exp->sample_limit > 0 || exp->triadic_src_var ||
        exp->edge_already_bound)
        return NULL;

    scan = (CypherPlanScanNodes *) exp->base.child;

    /* An edge-type count the store's per-type edge count answers
     * outright. */
    {
        CypherResultSet *tally_rs =
            try_count_edge_type_pushdown(agg, exp, scan, interposed_filter, ctx);

        if (tally_rs != NULL)
            return tally_rs;
    }

    /* Bail if ScanNodes has a node_id filter — those are already O(1).
     * Also bail when only the param-form is set (lit_normalize=on
     * rewrite): the literal int isn't visible until exec time. */
    if (scan->node_id_filter >= 0 || scan->id_list_filter != NULL
        || scan->node_id_param_name != NULL)
        return NULL;

    /* Same reason for an inline {id: N}: ScanNodes serves it as a
     * pkey/GIN probe, while this emitter's SQL restates it as a JSONB
     * cast the planner cannot index, so on a large graph
     * MATCH (p:Person {id: N})-[:HAS_INTEREST]->(t) RETURN count(*)
     * becomes a label-driven join of pdb_edges to pdb_nodes for a few
     * rows.  The general executor (scan, expand, count) is exact and
     * fast for an anchored source. */
    if (scan->inline_props != NULL)
    {
        CypherExecRow dummy;
        Datum  props;
        int64  probe_id;
        int    dslots = ctx->vars->count > 0 ? ctx->vars->count : 1;

        cypher_row_init(&dummy, dslots);
        props = cypher_eval_expr(scan->inline_props, &dummy, ctx);
        if (DatumGetPointer(props) != NULL &&
            (inline_map_id_value(props, &probe_id) ||
             cypher_jsonb_get_field_int64(props, PDB_KEY_SYS_ID, &probe_id)))
            return NULL;
    }

    /* All aggregates must be count; bail on mixed distinct/non-distinct
     * since a single SQL can only return one count expression */
    {
        bool has_non_distinct = false;
        for (j = 0; j < agg->agg_count; j++)
        {
            CypherAstNode *ast = agg->agg_items[j].expr->ast_expr;
            CypherAstFuncCall *fc;

            if (ast == NULL || ast->tag != CYP_AST_FUNC_CALL)
                return NULL;

            fc = (CypherAstFuncCall *) ast;
            if (pg_strcasecmp(fc->func_name, "count") != 0)
                return NULL;

            if (fc->distinct)
                has_distinct = true;
            else
                has_non_distinct = true;

            /* count(*) is fine */
            if (is_count_star(ast))
                continue;

            /* count(var) — must be dst or edge variable */
            if (fc->args.count == 1 &&
                fc->args.items[0]->tag == CYP_AST_IDENT)
            {
                CypherAstIdent *ident = (CypherAstIdent *) fc->args.items[0];
                bool is_dst = (exp->dst_var != NULL &&
                               strcmp(ident->name, exp->dst_var) == 0);
                bool is_edge = (exp->edge_var != NULL &&
                                strcmp(ident->name, exp->edge_var) == 0);
                bool is_src = (exp->src_var != NULL &&
                               strcmp(ident->name, exp->src_var) == 0);
                if (!is_dst && !is_edge && !is_src)
                    return NULL;

                /* count(DISTINCT v) counts v's own column: the hop's far
                 * end for the destination, its near end for the source,
                 * the relationship's id for the relationship.  Items
                 * naming different variables need different SQL. */
                if (fc->distinct)
                {
                    bool right = (exp->direction == CYP_REL_RIGHT);
                    const char *col =
                        is_dst ? (right ? "e.to_node" : "e.from_node")
                      : is_src ? (right ? "e.from_node" : "e.to_node")
                      : "e.edge_id";

                    if (distinct_col != NULL && strcmp(distinct_col, col) != 0)
                        return NULL;
                    distinct_col = col;
                }
            }
            else
                return NULL;
        }

        /* Mixed distinct/non-distinct needs different SQL expressions */
        if (has_distinct && has_non_distinct)
            return NULL;
    }

    /* The interposed Filter (between Agg and Expand) is rendered or the
     * tier declines, as in try_aggregate_pushdown: a Filter over a hop
     * whose destination has no name reads the relationship or the
     * source, which the SQL below never renders. */
    if (interposed_filter)
    {
        if (exp->dst_var == NULL)
            return NULL;
        filter_sql = try_translate_filter_to_sql(interposed_filter->predicate,
                                                  exp->dst_var, "dst");
        if (filter_sql == NULL)
            return NULL;    /* can't push this filter into SQL */
    }

    /* Determine count expression */
    if (has_distinct)
    {
        if (distinct_col == NULL)
            return NULL;    /* count(DISTINCT *) is not a count this renders */
        count_expr = psprintf("count(DISTINCT %s)", distinct_col);
    }
    else
        count_expr = "count(*)";

    /* Determine whether destination nodes need a JOIN.  Always unless
     * the junction fast path holds: a relationship counts only when its
     * far end is in the graph and visible, and only the join tests that
     * (cypher_hop_end_join_required). */
    {
        bool need_dst_join = (filter_sql != NULL || exp->dst_label != NULL ||
                              exp->dst_label_count > 0 ||
                              exp->dst_inline_props != NULL ||
                              exp->dst_where_expr != NULL ||
                              cypher_hop_end_join_required());

        initStringInfo(&sql);

        /* SELECT count(...) FROM pdb_edges e
         * JOIN pdb_nodes src ON ... WHERE ... */
        appendStringInfo(&sql, "SELECT %s FROM pdb_edges e", count_expr);

        /* Source node JOIN — always needed to apply source filters */
        if (exp->direction == CYP_REL_RIGHT)
            appendStringInfoString(&sql,
                " JOIN pdb_nodes src ON src.node_id = e.from_node");
        else
            appendStringInfoString(&sql,
                " JOIN pdb_nodes src ON src.node_id = e.to_node");
        cypher_scope_clause(&sql, "src", PDB_SCOPE_NODE, ctx);

        /* Source label filter */
        if (scan->label_or_group_count > 0)
        {
            int gi;
            appendStringInfoString(&sql, " AND (");
            for (gi = 0; gi < scan->label_or_group_count; gi++)
            {
                int li;
                if (gi > 0)
                    appendStringInfoString(&sql, " OR ");
                append_label_cont_bare(&sql, "src.node_labels",
                                       scan->label_or_groups[gi],
                                       scan->label_or_group_sizes[gi]);
            }
            appendStringInfoChar(&sql, ')');
        }
        else if (scan->label_count > 0)
            append_label_filter(&sql, "src.node_labels",
                                scan->labels, scan->label_count);
        else if (scan->label)
        {
            char *q = quote_literal_cstr(scan->label);
            append_label_cont_and(&sql, "src.node_labels", q);
            pfree(q);
        }

        /* Source inline properties */
        if (scan->inline_props)
            append_inline_props_sql(&sql, "src", scan->inline_props,
                                    ctx->vars->count, ctx);

        /* Source scan_where_expr */
        if (scan->scan_where_expr)
            append_composite_where_sql(&sql, "src", scan->scan_where_expr);

        /* Source id(n) [NOT] IN pdb_sql(...) */
        append_scan_id_subquery(&sql, scan, "src.node_id");

        /* This count renders no geospatial range on the source.  The
         * Filter that holds the predicate is translated for the destination
         * only, so a source range already declines there; declining here
         * too keeps the count from ever answering without it. */
        if (scan->spatial_box)
        {
            pfree(sql.data);
            return NULL;
        }

        /* Source anti-join filters */
        if (scan->anti_join_count > 0)
        {
            pfree(sql.data);
            return NULL;
        }

        /* Destination node JOIN — only if needed */
        if (need_dst_join)
        {
            if (exp->direction == CYP_REL_RIGHT)
                appendStringInfoString(&sql,
                    " JOIN pdb_nodes dst ON dst.node_id = e.to_node");
            else
                appendStringInfoString(&sql,
                    " JOIN pdb_nodes dst ON dst.node_id = e.from_node");
            cypher_scope_clause(&sql, "dst", PDB_SCOPE_NODE, ctx);

            /* Destination label filter */
            if (exp->dst_label_count > 0)
                append_label_filter(&sql, "dst.node_labels",
                                    exp->dst_labels, exp->dst_label_count);
            else if (exp->dst_label)
            {
                char *q = quote_literal_cstr(exp->dst_label);
                append_label_cont_and(&sql, "dst.node_labels", q);
                pfree(q);
            }

            /* Destination inline properties */
            if (exp->dst_inline_props)
                append_inline_props_sql(&sql, "dst", exp->dst_inline_props,
                                        ctx->vars->count, ctx);

            /* Destination WHERE expression */
            if (exp->dst_where_expr)
                append_composite_where_sql(&sql, "dst", exp->dst_where_expr);

            /* Interposed filter translated to SQL */
            if (filter_sql)
                appendStringInfoString(&sql, filter_sql);
        }

        /* Edge WHERE clause */
        appendStringInfoString(&sql, " WHERE true");
        cypher_scope_clause(&sql, "e", PDB_SCOPE_EDGE, ctx);

        /* Self-loop pattern (n)-[r]->(n): only count edges where
         * from_node = to_node (openCypher TCK
         * CountingSubgraphMatches1, scenario 9). */
        if (exp->same_src_dst)
            appendStringInfoString(&sql, " AND e.from_node = e.to_node");

        /* Edge type filter */
        append_edge_type_filter(&sql, "e", exp->edge_types, exp->edge_type_count);

        /* Edge inline properties */
        if (exp->edge_inline_props)
            append_inline_props_sql(&sql, "e", exp->edge_inline_props,
                                    ctx->vars->count, ctx);

        /* Edge WHERE expression */
        if (exp->edge_where_expr)
            append_composite_where_sql(&sql, "e", exp->edge_where_expr);

        /* Expand anti-join filters */
        if (exp->anti_join_count > 0)
        {
            pfree(sql.data);
            return NULL;
        }
    }

    pdb_log_agg_sql("try_count_match_pushdown", sql.data);
    ret = SPI_execute(sql.data, true, 0);
    pfree(sql.data);

    if (ret != SPI_OK_SELECT || SPI_processed == 0)
        return NULL;

    /* Build result: one row with count value(s) */
    {
        bool isnull;
        int64 cnt = DatumGetInt64(
            SPI_getbinval(SPI_tuptable->vals[0],
                          SPI_tuptable->tupdesc, 1, &isnull));

        (void) total_cols;
        rs = count_result_row(agg, ctx, cnt);
    }

    return rs;
}

/* ============================================================================
 * COUNT pushdown for node scans
 *
 * When the plan is Aggregate(ScanNodes) with only count(*)/count(var) and
 * no group keys, rewrite to SELECT COUNT(*) FROM pdb_nodes WHERE ...
 * This avoids materializing full node rows (node_id + labels + JSONB properties)
 * just to count them, and enables PostgreSQL to use index-only scans.
 *
 * Handles: Aggregate(ScanNodes) and Aggregate(Filter(ScanNodes))
 *
 * Example: MATCH (n:Person) RETURN count(n) becomes
 *   SELECT COUNT(*) FROM pdb_nodes WHERE graph_id = 1
 *     AND node_labels @> ARRAY['Person']::text[]
 * ============================================================================ */
/* Per-backend node counts per interned type, from the store's
 * node-type array.  One pass over node_count int16s on first use per
 * loaded store; the epoch licence is the CALLER's job.  The store's
 * identity is its build id with the array pointer and node count: a
 * rebuilt store can map at the same address with the same node count and
 * other types, and the counts of the old one would answer. */
static bool
pdb_node_type_tally(int16 tid, int64 *cnt_out)
{
    static const int16 *tally_ntypes = NULL;
    static int32  tally_ncount = 0;
    static uint32 tally_build_id = 0;
    static int64 *tally_counts = NULL;
    static int    tally_types_n = 0;
    const int16  *ntypes = graph_store_node_type_ids_base();
    int32 ncount = graph_store_node_count();
    uint32 build_id = 0;

    *cnt_out = 0;
    if (ntypes == NULL || ncount <= 0 || tid < 0 ||
        !graph_store_mapped_build_id(&build_id) || build_id == 0)
        return false;
    if (ntypes != tally_ntypes || ncount != tally_ncount ||
        build_id != tally_build_id)
    {
        MemoryContext old = MemoryContextSwitchTo(TopMemoryContext);
        int64 *counts;
        int    types_n = 256;
        int32  idx;

        counts = palloc0(sizeof(int64) * types_n);
        for (idx = 0; idx < ncount; idx++)
        {
            int16 t = ntypes[idx];

            if ((idx & 0xFFFFF) == 0)
                CHECK_FOR_INTERRUPTS();
            if (t < 0)
                continue;
            if (t >= types_n)
            {
                int newn = types_n;

                while (t >= newn)
                    newn *= 2;
                counts = repalloc(counts, sizeof(int64) * newn);
                memset(counts + types_n, 0,
                       sizeof(int64) * (newn - types_n));
                types_n = newn;
            }
            counts[t]++;
        }
        if (tally_counts)
            pfree(tally_counts);
        tally_counts = counts;
        tally_types_n = types_n;
        tally_ntypes = ntypes;
        tally_ncount = ncount;
        tally_build_id = build_id;
        MemoryContextSwitchTo(old);
    }
    if (tid >= tally_types_n)
        return false;
    *cnt_out = tally_counts[tid];
    return true;
}

/* Scan-grouped counts.  Aggregate over a BARE labeled scan with
 * property group keys and count aggregates emits one SQL GROUP BY over
 * the same label/filter arms the ungrouped tier uses.  Group keys are
 * the RAW jsonb values (jsonb equality == Cypher value grouping; the
 * number 1 never merges with the string "1"), with a json-null
 * property merged into SQL NULL (NULLIF) so it groups with missing
 * keys exactly as the general executor does. */
static CypherResultSet *
try_scan_grouped_pushdown(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
    CypherPlanNode *agg_child;
    CypherPlanScanNodes *scan;
    CypherResultSet *rs;
    StringInfoData sql;
    StringInfoData probe_lf;        /* the ->> forms of the predicates */
    int probe_base_off = 0;
    int probe_pred_off = 0;
    int probe_neq = 0;
    bool probe_lf_ok = true;
    const char **key_props;
    int i, j, ret;
    int slot_count;

    if (!plexaridb_count_store_paths)
        return NULL;
    if (agg->base.child == NULL || agg->group_count < 1 ||
        agg->agg_count < 1)
        return NULL;
    /* Sort/limit hints are a CONTRACT: the Sort above was planned with
     * sort_pushed_down and skips its qsort, so a tier that ignores them
     * returns the wrong group (openCypher TCK WithOrderBy2, scenario
     * 22: ORDER BY ... LIMIT 1).  This tier honors them: every spec
     * must carry a post-aggregate slot_index, and the ORDER BY / LIMIT
     * lower into the SQL below. */
    for (j = 0; j < agg->sort_hint_count; j++)
    {
        if (agg->sort_hints[j].slot_index < 0 ||
            agg->sort_hints[j].slot_index >=
                agg->group_count + agg->agg_count)
            return NULL;        /* expression sort: general executor */
    }
    agg_child = agg->base.child;
    if (agg_child->tag != CYP_PLAN_SCAN_NODES)
        return NULL;            /* an interposed Filter = unpushable */
    scan = (CypherPlanScanNodes *) agg_child;
    if (scan->variable == NULL || scan->node_id_param_name != NULL ||
        scan->id_subquery_sql != NULL ||
        scan->id_subquery_sql_param_name != NULL)
        return NULL;
    if (cypher_exec_scope_active(ctx))
        return NULL;

    /* Every aggregate: count(*) or count(<scan var>). */
    for (j = 0; j < agg->agg_count; j++)
    {
        CypherAstNode *ast = agg->agg_items[j].expr->ast_expr;
        CypherAstFuncCall *fc;

        if (ast == NULL || ast->tag != CYP_AST_FUNC_CALL)
            return NULL;
        fc = (CypherAstFuncCall *) ast;
        if (pg_strcasecmp(fc->func_name, "count") != 0 || fc->distinct)
            return NULL;
        if (!is_count_star(ast))
        {
            if (!(fc->args.count == 1 &&
                  fc->args.items[0]->tag == CYP_AST_IDENT &&
                  strcmp(((CypherAstIdent *) fc->args.items[0])->name,
                         scan->variable) == 0))
                return NULL;    /* count(p) counts every scan row */
        }
    }

    /* Every group key: <scan var>.<prop>. */
    key_props = palloc(agg->group_count * sizeof(char *));
    for (j = 0; j < agg->group_count; j++)
    {
        CypherAstNode *gast = agg->group_keys[j].expr
            ? agg->group_keys[j].expr->ast_expr : NULL;
        CypherAstPropAccess *pa;

        if (gast == NULL || gast->tag != CYP_AST_PROP_ACCESS)
            return NULL;
        pa = (CypherAstPropAccess *) gast;
        if (pa->expr == NULL || pa->expr->tag != CYP_AST_IDENT ||
            strcmp(((CypherAstIdent *) pa->expr)->name,
                   scan->variable) != 0 ||
            pa->prop_name == NULL)
            return NULL;
        key_props[j] = pa->prop_name;
    }

    /* SELECT: jsonb-exact keys, then the counts. */
    initStringInfo(&sql);
    appendStringInfoString(&sql, "SELECT ");
    for (j = 0; j < agg->group_count; j++)
    {
        char *q = quote_literal_cstr(key_props[j]);

        if (j > 0)
            appendStringInfoString(&sql, ", ");
        appendStringInfo(&sql, "NULLIF(%sproperties->%s, 'null'::jsonb)",
                         scan->scan_where_expr ? "_s." : "", q);
        pfree(q);
    }
    for (j = 0; j < agg->agg_count; j++)
        appendStringInfoString(&sql, ", COUNT(*)");
    appendStringInfoString(&sql, " FROM pdb_nodes");
    initStringInfo(&probe_lf);
    probe_base_off = sql.len;

    /* The label/filter arms, verbatim from the ungrouped tier. */
    if (scan->scan_where_expr)
    {
        appendStringInfoString(&sql, " _s WHERE true");
        cypher_scope_clause_declined(&sql, "_s", PDB_SCOPE_NODE, ctx);
    }
    else
    {
        appendStringInfoString(&sql, " WHERE true");
        cypher_scope_clause_declined(&sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
    }

    if (scan->label_or_group_count > 0)
    {
        const char *col = scan->scan_where_expr
                          ? "_s.node_labels" : "node_labels";
        int gi;

        appendStringInfoString(&sql, " AND (");
        for (gi = 0; gi < scan->label_or_group_count; gi++)
        {
            int li;

            if (gi > 0)
                appendStringInfoString(&sql, " OR ");
            append_label_cont_bare(&sql, col,
                                   scan->label_or_groups[gi],
                                   scan->label_or_group_sizes[gi]);
        }
        appendStringInfoChar(&sql, ')');
    }
    else if (scan->label_count > 0)
    {
        const char *col = scan->scan_where_expr
                          ? "_s.node_labels" : "node_labels";

        append_label_filter(&sql, col, scan->labels, scan->label_count);
    }
    else if (scan->label)
    {
        char *q = quote_literal_cstr(scan->label);

        if (scan->scan_where_expr)
            append_label_cont_and(&sql, "_s.node_labels", q);
        else
            append_label_cont_and(&sql, "node_labels", q);
        pfree(q);
    }

    if (scan->node_id_filter >= 0)
    {
        const char *id_col = scan->scan_where_expr
                             ? "_s.node_id" : "node_id";

        appendStringInfo(&sql, " AND %s = %ld",
                         id_col, (long) scan->node_id_filter);
    }
    else if (scan->id_list_filter != NULL && scan->id_list_count > 0)
    {
        const char *id_col = scan->scan_where_expr
                             ? "_s.node_id" : "node_id";
        int k;

        appendStringInfo(&sql, " AND %s IN (", id_col);
        for (k = 0; k < scan->id_list_count; k++)
        {
            if (k > 0)
                appendStringInfoChar(&sql, ',');
            appendStringInfo(&sql, "%ld", (long) scan->id_list_filter[k]);
        }
        appendStringInfoChar(&sql, ')');
    }

    probe_pred_off = sql.len;
    if (scan->inline_props)
    {
        CypherExecRow dummy;
        Datum props_datum;
        int dslot_count = ctx->vars->count > 0 ? ctx->vars->count : 1;

        cypher_row_init(&dummy, dslot_count);
        props_datum = cypher_eval_expr(scan->inline_props, &dummy, ctx);
        if (DatumGetPointer(props_datum) != NULL)
        {
            Jsonb *props_jsonb = DatumGetJsonbP(props_datum);
            const char *alias = scan->scan_where_expr ? "_s" : NULL;
            int64 probe_id2;
            int64 *rids = NULL;
            int    nrids = 0;
            bool   resolved = false;
            int    lf_n = 0;
            const char *probe_label = (scan->label_count == 1)
                ? scan->labels[0]
                : (scan->label_count == 0 && scan->label_or_group_count == 0
                   ? scan->label : NULL);

            if (probe_label != NULL &&
                pdb_ctx_default_graph(ctx) &&
                inline_map_id_value(props_datum, &probe_id2))
                resolved = pdb_hot_id_probe_resolve(probe_label, probe_id2,
                                                    &rids, &nrids);
            append_jsonb_inline_filter_ex(&sql, alias, props_jsonb,
                                          rids, nrids, resolved);
            if (rids)
                pfree(rids);
            if (!append_jsonb_inline_extract_filter(&probe_lf,
                                                    scan->scan_where_expr ? "_s" : "pdb_nodes",
                                                    props_jsonb, &lf_n))
                probe_lf_ok = false;
            probe_neq += lf_n;
        }
    }

    if (scan->scan_where_expr)
    {
        int lf_n = 0;

        append_composite_where_sql(&sql, "_s", scan->scan_where_expr);
        append_composite_where_sql_lf(&probe_lf, "_s", scan->scan_where_expr, ctx, &lf_n);
        probe_neq += lf_n;
    }

    /* The scan's mapped probe, as in the ungrouped tier. */
    if (probe_lf_ok && probe_neq > 0 && pdb_scan_probe_eligible(scan) &&
        pdb_scan_probe_prefers_label_filter(scan, "", sql.data + probe_base_off,
                                            probe_pred_off - probe_base_off,
                                            scan->scan_where_expr ? "_s" : "pdb_nodes",
                                            probe_lf.data, probe_lf.len))
    {
        sql.len = probe_pred_off;
        sql.data[sql.len] = '\0';
        appendBinaryStringInfo(&sql, probe_lf.data, probe_lf.len);
    }
    pfree(probe_lf.data);

    if (scan->spatial_box)
        cypher_append_spatial_box_sql(&sql, scan->scan_where_expr ? "_s" : "pdb_nodes",
                                      scan->spatial_box);

    /* The pattern predicates pushed into the scan, as above */
    if (scan->anti_join_count > 0)
        append_scan_anti_joins(&sql, scan,
                               scan->scan_where_expr ? "_s.node_id" : "node_id",
                               ctx);

    appendStringInfoString(&sql, " GROUP BY ");
    for (j = 0; j < agg->group_count; j++)
        appendStringInfo(&sql, "%s%d", j ? ", " : "", j + 1);

    /* The hinted ORDER BY in Cypher's order: a key is the grouped
     * select item itself, NULLIF(properties->'k', 'null'), ordered by
     * the executor's comparator (cypher_append_sql_order_key).
     * Aggregate columns are plain int8, never null. */
    if (agg->sort_hint_count > 0)
    {
        appendStringInfoString(&sql, " ORDER BY ");
        for (j = 0; j < agg->sort_hint_count; j++)
        {
            int   si = agg->sort_hints[j].slot_index;

            if (j > 0)
                appendStringInfoString(&sql, ", ");
            if (si >= agg->group_count)
            {
                /* aggregate column: int8, never null */
                appendStringInfo(&sql, "%d%s", si + 1,
                                 agg->sort_hints[j].ascending ? "" : " DESC");
            }
            else
            {
                char *q = quote_literal_cstr(key_props[si]);
                char *key = psprintf("%sproperties->%s",
                                     scan->scan_where_expr ? "_s." : "", q);

                cypher_append_sql_order_key(&sql, key,
                                            !agg->sort_hints[j].ascending);
                pfree(key);
                pfree(q);
            }
        }
    }
    if (agg->limit_hint > 0)
        appendStringInfo(&sql, " LIMIT %d", agg->limit_hint);

    pdb_log_agg_sql("try_scan_grouped_pushdown", sql.data);
    ret = SPI_execute(sql.data, true, 0);
    pfree(sql.data);
    if (ret != SPI_OK_SELECT)
        return NULL;

    /* Result rows: jsonb keys straight through, int8 counts.  The layout
     * is the general executor's for a grouped aggregate: the outputs sit
     * past every variable slot (agg_output_base), each also written to
     * the slot of a variable its alias names.  Written from slot 0, an
     * output whose alias names the scanned variable (RETURN n.k AS k,
     * count(*) AS n) would land in a group key's slot, and the later write
     * would answer for both columns. */
    {
        int total_cols = agg->group_count + agg->agg_count;
        int var_count = ctx->vars->count;

        slot_count = var_count + total_cols;
        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);
        for (i = 0; i < (int) SPI_processed; i++)
        {
            CypherExecRow out_row;
            bool isnull;

            cypher_row_init(&out_row, slot_count);
            out_row.agg_output_base = var_count;
            out_row.agg_output_count = total_cols;
            for (j = 0; j < total_cols; j++)
            {
                int target_slot = var_count + j;
                const char *col_name = (j < agg->group_count)
                    ? agg->group_keys[j].alias
                    : agg->agg_items[j - agg->group_count].alias;
                int var_slot = col_name ? cypher_var_table_lookup(ctx->vars, col_name) : -1;
                Datum d = SPI_getbinval(SPI_tuptable->vals[i],
                                        SPI_tuptable->tupdesc, j + 1, &isnull);

                if (isnull)
                    out_row.nulls[target_slot] = true;
                else
                {
                    out_row.values[target_slot] = (j < agg->group_count)
                        ? PointerGetDatum(DatumGetJsonbPCopy(d))
                        : cypher_make_jsonb_int(DatumGetInt64(d));
                    out_row.nulls[target_slot] = false;
                }
                if (var_slot >= 0 && var_slot < var_count)
                {
                    out_row.values[var_slot] = out_row.values[target_slot];
                    out_row.nulls[var_slot] = out_row.nulls[target_slot];
                }
            }
            cypher_rs_add_row(rs, &out_row);
        }
        rs->pre_sorted = (agg->sort_hint_count > 0);
        graph_store_record_count_store();
        return rs;
    }
}

static CypherResultSet *
try_count_scan_pushdown(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
    CypherPlanNode *agg_child;
    CypherPlanScanNodes *scan;
    CypherResultSet *rs;
    StringInfoData sql;
    StringInfoData probe_lf;        /* the ->> forms of the predicates */
    int probe_base_off = 0;
    int probe_pred_off = 0;
    int probe_neq = 0;
    bool probe_lf_ok = true;
    int j, ret;
    int total_cols;
    int agg_count_n = 0;

    /* An SQL tier: the scope builder applies the statement's scope, and
     * it declines where only the general executor may answer. */
    if (cypher_exec_scope_row_path_only(ctx))
        return NULL;

    if (agg->base.child == NULL)
        return NULL;

    /* Only handle: no group keys (pure count) */
    if (agg->group_count > 0)
        return NULL;

    /* Must be directly Aggregate → ScanNodes (no interposed Filter).
     * When there's a Filter, WHERE conditions are already pushed into
     * scan->scan_where_expr by the planner. If a Filter remains, it
     * has predicates that couldn't be pushed — decline. */
    agg_child = agg->base.child;
    if (agg_child == NULL || agg_child->tag != CYP_PLAN_SCAN_NODES)
        return NULL;

    scan = (CypherPlanScanNodes *) agg_child;

    /* Bail when the id filter is param-form: the literal int isn't visible
     * until exec time, so it can't be lowered into this static SQL.  The
     * general executor resolves the param and counts correctly. */
    if (scan->node_id_param_name != NULL)
        return NULL;

    /* All aggregates must be count(*) or count(var) where var is the scan var */
    for (j = 0; j < agg->agg_count; j++)
    {
        CypherAstNode *ast = agg->agg_items[j].expr->ast_expr;
        CypherAstFuncCall *fc;

        if (ast == NULL || ast->tag != CYP_AST_FUNC_CALL)
            return NULL;
        fc = (CypherAstFuncCall *) ast;
        if (pg_strcasecmp(fc->func_name, "count") != 0)
            return NULL;

        if (!is_count_star(ast))
        {
            /* count(var) — var must be the scan variable */
            if (fc->args.count == 1 &&
                fc->args.items[0]->tag == CYP_AST_IDENT &&
                scan->variable != NULL)
            {
                CypherAstIdent *ident = (CypherAstIdent *) fc->args.items[0];
                if (strcmp(ident->name, scan->variable) != 0)
                    return NULL;
            }
            else
                return NULL;
        }
    }

    /* A BARE type-clean label count is a store tally under the
     * node-DML epoch -- O(1) once the backend's tally exists, instead
     * of an index scan proportional to the label.  The epoch (live ==
     * built, its own counter -- see 001_schema.sql) is what makes it
     * exact: node INSERT / DELETE /
     * TRUNCATE and label/type UPDATEs bump it, a property UPDATE does
     * not.  So the licence is the epoch, not the topology's freshness:
     * with pdb_nodes in the store a property UPDATE is a delta entry,
     * which leaves the base's node types as they are but makes
     * fused_csr_topology_eligible() false until the next build. */
    if (plexaridb_count_store_paths &&
        cypher_scan_keeps_label(scan) &&
        scan->label_or_group_count == 0 && scan->label_count <= 1 &&
        scan->label != NULL &&
        !cypher_exec_scope_active(ctx) &&
        pdb_ctx_default_graph(ctx) &&
        plexaridb_expand_csr_topology &&
        graph_store_ensure_loaded())
    {
        int16 tid = 0;

        if (graph_store_node_label_elidable(scan->label, &tid))
        {
            /* Node-epoch licence: the slot's mirror, and no node write
             * pending in this transaction. */
            if (graph_store_node_epoch_fresh())
            {
                int64 cnt = 0;

                if (pdb_node_type_tally(tid, &cnt))
                {
                    graph_store_record_count_store();
                    return count_result_row(agg, ctx, cnt);
                }
            }
        }
    }

    /* The same tally for a caller under row security or the engine's
     * scope, when its own verdict on a node carrying exactly the label
     * holds for every node of the type (cypher_visibility_label): the
     * count is then the tally, or none.  Licensed as above, and by a base
     * published before the caller's snapshot was taken. */
    if (plexaridb_count_store_paths &&
        cypher_scan_keeps_label(scan) &&
        scan->label_or_group_count == 0 && scan->label_count <= 1 &&
        scan->label != NULL &&
        plexaridb_expand_csr_topology)
    {
        struct GsVisibility *vis = cypher_exec_visibility(ctx);
        int16   tid = 0;
        bool    visible = false;
        int64   cnt = 0;

        if (vis != NULL &&
            graph_store_node_tally_ready_filtered(vis) &&
            graph_store_node_label_elidable(scan->label, &tid) &&
            cypher_visibility_label(vis, scan->label, &visible) &&
            (!visible || pdb_node_type_tally(tid, &cnt)))
        {
            cypher_visibility_count_served();
            graph_store_record_count_store();
            return count_result_row(agg, ctx, visible ? cnt : 0);
        }
        /* Else over the store's node groups, where the verdict reads the
         * labels and the properties' tenant_id alone: the groups whose
         * labels hold the label, each judged once
         * (graph_store_node_groups_count_filtered, its own licence). */
        cnt = 0;
        if (vis != NULL &&
            graph_store_node_groups_count_filtered(vis, scan->label, &cnt))
        {
            cypher_visibility_count_served();
            graph_store_record_count_store();
            return count_result_row(agg, ctx, cnt);
        }
    }

    /* The SQL count: its switch's fallback builds the rows */
    if (!plexaridb_count_scan_sql)
        return NULL;

    /* Build: SELECT COUNT(*) FROM pdb_nodes WHERE EXISTS (...) ... */
    initStringInfo(&sql);
    initStringInfo(&probe_lf);
    appendStringInfo(&sql, "SELECT COUNT(*) FROM pdb_nodes");
    probe_base_off = sql.len;

    if (scan->scan_where_expr)
    {
        appendStringInfoString(&sql, " _s WHERE true");
        cypher_scope_clause(&sql, "_s", PDB_SCOPE_NODE, ctx);
    }
    else
    {
        appendStringInfoString(&sql, " WHERE true");
        cypher_scope_clause(&sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
    }

    if (scan->label_or_group_count > 0)
    {
        const char *col = scan->scan_where_expr
                          ? "_s.node_labels" : "node_labels";
        int gi;
        appendStringInfoString(&sql, " AND (");
        for (gi = 0; gi < scan->label_or_group_count; gi++)
        {
            int li;
            if (gi > 0)
                appendStringInfoString(&sql, " OR ");
            append_label_cont_bare(&sql, col,
                                   scan->label_or_groups[gi],
                                   scan->label_or_group_sizes[gi]);
        }
        appendStringInfoChar(&sql, ')');
    }
    else if (scan->label_count > 0)
    {
        const char *col = scan->scan_where_expr
                          ? "_s.node_labels" : "node_labels";
        append_label_filter(&sql, col, scan->labels, scan->label_count);
    }
    else if (scan->label)
    {
        char *q = quote_literal_cstr(scan->label);
        if (scan->scan_where_expr)
            append_label_cont_and(&sql, "_s.node_labels", q);
        else
            append_label_cont_and(&sql, "node_labels", q);
        pfree(q);
    }

    /* Point-id filter: id(n) = X.
     * Without this clause the count would span the whole graph scope. */
    if (scan->node_id_filter >= 0)
    {
        const char *id_col = scan->scan_where_expr
                             ? "_s.node_id" : "node_id";
        appendStringInfo(&sql, " AND %s = %ld",
                         id_col, (long) scan->node_id_filter);
    }
    /* Id-list filter: id(n) IN (X, Y, Z). */
    else if (scan->id_list_filter != NULL && scan->id_list_count > 0)
    {
        const char *id_col = scan->scan_where_expr
                             ? "_s.node_id" : "node_id";
        int k;
        appendStringInfo(&sql, " AND %s IN (", id_col);
        for (k = 0; k < scan->id_list_count; k++)
        {
            if (k > 0)
                appendStringInfoChar(&sql, ',');
            appendStringInfo(&sql, "%ld",
                             (long) scan->id_list_filter[k]);
        }
        appendStringInfoChar(&sql, ')');
    }

    /* id(n) [NOT] IN pdb_sql(...), kept ahead of the probe's cut */
    append_scan_id_subquery(&sql, scan,
                            scan->scan_where_expr ? "_s.node_id" : "node_id");

    /* Inline property filter */
    probe_pred_off = sql.len;
    if (scan->inline_props)
    {
        CypherExecRow dummy;
        Datum props_datum;
        int slot_count = ctx->vars->count > 0 ? ctx->vars->count : 1;

        cypher_row_init(&dummy, slot_count);
        props_datum = cypher_eval_expr(scan->inline_props, &dummy, ctx);
        if (DatumGetPointer(props_datum) != NULL)
        {
            Jsonb *props_jsonb = DatumGetJsonbP(props_datum);
            const char *alias = scan->scan_where_expr ? "_s" : NULL;
            int64 probe_id2;
            int64 *rids = NULL;
            int    nrids = 0;
            bool   resolved = false;
            int    lf_n = 0;
            const char *probe_label = (scan->label_count == 1) ? scan->labels[0]
                : (scan->label_count == 0 && scan->label_or_group_count == 0
                   ? scan->label : NULL);

            /* The hot-column id probe, as in exec_scan_nodes */
            if (probe_label != NULL &&
                pdb_ctx_default_graph(ctx) &&
                inline_map_id_value(props_datum, &probe_id2))
                resolved = pdb_hot_id_probe_resolve(probe_label, probe_id2,
                                                    &rids, &nrids);
            append_jsonb_inline_filter_ex(&sql, alias, props_jsonb,
                                          rids, nrids, resolved);
            if (rids)
                pfree(rids);
            if (!append_jsonb_inline_extract_filter(&probe_lf,
                                                    scan->scan_where_expr ? "_s" : "pdb_nodes",
                                                    props_jsonb, &lf_n))
                probe_lf_ok = false;
            probe_neq += lf_n;
        }
    }

    /* Pushed WHERE expression */
    if (scan->scan_where_expr)
    {
        int lf_n = 0;

        append_composite_where_sql(&sql, "_s", scan->scan_where_expr);
        append_composite_where_sql_lf(&probe_lf, "_s", scan->scan_where_expr, ctx, &lf_n);
        probe_neq += lf_n;
    }

    /* The scan's mapped probe: on a small label whose value
     * is frequent, the count runs under the label-filter form. */
    if (probe_lf_ok && probe_neq > 0 && pdb_scan_probe_eligible(scan) &&
        pdb_scan_probe_prefers_label_filter(scan, "", sql.data + probe_base_off,
                                            probe_pred_off - probe_base_off,
                                            scan->scan_where_expr ? "_s" : "pdb_nodes",
                                            probe_lf.data, probe_lf.len))
    {
        sql.len = probe_pred_off;
        sql.data[sql.len] = '\0';
        appendBinaryStringInfo(&sql, probe_lf.data, probe_lf.len);
    }
    pfree(probe_lf.data);

    /* Geospatial pre-filter, under the alias the FROM above gives the node */
    if (scan->spatial_box)
        cypher_append_spatial_box_sql(&sql, scan->scan_where_expr ? "_s" : "pdb_nodes",
                                      scan->spatial_box);

    /* The pattern predicates pushed into the scan (NOT (n)-[:R]->()), as
     * exec_scan_nodes renders them */
    if (scan->anti_join_count > 0)
        append_scan_anti_joins(&sql, scan,
                               scan->scan_where_expr ? "_s.node_id" : "node_id",
                               ctx);

    pdb_log_agg_sql("try_count_scan_pushdown", sql.data);
    ret = SPI_execute(sql.data, true, 0);
    pfree(sql.data);

    if (ret != SPI_OK_SELECT || SPI_processed == 0)
        return NULL;

    /* Build result: one row with count value(s) */
    {
        bool isnull;
        int64 cnt = DatumGetInt64(
            SPI_getbinval(SPI_tuptable->vals[0],
                          SPI_tuptable->tupdesc, 1, &isnull));
        Datum count_datum = cypher_make_jsonb_int(cnt);
        CypherExecRow out_row;

        total_cols = agg->agg_count;
        if (ctx->vars->count > total_cols)
            total_cols = ctx->vars->count;

        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);

        cypher_row_init(&out_row, total_cols);
        for (j = 0; j < agg->agg_count; j++)
        {
            int target_slot = agg->group_count + j;
            out_row.values[target_slot] = count_datum;
            out_row.nulls[target_slot] = false;

            /* Also set alias slot */
            if (agg->agg_items[j].alias)
            {
                int alias_slot = cypher_var_table_lookup(ctx->vars,
                    agg->agg_items[j].alias);
                if (alias_slot >= 0 && alias_slot < total_cols)
                {
                    out_row.values[alias_slot] = count_datum;
                    out_row.nulls[alias_slot] = false;
                }
            }
        }
        cypher_rs_add_row(rs, &out_row);
    }

    return rs;
}

static bool agg_legacy_slots_collide(CypherPlanAggregate *agg, CypherExecContext *ctx,
                                     int slot_count);

/* ============================================================================
 * Top-N degree fast path
 *
 * Detects: MATCH (n)-[r]->(m) RETURN n, count(r) ORDER BY count(r) DESC LIMIT K
 * (the "Top-N nodes by degree" pattern)
 *
 * Instead of:
 *   1. ScanNodes: fetch ALL nodes
 *   2. Build IN-list of ALL source IDs
 *   3. GROUP BY on all edges matching those IDs
 *   4. C-side sort + limit
 *
 * Generates a single SQL:
 *   SELECT src_col, count(*) AS cnt FROM pdb_edges e
 *     [JOIN pdb_nodes n ON ...] WHERE e.graph_id = X [AND ...]
 *     GROUP BY src_col ORDER BY cnt DESC LIMIT K
 * Then fetches node properties only for the K result nodes.
 *
 * Preconditions:
 *   - limit_hint > 0 (have LIMIT)
 *   - sort_hint_count > 0 with sort on the count column (not a group key)
 *   - group_count == 1 and group key is the source variable identifier
 *   - agg_count >= 1 with all aggregates being count()
 *   - Expand is directed (RIGHT or LEFT)
 *   - No Cartesian product child
 * ============================================================================ */
static CypherResultSet *
try_topn_degree_pushdown(CypherPlanAggregate *agg, CypherPlanExpand *exp,
                         CypherPlanFilter *interposed_filter pg_attribute_unused(),
                         char *filter_sql, bool need_node_join,
                         bool has_distinct, CypherExecContext *ctx)
{
    CypherResultSet *rs;
    CypherPlanScanNodes *scan = NULL;
    CypherPlanNode *walk;
    StringInfoData sql;
    int ret, i, j;
    int total_cols;
    int slot_count;
    const char *src_col;
    const char *count_expr;
    bool sort_on_count = false;

    /* An SQL tier: the scope builder applies the statement's scope, and
     * it declines where only the general executor may answer. */
    if (cypher_exec_scope_row_path_only(ctx))
        return NULL;

    /* Must have limit and sort hints */
    if (agg->limit_hint <= 0 || agg->sort_hint_count <= 0)
        return NULL;

    /* It ranks sources read from the edges alone, so under row security
     * a source the policies hide could rank: the general executor answers. */
    if (pdb_row_security_restricts())
        return NULL;

    /* Must have exactly one group key that is the source variable */
    if (agg->group_count != 1)
        return NULL;

    {
        CypherAstNode *gk_ast = agg->group_keys[0].expr->ast_expr;
        if (gk_ast == NULL || gk_ast->tag != CYP_AST_IDENT)
            return NULL;
        if (strcmp(((CypherAstIdent *) gk_ast)->name, exp->src_var) != 0)
            return NULL;
    }

    /* Every sort key must be the count column (slot_index >=
     * group_count): with the LIMIT in SQL, the SQL order chooses the rows.
     * The group key is a node, which the executor orders by its value, not
     * by node_id; an expression key has no SQL spelling here. */
    sort_on_count = (agg->sort_hint_count > 0);
    for (i = 0; i < agg->sort_hint_count; i++)
    {
        if (agg->sort_hints[i].slot_index < agg->group_count)
            sort_on_count = false;
    }
    if (!sort_on_count)
        return NULL;

    /* The child ScanNodes gives the source labels.  A Filter between the
     * hop and the scan restricts the sources, which the SQL below never
     * renders: only a bare scan serves. */
    walk = exp->base.child;
    if (walk != NULL && walk->tag == CYP_PLAN_SCAN_NODES)
        scan = (CypherPlanScanNodes *) walk;

    /* The SQL below restricts sources only by this scan's label: a
     * grandchild that is NOT the bare scan means an input set the SQL
     * cannot see (an anchored frontier, a hidden cartesian's
     * bindings), and serving would assert that input equals the
     * label's full extent -- a pushdown that runs no input rows must
     * prove its source set.  Decline. */
    if (scan == NULL)
        return NULL;

    /* The SQL below renders the scan by its labels alone: any other
     * filter on it (an inline map, a pushed WHERE, an id filter, a
     * pattern predicate) or a label group keeps the general executor. */
    if (!cypher_scan_keeps_label(scan) || scan->label_or_group_count > 0)
        return NULL;

    /* Determine column names based on direction */
    src_col = (exp->direction == CYP_REL_RIGHT) ? "e.from_node" : "e.to_node";
    count_expr = has_distinct
        ? (exp->direction == CYP_REL_RIGHT
            ? "count(DISTINCT e.to_node)" : "count(DISTINCT e.from_node)")
        : "count(*)";

    /* Build the Top-N degree SQL */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT %s AS src_id, %s AS cnt FROM pdb_edges e",
        src_col, count_expr);

    /* JOIN pdb_nodes for the source label filter, and for the source's
     * membership unless the junction fast path holds: a relationship whose
     * source left the graph must neither count nor rank its source
     * (cypher_hop_end_join_required). */
    if (scan != NULL && (scan->label != NULL || scan->label_count > 0 ||
                         cypher_hop_end_join_required()))
    {
        appendStringInfo(&sql,
            " JOIN pdb_nodes nsrc ON nsrc.node_id = %s", src_col);
        cypher_scope_clause(&sql, "nsrc", PDB_SCOPE_NODE, ctx);
    }

    /* JOIN pdb_nodes for destination label/property filter */
    if (need_node_join)
    {
        const char *dst_col = (exp->direction == CYP_REL_RIGHT)
            ? "e.to_node" : "e.from_node";
        appendStringInfo(&sql,
            " JOIN pdb_nodes n ON n.node_id = %s", dst_col);
        cypher_scope_clause(&sql, "n", PDB_SCOPE_NODE, ctx);
    }

    appendStringInfoString(&sql, " WHERE true");
    cypher_scope_clause(&sql, "e", PDB_SCOPE_EDGE, ctx);

    /* Source label filter */
    if (scan != NULL)
    {
        if (scan->label_count > 0)
            append_label_filter(&sql, "nsrc.node_labels",
                                scan->labels, scan->label_count);
        else if (scan->label != NULL)
        {
            char *q = quote_literal_cstr(scan->label);
            append_label_cont_and(&sql, "nsrc.node_labels", q);
            pfree(q);
        }
    }

    /* Edge type filter */
    append_edge_type_filter(&sql, "e", exp->edge_types, exp->edge_type_count);

    /* Destination label filter */
    if (exp->dst_label_count > 0)
        append_label_filter(&sql, "n.node_labels",
                            exp->dst_labels, exp->dst_label_count);
    else if (exp->dst_label)
    {
        char *q = quote_literal_cstr(exp->dst_label);
        append_label_cont_and(&sql, "n.node_labels", q);
        pfree(q);
    }

    /* Destination property filter */
    if (filter_sql)
        appendStringInfoString(&sql, filter_sql);

    /* Inline property filter on destination node */
    if (exp->dst_inline_props)
        append_inline_props_sql(&sql, "n", exp->dst_inline_props,
                                ctx->vars->count, ctx);

    /* Inline property filter on edge */
    append_inline_props_sql(&sql, "e", exp->edge_inline_props,
                            ctx->vars->count, ctx);

    appendStringInfo(&sql, " GROUP BY %s", src_col);

    /* ORDER BY: every hint is the count column (gated above) */
    {
        appendStringInfoString(&sql, " ORDER BY ");
        for (i = 0; i < agg->sort_hint_count; i++)
        {
            if (i > 0)
                appendStringInfoString(&sql, ", ");
            appendStringInfoString(&sql, "cnt");
            if (!agg->sort_hints[i].ascending)
                appendStringInfoString(&sql, " DESC");
        }
    }

    /* LIMIT */
    appendStringInfo(&sql, " LIMIT %d", agg->limit_hint);

    /* Execute the Top-N degree query */
    pdb_log_agg_sql("try_topn_degree_pushdown", sql.data);
    ret = SPI_execute(sql.data, true, 0);
    pfree(sql.data);

    if (ret != SPI_OK_SELECT || SPI_processed == 0)
    {
        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);
        return rs;
    }

    /* Collect top-K source IDs and their counts */
    {
        int k = (int) SPI_processed;
        int64 *src_ids = palloc(k * sizeof(int64));
        int64 *counts = palloc(k * sizeof(int64));
        StringInfoData id_list;

        for (i = 0; i < k; i++)
        {
            bool isnull;
            src_ids[i] = DatumGetInt64(
                SPI_getbinval(SPI_tuptable->vals[i],
                              SPI_tuptable->tupdesc, 1, &isnull));
            counts[i] = DatumGetInt64(
                SPI_getbinval(SPI_tuptable->vals[i],
                              SPI_tuptable->tupdesc, 2, &isnull));
        }

        /* Fetch node properties for the top-K nodes */
        initStringInfo(&id_list);
        for (i = 0; i < k; i++)
        {
            if (i > 0)
                appendStringInfoChar(&id_list, ',');
            appendStringInfo(&id_list, "%ld", (long) src_ids[i]);
        }

        {
            StringInfoData node_sql;
            HTAB *node_hash;
            HASHCTL nctl;

            typedef struct {
                int64 key;
                Datum node_jb;
            } NodeHashEntry;

            /* array_to_string, not the raw text[]: SPI_getvalue on the
             * bare column yields "{Label}", and the node builder would
             * emit that literal as the label (the degree tier's fetch
             * reads the labels the same way). */
            initStringInfo(&node_sql);
            appendStringInfo(&node_sql,
                "SELECT node_id, array_to_string(node_labels, ','), "
                "properties "
                "FROM pdb_nodes WHERE node_id IN (%s)",
                id_list.data);
            cypher_scope_clause(&node_sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);

            pfree(id_list.data);

            pdb_log_agg_sql("try_topn_degree_pushdown", node_sql.data);
            ret = SPI_execute(node_sql.data, true, 0);
            pfree(node_sql.data);

            /* Build node_id → JSONB hash */
            memset(&nctl, 0, sizeof(nctl));
            nctl.keysize = sizeof(int64);
            nctl.entrysize = sizeof(NodeHashEntry);
            nctl.hcxt = CurrentMemoryContext;
            node_hash = hash_create("topn_nodes", k * 2, &nctl,
                                    HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

            if (ret == SPI_OK_SELECT)
            {
                for (i = 0; i < (int) SPI_processed; i++)
                {
                    bool isnull, props_null;
                    int64 nid;
                    char *node_type;
                    Datum props;
                    NodeHashEntry *ne;

                    nid = DatumGetInt64(
                        SPI_getbinval(SPI_tuptable->vals[i],
                                      SPI_tuptable->tupdesc, 1, &isnull));
                    node_type = SPI_getvalue(SPI_tuptable->vals[i],
                                             SPI_tuptable->tupdesc, 2);
                    props = SPI_getbinval(SPI_tuptable->vals[i],
                                          SPI_tuptable->tupdesc, 3, &props_null);

                    /* Build node JSONB — already in current memory context
                     * since cypher_build_node_jsonb uses pushJsonbValue */
                    ne = hash_search(node_hash, &nid, HASH_ENTER, NULL);
                    ne->node_jb = cypher_build_node_jsonb(
                        nid, node_type ? node_type : "", props, props_null);

                    if (node_type)
                        pfree(node_type);
                }
            }

            /* Build result set in the correct order (already sorted by
             * SQL), in the partitioned row layout (see exec_aggregate)
             * -- outputs at [var_count, ...), var-slot dual writes for
             * downstream readers. */
            int var_count = ctx->vars->count;

            total_cols = agg->group_count + agg->agg_count;
            slot_count = var_count + total_cols;

            rs = palloc0(sizeof(CypherResultSet));
            cypher_rs_init(rs);

            for (i = 0; i < k; i++)
            {
                CypherExecRow out_row;
                NodeHashEntry *ne;
                int target_slot;

                cypher_row_init(&out_row, slot_count);
                out_row.agg_output_base = var_count;
                out_row.agg_output_count = total_cols;

                /* Group key (source node JSONB): the output slot plus
                 * the resolved variable slot. */
                target_slot = agg_group_key_slot(agg, 0, ctx, var_count);

                ne = hash_search(node_hash, &src_ids[i], HASH_FIND, NULL);
                if (ne != NULL)
                {
                    out_row.values[var_count] = ne->node_jb;
                    out_row.nulls[var_count] = false;
                    if (target_slot >= 0 && target_slot < var_count)
                    {
                        out_row.values[target_slot] = ne->node_jb;
                        out_row.nulls[target_slot] = false;
                    }
                }

                /* Aggregate values (counts) */
                for (j = 0; j < agg->agg_count; j++)
                {
                    target_slot = var_count + agg->group_count + j;
                    out_row.values[target_slot] =
                        cypher_make_jsonb_int(counts[i]);
                    out_row.nulls[target_slot] = false;
                    if (agg->agg_items[j].alias)
                    {
                        int var_slot = cypher_var_table_lookup(ctx->vars,
                                                               agg->agg_items[j].alias);
                        if (var_slot >= 0 && var_slot < var_count)
                        {
                            out_row.values[var_slot] =
                                out_row.values[target_slot];
                            out_row.nulls[var_slot] = false;
                        }
                    }
                }

                cypher_rs_add_row(rs, &out_row);
            }

            agg_hash_drop(node_hash);
        }

        pfree(src_ids);
        pfree(counts);
    }

    return rs;
}

static CypherResultSet *
try_aggregate_pushdown(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
    CypherPlanExpand *exp;
    CypherPlanNode *agg_child;
    CypherPlanFilter *interposed_filter = NULL;
    char *filter_sql = NULL;
    CypherResultSet *grandchild_rs;
    CypherResultSet *rs;
    int i, j, total_cols, src_slot;
    bool has_distinct = false;
    bool has_non_distinct = false;
    bool need_node_join = false;

    /* Group tracking */
    AggGroupData *groups;
    int group_count = 0, group_cap = 64;
    HTAB *group_hash;
    MemoryContext group_cxt;

    /* Source ID → group mapping */
    HTAB *src_to_group;
    HASHCTL sctl;
    StringInfoData in_list;
    bool in_first = true;
    int64 one_src_id = 0;

    /* An SQL tier: the scope builder applies the statement's scope, and
     * it declines where only the general executor may answer. */
    if (cypher_exec_scope_row_path_only(ctx))
        return NULL;

    /* Check preconditions: walk through optional Filter to reach Expand */
    if (agg->base.child == NULL)
        return NULL;

    agg_child = agg->base.child;
    if (agg_child->tag == CYP_PLAN_FILTER)
    {
        interposed_filter = (CypherPlanFilter *) agg_child;
        agg_child = interposed_filter->base.child;
    }
    if (agg_child == NULL || agg_child->tag != CYP_PLAN_EXPAND)
        return NULL;

    exp = (CypherPlanExpand *) agg_child;

    /* Must have a named source variable for pushdown */
    if (exp->src_var == NULL)
        return NULL;

    /* Only handle directed expands (RIGHT or LEFT) */
    if (exp->direction == CYP_REL_BOTH)
        return NULL;

    /* Bail out when the Expand sits on a Cartesian product, which
     * indicates multi-pattern MATCH with uncorrelated variables.
     * The pushdown GROUP BY SQL cannot account for inter-pattern
     * variable correlation, producing incorrect cross-product counts.
     * Walk through Filter nodes to find the actual plan child. */
    {
        CypherPlanNode *inner = exp->base.child;
        while (inner != NULL && inner->tag == CYP_PLAN_FILTER)
            inner = inner->child;
        if (inner != NULL && inner->tag == CYP_PLAN_CARTESIAN)
            return NULL;

        /* The interposed Filter is rendered (a destination predicate the
         * translator knows) or the tier declines: a count that skips it
         * counts the rows it drops -- a predicate on the relationship
         * (id(r), type(r)) or the source, or any Filter over a hop whose
         * destination has no name. */
        if (interposed_filter)
        {
            if (exp->dst_var == NULL)
                return NULL;
            filter_sql = try_translate_filter_to_sql(interposed_filter->predicate,
                                                      exp->dst_var, "n");
            if (filter_sql == NULL)
                return NULL;    /* can't push this filter into SQL */
        }

        /* Constraints on the Expand that the SQL below never renders:
         * serving despite one counts UNFILTERED edges, silently
         * dropping a WHERE the planner left on the Expand.  Decline to
         * the general executor, which applies them. */
        if (exp->dst_where_expr || exp->edge_where_expr ||
            exp->spatial_box ||
            exp->dst_id_subquery_sql || exp->dst_id_subquery_sql_param_name ||
            exp->anti_join_count > 0 || exp->triadic_src_var ||
            exp->same_src_dst || exp->sample_limit > 0 ||
            exp->edge_already_bound)
            return NULL;

        /* Determine whether a JOIN against pdb_nodes is needed.  Always
         * unless the junction fast path holds: a relationship counts only
         * when its far end is in the graph and visible, and only the join
         * tests that (cypher_hop_end_join_required). */
        need_node_join = (filter_sql != NULL || exp->dst_label != NULL ||
                          exp->dst_label_count > 0 || exp->dst_inline_props != NULL ||
                          cypher_hop_end_join_required());

        /* Try destination-grouped pushdown BEFORE the
         * Expand-grandchild bail below.  The dst-grouped path tracks
         * source multiplicity via grandchild_rs scan and emits
         * multipath-aware SQL (sum(mult) over JOIN VALUES), which is
         * correct for arbitrary multi-hop chains as long as group
         * keys are on dst_var and aggregates are count(*) or
         * count(dst_var). */
        {
            CypherResultSet *dst_rs = plexaridb_dst_grouped_pushdown
                ? try_dst_grouped_pushdown(agg, exp, interposed_filter,
                                           filter_sql, ctx)
                : NULL;
            if (dst_rs != NULL)
                return dst_rs;
        }

        /* Bail out when grandchild is itself an Expand: this means the
         * outer Expand is part of a fixed-length pattern chain.  The
         * remaining pushdowns in this function (non-dst-grouped, e.g.
         * count over the whole edge stream) count edges from the
         * Expand's src var without enforcing edge-uniqueness vs the
         * inner Expand's edge.  Declining leaves the hop to
         * exec_expand, which applies the relationship-uniqueness check
         * (expand_trail_dup in cypher_exec_traverse.c). */
        if (inner != NULL && inner->tag == CYP_PLAN_EXPAND)
            return NULL;
        /* The same for a walk of the clause below (its relationships are
         * the row's, which the count never excludes). */
        if (hops_below_may_share_edge(exp->base.child, exp->pattern_seq,
                                      exp->edge_types, exp->edge_type_count))
            return NULL;
    }

    /* If group keys reference dst_var or edge_var (or any property of
     * either), the generic pushdown below evaluates them on the
     * grandchild row where neither is bound yet — producing all-NULL
     * keys collapsed into a single bogus group.  Decline, so the
     * general executor evaluates them over the Expand's own rows. */
    if (agg->group_count > 0 &&
        (exp->dst_var != NULL || exp->edge_var != NULL))
    {
        for (j = 0; j < agg->group_count; j++)
        {
            CypherAstNode *gast = agg->group_keys[j].expr->ast_expr;
            if (gast == NULL)
                continue;
            if ((exp->dst_var &&
                 ast_expr_references_var(gast, exp->dst_var)) ||
                (exp->edge_var &&
                 ast_expr_references_var(gast, exp->edge_var)))
                return NULL;  /* fallback to row-wise exec_aggregate */
        }
    }

    /* All aggregates must be count on the expand's destination variable */
    for (j = 0; j < agg->agg_count; j++)
    {
        CypherAstNode *ast = agg->agg_items[j].expr->ast_expr;
        CypherAstFuncCall *fc;

        if (ast == NULL || ast->tag != CYP_AST_FUNC_CALL)
            return NULL;

        fc = (CypherAstFuncCall *) ast;
        if (pg_strcasecmp(fc->func_name, "count") != 0)
            return NULL;

        if (fc->distinct)
            has_distinct = true;
        else
            has_non_distinct = true;

        /* count(*) is fine */
        if (is_count_star(ast))
            continue;

        /* count(var) — var must be the expand's destination or edge
         * variable; a DISTINCT count renders the destination's column,
         * so it must name the destination */
        if (fc->args.count == 1 &&
            fc->args.items[0]->tag == CYP_AST_IDENT)
        {
            CypherAstIdent *ident = (CypherAstIdent *) fc->args.items[0];
            bool is_dst = (exp->dst_var != NULL &&
                           strcmp(ident->name, exp->dst_var) == 0);
            bool is_edge = (exp->edge_var != NULL &&
                            strcmp(ident->name, exp->edge_var) == 0);
            if (!is_dst && !is_edge)
                return NULL;
            if (fc->distinct && !is_dst)
                return NULL;
        }
        else
            return NULL;
    }

    /* The pushdown SQL carries ONE count column; a mix of distinct and
     * plain counts cannot share it — the plain item would receive the
     * distinct count.  The general executor computes mixed aggregates
     * exactly. */
    if (has_distinct && has_non_distinct)
        return NULL;

    /* Try Top-N degree fast path: skip grandchild entirely
     * when there is ORDER BY count DESC LIMIT K on the aggregate.
     * This avoids materializing all source nodes just to count degrees. */
    {
        CypherResultSet *topn_rs = plexaridb_topn_degree_pushdown
            ? try_topn_degree_pushdown(agg, exp, interposed_filter, filter_sql,
                                       need_node_join, has_distinct, ctx)
            : NULL;
        if (topn_rs != NULL)
            return topn_rs;
    }

    /* Execute grandchild plan (expand's child) to get input rows */
    grandchild_rs = cypher_exec_plan(exp->base.child, ctx);
    if (grandchild_rs == NULL || grandchild_rs->row_count == 0)
    {
        /* no input rows: no groups, but an ungrouped count is one row */
        if (agg->group_count == 0)
            return count_result_row(agg, ctx, 0);
        rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(rs);
        return rs;
    }

    /* A destination or edge variable bound in the input rows is a
     * constraint the pushdown SQL never renders — it would count
     * every destination of the source set (see agg_input_binds_var). */
    if (agg_input_binds_var(grandchild_rs, ctx, exp->dst_var) ||
        agg_input_binds_var(grandchild_rs, ctx, exp->edge_var))
        return NULL;

    total_cols = agg->group_count + agg->agg_count;
    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);

    src_slot = cypher_var_table_lookup(ctx->vars, exp->src_var);
    if (src_slot < 0)
        return rs;

    /* Build group hash + src_id → group mapping in a single pass */
    groups = palloc(group_cap * sizeof(AggGroupData));

    group_cxt = CurrentMemoryContext;
    group_hash = agg_key_table_create("pushdown_groups", 64,
                                      sizeof(AggGroupHashEntry));

    memset(&sctl, 0, sizeof(sctl));
    sctl.keysize = sizeof(int64);
    sctl.entrysize = sizeof(SrcGroupHashEntry);
    sctl.hcxt = CurrentMemoryContext;
    src_to_group = hash_create("pushdown_src2grp", 64, &sctl,
                               HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    initStringInfo(&in_list);

    for (i = 0; i < grandchild_rs->row_count; i++)
    {
        StringInfoData key_str;
        AggGroupHashEntry *gentry;
        AggGroupData *grp;
        bool found;
        Datum src_jb, id_datum;
        int64 src_id;
        SrcGroupHashEntry *sentry;

        if (i % 1000 == 0)
            CHECK_FOR_INTERRUPTS();

        /* Extract source node ID */
        if (src_slot >= grandchild_rs->rows[i].slot_count ||
            grandchild_rs->rows[i].nulls[src_slot])
            continue;

        src_jb = grandchild_rs->rows[i].values[src_slot];
        id_datum = cypher_jsonb_get_field(src_jb, PDB_KEY_SYS_ID);
        if (DatumGetPointer(id_datum) == NULL)
            continue;

        src_id = cypher_jsonb_to_int64(id_datum);

        /* The canonical group key, as the row aggregator builds it:
         * value identity, never display text */
        initStringInfo(&key_str);
        for (j = 0; j < agg->group_count; j++)
        {
            Datum gv = cypher_eval_expr(
                agg->group_keys[j].expr->ast_expr,
                &grandchild_rs->rows[i], ctx);

            agg_group_key_append(&key_str, gv);
            appendStringInfoChar(&key_str, '\x01');
        }

        /* Find or create group */
        gentry = agg_key_enter(group_hash, group_cxt, key_str.data,
                               key_str.len, &found);
        pfree(key_str.data);

        if (!found)
        {
            if (group_count >= group_cap)
            {
                if (group_cap > INT_MAX / 2)
                    ereport(ERROR,
                            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                             errmsg("aggregation has too many groups")));
                group_cap *= 2;
                groups = repalloc(groups, group_cap * sizeof(AggGroupData));
            }

            gentry->group_idx = group_count;
            grp = &groups[group_count++];

            grp->states = palloc0(agg->agg_count * sizeof(CypherAggState));
            grp->group_vals = palloc(agg->group_count * sizeof(Datum));
            grp->distinct_sets = NULL; /* not needed — SQL handles DISTINCT */

            for (j = 0; j < agg->agg_count; j++)
                cypher_agg_init(&grp->states[j], "count");

            for (j = 0; j < agg->group_count; j++)
            {
                grp->group_vals[j] = cypher_eval_expr(
                    agg->group_keys[j].expr->ast_expr,
                    &grandchild_rs->rows[i], ctx);
            }
        }
        else
        {
            grp = &groups[gentry->group_idx];
        }

        /* Map src_id → group (build IN-list of unique src_ids) */
        sentry = hash_search(src_to_group, &src_id, HASH_ENTER, &found);
        if (!found)
        {
            sentry->group_idx = gentry->group_idx;
            sentry->multiplicity = 1;

            if (!in_first)
                appendStringInfoChar(&in_list, ',');
            appendStringInfo(&in_list, "%ld", (long) src_id);
            in_first = false;
            one_src_id = src_id;
        }
        else
        {
            /* Same src_id reached via multiple paths — track multiplicity */
            sentry->multiplicity++;
        }
    }

    if (group_count == 0 || in_list.len == 0)
    {
        agg_hash_drop(group_hash);
        agg_hash_drop(src_to_group);
        pfree(in_list.data);
        /* no row reached a source (every one null): no groups, but an
         * ungrouped count is one row, as for no input at all */
        if (agg->group_count == 0)
            return count_result_row(agg, ctx, 0);
        return rs;
    }

    /* A per-source distinct count summed across the sources of one
     * group over-counts destinations the sources share.  Grouped
     * distinct is kept only when every group holds exactly ONE source;
     * the ungrouped case is computed by one GLOBAL count(DISTINCT)
     * below.  Merged groups decline to the general executor, which
     * computes them exactly. */
    if (has_distinct && agg->group_count > 0)
    {
        HASH_SEQ_STATUS s2;
        SrcGroupHashEntry *se2;
        int *nsrc = palloc0(sizeof(int) * group_count);
        bool merged = false;

        hash_seq_init(&s2, src_to_group);
        while ((se2 = hash_seq_search(&s2)) != NULL)
        {
            if (se2->group_idx < group_count &&
                ++nsrc[se2->group_idx] > 1)
                merged = true;
        }
        pfree(nsrc);
        if (merged)
        {
            agg_hash_drop(group_hash);
            agg_hash_drop(src_to_group);
            pfree(in_list.data);
            return NULL;
        }
    }

    /* Build and execute the COUNT query */
    {
        StringInfoData sql;
        int ret;
        const char *count_expr = has_distinct
            ? "count(DISTINCT e.to_node)"
            : "count(*)";
        char *node_join = "";
        /* Ungrouped distinct: ONE global count(DISTINCT) — never a sum
         * of per-source counts, which over-counts shared destinations. */
        bool global_distinct = (has_distinct && agg->group_count == 0);
        /* From one source node, with no value of the statement in the
         * text, the node's id is a parameter and the plan is kept: the
         * names and the scope the text carries make it another text, and
         * so another plan, for another pattern or another role. */
        bool one_source = (hash_get_num_entries(src_to_group) == 1 &&
                           filter_sql == NULL &&
                           exp->dst_inline_props == NULL &&
                           exp->edge_inline_props == NULL);
        const char *ids = one_source ? "$1" : in_list.data;

        if (need_node_join)
        {
            StringInfoData nj;
            initStringInfo(&nj);
            if (exp->direction == CYP_REL_RIGHT)
                appendStringInfoString(&nj,
                    " JOIN pdb_nodes n ON n.node_id = e.to_node");
            else
                appendStringInfoString(&nj,
                    " JOIN pdb_nodes n ON n.node_id = e.from_node");
            cypher_scope_clause(&nj, "n", PDB_SCOPE_NODE, ctx);
            node_join = nj.data;
        }

        initStringInfo(&sql);

        if (exp->direction == CYP_REL_RIGHT)
        {
            appendStringInfo(&sql,
                "SELECT %s%s AS cnt "
                "FROM pdb_edges e%s WHERE e.from_node IN (%s)",
                global_distinct ? "" : "e.from_node AS src_id, ",
                count_expr, node_join, ids);
        }
        else /* CYP_REL_LEFT */
        {
            appendStringInfo(&sql,
                "SELECT %s%s AS cnt "
                "FROM pdb_edges e%s WHERE e.to_node IN (%s)",
                global_distinct ? "" : "e.to_node AS src_id, ",
                has_distinct ? "count(DISTINCT e.from_node)" : "count(*)",
                node_join, ids);
        }
        cypher_scope_clause(&sql, "e", PDB_SCOPE_EDGE, ctx);

        append_edge_type_filter(&sql, "e", exp->edge_types, exp->edge_type_count);

        if (exp->dst_label_count > 0)
            append_label_filter(&sql, "n.node_labels", exp->dst_labels, exp->dst_label_count);
        else if (exp->dst_label)
        {
            char *q = quote_literal_cstr(exp->dst_label);
            append_label_cont_and(&sql, "n.node_labels", q);
            pfree(q);
        }

        if (filter_sql)
            appendStringInfoString(&sql, filter_sql);

        /* Inline property filter on destination node (e.g., {name: "Charlie"}) */
        if (exp->dst_inline_props)
            append_inline_props_sql(&sql, "n", exp->dst_inline_props,
                                    ctx->vars->count, ctx);

        /* Inline property filter on edge (e.g., -[:R {weight: 1}]->) */
        append_inline_props_sql(&sql, "e", exp->edge_inline_props,
                                ctx->vars->count, ctx);

        if (!global_distinct)
            appendStringInfoString(&sql, " GROUP BY src_id");

        /* ORDER BY pushdown: append ORDER BY when sort hints
         * reference the count column.  This lets PostgreSQL use optimized sort
         * within the GROUP BY instead of post-hoc qsort in C.
         * NOTE: Do NOT push LIMIT here — the IN-list path creates groups for
         * all source nodes, and SQL LIMIT would truncate results, causing
         * groups to get count=0 incorrectly.  Use try_topn_degree_pushdown
         * for the full Top-N fast path instead. */
        if (!global_distinct && agg->sort_hint_count > 0)
        {
            appendStringInfoString(&sql, " ORDER BY ");
            for (i = 0; i < agg->sort_hint_count; i++)
            {
                if (i > 0)
                    appendStringInfoString(&sql, ", ");
                if (agg->sort_hints[i].slot_index >= agg->group_count)
                    appendStringInfoString(&sql, "cnt");
                else
                    appendStringInfoString(&sql, "src_id");
                if (!agg->sort_hints[i].ascending)
                    appendStringInfoString(&sql, " DESC");
            }
        }

        pfree(in_list.data);

        pdb_log_agg_sql("try_aggregate_pushdown", sql.data);
        if (one_source)
        {
            Oid         id_type = INT8OID;
            Datum       id_val = Int64GetDatum(one_src_id);

            ret = cypher_kept_point_read(sql.data, 1, &id_type, &id_val);
        }
        else
            ret = SPI_execute(sql.data, true, 0);
        pfree(sql.data);

        if (ret == SPI_OK_SELECT && global_distinct)
        {
            /* One row, one global distinct count, one implicit group. */
            if (SPI_processed > 0 && group_count > 0)
            {
                bool isnull;
                int64 cnt = DatumGetInt64(
                    SPI_getbinval(SPI_tuptable->vals[0],
                                  SPI_tuptable->tupdesc, 1, &isnull));

                for (j = 0; j < agg->agg_count; j++)
                    groups[0].states[j].count += cnt;
            }
        }
        else if (ret == SPI_OK_SELECT)
        {
            for (i = 0; i < (int) SPI_processed; i++)
            {
                bool isnull;
                int64 src_id;
                int64 cnt;
                SrcGroupHashEntry *sentry;

                src_id = DatumGetInt64(
                    SPI_getbinval(SPI_tuptable->vals[i],
                                  SPI_tuptable->tupdesc, 1, &isnull));
                cnt = DatumGetInt64(
                    SPI_getbinval(SPI_tuptable->vals[i],
                                  SPI_tuptable->tupdesc, 2, &isnull));

                sentry = hash_search(src_to_group, &src_id, HASH_FIND, NULL);
                if (sentry && sentry->group_idx < group_count)
                {
                    /* Multiply by source multiplicity: when a node is
                     * reached via N paths, each path produces cnt
                     * destination edges.  A DISTINCT count is
                     * multiplicity-INVARIANT — repeating the source does
                     * not grow its distinct destination set — and at this
                     * point every group holds exactly one source, so the
                     * per-source count IS the group's distinct count. */
                    int64 adjusted_cnt = has_distinct
                        ? cnt : cnt * sentry->multiplicity;
                    for (j = 0; j < agg->agg_count; j++)
                        groups[sentry->group_idx].states[j].count += adjusted_cnt;
                }
            }
        }
    }

    /* Emit group results.  With GROUP KEYS: the general executor's
     * partitioned layout (see exec_aggregate) -- var-table slots below,
     * the aggregate's positional outputs at [var_count, var_count +
     * total_cols) with agg_output_base telling the renderer.  Outputs
     * written from slot 0 would collide with the variables' slots: an
     * un-aliased key would land in another variable's slot and read
     * null.  WITHOUT group keys (the implicit group -- correlated CALL
     * subqueries land here) the outputs are written from slot 0 with the
     * alias redirecting the single write, which those consumers read,
     * unless agg_legacy_slots_collide finds a collision; then the
     * partitioned layout serves here too. */
    {
        int var_count = ctx->vars->count;
        int use_part = (agg->group_count > 0) ||
                       agg_legacy_slots_collide(agg, ctx,
                                                var_count > total_cols ? var_count : total_cols);
        int slot_count = use_part ? var_count + total_cols
                                  : (ctx->vars->count > total_cols
                                     ? ctx->vars->count : total_cols);

        for (i = 0; i < group_count; i++)
        {
            CypherExecRow out_row;
            AggGroupData *grp = &groups[i];

            /* MATCH (n)-->(b) only emits rows where n has at least
             * one outgoing edge.  Without this filter, scan-pushdown
             * would emit a count=0 group for nodes that contributed
             * a src_id to the IN-list but had no matching edges
             * (openCypher TCK Pattern2, scenario 8).  Skip groups whose
             * every count is 0.
             *
             * But when there are no user GROUP BY keys, the implicit
             * "group" is the entire input (e.g. correlated CALL
             * subquery RETURN count(b) per outer row).  Cypher
             * semantics: count() over zero rows is 0, not absent —
             * the outer row must survive.  So only apply the
             * zero-skip when there are explicit group keys. */
            if (agg->group_count > 0)
            {
                bool all_zero = true;
                for (j = 0; j < agg->agg_count; j++)
                {
                    if (grp->states[j].count != 0)
                    {
                        all_zero = false;
                        break;
                    }
                }
                if (all_zero)
                    continue;
            }

            cypher_row_init(&out_row, slot_count);
            if (use_part)
            {
                out_row.agg_output_base = var_count;
                out_row.agg_output_count = total_cols;
            }

            for (j = 0; j < agg->group_count; j++)
            {
                int seq_slot = var_count + j;

                out_row.values[seq_slot] = grp->group_vals[j];
                out_row.nulls[seq_slot] = false;
                if (agg->group_keys[j].alias)
                {
                    int var_slot = cypher_var_table_lookup(ctx->vars,
                                                           agg->group_keys[j].alias);
                    if (var_slot >= 0 && var_slot < var_count)
                    {
                        out_row.values[var_slot] = grp->group_vals[j];
                        out_row.nulls[var_slot] = false;
                    }
                }
            }

            for (j = 0; j < agg->agg_count; j++)
            {
                int target_slot = (use_part ? var_count : 0)
                                  + agg->group_count + j;
                Datum finalized = cypher_agg_finalize(&grp->states[j]);
                CypherAstNode *item_ast = agg->agg_items[j].expr->ast_expr;

                /* When the projected expression isn't a bare aggregate
                 * (e.g. count(a) + 3, head(collect(x))), evaluate the
                 * wrapping expression with the aggregate's finalized
                 * result substituted in.  Mirrors the ungrouped path's
                 * override mechanism. */
                {
                    bool is_outer_func_wrap = false;
                    if (item_ast && item_ast->tag == CYP_AST_FUNC_CALL)
                    {
                        CypherAstFuncCall *outer_fc =
                            (CypherAstFuncCall *) item_ast;
                        is_outer_func_wrap =
                            !exec_is_agg_func_name(outer_fc->func_name)
                            && find_nested_agg_func(item_ast) != NULL;
                    }
                if (item_ast &&
                    (item_ast->tag == CYP_AST_CASE ||
                     is_outer_func_wrap ||
                     (item_ast->tag != CYP_AST_FUNC_CALL &&
                      find_nested_agg_func(item_ast) != NULL)))
                {
                    CypherAstFuncCall *nested = find_nested_agg_func(item_ast);
                    if (nested)
                    {
                        ctx->agg_override_node = (CypherAstNode *) nested;
                        ctx->agg_override_result = finalized;
                        finalized = cypher_eval_expr(
                            item_ast, &out_row, ctx);
                        ctx->agg_override_node = NULL;
                    }
                }
                }

                if (use_part)
                {
                    out_row.values[target_slot] = finalized;
                    out_row.nulls[target_slot] = false;
                    if (agg->agg_items[j].alias)
                    {
                        int var_slot = cypher_var_table_lookup(ctx->vars,
                                                               agg->agg_items[j].alias);
                        if (var_slot >= 0 && var_slot < var_count)
                        {
                            out_row.values[var_slot] = finalized;
                            out_row.nulls[var_slot] = false;
                        }
                    }
                }
                else
                {
                    /* slot-0 layout: the alias REDIRECTS the write */
                    if (agg->agg_items[j].alias)
                    {
                        int var_slot = cypher_var_table_lookup(ctx->vars,
                                                               agg->agg_items[j].alias);
                        if (var_slot >= 0 && var_slot < slot_count)
                            target_slot = var_slot;
                    }
                    out_row.values[target_slot] = finalized;
                    out_row.nulls[target_slot] = false;
                }
            }

            cypher_rs_add_row(rs, &out_row);
        }
    }

    agg_hash_drop(group_hash);
    agg_hash_drop(src_to_group);

    return rs;
}

/* ============================================================================
 * Hub-aggregate fast path (the plexaridb.gai_hub_aggregate switch; GAI
 * stands for graph adjacency index).
 *
 * Targets a hub-rooted multi-hop shape with count(DISTINCT dst) GROUP
 * BY mid_var.prop, such as counting the posts of the forums a person's
 * friends belong to:
 *
 *   MATCH (hub:L {id: <literal>})-[:T1]-(*)<-[:T2]-(group_node)-[:T3]->(target)
 *   RETURN group_node.<prop>, count(DISTINCT target)
 *
 * The naive plan walks ~|hub friends| × |group_nodes_per_friend| ×
 * |targets_per_group| paths through SPI, which scales poorly on large
 * graphs with high-degree hub nodes and can exhaust backend memory.
 *
 * This path uses graph_store / CSR adjacency directly with **per-hop
 * deduplication** at the node level (not the path level), so memory is
 * bounded by the number of distinct nodes at each hop:
 *
 *   1. From hub, walk hop1 (single CSR lookup), dedupe into set H1.
 *   2. From each node in H1, walk hop2, dedupe into set H2.
 *   3. ... until the hop that owns group keys (hop G).
 *   4. For each node in H_G, walk hop G+1..N to the target type, count
 *      distinct targets reached.  These walks are independent, so memory
 *      is bounded by the largest single group's reach.
 *
 * Since count(DISTINCT) is path-independent, deduplicating at each hop
 * does not change the result.
 *
 * Declines on anything that breaks path-independence (count without
 * DISTINCT, group keys not on the chain, nontrivial filters, etc.), and
 * the next tier or the general executor answers.
 * ============================================================================ */

#define GAI_HUB_MAX_HOPS 6
#define GAI_HUB_MAX_NODES_PER_HOP 200000

typedef struct GaiHubGroupEntry
{
    int64  node_id;     /* the group_node */
    int64  count;       /* count(DISTINCT target) for this group */
} GaiHubGroupEntry;

/* Walk one hop on the CSR for a set of source node IDs, deduplicating
 * destinations into out_set.  out_set is a HASH_BLOBS htab keyed by
 * int64 node_id with no extra payload (just presence). Returns false on
 * frontier-cap violation. */
static bool
gai_hub_walk_hop(int64 *src_ids, int src_count,
                 int16 type_id, int8 dir_want,
                 HTAB *out_set, int *out_size)
{
    int i;
    int sz = 0;

    for (i = 0; i < src_count; i++)
    {
        int64 *nbrs = NULL;
        int16 *types = NULL;
        int64 *eids = NULL;
        int8  *dirs = NULL;
        int32  cnt = 0;
        int64  base = -1;
        int    k;

        CHECK_FOR_INTERRUPTS();

        /* A source the pending edge ops touch has a run that is
         * not its adjacency; the flag declines the pushdown below. */
        agg_run_of_id(src_ids[i]);
        if (!graph_store_get_raw_neighbors_full(src_ids[i],
                                                 &nbrs, &types, &eids, &dirs,
                                                 &cnt, &base))
            continue;
        if (cnt == 0 || types == NULL || dirs == NULL)
            continue;

        for (k = 0; k < cnt; k++)
        {
            bool found;
            int64 dst;
            if (types[k] != type_id) continue;
            if (dir_want != -1 && dirs[k] != dir_want) continue;
            dst = GS_RUN_ID(nbrs, base, k);
            hash_search(out_set, &dst, HASH_ENTER, &found);
            if (!found)
            {
                sz++;
                if (sz > GAI_HUB_MAX_NODES_PER_HOP)
                    return false;
            }
        }
    }
    *out_size = sz;
    return true;
}

/* Materialize the keys of a HTAB<int64> into a fresh int64 array. */
static int64 *
gai_hub_materialize_set(HTAB *set, int *out_count)
{
    HASH_SEQ_STATUS seq;
    int64 *arr;
    int n = (int) hash_get_num_entries(set);
    int i = 0;
    int64 *e;

    arr = palloc(n * sizeof(int64));
    hash_seq_init(&seq, set);
    while ((e = (int64 *) hash_seq_search(&seq)) != NULL)
        arr[i++] = *e;
    *out_count = i;
    return arr;
}

static CypherResultSet *
try_gai_hub_aggregate_pushdown(CypherPlanAggregate *agg,
                               CypherExecContext *ctx)
{
    CypherPlanNode    *walk;
    CypherPlanExpand  *chain[GAI_HUB_MAX_HOPS];
    int                chain_len = 0;
    CypherPlanScanNodes *scan = NULL;
    int                i, j;
    int64              start_node_id;
    int                group_hop_idx;  /* 1..chain_len = hop whose dst is the group node */
    int                agg_target_hop; /* must be > group_hop_idx; the count(DISTINCT) target */
    int                group_count_local;
    char              *group_prop[8];
    int16              hop_type_ids[GAI_HUB_MAX_HOPS];
    int8               hop_dir_want[GAI_HUB_MAX_HOPS];
    CypherResultSet   *rs = NULL;
    int                total_cols;

    /* It reads the store, which applies no scope: none while one is set. */
    if (cypher_exec_scope_active(ctx))
        return NULL;

    /* Preconditions on aggregate. */
    if (agg == NULL || agg->base.child == NULL)
        return NULL;
    if (agg->group_count == 0 || agg->group_count > 8)
        return NULL;

    /* One aggregate, count(DISTINCT v) where v is an ident — that's
     * the path-independence guarantee that permits dedup at each hop.
     * The tier fills one aggregate column: a second item would answer
     * null. */
    if (agg->agg_count != 1)
        return NULL;
    {
        CypherAstNode *ast = agg->agg_items[0].expr->ast_expr;
        CypherAstFuncCall *fc;
        if (ast == NULL || ast->tag != CYP_AST_FUNC_CALL)
            return NULL;
        fc = (CypherAstFuncCall *) ast;
        if (pg_strcasecmp(fc->func_name, "count") != 0)
            return NULL;
        if (!fc->distinct)
            return NULL;
        if (fc->args.count != 1 ||
            fc->args.items[0]->tag != CYP_AST_IDENT)
            return NULL;
    }

    /* Walk plan tree collecting chain. */
    walk = agg->base.child;
    while (walk != NULL && chain_len < GAI_HUB_MAX_HOPS)
    {
        if (walk->tag == CYP_PLAN_EXPAND)
        {
            CypherPlanExpand *e = (CypherPlanExpand *) walk;
            chain[chain_len++] = e;
            walk = walk->child;
            continue;
        }
        if (walk->tag == CYP_PLAN_SCAN_NODES)
        {
            scan = (CypherPlanScanNodes *) walk;
            break;
        }
        return NULL;
    }
    if (chain_len < 2 || scan == NULL)
    {
        return NULL;
    }

    /* The per-hop walk renders no constraint on a hop: any constraint
     * keeps the general executor. */
    for (i = 0; i < chain_len; i++)
    {
        CypherPlanExpand *e = chain[i];

        if (e->dst_where_expr || e->dst_inline_props ||
            e->edge_where_expr || e->edge_inline_props ||
            e->dst_id_subquery_sql || e->dst_id_subquery_sql_param_name ||
            e->spatial_box || e->anti_join_count > 0 ||
            e->same_src_dst ||
            e->edge_already_bound || e->triadic_src_var ||
            e->sample_limit > 0)
            return NULL;
        /* The walk follows one relationship type a hop, read from
         * edge_types[0]: a hop of any type, or of several, has none. */
        if (e->edge_type_count != 1 || e->edge_types == NULL)
            return NULL;
    }

    /* Relationship uniqueness: the node-set walk keeps no relationship,
     * so two hops of one MATCH clause that could bind one relationship
     * decline. */
    for (i = 0; i < chain_len; i++)
    {
        int jj;

        for (jj = i + 1; jj < chain_len; jj++)
            if (chain[i]->pattern_seq == chain[jj]->pattern_seq &&
                count_types_overlap(chain[i]->edge_types, chain[i]->edge_type_count,
                                    chain[jj]->edge_types, chain[jj]->edge_type_count))
                return NULL;
    }

    /* Bound-destination hop: this tier dedups at EVERY hop, which is
     * sound only under the path-independence its own contract claims --
     * "count(DISTINCT v) where v is an ident".  A hop whose destination
     * variable is already bound earlier in the pattern breaks exactly
     * that: which nodes qualify then depends on WHICH earlier binding
     * the walk arrived through, so a per-hop dedup drops the constraint
     * and counts a superset: in (post)-[:HAS_CREATOR]->(f) with f bound by
     * an earlier KNOWS hop, it would count every post of the forum.  The
     * general executor pairs this correctly, so declining costs
     * correctness nothing. */
    for (i = 0; i < chain_len; i++)
    {
        CypherPlanExpand *e = chain[i];

        if (e->dst_var == NULL)
            continue;
        if (scan->variable != NULL &&
            strcmp(e->dst_var, scan->variable) == 0)
            return NULL;
        for (j = 0; j < chain_len; j++)
        {
            if (j == i)
                continue;
            if ((chain[j]->src_var != NULL &&
                 strcmp(chain[j]->src_var, e->dst_var) == 0) ||
                (chain[j]->dst_var != NULL &&
                 strcmp(chain[j]->dst_var, e->dst_var) == 0))
                return NULL;
        }
    }

    /* The start: id(source) = N (a statement id, translated below), or an
     * inline {id: N} the hot-column probe resolves to exactly one node
     * holding the PROPERTY (already a node id; the map's value never is).
     * Any other inline map declines: the walk applies no property test. */
    int64 lit_id = -1;
    int64 prop_node = -1;
    if (scan->inline_props != NULL)
    {
        if (scan->node_id_filter >= 0 ||
            !scan_inline_id_node(scan, ctx, &prop_node))
            return NULL;
    }
    else if (scan->node_id_filter >= 0)
    {
        if (scan_names_a_label(scan))
            return NULL;    /* the walk would not test the label */
        lit_id = scan->node_id_filter;
    }
    if (lit_id < 0 && prop_node < 0)
        return NULL;
    /* The walk starts from that one node and tests nothing else of it */
    if (scan->scan_where_expr || scan->spatial_box ||
        scan->anti_join_count > 0 || scan->id_list_filter != NULL ||
        scan->id_subquery_sql != NULL ||
        scan->id_subquery_sql_param_name != NULL)
    {
        return NULL;
    }
    if (scan->variable == NULL)
    {
        return NULL;
    }
    {
        CypherPlanExpand *innermost = chain[chain_len - 1];
        if (strcmp(innermost->src_var, scan->variable) != 0)
        {
            return NULL;
        }
    }
    start_node_id = prop_node >= 0 ? prop_node : lit_id;

    /* The walk reads the store, which applies no policy: under row
     * security the general executor answers. */
    if (pdb_row_security_restricts())
        return NULL;

    /* Per-backend lazy load.  graph_store_get_raw_neighbors_full()
     * detects a rebuild by another process (gs_refresh_if_stale), so no
     * explicit freshness check is needed here: every CSR read maps the
     * current base. */
    if (!graph_store_is_loaded())
    {
        if (!graph_store_ensure_loaded())
            return NULL;
    }
    if (!graph_store_edge_overlay_ready() || graph_store_segments_edge_pending() != 0 ||
        !agg_touched_begin())
        return NULL;

    /* Heuristic gating: only worth doing when the start node is a hub.
     * Cheap probe: count outgoing edges via CSR. */
    {
        int64 *probe_nbrs = NULL;
        int16 *probe_types = NULL;
        int64 *probe_eids = NULL;
        int8  *probe_dirs = NULL;
        int32  probe_cnt = 0;
        int64  probe_base = -1;
        agg_run_of_id(start_node_id);
        if (graph_store_get_raw_neighbors_full(start_node_id,
                                                &probe_nbrs, &probe_types,
                                                &probe_eids, &probe_dirs,
                                                &probe_cnt, &probe_base))
        {
            if (probe_cnt < 100)
                return NULL;  /* not a hub: decline */
        }
        else
        {
            return NULL;  /* hub not in CSR */
        }
    }

    /* Resolve hop edge type IDs and directions. */
    for (i = 0; i < chain_len; i++)
    {
        CypherPlanExpand *e = chain[chain_len - 1 - i];
        int16 tid = graph_store_get_edge_type_id(e->edge_types[0]);
        if (tid < 0)
            return NULL;
        hop_type_ids[i] = tid;
        if (e->direction == CYP_REL_RIGHT)      hop_dir_want[i] = 0;
        else if (e->direction == CYP_REL_LEFT)  hop_dir_want[i] = 1;
        else                                    hop_dir_want[i] = -1;
    }

    /* All group keys must be <var>.<prop> with the same var, and that
     * var must be the dst_var of one chain hop (the "group hop"). */
    group_count_local = agg->group_count;
    {
        const char *gvar = NULL;
        int hop = -1;
        for (j = 0; j < group_count_local; j++)
        {
            CypherAstNode *gast = agg->group_keys[j].expr->ast_expr;
            CypherAstPropAccess *gpa;
            CypherAstIdent *gid;
            if (gast == NULL || gast->tag != CYP_AST_PROP_ACCESS)
                return NULL;
            gpa = (CypherAstPropAccess *) gast;
            if (gpa->expr == NULL || gpa->expr->tag != CYP_AST_IDENT)
                return NULL;
            gid = (CypherAstIdent *) gpa->expr;
            if (gvar == NULL)
                gvar = gid->name;
            else if (strcmp(gvar, gid->name) != 0)
                return NULL;  /* group keys must come from one variable */
            group_prop[j] = pstrdup(gpa->prop_name);
        }
        /* Map gvar to a chain hop. */
        /* cppcheck-suppress nullPointer ;
         * the function returns at its start when there is no group key, so the
         * loop above set gvar from the first one. */
        if (strcmp(gvar, scan->variable) == 0)
            return NULL;  /* group on the literal hub — uninteresting */
        for (i = 0; i < chain_len; i++)
        {
            if (chain[i]->dst_var && strcmp(chain[i]->dst_var, gvar) == 0)
            {
                hop = chain_len - i;
                break;
            }
        }
        if (hop < 0)
            return NULL;
        group_hop_idx = hop;
    }

    /* Aggregate target: must be a chain dst_var STRICTLY AFTER group hop.
     * That is what permits counting distinct targets independently per
     * group. */
    {
        CypherAstNode *ast = agg->agg_items[0].expr->ast_expr;
        CypherAstFuncCall *fc = (CypherAstFuncCall *) ast;
        CypherAstIdent *aid = (CypherAstIdent *) fc->args.items[0];
        const char *vname = aid->name;
        int hop = -1;
        if (strcmp(vname, scan->variable) == 0)
            return NULL;
        for (i = 0; i < chain_len; i++)
        {
            if (chain[i]->dst_var && strcmp(chain[i]->dst_var, vname) == 0)
            {
                hop = chain_len - i;
                break;
            }
        }
        if (hop < 0 || hop <= group_hop_idx)
            return NULL;
        agg_target_hop = hop;
    }

    /* Stage 1: walk hops 1..group_hop_idx, deduplicating at each step,
     * to arrive at the set of group_node ids. */
    HASHCTL hctl;
    HTAB *current_set;
    HTAB *next_set;
    int64 *current_arr;
    int    current_count;

    memset(&hctl, 0, sizeof(hctl));
    hctl.keysize = sizeof(int64);
    hctl.entrysize = sizeof(int64);
    hctl.hcxt = CurrentMemoryContext;

    current_arr = palloc(sizeof(int64));
    current_arr[0] = start_node_id;
    current_count = 1;
    current_set = NULL;

    for (i = 0; i < group_hop_idx; i++)
    {
        int next_size = 0;
        next_set = hash_create("gai_hub_hop", 64, &hctl,
                               HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        if (!gai_hub_walk_hop(current_arr, current_count,
                              hop_type_ids[i], hop_dir_want[i],
                              next_set, &next_size))
        {
            /* frontier cap exceeded: decline */
            agg_hash_drop(next_set);
            if (current_set) agg_hash_drop(current_set);
            pfree(current_arr);
            return NULL;
        }
        if (current_set) agg_hash_drop(current_set);
        pfree(current_arr);
        current_arr = gai_hub_materialize_set(next_set, &current_count);
        current_set = next_set;
    }

    /* current_arr now holds distinct group_node IDs. */
    int n_groups = current_count;
    GaiHubGroupEntry *groups = palloc(n_groups * sizeof(GaiHubGroupEntry));

    /* Stage 2: for each group_node, walk hops group_hop_idx+1..agg_target_hop
     * counting distinct nodes that survive at agg_target_hop. */
    for (j = 0; j < n_groups; j++)
    {
        int64 gnid = current_arr[j];
        int64 *frontier = palloc(sizeof(int64));
        int    fc_count = 1;
        HTAB  *fset = NULL;

        frontier[0] = gnid;

        CHECK_FOR_INTERRUPTS();

        for (i = group_hop_idx; i < agg_target_hop; i++)
        {
            int next_size = 0;
            HTAB *ns = hash_create("gai_hub_hop2", 64, &hctl,
                                   HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            if (!gai_hub_walk_hop(frontier, fc_count,
                                  hop_type_ids[i], hop_dir_want[i],
                                  ns, &next_size))
            {
                agg_hash_drop(ns);
                if (fset) agg_hash_drop(fset);
                pfree(frontier);
                /* Per-group cap exceeded — bail. */
                pfree(current_arr);
                if (current_set) agg_hash_drop(current_set);
                pfree(groups);
                return NULL;
            }
            if (fset) agg_hash_drop(fset);
            pfree(frontier);
            frontier = gai_hub_materialize_set(ns, &fc_count);
            fset = ns;
        }

        groups[j].node_id = gnid;
        groups[j].count = fc_count;

        if (fset) agg_hash_drop(fset);
        pfree(frontier);
    }

    pfree(current_arr);
    if (current_set) agg_hash_drop(current_set);

    /* A walked node the pending edge ops touch was read from
     * its base run: the counts above are not the answer.  Decline
     * before anything is built. */
    if (agg_touched_hit)
    {
        pfree(groups);
        return NULL;
    }

    /* Look up group key properties for each group_node via one bounded SQL. */
    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    total_cols = agg->group_count + agg->agg_count;
    if (ctx->vars->count > total_cols)
        total_cols = ctx->vars->count;

    if (n_groups == 0)
    {
        pfree(groups);
        graph_store_record_gai_hub_hit();
        return rs;
    }

    {
        StringInfoData sql;
        int idx;
        int ret;
        HTAB *node_to_row;
        HASHCTL nctl;
        typedef struct { int64 nid; int row_idx; } NodeRowEntry;

        initStringInfo(&sql);
        appendStringInfoString(&sql, "SELECT node_id");
        for (j = 0; j < agg->group_count; j++)
        {
            /* X._id is the node id; X.id is the PROPERTY like any other
             * (null when the node has none, as the general executor
             * reads it). */
            if (strcmp(group_prop[j], PDB_KEY_SYS_ID) == 0)
                appendStringInfoString(&sql, ", node_id::text");
            else
            {
                char *q = quote_literal_cstr(group_prop[j]);
                appendStringInfo(&sql, ", properties->>%s", q);
                pfree(q);
            }
        }
        appendStringInfoString(&sql, " FROM pdb_nodes WHERE true");
        cypher_scope_clause_declined(&sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
        appendStringInfoString(&sql, " AND node_id IN (");
        for (idx = 0; idx < n_groups; idx++)
        {
            if (idx > 0) appendStringInfoChar(&sql, ',');
            appendStringInfo(&sql, "%ld", (long) groups[idx].node_id);
        }
        appendStringInfoChar(&sql, ')');

        pdb_log_agg_sql("try_gai_hub_aggregate_pushdown", sql.data);
        ret = SPI_execute(sql.data, true, 0);
        pfree(sql.data);
        if (ret != SPI_OK_SELECT)
        {
            pfree(groups);
            return NULL;
        }

        memset(&nctl, 0, sizeof(nctl));
        nctl.keysize = sizeof(int64);
        nctl.entrysize = sizeof(NodeRowEntry);
        nctl.hcxt = CurrentMemoryContext;
        node_to_row = hash_create("gai_hub_n2r", n_groups, &nctl,
                                   HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        for (idx = 0; idx < (int) SPI_processed; idx++)
        {
            bool isnull;
            int64 nid = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[idx],
                SPI_tuptable->tupdesc, 1, &isnull));
            if (!isnull)
            {
                bool found;
                NodeRowEntry *e = hash_search(node_to_row, &nid, HASH_ENTER, &found);
                e->row_idx = idx;
            }
        }

        for (idx = 0; idx < n_groups; idx++)
        {
            CypherExecRow row;
            int64 gnid = groups[idx].node_id;
            bool nfound;
            NodeRowEntry *nre;
            int sql_row = -1;

            cypher_row_init(&row, total_cols);
            nre = hash_search(node_to_row, &gnid, HASH_FIND, &nfound);
            if (nfound) sql_row = nre->row_idx;

            for (j = 0; j < agg->group_count; j++)
            {
                Datum d;
                bool isnull = true;
                if (sql_row >= 0)
                    d = SPI_getbinval(SPI_tuptable->vals[sql_row],
                        SPI_tuptable->tupdesc, j + 2, &isnull);
                if (isnull)
                {
                    row.values[j] = cypher_make_jsonb_null();
                    row.nulls[j] = false;
                }
                else
                {
                    char *s = TextDatumGetCString(d);
                    char *endptr = NULL;
                    long long ll;
                    errno = 0;
                    ll = strtoll(s, &endptr, 10);
                    if (errno == 0 && endptr && *endptr == '\0' && endptr != s)
                        row.values[j] = cypher_make_jsonb_int((int64) ll);
                    else
                        row.values[j] = cypher_make_jsonb_string(s);
                    pfree(s);
                    row.nulls[j] = false;
                }
                if (agg->group_keys[j].alias)
                {
                    int vslot = cypher_var_table_lookup(ctx->vars,
                        agg->group_keys[j].alias);
                    if (vslot >= 0 && vslot < total_cols && vslot != j)
                    {
                        row.values[vslot] = row.values[j];
                        row.nulls[vslot] = false;
                    }
                }
            }
            row.values[agg->group_count] = cypher_make_jsonb_int(groups[idx].count);
            row.nulls[agg->group_count] = false;
            if (agg->agg_items[0].alias)
            {
                int vslot = cypher_var_table_lookup(ctx->vars,
                    agg->agg_items[0].alias);
                if (vslot >= 0 && vslot < total_cols && vslot != agg->group_count)
                {
                    row.values[vslot] = row.values[agg->group_count];
                    row.nulls[vslot] = false;
                }
            }
            cypher_rs_add_row(rs, &row);
        }
        agg_hash_drop(node_to_row);
    }

    pfree(groups);
    graph_store_record_gai_hub_hit();
    return rs;
}

/*
 * The implicit group's slot-0 layout writes aggregate j to slot j, or, when
 * its alias names a variable, to that variable's slot instead.  An alias
 * that rebinds a variable whose slot is a sibling's slot j lands both values
 * in one slot, and the later write wins: RETURN avg(x) AS c0, collect(x) AS x
 * after UNWIND ... AS x would answer the list for c0.  Such an aggregate takes
 * the partitioned layout, whose outputs sit past every variable slot.
 */
static bool
agg_legacy_slots_collide(CypherPlanAggregate *agg, CypherExecContext *ctx,
                         int slot_count)
{
    int    *slots;
    int     j, k;
    bool    collide = false;

    if (agg->agg_count < 2)
        return false;
    slots = palloc(agg->agg_count * sizeof(int));
    for (j = 0; j < agg->agg_count; j++)
    {
        slots[j] = agg->group_count + j;
        if (agg->agg_items[j].alias)
        {
            int vs = cypher_var_table_lookup(ctx->vars, agg->agg_items[j].alias);

            if (vs >= 0 && vs < slot_count)
                slots[j] = vs;
        }
        for (k = 0; k < j && !collide; k++)
            collide = (slots[k] == slots[j]);
    }
    pfree(slots);
    return collide;
}

CypherResultSet *
exec_aggregate(CypherPlanAggregate *agg, CypherExecContext *ctx)
{
    CypherResultSet *child_rs;
    CypherResultSet *rs;
    int i, j;
    int total_cols;
    bool *agg_is_distinct;
    bool *agg_is_count_star;
    /* where the group and DISTINCT tables keep their key bytes */
    MemoryContext agg_cxt = CurrentMemoryContext;

    /* A count over a standalone CALL is the procedure's
     * row count -- no rows built to count them. */
    {
        CypherResultSet *cc_rs = try_count_call_pushdown(agg, ctx);

        if (cc_rs != NULL)
            return cc_rs;
    }

    /* count(DISTINCT dst) over a level-served var-expand is the
     * frontier size -- no rows. */
    {
        CypherResultSet *fr_rs = try_count_frontier_pushdown(agg, ctx);

        if (fr_rs != NULL)
            return fr_rs;
    }

    /* A count grouped by the source of one typed hop is the
     * source's degree -- typed run lengths, not one row per edge. */
    {
        CypherPlanNode *dchild = agg->base.child;
        CypherPlanFilter *dfilter = NULL;

        if (dchild != NULL && dchild->tag == CYP_PLAN_FILTER)
        {
            dfilter = (CypherPlanFilter *) dchild;
            dchild = dfilter->base.child;
        }
        if (dchild != NULL && dchild->tag == CYP_PLAN_EXPAND)
        {
            CypherPlanExpand *dexp = (CypherPlanExpand *) dchild;
            CypherPlanNode *dgrand = dexp->base.child;
            CypherPlanScanNodes *dscan = NULL;
            CypherResultSet *deg_rs;

            if (dgrand != NULL && dgrand->tag == CYP_PLAN_SCAN_NODES)
                dscan = (CypherPlanScanNodes *) dgrand;
            deg_rs = try_count_degree_pushdown(agg, dexp, dscan, dfilter,
                                               ctx);
            if (deg_rs != NULL)
                return deg_rs;
        }
    }

    /* Two-hop pair counts — the neighbor-degree sum.  BEFORE the
     * SQL-join count tiers: they serve two-hop shapes by
     * enumeration-in-SQL, which explodes on a high-fanout neighbor --
     * the cost this tier removes -- and placed after them this tier
     * would never be reached. */
    {
        CypherResultSet *twohop_rs = try_twohop_pair_count(agg, ctx);

        if (twohop_rs != NULL)
            return twohop_rs;
    }

    /* Exact-window trail counts — the last hop of a *2..2 or
     * *3..3 count is a degree read over the one-hop-shorter trail
     * base, never an enumeration. */
    {
        CypherResultSet *trailw_rs = try_trail_window_count(agg, ctx);

        if (trailw_rs != NULL)
            return trailw_rs;
    }

    /* Predicated distinct frontier — count(DISTINCT dst)
     * under ALL(x IN r WHERE pred) walks qualifying edges instead of
     * enumerating and materializing every trail. */
    {
        CypherResultSet *pfr_rs = try_predicated_frontier(agg, ctx);

        if (pfr_rs != NULL)
            return pfr_rs;
    }

    /* Frontier co-tag grouping — the friends' tagged-posts count
     * inverted at the tag: walk the tag's posts, probe creators against
     * the frontier, group the survivors' tag runs in C. */
    {
        CypherResultSet *cotag_rs = try_frontier_cotag(agg, ctx);

        if (cotag_rs != NULL)
            return cotag_rs;
    }

    /* Grouped CASE sums over the distinct pairs of a two-hop
     * chain -- the pairs walked in C, the cases read from columns. */
    {
        CypherResultSet *pcs_rs = try_pair_case_sums(agg, ctx);

        if (pcs_rs != NULL)
            return pcs_rs;
    }

    /* Try COUNT match pushdown: rewrite
     * MATCH (n:Label)-[:TYPE]->(m) RETURN count(*) to a single SQL JOIN
     * avoiding grandchild materialization and IN-list construction */
    if (plexaridb_count_match_pushdown)
    {
        CypherResultSet *match_rs = try_count_match_pushdown(agg, ctx);
        if (match_rs != NULL)
            return match_rs;
    }

    /* Grouped COUNT pushdown on ScanNodes — one SQL GROUP BY
     * over the same label/filter arms, jsonb-exact group keys. */
    {
        CypherResultSet *gcount_rs = try_scan_grouped_pushdown(agg, ctx);
        if (gcount_rs != NULL)
            return gcount_rs;
    }

    /* Try COUNT pushdown on ScanNodes: rewrite
     * MATCH (n:Label) RETURN count(n) to SELECT COUNT(*) FROM pdb_nodes ...
     * avoiding full row materialization for count-only queries */
    {
        CypherResultSet *count_rs = try_count_scan_pushdown(agg, ctx);
        if (count_rs != NULL)
            return count_rs;
    }

    /* The friend-of-friend interest meet — friend set, frontier minus
     * that set, one interest multiset, per-candidate run probes. */
    {
        CypherResultSet *fof_rs = try_fof_meet_pushdown(agg, ctx);

        if (fof_rs != NULL)
            return fof_rs;
    }

    /* The fof anti-join count — the same frontier phase with
     * the meet cut off; the count is the surviving candidate set. */
    {
        CypherResultSet *fac_rs = try_fof_anti_count(agg, ctx);

        if (fac_rs != NULL)
            return fac_rs;
    }

    /* Grouped meet — the anchored two-hop shared-count shape
     * aggregates during the walk instead of materializing pairs. */
    {
        CypherResultSet *meet_rs = try_grouped_meet_pushdown(agg, ctx);

        if (meet_rs != NULL)
            return meet_rs;
    }

    /* Hub-aggregate fast path: per-hop deduplicating walk through CSR
     * for hub-rooted multi-hop count(DISTINCT) aggregates.  Avoids the
     * row explosion the general executor builds, one row per path. */
    {
        CypherResultSet *gai_rs = plexaridb_gai_hub_aggregate
            ? try_gai_hub_aggregate_pushdown(agg, ctx) : NULL;
        if (gai_rs != NULL)
            return gai_rs;
    }

    /* Try tree-aggregate pushdown: Aggregate → siblings-from-ROOT →
     * chain-producing-ROOT → ScanNodes (point source) → one big SQL
     * JOIN.  Narrow eligibility; falls through when the shape doesn't
     * match. */
    {
        CypherResultSet *tree_rs = plexaridb_aggregate_tree_pushdown
            ? try_aggregate_tree_pushdown(agg, ctx) : NULL;
        if (tree_rs != NULL)
            return tree_rs;
    }

    /* Try aggregate pushdown: COUNT on Expand → single SQL GROUP BY */
    if (plexaridb_aggregate_pushdown)
    {
        CypherResultSet *pushdown_rs = try_aggregate_pushdown(agg, ctx);
        if (pushdown_rs != NULL)
            return pushdown_rs;
    }

    /* count(DISTINCT dst) over a trail-emitted expansion: the emitter
     * counts destinations by ordinal and feeds a set; no row per path. */
    {
        CypherResultSet *cdd_rs = try_count_distinct_dst(agg, ctx);

        if (cdd_rs != NULL)
            return cdd_rs;
    }

    child_rs = cypher_exec_plan(agg->base.child, ctx);

    /* No child (standalone RETURN count(*)) → synthesize a single empty row */
    if (child_rs == NULL)
    {
        CypherExecRow empty;
        child_rs = palloc0(sizeof(CypherResultSet));
        cypher_rs_init(child_rs);
        cypher_row_init(&empty, ctx->vars->count > 0 ? ctx->vars->count : 1);
        cypher_rs_add_row(child_rs, &empty);
    }

    rs = palloc0(sizeof(CypherResultSet));
    cypher_rs_init(rs);
    total_cols = agg->group_count + agg->agg_count;

    /* Pre-compute DISTINCT and count(*) flags for each aggregate */
    agg_is_distinct = palloc0(agg->agg_count * sizeof(bool));
    agg_is_count_star = palloc0(agg->agg_count * sizeof(bool));
    for (j = 0; j < agg->agg_count; j++)
    {
        agg_is_count_star[j] = is_count_star(agg->agg_items[j].expr->ast_expr);
        {
            /* the aggregate call's DISTINCT, not a wrapper's */
            CypherAstFuncCall *call = agg->agg_items[j].expr->ast_expr
                ? find_nested_agg_func(agg->agg_items[j].expr->ast_expr) : NULL;

            agg_is_distinct[j] = call != NULL && call->distinct;
        }
    }

    /* No grouping keys = one group for all rows */
    if (agg->group_count == 0)
    {
        CypherExecRow out_row;
        int slot_count = total_cols;
        int base = 0;       /* where the outputs start: past the variables
                             * when an alias's slot is a sibling's */

        /* Ensure row has enough slots for var table (WITH alias propagation) */
        if (ctx->vars->count > slot_count)
            slot_count = ctx->vars->count;
        if (agg_legacy_slots_collide(agg, ctx, slot_count))
        {
            base = ctx->vars->count;
            slot_count = base + total_cols;
        }

        cypher_row_init(&out_row, slot_count);
        if (base > 0)
        {
            out_row.agg_output_base = base;
            out_row.agg_output_count = total_cols;
        }

        for (j = 0; j < agg->agg_count; j++)
        {
            int k;
            int target_slot = base + agg->group_count + j;
            CypherAstNode *item_ast = agg->agg_items[j].expr->ast_expr;
            Datum finalized;

            /* Check for expressions with multiple nested aggregates.
             * CASE needs override path for any aggregates (even 1) so
             * WHEN conditions evaluate correctly.  Non-CASE expressions
             * (e.g., sum(a) + sum(b)) need it when there are 2+ aggs. */
            if (item_ast)
            {
                CypherAstFuncCall *all_aggs[16];
                int naggs = 0;
                cypher_find_aggregates(item_ast, all_aggs, &naggs, 16);

                /* Use override path whenever the projected expression
                 * isn't a bare aggregate FUNC_CALL — wrapping arithmetic
                 * (count(a) + 3), unary (-sum(x)), property access on
                 * agg result, non-aggregate function wrapping an
                 * aggregate (size(collect(x))), etc. all need the
                 * post-finalize evaluation of the outer expression.
                 * Bare aggregate FUNC_CALL goes to the "standard" path. */
                bool is_bare_agg =
                    (item_ast->tag == CYP_AST_FUNC_CALL &&
                     exec_is_agg_func_name(
                         ((CypherAstFuncCall *) item_ast)->func_name));

                if ((item_ast->tag == CYP_AST_CASE && naggs > 0) ||
                    naggs > 1 ||
                    (naggs == 1 && !is_bare_agg))
                {
                    CypherAggState *states = palloc(naggs * sizeof(CypherAggState));
                    int a;

                    for (a = 0; a < naggs; a++)
                    {
                        cypher_agg_init(&states[a],
                            get_agg_func_name((CypherAstNode *) all_aggs[a]));
                        if (child_rs->row_count > 0)
                            maybe_set_percentile(&states[a],
                                (CypherAstNode *) all_aggs[a],
                                &child_rs->rows[0], ctx);
                    }

                    /* Accumulate all rows into each aggregate state.
                     * Each DISTINCT nested aggregate keeps its own
                     * identity-keyed set, so size(collect(DISTINCT x))
                     * counts each value once. */
                    {
                        HTAB **dsets = palloc0(naggs * sizeof(HTAB *));
                        bool  *cstar = palloc0(naggs * sizeof(bool));

                        for (a = 0; a < naggs; a++)
                        {
                            cstar[a] = is_count_star((CypherAstNode *) all_aggs[a]);
                            if (all_aggs[a]->distinct && !cstar[a])
                            {
                                dsets[a] = agg_key_table_create("agg_dist_nested", 64,
                                                                sizeof(AggKey));
                            }
                        }
                        for (k = 0; k < child_rs->row_count; k++)
                        {
                            if ((k & 0x3FF) == 0)
                                CHECK_FOR_INTERRUPTS();
                            for (a = 0; a < naggs; a++)
                            {
                                Datum val;
                                bool is_null;

                                if (cstar[a])
                                {
                                    val = (Datum) 0;    /* count(*) only increments */
                                    is_null = false;
                                }
                                else
                                    agg_eval_input(all_aggs[a],
                                                   &child_rs->rows[k], ctx,
                                                   &val, &is_null);

                                if (dsets[a] != NULL && !is_null)
                                {
                                    if (distinct_seen(dsets[a], agg_cxt, val))
                                        continue;
                                }
                                cypher_agg_accumulate(&states[a], val, is_null);
                            }
                        }
                        for (a = 0; a < naggs; a++)
                            if (dsets[a] != NULL)
                                agg_hash_drop(dsets[a]);
                        pfree(dsets);
                        pfree(cstar);
                    }

                    /* Set up overrides for all nested aggregates */
                    ctx->agg_override_nodes =
                        palloc(naggs * sizeof(CypherAstNode *));
                    ctx->agg_override_results =
                        palloc(naggs * sizeof(Datum));
                    ctx->agg_override_count = naggs;

                    for (a = 0; a < naggs; a++)
                    {
                        ctx->agg_override_nodes[a] =
                            (CypherAstNode *) all_aggs[a];
                        ctx->agg_override_results[a] =
                            cypher_agg_finalize(&states[a]);
                    }

                    finalized = cypher_eval_expr(item_ast, &out_row, ctx);

                    ctx->agg_override_count = 0;
                    ctx->agg_override_nodes = NULL;
                    ctx->agg_override_results = NULL;
                    pfree(states);

                    goto place_ungrouped_result;
                }
            }

            /* Standard single-aggregate path */
            {
                CypherAggState state;
                HTAB *distinct_set = NULL;

                cypher_agg_init(&state,
                    get_agg_func_name(agg->agg_items[j].expr->ast_expr));
                if (child_rs->row_count > 0)
                    maybe_set_percentile(&state,
                        agg->agg_items[j].expr->ast_expr,
                        &child_rs->rows[0], ctx);

                if (agg_is_distinct[j] && !agg_is_count_star[j])
                {
                    distinct_set = agg_key_table_create("agg_dist", 64,
                                                        sizeof(AggKey));
                }

                for (k = 0; k < child_rs->row_count; k++)
                {
                    Datum val;
                    bool is_null;

                    /* Same memory-byte guard as the grouped loop: the
                     * DISTINCT set and accumulator state grow per row. */
                    if ((k & 0x3FF) == 0)
                    {
                        int  budget_mb = pdb_effective_memory_budget_mb();
                        Size mem_used = MemoryContextMemAllocated(
                            CurrentMemoryContext, true);
                        Size mem_limit = (Size) budget_mb * 1024UL * 1024UL;

                        if (mem_used > mem_limit)
                            ereport(ERROR,
                                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                     errmsg("aggregation memory usage (%zu MB) "
                                            "exceeds the memory budget (%d MB) "
                                            "at input row %d",
                                            mem_used / (1024 * 1024),
                                            budget_mb, k),
                                     PDB_ERRDETAIL(PDB_ERR_LIMIT_MEMORY),
                                     errhint("Reduce the aggregated cardinality "
                                             "with WITH/LIMIT. The budget is "
                                             "plexaridb.max_memory_mb, or "
                                             "auto-detected when 0.")));
                    }

                    /* count(*) only increments: no per-row datum (a
                     * Numeric plus a JSONB per row) is built for an
                     * accumulator that never reads it. */
                    if (agg_is_count_star[j])
                    {
                        val = (Datum) 0;
                        is_null = false;
                    }
                    else
                        eval_agg_value(agg, j, &child_rs->rows[k], ctx,
                                       &val, &is_null);

                    if (distinct_set && !is_null)
                    {
                        if (distinct_seen(distinct_set, agg_cxt, val))
                            continue;
                    }

                    cypher_agg_accumulate(&state, val, is_null);
                }

                if (distinct_set)
                    agg_hash_drop(distinct_set);

                finalized = cypher_agg_finalize(&state);
            }

place_ungrouped_result:
            /* Write to sequential slot first. */
            out_row.values[target_slot] = finalized;
            out_row.nulls[target_slot] = false;
        }

        /* Dual-write phase: AFTER all sequential writes are done, so
         * a later item's seq write can't clobber a prior item's var
         * write.  Snapshot seq-slot values into a buffer first so
         * dual-writes can't interfere with each other.  Renderer
         * (row_to_jsonb agg path) reads from var slot when alias
         * has one (read_slot lookup). */
        {
            Datum *snap_vals = palloc(agg->agg_count * sizeof(Datum));
            bool  *snap_nulls = palloc(agg->agg_count * sizeof(bool));
            for (j = 0; j < agg->agg_count; j++)
            {
                int seq_slot = base + agg->group_count + j;
                snap_vals[j] = out_row.values[seq_slot];
                snap_nulls[j] = out_row.nulls[seq_slot];
            }
            for (j = 0; j < agg->agg_count; j++)
            {
                int seq_slot = base + agg->group_count + j;
                if (!agg->agg_items[j].alias)
                    continue;
                int var_slot = cypher_var_table_lookup(ctx->vars,
                                                       agg->agg_items[j].alias);
                if (var_slot >= 0 && var_slot < slot_count &&
                    var_slot != seq_slot)
                {
                    out_row.values[var_slot] = snap_vals[j];
                    out_row.nulls[var_slot] = snap_nulls[j];
                }
            }
            pfree(snap_vals);
            pfree(snap_nulls);
        }

        cypher_rs_add_row(rs, &out_row);
        return rs;
    }

    /* Hash-based grouping: O(n) single-pass aggregation */
    {
        HTAB *group_hash;
        AggGroupData *groups;
        int group_count = 0;
        int group_cap = 64;

        /* Pre-compute CASE-multi-agg info: for each agg_item, how many
         * nested aggregates and their offset in the states array. */
        typedef struct {
            CypherAstFuncCall **funcs;
            int count;
            int state_offset;
        } CaseAggInfo;

        CaseAggInfo *case_info = palloc0(agg->agg_count * sizeof(CaseAggInfo));
        int total_states = 0;

        for (j = 0; j < agg->agg_count; j++)
        {
            CypherAstNode *ast = agg->agg_items[j].expr->ast_expr;
            case_info[j].state_offset = total_states;

            if (ast)
            {
                CypherAstFuncCall *all[16];
                int n = 0;
                cypher_find_aggregates(ast, all, &n, 16);
                if (n > 1)
                {
                    case_info[j].funcs =
                        palloc(n * sizeof(CypherAstFuncCall *));
                    /* cppcheck-suppress pointerSize ;
                     * funcs is an array of pointers, so each element is a
                     * pointer's size. */
                    memcpy(case_info[j].funcs, all,
                           n * sizeof(CypherAstFuncCall *));
                    case_info[j].count = n;
                    total_states += n;
                    continue;
                }
            }
            case_info[j].count = 1;
            case_info[j].funcs = NULL;
            total_states += 1;
        }

        groups = palloc(group_cap * sizeof(AggGroupData));

        group_hash = agg_key_table_create("agg_groups",
                                          child_rs->row_count > 64 ? 64 : child_rs->row_count,
                                          sizeof(AggGroupHashEntry));

        /* Single pass: hash each row's group key, accumulate */
        for (i = 0; i < child_rs->row_count; i++)
        {
            StringInfoData key_str;
            AggGroupHashEntry *entry;
            AggGroupData *grp;
            bool found;

            if (i % 1000 == 0)
                CHECK_FOR_INTERRUPTS();

            /* Memory-byte guard: the group hash, DISTINCT sets, and
             * per-row key buffers accumulate against the same budget the
             * materialization guards enforce -- without this check a
             * grouped aggregate over a huge child result set is the one
             * accumulation loop nothing bounds before the OOM killer. */
            if ((i & 0x3FF) == 0)
            {
                int  budget_mb = pdb_effective_memory_budget_mb();
                Size mem_used = MemoryContextMemAllocated(CurrentMemoryContext, true);
                Size mem_limit = (Size) budget_mb * 1024UL * 1024UL;

                if (mem_used > mem_limit)
                    ereport(ERROR,
                            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                             errmsg("aggregation memory usage (%zu MB) exceeds "
                                    "the memory budget (%d MB) at input row %d",
                                    mem_used / (1024 * 1024), budget_mb, i),
                             PDB_ERRDETAIL(PDB_ERR_LIMIT_MEMORY),
                             errhint("Reduce the aggregated cardinality with "
                                     "WITH/LIMIT. The budget is "
                                     "plexaridb.max_memory_mb, or auto-detected "
                                     "when 0.")));
            }

            /* Build serialized group key -- the canonical form lives in
             * agg_group_key_append, shared with the degree tier: value
             * identity, never display text. */
            initStringInfo(&key_str);
            for (j = 0; j < agg->group_count; j++)
            {
                Datum gv = cypher_eval_expr(
                    agg->group_keys[j].expr->ast_expr,
                    &child_rs->rows[i], ctx);

                agg_group_key_append(&key_str, gv);
                appendStringInfoChar(&key_str, '\x01');
            }

            /* Hash lookup — find or create group (the whole key) */
            entry = agg_key_enter(group_hash, agg_cxt, key_str.data,
                                  key_str.len, &found);
            pfree(key_str.data);

            if (!found)
            {
                /* New group */
                if (group_count >= group_cap)
                {
                    if (group_cap > INT_MAX / 2)
                        ereport(ERROR,
                                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                 errmsg("aggregation has too many groups")));
                    group_cap *= 2;
                    groups = repalloc(groups, group_cap * sizeof(AggGroupData));
                }

                entry->group_idx = group_count;
                grp = &groups[group_count++];

                grp->states = palloc(total_states * sizeof(CypherAggState));
                grp->group_vals = palloc(agg->group_count * sizeof(Datum));
                grp->distinct_sets = palloc0(agg->agg_count * sizeof(HTAB *));
                grp->nested_dsets = palloc0(total_states * sizeof(HTAB *));

                for (j = 0; j < agg->agg_count; j++)
                {
                    if (case_info[j].count > 1)
                    {
                        int a;
                        for (a = 0; a < case_info[j].count; a++)
                        {
                            /* DISTINCT per nested aggregate. */
                            if (case_info[j].funcs[a]->distinct &&
                                !is_count_star((CypherAstNode *) case_info[j].funcs[a]))
                            {
                                grp->nested_dsets[case_info[j].state_offset + a] =
                                    agg_key_table_create("agg_dist_nested_grp", 64,
                                                         sizeof(AggKey));
                            }
                            cypher_agg_init(
                                &grp->states[case_info[j].state_offset + a],
                                get_agg_func_name(
                                    (CypherAstNode *) case_info[j].funcs[a]));
                            maybe_set_percentile(
                                &grp->states[case_info[j].state_offset + a],
                                (CypherAstNode *) case_info[j].funcs[a],
                                &child_rs->rows[i], ctx);
                        }
                    }
                    else
                    {
                        cypher_agg_init(
                            &grp->states[case_info[j].state_offset],
                            get_agg_func_name(
                                agg->agg_items[j].expr->ast_expr));
                        maybe_set_percentile(
                            &grp->states[case_info[j].state_offset],
                            agg->agg_items[j].expr->ast_expr,
                            &child_rs->rows[i], ctx);
                    }

                    if (agg_is_distinct[j] && !agg_is_count_star[j])
                    {
                        grp->distinct_sets[j] = agg_key_table_create(
                            "grp_dist", 32, sizeof(AggKey));
                    }
                }

                /* Save group key values */
                for (j = 0; j < agg->group_count; j++)
                {
                    grp->group_vals[j] = cypher_eval_expr(
                        agg->group_keys[j].expr->ast_expr,
                        &child_rs->rows[i], ctx);
                }

                /* Save representative child row for CASE condition eval */
                grp->first_row = cypher_row_copy(&child_rs->rows[i]);
            }
            else
            {
                grp = &groups[entry->group_idx];
            }

            /* Accumulate all aggregates for this row */
            for (j = 0; j < agg->agg_count; j++)
            {
                if (case_info[j].count > 1)
                {
                    /* Multi-agg CASE: accumulate each nested aggregate */
                    int a;
                    for (a = 0; a < case_info[j].count; a++)
                    {
                        Datum val;
                        bool is_null;

                        if (is_count_star(
                                (CypherAstNode *) case_info[j].funcs[a]))
                        {
                            val = (Datum) 0;    /* count(*) only increments */
                            is_null = false;
                        }
                        else
                            agg_eval_input(case_info[j].funcs[a],
                                           &child_rs->rows[i], ctx,
                                           &val, &is_null);

                        if (grp->nested_dsets[case_info[j].state_offset + a] != NULL &&
                            !is_null)
                        {
                            if (distinct_seen(grp->nested_dsets[case_info[j].state_offset + a],
                                              agg_cxt, val))
                                continue;
                        }
                        cypher_agg_accumulate(
                            &grp->states[case_info[j].state_offset + a],
                            val, is_null);
                    }
                }
                else
                {
                    /* Standard single-aggregate path */
                    Datum val;
                    bool is_null;

                    if (agg_is_count_star[j])
                    {
                        val = (Datum) 0;    /* count(*) only increments */
                        is_null = false;
                    }
                    else
                        eval_agg_value(agg, j, &child_rs->rows[i], ctx,
                                       &val, &is_null);

                    if (grp->distinct_sets[j] && !is_null)
                    {
                        if (distinct_seen(grp->distinct_sets[j], agg_cxt, val))
                            continue;
                    }

                    cypher_agg_accumulate(
                        &grp->states[case_info[j].state_offset],
                        val, is_null);
                }
            }
        }

        /* Emit results from all groups.
         *
         * Slot layout: [var_table values] | [output values]
         *   Slots [0, var_count) hold variable values keyed by var-table
         *     position.  IDENT eval reads here.
         *   Slots [var_count, var_count + total_cols) hold the aggregate's
         *     positional outputs.  row_to_jsonb reads here (offset by
         *     row->agg_output_base, which the renderer detects).
         * Each output gets dual-written: to its var-table slot if its
         * alias is in scope (so downstream Filter/Sort sees the value),
         * AND to its output slot (so the renderer emits it in the right
         * column position).  The two ranges don't overlap, so no
         * collision between group_keys' var_slots and agg_items' seq slots. */
        {
            int var_count = ctx->vars->count;
            int slot_count = var_count + total_cols;

            for (i = 0; i < group_count; i++)
            {
                CypherExecRow out_row;
                AggGroupData *grp = &groups[i];

                cypher_row_init(&out_row, slot_count);
                out_row.agg_output_base = var_count;
                out_row.agg_output_count = total_cols;

                for (j = 0; j < agg->group_count; j++)
                {
                    int seq_slot = var_count + j;
                    out_row.values[seq_slot] = grp->group_vals[j];
                    out_row.nulls[seq_slot] = false;

                    if (agg->group_keys[j].alias)
                    {
                        int var_slot = cypher_var_table_lookup(ctx->vars,
                                                               agg->group_keys[j].alias);
                        if (var_slot >= 0 && var_slot < var_count)
                        {
                            out_row.values[var_slot] = grp->group_vals[j];
                            out_row.nulls[var_slot] = false;
                        }
                    }
                }

                for (j = 0; j < agg->agg_count; j++)
                {
                    int seq_slot = var_count + agg->group_count + j;
                    Datum finalized;
                    int alias_var_slot = -1;

                    if (agg->agg_items[j].alias)
                    {
                        int var_slot = cypher_var_table_lookup(ctx->vars,
                                                               agg->agg_items[j].alias);
                        if (var_slot >= 0 && var_slot < var_count)
                            alias_var_slot = var_slot;
                    }

                    if (case_info[j].count > 1)
                    {
                        /* Multi-agg CASE: finalize all, set overrides.
                         * Use first_row (original child row) for CASE
                         * condition evaluation so pre-aggregation variables
                         * like i.category resolve correctly. */
                        int a;
                        ctx->agg_override_nodes =
                            palloc(case_info[j].count *
                                   sizeof(CypherAstNode *));
                        ctx->agg_override_results =
                            palloc(case_info[j].count * sizeof(Datum));
                        ctx->agg_override_count = case_info[j].count;

                        for (a = 0; a < case_info[j].count; a++)
                        {
                            ctx->agg_override_nodes[a] =
                                (CypherAstNode *) case_info[j].funcs[a];
                            ctx->agg_override_results[a] =
                                cypher_agg_finalize(
                                    &grp->states[
                                        case_info[j].state_offset + a]);
                        }

                        finalized = cypher_eval_expr(
                            agg->agg_items[j].expr->ast_expr,
                            &grp->first_row, ctx);

                        ctx->agg_override_count = 0;
                        ctx->agg_override_nodes = NULL;
                        ctx->agg_override_results = NULL;
                    }
                    else
                    {
                        CypherAstNode *item_ast =
                            agg->agg_items[j].expr->ast_expr;
                        finalized = cypher_agg_finalize(
                            &grp->states[case_info[j].state_offset]);

                        /* Apply outer expression for non-bare aggs:
                         * count(a) + 3, sum(x)/2, etc. (openCypher TCK
                         * Return6, scenario 2).
                         * CASE always goes through this path; other shapes
                         * only when an inner aggregate exists.  Also fires
                         * when item_ast is a non-aggregate FUNC_CALL wrapping
                         * an aggregate (head(collect(x)), size(collect(x))). */
                        {
                            bool is_outer_func_wrap = false;
                            if (item_ast &&
                                item_ast->tag == CYP_AST_FUNC_CALL)
                            {
                                CypherAstFuncCall *outer_fc =
                                    (CypherAstFuncCall *) item_ast;
                                is_outer_func_wrap =
                                    !exec_is_agg_func_name(outer_fc->func_name)
                                    && find_nested_agg_func(item_ast) != NULL;
                            }
                        if (item_ast &&
                            (item_ast->tag == CYP_AST_CASE ||
                             is_outer_func_wrap ||
                             (item_ast->tag != CYP_AST_FUNC_CALL &&
                              find_nested_agg_func(item_ast) != NULL)))
                        {
                            CypherAstFuncCall *nested =
                                find_nested_agg_func(item_ast);
                            if (nested)
                            {
                                ctx->agg_override_node =
                                    (CypherAstNode *) nested;
                                ctx->agg_override_result = finalized;
                                finalized = cypher_eval_expr(
                                    item_ast, &grp->first_row, ctx);
                                ctx->agg_override_node = NULL;
                            }
                        }
                        }
                    }

                    /* Output slot (in the upper range — what the renderer reads) */
                    out_row.values[seq_slot] = finalized;
                    out_row.nulls[seq_slot] = false;

                    /* Var-table slot (for downstream IDENT lookup), if alias has one */
                    if (alias_var_slot >= 0)
                    {
                        out_row.values[alias_var_slot] = finalized;
                        out_row.nulls[alias_var_slot] = false;
                    }

                    if (grp->distinct_sets[j])
                        agg_hash_drop(grp->distinct_sets[j]);
                    if (grp->nested_dsets != NULL && case_info[j].count > 1)
                    {
                        int a;

                        for (a = 0; a < case_info[j].count; a++)
                            if (grp->nested_dsets[case_info[j].state_offset + a])
                                agg_hash_drop(grp->nested_dsets[case_info[j].state_offset + a]);
                    }
                }

                cypher_rs_add_row(rs, &out_row);
            }
        }

        agg_hash_drop(group_hash);
        pfree(case_info);
    }

    return rs;
}
