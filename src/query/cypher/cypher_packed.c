/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_packed.c -- a statement's parameters in the packed form, read into
 * a jsonb.
 *
 * The Bolt server decodes a client's parameters from PackStream.  When every
 * value is a null, boolean, integer, string, list or map (and no string
 * holds a NUL), it sends them to pdb_cypher_bolt_packed in that same
 * encoding rather than as JSON text, and the jsonb is built here directly.
 * Any role can call the function, so the walk treats the bytes as hostile:
 * every count and length is checked against the bytes left before it is
 * used, nesting and the number of values are capped at the Bolt server's own
 * limits, and nothing past the top map is allowed.
 *
 * The walk is plain C with no allocation, so the fuzz harness builds it
 * alone (fuzz/fuzz_cypher_packed.c); the jsonb builder below it is the
 * backend's.
 */
#ifndef FUZZ_BUILD
#include "postgres.h"

#include "fmgr.h"
#include "mb/pg_wchar.h"
#include "miscadmin.h"
#include "utils/builtins.h"
#include "utils/jsonb.h"
#include "utils/memutils.h"
#include "utils/numeric.h"
#endif

#include "cypher_packed.h"

typedef struct PackedWalk
{
    const unsigned char *buf;
    size_t      len;
    size_t      pos;
    long        values;
    CypherPackedEmit emit;
    void       *arg;
} PackedWalk;

/* n big-endian bytes, when that many are left. */
static bool
packed_be(PackedWalk *w, int n, uint64 *out)
{
    uint64      v = 0;
    int         i;

    if (w->len - w->pos < (size_t) n)
        return false;
    for (i = 0; i < n; i++)
        v = (v << 8) | w->buf[w->pos + i];
    w->pos += n;
    *out = v;
    return true;
}

/* Well-formed UTF-8 (no overlong form, surrogate or code point past
 * U+10FFFF) with no NUL: what Rust's String and pg_verify_mbstr accept. */
static bool
packed_utf8(const unsigned char *s, size_t n)
{
    size_t      i = 0;
    size_t      j;

    while (i < n)
    {
        unsigned char c = s[i];
        size_t      k;
        unsigned char lo = 0x80, hi = 0xBF;

        if (c == 0)
            return false;
        if (c < 0x80)
        {
            i++;
            continue;
        }
        if (c >= 0xC2 && c <= 0xDF)
            k = 1;
        else if (c >= 0xE0 && c <= 0xEF)
        {
            k = 2;
            if (c == 0xE0)
                lo = 0xA0;
            else if (c == 0xED)
                hi = 0x9F;
        }
        else if (c >= 0xF0 && c <= 0xF4)
        {
            k = 3;
            if (c == 0xF0)
                lo = 0x90;
            else if (c == 0xF4)
                hi = 0x8F;
        }
        else
            return false;
        if (n - i - 1 < k || s[i + 1] < lo || s[i + 1] > hi)
            return false;
        for (j = 2; j <= k; j++)
            if (s[i + j] < 0x80 || s[i + j] > 0xBF)
                return false;
        i += k + 1;
    }
    return true;
}

static bool packed_value(PackedWalk *w, int depth, CypherPackedRole role);

static bool
packed_string(PackedWalk *w, size_t n, CypherPackedRole role)
{
    const unsigned char *s;

    if (n > w->len - w->pos || n > CYPHER_PACKED_MAX_STRING)
        return false;
    s = w->buf + w->pos;
    if (!packed_utf8(s, n))
        return false;
    w->pos += n;
    w->emit(w->arg, CYPHER_PACKED_STRING, role, 0, (const char *) s, (int) n);
    return true;
}

/* Every element takes at least a byte, a map entry two: a count beyond the
 * bytes left is refused before any element is read. */
static bool
packed_list(PackedWalk *w, uint64 n, int depth, CypherPackedRole role)
{
    uint64      i;

    if (n > w->len - w->pos)
        return false;
    w->emit(w->arg, CYPHER_PACKED_LIST, role, (int64) n, NULL, 0);
    for (i = 0; i < n; i++)
        if (!packed_value(w, depth + 1, CYPHER_PACKED_ELEM))
            return false;
    w->emit(w->arg, CYPHER_PACKED_LIST_END, role, 0, NULL, 0);
    return true;
}

