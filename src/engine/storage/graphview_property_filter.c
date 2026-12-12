/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * graphview_property_filter.c — Property-filter GraphView.
 *
 * Filters another view's nodes and edges by a JSONB predicate language.
 * See graphview.h for the predicate grammar.
 *
 * Architecture:
 *   - On construction, parse the JSONB config into an in-memory predicate
 *     AST (PdbPredicate tree) allocated in CurrentMemoryContext.
 *   - For node filtering: SPI-scan pdb_nodes (restricted to the current
 *     graph and scope by pdb_scope_join), evaluate the node predicate per row,
 *     collect matching node_ids into a sorted int64 allowlist. Then
 *     intersect with the base view's get_all_nodes() to honor base scope
 *     (e.g., projection subset).
 *   - For edge filtering: walk base->get_neighbors() at lookup time.  An
 *     edge predicate other than a single edge type reads the source node's
 *     rows from pdb_edges in both directions once, keeps the nodes at the
 *     other end of each edge that passes, and caches that list per source.  Compound predicates
 *     short-circuit.
 *
 * Allowlist representation: sorted int64 array + binary-search membership
 * test. Tradeoff vs bitmap: lower memory for sparse subsets, slightly
 * slower per-check (O(log n) vs O(1)). Sparse is the common case for
 * label filters; dense (no filter) is handled by passing through
 * unchanged.
 */
#include "postgres.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "executor/spi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "utils/jsonb.h"
#include "utils/lsyscache.h"
#include "utils/array.h"
#include "catalog/pg_type.h"
#include "lib/stringinfo.h"

#include <string.h>
#include <stdlib.h>
#include <limits.h>

#include "plexaridb.h"
#include "graphview.h"

/* ============================================================================
 * Predicate AST
 * ============================================================================ */

typedef enum PdbPredicateKind
{
    PDB_PRED_TRUE,            /* matches anything (used for empty config) */
    PDB_PRED_LABEL,           /* node has label */
    PDB_PRED_EDGE_TYPE,       /* edge has type */
    PDB_PRED_PROP,            /* property OP value */
    PDB_PRED_AND,
    PDB_PRED_OR,
    PDB_PRED_NOT
} PdbPredicateKind;

typedef enum PdbPropOp
{
    PDB_OP_EQ,
    PDB_OP_NEQ,
    PDB_OP_LT,
    PDB_OP_LE,
    PDB_OP_GT,
    PDB_OP_GE,
    PDB_OP_IN
} PdbPropOp;

typedef enum PdbValKind
{
    PDB_VAL_STRING,
    PDB_VAL_NUMBER,
    PDB_VAL_BOOL,
    PDB_VAL_NULL,
    PDB_VAL_ARRAY      /* only for IN; element types match elem_kind */
} PdbValKind;

typedef struct PdbValue
{
    PdbValKind  kind;
    /* Scalar */
    char       *s;         /* PDB_VAL_STRING (palloc'd) */
    double      num;       /* PDB_VAL_NUMBER */
    bool        b;         /* PDB_VAL_BOOL */
    /* Array (PDB_VAL_ARRAY): heterogeneous values list */
    int         n_elems;
    struct PdbValue *elems;
} PdbValue;

typedef struct PdbPredicate
{
    PdbPredicateKind kind;
    /* LABEL / EDGE_TYPE: name in s */
    char            *s;
    /* PROP: */
    char            *prop;     /* property name */
    PdbPropOp        op;
    PdbValue         val;
    /* AND / OR: children list */
    int              n_children;
    struct PdbPredicate **children;
    /* NOT: single child in children[0] */
} PdbPredicate;

/* ============================================================================
 * JSONB → PdbPredicate parser
 * ============================================================================ */

static PdbPredicate *parse_predicate(JsonbContainer *root);

/* Walk a JsonbContainer (object) and return the JsonbValue for a top-level key.
 * Returns true if found. The JsonbValue's storage is owned by the container. */
static bool
jsonb_object_get(JsonbContainer *root, const char *key, JsonbValue *out)
{
    JsonbValue keyv;
    JsonbValue *r;
    keyv.type = jbvString;
    keyv.val.string.val = (char *) key;
    keyv.val.string.len = strlen(key);
    r = findJsonbValueFromContainer(root, JB_FOBJECT, &keyv);
    if (r == NULL) return false;
    *out = *r;
    pfree(r);
    return true;
}

