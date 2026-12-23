/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * graph_constraints.c -- the graph's declared constraints, checked on the
 * tables every writer goes through.
 *
 * A constraint is one row of pdb_declared_constraints: IS NOT NULL or IS :: T
 * on a node label or a relationship type, in a graph.  Enforcement is one
 * statement-level AFTER trigger function per table that holds a node's or
 * an edge's properties:
 *
 *   pdb_nodes           INSERT, UPDATE   every new row, against every
 *                                        constraint of every one of its
 *                                        labels
 *   pdb_edges_topology  INSERT, UPDATE   every new edge of a constrained
 *                                        type, its properties read from the
 *                                        payload by id (an edge's payload is
 *                                        written in the same statement, so
 *                                        the statement's AFTER triggers see
 *                                        it; an edge with no payload row has
 *                                        no properties)
 *   pdb_edge_payload    INSERT, UPDATE,  the edges whose properties moved,
 *                       DELETE           while their topology row exists
 *
 * So every writer is checked: each Cypher form (SET n.p, +=, = map, REMOVE,
 * a label added to an existing node, MERGE), a node's second label,
 * pdb_create_node, a SQL INSERT or UPDATE, REST -- each is a
 * write to these tables, and a statement's new rows are complete.  No
 * write form has to remember a call; scripts/check-constraint-enforcement.sh
 * keeps the checks here alone.  The bulk loaders write with triggers off and
 * call pdb_graph_constraints_check_row() over their input before writing.
 *
 * A uniqueness constraint or node key keeps its keys in pdb_node_unique_keys, whose
 * primary key is the uniqueness: pdb_nodes is served by the store and carries no
 * unique index.  The same trigger writes them, the store's property primitives,
 * which write no table, write them through pdb_graph_constraints_check_node_id, and
 * pdb_graph_constraints_build_keys makes them for a new constraint and after a load
 * that ran with triggers off.
 *
 * A constraint applies to a row of its graph: the row's graph_id equal to
 * the constraint's, or, for a default-graph constraint, a row in the
 * default graph (in_default).
 *
 * The constraints are cached per backend.  A statement trigger on the
 * catalog invalidates its relcache entry, which every backend sees at its
 * next command, and the relcache callback below drops the cache.  With no
 * constraint of the entity, a trigger returns before reading a row.
 */
#include "postgres.h"
#include "miscadmin.h"

#include "access/genam.h"
#include "access/htup_details.h"
#include "access/relscan.h"
#include "access/stratnum.h"
#include "access/table.h"
#include "access/tableam.h"
#include "access/transam.h"
#include "access/xact.h"
#include "catalog/pg_type.h"
#include "commands/trigger.h"
#include "common/sha2.h"
#include "executor/spi.h"
#include "executor/tuptable.h"
#include "fmgr.h"
#include "funcapi.h"
#include "lib/stringinfo.h"
#include "storage/lmgr.h"
#include "storage/procarray.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "utils/inval.h"
#include "utils/jsonb.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/numeric.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"
#include "utils/fmgroids.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"
#include "utils/tuplestore.h"

#include <math.h>

/* The SHA extensions, chosen at run time (gc_sha_ext). */
#if defined(__x86_64__) && (defined(__GNUC__) || defined(__clang__))
#include <cpuid.h>
#include <immintrin.h>
#define GC_SHA_EXT 1
#endif

#include "plexaridb.h"
#include "pdb_error_codes.h"   /* for pdb_error_never_swallowed() */
#include "graph_constraints.h"
#include "pdb_args.h"

typedef enum GcKind
{
    GC_NOT_NULL,
    GC_TYPE,
    GC_UNIQUE,
    GC_NODE_KEY                 /* unique, and every property required */
} GcKind;

#define GC_KEYED(c) ((c)->kind == GC_UNIQUE || (c)->kind == GC_NODE_KEY)

/* The rows of one statement a build or a trigger writes keys for, at a time. */
#define GC_KEY_BATCH 10000

typedef struct GcConstraint
{
    char   *name;
    int     graph_id;
    bool    is_edge;
    char   *label;          /* node label, or relationship type name */
    int     type_id;        /* relationship type's id; -1 when unregistered */
    GcKind  kind;
    int     nprops;
    char  **props;
    char   *type_name;      /* GC_TYPE: the declared type */
    uint64  def;            /* keyed: the definition's fingerprint, once def_set */
    bool    def_set;
    bool    in_store;       /* keyed: its keys live in the store (keys_in_store) */
} GcConstraint;

static MemoryContext gc_cxt = NULL;
static GcConstraint *gc_list = NULL;
static int  gc_n = 0;
static uint64 gc_generation = 0;  /* bumped at every load; a permit records it */
static bool gc_valid = false;
static bool gc_any_node = false;
static bool gc_any_edge = false;
static bool gc_any_keyed = false;
static bool gc_callback_registered = false;
static Oid  gc_catalog_oid = InvalidOid;
static Oid  gc_nodes_oid = InvalidOid;
/* Bumped at every invalidation of the catalog or the node table (whose
 * triggers a permit's proof reads): a permit names one. */
static uint64 gc_permit_epoch = 0;

static void
gc_relcache_callback(Datum arg, Oid relid)
{
    (void) arg;
    if (relid == InvalidOid || relid == gc_catalog_oid)
        gc_valid = false;
    if (relid == InvalidOid || relid == gc_catalog_oid || relid == gc_nodes_oid)
        gc_permit_epoch++;
}

/* The extension's schema, quoted, for SQL composed here. */
static const char *
gc_schema(void)
{
    Oid nsp = pdb_extension_namespace();

    if (!OidIsValid(nsp))
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_SCHEMA),
                 errmsg("the plexaridb extension's schema is not installed")));
    return quote_identifier(get_namespace_name(nsp));
}

/* Load the catalog into the backend cache.  Connects to SPI itself. */
static void
gc_load(void)
{
    MemoryContext old;
    StringInfoData sql;
    const char *nsp;
    SPIPlanPtr plan;
    int     ret;
    uint64  i;

    if (!gc_callback_registered)
    {
        CacheRegisterRelcacheCallback(gc_relcache_callback, (Datum) 0);
        gc_callback_registered = true;
    }
    if (gc_cxt == NULL)
        gc_cxt = AllocSetContextCreate(TopMemoryContext, "pdb graph constraints",
                                       ALLOCSET_SMALL_SIZES);
    else
        MemoryContextReset(gc_cxt);
    gc_list = NULL;
    gc_n = 0;
    gc_generation++;
    gc_any_node = gc_any_edge = gc_any_keyed = false;

    gc_catalog_oid = pdb_relid("pdb_declared_constraints");
    gc_nodes_oid = pdb_relid("pdb_nodes");
    if (!OidIsValid(gc_catalog_oid))
    {
        gc_valid = true;            /* no catalog: nothing declared */
        return;
    }

    nsp = gc_schema();
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT c.constraint_name, c.graph_id, c.entity = 'edge', c.label, "
        "       c.kind, c.properties, c.type_name, COALESCE(t.type_id, -1)::int, "
        "       c.keys_in_store "
        "  FROM %s.pdb_declared_constraints c "
        "  LEFT JOIN %s.pdb_edge_type_counts t "
        "    ON c.entity = 'edge' AND t.edge_type = c.label",
        nsp, nsp);

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "graph constraints: SPI_connect failed");
    /* The latest snapshot, not the statement's: a transaction that began before a
     * constraint was committed must still write its keys.  It held no lock on
     * pdb_nodes for CREATE CONSTRAINT to wait on. */
    plan = SPI_prepare(sql.data, 0, NULL);
    if (plan == NULL)
        elog(ERROR, "graph constraints: preparing the catalog read failed");
    ret = SPI_execute_snapshot(plan, NULL, NULL, GetLatestSnapshot(), InvalidSnapshot,
                               true, false, 0);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "graph constraints: reading the catalog failed: %d", ret);

    old = MemoryContextSwitchTo(gc_cxt);
    gc_list = SPI_processed > 0
        ? palloc_extended(sizeof(GcConstraint) * SPI_processed, MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO) : NULL;
    for (i = 0; i < SPI_processed; i++)
    {
        HeapTuple   tup = SPI_tuptable->vals[i];
        TupleDesc   td = SPI_tuptable->tupdesc;
        GcConstraint *c = &gc_list[gc_n];
        bool        isnull;
        Datum       d;
        char       *kind;
        ArrayType  *arr;
        Datum      *elems;
        bool       *enulls;
        int         nelem;
        int         k;
        CHECK_FOR_INTERRUPTS();

        c->name = pstrdup(SPI_getvalue(tup, td, 1));
        c->graph_id = DatumGetInt32(SPI_getbinval(tup, td, 2, &isnull));
        c->is_edge = DatumGetBool(SPI_getbinval(tup, td, 3, &isnull));
        c->label = pstrdup(SPI_getvalue(tup, td, 4));
        kind = SPI_getvalue(tup, td, 5);
        c->kind = strcmp(kind, "TYPE") == 0 ? GC_TYPE
            : strcmp(kind, "UNIQUE") == 0 ? GC_UNIQUE
            : strcmp(kind, "NODE_KEY") == 0 ? GC_NODE_KEY : GC_NOT_NULL;
        gc_any_keyed = gc_any_keyed || GC_KEYED(c);
        d = SPI_getbinval(tup, td, 6, &isnull);
        arr = DatumGetArrayTypeP(d);
        deconstruct_array(arr, TEXTOID, -1, false, TYPALIGN_INT,
                          &elems, &enulls, &nelem);
        c->props = palloc_extended(sizeof(char *) * Max(nelem, 1), MCXT_ALLOC_HUGE);
        c->nprops = 0;
        for (k = 0; k < nelem; k++)
            if (!enulls[k])
                c->props[c->nprops++] = TextDatumGetCString(elems[k]);
        c->type_name = SPI_getvalue(tup, td, 7);
        if (c->type_name != NULL)
            c->type_name = pstrdup(c->type_name);
        c->type_id = DatumGetInt32(SPI_getbinval(tup, td, 8, &isnull));
        d = SPI_getbinval(tup, td, 9, &isnull);
        c->in_store = GC_KEYED(c) && !c->is_edge && !isnull && DatumGetBool(d);
        if (c->is_edge)
            gc_any_edge = true;
        else
            gc_any_node = true;
        gc_n++;
    }
    MemoryContextSwitchTo(old);
    SPI_finish();
    pfree(sql.data);
    gc_valid = true;
}

static void
gc_ensure_loaded(void)
{
    if (!gc_valid)
        gc_load();
}

static bool
gc_applies(const GcConstraint *c, int graph_id, bool in_default)
{
    return c->graph_id == graph_id || (c->graph_id == 1 && in_default);
}

/* Whether the value is of the declared type, for IS :: T.  A type this
 * list does not know passes. */
static bool
gc_type_matches(const char *type_name, const JsonbValue *v)
{
    if (pg_strcasecmp(type_name, "INTEGER") == 0 ||
        pg_strcasecmp(type_name, "INT") == 0)
    {
        double  val;

        if (v->type != jbvNumeric)
            return false;
        val = DatumGetFloat8(DirectFunctionCall1(numeric_float8,
                                                 NumericGetDatum(v->val.numeric)));
        return val == floor(val) && !isinf(val) && !isnan(val);
    }
    if (pg_strcasecmp(type_name, "FLOAT") == 0 ||
        pg_strcasecmp(type_name, "DOUBLE") == 0)
        return v->type == jbvNumeric;
    if (pg_strcasecmp(type_name, "STRING") == 0)
        return v->type == jbvString;
    if (pg_strcasecmp(type_name, "BOOLEAN") == 0 ||
        pg_strcasecmp(type_name, "BOOL") == 0)
        return v->type == jbvBool;
    return true;
}

static JsonbValue *
gc_find(Jsonb *props, const char *key)
{
    JsonbValue k;

    if (props == NULL || !JsonContainerIsObject(&props->root))
        return NULL;
    k.type = jbvString;
    k.val.string.val = (char *) key;
    k.val.string.len = strlen(key);
    return findJsonbValueFromContainer(&props->root, JB_FOBJECT, &k);
}

/* One entity against one constraint; raises on a violation. */
static void
gc_check_one(const GcConstraint *c, Jsonb *props)
{
    int i;

    /* Its keys are checked where they are written. */
    if (c->kind == GC_UNIQUE)
        return;

    for (i = 0; i < c->nprops; i++)
    {
        JsonbValue *v = gc_find(props, c->props[i]);

        if (c->kind == GC_NOT_NULL || c->kind == GC_NODE_KEY)
        {
            if (v == NULL || v->type == jbvNull)
                ereport(ERROR,
                        (errcode(ERRCODE_CHECK_VIOLATION),
                         c->is_edge
                         ? errmsg("relationship of type :%s must have the property '%s'",
                                  c->label, c->props[i])
                         : errmsg("node with label :%s must have the property '%s'",
                                  c->label, c->props[i]),
                         errdetail("Constraint \"%s\" requires it (%s).", c->name,
                                   c->kind == GC_NODE_KEY ? "IS NODE KEY" : "IS NOT NULL")));
        }
        else if (v != NULL && v->type != jbvNull &&
                 !gc_type_matches(c->type_name, v))
            ereport(ERROR,
                    (errcode(ERRCODE_CHECK_VIOLATION),
                     errmsg("property '%s' on :%s must be %s",
                            c->props[i], c->label, c->type_name),
                     errdetail("Constraint \"%s\" declares its type.", c->name)));
    }
}

/* A node's properties against every constraint of one label. */
static void
gc_check_node_label(const char *label, Jsonb *props, int graph_id, bool in_default)
{
    int i;

    for (i = 0; i < gc_n; i++)
    {
        const GcConstraint *c = &gc_list[i];
        CHECK_FOR_INTERRUPTS();

        if (!c->is_edge && strcmp(c->label, label) == 0 &&
            gc_applies(c, graph_id, in_default))
            gc_check_one(c, props);
    }
}

/* An edge's properties against every constraint of its type. */
static void
gc_check_edge(int type_id, Jsonb *props, int graph_id, bool in_default)
{
    int i;

    for (i = 0; i < gc_n; i++)
    {
        const GcConstraint *c = &gc_list[i];
        CHECK_FOR_INTERRUPTS();

        if (c->is_edge && c->type_id == type_id && type_id >= 0 &&
            gc_applies(c, graph_id, in_default))
            gc_check_one(c, props);
    }
}

static bool
gc_edge_type_constrained(int type_id)
{
    int i;

    for (i = 0; i < gc_n; i++)
        if (gc_list[i].is_edge && gc_list[i].type_id == type_id)
            return true;
    return false;
}

static int
gc_attnum(TupleDesc td, const char *name)
{
    int i;

    for (i = 0; i < td->natts; i++)
    {
        Form_pg_attribute a = TupleDescAttr(td, i);

        if (!a->attisdropped && strcmp(NameStr(a->attname), name) == 0)
            return i + 1;
    }
    elog(ERROR, "graph constraints: column \"%s\" not found", name);
    return 0;                   /* keep the compiler quiet */
}

/*
 * The canonical text of a value: its kind, then its value, numbers by value, so 1
 * and 1.0 are one key and the string '1' is another, as Neo4j compares them.
 */
static void
gc_canon_scalar(StringInfo buf, const JsonbValue *v)
{
    switch (v->type)
    {
        case jbvNull:
            appendStringInfoString(buf, "z;");
            break;
        case jbvBool:
            appendStringInfoString(buf, v->val.boolean ? "b1;" : "b0;");
            break;
        case jbvNumeric:
        {
            /* The text without insignificant zeros: numeric_out of the
             * value at its least scale, in one call. */
            char   *str = numeric_normalize(v->val.numeric);

            appendStringInfoChar(buf, 'n');
            appendStringInfoString(buf, str);
            appendStringInfoChar(buf, ';');
            pfree(str);
            break;
        }
        case jbvString:
            appendStringInfo(buf, "s%d:", v->val.string.len);
            appendBinaryStringInfo(buf, v->val.string.val, v->val.string.len);
            break;
        default:
            elog(ERROR, "graph constraints: unexpected value kind %d in a key", (int) v->type);
    }
}

static void
gc_canon_value(StringInfo buf, const JsonbValue *v)
{
    JsonbIterator *it;
    JsonbValue  tok;
    JsonbIteratorToken r;

    if (v->type != jbvBinary)
    {
        gc_canon_scalar(buf, v);
        return;
    }
    it = JsonbIteratorInit(v->val.binary.data);
    while ((r = JsonbIteratorNext(&it, &tok, false)) != WJB_DONE)
    {
        switch (r)
        {
            case WJB_BEGIN_ARRAY:
                appendStringInfoChar(buf, '[');
                break;
            case WJB_END_ARRAY:
                appendStringInfoChar(buf, ']');
                break;
            case WJB_BEGIN_OBJECT:
                appendStringInfoChar(buf, '{');
                break;
            case WJB_END_OBJECT:
                appendStringInfoChar(buf, '}');
                break;
            case WJB_KEY:
            case WJB_VALUE:
            case WJB_ELEM:
                gc_canon_scalar(buf, &tok);
                break;
            default:
                break;
        }
    }
}

/*
 * SHA-256 (FIPS 180-4) computed here.  A key is a few dozen bytes, and the
 * library digest's per-call setup costs many times the hashing; the bytes are
 * the same as sha256()'s, which plexaridb_cypher_constraints checks over keys
 * of every length across the padding boundaries.  On an x86-64 CPU with the
 * SHA extensions a block is compressed by those instructions
 * (gc_sha256_block_ni); other CPUs use the portable block below.
 */
static const uint32 gc_sha256_k[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
};

#define GC_ROTR(x, n) (((x) >> (n)) | ((x) << (32 - (n))))