static bool
packed_map(PackedWalk *w, uint64 n, int depth, CypherPackedRole role)
{
    uint64      i;

    if (n > (w->len - w->pos) / 2)
        return false;
    w->emit(w->arg, CYPHER_PACKED_MAP, role, (int64) n, NULL, 0);
    for (i = 0; i < n; i++)
    {
        size_t      at;

        /* A key: counted and nested as a value, and only a string. */
        if (depth + 1 > CYPHER_PACKED_MAX_DEPTH || ++w->values > CYPHER_PACKED_MAX_VALUES ||
            w->pos >= w->len)
            return false;
        at = w->pos;
        {
            unsigned char m = w->buf[w->pos++];
            uint64      kn;

            if (m >= 0x80 && m <= 0x8F)
                kn = m & 0x0F;
            else if (m >= 0xD0 && m <= 0xD2)
            {
                if (!packed_be(w, 1 << (m - 0xD0), &kn))
                    return false;
            }
            else
            {
                w->pos = at;
                return false;
            }
            if (!packed_string(w, (size_t) kn, CYPHER_PACKED_KEY))
                return false;
        }
        if (!packed_value(w, depth + 1, CYPHER_PACKED_VALUE))
            return false;
    }
    w->emit(w->arg, CYPHER_PACKED_MAP_END, role, 0, NULL, 0);
    return true;
}

static bool
packed_value(PackedWalk *w, int depth, CypherPackedRole role)
{
    unsigned char m;
    uint64      v;

    check_stack_depth();
    if (depth > CYPHER_PACKED_MAX_DEPTH || ++w->values > CYPHER_PACKED_MAX_VALUES ||
        w->pos >= w->len)
        return false;
    if ((w->values & 4095) == 0)
        CHECK_FOR_INTERRUPTS();
    m = w->buf[w->pos];
    if (role == CYPHER_PACKED_TOP && !((m >= 0xA0 && m <= 0xAF) || (m >= 0xD8 && m <= 0xDA)))
        return false;
    w->pos++;
    if (m <= 0x7F)
        w->emit(w->arg, CYPHER_PACKED_INT, role, (int64) m, NULL, 0);
    else if (m >= 0xF0)
        w->emit(w->arg, CYPHER_PACKED_INT, role, (int64) (int8) m, NULL, 0);
    else if (m == 0xC0)
        w->emit(w->arg, CYPHER_PACKED_NULL, role, 0, NULL, 0);
    else if (m == 0xC2 || m == 0xC3)
        w->emit(w->arg, CYPHER_PACKED_BOOL, role, m == 0xC3, NULL, 0);
    else if (m >= 0xC8 && m <= 0xCB)
    {
        int         n = 1 << (m - 0xC8);
        int64       i;

        if (!packed_be(w, n, &v))
            return false;
        if (n == 1)
            i = (int8) v;
        else if (n == 2)
            i = (int16) v;
        else if (n == 4)
            i = (int32) v;
        else
            i = (int64) v;
        w->emit(w->arg, CYPHER_PACKED_INT, role, i, NULL, 0);
    }
    else if (m >= 0x80 && m <= 0x8F)
        return packed_string(w, m & 0x0F, role);
    else if (m >= 0xD0 && m <= 0xD2)
        return packed_be(w, 1 << (m - 0xD0), &v) && packed_string(w, (size_t) v, role);
    else if (m >= 0x90 && m <= 0x9F)
        return packed_list(w, m & 0x0F, depth, role);
    else if (m >= 0xD4 && m <= 0xD6)
        return packed_be(w, 1 << (m - 0xD4), &v) && packed_list(w, v, depth, role);
    else if (m >= 0xA0 && m <= 0xAF)
        return packed_map(w, m & 0x0F, depth, role);
    else if (m >= 0xD8 && m <= 0xDA)
        return packed_be(w, 1 << (m - 0xD8), &v) && packed_map(w, v, depth, role);
    else
    {
        w->pos--;               /* a float, bytes, a structure, or no marker */
        return false;
    }
    return true;
}