static bool
jsonb_value_to_pdb(const JsonbValue *jv, PdbValue *out)
{
    memset(out, 0, sizeof(*out));
    switch (jv->type)
    {
        case jbvString:
            out->kind = PDB_VAL_STRING;
            out->s = pnstrdup(jv->val.string.val, jv->val.string.len);
            return true;
        case jbvNumeric:
        {
            char *str = DatumGetCString(
                DirectFunctionCall1(numeric_out,
                    NumericGetDatum(jv->val.numeric)));
            out->kind = PDB_VAL_NUMBER;
            out->num = strtod(str, NULL);
            pfree(str);
            return true;
        }
        case jbvBool:
            out->kind = PDB_VAL_BOOL;
            out->b = jv->val.boolean;
            return true;
        case jbvNull:
            out->kind = PDB_VAL_NULL;
            return true;
        case jbvBinary:
        {
            /* Array? */
            JsonbContainer *c = jv->val.binary.data;
            if (JsonContainerIsArray(c) && !JsonContainerIsScalar(c))
            {
                JsonbIterator *it = JsonbIteratorInit(c);
                JsonbValue v;
                JsonbIteratorToken tok;
                int cap = 4, n = 0;
                PdbValue *elems = palloc_extended(cap * sizeof(PdbValue), MCXT_ALLOC_HUGE);
                while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
                {
                    CHECK_FOR_INTERRUPTS();
                    if (tok != WJB_ELEM) continue;
                    if (n >= cap)
                    {
                        if (cap > INT_MAX / 2)
                            ereport(ERROR,
                                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                     errmsg("property filter value list too large")));
                        cap *= 2;
                        elems = repalloc_huge(elems, cap * sizeof(PdbValue));
                    }
                    if (!jsonb_value_to_pdb(&v, &elems[n]))
                    {
                        pfree(elems);
                        return false;
                    }
                    n++;
                }
                out->kind = PDB_VAL_ARRAY;
                out->elems = elems;
                out->n_elems = n;
                return true;
            }
            return false;
        }
        default:
            return false;
    }
}

static PdbPropOp
parse_op(const char *opstr)
{
    if (strcmp(opstr, "=")  == 0 || strcmp(opstr, "==") == 0) return PDB_OP_EQ;
    if (strcmp(opstr, "!=") == 0 || strcmp(opstr, "<>") == 0) return PDB_OP_NEQ;
    if (strcmp(opstr, "<")  == 0) return PDB_OP_LT;
    if (strcmp(opstr, "<=") == 0) return PDB_OP_LE;
    if (strcmp(opstr, ">")  == 0) return PDB_OP_GT;
    if (strcmp(opstr, ">=") == 0) return PDB_OP_GE;
    if (strcmp(opstr, "in") == 0) return PDB_OP_IN;
    elog(ERROR, "graphview filter: unknown op '%s' (allowed: = != < <= > >= in)",
         opstr);
    return PDB_OP_EQ;  /* unreachable */
}

/*
 * Parse the JsonbValue that's wrapping an inner predicate JSONB. Used for
 * compound predicates and for the NOT operand. Returns a freshly-built
 * PdbPredicate*.
 */
static PdbPredicate *
parse_predicate_from_jv(const JsonbValue *jv)
{
    if (jv->type != jbvBinary)
        elog(ERROR, "graphview filter: predicate must be an object");
    {
        JsonbContainer *c = jv->val.binary.data;
        if (JsonContainerIsArray(c) || JsonContainerIsScalar(c))
            elog(ERROR, "graphview filter: predicate must be an object");
        return parse_predicate(c);
    }
}

static PdbPredicate *
parse_predicate(JsonbContainer *root)
{
    PdbPredicate *p = (PdbPredicate *) palloc0(sizeof(PdbPredicate));
    JsonbValue v;

    /* Compound: and / or / not */
    if (jsonb_object_get(root, "and", &v) || jsonb_object_get(root, "or", &v))
    {
        bool is_and = jsonb_object_get(root, "and", &v);  /* re-fetch */
        if (!is_and)
            jsonb_object_get(root, "or", &v);

        if (v.type != jbvBinary || !JsonContainerIsArray(v.val.binary.data))
            elog(ERROR, "graphview filter: %s must be an array",
                 is_and ? "and" : "or");
        {
            JsonbContainer *arr = v.val.binary.data;
            JsonbIterator *it = JsonbIteratorInit(arr);
            JsonbValue ev;
            JsonbIteratorToken tok;
            int cap = 4, n = 0;
            PdbPredicate **kids = palloc_extended(cap * sizeof(PdbPredicate *), MCXT_ALLOC_HUGE);
            while ((tok = JsonbIteratorNext(&it, &ev, true)) != WJB_DONE)
            {
                CHECK_FOR_INTERRUPTS();
                if (tok != WJB_ELEM) continue;
                if (n >= cap)
                {
                    if (cap > INT_MAX / 2)
                        ereport(ERROR,
                                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                 errmsg("property filter predicate tree too deep")));
                    cap *= 2;
                    kids = repalloc_huge(kids, cap * sizeof(PdbPredicate *));
                }
                kids[n++] = parse_predicate_from_jv(&ev);
            }
            if (n == 0)
                elog(ERROR, "graphview filter: empty %s", is_and ? "and" : "or");
            p->kind       = is_and ? PDB_PRED_AND : PDB_PRED_OR;
            p->children   = kids;
            p->n_children = n;
            return p;
        }
    }

    if (jsonb_object_get(root, "not", &v))
    {
        p->kind       = PDB_PRED_NOT;
        p->children   = palloc(sizeof(PdbPredicate *));
        p->children[0] = parse_predicate_from_jv(&v);
        p->n_children = 1;
        return p;
    }

    /* Leaf: label / edge_type / property */
    if (jsonb_object_get(root, "label", &v))
    {
        if (v.type != jbvString)
            elog(ERROR, "graphview filter: label must be a string");
        p->kind = PDB_PRED_LABEL;
        p->s    = pnstrdup(v.val.string.val, v.val.string.len);
        return p;
    }

    if (jsonb_object_get(root, "edge_type", &v))
    {
        if (v.type != jbvString)
            elog(ERROR, "graphview filter: edge_type must be a string");
        p->kind = PDB_PRED_EDGE_TYPE;
        p->s    = pnstrdup(v.val.string.val, v.val.string.len);
        return p;
    }

    if (jsonb_object_get(root, "property", &v))
    {
        JsonbValue opv, valv;
        if (v.type != jbvString)
            elog(ERROR, "graphview filter: property must be a string");
        p->kind = PDB_PRED_PROP;
        p->prop = pnstrdup(v.val.string.val, v.val.string.len);

        if (!jsonb_object_get(root, "op", &opv) || opv.type != jbvString)
            elog(ERROR, "graphview filter: property predicate needs 'op'");
        {
            char *opstr = pnstrdup(opv.val.string.val, opv.val.string.len);
            p->op = parse_op(opstr);
            pfree(opstr);
        }

        if (!jsonb_object_get(root, "value", &valv))
            elog(ERROR, "graphview filter: property predicate needs 'value'");
        if (!jsonb_value_to_pdb(&valv, &p->val))
            elog(ERROR, "graphview filter: unsupported value type");

        if (p->op == PDB_OP_IN && p->val.kind != PDB_VAL_ARRAY)
            elog(ERROR, "graphview filter: 'in' requires an array value");
        if (p->op != PDB_OP_IN && p->val.kind == PDB_VAL_ARRAY)
            elog(ERROR, "graphview filter: array value only valid for 'in'");

        return p;
    }

    elog(ERROR, "graphview filter: predicate must contain one of "
                "and/or/not/label/edge_type/property");
    return NULL;  /* unreachable */
}