static void
gc_sha256_block(uint32 *h, const uint8 *p)
{
    uint32      w[64];
    uint32      a, b, c, d, e, f, g, hh;
    int         t;

    for (t = 0; t < 16; t++)
        w[t] = ((uint32) p[4 * t] << 24) | ((uint32) p[4 * t + 1] << 16) |
               ((uint32) p[4 * t + 2] << 8) | (uint32) p[4 * t + 3];
    for (t = 16; t < 64; t++)
    {
        uint32  s0 = GC_ROTR(w[t - 15], 7) ^ GC_ROTR(w[t - 15], 18) ^ (w[t - 15] >> 3);
        uint32  s1 = GC_ROTR(w[t - 2], 17) ^ GC_ROTR(w[t - 2], 19) ^ (w[t - 2] >> 10);

        w[t] = w[t - 16] + s0 + w[t - 7] + s1;
    }
    a = h[0]; b = h[1]; c = h[2]; d = h[3];
    e = h[4]; f = h[5]; g = h[6]; hh = h[7];
    for (t = 0; t < 64; t++)
    {
        uint32  S1 = GC_ROTR(e, 6) ^ GC_ROTR(e, 11) ^ GC_ROTR(e, 25);
        uint32  ch = (e & f) ^ (~e & g);
        uint32  t1 = hh + S1 + ch + gc_sha256_k[t] + w[t];
        uint32  S0 = GC_ROTR(a, 2) ^ GC_ROTR(a, 13) ^ GC_ROTR(a, 22);
        uint32  maj = (a & b) ^ (a & c) ^ (b & c);
        uint32  t2 = S0 + maj;

        hh = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + t2;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d;
    h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
}

#ifdef GC_SHA_EXT
/* SHA-256's compression of one 64-byte block with the SHA extensions. */
__attribute__((target("sha,sse4.1,ssse3")))
static void
gc_sha256_block_ni(uint32 *h, const uint8 *p)
{
    const __m128i mask = _mm_set_epi64x(0x0c0d0e0f08090a0bULL, 0x0405060700010203ULL);
    __m128i     s0, s1, tmp, msg, abef, cdgh;
    __m128i     w[4];
    int         i;

    tmp = _mm_loadu_si128((const __m128i *) &h[0]);
    s1 = _mm_loadu_si128((const __m128i *) &h[4]);
    tmp = _mm_shuffle_epi32(tmp, 0xB1);
    s1 = _mm_shuffle_epi32(s1, 0x1B);
    s0 = _mm_alignr_epi8(tmp, s1, 8);
    s1 = _mm_blend_epi16(s1, tmp, 0xF0);
    abef = s0;
    cdgh = s1;
    for (i = 0; i < 4; i++)
        w[i] = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i *) (p + 16 * i)), mask);
    for (i = 0; i < 16; i++)
    {
        __m128i     wi = w[i & 3];

        msg = _mm_add_epi32(wi, _mm_loadu_si128((const __m128i *) &gc_sha256_k[4 * i]));
        s1 = _mm_sha256rnds2_epu32(s1, s0, msg);
        if (i < 12)
            w[i & 3] = _mm_sha256msg2_epu32(
                _mm_add_epi32(_mm_sha256msg1_epu32(wi, w[(i + 1) & 3]),
                              _mm_alignr_epi8(w[(i + 3) & 3], w[(i + 2) & 3], 4)),
                w[(i + 3) & 3]);
        msg = _mm_shuffle_epi32(msg, 0x0E);
        s0 = _mm_sha256rnds2_epu32(s0, s1, msg);
    }
    s0 = _mm_add_epi32(s0, abef);
    s1 = _mm_add_epi32(s1, cdgh);
    tmp = _mm_shuffle_epi32(s0, 0x1B);
    s1 = _mm_shuffle_epi32(s1, 0xB1);
    s0 = _mm_blend_epi16(tmp, s1, 0xF0);
    s1 = _mm_alignr_epi8(s1, tmp, 8);
    _mm_storeu_si128((__m128i *) &h[0], s0);
    _mm_storeu_si128((__m128i *) &h[4], s1);
}

/* Whether this CPU has the SHA extensions (CPUID leaf 7 EBX bit 29) and the
 * SSSE3 and SSE4.1 shuffles the block uses, and the two blocks agree on a
 * few fixed inputs; asked once a backend, so the portable block runs on
 * every CPU too. */
static bool
gc_sha_ext(void)
{
    static int  have = -1;

    if (have < 0)
    {
        unsigned int a, b, c, d;

        have = __get_cpuid_count(7, 0, &a, &b, &c, &d) && (b & (1u << 29)) &&
            __get_cpuid(1, &a, &b, &c, &d) && (c & (1u << 9)) && (c & (1u << 19));
        if (have)
        {
            uint32      h1[8], h2[8];
            uint8       blk[64];
            int         t, i;

            for (t = 0; t < 4 && have; t++)
            {
                CHECK_FOR_INTERRUPTS();
                for (i = 0; i < 8; i++)
                    h1[i] = h2[i] = 0x9e3779b9u * (uint32) (t * 8 + i + 1);
                for (i = 0; i < 64; i++)
                    blk[i] = (uint8) (t * 64 + i * 37 + 11);
                gc_sha256_block(h1, blk);
                gc_sha256_block_ni(h2, blk);
                have = memcmp(h1, h2, sizeof(h1)) == 0;
            }
            if (!have)
                elog(WARNING, "graph constraints: the SHA extensions' digest differs from the portable one; using the portable one");
        }
    }
    return have == 1;
}
#endif

/* One block by the SHA extensions where the CPU has them; the same bytes. */
static inline void
gc_sha256_compress(uint32 *h, const uint8 *p)
{
#ifdef GC_SHA_EXT
    if (gc_sha_ext())
    {
        gc_sha256_block_ni(h, p);
        return;
    }
#endif
    gc_sha256_block(h, p);
}