bool
cypher_packed_walk(const unsigned char *buf, size_t len, CypherPackedEmit emit, void *arg,
                   size_t *bad_at)
{
    PackedWalk  w = {buf, len, 0, 0, emit, arg};
    bool        ok = packed_value(&w, 0, CYPHER_PACKED_TOP) && w.pos == len;

    *bad_at = w.pos;
    return ok;
}

#ifndef FUZZ_BUILD

/*
 * The jsonb under construction: each container's array allocated at the
 * count its marker gave, each value set in its place, and each map's pairs
 * put in jsonb's order at its end as jsonb_in's parse puts them
 * (uniqueifyJsonbObject): by key, length first, a repeated key keeping
 * the value that came last.
 */
typedef struct PackedFrame
{
    JsonbValue *cont;           /* jbvArray or jbvObject */
    int         n;              /* elements or pairs set so far */
} PackedFrame;

typedef struct PackedBuild
{
    PackedFrame stack[CYPHER_PACKED_MAX_DEPTH + 2];
    int         depth;
    JsonbValue *top;
} PackedBuild;

static int
packed_pair_cmp(const void *a, const void *b)
{
    const JsonbPair *pa = (const JsonbPair *) a;
    const JsonbPair *pb = (const JsonbPair *) b;
    int         la = pa->key.val.string.len;
    int         lb = pb->key.val.string.len;
    int         c;

    if (la != lb)
        return la < lb ? -1 : 1;
    c = memcmp(pa->key.val.string.val, pb->key.val.string.val, la);
    if (c != 0)
        return c;
    return pa->order > pb->order ? -1 : 1;  /* later first; it is kept */
}

/* The slot the next value goes in: the open container's next element, or
 * its open pair's value. */
static JsonbValue *
packed_slot(PackedBuild *b, CypherPackedRole role)
{
    PackedFrame *f;

    if (role == CYPHER_PACKED_TOP)
        return b->top;
    f = &b->stack[b->depth - 1];
    if (role == CYPHER_PACKED_ELEM)
        return &f->cont->val.array.elems[f->n++];
    return &f->cont->val.object.pairs[f->n - 1].value;
}

static void
packed_push(void *arg, CypherPackedKind kind, CypherPackedRole role, int64 ival,
            const char *s, int len)
{
    PackedBuild *b = (PackedBuild *) arg;
    JsonbValue *v;

    if (role == CYPHER_PACKED_KEY)
    {
        PackedFrame *f = &b->stack[b->depth - 1];
        JsonbPair  *p = &f->cont->val.object.pairs[f->n];

        p->key.type = jbvString;
        p->key.val.string.val = unconstify(char *, s);
        p->key.val.string.len = len;
        p->order = f->n++;
        return;
    }
    if (kind == CYPHER_PACKED_LIST_END || kind == CYPHER_PACKED_MAP_END)
    {
        JsonbValue *c = b->stack[--b->depth].cont;

        if (c->type == jbvObject && c->val.object.nPairs > 1)
        {
            JsonbPair  *pairs = c->val.object.pairs;
            int         n = c->val.object.nPairs;
            int         i;
            int         k = 0;

            qsort(pairs, n, sizeof(JsonbPair), packed_pair_cmp);
            for (i = 1; i < n; i++)
            {
                if (pairs[i].key.val.string.len == pairs[k].key.val.string.len &&
                    memcmp(pairs[i].key.val.string.val, pairs[k].key.val.string.val,
                           pairs[k].key.val.string.len) == 0)
                    continue;   /* an earlier value of the same key */
                pairs[++k] = pairs[i];
            }
            c->val.object.nPairs = k + 1;
        }
        return;
    }
    v = packed_slot(b, role);
    switch (kind)
    {
        case CYPHER_PACKED_LIST:
            v->type = jbvArray;
            v->val.array.nElems = (int) ival;
            v->val.array.rawScalar = false;
            v->val.array.elems = palloc_extended(sizeof(JsonbValue) * Max(ival, 1),
                                                 MCXT_ALLOC_HUGE);
            b->stack[b->depth].cont = v;
            b->stack[b->depth++].n = 0;
            break;
        case CYPHER_PACKED_MAP:
            v->type = jbvObject;
            v->val.object.nPairs = (int) ival;
            v->val.object.pairs = palloc_extended(sizeof(JsonbPair) * Max(ival, 1),
                                                  MCXT_ALLOC_HUGE);
            b->stack[b->depth].cont = v;
            b->stack[b->depth++].n = 0;
            break;
        case CYPHER_PACKED_NULL:
            v->type = jbvNull;
            break;
        case CYPHER_PACKED_BOOL:
            v->type = jbvBool;
            v->val.boolean = ival != 0;
            break;
        case CYPHER_PACKED_INT:
            v->type = jbvNumeric;
            v->val.numeric = int64_to_numeric(ival);
            break;
        case CYPHER_PACKED_STRING:
            v->type = jbvString;
            v->val.string.val = unconstify(char *, s);
            v->val.string.len = len;
            break;
        default:
            break;
    }
}