/* ============================================================================
 * Predicate evaluation
 *
 * Inputs to a leaf evaluation:
 *   - For PDB_PRED_LABEL: a labels-array (text[]) or a node_id (caller decides)
 *   - For PDB_PRED_PROP: a properties JSONB
 *   - For PDB_PRED_EDGE_TYPE: an edge_type string
 *
 * To keep the evaluator simple, the caller passes pre-fetched scalar values
 * via PdbEvalCtx. Properties JSONB is opaque; the evaluator looks up the
 * key itself.
 * ============================================================================ */

typedef struct PdbEvalCtx
{
    /* For node evaluation: */
    Jsonb         *node_props;    /* may be NULL */
    Datum          node_labels;   /* text[] datum */
    bool           has_labels;
    /* For edge evaluation: */
    const char    *edge_type;     /* may be NULL */
    Jsonb         *edge_props;    /* may be NULL */
} PdbEvalCtx;

static bool eval_predicate(const PdbPredicate *p, PdbEvalCtx *ctx);

/* Evaluate a value comparison: lhs (from JSONB) op rhs (from PdbValue).
 * Returns the bool result, or false if the types are incompatible. */
static bool
eval_scalar_cmp(const JsonbValue *lhs, PdbPropOp op, const PdbValue *rhs)
{
    /* Normalize lhs to (string, number, bool) — the kinds supported in rhs */
    if (lhs->type == jbvString && rhs->kind == PDB_VAL_STRING)
    {
        int cmp;
        size_t l_len = lhs->val.string.len;
        size_t r_len = strlen(rhs->s);
        size_t m = l_len < r_len ? l_len : r_len;
        cmp = memcmp(lhs->val.string.val, rhs->s, m);
        if (cmp == 0)
            cmp = (l_len == r_len) ? 0 : (l_len < r_len ? -1 : 1);
        switch (op) {
            case PDB_OP_EQ:  return cmp == 0;
            case PDB_OP_NEQ: return cmp != 0;
            case PDB_OP_LT:  return cmp < 0;
            case PDB_OP_LE:  return cmp <= 0;
            case PDB_OP_GT:  return cmp > 0;
            case PDB_OP_GE:  return cmp >= 0;
            default:         return false;
        }
    }
    if (lhs->type == jbvNumeric && rhs->kind == PDB_VAL_NUMBER)
    {
        char *str = DatumGetCString(
            DirectFunctionCall1(numeric_out,
                NumericGetDatum(lhs->val.numeric)));
        double l = strtod(str, NULL);
        pfree(str);
        switch (op) {
            case PDB_OP_EQ:  return l == rhs->num;
            case PDB_OP_NEQ: return l != rhs->num;
            case PDB_OP_LT:  return l <  rhs->num;
            case PDB_OP_LE:  return l <= rhs->num;
            case PDB_OP_GT:  return l >  rhs->num;
            case PDB_OP_GE:  return l >= rhs->num;
            default:         return false;
        }
    }
    if (lhs->type == jbvBool && rhs->kind == PDB_VAL_BOOL)
    {
        bool l = lhs->val.boolean;
        bool r = rhs->b;
        switch (op) {
            case PDB_OP_EQ:  return l == r;
            case PDB_OP_NEQ: return l != r;
            default:         return false;  /* < <= > >= ill-defined on bool */
        }
    }
    /* Type mismatch — predicate is false (no error; consistent with SQL NULL-safe semantics) */
    return false;
}