/* The SHA-256 of len bytes at canon, into out. */
static void
gc_sha256(const char *canon, int len, uint8 *out)
{
    uint32      h[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
    const uint8 *p = (const uint8 *) canon;
    uint8       tail[128];
    uint64      bits = (uint64) len * 8;
    int         rest, ntail, i;

    for (rest = len; rest >= 64; rest -= 64, p += 64)
    {
        CHECK_FOR_INTERRUPTS();
        gc_sha256_compress(h, p);
    }
    /* The last bytes, the 0x80 marker, zeros, then the length in bits: one
     * block, or two when fewer than nine bytes are left after the data. */
    memcpy(tail, p, rest);
    tail[rest] = 0x80;
    ntail = rest + 9 <= 64 ? 64 : 128;
    memset(tail + rest + 1, 0, ntail - rest - 1);
    for (i = 0; i < 8; i++)
        tail[ntail - 1 - i] = (uint8) (bits >> (8 * i));
    gc_sha256_compress(h, tail);
    if (ntail == 128)
        gc_sha256_compress(h, tail + 64);
    for (i = 0; i < 8; i++)
    {
        out[4 * i] = (uint8) (h[i] >> 24);
        out[4 * i + 1] = (uint8) (h[i] >> 16);
        out[4 * i + 2] = (uint8) (h[i] >> 8);
        out[4 * i + 3] = (uint8) h[i];
    }
}

/* The SHA-256 of a key's canonical text, as the bytea pdb_node_unique_keys holds. */
static bytea *
gc_key_hash(const char *canon, int len)
{
    bytea      *key = (bytea *) palloc(VARHDRSZ + PG_SHA256_DIGEST_LENGTH);

    SET_VARSIZE(key, VARHDRSZ + PG_SHA256_DIGEST_LENGTH);
    gc_sha256(canon, len, (uint8 *) VARDATA(key));
    return key;
}

/*
 * The canonical text of a node's key under a keyed constraint, into canon;
 * false when a property is absent or null.  A uniqueness constraint does not
 * apply to such a node, and a node key constraint has already refused it in
 * its presence check.  gc_node_key() below hashes the text into the bytea
 * pdb_node_unique_keys holds.
 */
static bool
gc_node_canon(const GcConstraint *c, Jsonb *props, StringInfo canon)
{
    int         i;

    initStringInfo(canon);
    for (i = 0; i < c->nprops; i++)
    {
        JsonbValue *v = gc_find(props, c->props[i]);

        CHECK_FOR_INTERRUPTS();
        if (v == NULL || v->type == jbvNull)
        {
            pfree(canon->data);
            canon->data = NULL;
            return false;
        }
        gc_canon_value(canon, v);
        appendStringInfoChar(canon, '|');
    }
    return true;
}

static bytea *
gc_node_key(const GcConstraint *c, Jsonb *props)
{
    StringInfoData canon;
    bytea      *key;

    if (!gc_node_canon(c, props, &canon))
        return NULL;
    key = gc_key_hash(canon.data, canon.len);
    pfree(canon.data);
    return key;
}

/* The definition's fingerprint: the first eight bytes of the SHA-256 of its
 * kind, label and properties, each NUL-terminated. */
static uint64
gc_def_fingerprint(GcConstraint *c)
{
    StringInfoData d;
    bytea      *h;
    uint64      fp = 0;
    int         i;

    if (c->def_set)
        return c->def;
    initStringInfo(&d);
    appendStringInfo(&d, "%d", (int) c->kind);
    appendStringInfoChar(&d, '\0');
    appendBinaryStringInfo(&d, c->label, strlen(c->label) + 1);
    for (i = 0; i < c->nprops; i++)
        appendBinaryStringInfo(&d, c->props[i], strlen(c->props[i]) + 1);
    h = gc_key_hash(d.data, d.len);
    memcpy(&fp, VARDATA(h), sizeof(fp));
    pfree(h);
    pfree(d.data);
    c->def = fp;
    c->def_set = true;
    return fp;
}

/* The keyed node constraints, palloc'd in the caller's context; the names
 * and labels point into the backend's cache, valid until it is reloaded. */
int
pdb_graph_constraints_keyed_nodes(PdbKeyedNodeConstraint **out)
{
    int         i, n = 0;

    gc_ensure_loaded();
    *out = (PdbKeyedNodeConstraint *) palloc_extended(sizeof(PdbKeyedNodeConstraint) * Max(gc_n, 1),
                                                      MCXT_ALLOC_HUGE);
    for (i = 0; i < gc_n; i++)
    {
        GcConstraint *c = &gc_list[i];

        if (c->is_edge || !GC_KEYED(c))
            continue;
        (*out)[n].ci = i;
        (*out)[n].name = c->name;
        (*out)[n].label = c->label;
        (*out)[n].graph_id = c->graph_id;
        (*out)[n].def = gc_def_fingerprint(c);
        n++;
    }
    return n;
}

bool
pdb_graph_constraints_keyed_applies(int ci, int graph_id, bool in_default)
{
    return ci >= 0 && ci < gc_n && gc_applies(&gc_list[ci], graph_id, in_default);
}

/* A node's key digest under the constraint, into digest
 * (PDB_KEY_DIGEST_LEN bytes); false when a property is absent. */
bool
pdb_graph_constraints_node_key_digest(int ci, Jsonb *props, uint8 *digest)
{
    bytea      *key;

    if (ci < 0 || ci >= gc_n || props == NULL)
        return false;
    key = gc_node_key(&gc_list[ci], props);
    if (key == NULL)
        return false;
    memcpy(digest, VARDATA(key), PDB_KEY_DIGEST_LEN);
    pfree(key);
    return true;
}

#define GC_LABELS_MEMO_MAX 256

/* By node_labels alone, as MATCH reads a label: a node that lost its last one keeps
 * its node_type, and no longer has that label. */
static bool
gc_labels_hold(Datum labels_d, bool labels_null, const char *label)
{
    /* The last answer, by the array's bytes and the label: a statement's
     * rows mostly carry one label array, and each would deconstruct it. */
    static char memo_bytes[GC_LABELS_MEMO_MAX];
    static Size memo_len = 0;
    static char memo_label[NAMEDATALEN];
    static bool memo_valid = false;
    static bool memo_hit = false;
    struct varlena *raw;
    Size        rawlen;
    bool        memo_ok;
    Datum      *elems;
    bool       *enulls;
    int         nelem = 0;
    int         k;
    bool        hit = false;

    if (labels_null)
        return false;
    raw = (struct varlena *) DatumGetPointer(labels_d);
    memo_ok = !VARATT_IS_EXTENDED(raw) || VARATT_IS_SHORT(raw);
    rawlen = memo_ok ? VARSIZE_ANY_EXHDR(raw) : 0;
    memo_ok = memo_ok && rawlen <= GC_LABELS_MEMO_MAX && strlen(label) < NAMEDATALEN;
    if (memo_ok && memo_valid && memo_len == rawlen &&
        strcmp(memo_label, label) == 0 &&
        memcmp(memo_bytes, VARDATA_ANY(raw), rawlen) == 0)
        return memo_hit;
    deconstruct_array(DatumGetArrayTypeP(labels_d), TEXTOID, -1, false,
                      TYPALIGN_INT, &elems, &enulls, &nelem);
    for (k = 0; k < nelem && !hit; k++)
        hit = !enulls[k] && strcmp(TextDatumGetCString(elems[k]), label) == 0;
    if (memo_ok)
    {
        memcpy(memo_bytes, VARDATA_ANY(raw), rawlen);
        memo_len = rawlen;
        strlcpy(memo_label, label, NAMEDATALEN);
        memo_hit = hit;
        memo_valid = true;
    }
    return hit;
}

/*
 * The key writes' plans, prepared once for the backend and kept: every node
 * write under a keyed constraint runs them, and a plan made per call was most
 * of the trigger's time.  Generic plans -- their shape does not depend on the
 * arrays -- re-prepared when the extension's schema is another.  Each run reads
 * and writes under its own statement's snapshot and the caller's privileges.
 */
static SPIPlanPtr gc_plan_ins = NULL;       /* one constraint's new keys */
static SPIPlanPtr gc_plan_del = NULL;       /* one constraint's keys of nodes */
static SPIPlanPtr gc_plan_del_all = NULL;   /* every constraint's keys of nodes */
static SPIPlanPtr gc_plan_ins_plain = NULL; /* the keys of a large statement, no arbiter */
static SPIPlanPtr gc_plan_permit = NULL;    /* a constraint's row and its keys' triggers */
static Oid  gc_plans_nsp = InvalidOid;

/* The kept plan in *slot, prepared from sql when there is none. */
static SPIPlanPtr
gc_keys_plan(SPIPlanPtr *slot, const char *sql, int nargs, Oid *types)
{
    SPIPlanPtr  plan;

    if (*slot != NULL)
        return *slot;
    plan = SPI_prepare_cursor(sql, nargs, types, CURSOR_OPT_GENERIC_PLAN);
    if (plan == NULL || SPI_keepplan(plan) != 0)
        elog(ERROR, "graph constraints: preparing the key write failed: %s",
             SPI_result_code_string(SPI_result));
    *slot = plan;
    return plan;
}

/* Drop the kept plans when the extension's schema is not the one they name. */
static void
gc_keys_plans_check(void)
{
    Oid nsp = pdb_extension_namespace();

    if (nsp == gc_plans_nsp)
        return;
    if (gc_plan_ins != NULL)
        SPI_freeplan(gc_plan_ins);
    if (gc_plan_ins_plain != NULL)
        SPI_freeplan(gc_plan_ins_plain);
    if (gc_plan_del != NULL)
        SPI_freeplan(gc_plan_del);
    if (gc_plan_del_all != NULL)
        SPI_freeplan(gc_plan_del_all);
    if (gc_plan_permit != NULL)
        SPI_freeplan(gc_plan_permit);
    gc_plan_ins = gc_plan_ins_plain = gc_plan_del = gc_plan_del_all = NULL;
    gc_plan_permit = NULL;
    gc_plans_nsp = nsp;
}

/* Removes one constraint's keys of these nodes; every constraint's if c is NULL. */
static void
gc_keys_delete(const GcConstraint *c, const int64 *ids, int n)
{
    Datum      *elems = (Datum *) palloc_extended(sizeof(Datum) * Max(n, 1), MCXT_ALLOC_HUGE);
    ArrayType  *arr;
    StringInfoData sql;
    Oid         types[3] = {INT8ARRAYOID, INT4OID, TEXTOID};
    Datum       args[3];
    int         i, ret;

    for (i = 0; i < n; i++)
        elems[i] = Int64GetDatum(ids[i]);
    arr = construct_array(elems, n, INT8OID, sizeof(int64), FLOAT8PASSBYVAL, TYPALIGN_DOUBLE);
    args[0] = PointerGetDatum(arr);

    gc_keys_plans_check();
    if ((c != NULL ? gc_plan_del : gc_plan_del_all) == NULL)
    {
        initStringInfo(&sql);
        appendStringInfo(&sql, "DELETE FROM %s.pdb_node_unique_keys WHERE node_id = ANY ($1)",
                         gc_schema());
        if (c != NULL)
            appendStringInfoString(&sql, " AND graph_id = $2 AND constraint_name = $3");
        (void) gc_keys_plan(c != NULL ? &gc_plan_del : &gc_plan_del_all, sql.data,
                            c != NULL ? 3 : 1, types);
        pfree(sql.data);
    }
    if (c != NULL)
    {
        args[1] = Int32GetDatum(c->graph_id);
        args[2] = CStringGetTextDatum(c->name);
    }
    ret = SPI_execute_plan(c != NULL ? gc_plan_del : gc_plan_del_all, args, NULL, false, 0);
    if (ret != SPI_OK_DELETE)
        elog(ERROR, "graph constraints: removing keys failed: %d", ret);
    pfree(arr);
    pfree(elems);
}

/* The refusal of a key some node already holds.  It names no node: the holder
 * may be one this role cannot read. */
static void
gc_keys_refuse(const GcConstraint *c)
{
    ereport(ERROR,
            (errcode(ERRCODE_UNIQUE_VIOLATION),
             errmsg("a node with label :%s already has this value of %s", c->label,
                    c->nprops == 1 ? c->props[0] : "these properties"),
             errdetail("Constraint \"%s\" requires it to be unique.", c->name)));
}

/*
 * From this many keys a statement writes them with a plain INSERT in a
 * subtransaction of its own: ON CONFLICT's speculative insertion costs a
 * row about as much again as the insert, and one subtransaction a statement
 * costs less than that past a few dozen rows.  Below it, the statement uses
 * ON CONFLICT DO NOTHING, which needs no subtransaction.
 */
#define GC_KEYS_PLAIN_MIN 64

/*
 * Writes one constraint's keys.  Either form waits on an open transaction that
 * holds a key, as the unique index does.  ON CONFLICT DO NOTHING: a key it did
 * not write is a duplicate.  The plain INSERT: the index refuses a duplicate,
 * and the subtransaction around it lets that refusal be this one; any other
 * error goes on as raised.
 */
static void
gc_keys_insert(const GcConstraint *c, const int64 *ids, bytea **keys, int n)
{
    Datum      *id_elems, *key_elems;
    ArrayType  *id_arr, *key_arr;
    StringInfoData sql;
    Oid         types[4] = {INT4OID, TEXTOID, BYTEAARRAYOID, INT8ARRAYOID};
    Datum       args[4];
    int         i, ret;

    if (n == 0)
        return;
    id_elems = (Datum *) palloc_extended(sizeof(Datum) * n, MCXT_ALLOC_HUGE);
    key_elems = (Datum *) palloc_extended(sizeof(Datum) * n, MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
    {
        id_elems[i] = Int64GetDatum(ids[i]);
        key_elems[i] = PointerGetDatum(keys[i]);
    }
    id_arr = construct_array(id_elems, n, INT8OID, sizeof(int64), FLOAT8PASSBYVAL, TYPALIGN_DOUBLE);
    key_arr = construct_array(key_elems, n, BYTEAOID, -1, false, TYPALIGN_INT);
    args[0] = Int32GetDatum(c->graph_id);
    args[1] = CStringGetTextDatum(c->name);
    args[2] = PointerGetDatum(key_arr);
    args[3] = PointerGetDatum(id_arr);

    gc_keys_plans_check();
    if (n >= GC_KEYS_PLAIN_MIN)
    {
        MemoryContext oldcxt = CurrentMemoryContext;
        ResourceOwner oldowner = CurrentResourceOwner;
        bool        dup = false;

        if (gc_plan_ins_plain == NULL)
        {
            initStringInfo(&sql);
            appendStringInfo(&sql,
                "INSERT INTO %s.pdb_node_unique_keys (graph_id, constraint_name, key_hash, node_id) "
                "SELECT $1, $2, k, i FROM unnest($3, $4) AS u (k, i)",
                gc_schema());
            (void) gc_keys_plan(&gc_plan_ins_plain, sql.data, 4, types);
            pfree(sql.data);
        }
        BeginInternalSubTransaction(NULL);
        MemoryContextSwitchTo(oldcxt);
        PG_TRY();
        {
            ret = SPI_execute_plan(gc_plan_ins_plain, args, NULL, false, 0);
            ReleaseCurrentSubTransaction();
            MemoryContextSwitchTo(oldcxt);
            CurrentResourceOwner = oldowner;
        }
        PG_CATCH();
        {
            ErrorData  *ed;

            MemoryContextSwitchTo(oldcxt);
            ed = CopyErrorData();
            FlushErrorState();
            RollbackAndReleaseCurrentSubTransaction();
            MemoryContextSwitchTo(oldcxt);
            CurrentResourceOwner = oldowner;
            if (pdb_error_never_swallowed(ed->sqlerrcode))
                ReThrowError(ed);
            /* The key's own index only: ON CONFLICT on it absorbed no other
             * refusal (the node's index, pdb_node_unique_keys_node_id_...). */
            if (ed->sqlerrcode != ERRCODE_UNIQUE_VIOLATION ||
                ed->constraint_name == NULL ||
                strcmp(ed->constraint_name, "pdb_node_unique_keys_pkey") != 0)
                ReThrowError(ed);
            FreeErrorData(ed);
            dup = true;
            ret = SPI_OK_INSERT;
        }
        PG_END_TRY();
        if (dup)
            gc_keys_refuse(c);
        if (ret != SPI_OK_INSERT || SPI_processed < (uint64) n)
            elog(ERROR, "graph constraints: writing keys failed: %d", ret);
    }
    else
    {
        if (gc_plan_ins == NULL)
        {
            initStringInfo(&sql);
            appendStringInfo(&sql,
                "INSERT INTO %s.pdb_node_unique_keys (graph_id, constraint_name, key_hash, node_id) "
                "SELECT $1, $2, k, i FROM unnest($3, $4) AS u (k, i) "
                "ON CONFLICT (graph_id, constraint_name, key_hash) DO NOTHING",
                gc_schema());
            (void) gc_keys_plan(&gc_plan_ins, sql.data, 4, types);
            pfree(sql.data);
        }
        ret = SPI_execute_plan(gc_plan_ins, args, NULL, false, 0);
        if (ret != SPI_OK_INSERT)
            elog(ERROR, "graph constraints: writing keys failed: %d", ret);
        if (SPI_processed < (uint64) n)
            gc_keys_refuse(c);
    }
    pfree(id_arr);
    pfree(key_arr);
    pfree(id_elems);
    pfree(key_elems);
}

/* One node row's key under c, as its canonical text unhashed; false when the
 * constraint does not apply to it. */
static bool
gc_row_canon(const GcConstraint *c, TupleTableSlot *slot, int a_props, int a_labels,
             int a_gid, int a_indef, StringInfo canon)
{
    bool    pn, ln, gn, dn;
    Datum   props = slot_getattr(slot, a_props, &pn);
    Datum   labels = slot_getattr(slot, a_labels, &ln);
    Datum   gid = slot_getattr(slot, a_gid, &gn);
    Datum   indef = slot_getattr(slot, a_indef, &dn);

    if (pn || !gc_applies(c, gn ? 1 : DatumGetInt32(gid), dn ? true : DatumGetBool(indef)) ||
        !gc_labels_hold(labels, ln, c->label))
        return false;
    return gc_node_canon(c, DatumGetJsonbP(props), canon);
}

/* ------------------------------------------------------------------------
 * Keys held by the store: claims.
 *
 * A constraint whose keys live in the store (keys_in_store) writes no key
 * table: its keys are a function of the node values the store holds, and
 * what a write adds is the claim.  Each key a write gives a node is
 *   - marked: a transaction-scoped advisory lock on the exact key
 *     (PDB_KEY_CLAIM_LOCK_FIELD), so a second writer of the key waits for
 *     the first to end, as a unique index's check waits.  At most
 *     GC_KEY_CLAIM_MARKS a transaction are kept; past that a claim still
 *     waits on a holder (pdb_lock_mark);
 *   - checked: a node other than this one holding the key in the latest
 *     committed state or this transaction's staging refuses it.  The
 *     store names the candidates (graph_store_key_claim_holders) and each
 *     one's row confirms it; where the store cannot answer, the label's
 *     rows are read;
 *   - recorded, so the commit refuses when a writer beside this one
 *     published a node holding it meanwhile (two marks past the cap never
 *     meet): pdb_graph_constraints_key_claims_meet.
 * A claim holds at the commit while the node still carries the key in this
 * transaction's own writes, so a rolled-back savepoint's claims hold
 * nothing.
 * ------------------------------------------------------------------------ */
#define GC_KEY_CLAIM_MARKS 256

typedef struct GcClaimKey
{
    uint64  def;
    int32   graph_id;
    uint8   digest[PDB_KEY_DIGEST_LEN];
} GcClaimKey;

typedef struct GcClaim
{
    GcClaimKey key;
    int64   node_id;
} GcClaim;

/* One key a write gives a node, with the value the store's maps know it by. */
typedef struct GcClaimItem
{
    int64   node_id;
    uint8   digest[PDB_KEY_DIGEST_LEN];
    bool    have_value;     /* a string or an exact integer */
    bool    is_str;
    char   *sval;
    int64   ival;
} GcClaimItem;

static HTAB *gc_claims = NULL;          /* GcClaim, in TopTransactionContext */
static int  gc_claim_marks = 0;
static bool gc_claim_callback = false;

static void
gc_claims_xact_cb(XactEvent event, void *arg)
{
    (void) arg;
    if (event == XACT_EVENT_COMMIT || event == XACT_EVENT_ABORT ||
        event == XACT_EVENT_PARALLEL_COMMIT || event == XACT_EVENT_PARALLEL_ABORT ||
        event == XACT_EVENT_PREPARE)
    {
        gc_claims = NULL;               /* its memory goes with the transaction */
        gc_claim_marks = 0;
    }
}

static void
gc_claim_mark(uint64 def, const uint8 *digest)
{
    LOCKTAG     tag;
    uint32      a, b;

    memcpy(&a, digest, sizeof(a));
    memcpy(&b, digest + sizeof(a), sizeof(b));
    a ^= (uint32) (def >> 32);
    b ^= (uint32) def;
    SET_LOCKTAG_ADVISORY(tag, MyDatabaseId, a, b, PDB_KEY_CLAIM_LOCK_FIELD);
    pdb_lock_mark(&tag, &gc_claim_marks, GC_KEY_CLAIM_MARKS);
}

static void
gc_claim_key_set(GcClaimKey *k, uint64 def, int32 graph_id, const uint8 *digest)
{
    memset(k, 0, sizeof(*k));           /* the padding is hashed too */
    k->def = def;
    k->graph_id = graph_id;
    memcpy(k->digest, digest, PDB_KEY_DIGEST_LEN);
}

static void
gc_claim_record(uint64 def, int32 graph_id, const uint8 *digest, int64 node_id)
{
    GcClaimKey  k;
    GcClaim    *e;

    if (!gc_claim_callback)
    {
        RegisterXactCallback(gc_claims_xact_cb, NULL);
        gc_claim_callback = true;
    }
    if (gc_claims == NULL)
    {
        HASHCTL     ctl;

        memset(&ctl, 0, sizeof(ctl));
        ctl.keysize = sizeof(GcClaimKey);
        ctl.entrysize = sizeof(GcClaim);
        ctl.hcxt = TopTransactionContext;
        gc_claims = hash_create("pdb key claims", 256, &ctl,
                                HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    }
    gc_claim_key_set(&k, def, graph_id, digest);
    e = (GcClaim *) hash_search(gc_claims, &k, HASH_ENTER, NULL);
    e->node_id = node_id;
}

/* The constraint's one value as the store's value maps key it: a string, or
 * an exact integer (50.0 is 50, as the key's canonical text has it). */
static bool
gc_claim_value(const GcConstraint *c, Jsonb *props, GcClaimItem *it)
{
    JsonbValue *v;

    it->have_value = false;
    if (c->nprops != 1 || props == NULL)
        return false;
    v = gc_find(props, c->props[0]);
    if (v == NULL)
        return false;
    if (v->type == jbvString)
    {
        if (memchr(v->val.string.val, '\0', v->val.string.len) != NULL)
            return false;
        it->is_str = true;
        it->sval = pnstrdup(v->val.string.val, v->val.string.len);
        it->have_value = true;
    }
    else if (v->type == jbvNumeric)
    {
        char   *str = numeric_normalize(v->val.numeric);
        char   *end = NULL;
        long long ll;

        errno = 0;
        ll = strtoll(str, &end, 10);
        if (errno != ERANGE && end != NULL && end != str && *end == '\0')
        {
            it->is_str = false;
            it->ival = (int64) ll;
            it->have_value = true;
        }
        pfree(str);
    }
    return it->have_value;
}

/*
 * gc_claim_value read back from the key's canonical text (gc_node_canon), so
 * a row's value is not looked up and its number normalized a second time:
 * one property's canon is "n<numeric_normalize text>;|" or "s<len>:<bytes>|"
 * -- the same string, and the same integer, gc_claim_value finds.
 */
static bool
gc_claim_value_canon(const GcConstraint *c, const char *canon, int len, GcClaimItem *it)
{
    it->have_value = false;
    if (c->nprops != 1 || len < 3 || canon[len - 1] != '|')
        return false;
    if (canon[0] == 'n' && canon[len - 2] == ';')
    {
        char       *str = pnstrdup(canon + 1, len - 3);
        char       *end = NULL;
        long long   ll;

        errno = 0;
        ll = strtoll(str, &end, 10);
        if (errno != ERANGE && end != NULL && end != str && *end == '\0')
        {
            it->is_str = false;
            it->ival = (int64) ll;
            it->have_value = true;
        }
        pfree(str);
    }
    else if (canon[0] == 's')
    {
        const char *colon = memchr(canon + 1, ':', len - 1);
        char       *end = NULL;
        long        slen;

        if (colon == NULL)
            return false;
        errno = 0;
        slen = strtol(canon + 1, &end, 10);
        if (errno == ERANGE || end != colon || slen < 0 ||
            (colon + 1 - canon) + slen + 1 != len)
            return false;
        if (memchr(colon + 1, '\0', slen) != NULL)
            return false;
        it->is_str = true;
        it->sval = pnstrdup(colon + 1, slen);
        it->have_value = true;
    }
    return it->have_value;
}

/* Does the node hold the digest under c, read through the reader: its row,
 * the constraint applying to it, its key. */
static bool
gc_claim_node_holds(PdbTamPropsReader *r, const GcConstraint *c, int64 node_id,
                    const uint8 *digest)
{
    ArrayType  *labels;
    int32       gid;
    bool        indef;
    Jsonb      *props;
    bytea      *k;
    bool        hit;

    if (!pdb_tam_props_reader_node_state(r, node_id, &labels, &gid, &indef, &props))
        return false;
    hit = props != NULL && gc_applies(c, gid, indef) &&
        gc_labels_hold(labels ? PointerGetDatum(labels) : (Datum) 0, labels == NULL, c->label);
    k = hit ? gc_node_key(c, props) : NULL;
    hit = k != NULL && memcmp(VARDATA(k), digest, PDB_KEY_DIGEST_LEN) == 0;
    if (k)
        pfree(k);
    if (labels)
        pfree(labels);
    if (props)
        pfree(props);
    return hit;
}

static PdbTamPropsReader *
gc_claim_reader(void)
{
    PdbTamPropsReader *r;

    (void) graph_store_ensure_loaded();
    graph_store_pin();
    r = pdb_tam_props_reader_open(SnapshotAny);
    if (r == NULL)
        elog(ERROR, "graph constraints: the node table is not laid out as the store reads it");
    return r;
}

/*
 * The claims the store could not check, against the label's rows in the
 * latest committed state and this transaction's writes: one read of the
 * label for them all.  The read is the access method's, under a snapshot
 * that passes over a writer still committing, so the commit's check starts
 * from the mapped base.
 */
static void
gc_claims_scan(const GcConstraint *c, const GcClaimItem *items, int n)
{
    HTAB       *want;
    HASHCTL     ctl;
    StringInfoData sql;
    SPIPlanPtr  plan;
    Portal      portal;
    int         i;
    bool        refuse = false;

    memset(&ctl, 0, sizeof(ctl));
    ctl.keysize = PDB_KEY_DIGEST_LEN;
    ctl.entrysize = PDB_KEY_DIGEST_LEN + sizeof(int64);
    ctl.hcxt = CurrentMemoryContext;
    want = hash_create("pdb key claims to read", Max(n, 16), &ctl,
                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    for (i = 0; i < n; i++)
    {
        bool    found;
        char   *e = hash_search(want, items[i].digest, HASH_ENTER, &found);

        if (found && memcmp(e + PDB_KEY_DIGEST_LEN, &items[i].node_id, sizeof(int64)) != 0)
            gc_keys_refuse(c);          /* two of this write's nodes share it */
        memcpy(e + PDB_KEY_DIGEST_LEN, &items[i].node_id, sizeof(int64));
    }
    graph_store_key_claim_widen();

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "graph constraints: SPI_connect failed");
    CommandCounterIncrement();
    PushActiveSnapshot(GetLatestSnapshot());
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT node_id, properties, node_labels, graph_id, in_default "
        "FROM %s.pdb_nodes WHERE node_labels @> ARRAY[%s]::text[]",
        gc_schema(), quote_literal_cstr(c->label));
    plan = SPI_prepare(sql.data, 0, NULL);
    if (plan == NULL)
        elog(ERROR, "graph constraints: preparing the node read failed");
    portal = SPI_cursor_open(NULL, plan, NULL, NULL, true);
    while (!refuse)
    {
        uint64  r;

        SPI_cursor_fetch(portal, true, GC_KEY_BATCH);
        if (SPI_processed == 0)
            break;
        for (r = 0; r < SPI_processed && !refuse; r++)
        {
            HeapTuple   tup = SPI_tuptable->vals[r];
            TupleDesc   td = SPI_tuptable->tupdesc;
            bool        idn, pn, ln, gn, dn;
            Datum       id = SPI_getbinval(tup, td, 1, &idn);
            Datum       props = SPI_getbinval(tup, td, 2, &pn);
            Datum       labels = SPI_getbinval(tup, td, 3, &ln);
            Datum       g = SPI_getbinval(tup, td, 4, &gn);
            Datum       d = SPI_getbinval(tup, td, 5, &dn);
            bytea      *key;
            char       *e;

            CHECK_FOR_INTERRUPTS();
            if (pn || !gc_applies(c, gn ? 1 : DatumGetInt32(g), dn ? true : DatumGetBool(d)) ||
                !gc_labels_hold(labels, ln, c->label))
                continue;
            key = gc_node_key(c, DatumGetJsonbP(props));
            if (key == NULL)
                continue;
            e = hash_search(want, VARDATA(key), HASH_FIND, NULL);
            if (e != NULL)
            {
                int64   claimant;

                memcpy(&claimant, e + PDB_KEY_DIGEST_LEN, sizeof(int64));
                refuse = claimant != DatumGetInt64(id);
            }
            pfree(key);
        }
        SPI_freetuptable(SPI_tuptable);
    }
    SPI_cursor_close(portal);
    PopActiveSnapshot();
    pfree(sql.data);
    SPI_finish();
    hash_destroy(want);
    if (refuse)
        gc_keys_refuse(c);
}

/* Claims each item's key under c for its node: the marks, in the
 * statement's order (the first GC_KEY_CLAIM_MARKS a transaction claims are
 * kept), then the check, the store answering for all of them under one
 * view, and the record. */
static void
gc_store_claims(GcConstraint *c, const GcClaimItem *items, int n)
{
    uint64      def = gc_def_fingerprint(c);
    PdbTamPropsReader *r = NULL;
    GcClaimItem *rest = NULL;
    PdbKeyProbe *probes;
    bool       *ok;
    int        *off;
    int        *probe_of;
    int64      *ids = NULL;
    int         nrest = 0, np = 0;
    bool        answered;
    int         i, k;

    if (n == 0)
        return;
    for (i = 0; i < n; i++)
    {
        CHECK_FOR_INTERRUPTS();
        gc_claim_mark(def, items[i].digest);
    }
    probes = palloc_extended(sizeof(PdbKeyProbe) * n, MCXT_ALLOC_HUGE);
    ok = palloc_extended(sizeof(bool) * n, MCXT_ALLOC_HUGE);
    off = palloc_extended(sizeof(int) * (n + 1), MCXT_ALLOC_HUGE);
    probe_of = palloc_extended(sizeof(int) * n, MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
    {
        probe_of[i] = -1;
        if (!items[i].have_value)
            continue;
        probes[np].digest = items[i].digest;
        probes[np].is_str = items[i].is_str;
        probes[np].sval = items[i].sval;
        probes[np].ival = items[i].ival;
        probes[np].self_id = items[i].node_id;
        probe_of[i] = np++;
    }
    answered = np > 0 &&
        graph_store_key_claim_holders_each(c->name, c->graph_id, def, c->label, c->props[0],
                                           np, probes, ok, off, &ids);
    for (i = 0; i < n; i++)
    {
        const GcClaimItem *it = &items[i];
        int         p = probe_of[i];

        CHECK_FOR_INTERRUPTS();
        if (answered && p >= 0 && ok[p])
        {
            for (k = off[p]; k < off[p + 1]; k++)
            {
                if (r == NULL)
                    r = gc_claim_reader();
                if (gc_claim_node_holds(r, c, ids[k], it->digest))
                    gc_keys_refuse(c);
            }
        }
        else
        {
            if (rest == NULL)
                rest = palloc_extended(sizeof(GcClaimItem) * n, MCXT_ALLOC_HUGE);
            rest[nrest++] = *it;
        }
        gc_claim_record(def, c->graph_id, it->digest, it->node_id);
    }
    if (ids)
        pfree(ids);
    pfree(probes);
    pfree(ok);
    pfree(off);
    pfree(probe_of);
    if (r != NULL)
        pdb_tam_props_reader_close(r);
    if (nrest > 0)
    {
        gc_claims_scan(c, rest, nrest);
        pfree(rest);
    }
}

/* One claim item from a node's key and properties. */
static void
gc_claim_item_set(GcClaimItem *it, const GcConstraint *c, int64 node_id, const bytea *key,
                  Jsonb *props)
{
    memset(it, 0, sizeof(*it));
    it->node_id = node_id;
    memcpy(it->digest, VARDATA(key), PDB_KEY_DIGEST_LEN);
    (void) gc_claim_value(c, props, it);
}

/* The in-store constraint of a claim, or NULL when it is gone. */
static GcConstraint *
gc_claim_constraint(const GcClaimKey *k)
{
    int         i;

    for (i = 0; i < gc_n; i++)
    {
        GcConstraint *c = &gc_list[i];

        if (c->in_store && c->graph_id == k->graph_id && gc_def_fingerprint(c) == k->def)
            return c;
    }
    return NULL;
}

void
pdb_graph_constraints_key_claims_meet(const int64 *node_ids, const TransactionId *xids, int n)
{
    PdbTamPropsReader *r;
    int         i, ci;

    if (gc_claims == NULL || hash_get_num_entries(gc_claims) == 0 || n == 0)
        return;
    /* A writer still committing: its entries are in the journal ahead of its
     * commit, and the view passes them over until it ends.  Wait for it, as
     * a unique index's check waits on an inserter. */
    for (i = 0; i < n; i++)
        if (TransactionIdIsValid(xids[i]) && TransactionIdIsInProgress(xids[i]))
            XactLockTableWait(xids[i], NULL, NULL, XLTW_None);
    gc_ensure_loaded();
    r = gc_claim_reader();
    for (i = 0; i < n; i++)
    {
        ArrayType  *labels;
        int32       gid;
        bool        indef;
        Jsonb      *props;

        CHECK_FOR_INTERRUPTS();
        if (TransactionIdIsValid(xids[i]) && !TransactionIdDidCommit(xids[i]))
            continue;               /* aborted: it holds nothing */
        if (!pdb_tam_props_reader_node_state(r, node_ids[i], &labels, &gid, &indef, &props))
            continue;
        for (ci = 0; props != NULL && ci < gc_n; ci++)
        {
            GcConstraint *c = &gc_list[ci];
            bytea      *key;
            GcClaimKey  k;
            GcClaim    *e;

            if (!c->in_store || !gc_applies(c, gid, indef) ||
                !gc_labels_hold(labels ? PointerGetDatum(labels) : (Datum) 0, labels == NULL,
                                c->label))
                continue;
            key = gc_node_key(c, props);
            if (key == NULL)
                continue;
            gc_claim_key_set(&k, gc_def_fingerprint(c), c->graph_id, (const uint8 *) VARDATA(key));
            pfree(key);
            e = (GcClaim *) hash_search(gc_claims, &k, HASH_FIND, NULL);
            if (e != NULL && e->node_id != node_ids[i] &&
                gc_claim_node_holds(r, c, e->node_id, k.digest))
                gc_keys_refuse(c);
        }
        if (labels)
            pfree(labels);
        if (props)
            pfree(props);
    }
    pdb_tam_props_reader_close(r);
}

void
pdb_graph_constraints_key_claims_recheck(void)
{
    PdbTamPropsReader *r;
    HASH_SEQ_STATUS hs;
    GcClaim    *e;

    if (gc_claims == NULL || hash_get_num_entries(gc_claims) == 0)
        return;
    gc_ensure_loaded();
    r = gc_claim_reader();
    hash_seq_init(&hs, gc_claims);
    while ((e = (GcClaim *) hash_seq_search(&hs)) != NULL)
    {
        GcConstraint *c = gc_claim_constraint(&e->key);
        ArrayType  *labels;
        int32       gid;
        bool        indef;
        Jsonb      *props;
        GcClaimItem it;
        int64      *ids = NULL;
        int         nids = 0, k;

        CHECK_FOR_INTERRUPTS();
        if (c == NULL || !gc_claim_node_holds(r, c, e->node_id, e->key.digest))
            continue;               /* not held: nothing to check */
        if (!pdb_tam_props_reader_node_state(r, e->node_id, &labels, &gid, &indef, &props))
            continue;
        memset(&it, 0, sizeof(it));
        it.node_id = e->node_id;
        memcpy(it.digest, e->key.digest, PDB_KEY_DIGEST_LEN);
        (void) gc_claim_value(c, props, &it);
        if (it.have_value &&
            graph_store_key_claim_holders(c->name, c->graph_id, e->key.def, c->label,
                                          it.digest, c->props[0], it.is_str, it.sval,
                                          it.ival, it.node_id, &ids, &nids))
        {
            for (k = 0; k < nids; k++)
                if (gc_claim_node_holds(r, c, ids[k], it.digest))
                {
                    hash_seq_term(&hs);
                    gc_keys_refuse(c);
                }
        }
        else
            gc_claims_scan(c, &it, 1);
        if (labels)
            pfree(labels);
        if (props)
            pfree(props);
    }
    pdb_tam_props_reader_close(r);
}

/* The claims of a statement's rows under a constraint whose keys live in
 * the store: each new key a node holds that it did not hold before (an
 * UPDATE's two transition tables pair a row's versions by position).  A key
 * a node gives up is marked, not claimed: a writer of it waits for this
 * transaction, and takes it if this one commits, as a unique index's
 * check waits on a deleter. */
static void
gc_store_claims_rows(GcConstraint *c, Tuplestorestate *olds, Tuplestorestate *news,
                     TupleTableSlot *old_slot, TupleTableSlot *new_slot,
                     int a_id, int a_props, int a_labels, int a_gid, int a_indef)
{
    GcClaimItem *items;
    int         n = 0, cap = GC_KEY_BATCH;

    items = palloc_extended(sizeof(GcClaimItem) * cap, MCXT_ALLOC_HUGE);
    if (olds != NULL)
        tuplestore_rescan(olds);
    if (news != NULL)
        tuplestore_rescan(news);
    for (;;)
    {
        bool    has_old = olds != NULL && tuplestore_gettupleslot(olds, true, false, old_slot);
        bool    has_new = news != NULL && tuplestore_gettupleslot(news, true, false, new_slot);
        StringInfoData old_canon, new_canon;
        bool    has_old_key, has_new_key;
        int64   old_id = 0, new_id;
        bool    isnull;

        CHECK_FOR_INTERRUPTS();
        if (!has_old && !has_new)
            break;
        has_old_key = has_old &&
            gc_row_canon(c, old_slot, a_props, a_labels, a_gid, a_indef, &old_canon);
        if (has_old)
            old_id = DatumGetInt64(slot_getattr(old_slot, a_id, &isnull));
        has_new_key = has_new &&
            gc_row_canon(c, new_slot, a_props, a_labels, a_gid, a_indef, &new_canon);
        if (has_old_key)
        {
            bool    same = has_new_key && has_new &&
                old_id == DatumGetInt64(slot_getattr(new_slot, a_id, &isnull)) &&
                old_canon.len == new_canon.len &&
                memcmp(old_canon.data, new_canon.data, old_canon.len) == 0;

            if (!same)
            {
                bytea  *gone = gc_key_hash(old_canon.data, old_canon.len);

                gc_claim_mark(gc_def_fingerprint(c), (const uint8 *) VARDATA(gone));
                pfree(gone);
            }
            pfree(old_canon.data);
            if (same)
            {
                pfree(new_canon.data);
                continue;
            }
        }
        if (!has_new_key)
            continue;
        new_id = DatumGetInt64(slot_getattr(new_slot, a_id, &isnull));
        if (n == cap)
        {
            cap *= 2;
            items = repalloc_huge(items, sizeof(GcClaimItem) * cap);
        }
        memset(&items[n], 0, sizeof(GcClaimItem));
        items[n].node_id = new_id;
        gc_sha256(new_canon.data, new_canon.len, items[n].digest);
        (void) gc_claim_value_canon(c, new_canon.data, new_canon.len, &items[n]);
        n++;
        pfree(new_canon.data);
    }
    gc_store_claims(c, items, n);
    pfree(items);
}

/*
 * The keys a statement's rows change.  An UPDATE's two transition tables hold a row's
 * old and new versions at one position, and a node whose key did not move costs no
 * index write.  All of a statement's removals go ahead of its inserts, so two nodes
 * trading a value in one statement do not collide.
 */
static void
gc_maintain_keys(TriggerData *trig)
{
    Tuplestorestate *olds = trig->tg_oldtable;
    Tuplestorestate *news = trig->tg_newtable;
    TupleDesc   td = RelationGetDescr(trig->tg_relation);
    TupleTableSlot *old_slot = MakeSingleTupleTableSlot(td, &TTSOpsMinimalTuple);
    TupleTableSlot *new_slot = MakeSingleTupleTableSlot(td, &TTSOpsMinimalTuple);
    int         a_id = gc_attnum(td, "node_id");
    int         a_props = gc_attnum(td, "properties");
    int         a_labels = gc_attnum(td, "node_labels");
    int         a_gid = gc_attnum(td, "graph_id");
    int         a_indef = gc_attnum(td, "in_default");
    MemoryContext batch_cxt = AllocSetContextCreate(CurrentMemoryContext, "pdb node keys",
                                                    ALLOCSET_DEFAULT_SIZES);
    int         i;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "graph constraints: SPI_connect failed");

    for (i = 0; i < gc_n; i++)
    {
        const GcConstraint *c = &gc_list[i];
        MemoryContext old_cxt;
        int64      *del_ids, *ins_ids;
        bytea     **ins_keys;
        int         ndel = 0, nins = 0, cap = GC_KEY_BATCH;
        bool        more = true;

        if (c->is_edge || !GC_KEYED(c))
            continue;
        if (c->in_store)
        {
            old_cxt = MemoryContextSwitchTo(batch_cxt);
            gc_store_claims_rows(&gc_list[i], olds, news, old_slot, new_slot,
                                 a_id, a_props, a_labels, a_gid, a_indef);
            MemoryContextSwitchTo(old_cxt);
            MemoryContextReset(batch_cxt);
            continue;
        }

        old_cxt = MemoryContextSwitchTo(batch_cxt);
        del_ids = (int64 *) palloc_extended(sizeof(int64) * cap * 2, MCXT_ALLOC_HUGE);
        ins_ids = (int64 *) palloc_extended(sizeof(int64) * cap, MCXT_ALLOC_HUGE);
        ins_keys = (bytea **) palloc_extended(sizeof(bytea *) * cap, MCXT_ALLOC_HUGE);
        if (olds != NULL)
            tuplestore_rescan(olds);
        if (news != NULL)
            tuplestore_rescan(news);

        /* Keys are held to the statement's end: a removal of this statement may be
         * what frees one of its inserts. */
        while (more)
        {
            bool    has_old = olds != NULL && tuplestore_gettupleslot(olds, true, false, old_slot);
            bool    has_new = news != NULL && tuplestore_gettupleslot(news, true, false, new_slot);
            StringInfoData old_canon, new_canon;
            bool    has_old_key, has_new_key;
            bytea  *new_key;
            int64   old_id = 0, new_id = 0;
            bool    isnull;

            CHECK_FOR_INTERRUPTS();
            more = has_old || has_new;
            if (!more)
                break;
            has_old_key = has_old &&
                gc_row_canon(c, old_slot, a_props, a_labels, a_gid, a_indef, &old_canon);
            has_new_key = has_new &&
                gc_row_canon(c, new_slot, a_props, a_labels, a_gid, a_indef, &new_canon);
            if (has_old)
                old_id = DatumGetInt64(slot_getattr(old_slot, a_id, &isnull));
            if (has_new)
                new_id = DatumGetInt64(slot_getattr(new_slot, a_id, &isnull));

            /* A key that did not move is compared as text, and hashed not at all. */
            if (has_old_key && has_new_key && old_id == new_id &&
                old_canon.len == new_canon.len &&
                memcmp(old_canon.data, new_canon.data, old_canon.len) == 0)
            {
                pfree(old_canon.data);
                pfree(new_canon.data);
                continue;
            }
            if (has_old_key)
                pfree(old_canon.data);
            new_key = NULL;
            if (has_new_key)
            {
                new_key = gc_key_hash(new_canon.data, new_canon.len);
                pfree(new_canon.data);
            }

            if (ndel + 2 > cap * 2 || nins == cap)
            {
                cap *= 2;
                del_ids = (int64 *) repalloc_huge(del_ids, sizeof(int64) * cap * 2);
                ins_ids = (int64 *) repalloc_huge(ins_ids, sizeof(int64) * cap);
                ins_keys = (bytea **) repalloc_huge(ins_keys, sizeof(bytea *) * cap);
            }
            if (has_old_key)
                del_ids[ndel++] = old_id;
            if (new_key != NULL)
            {
                /* A node with an old key under another id is its own removal. */
                if (has_old && old_id != new_id)
                    del_ids[ndel++] = new_id;
                ins_ids[nins] = new_id;
                ins_keys[nins++] = new_key;
            }
        }
        MemoryContextSwitchTo(old_cxt);

        if (ndel > 0)
            gc_keys_delete(c, del_ids, ndel);
        if (nins > 0)
        {
            CommandCounterIncrement();
            gc_keys_insert(c, ins_ids, ins_keys, nins);
        }
        MemoryContextReset(batch_cxt);
    }

    SPI_finish();
    MemoryContextDelete(batch_cxt);
    ExecDropSingleTupleTableSlot(old_slot);
    ExecDropSingleTupleTableSlot(new_slot);
}

/* Check one node row: every label (node_type when the label set is
 * empty) against its constraints. */
static void
gc_check_node_row(Datum props_d, bool props_null, Datum labels_d, bool labels_null,
                  const char *node_type, int graph_id, bool in_default)
{
    Jsonb  *props = props_null ? NULL : DatumGetJsonbP(props_d);
    Datum  *elems = NULL;
    bool   *enulls = NULL;
    int     nelem = 0;
    int     k;

    if (!labels_null)
        deconstruct_array(DatumGetArrayTypeP(labels_d), TEXTOID, -1, false,
                          TYPALIGN_INT, &elems, &enulls, &nelem);
    if (nelem == 0)
    {
        if (node_type == NULL)
            return;
        gc_check_node_label(node_type, props, graph_id, in_default);
        return;
    }
    for (k = 0; k < nelem; k++)
    {
        char *label;
        CHECK_FOR_INTERRUPTS();

        if (enulls[k])
            continue;
        label = TextDatumGetCString(elems[k]);
        gc_check_node_label(label, props, graph_id, in_default);
        pfree(label);
    }
}

/*
 * _pdb_graph_constraints_nodes -- AFTER INSERT / AFTER UPDATE on pdb_nodes,
 * FOR EACH STATEMENT, REFERENCING NEW TABLE.
 */
PG_FUNCTION_INFO_V1(pdb_graph_constraints_nodes);
Datum
pdb_graph_constraints_nodes(PG_FUNCTION_ARGS)
{
    TriggerData *trig = (TriggerData *) fcinfo->context;
    Tuplestorestate *ts;
    TupleDesc   td;
    TupleTableSlot *slot;
    int         a_props, a_labels, a_type, a_gid, a_indef;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "pdb_graph_constraints_nodes: not called as a trigger");

    gc_ensure_loaded();
    if (!gc_any_node)
        return PointerGetDatum(NULL);
    ts = trig->tg_newtable;
    if (ts == NULL)
    {
        /* A delete, which only a key has to answer for. */
        if (gc_any_keyed)
            gc_maintain_keys(trig);
        return PointerGetDatum(NULL);
    }

    td = RelationGetDescr(trig->tg_relation);
    a_props = gc_attnum(td, "properties");
    a_labels = gc_attnum(td, "node_labels");
    a_type = gc_attnum(td, "node_type");
    a_gid = gc_attnum(td, "graph_id");
    a_indef = gc_attnum(td, "in_default");

    slot = MakeSingleTupleTableSlot(td, &TTSOpsMinimalTuple);
    tuplestore_rescan(ts);
    while (tuplestore_gettupleslot(ts, true, false, slot))
    {
        bool    pn, ln, tn, gn, dn;
        Datum   props = slot_getattr(slot, a_props, &pn);
        Datum   labels = slot_getattr(slot, a_labels, &ln);
        Datum   ntype = slot_getattr(slot, a_type, &tn);
        Datum   gid = slot_getattr(slot, a_gid, &gn);
        Datum   indef = slot_getattr(slot, a_indef, &dn);
        CHECK_FOR_INTERRUPTS();

        gc_check_node_row(props, pn, labels, ln,
                          tn ? NULL : TextDatumGetCString(ntype),
                          gn ? 1 : DatumGetInt32(gid),
                          dn ? true : DatumGetBool(indef));
    }
    ExecDropSingleTupleTableSlot(slot);
    if (gc_any_keyed)
        gc_maintain_keys(trig);
    return PointerGetDatum(NULL);
}

/*
 * The statement's edge ids with their positions, sorted by id and then
 * position: a row read back finds its positions by a binary search, not a
 * scan of every id -- a statement of n relationships read n rows.
 */
typedef struct GcIdPos
{
    int64       id;
    int         pos;
} GcIdPos;

static int
gc_idpos_cmp(const void *a, const void *b)
{
    const GcIdPos *x = (const GcIdPos *) a;
    const GcIdPos *y = (const GcIdPos *) b;

    if (x->id != y->id)
        return x->id < y->id ? -1 : 1;
    return x->pos < y->pos ? -1 : (x->pos > y->pos);
}

static GcIdPos *
gc_idpos_sorted(const int64 *ids, int n)
{
    GcIdPos    *s = palloc_extended(sizeof(GcIdPos) * Max(n, 1), MCXT_ALLOC_HUGE);
    int         i;

    for (i = 0; i < n; i++)
    {
        s[i].id = ids[i];
        s[i].pos = i;
    }
    qsort(s, n, sizeof(GcIdPos), gc_idpos_cmp);
    return s;
}

/* The first entry holding id, or n when none does. */
static int
gc_idpos_first(const GcIdPos *s, int n, int64 id)
{
    int         lo = 0,
                hi = n;

    while (lo < hi)
    {
        int         mid = lo + (hi - lo) / 2;

        if (s[mid].id < id)
            lo = mid + 1;
        else
            hi = mid;
    }
    return (lo < n && s[lo].id == id) ? lo : n;
}

/* The properties of the given edges, read from the payload by id: a
 * palloc'd array parallel to ids, NULL where an edge has no payload row. */
static Jsonb **
gc_payload_props(int64 *ids, int n)
{
    Jsonb     **out = palloc_extended(sizeof(Jsonb *) * Max(n, 1), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    Datum      *elems = palloc_extended(sizeof(Datum) * Max(n, 1), MCXT_ALLOC_HUGE);
    StringInfoData sql;
    Oid         argtypes[1] = {INT8ARRAYOID};
    Datum       args[1];
    GcIdPos    *sorted;
    int         i, k, ret;
    uint64      r;

    for (i = 0; i < n; i++)
        elems[i] = Int64GetDatum(ids[i]);
    args[0] = PointerGetDatum(construct_array(elems, n, INT8OID, 8, FLOAT8PASSBYVAL, TYPALIGN_DOUBLE));
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT edge_id, properties FROM %s.pdb_edge_payload WHERE edge_id = ANY($1)",
        gc_schema());
    /* read_only = false: a fresh snapshot, after a command-counter bump,
     * so the payload written earlier in the same statement is seen (the
     * statement's own snapshot predates it). */
    ret = SPI_execute_with_args(sql.data, 1, argtypes, args, NULL, false, 0);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "graph constraints: reading edge payloads failed: %d", ret);
    sorted = gc_idpos_sorted(ids, n);
    for (r = 0; r < SPI_processed; r++)
    {
        bool    isnull;
        int64   eid = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[r],
                                                  SPI_tuptable->tupdesc, 1, &isnull));
        Datum   p = SPI_getbinval(SPI_tuptable->vals[r], SPI_tuptable->tupdesc, 2, &isnull);
        CHECK_FOR_INTERRUPTS();

        if (isnull)
            continue;
        for (k = gc_idpos_first(sorted, n, eid); k < n && sorted[k].id == eid; k++)
            if (out[sorted[k].pos] == NULL)
            {
                out[sorted[k].pos] = DatumGetJsonbPCopy(p);
                break;
            }
    }
    pfree(sorted);
    pfree(sql.data);
    return out;
}