static void
packed_ignore(void *arg, CypherPackedKind kind, CypherPackedRole role, int64 ival,
              const char *s, int len)
{
    (void) arg;
    (void) kind;
    (void) role;
    (void) ival;
    (void) s;
    (void) len;
}

/*
 * pdb_cypher_bolt_packed(query TEXT, params BYTEA) RETURNS SETOF JSONB --
 * pdb_cypher_bolt with its parameters in the packed form.  The bytes are
 * walked twice: once to prove them, so malformed bytes raise before
 * anything is built, and once to build.  The jsonb is built in a memory
 * context of its own (freed with the transaction's memory on an error),
 * copied out, and handed to pdb_cypher_bolt in the argument's place.  A
 * NULL params runs with none.  The function raises in a database whose
 * encoding is not UTF-8: the strings are used as the bytes the Bolt
 * server sent, which only that encoding stores unchanged.
 */
extern Datum pdb_cypher_bolt(PG_FUNCTION_ARGS);

PG_FUNCTION_INFO_V1(pdb_cypher_bolt_packed);

Datum
pdb_cypher_bolt_packed(PG_FUNCTION_ARGS)
{
    if (PG_NARGS() >= 2 && !PG_ARGISNULL(1))
    {
        bytea      *raw = PG_GETARG_BYTEA_PP(1);
        MemoryContext cxt;
        MemoryContext old;
        PackedBuild *b;
        size_t      bad_at = 0;
        bool        ok;
        Jsonb      *jb = NULL;

        if (GetDatabaseEncoding() != PG_UTF8)
            ereport(ERROR,
                    (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                     errmsg("packed parameters need a UTF-8 database"),
                     errhint("Pass the parameters as jsonb to pdb_cypher_bolt.")));
        /* Prove the bytes whole first, so a refusal builds nothing. */
        if (!cypher_packed_walk((const unsigned char *) VARDATA_ANY(raw),
                                VARSIZE_ANY_EXHDR(raw), packed_ignore, NULL, &bad_at))
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("the parameters are not in the packed form"),
                     errdetail("The bytes stop being a packed map at offset %zu.", bad_at)));
        cxt = AllocSetContextCreate(CurrentMemoryContext, "packed parameters",
                                    ALLOCSET_DEFAULT_SIZES);
        old = MemoryContextSwitchTo(cxt);
        b = palloc0(sizeof(PackedBuild));
        b->top = palloc0(sizeof(JsonbValue));
        ok = cypher_packed_walk((const unsigned char *) VARDATA_ANY(raw),
                                VARSIZE_ANY_EXHDR(raw), packed_push, b, &bad_at);
        MemoryContextSwitchTo(old);
        if (!ok || b->depth != 0 || b->top->type != jbvObject)
            elog(ERROR, "packed parameters: the second walk disagreed with the first");
        jb = JsonbValueToJsonb(b->top);
        MemoryContextDelete(cxt);
        fcinfo->args[1].value = JsonbPGetDatum(jb);
        fcinfo->args[1].isnull = false;
    }
    return pdb_cypher_bolt(fcinfo);
}

#endif                          /* !FUZZ_BUILD */