static bool
eval_prop_cmp(JsonbValue *lhs, PdbPropOp op, const PdbValue *rhs)
{
    if (op == PDB_OP_IN)
    {
        int i;
        for (i = 0; i < rhs->n_elems; i++)
            if (eval_scalar_cmp(lhs, PDB_OP_EQ, &rhs->elems[i]))
                return true;
        return false;
    }
    return eval_scalar_cmp(lhs, op, rhs);
}

/* Look up a top-level property in the JSONB document. Returns true if the
 * key was found; *out is the JsonbValue (caller does NOT pfree). */
static bool
jsonb_lookup_prop(Jsonb *j, const char *key, JsonbValue *out)
{
    JsonbValue keyv, *r;
    if (j == NULL) return false;
    keyv.type = jbvString;
    keyv.val.string.val = (char *) key;
    keyv.val.string.len = strlen(key);
    r = findJsonbValueFromContainer(&j->root, JB_FOBJECT, &keyv);
    if (r == NULL) return false;
    *out = *r;
    pfree(r);
    return true;
}

/* Does a text[] datum contain a given label? */
static bool
labels_contain(Datum labels_datum, bool has_labels, const char *target)
{
    ArrayType *arr;
    Datum     *vals;
    bool      *nulls;
    int        n, i;
    if (!has_labels) return false;
    arr = DatumGetArrayTypeP(labels_datum);
    deconstruct_array(arr, TEXTOID, -1, false, 'i', &vals, &nulls, &n);
    for (i = 0; i < n; i++)
    {
        char *s;
        if (nulls[i]) continue;
        s = TextDatumGetCString(vals[i]);
        if (strcmp(s, target) == 0)
        {
            pfree(s);
            return true;
        }
        pfree(s);
    }
    return false;
}

static bool
eval_predicate(const PdbPredicate *p, PdbEvalCtx *ctx)
{
    int i;
    switch (p->kind)
    {
        case PDB_PRED_TRUE:
            return true;
        case PDB_PRED_LABEL:
            return labels_contain(ctx->node_labels, ctx->has_labels, p->s);
        case PDB_PRED_EDGE_TYPE:
            return ctx->edge_type != NULL && strcmp(ctx->edge_type, p->s) == 0;
        case PDB_PRED_PROP:
        {
            JsonbValue lhs;
            Jsonb *src = ctx->node_props ? ctx->node_props : ctx->edge_props;
            if (!jsonb_lookup_prop(src, p->prop, &lhs))
            {
                /* Missing property: only != / NOT-IN match. */
                if (p->op == PDB_OP_NEQ) return true;
                return false;
            }
            return eval_prop_cmp(&lhs, p->op, &p->val);
        }
        case PDB_PRED_AND:
            for (i = 0; i < p->n_children; i++) {
                CHECK_FOR_INTERRUPTS();
                if (!eval_predicate(p->children[i], ctx))
                    return false;
            }
            return true;
        case PDB_PRED_OR:
            for (i = 0; i < p->n_children; i++) {
                CHECK_FOR_INTERRUPTS();
                if (eval_predicate(p->children[i], ctx))
                    return true;
            }
            return false;
        case PDB_PRED_NOT:
            return !eval_predicate(p->children[0], ctx);
    }
    return false;
}

/* ============================================================================
 * View state + vtable
 * ============================================================================ */

/* Per-source-node cache entry: list of survivors of the edge predicate.
 * One entry per source node seen during this view's lifetime. */
typedef struct EdgeCacheEntry
{
    int64   src;            /* hash key: source node_id */
    uint32  status;         /* HTAB internal */
    int64  *kept_dst;       /* palloc'd; NULL if zero matches */
    int32   kept_count;
} EdgeCacheEntry;

typedef struct PropertyFilterState
{
    GraphView      *base;          /* borrowed */
    PdbPredicate   *node_pred;     /* may be NULL = pass-through */
    PdbPredicate   *edge_pred;     /* may be NULL = pass-through */

    /* Eager node allowlist (sorted ascending). NULL when no node predicate. */
    int64          *allow_ids;
    int32           allow_count;

    /* Edge-row cache for non-trivial edge predicates. Keyed by source
     * node_id; value is the list of nodes at the other end of an edge
     * that satisfied the predicate. NULL until first miss. Lives in mcxt. */
    HTAB           *edge_cache;

    /* The context that constructed this view.  The edge cache and every
     * list it holds are allocated here, never in an SPI connection's
     * context, which SPI_finish deletes. */
    MemoryContext   mcxt;
} PropertyFilterState;

/* Binary-search membership in allow_ids. */
static bool
allow_contains(const PropertyFilterState *s, int64 node_id)
{
    int32 lo = 0, hi = s->allow_count - 1;
    while (lo <= hi)
    {
        int32 mid = (lo + hi) >> 1;
        int64 v = s->allow_ids[mid];
        if (v == node_id) return true;
        if (v < node_id)  lo = mid + 1;
        else              hi = mid - 1;
    }
    return false;
}