/*
 * _pdb_graph_constraints_topology -- AFTER INSERT / AFTER UPDATE on
 * pdb_edges_topology, FOR EACH STATEMENT, REFERENCING NEW TABLE.
 */
PG_FUNCTION_INFO_V1(pdb_graph_constraints_topology);
Datum
pdb_graph_constraints_topology(PG_FUNCTION_ARGS)
{
    TriggerData *trig = (TriggerData *) fcinfo->context;
    Tuplestorestate *ts;
    TupleDesc   td;
    TupleTableSlot *slot;
    int         a_eid, a_type, a_gid, a_indef;
    int64      *ids = NULL;
    int        *types = NULL, *gids = NULL;
    bool       *indefs = NULL;
    int         n = 0, cap = 0, i;
    Jsonb     **props;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "pdb_graph_constraints_topology: not called as a trigger");

    gc_ensure_loaded();
    if (!gc_any_edge)
        return PointerGetDatum(NULL);
    ts = trig->tg_newtable;
    if (ts == NULL)
        return PointerGetDatum(NULL);

    td = RelationGetDescr(trig->tg_relation);
    a_eid = gc_attnum(td, "edge_id");
    a_type = gc_attnum(td, "edge_type_id");
    a_gid = gc_attnum(td, "graph_id");
    a_indef = gc_attnum(td, "in_default");

    slot = MakeSingleTupleTableSlot(td, &TTSOpsMinimalTuple);
    tuplestore_rescan(ts);
    while (tuplestore_gettupleslot(ts, true, false, slot))
    {
        bool    en, tn, gn, dn;
        Datum   eid = slot_getattr(slot, a_eid, &en);
        Datum   typ = slot_getattr(slot, a_type, &tn);
        Datum   gid = slot_getattr(slot, a_gid, &gn);
        Datum   indef = slot_getattr(slot, a_indef, &dn);
        CHECK_FOR_INTERRUPTS();

        if (en || tn || !gc_edge_type_constrained(DatumGetInt16(typ)))
            continue;
        if (n == cap)
        {
            cap = cap ? cap * 2 : 64;
            ids = ids ? repalloc_huge(ids, sizeof(int64) * cap) : palloc_extended(sizeof(int64) * cap, MCXT_ALLOC_HUGE);
            types = types ? repalloc_huge(types, sizeof(int) * cap) : palloc_extended(sizeof(int) * cap, MCXT_ALLOC_HUGE);
            gids = gids ? repalloc_huge(gids, sizeof(int) * cap) : palloc_extended(sizeof(int) * cap, MCXT_ALLOC_HUGE);
            indefs = indefs ? repalloc_huge(indefs, sizeof(bool) * cap) : palloc_extended(sizeof(bool) * cap, MCXT_ALLOC_HUGE);
        }
        ids[n] = DatumGetInt64(eid);
        types[n] = DatumGetInt16(typ);
        gids[n] = gn ? 1 : DatumGetInt32(gid);
        indefs[n] = dn ? true : DatumGetBool(indef);
        n++;
    }
    ExecDropSingleTupleTableSlot(slot);
    if (n == 0)
        return PointerGetDatum(NULL);

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "pdb_graph_constraints_topology: SPI_connect failed");
    props = gc_payload_props(ids, n);
    for (i = 0; i < n; i++) {
        CHECK_FOR_INTERRUPTS();
        gc_check_edge(types[i], props[i], gids[i], indefs[i]);
    }
    SPI_finish();
    return PointerGetDatum(NULL);
}