static int int64_cmp(const void *a, const void *b);

/* True if pred is exactly one EDGE_TYPE leaf.  That predicate is pushed down
 * via get_typed_neighbors; everything else (PROP, AND, OR, NOT, mixed) goes
 * through the SPI fetch path. */
static bool
edge_pred_is_pure_type(const PdbPredicate *p)
{
    return p != NULL && p->kind == PDB_PRED_EDGE_TYPE;
}

/* Per-source SPI fetch: pull the edges at `src` in either direction
 * (within the current graph's scope), evaluate the edge predicate, and
 * return the node at the other end of each surviving edge (palloc'd, count
 * in *out_count).  Both directions, because the base view's neighbors are
 * undirected: an outgoing-only read would drop every neighbor reached by
 * an incoming edge.  Caller frees. */
static int64 *
edge_fetch_and_filter(PropertyFilterState *s, int64 src, int32 *out_count)
{
    StringInfoData q;
    int            ret;
    int64         *kept;
    int32          kept_n = 0;
    int            gid;
    int            i;
    bool           connected_here = false;

    *out_count = 0;
    if (SPI_connect() == SPI_OK_CONNECT)
        connected_here = true;
    /* If already inside SPI (e.g., caller is itself an SPI function), reuse. */

    gid = get_current_graph_id();
    initStringInfo(&q);
    appendStringInfo(&q,
        "SELECT CASE WHEN e.from_node = " INT64_FORMAT
        " THEN e.to_node ELSE e.from_node END, e.edge_type, e.properties "
        "FROM pdb_edges e ", src);
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
    appendStringInfo(&q,
        "WHERE (e.from_node = " INT64_FORMAT " OR e.to_node = " INT64_FORMAT ")",
        src, src);

    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);
    if (ret != SPI_OK_SELECT)
    {
        if (connected_here) SPI_finish();
        return NULL;
    }

    if (SPI_processed == 0)
    {
        if (connected_here) SPI_finish();
        return NULL;
    }

    kept = (int64 *) MemoryContextAllocExtended(s->mcxt, SPI_processed * sizeof(int64), MCXT_ALLOC_HUGE);

    for (i = 0; i < (int) SPI_processed; i++)
    {
        HeapTuple   tup = SPI_tuptable->vals[i];
        TupleDesc   td  = SPI_tuptable->tupdesc;
        bool        isnull;
        int64       to_id;
        Datum       type_d;
        Datum       props_d;
        bool        type_isnull;
        bool        props_isnull;
        char       *etype = NULL;
        Jsonb      *eprops = NULL;
        PdbEvalCtx  ctx;
        CHECK_FOR_INTERRUPTS();

        to_id = DatumGetInt64(SPI_getbinval(tup, td, 1, &isnull));
        if (isnull) continue;

        type_d  = SPI_getbinval(tup, td, 2, &type_isnull);
        props_d = SPI_getbinval(tup, td, 3, &props_isnull);
        if (!type_isnull) etype  = TextDatumGetCString(type_d);
        if (!props_isnull) eprops = DatumGetJsonbP(props_d);

        memset(&ctx, 0, sizeof(ctx));
        ctx.edge_type  = etype;
        ctx.edge_props = eprops;

        if (eval_predicate(s->edge_pred, &ctx))
            kept[kept_n++] = to_id;

        if (etype) pfree(etype);
    }

    if (connected_here) SPI_finish();

    if (kept_n == 0)
    {
        pfree(kept);
        *out_count = 0;
        return NULL;
    }
    *out_count = kept_n;
    return kept;
}

/* Cached wrapper: returns an *owned copy* of the surviving destination
 * list for `src`. Caller frees the returned array. NULL means zero. */
static int64 *
edge_filter_get_dst(PropertyFilterState *s, int64 src, int32 *out_count)
{
    EdgeCacheEntry *entry;
    bool            found;
    int64          *result;

    *out_count = 0;

    if (s->edge_cache == NULL)
    {
        HASHCTL ctl;
        memset(&ctl, 0, sizeof(ctl));
        ctl.keysize   = sizeof(int64);
        ctl.entrysize = sizeof(EdgeCacheEntry);
        ctl.hcxt      = s->mcxt;
        s->edge_cache = hash_create("pdb_filter_edge_cache",
                                    1024, &ctl,
                                    HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    }

    entry = (EdgeCacheEntry *) hash_search(s->edge_cache, &src,
                                           HASH_ENTER, &found);
    if (!found)
    {
        entry->kept_dst   = edge_fetch_and_filter(s, src, &entry->kept_count);
    }

    if (entry->kept_count == 0 || entry->kept_dst == NULL)
        return NULL;

    /* Return a fresh copy — caller convention is to pfree() the result. */
    result = (int64 *) palloc_extended(entry->kept_count * sizeof(int64), MCXT_ALLOC_HUGE);
    memcpy(result, entry->kept_dst, entry->kept_count * sizeof(int64));
    *out_count = entry->kept_count;
    return result;
}

/* Intersection: keep entries of `nbrs` that appear in `allow_dst` (sorted). */
static int32
intersect_with_dst_set(int64 *nbrs, int32 nbr_count,
                       const int64 *allow_dst, int32 allow_n)
{
    int32 i, kept = 0;
    /* allow_dst is small unsorted; sort it once for binary search */
    int64 *sorted = (int64 *) palloc_extended(allow_n * sizeof(int64), MCXT_ALLOC_HUGE);
    memcpy(sorted, allow_dst, allow_n * sizeof(int64));
    qsort(sorted, allow_n, sizeof(int64), int64_cmp);

    for (i = 0; i < nbr_count; i++)
    {
        int32 lo = 0, hi = allow_n - 1;
        bool  hit = false;
        CHECK_FOR_INTERRUPTS();
        while (lo <= hi)
        {
            int32 mid = (lo + hi) >> 1;
            if (sorted[mid] == nbrs[i]) { hit = true; break; }
            if (sorted[mid] < nbrs[i]) lo = mid + 1; else hi = mid - 1;
        }
        if (hit) nbrs[kept++] = nbrs[i];
    }
    pfree(sorted);
    return kept;
}

static int32
filter_node_count(const GraphView *gv)
{
    PropertyFilterState *s = (PropertyFilterState *) gv->state;
    if (s->node_pred == NULL)
        return s->base->ops->node_count(s->base);
    return s->allow_count;
}

static int64 *
filter_get_all_nodes(const GraphView *gv, int32 *count)
{
    PropertyFilterState *s = (PropertyFilterState *) gv->state;
    int64 *result;
    if (s->node_pred == NULL)
        return s->base->ops->get_all_nodes(s->base, count);
    if (s->allow_count == 0)
    {
        *count = 0;
        return NULL;
    }
    result = (int64 *) palloc_extended(s->allow_count * sizeof(int64), MCXT_ALLOC_HUGE);
    memcpy(result, s->allow_ids, s->allow_count * sizeof(int64));
    *count = s->allow_count;
    return result;
}

/*
 * Get neighbors filtered by:
 *   1. Source node must be in allowlist (if node predicate exists)
 *   2. Target node must be in allowlist (if node predicate exists)
 *   3. Edge predicate must hold, when there is one.  A predicate that is a
 *      single edge type goes to the base view's
 *      get_typed_neighbors; any other reads the source's edges, both
 *      directions, through SPI once per source node and caches the nodes
 *      at the other end of the surviving ones.
 */
static int64 *
filter_get_neighbors(const GraphView *gv, int64 node_id, int32 *count)
{
    PropertyFilterState *s = (PropertyFilterState *) gv->state;
    int64 *base_nbrs;
    int32  base_count;
    int64 *result;
    int32  kept = 0;
    int32  i;

    /* Source allowlist check */
    if (s->node_pred != NULL && !allow_contains(s, node_id))
    {
        *count = 0;
        return NULL;
    }

    /* Edge_type pushdown when the edge predicate is exactly a single
     * EDGE_TYPE leaf — the base view can resolve it via type IDs. */
    if (edge_pred_is_pure_type(s->edge_pred))
    {
        int16 tid = s->base->ops->get_edge_type_id(s->base, s->edge_pred->s);
        if (tid < 0)
        {
            *count = 0;
            return NULL;
        }
        base_nbrs = s->base->ops->get_typed_neighbors(s->base, node_id,
                                                      &tid, 1, &base_count);
    }
    else
    {
        base_nbrs = s->base->ops->get_neighbors(s->base, node_id, &base_count);
    }

    *count = 0;
    if (base_nbrs == NULL || base_count == 0)
        return NULL;

    /* Non-trivial edge predicate: intersect with the cached, predicate-
     * filtered destination list for this source node. */
    if (s->edge_pred != NULL && !edge_pred_is_pure_type(s->edge_pred))
    {
        int32  allow_n = 0;
        int64 *allow   = edge_filter_get_dst(s, node_id, &allow_n);
        int32  filtered_count;
        if (allow == NULL || allow_n == 0)
        {
            pfree(base_nbrs);
            return NULL;
        }
        filtered_count = intersect_with_dst_set(base_nbrs, base_count,
                                                allow, allow_n);
        pfree(allow);
        if (filtered_count == 0)
        {
            pfree(base_nbrs);
            return NULL;
        }
        base_count = filtered_count;
        /* fall through with base_nbrs trimmed in-place */
    }

    /* Filter target nodes by allowlist */
    if (s->node_pred != NULL)
    {
        result = (int64 *) palloc_extended(base_count * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < base_count; i++)
        {
            CHECK_FOR_INTERRUPTS();
            if (allow_contains(s, base_nbrs[i]))
                result[kept++] = base_nbrs[i];
        }
        pfree(base_nbrs);
        if (kept == 0)
        {
            pfree(result);
            return NULL;
        }
        *count = kept;
        return result;
    }

    /* No node predicate — return base neighbors as-is. */
    *count = base_count;
    return base_nbrs;
}

static int64 *
filter_get_typed_neighbors(const GraphView *gv, int64 node_id,
                           const int16 *type_ids, int type_count,
                           int32 *count)
{
    /* Fall through to the base view's typed lookup for the type filter,
     * then apply this view's node allowlist on top. */
    PropertyFilterState *s = (PropertyFilterState *) gv->state;
    int64 *base_nbrs;
    int32  base_count;
    int64 *result;
    int32  kept = 0;
    int32  i;

    if (s->node_pred != NULL && !allow_contains(s, node_id))
    {
        *count = 0;
        return NULL;
    }

    base_nbrs = s->base->ops->get_typed_neighbors(s->base, node_id,
                                                   type_ids, type_count,
                                                   &base_count);
    *count = 0;
    if (base_nbrs == NULL || base_count == 0)
        return NULL;

    if (s->node_pred == NULL)
    {
        *count = base_count;
        return base_nbrs;
    }

    result = (int64 *) palloc_extended(base_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < base_count; i++) {
        CHECK_FOR_INTERRUPTS();
        if (allow_contains(s, base_nbrs[i]))
            result[kept++] = base_nbrs[i];
    }
    pfree(base_nbrs);
    if (kept == 0)
    {
        pfree(result);
        return NULL;
    }
    *count = kept;
    return result;
}

static int16
filter_get_edge_type_id(const GraphView *gv, const char *type_name)
{
    PropertyFilterState *s = (PropertyFilterState *) gv->state;
    return s->base->ops->get_edge_type_id(s->base, type_name);
}

static int64
filter_total_neighbors(const GraphView *gv)
{
    /* Approximation: the base view's count. The exact filtered count
     * would require walking every node's neighbor list — too expensive
     * for an O(1) accessor. Algorithms that need exact counts can sum
     * get_neighbors() over get_all_nodes(). */
    PropertyFilterState *s = (PropertyFilterState *) gv->state;
    return s->base->ops->total_neighbors(s->base);
}

static const char *
filter_name_op(const GraphView *gv)
{
    (void) gv;
    return "graphview:property_filter";
}

static void
filter_destroy(GraphView *gv)
{
    /* allow_ids and predicate trees are palloc'd in CurrentMemoryContext;
     * the surrounding context's reset will free them. The base view is
     * borrowed and not owned. Nothing to do. */
    (void) gv;
}

static const GraphViewOps filter_ops = {
    .node_count          = filter_node_count,
    .get_all_nodes       = filter_get_all_nodes,
    .get_neighbors       = filter_get_neighbors,
    .get_typed_neighbors = filter_get_typed_neighbors,
    .get_edge_type_id    = filter_get_edge_type_id,
    .total_neighbors     = filter_total_neighbors,
    .name                = filter_name_op,
    .destroy             = filter_destroy,
    /* No directed read: the filter applies its edge predicate to the base
     * view's undirected lists only. */
    .get_directed_neighbors = NULL,
};

/* ============================================================================
 * Allowlist construction (eager, at view creation)
 *
 * Strategy: SPI-scan pdb_nodes within the current graph's scope,
 * evaluate node predicate per row, collect matching node_ids. Intersect
 * with the base view's get_all_nodes() so projection-scope is honored.
 * ============================================================================ */

static int
int64_cmp(const void *a, const void *b)
{
    int64 ai = *(const int64 *) a;
    int64 bi = *(const int64 *) b;
    return (ai > bi) - (ai < bi);
}

static void
intersect_sorted(int64 *a, int32 a_count, int64 *b, int32 b_count,
                 int64 **out, int32 *out_count)
{
    int32 i = 0, j = 0, k = 0;
    int64 *r = palloc_extended((a_count < b_count ? a_count : b_count) * sizeof(int64) + 1, MCXT_ALLOC_HUGE);
    while (i < a_count && j < b_count)
    {
        if (a[i] == b[j]) { r[k++] = a[i]; i++; j++; }
        else if (a[i] < b[j]) i++;
        else j++;
    }
    *out = r;
    *out_count = k;
}

static void
build_allowlist(PropertyFilterState *s)
{
    StringInfoData q;
    int            ret;
    MemoryContext  caller_ctx = CurrentMemoryContext;
    int64         *spi_ids;
    int32          spi_count;
    int            gid;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "graphview filter: SPI_connect failed");

    gid = get_current_graph_id();
    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT n.node_id, n.node_labels, n.properties "
        "FROM pdb_nodes n ");
    pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);

    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);
    if (ret != SPI_OK_SELECT)
    {
        SPI_finish();
        elog(ERROR, "graphview filter: node scan failed");
    }

    spi_count = 0;
    spi_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, SPI_processed * sizeof(int64) + 1, MCXT_ALLOC_HUGE);

    {
        int i;
        for (i = 0; i < SPI_processed; i++)
        {
            HeapTuple  tup = SPI_tuptable->vals[i];
            TupleDesc  td  = SPI_tuptable->tupdesc;
            bool       isnull;
            int64      nid;
            Datum      labels_d;
            bool       has_labels;
            Datum      props_d;
            bool       has_props;
            Jsonb     *props = NULL;
            PdbEvalCtx ctx;
            CHECK_FOR_INTERRUPTS();

            nid = DatumGetInt64(SPI_getbinval(tup, td, 1, &isnull));
            if (isnull) continue;

            labels_d  = SPI_getbinval(tup, td, 2, &has_labels);
            has_labels = !has_labels;   /* SPI_getbinval sets *isnull=true if NULL */

            props_d = SPI_getbinval(tup, td, 3, &isnull);
            has_props = !isnull;
            if (has_props)
                props = DatumGetJsonbP(props_d);

            memset(&ctx, 0, sizeof(ctx));
            ctx.node_labels = labels_d;
            ctx.has_labels  = has_labels;
            ctx.node_props  = props;

            if (eval_predicate(s->node_pred, &ctx))
                spi_ids[spi_count++] = nid;
        }
    }

    SPI_finish();

    /* spi_ids is unsorted (depends on table order). Sort it for
     * binary-search membership and for intersection with base view. */
    if (spi_count > 1)
        qsort(spi_ids, spi_count, sizeof(int64), int64_cmp);

    /* Intersect with base view's node set so projection scope is honored. */
    {
        int64 *base_nodes;
        int32  base_count;
        base_nodes = s->base->ops->get_all_nodes(s->base, &base_count);
        if (base_nodes == NULL || base_count == 0)
        {
            s->allow_ids = NULL;
            s->allow_count = 0;
            return;
        }
        /* base_nodes is unspecified order — sort */
        if (base_count > 1)
            qsort(base_nodes, base_count, sizeof(int64), int64_cmp);

        intersect_sorted(spi_ids, spi_count,
                         base_nodes, base_count,
                         &s->allow_ids, &s->allow_count);
        pfree(base_nodes);
    }
}