/*
 * _pdb_graph_constraints_payload -- AFTER INSERT / UPDATE / DELETE on
 * pdb_edge_payload, FOR EACH STATEMENT, REFERENCING NEW TABLE (OLD TABLE
 * for DELETE).  An edge whose topology row is gone was deleted, and is not
 * checked; one whose payload row was deleted now has no properties.
 */
PG_FUNCTION_INFO_V1(pdb_graph_constraints_payload);
Datum
pdb_graph_constraints_payload(PG_FUNCTION_ARGS)
{
    TriggerData *trig = (TriggerData *) fcinfo->context;
    bool        is_delete;
    Tuplestorestate *ts;
    TupleDesc   td;
    TupleTableSlot *slot;
    int         a_eid, a_props;
    int64      *ids = NULL;
    Jsonb     **props = NULL;
    int         n = 0, cap = 0, i, k, ret;
    Datum      *elems;
    Oid         argtypes[1] = {INT8ARRAYOID};
    Datum       args[1];
    GcIdPos    *sorted;
    StringInfoData sql;
    uint64      r;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "pdb_graph_constraints_payload: not called as a trigger");

    gc_ensure_loaded();
    if (!gc_any_edge)
        return PointerGetDatum(NULL);
    is_delete = TRIGGER_FIRED_BY_DELETE(trig->tg_event);
    ts = is_delete ? trig->tg_oldtable : trig->tg_newtable;
    if (ts == NULL)
        return PointerGetDatum(NULL);

    td = RelationGetDescr(trig->tg_relation);
    a_eid = gc_attnum(td, "edge_id");
    a_props = gc_attnum(td, "properties");

    slot = MakeSingleTupleTableSlot(td, &TTSOpsMinimalTuple);
    tuplestore_rescan(ts);
    while (tuplestore_gettupleslot(ts, true, false, slot))
    {
        bool    en, pn;
        Datum   eid = slot_getattr(slot, a_eid, &en);
        Datum   p = slot_getattr(slot, a_props, &pn);

        if (en)
            continue;
        if (n == cap)
        {
            cap = cap ? cap * 2 : 64;
            ids = ids ? repalloc_huge(ids, sizeof(int64) * cap) : palloc_extended(sizeof(int64) * cap, MCXT_ALLOC_HUGE);
            props = props ? repalloc_huge(props, sizeof(Jsonb *) * cap) : palloc_extended(sizeof(Jsonb *) * cap, MCXT_ALLOC_HUGE);
        }
        ids[n] = DatumGetInt64(eid);
        props[n] = (is_delete || pn) ? NULL : DatumGetJsonbPCopy(p);
        n++;
    }
    ExecDropSingleTupleTableSlot(slot);
    if (n == 0)
        return PointerGetDatum(NULL);

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "pdb_graph_constraints_payload: SPI_connect failed");
    elems = palloc_extended(sizeof(Datum) * n, MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
        elems[i] = Int64GetDatum(ids[i]);
    args[0] = PointerGetDatum(construct_array(elems, n, INT8OID, 8, FLOAT8PASSBYVAL, TYPALIGN_DOUBLE));
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT edge_id, edge_type_id::int, graph_id, in_default "
        "  FROM %s.pdb_edges_topology WHERE edge_id = ANY($1)",
        gc_schema());
    /* read_only = false, as in gc_payload_props: the topology row written
     * in the same statement must be seen. */
    ret = SPI_execute_with_args(sql.data, 1, argtypes, args, NULL, false, 0);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "graph constraints: reading edge topology failed: %d", ret);
    sorted = gc_idpos_sorted(ids, n);
    for (r = 0; r < SPI_processed; r++)
    {
        HeapTuple   tup = SPI_tuptable->vals[r];
        TupleDesc   std = SPI_tuptable->tupdesc;
        bool        isnull;
        int64       eid = DatumGetInt64(SPI_getbinval(tup, std, 1, &isnull));
        int         typ = DatumGetInt32(SPI_getbinval(tup, std, 2, &isnull));
        Datum       g = SPI_getbinval(tup, std, 3, &isnull);
        int         gid = isnull ? 1 : DatumGetInt32(g);
        Datum       d = SPI_getbinval(tup, std, 4, &isnull);
        bool        indef = isnull ? true : DatumGetBool(d);

        CHECK_FOR_INTERRUPTS();
        if (!gc_edge_type_constrained(typ))
            continue;
        for (k = gc_idpos_first(sorted, n, eid); k < n && sorted[k].id == eid; k++)
            gc_check_edge(typ, props[sorted[k].pos], gid, indef);
    }
    pfree(sorted);
    pfree(sql.data);
    SPI_finish();
    return PointerGetDatum(NULL);
}

static int64 gc_build_keys(const GcConstraint *c, bool arriving);

/* Set while CREATE CONSTRAINT writes its row: it builds the keys itself. */
bool pdb_graph_constraint_creating = false;

/*
 * The keyed constraints this transaction wrote whose keys belong in the table
 * and that have none there, marked in want[] by their place in gc_list.
 * Returns whether there is one.  The caller is connected to SPI.
 */
static bool
gc_keys_missing(bool *want)
{
    StringInfoData sql;
    bool any = false;
    int i;

    memset(want, 0, sizeof(bool) * gc_n);
    initStringInfo(&sql);
    for (i = 0; i < gc_n; i++)
    {
        const GcConstraint *c = &gc_list[i];
        bool isnull;

        CHECK_FOR_INTERRUPTS();
        if (c->is_edge || !GC_KEYED(c) || c->in_store)
            continue;
        resetStringInfo(&sql);
        appendStringInfo(&sql,
                         "SELECT c.xmin FROM %s.pdb_declared_constraints c "
                         "WHERE c.graph_id = %d AND c.constraint_name = %s",
                         gc_schema(), c->graph_id, quote_literal_cstr(c->name));
        if (SPI_execute(sql.data, false, 0) != SPI_OK_SELECT)
            elog(ERROR, "graph constraints: reading the catalog failed");
        /* A subtransaction's rows count, which comparing the xmin with the
         * transaction's own id in SQL would miss. */
        if (SPI_processed != 1 ||
            !TransactionIdIsCurrentTransactionId(DatumGetTransactionId(
                SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull))))
            continue;
        resetStringInfo(&sql);
        appendStringInfo(&sql,
                         "SELECT 1 FROM %s.pdb_node_unique_keys "
                         "WHERE graph_id = %d AND constraint_name = %s",
                         gc_schema(), c->graph_id, quote_literal_cstr(c->name));
        if (SPI_execute(sql.data, false, 1) != SPI_OK_SELECT)
            elog(ERROR, "graph constraints: reading the keys failed");
        want[i] = SPI_processed == 0;
        any = any || want[i];
    }
    pfree(sql.data);
    return any;
}

/*
 * Builds one restored constraint's keys, in a subtransaction.  A duplicate
 * among the nodes is a warning and leaves this constraint without keys: an
 * error would roll back every constraint the statement writes, and a restore
 * that continues past errors would end with none.  Any other error goes on
 * as raised.
 */
static void
gc_keys_build_arrived(const GcConstraint *c)
{
    MemoryContext oldcxt = CurrentMemoryContext;
    ResourceOwner oldowner = CurrentResourceOwner;
    char *name = pstrdup(c->name);
    char *label = pstrdup(c->label);
    bool dup = false;

    /* Taken outside the subtransaction, whose abort would let it go. */
    LockRelationOid(pdb_relid("pdb_nodes"), ShareRowExclusiveLock);
    BeginInternalSubTransaction(NULL);
    MemoryContextSwitchTo(oldcxt);
    PG_TRY();
    {
        (void)gc_build_keys(c, true);
        ReleaseCurrentSubTransaction();
        MemoryContextSwitchTo(oldcxt);
        CurrentResourceOwner = oldowner;
    }
    PG_CATCH();
    {
        ErrorData *ed;

        MemoryContextSwitchTo(oldcxt);
        ed = CopyErrorData();
        FlushErrorState();
        RollbackAndReleaseCurrentSubTransaction();
        MemoryContextSwitchTo(oldcxt);
        CurrentResourceOwner = oldowner;
        if (pdb_error_never_swallowed(ed->sqlerrcode))
            ReThrowError(ed);
        /* gc_keys_refuse names no index; a refusal by an index of the keys
         * table other than the key's own does, and is not a duplicate. */
        if (ed->sqlerrcode != ERRCODE_UNIQUE_VIOLATION || ed->constraint_name != NULL)
            ReThrowError(ed);
        FreeErrorData(ed);
        dup = true;
    }
    PG_END_TRY();
    if (dup)
        ereport(WARNING,
                (errmsg("nodes with label :%s already break constraint \"%s\"", label, name),
                 errdetail("The constraint is kept, but a node that repeats a value of a "
                           "node loaded before it is not refused."),
                 errhint("Remove the duplicates, then run "
                         "SELECT plexaridb.pdb_graph_constraints_validate().")));
    pfree(name);
    pfree(label);
}

/*
 * The keys of a constraint whose row did not come from CREATE CONSTRAINT: a
 * restore wrote it.  The node triggers write a node's keys only under the
 * constraints they see, so the nodes that were there before the row have no
 * key, and a duplicate of one would pass.  A parallel restore loads the graph
 * and the constraints in either order, or at the same time.
 *
 * The lock settles that order.  A writer of nodes that came first has
 * committed once the lock is granted, and its nodes are read here; one that
 * comes after waits for this transaction, and its triggers see the
 * constraint.  (Two transactions that each wrote nodes before their
 * constraint's row would wait for each other, and one would be refused as a
 * deadlock; a restore loads each table in a transaction of its own, or all of
 * them in one.)  A constraint whose keys live in the store is passed over:
 * a write under it looks for its key among the nodes themselves.
 *
 * Where two nodes already share a key, the constraint is kept with no keys
 * and a warning names it (gc_keys_build_arrived).
 */
static void
gc_keys_arrive(void)
{
    bool *want;
    int nest;
    int i;

    CommandCounterIncrement(); /* the row just written */
    gc_ensure_loaded();
    if (!gc_any_keyed)
        return;
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "graph constraints: SPI_connect failed");
    want = palloc_extended(sizeof(bool) * gc_n, MCXT_ALLOC_HUGE);
    if (gc_keys_missing(want))
    {
        LockRelationOid(pdb_relid("pdb_nodes"), ShareRowExclusiveLock);
        /* The wait may have dropped the cache, and the list with it. */
        gc_ensure_loaded();
        want = palloc_extended(sizeof(bool) * Max(gc_n, 1), MCXT_ALLOC_HUGE);
        (void)gc_keys_missing(want);

        /* A policy that would hide a node from the keys raises instead, as
         * it does in _pdb_graph_constraints_build_keys. */
        nest = NewGUCNestLevel();
        (void)set_config_option("row_security", "off", PGC_USERSET, PGC_S_SESSION, GUC_ACTION_SAVE,
                                true, 0, false);
        for (i = 0; i < gc_n; i++)
            if (want[i])
                gc_keys_build_arrived(&gc_list[i]);
        AtEOXact_GUC(false, nest);
    }
    SPI_finish();
}

/*
 * _pdb_graph_constraints_changed -- AFTER any write on the catalog, FOR
 * EACH STATEMENT: every backend drops its cached constraints, and a
 * constraint a restore wrote gets the keys of the nodes already there.
 */
PG_FUNCTION_INFO_V1(pdb_graph_constraints_changed);
Datum
pdb_graph_constraints_changed(PG_FUNCTION_ARGS)
{
    TriggerData *trig = (TriggerData *) fcinfo->context;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "pdb_graph_constraints_changed: not called as a trigger");
    CacheInvalidateRelcacheByRelid(RelationGetRelid(trig->tg_relation));
    gc_valid = false;

    if (TRIGGER_FIRED_BY_INSERT(trig->tg_event) && !pdb_graph_constraint_creating)
        gc_keys_arrive();

    /* A constraint gone takes its keys: there is no foreign key to, since one would
     * lock the catalog row for every key written. */
    if (TRIGGER_FIRED_BY_DELETE(trig->tg_event) || TRIGGER_FIRED_BY_TRUNCATE(trig->tg_event))
    {
        StringInfoData sql;
        const char *nsp = gc_schema();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "graph constraints: SPI_connect failed");
        initStringInfo(&sql);
        appendStringInfo(&sql,
            "DELETE FROM %s.pdb_node_unique_keys k WHERE NOT EXISTS "
            "(SELECT 1 FROM %s.pdb_declared_constraints c "
            " WHERE c.graph_id = k.graph_id AND c.constraint_name = k.constraint_name)",
            nsp, nsp);
        if (SPI_execute(sql.data, false, 0) != SPI_OK_DELETE)
            elog(ERROR, "graph constraints: removing a constraint's keys failed");
        pfree(sql.data);
        SPI_finish();
    }
    return PointerGetDatum(NULL);
}