/* ============================================================================
 * Constructor
 * ============================================================================ */

GraphView *
graphview_property_filter(GraphView *base, struct Jsonb *config)
{
    GraphView           *gv;
    PropertyFilterState *s;
    Jsonb               *cfg = (Jsonb *) config;
    JsonbValue           v;

    if (cfg != NULL)
    {
        int known = 0;

        /* The config is a map holding "node", "edge" or both.  Any other
         * value, or another key, would filter nothing and the view would
         * count the whole graph, so it is refused. */
        if (!JB_ROOT_IS_OBJECT(cfg))
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("graphview filter: the config must be a JSON object")));
        known += jsonb_object_get(&cfg->root, "node", &v) ? 1 : 0;
        known += jsonb_object_get(&cfg->root, "edge", &v) ? 1 : 0;
        if (JB_ROOT_COUNT(cfg) != known)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("graphview filter: the config holds only \"node\" and \"edge\"")));
    }

    if (base == NULL)
    {
        base = graphview_default();
        if (base == NULL)
            return NULL;   /* no store view serves this snapshot */
    }

    s = (PropertyFilterState *) palloc0(sizeof(PropertyFilterState));
    s->base = base;
    s->mcxt = CurrentMemoryContext;

    if (cfg != NULL)
    {
        if (jsonb_object_get(&cfg->root, "node", &v))
        {
            if (v.type != jbvBinary)
                elog(ERROR, "graphview filter: 'node' must be an object");
            s->node_pred = parse_predicate(v.val.binary.data);
        }
        if (jsonb_object_get(&cfg->root, "edge", &v))
        {
            if (v.type != jbvBinary)
                elog(ERROR, "graphview filter: 'edge' must be an object");
            s->edge_pred = parse_predicate(v.val.binary.data);
        }
    }

    if (s->node_pred != NULL)
        build_allowlist(s);

    gv = (GraphView *) palloc(sizeof(GraphView));
    gv->ops   = &filter_ops;
    gv->state = s;
    return gv;
}

/* ============================================================================
 * SQL test helpers
 * ============================================================================ */

PG_FUNCTION_INFO_V1(pdb_graphview_filter_node_count_pg);
Datum
pdb_graphview_filter_node_count_pg(PG_FUNCTION_ARGS)
{
    Jsonb     *config = PG_GETARG_JSONB_P(0);
    GraphView *gv;
    int32      n;

    /* Ensure the default-view CSR is loaded for this backend. The test
     * helper composes filter over default; production callers pass an
     * already-loaded base view. */
    (void) graph_store_ensure_loaded();

    gv = graphview_property_filter(NULL, (struct Jsonb *) config);
    if (gv == NULL)
        PG_RETURN_INT32(-1);
    n = gv->ops->node_count(gv);
    graphview_drop(gv);
    PG_RETURN_INT32(n);
}

PG_FUNCTION_INFO_V1(pdb_graphview_filter_neighbor_count_pg);
Datum
pdb_graphview_filter_neighbor_count_pg(PG_FUNCTION_ARGS)
{
    Jsonb     *config  = PG_GETARG_JSONB_P(0);
    int64      node_id = PG_GETARG_INT64(1);
    GraphView *gv;
    int64     *nbrs;
    int32      n;

    (void) graph_store_ensure_loaded();

    gv = graphview_property_filter(NULL, (struct Jsonb *) config);
    if (gv == NULL)
        PG_RETURN_INT32(-1);
    nbrs = gv->ops->get_neighbors(gv, node_id, &n);
    if (nbrs)
        pfree(nbrs);
    graphview_drop(gv);
    PG_RETURN_INT32(n);
}