bool
pdb_graph_constraints_any_keyed(void)
{
    gc_ensure_loaded();
    return gc_any_keyed;
}

bool
pdb_graph_constraints_node_prop_constrained(const char *key)
{
    int         i, j;

    gc_ensure_loaded();
    for (i = 0; i < gc_n; i++)
    {
        CHECK_FOR_INTERRUPTS();
        if (gc_list[i].is_edge)
            continue;
        for (j = 0; j < gc_list[i].nprops; j++)
            if (strcmp(gc_list[i].props[j], key) == 0)
                return true;
    }
    return false;
}

bool
pdb_graph_constraints_label_requires(const char *label)
{
    int         i;

    gc_ensure_loaded();
    for (i = 0; i < gc_n; i++)
    {
        const GcConstraint *c = &gc_list[i];

        if (!c->is_edge && (c->kind == GC_NOT_NULL || c->kind == GC_NODE_KEY) &&
            strcmp(c->label, label) == 0)
            return true;
    }
    return false;
}

/* ============================================================================
 * The keys as a lookup.
 *
 * pdb_node_unique_keys is an index from a key to its node, kept in the
 * writing statement.  A scan or MERGE whose map or WHERE names the one
 * property of a constraint of its label reads the node through it when the
 * store cannot answer (no build yet, or more nodes written since than the
 * store resolves).  The ids it gives must be every node the scan can match
 * and no other, since the scan's kept form drops the property test for them,
 * so the keys serve only while they are known whole:
 *
 *   - _pdb_graph_constraints_build_keys rebuilds them with writers locked
 *     out and records the constraint whole (keys_complete) with the state
 *     of the triggers that keep them (keys_triggers: each one's name, oid,
 *     the raw xmin of its pg_trigger row and its tgenabled);
 *   - any change to one of those triggers rewrites its pg_trigger row, so a
 *     DISABLE, whatever re-enables it after, leaves a state that is not the
 *     one recorded; a write under session_replication_role = replica, where
 *     none of them fires, fires pdb_node_unique_keys_unkept instead, which
 *     clears keys_complete in the writing transaction.
 *
 * A lookup first reads, under the statement's snapshot, the constraint's row
 * and the triggers' state as it stands in that snapshot, and serves only when
 * the row is there, whole, of the definition the cache holds, and its
 * recorded state is that state: the permit, kept for the statement.  Then
 * each key is one probe of the keys' primary key under the same snapshot.
 * Both reads run as the keys' owner (no role but the owner can read them),
 * under the pinned search_path, from fixed text naming every relation,
 * operator and cast by schema.  The ids narrow a query the caller runs as
 * itself, with its own scope, label, ACL and tenant clauses.
 * ============================================================================
 */

/* The triggers that keep the node keys, in tgname order, as the proof lists
 * them; the last is the replica-mode marker.  check-constraint-enforcement.sh
 * holds this list to the triggers 001_schema.sql creates. */
static const char *const gc_key_trigger_names[] = {
    "pdb_graph_constraints_nodes_del",
    "pdb_graph_constraints_nodes_ins",
    "pdb_graph_constraints_nodes_upd",
    "pdb_node_unique_keys_truncate",
    "pdb_node_unique_keys_unkept",
};
#define GC_KEY_TRIGGERS lengthof(gc_key_trigger_names)
#define GC_UNKEPT_MARKER "pdb_node_unique_keys_unkept"

static int64 gc_key_lookups = 0;            /* pdb_constraint_key_lookups() reads it */

/* The triggers' state as the snapshot holds it: name:oid:raw xmin:tgenabled of
 * each, in name order.  $relid is pdb_nodes, $names the list above. */
static void
gc_proof_sql(StringInfo sql, int relid_param, int names_param)
{
    appendStringInfo(sql,
        "(SELECT pg_catalog.string_agg("
        "CAST(t.tgname AS pg_catalog.text) OPERATOR(pg_catalog.||) ':' "
        "OPERATOR(pg_catalog.||) CAST(t.oid AS pg_catalog.text) OPERATOR(pg_catalog.||) ':' "
        "OPERATOR(pg_catalog.||) CAST(t.xmin AS pg_catalog.text) OPERATOR(pg_catalog.||) ':' "
        "OPERATOR(pg_catalog.||) CAST(t.tgenabled AS pg_catalog.text), ',' ORDER BY t.tgname) "
        "FROM pg_catalog.pg_trigger t "
        "WHERE t.tgrelid OPERATOR(pg_catalog.=) $%d "
        "AND CAST(t.tgname AS pg_catalog.text) OPERATOR(pg_catalog.=) ANY ($%d))",
        relid_param, names_param);
}

static Datum
gc_key_trigger_names_array(void)
{
    Datum       elems[GC_KEY_TRIGGERS];
    int         i;

    for (i = 0; i < (int) GC_KEY_TRIGGERS; i++)
        elems[i] = CStringGetTextDatum(gc_key_trigger_names[i]);
    return PointerGetDatum(construct_array(elems, GC_KEY_TRIGGERS, TEXTOID, -1, false,
                                           TYPALIGN_INT));
}

typedef void (*GcRowsFn) (SPITupleTable *tt, uint64 n, void *arg);

/*
 * A read-only query as the keys' owner, the caller's identity and search_path
 * restored however it ends, in a SPI level of its own (SPI_finish gives the
 * caller back its results).  The kept plan is prepared inside the pin from
 * sql (built by the caller while *slot is NULL); fn reads the rows before
 * the level ends and copies what it keeps into its own context.
 */
static void
gc_owner_read(SPIPlanPtr *slot, const char *sql, int nargs, Oid *types,
              Datum *values, GcRowsFn fn, void *arg)
{
    volatile int ret = SPI_ERROR_UNCONNECTED;
    Oid         save_userid;
    int         save_sec;
    int         nest;
    Oid         owner = pdb_rel_owner("pdb_node_unique_keys");

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "graph constraints: SPI_connect failed");
    GetUserIdAndSecContext(&save_userid, &save_sec);
    /* pinned before the switch, restored after it, however the read ends */
    nest = pdb_owner_search_path_pin();
    if (OidIsValid(owner))
        SetUserIdAndSecContext(owner, save_sec | SECURITY_LOCAL_USERID_CHANGE |
                               SECURITY_RESTRICTED_OPERATION);
    PG_TRY();
    {
        if (*slot == NULL)
        {
            SPIPlanPtr  plan = SPI_prepare_cursor(sql, nargs, types, CURSOR_OPT_GENERIC_PLAN);

            if (plan == NULL || SPI_keepplan(plan) != 0)
                elog(ERROR, "graph constraints: preparing a key read failed: %s",
                     SPI_result_code_string(SPI_result));
            *slot = plan;
        }
        ret = SPI_execute_plan(*slot, values, NULL, true, 0);
    }
    PG_FINALLY();
    {
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "graph constraints: a key read failed: %d", ret);
    fn(SPI_tuptable, SPI_processed, arg);
    SPI_finish();
}

/* One snapshot's answer for one constraint: whether its keys serve.  The
 * snapshot is kept by its contents: two snapshots of one transaction with the
 * same bounds and in-progress transactions see the same rows, and a later
 * command sees the same rows of the catalog and the node table's triggers as
 * an earlier one unless the transaction wrote them in between -- and a write
 * there is an invalidation, taken at the command counter's step, that bumps
 * gc_permit_epoch.  So a permit serves a snapshot of its command or a later
 * one under the same epoch, and is forgotten at the end of its transaction
 * or of an aborted subtransaction.  (An active snapshot is a copy, whose
 * completion count CopySnapshot clears, so that count cannot name it.)  A
 * MERGE or MATCH probing once a row, a command apart, reads the catalog once. */
typedef struct GcKeyPermit
{
    bool        used;
    uint64      generation;     /* the cache load it was read under */
    uint64      epoch;          /* gc_permit_epoch it was read under */
    int         ci;             /* the constraint, in gc_list */
    TransactionId xmin;
    TransactionId xmax;
    CommandId   curcid;
    uint32      xcnt;
    int32       subxcnt;
    bool        suboverflowed;
    bool        recovery;
    TransactionId *xip;         /* GetMaxSnapshotXidCount() entries */
    TransactionId *subxip;      /* GetMaxSnapshotSubxidCount() entries */
    bool        permitted;
} GcKeyPermit;

#define GC_KEY_PERMITS 4
static GcKeyPermit gc_permits[GC_KEY_PERMITS];
static int  gc_permit_next = 0;
static bool gc_permit_callbacks = false;

static void
gc_permits_forget(void)
{
    int         i;

    for (i = 0; i < GC_KEY_PERMITS; i++)
        gc_permits[i].used = false;
}

static bool
gc_permit_snapshot_is(const GcKeyPermit *p, Snapshot s)
{
    return p->xmin == s->xmin && p->xmax == s->xmax && s->curcid >= p->curcid &&
        p->xcnt == s->xcnt && p->subxcnt == s->subxcnt &&
        p->suboverflowed == s->suboverflowed && p->recovery == s->takenDuringRecovery &&
        (s->xcnt == 0 || memcmp(p->xip, s->xip, sizeof(TransactionId) * s->xcnt) == 0) &&
        /* An overflowed snapshot carries no subxip array (it is NULL though
         * subxcnt > 0); the suboverflowed flags, compared just above, already
         * agree, so two overflowed snapshots match on their top-level xids. */
        (s->subxcnt == 0 || s->suboverflowed ||
         memcmp(p->subxip, s->subxip, sizeof(TransactionId) * s->subxcnt) == 0);
}

/* The snapshot copied into a permit; false when it does not fit (not kept). */
static bool
gc_permit_snapshot_keep(GcKeyPermit *p, Snapshot s)
{
    if (p->xip == NULL)
    {
        p->xip = MemoryContextAllocExtended(TopMemoryContext,
                                            sizeof(TransactionId) * Max(GetMaxSnapshotXidCount(), 1),
                                            MCXT_ALLOC_HUGE);
        p->subxip = MemoryContextAllocExtended(TopMemoryContext,
                                               sizeof(TransactionId) * Max(GetMaxSnapshotSubxidCount(), 1),
                                               MCXT_ALLOC_HUGE);
    }
    if (s->xcnt > (uint32) GetMaxSnapshotXidCount() || s->subxcnt < 0 ||
        s->subxcnt > GetMaxSnapshotSubxidCount())
        return false;
    p->xmin = s->xmin;
    p->xmax = s->xmax;
    p->curcid = s->curcid;
    p->xcnt = s->xcnt;
    p->subxcnt = s->subxcnt;
    p->suboverflowed = s->suboverflowed;
    p->recovery = s->takenDuringRecovery;
    if (s->xcnt > 0)
        memcpy(p->xip, s->xip, sizeof(TransactionId) * s->xcnt);
    /* CopySnapshot leaves subxip NULL when the subxid array overflowed, even
     * though subxcnt stays positive: an overflowed snapshot never consults it,
     * resolving a subxid through pg_subtrans instead.  GetActiveSnapshot() hands
     * back such a copy, so read subxip only when it is actually there. */
    if (s->subxcnt > 0 && !s->suboverflowed)
        memcpy(p->subxip, s->subxip, sizeof(TransactionId) * s->subxcnt);
    return true;
}

static void
gc_permit_xact_cb(XactEvent event, void *arg)
{
    (void) event;
    (void) arg;
    gc_permits_forget();
}

/* A subtransaction rolled back takes back what it wrote, a DISABLE TRIGGER
 * or a validate among them, without moving the snapshot's command id. */
static void
gc_permit_subxact_cb(SubXactEvent event, SubTransactionId mySubid,
                     SubTransactionId parentSubid, void *arg)
{
    (void) mySubid;
    (void) parentSubid;
    (void) arg;
    if (event == SUBXACT_EVENT_ABORT_SUB)
        gc_permits_forget();
}

typedef struct GcPermitRead
{
    const GcConstraint *c;
    bool        permitted;
} GcPermitRead;

static void
gc_permit_rows(SPITupleTable *tt, uint64 n, void *arg)
{
    GcPermitRead *pr = (GcPermitRead *) arg;
    HeapTuple   tup;
    TupleDesc   td;
    bool        isnull;
    char       *recorded, *current, *label, *kind, *prop;
    int64       nprops;

    pr->permitted = false;
    if (n != 1)
        return;                 /* the constraint is not in this snapshot */
    tup = tt->vals[0];
    td = tt->tupdesc;
    {
        Datum       whole = SPI_getbinval(tup, td, 1, &isnull);

        if (isnull || !DatumGetBool(whole))
            return;             /* not known whole */
    }
    recorded = SPI_getvalue(tup, td, 2);
    current = SPI_getvalue(tup, td, 3);
    label = SPI_getvalue(tup, td, 4);
    kind = SPI_getvalue(tup, td, 5);
    nprops = DatumGetInt64(SPI_getbinval(tup, td, 6, &isnull));
    prop = SPI_getvalue(tup, td, 7);
    pr->permitted = recorded != NULL && current != NULL && strcmp(recorded, current) == 0 &&
        label != NULL && strcmp(label, pr->c->label) == 0 &&
        kind != NULL && strcmp(kind, pr->c->kind == GC_NODE_KEY ? "NODE_KEY" : "UNIQUE") == 0 &&
        nprops == 1 && prop != NULL && strcmp(prop, pr->c->props[0]) == 0;
}

/* Whether c's keys serve the active snapshot (once a statement). */
static bool
gc_key_permitted(int ci, const GcConstraint *c)
{
    Snapshot    snap = GetActiveSnapshot();
    GcKeyPermit *p;
    GcPermitRead pr;
    Oid         types[4] = {INT4OID, TEXTOID, OIDOID, TEXTARRAYOID};
    Datum       args[4];
    StringInfoData sql;
    int         i;

    if (!gc_permit_callbacks)
    {
        RegisterXactCallback(gc_permit_xact_cb, NULL);
        RegisterSubXactCallback(gc_permit_subxact_cb, NULL);
        gc_permit_callbacks = true;
    }
    if (snap->snapshot_type == SNAPSHOT_MVCC)
    {
        for (i = 0; i < GC_KEY_PERMITS; i++)
        {
            p = &gc_permits[i];
            if (p->used && p->generation == gc_generation && p->epoch == gc_permit_epoch &&
                p->ci == ci &&
                gc_permit_snapshot_is(p, snap))
                return p->permitted;
        }
    }

    initStringInfo(&sql);
    if (gc_plan_permit == NULL)
    {
        appendStringInfo(&sql,
            "SELECT d.keys_complete, d.keys_triggers, ");
        gc_proof_sql(&sql, 3, 4);
        appendStringInfo(&sql,
            ", d.label, d.kind, CAST(pg_catalog.cardinality(d.properties) AS pg_catalog.int8), "
            "d.properties[1] "
            "FROM %s d "
            "WHERE d.graph_id OPERATOR(pg_catalog.=) $1 "
            "AND d.constraint_name OPERATOR(pg_catalog.=) $2",
            pdb_ext_qualified("pdb_declared_constraints"));
    }
    args[0] = Int32GetDatum(c->graph_id);
    args[1] = CStringGetTextDatum(c->name);
    args[2] = ObjectIdGetDatum(pdb_relid("pdb_nodes"));
    args[3] = gc_key_trigger_names_array();
    pr.c = c;
    pr.permitted = false;
    gc_owner_read(&gc_plan_permit, sql.data, 4, types, args, gc_permit_rows, &pr);
    pfree(sql.data);

    p = &gc_permits[gc_permit_next];
    gc_permit_next = (gc_permit_next + 1) % GC_KEY_PERMITS;
    p->used = false;
    if (snap->snapshot_type == SNAPSHOT_MVCC && gc_permit_snapshot_keep(p, snap))
    {
        p->used = true;
        p->generation = gc_generation;
        p->epoch = gc_permit_epoch;
        p->ci = ci;
        p->permitted = pr.permitted;
    }
    return pr.permitted;
}

/*
 * The nodes holding one key of a constraint, read from the keys' primary key
 * (graph_id, key_hash, constraint_name) by an index scan under the active
 * snapshot, into an array palloc'd in the caller's context (NULL with *n_out
 * 0 when none).  Not a kept SPI plan: a generic plan prepared while the keys
 * table is empty, or its statistics say so, is a scan of the table, and a
 * load that probes once a row inside one transaction then reads every key it
 * added once a row.  false when the table or its primary key is not there.
 */
static bool
gc_probe_keys(int32 graph_id, const char *name, bytea *hash, int64 **ids_out, int *n_out)
{
    Oid         relid = pdb_relid("pdb_node_unique_keys");
    Relation    rel;
    Relation    irel;
    Oid         pk;
    ScanKeyData skey[3];
    IndexScanDesc scan;
    TupleTableSlot *slot;
    int64      *ids = NULL;
    int         n = 0, cap = 0;
    int         i;
    int         seen = 0;

    *ids_out = NULL;
    *n_out = 0;
    if (!OidIsValid(relid))
        return false;
    rel = table_open(relid, AccessShareLock);
    list_free(RelationGetIndexList(rel));       /* fills rd_pkindex */
    pk = rel->rd_pkindex;
    if (!OidIsValid(pk))
    {
        table_close(rel, AccessShareLock);
        return false;
    }
    irel = index_open(pk, AccessShareLock);
    /* The key's three columns in the index's order, whatever it is. */
    if (irel->rd_index->indnkeyatts != 3)
    {
        index_close(irel, AccessShareLock);
        table_close(rel, AccessShareLock);
        return false;
    }
    for (i = 0; i < 3; i++)
    {
        AttrNumber  col = irel->rd_index->indkey.values[i];

        if (col == 1)
            ScanKeyEntryInitialize(&skey[i], 0, i + 1, BTEqualStrategyNumber, InvalidOid,
                                   irel->rd_indcollation[i], F_INT4EQ, Int32GetDatum(graph_id));
        else if (col == 2)
            ScanKeyEntryInitialize(&skey[i], 0, i + 1, BTEqualStrategyNumber, InvalidOid,
                                   irel->rd_indcollation[i], F_TEXTEQ, CStringGetTextDatum(name));
        else if (col == 3)
            ScanKeyEntryInitialize(&skey[i], 0, i + 1, BTEqualStrategyNumber, InvalidOid,
                                   irel->rd_indcollation[i], F_BYTEAEQ, PointerGetDatum(hash));
        else
        {
            index_close(irel, AccessShareLock);
            table_close(rel, AccessShareLock);
            return false;
        }
        seen |= 1 << col;
    }
    if (seen != ((1 << 1) | (1 << 2) | (1 << 3)))
    {
        index_close(irel, AccessShareLock);
        table_close(rel, AccessShareLock);
        return false;
    }
    slot = table_slot_create(rel, NULL);
#if PG_VERSION_NUM >= 180000
    scan = index_beginscan(rel, irel, GetActiveSnapshot(), NULL, 3, 0);
#else
    scan = index_beginscan(rel, irel, GetActiveSnapshot(), 3, 0);
#endif
    index_rescan(scan, skey, 3, NULL, 0);
    while (index_getnext_slot(scan, ForwardScanDirection, slot))
    {
        bool        isnull;
        Datum       d;

        CHECK_FOR_INTERRUPTS();
        d = slot_getattr(slot, 4, &isnull);
        if (isnull)
            continue;
        if (n == cap)
        {
            cap = cap == 0 ? 4 : cap * 2;
            ids = ids == NULL ? (int64 *) palloc_extended(sizeof(int64) * cap, MCXT_ALLOC_HUGE)
                              : (int64 *) repalloc_huge(ids, sizeof(int64) * cap);
        }
        ids[n++] = DatumGetInt64(d);
    }
    index_endscan(scan);
    ExecDropSingleTupleTableSlot(slot);
    index_close(irel, AccessShareLock);
    table_close(rel, AccessShareLock);
    *ids_out = ids;
    *n_out = n;
    return true;
}

/*
 * pdb_graph_constraints_key_nodes -- the nodes of the default graph whose
 * property `key` equals the value (a string, or an integer) under a
 * uniqueness constraint or node key of `label` on that one property, read
 * from the constraint's keys under the active snapshot.  Answers false --
 * the caller then scans the label -- when plexaridb.constraint_key_lookup is
 * off, the graph is not the default one or is an external one, row security
 * restricts the graph's tables, the session writes as a replica, no such
 * constraint exists, or its keys are not known whole in this snapshot.
 * *ids_out is palloc'd in the caller's context (NULL with *n_out 0 when no
 * node holds the value).
 */
/* The default graph's keyed constraint on this one property of the label,
 * as an index into gc_list, when a lookup may use it; -1 otherwise. */
static int
gc_key_lookup_constraint(int graph_id, const char *label, const char *key, bool is_str,
                         const char *sval)
{
    int         i;

    if (!plexaridb_constraint_key_lookup || graph_id != 1 || label == NULL || key == NULL ||
        (is_str && sval == NULL) || !ActiveSnapshotSet() ||
        SessionReplicationRole == SESSION_REPLICATION_ROLE_REPLICA)
        return -1;
    gc_ensure_loaded();
    if (!gc_any_keyed)
        return -1;
    for (i = 0; i < gc_n; i++)
    {
        const GcConstraint *k = &gc_list[i];

        if (!k->is_edge && GC_KEYED(k) && k->graph_id == 1 && k->nprops == 1 &&
            strcmp(k->props[0], key) == 0 && strcmp(k->label, label) == 0)
            return i;
    }
    return -1;
}

/* The key exactly as a write makes it (gc_node_key) for a one-property value:
 * the value's canonical text, then the separator, digested. */
static bytea *
gc_value_key(bool is_str, const char *sval, int64 ival)
{
    StringInfoData canon;
    JsonbValue  v;
    bytea      *hash;

    initStringInfo(&canon);
    if (is_str)
    {
        v.type = jbvString;
        v.val.string.val = (char *) sval;
        v.val.string.len = strlen(sval);
    }
    else
    {
        v.type = jbvNumeric;
        v.val.numeric = int64_to_numeric(ival);
    }
    gc_canon_scalar(&canon, &v);
    appendStringInfoChar(&canon, '|');
    hash = gc_key_hash(canon.data, canon.len);
    pfree(canon.data);
    return hash;
}

bool
pdb_graph_constraints_key_nodes(int graph_id, const char *label, const char *key,
                                bool is_str, const char *sval, int64 ival,
                                int64 **ids_out, int *n_out)
{
    const GcConstraint *c;
    int         ci;
    bytea      *hash;
    bool        ok;

    *ids_out = NULL;
    *n_out = 0;
    /* Both answers are the default graph's, read by a caller row security
     * does not restrict. */
    if (pdb_external_graph(1) || pdb_row_security_restricts())
        return false;
    ci = gc_key_lookup_constraint(graph_id, label, key, is_str, sval);
    if (ci < 0)
        return false;
    c = &gc_list[ci];
    hash = gc_value_key(is_str, sval, ival);

    /* The store's node-keys section first: it reads no table. */
    if (graph_store_key_resolve(c->name, c->graph_id, gc_def_fingerprint(&gc_list[ci]),
                                label, (const uint8 *) VARDATA(hash), key, is_str, sval,
                                ival, ids_out, n_out))
    {
        pfree(hash);
        return true;
    }
    /* Keys in the store write no table: the label's scan answers. */
    if (c->in_store)
    {
        pfree(hash);
        return false;
    }
    gc_keys_plans_check();
    if (!gc_key_permitted(ci, c))
    {
        pfree(hash);
        return false;
    }
    ok = gc_probe_keys(c->graph_id, c->name, hash, ids_out, n_out);
    pfree(hash);
    if (!ok)
        return false;
    gc_key_lookups++;
    return true;
}

/*
 * pdb_graph_constraints_key_nodes_each -- pdb_graph_constraints_key_nodes
 * for n values of the one property, each answered as exactly one node:
 * one_out[i] is the node holding value i, 0 when none does, -1 when
 * several do.  The store's node-keys section answers the batch under one
 * view; where it cannot, each value is asked alone.  Returns false for the
 * whole batch when the lookup cannot answer, under the same conditions as
 * pdb_graph_constraints_key_nodes.
 */
bool
pdb_graph_constraints_key_nodes_each(int graph_id, const char *label, const char *key,
                                     int n, const bool *is_str, const char *const *sval,
                                     const int64 *ival, int64 *one_out)
{
    const GcConstraint *c;
    int         ci;
    uint8      *digests;
    StringInfoData canon;
    int         i;
    bool        ok;

    if (n < 1 || pdb_external_graph(1) || pdb_row_security_restricts())
        return false;
    ci = gc_key_lookup_constraint(graph_id, label, key, false, NULL);
    if (ci < 0)
        return false;
    c = &gc_list[ci];

    /* Each digest as gc_value_key makes it: the value's canonical text
     * (gc_canon_scalar's: an integer's numeral, a string by its length and
     * bytes), then the separator. */
    digests = palloc_extended((size_t) n * PDB_KEY_DIGEST_LEN, MCXT_ALLOC_HUGE);
    initStringInfo(&canon);
    for (i = 0; i < n; i++)
    {
        CHECK_FOR_INTERRUPTS();
        if (is_str[i] && sval[i] == NULL)
        {
            pfree(canon.data);
            pfree(digests);
            return false;
        }
        resetStringInfo(&canon);
        if (is_str[i])
        {
            size_t      len = strlen(sval[i]);

            appendStringInfo(&canon, "s%d:", (int) len);
            appendBinaryStringInfo(&canon, sval[i], (int) len);
        }
        else
            appendStringInfo(&canon, "n" INT64_FORMAT ";", ival[i]);
        appendStringInfoChar(&canon, '|');
        gc_sha256(canon.data, canon.len, digests + (size_t) i * PDB_KEY_DIGEST_LEN);
    }
    pfree(canon.data);

    ok = graph_store_key_resolve_each(c->name, c->graph_id, gc_def_fingerprint(&gc_list[ci]), label,
                                      key, n, digests, is_str, sval, ival, one_out);
    pfree(digests);
    if (ok)
        return true;
    if (c->in_store)
        return false;
    for (i = 0; i < n; i++)
    {
        int64      *ids = NULL;
        int         nids = 0;

        CHECK_FOR_INTERRUPTS();
        if (!pdb_graph_constraints_key_nodes(graph_id, label, key, is_str[i], sval[i],
                                             ival[i], &ids, &nids))
            return false;
        /* cppcheck-suppress nullPointerRedundantCheck ;
         * the lookup leaves ids NULL only when nids is 0, and ids[0] is read
         * only when nids is 1. */
        one_out[i] = nids == 0 ? 0 : nids == 1 ? ids[0] : -1;
        if (ids)
            pfree(ids);
    }
    return true;
}

PG_FUNCTION_INFO_V1(pdb_constraint_key_lookups);
Datum
pdb_constraint_key_lookups(PG_FUNCTION_ARGS)
{
    (void) fcinfo;
    PG_RETURN_INT64(gc_key_lookups);
}

/*
 * _pdb_graph_constraints_keys_unkept -- BEFORE INSERT, UPDATE or DELETE on
 * pdb_nodes, FOR EACH ROW, enabled for replica sessions only: a write none of
 * the key triggers sees.  It marks the node keys as no longer known whole,
 * writing that mark once a transaction (again after a savepoint that wrote
 * it rolled back).
 */
static TransactionId gc_unkept_xid = InvalidTransactionId;

/* One row's key under c, from a tuple: false when c does not apply. */
static bool
gc_tuple_key(const GcConstraint *c, HeapTuple tup, TupleDesc td, bytea **key, Jsonb **props)
{
    bool    pn, ln, gn, dn;
    Datum   p = heap_getattr(tup, gc_attnum(td, "properties"), td, &pn);
    Datum   l = heap_getattr(tup, gc_attnum(td, "node_labels"), td, &ln);
    Datum   g = heap_getattr(tup, gc_attnum(td, "graph_id"), td, &gn);
    Datum   d = heap_getattr(tup, gc_attnum(td, "in_default"), td, &dn);

    *key = NULL;
    *props = NULL;
    if (pn || !gc_applies(c, gn ? 1 : DatumGetInt32(g), dn ? true : DatumGetBool(d)) ||
        !gc_labels_hold(l, ln, c->label))
        return false;
    *props = DatumGetJsonbP(p);
    *key = gc_node_key(c, *props);
    return *key != NULL;
}

/* A replica session's row: no statement trigger fires for it, so the keys
 * it gives its node under the constraints that keep them in the store are
 * claimed here, a row at a time, as that trigger claims a statement's. */
static void
gc_store_claims_tuple(TriggerData *trig)
{
    TupleDesc   td = RelationGetDescr(trig->tg_relation);
    HeapTuple   newt = TRIGGER_FIRED_BY_UPDATE(trig->tg_event) ? trig->tg_newtuple
        : trig->tg_trigtuple;
    HeapTuple   oldt = TRIGGER_FIRED_BY_UPDATE(trig->tg_event) ? trig->tg_trigtuple : NULL;
    bool        isnull;
    int64       node_id;
    int         i;

    gc_ensure_loaded();
    if (!gc_any_keyed)
        return;
    node_id = DatumGetInt64(heap_getattr(newt, gc_attnum(td, "node_id"), td, &isnull));
    for (i = 0; i < gc_n; i++)
    {
        GcConstraint *c = &gc_list[i];
        bytea      *key, *old_key;
        Jsonb      *props, *old_props;
        GcClaimItem it;

        if (!c->in_store || !gc_tuple_key(c, newt, td, &key, &props))
            continue;
        if (oldt != NULL && gc_tuple_key(c, oldt, td, &old_key, &old_props) &&
            DatumGetInt64(heap_getattr(oldt, gc_attnum(td, "node_id"), td, &isnull)) == node_id &&
            memcmp(VARDATA(old_key), VARDATA(key), PDB_KEY_DIGEST_LEN) == 0)
            continue;               /* the key did not move */
        gc_claim_item_set(&it, c, node_id, key, props);
        gc_store_claims(c, &it, 1);
    }
}

PG_FUNCTION_INFO_V1(pdb_graph_constraints_keys_unkept);
Datum
pdb_graph_constraints_keys_unkept(PG_FUNCTION_ARGS)
{
    TriggerData *trig = (TriggerData *) fcinfo->context;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "pdb_graph_constraints_keys_unkept: not called as a trigger");
    if (!TransactionIdIsValid(gc_unkept_xid) ||
        !TransactionIdIsCurrentTransactionId(gc_unkept_xid))
    {
        StringInfoData sql;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "graph constraints: SPI_connect failed");
        initStringInfo(&sql);
        appendStringInfo(&sql,
            "UPDATE %s.pdb_declared_constraints SET keys_complete = false "
            "WHERE entity = 'node' AND kind IN ('UNIQUE', 'NODE_KEY') AND keys_complete",
            gc_schema());
        if (SPI_execute(sql.data, false, 0) != SPI_OK_UPDATE)
            elog(ERROR, "graph constraints: marking the keys incomplete failed");
        pfree(sql.data);
        SPI_finish();
        gc_unkept_xid = GetCurrentTransactionId();
    }
    if (!TRIGGER_FIRED_BY_DELETE(trig->tg_event))
        gc_store_claims_tuple(trig);
    if (TRIGGER_FIRED_BY_UPDATE(trig->tg_event))
        return PointerGetDatum(trig->tg_newtuple);
    return PointerGetDatum(trig->tg_trigtuple);
}

typedef struct GcTriggerState
{
    bool        valid;          /* every key trigger there and on for its sessions */
    bool        marker_reset;   /* the marker there but not ENABLE REPLICA */
} GcTriggerState;

static void
gc_trigger_state_rows(SPITupleTable *tt, uint64 n, void *arg)
{
    GcTriggerState *st = (GcTriggerState *) arg;
    int         seen = 0;
    uint64      r;

    st->valid = true;
    st->marker_reset = false;
    for (r = 0; r < n; r++)
    {
        char       *name = SPI_getvalue(tt->vals[r], tt->tupdesc, 1);
        char       *en = SPI_getvalue(tt->vals[r], tt->tupdesc, 2);
        bool        marker = strcmp(name, GC_UNKEPT_MARKER) == 0;

        seen++;
        if (marker && strcmp(en, "R") != 0)
        {
            st->marker_reset = true;
            st->valid = false;
        }
        else if (!marker && strcmp(en, "O") != 0 && strcmp(en, "A") != 0)
            st->valid = false;
    }
    if (seen != (int) GC_KEY_TRIGGERS)
        st->valid = false;
}

/*
 * After a build, with writers locked out: the marker enabled for replica
 * sessions again if anything reset it (ENABLE TRIGGER ALL makes it fire for
 * ordinary ones), then the constraint recorded whole with the triggers'
 * state, or not whole when a trigger that keeps the keys is missing or off.
 * The caller is connected to SPI and runs as the keys' owner.
 */
static void
gc_keys_record_whole(const GcConstraint *c)
{
    static const char *state_sql =
        "SELECT CAST(t.tgname AS pg_catalog.text), CAST(t.tgenabled AS pg_catalog.text) "
        "FROM pg_catalog.pg_trigger t WHERE t.tgrelid OPERATOR(pg_catalog.=) $1 "
        "AND CAST(t.tgname AS pg_catalog.text) OPERATOR(pg_catalog.=) ANY ($2)";
    StringInfoData sql;
    Oid         types[5] = {OIDOID, TEXTARRAYOID, INT4OID, TEXTOID, BOOLOID};
    Datum       args[5];
    GcTriggerState st;
    int         ret;

    args[0] = ObjectIdGetDatum(pdb_relid("pdb_nodes"));
    args[1] = gc_key_trigger_names_array();
    args[2] = Int32GetDatum(c->graph_id);
    args[3] = CStringGetTextDatum(c->name);

    ret = SPI_execute_with_args(state_sql, 2, types, args, NULL, false, 0);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "graph constraints: reading the key triggers failed: %d", ret);
    gc_trigger_state_rows(SPI_tuptable, SPI_processed, &st);
    if (st.marker_reset)
    {
        initStringInfo(&sql);
        appendStringInfo(&sql, "ALTER TABLE %s ENABLE REPLICA TRIGGER %s",
                         pdb_ext_qualified("pdb_nodes"), quote_identifier(GC_UNKEPT_MARKER));
        if (SPI_execute(sql.data, false, 0) != SPI_OK_UTILITY)
            elog(ERROR, "graph constraints: enabling the key marker failed");
        pfree(sql.data);
        ret = SPI_execute_with_args(state_sql, 2, types, args, NULL, false, 0);
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "graph constraints: reading the key triggers failed: %d", ret);
        gc_trigger_state_rows(SPI_tuptable, SPI_processed, &st);
    }
    args[4] = BoolGetDatum(st.valid);

    initStringInfo(&sql);
    appendStringInfo(&sql,
        "UPDATE %s SET keys_complete = $5, keys_triggers = CASE WHEN $5 THEN ",
        pdb_ext_qualified("pdb_declared_constraints"));
    gc_proof_sql(&sql, 1, 2);
    appendStringInfoString(&sql,
        " END WHERE graph_id OPERATOR(pg_catalog.=) $3 "
        "AND constraint_name OPERATOR(pg_catalog.=) $4");
    ret = SPI_execute_with_args(sql.data, 5, types, args, NULL, false, 0);
    if (ret != SPI_OK_UPDATE)
        elog(ERROR, "graph constraints: recording the keys failed: %d", ret);
    pfree(sql.data);
}

/* The keyed node constraint of the name in the graph, or an error. */
static GcConstraint *
gc_keyed_named(int graph_id, const char *name)
{
    int         i;

    gc_ensure_loaded();
    for (i = 0; i < gc_n; i++)
        if (!gc_list[i].is_edge && GC_KEYED(&gc_list[i]) &&
            gc_list[i].graph_id == graph_id && strcmp(gc_list[i].name, name) == 0)
            return &gc_list[i];
    ereport(ERROR,
            (errcode(ERRCODE_UNDEFINED_OBJECT),
             errmsg("no uniqueness constraint \"%s\" in graph %d", name, graph_id)));
    return NULL;                    /* keep the compiler quiet */
}

/*
 * One constraint's keys from the nodes, with writers locked out by the
 * caller.  Kept in the table: rebuilt, and recorded whole with the state
 * of the triggers that keep them.  Kept in the store: the table's rows of
 * the constraint removed and the nodes checked for a duplicate, the keys
 * being their values.  Raises on the first duplicate; returns how many
 * keys there are.
 *
 * arriving: for a row a restore wrote (gc_keys_arrive).  The nodes are read
 * under the latest snapshot, since a REPEATABLE READ transaction's own may be
 * older than the lock.  The keys are not recorded whole, as they are not when
 * the constraint is restored before the nodes, so that the state after a
 * restore does not depend on its order.
 */
static int64
gc_build_keys(const GcConstraint *c, bool arriving)
{
    StringInfoData sql;
    SPIPlanPtr  plan;
    Portal      portal;
    MemoryContext batch_cxt, caller;
    HTAB       *seen = NULL;
    int64       written = 0;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "graph constraints: SPI_connect failed");
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "DELETE FROM %s.pdb_node_unique_keys WHERE graph_id = %d AND constraint_name = %s",
        gc_schema(), c->graph_id, quote_literal_cstr(c->name));
    if (SPI_execute(sql.data, false, 0) != SPI_OK_DELETE)
        elog(ERROR, "graph constraints: clearing the keys failed");
    if (c->in_store)
    {
        HASHCTL     ctl;

        memset(&ctl, 0, sizeof(ctl));
        ctl.keysize = PDB_KEY_DIGEST_LEN;
        ctl.entrysize = PDB_KEY_DIGEST_LEN;
        ctl.hcxt = CurrentMemoryContext;
        seen = hash_create("pdb keys seen", 1024, &ctl, HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    }

    resetStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT node_id, properties, node_labels, graph_id, in_default "
        "FROM %s.pdb_nodes WHERE node_labels @> ARRAY[%s]::text[]",
        gc_schema(), quote_literal_cstr(c->label));
    plan = SPI_prepare(sql.data, 0, NULL);
    if (plan == NULL)
        elog(ERROR, "graph constraints: preparing the node read failed");
    if (arriving)
        PushActiveSnapshot(GetLatestSnapshot());
    portal = SPI_cursor_open(NULL, plan, NULL, NULL, arriving);
    if (arriving)
        PopActiveSnapshot(); /* the portal holds it */

    batch_cxt = AllocSetContextCreate(CurrentMemoryContext, "pdb node keys",
                                      ALLOCSET_DEFAULT_SIZES);
    for (;;)
    {
        int64  *ids;
        bytea **keys;
        int     n = 0;
        uint64  r;

        SPI_cursor_fetch(portal, true, GC_KEY_BATCH);
        if (SPI_processed == 0)
            break;
        caller = MemoryContextSwitchTo(batch_cxt);
        ids = (int64 *) palloc_extended(sizeof(int64) * SPI_processed, MCXT_ALLOC_HUGE);
        keys = (bytea **) palloc_extended(sizeof(bytea *) * SPI_processed, MCXT_ALLOC_HUGE);
        for (r = 0; r < SPI_processed; r++)
        {
            HeapTuple   tup = SPI_tuptable->vals[r];
            TupleDesc   td = SPI_tuptable->tupdesc;
            bool        idn, pn, ln, gn, dn;
            Datum       id = SPI_getbinval(tup, td, 1, &idn);
            Datum       props = SPI_getbinval(tup, td, 2, &pn);
            Datum       labels = SPI_getbinval(tup, td, 3, &ln);
            Datum       g = SPI_getbinval(tup, td, 4, &gn);
            Datum       d = SPI_getbinval(tup, td, 5, &dn);
            bytea      *key;

            CHECK_FOR_INTERRUPTS();
            if (pn || !gc_applies(c, gn ? 1 : DatumGetInt32(g), dn ? true : DatumGetBool(d)) ||
                !gc_labels_hold(labels, ln, c->label))
                continue;
            key = gc_node_key(c, DatumGetJsonbP(props));
            if (key != NULL)
            {
                ids[n] = DatumGetInt64(id);
                keys[n++] = key;
            }
        }
        MemoryContextSwitchTo(caller);
        if (seen != NULL)
        {
            int     k;

            for (k = 0; k < n; k++)
            {
                bool    found;

                (void) hash_search(seen, VARDATA(keys[k]), HASH_ENTER, &found);
                if (found)
                    gc_keys_refuse(c);
            }
        }
        else
            gc_keys_insert(c, ids, keys, n);
        written += n;
        SPI_freetuptable(SPI_tuptable);
        MemoryContextReset(batch_cxt);
    }
    SPI_cursor_close(portal);
    MemoryContextDelete(batch_cxt);     /* a child of SPI's own context */
    if (seen != NULL)
    {
        Oid         types[2] = {INT4OID, TEXTOID};
        Datum       args[2];

        hash_destroy(seen);
        args[0] = Int32GetDatum(c->graph_id);
        args[1] = CStringGetTextDatum(c->name);
        resetStringInfo(&sql);
        appendStringInfo(&sql,
            "UPDATE %s SET keys_complete = false, keys_triggers = NULL "
            "WHERE graph_id OPERATOR(pg_catalog.=) $1 "
            "AND constraint_name OPERATOR(pg_catalog.=) $2",
            pdb_ext_qualified("pdb_declared_constraints"));
        if (SPI_execute_with_args(sql.data, 2, types, args, NULL, false, 0) != SPI_OK_UPDATE)
            elog(ERROR, "graph constraints: recording the keys failed");
    }
    else if (!arriving)
        gc_keys_record_whole(c);
    pfree(sql.data);
    SPI_finish();
    return written;
}

/*
 * One constraint's keys, rebuilt from the nodes.  CREATE CONSTRAINT runs it with
 * writers locked out, so that no node is missed; pdb_graph_constraints_validate runs
 * it after a load with triggers off.  The SQL function sets row_security off, so a
 * policy raises here rather than hide a node.
 */
PG_FUNCTION_INFO_V1(pdb_graph_constraints_build_keys);
Datum
pdb_graph_constraints_build_keys(PG_FUNCTION_ARGS)
{
    int         graph_id = PG_GETARG_INT32(0);
    char       *name = text_to_cstring(PG_GETARG_TEXT_PP(1));

    (void) gc_keyed_named(graph_id, name);
    /* Every writer waits, the store's primitives and a replica session among
     * them, and so does a trigger change: the keys built here and the
     * triggers' state recorded with them hold together until the lock goes. */
    LockRelationOid(pdb_relid("pdb_nodes"), ShareRowExclusiveLock);
    PG_RETURN_INT64(gc_build_keys(gc_keyed_named(graph_id, name), false));
}

/* Can the constraint's keys live in the store: one property, and a store
 * that answers for them on its label (no built node of the label, or the
 * build's section holding the constraint). */
static bool
gc_store_home_serves(GcConstraint *c)
{
    return c->nprops == 1 &&
        graph_store_key_section_serves(c->name, c->graph_id, gc_def_fingerprint(c), c->label);
}

/* The constraint's home written, then its keys built for it. */
static int64
gc_keys_home_set(int graph_id, const char *name, bool in_store)
{
    StringInfoData sql;
    Oid         types[3] = {BOOLOID, INT4OID, TEXTOID};
    Datum       args[3];

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "graph constraints: SPI_connect failed");
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "UPDATE %s SET keys_in_store = $1 WHERE graph_id OPERATOR(pg_catalog.=) $2 "
        "AND constraint_name OPERATOR(pg_catalog.=) $3",
        pdb_ext_qualified("pdb_declared_constraints"));
    args[0] = BoolGetDatum(in_store);
    args[1] = Int32GetDatum(graph_id);
    args[2] = CStringGetTextDatum(name);
    if (SPI_execute_with_args(sql.data, 3, types, args, NULL, false, 0) != SPI_OK_UPDATE)
        elog(ERROR, "graph constraints: recording where the keys live failed");
    pfree(sql.data);
    SPI_finish();
    CommandCounterIncrement();
    gc_valid = false;               /* the cache reads the row again */
    return gc_build_keys(gc_keyed_named(graph_id, name), false);
}

/*
 * A new uniqueness constraint's keys: in the store when
 * plexaridb.constraint_keys_in_store is on and the store can answer for
 * them (gc_store_home_serves), else in the table.  CREATE CONSTRAINT runs
 * it with writers locked out.
 */
PG_FUNCTION_INFO_V1(pdb_graph_constraints_create_keys);
Datum
pdb_graph_constraints_create_keys(PG_FUNCTION_ARGS)
{
    int         graph_id = PG_GETARG_INT32(0);
    char       *name = text_to_cstring(PG_GETARG_TEXT_PP(1));
    GcConstraint *c;

    LockRelationOid(pdb_relid("pdb_nodes"), ShareRowExclusiveLock);
    c = gc_keyed_named(graph_id, name);
    PG_RETURN_INT64(gc_keys_home_set(graph_id, name,
                                     plexaridb_constraint_keys_in_store && gc_store_home_serves(c)));
}

/*
 * pdb_graph_constraint_keys_home -- move a uniqueness constraint's keys
 * between the key table and the store, with writers locked out.  Into the
 * store: the constraint of one property, the store answering for its label
 * (rebuild it first when the label is in the build and the build holds no
 * section for the constraint), the table's rows removed.  Out of it: the
 * table rebuilt from the nodes.  Either way a duplicate raises.  Returns how
 * many keys there are.
 */
PG_FUNCTION_INFO_V1(pdb_graph_constraints_keys_home);
Datum
pdb_graph_constraints_keys_home(PG_FUNCTION_ARGS)
{
    char       *name = text_to_cstring(PG_GETARG_TEXT_PP(0));
    bool        in_store = PG_GETARG_BOOL(1);
    int         graph_id = PG_GETARG_INT32(2);
    GcConstraint *c;

    if (IsolationUsesXactSnapshot())
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("a uniqueness constraint's keys are moved at READ COMMITTED")));
    LockRelationOid(pdb_relid("pdb_nodes"), ShareRowExclusiveLock);
    c = gc_keyed_named(graph_id, name);
    if (in_store && c->nprops != 1)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("constraint \"%s\" has more than one property", name),
                 errdetail("The store keeps the keys of a constraint on one property.")));
    if (in_store && !gc_store_home_serves(c))
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("the graph store's last build holds no keys of constraint \"%s\"", name),
                 errhint("Rebuild the store (pdb_graph_store_build()), then move the keys.")));
    PG_RETURN_INT64(gc_keys_home_set(graph_id, name, in_store));
}

/*
 * The entities that exist already, checked against the constraints the
 * catalog holds now.  CREATE CONSTRAINT calls this after writing its
 * catalog row, so a constraint the data breaks is refused with the
 * statement.  Each node of the label, or edge of the type, goes through
 * pdb_graph_constraints_check_row -- the triggers' own check -- with its
 * graph and its default-graph bit, read here beside the rule that uses
 * them.  The call is the aggregate's argument: in a subquery column that
 * count(*) never reads, the planner drops it, volatile or not.  The caller
 * is connected to SPI.
 */
void
pdb_graph_constraints_check_existing(bool is_edge, const char *label)
{
    StringInfoData sql;
    int         ret;

    initStringInfo(&sql);
    if (is_edge)
        appendStringInfo(&sql,
            "SELECT count(pdb_graph_constraints_check_row('edge', "
            "ARRAY[edge_type], properties, graph_id, in_default)) "
            "FROM pdb_edges WHERE edge_type = %s",
            quote_literal_cstr(label));
    else
        appendStringInfo(&sql,
            "SELECT count(pdb_graph_constraints_check_row('node', "
            "node_labels, properties, graph_id, in_default)) "
            "FROM pdb_nodes WHERE node_labels @> ARRAY[%s]::text[]",
            quote_literal_cstr(label));
    /* read_only = false: a fresh snapshot, so the check sees the catalog
     * row the caller just wrote (the statement's own snapshot predates it,
     * and the check would find no constraint). */
    ret = SPI_execute(sql.data, false, 0);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "CREATE CONSTRAINT: checking existing data failed: %d", ret);
    pfree(sql.data);
}

/*
 * pdb_graph_constraints_check_row(entity text, labels text[], props jsonb,
 * graph_id int, in_default bool) -> void
 *
 * The same check for one entity outside the triggers: the bulk loaders,
 * which write with triggers off, call it over their input before writing,
 * and CREATE CONSTRAINT uses the catalog's rows to test existing data.  For
 * an edge, labels holds its type name.
 */
PG_FUNCTION_INFO_V1(pdb_graph_constraints_check_row);
Datum
pdb_graph_constraints_check_row(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "entity");
    text       *entity = PG_GETARG_TEXT_PP(0);
    bool        is_edge = strcmp(text_to_cstring(entity), "edge") == 0;
    int         graph_id = PG_ARGISNULL(3) ? 1 : PG_GETARG_INT32(3);
    bool        in_default = PG_ARGISNULL(4) ? true : PG_GETARG_BOOL(4);

    gc_ensure_loaded();
    if (!(is_edge ? gc_any_edge : gc_any_node))
        PG_RETURN_VOID();

    if (!is_edge)
        gc_check_node_row(PG_ARGISNULL(2) ? (Datum) 0 : PG_GETARG_DATUM(2), PG_ARGISNULL(2),
                          PG_ARGISNULL(1) ? (Datum) 0 : PG_GETARG_DATUM(1), PG_ARGISNULL(1),
                          NULL, graph_id, in_default);
    else if (!PG_ARGISNULL(1))
    {
        Datum  *elems;
        bool   *enulls;
        int     nelem, k, i;
        Jsonb  *props = PG_ARGISNULL(2) ? NULL : PG_GETARG_JSONB_P(2);

        deconstruct_array(PG_GETARG_ARRAYTYPE_P(1), TEXTOID, -1, false,
                          TYPALIGN_INT, &elems, &enulls, &nelem);
        for (k = 0; k < nelem; k++)
        {
            char *type_name;

            if (enulls[k])
                continue;
            type_name = TextDatumGetCString(elems[k]);
            for (i = 0; i < gc_n; i++)
            {
                const GcConstraint *c = &gc_list[i];
                CHECK_FOR_INTERRUPTS();

                if (c->is_edge && strcmp(c->label, type_name) == 0 &&
                    gc_applies(c, graph_id, in_default))
                    gc_check_one(c, props);
            }
        }
    }
    PG_RETURN_VOID();
}

/*
 * The store's property primitives (pdb_node_props_write and _delete,
 * pdb_edge_props_write and _delete) stage a version without writing the
 * tables, so no trigger sees them: they check the entity by id here, with
 * the properties the version will carry (NULL: none), before staging.
 */
void
pdb_graph_constraints_check_node_id(int64 node_id, Jsonb *props)
{
    StringInfoData sql;
    Oid         argtypes[1] = {INT8OID};
    Datum       args[1];
    int         ret;

    /* The primitives that come here write no table, so nothing else takes this
     * lock for them, and CREATE CONSTRAINT would build its keys past them. */
    LockRelationOid(pdb_relid("pdb_nodes"), RowExclusiveLock);

    gc_ensure_loaded();
    if (!gc_any_node)
        return;
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "graph constraints: SPI_connect failed");
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT node_labels, node_type, graph_id, in_default "
        "  FROM %s.pdb_nodes WHERE node_id = $1",
        gc_schema());
    args[0] = Int64GetDatum(node_id);
    ret = SPI_execute_with_args(sql.data, 1, argtypes, args, NULL, true, 1);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "graph constraints: reading node %lld failed: %d",
             (long long) node_id, ret);
    if (SPI_processed == 1)
    {
        HeapTuple   tup = SPI_tuptable->vals[0];
        TupleDesc   td = SPI_tuptable->tupdesc;
        bool        ln, gn, dn;
        Datum       labels = SPI_getbinval(tup, td, 1, &ln);
        char       *ntype = SPI_getvalue(tup, td, 2);
        Datum       g = SPI_getbinval(tup, td, 3, &gn);
        Datum       d = SPI_getbinval(tup, td, 4, &dn);

        int         graph_id = gn ? 1 : DatumGetInt32(g);
        bool        in_default = dn ? true : DatumGetBool(d);
        int         i;

        gc_check_node_row(props ? PointerGetDatum(props) : (Datum) 0, props == NULL,
                          labels, ln, ntype, graph_id, in_default);

        /* No trigger fires for a stage: its keys are written here.  The row is read
         * first, since a key's SPI statements replace SPI_tuptable. */
        if (gc_any_keyed)
        {
            Datum   labels_copy = ln ? (Datum) 0 : PointerGetDatum(PG_DETOAST_DATUM_COPY(labels));

            for (i = 0; i < gc_n; i++)
            {
                const GcConstraint *c = &gc_list[i];
                bytea  *key;

                CHECK_FOR_INTERRUPTS();
                if (c->is_edge || !GC_KEYED(c))
                    continue;
                if (c->in_store)
                {
                    GcClaimItem it;

                    if (props == NULL || !gc_applies(c, graph_id, in_default) ||
                        !gc_labels_hold(labels_copy, ln, c->label))
                        continue;
                    key = gc_node_key(c, props);
                    if (key == NULL)
                        continue;
                    gc_claim_item_set(&it, c, node_id, key, props);
                    gc_store_claims(&gc_list[i], &it, 1);
                    continue;
                }
                gc_keys_delete(c, &node_id, 1);
                if (props == NULL || !gc_applies(c, graph_id, in_default) ||
                    !gc_labels_hold(labels_copy, ln, c->label))
                    continue;
                key = gc_node_key(c, props);
                if (key != NULL)
                {
                    CommandCounterIncrement();
                    gc_keys_insert(c, &node_id, &key, 1);
                }
            }
        }
    }
    pfree(sql.data);
    SPI_finish();
}

void
pdb_graph_constraints_check_edge_id(int64 edge_id, Jsonb *props)
{
    StringInfoData sql;
    Oid         argtypes[1] = {INT8OID};
    Datum       args[1];
    int         ret;

    gc_ensure_loaded();
    if (!gc_any_edge)
        return;
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "graph constraints: SPI_connect failed");
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT edge_type_id::int, graph_id, in_default "
        "  FROM %s.pdb_edges_topology WHERE edge_id = $1",
        gc_schema());
    args[0] = Int64GetDatum(edge_id);
    ret = SPI_execute_with_args(sql.data, 1, argtypes, args, NULL, true, 1);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "graph constraints: reading edge %lld failed: %d",
             (long long) edge_id, ret);
    if (SPI_processed == 1)
    {
        HeapTuple   tup = SPI_tuptable->vals[0];
        TupleDesc   td = SPI_tuptable->tupdesc;
        bool        tn, gn, dn;
        Datum       t = SPI_getbinval(tup, td, 1, &tn);
        Datum       g = SPI_getbinval(tup, td, 2, &gn);
        Datum       d = SPI_getbinval(tup, td, 3, &dn);

        if (!tn)
            gc_check_edge(DatumGetInt32(t), props,
                          gn ? 1 : DatumGetInt32(g), dn ? true : DatumGetBool(d));
    }
    pfree(sql.data);
    SPI_finish();
}
