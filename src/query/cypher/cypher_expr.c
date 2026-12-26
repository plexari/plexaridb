/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_expr.c - Expression evaluator for Cypher queries
 *
 * Evaluates AST expression nodes against a row of JSONB values.
 * All values (nodes, edges, scalars) are represented as JSONB Datums.
 */

#include "postgres.h"

#include "access/xact.h"
#include "fmgr.h"
#include "executor/spi.h"
#include "utils/builtins.h"
#include "utils/jsonb.h"
#include "utils/numeric.h"
#include "common/int.h"
#include "utils/memutils.h"
#include "utils/datum.h"
#include "catalog/pg_collation_d.h"
#include "miscadmin.h"
#include "pgtime.h"                /* zone names, for ordering by instant */
#include "utils/datetime.h"
#include "utils/timestamp.h"

#include "cypher_ast.h"
#include "cypher_plan.h"
#include "cypher_exec.h"
#include "cypher_exec_helpers.h"   /* pdb_ctx_default_graph */
#include "plexaridb.h"
#include "pdb_error_codes.h"

#include <string.h>
#include <math.h>
#include <limits.h>
#include "common/unicode_norm.h"
#include "common/shortest_dec.h"
#include "mb/pg_wchar.h"

/* External: built-in function dispatcher from cypher_func.c */
extern Datum cypher_call_func(const char *func_name, Datum *args,
                              bool *arg_nulls, int nargs, bool distinct);

/* Forward declaration for mutual recursion with cypher_list_eq */
static Datum eval_binop(CypherBinOp op, Datum left, Datum right);

/* GUC variables from plexaridb.c */
extern int plexaridb_cypher_max_list_size;
extern int plexaridb_cypher_max_result_rows;
extern int plexaridb_cypher_max_datum_size_mb;
extern int plexaridb_cypher_max_expansion_depth;

/* ============================================================================
 * JSONB Scalar Construction
 * ============================================================================ */

/* A scalar's jsonb, written directly in the raw-scalar layout
 * convertToJsonb gives it: a one-element array container flagged
 * scalar, its JEntry (the first of a stride, so it carries its end
 * offset), then the value's bytes -- a string's, or a numeric's varlena
 * as stored (already int-aligned at that offset), none for a null or a
 * bool.  The same bytes JsonbValueToJsonb builds through a parse state,
 * which every property access and scalar result paid for.  Any other
 * kind takes JsonbValueToJsonb. */
Jsonb *
cypher_jsonb_from_scalar(const JsonbValue *v)
{
    uint32      dlen;
    JEntry      je;
    Size        total;
    Jsonb      *jb;
    char       *p;

    switch (v->type)
    {
        case jbvNull:
            dlen = 0;
            je = JENTRY_ISNULL;
            break;
        case jbvBool:
            dlen = 0;
            je = v->val.boolean ? JENTRY_ISBOOL_TRUE : JENTRY_ISBOOL_FALSE;
            break;
        case jbvString:
            dlen = (uint32) v->val.string.len;
            je = JENTRY_ISSTRING;
            break;
        case jbvNumeric:
            dlen = (uint32) VARSIZE_ANY(v->val.numeric);
            je = JENTRY_ISNUMERIC;
            break;
        default:
            return JsonbValueToJsonb(unconstify(JsonbValue *, v));
    }
    if (dlen > JENTRY_OFFLENMASK)
        return JsonbValueToJsonb(unconstify(JsonbValue *, v));
    je |= dlen | JENTRY_HAS_OFF;
    total = VARHDRSZ + sizeof(uint32) + sizeof(JEntry) + dlen;
    jb = (Jsonb *) palloc(total);
    SET_VARSIZE(jb, total);
    p = VARDATA(jb);
    *(uint32 *) p = 1 | JB_FARRAY | JB_FSCALAR;
    p += sizeof(uint32);
    memcpy(p, &je, sizeof(JEntry));
    p += sizeof(JEntry);
    if (dlen > 0)
        memcpy(p, v->type == jbvString ? (const void *) v->val.string.val
                                       : (const void *) v->val.numeric, dlen);
    return jb;
}

/* ----------------------------------------------------------------
 * Numbers between the evaluator's steps.  A numeric is read as a double
 * through its text (numeric_float8), and a float is written as the
 * shortest of %.15g, %.16g and %.17g that reads back exactly, then as a
 * numeric.  The memo maps a numeric's bytes to the double that read
 * gives, so a value the evaluator has just written or read is not printed
 * and parsed again.  A numeric's bytes decide its value, so an entry is
 * never stale.  Under plexaridb.jsonb_direct_verify every memo answer
 * and every float's text is compared with the text path's.
 * ---------------------------------------------------------------- */
#define NUM_MEMO_SLOTS 64
#define NUM_MEMO_MAXLEN 32

typedef struct NumMemo
{
    uint32      len;            /* 0: empty */
    char        bytes[NUM_MEMO_MAXLEN];
    double      val;
} NumMemo;

static NumMemo num_memo[NUM_MEMO_SLOTS];

/* Session-local: the number reads the memo answered, the floats written
 * from their shortest digits, and the calls made without the name walk. */
static int64 num_memo_hits = 0;
static int64 float_text_direct = 0;
static int64 func_direct_calls = 0;

void
cypher_expr_counters(int64 *memo_hits, int64 *floats_direct, int64 *direct_calls)
{
    *memo_hits = num_memo_hits;
    *floats_direct = float_text_direct;
    *direct_calls = func_direct_calls;
}

static inline NumMemo *
num_memo_slot(const char *b, uint32 len)
{
    uint64      head = 0, tail = 0;

    memcpy(&head, b, Min(len, 8));
    if (len > 8)
        memcpy(&tail, b + len - Min(len - 8, 8), Min(len - 8, 8));
    return &num_memo[((head * UINT64CONST(0x9E3779B97F4A7C15)) ^ (tail + len)) >>
                     (64 - 6) & (NUM_MEMO_SLOTS - 1)];
}

static void
num_memo_put(Numeric n, double val)
{
    const char *b = VARDATA_ANY(n);
    uint32      len = VARSIZE_ANY_EXHDR(n);
    NumMemo    *m;

    if (len == 0 || len > NUM_MEMO_MAXLEN)
        return;
    m = num_memo_slot(b, len);
    memcpy(m->bytes, b, len);
    m->len = len;
    m->val = val;
}

/* The double numeric_float8 gives for n. */
double
cypher_numeric_to_float8(Numeric n)
{
    const char *b = VARDATA_ANY(n);
    uint32      len = VARSIZE_ANY_EXHDR(n);
    double      val;

    if (len > 0 && len <= NUM_MEMO_MAXLEN)
    {
        NumMemo    *m = num_memo_slot(b, len);

        if (m->len == len && memcmp(m->bytes, b, len) == 0)
        {
            if (plexaridb_jsonb_direct_verify)
            {
                double      slow = DatumGetFloat8(DirectFunctionCall1(numeric_float8,
                                                                      NumericGetDatum(n)));

                if (memcmp(&slow, &m->val, sizeof(double)) != 0 &&
                    !(isnan(slow) && isnan(m->val)))
                    ereport(ERROR,
                            (errcode(ERRCODE_INTERNAL_ERROR),
                             errmsg("number memo differs from numeric_float8: %.17g against %.17g",
                                    m->val, slow)));
            }
            num_memo_hits++;
            return m->val;
        }
    }
    val = DatumGetFloat8(DirectFunctionCall1(numeric_float8, NumericGetDatum(n)));
    num_memo_put(n, val);
    return val;
}

Datum
cypher_make_jsonb_int(int64 val)
{
    JsonbValue jv;
    Numeric num;

    num = int64_to_numeric(val);
    jv.type = jbvNumeric;
    jv.val.numeric = num;
    /* the conversion to double rounds as the text path's parse does */
    num_memo_put(num, (double) val);

    return JsonbPGetDatum(cypher_jsonb_from_scalar(&jv));
}

/*
 * A Cypher float is a numeric with at least one fraction digit, at every
 * magnitude; an integer has none.  Every reader tells the two apart that
 * way (the numeric's text holds a '.').  A numeric keeps no fraction digit
 * through a non-negative exponent (numeric_in("1.0e+20") has scale 0), so
 * the printed text is rewritten here: a non-negative exponent is written
 * out in positional digits, and a text with no fraction gets ".0".  1e+20
 * becomes 100000000000000000000.0; 1.5e-07 keeps its exponent, whose
 * numeric has scale 8.  The digits are unchanged, so the value reads back
 * as the same double.  buf holds at least CYPHER_FLOAT_TEXT_LEN bytes.
 */
static void
float_text_mark(char *buf, size_t size)
{
    char       *e = strpbrk(buf, "eE");
    char        digits[CYPHER_FLOAT_TEXT_LEN];
    char        out[CYPHER_FLOAT_TEXT_LEN];
    int         nd = 0;
    int         int_digits = 0;
    int         exp10;
    int         i;
    char       *c;
    char       *w = out;
    bool        seen_dot = false;

    if (e == NULL)
    {
        if (strchr(buf, '.') == NULL)
            strlcat(buf, ".0", size);
        return;
    }
    exp10 = atoi(e + 1);
    if (exp10 < 0)
        return;

    /* the mantissa's digits, and how many stand before its point */
    for (c = buf; c < e; c++)
    {
        if (*c == '.')
            seen_dot = true;
        else if (*c >= '0' && *c <= '9')
        {
            digits[nd++] = *c;
            if (!seen_dot)
                int_digits++;
        }
    }
    int_digits += exp10;

    if (buf[0] == '-')
        *w++ = '-';
    for (i = 0; i < int_digits; i++)
        *w++ = i < nd ? digits[i] : '0';
    *w++ = '.';
    if (nd > int_digits)
    {
        memcpy(w, digits + int_digits, nd - int_digits);
        w += nd - int_digits;
    }
    else
        *w++ = '0';
    *w = '\0';
    Assert((size_t) (w - out) < size);
    strlcpy(buf, out, size);
}

/* The text cypher_make_jsonb_float prints: "%.*g" at the
 * least precision of 15, 16 and 17 that reads back exactly, marked as a
 * float by float_text_mark. */
static void
float_print_reparse(double val, char *buf, size_t size)
{
    int         p;

    for (p = 15; p <= 17; p++)
    {
        double      parsed;
        char       *end;

        snprintf(buf, size, "%.*g", p, val);
        parsed = strtod(buf, &end);
        if (parsed == val)
        {
            float_text_mark(buf, size);
            return;
        }
    }
    snprintf(buf, size, "%.17g", val);
    float_text_mark(buf, size);
}

/* The same text, written from the shortest exact form's digits n.
 *   - The precision is the larger of 15 and n: a p-digit print is the
 *     closest p-digit decimal, and reads back whenever some p-digit
 *     decimal does, the round-trip interval being symmetric.
 *   - The digits are the shortest form's: for n up to 15 a normal
 *     double's shortest form lies within half a unit of the 15th digit,
 *     and for 16 or 17 it is the closest such decimal, a tie rounded to
 *     even as printf rounds it.
 * Both hold below 2^53 (where no interval bound is a decimal of 16 digits
 * or fewer) away from a power of two (where the interval is lopsided) on
 * a normal double; anything else is printed and reparsed.  Either way the
 * text is then marked as a float by float_text_mark. */
static void
float_print(double val, char *buf, size_t size)
{
    char        sb[DOUBLE_SHORTEST_DECIMAL_LEN];
    char        dig[DOUBLE_SHORTEST_DECIMAL_LEN];
    int         len, i, nd = 0, dot = -1, e10 = 0, lead, n, p, exp10, e2;
    bool        neg;
    char       *w = buf;

    if (!isnormal(val) || fabs(val) >= 9007199254740992.0 ||
        fabs(frexp(val, &e2)) == 0.5)
    {
        float_print_reparse(val, buf, size);
        return;
    }
    float_text_direct++;

    /* The shortest form's digits and its decimal exponent. */
    len = double_to_shortest_decimal_buf(val, sb);
    neg = (sb[0] == '-');
    for (i = neg ? 1 : 0; i < len && sb[i] != 'e' && sb[i] != 'E'; i++)
    {
        if (sb[i] == '.')
            dot = nd;
        else
            dig[nd++] = sb[i];
    }
    if (dot < 0)
        dot = nd;
    if (i < len)
        e10 = atoi(sb + i + 1);
    for (lead = 0; lead < nd - 1 && dig[lead] == '0'; lead++)
        dot--;
    n = nd - lead;
    while (n > 1 && dig[lead + n - 1] == '0')
        n--;
    exp10 = dot + e10 - 1;      /* d1.d2... x 10^exp10 */
    p = Max(15, n);

    if (neg)
        *w++ = '-';
    if (exp10 < -4 || exp10 >= p)
    {
        /* d1[.d2...]e[+-]XX */
        *w++ = dig[lead];
        if (n > 1)
        {
            *w++ = '.';
            memcpy(w, dig + lead + 1, n - 1);
            w += n - 1;
        }
        w += sprintf(w, "e%c%02d", exp10 < 0 ? '-' : '+', abs(exp10));
    }
    else if (exp10 >= 0)
    {
        /* the integer digits, zero-padded, then any fraction */
        for (i = 0; i <= exp10; i++)
            *w++ = i < n ? dig[lead + i] : '0';
        if (n > exp10 + 1)
        {
            *w++ = '.';
            memcpy(w, dig + lead + exp10 + 1, n - exp10 - 1);
            w += n - exp10 - 1;
        }
    }
    else
    {
        /* 0.000ddd */
        *w++ = '0';
        *w++ = '.';
        for (i = 0; i < -exp10 - 1; i++)
            *w++ = '0';
        memcpy(w, dig + lead, n);
        w += n;
    }
    *w = '\0';
    Assert((size_t) (w - buf) < size);
    float_text_mark(buf, size);
}

/*
 * A float as the text SQL compares it by: the text cypher_make_jsonb_float
 * stores (float_print), so a pushed literal meets the stored decimal
 * exactly -- %g keeps six digits and %.17g writes 0.1 as
 * 0.10000000000000001, and neither equals a stored 0.1.  NaN and the
 * infinities by their numeric names.
 */
void
cypher_float_sql_text(double val, char *buf, size_t size)
{
    if (isnan(val))
        strlcpy(buf, "NaN", size);
    else if (isinf(val))
        strlcpy(buf, val > 0 ? "Infinity" : "-Infinity", size);
    else
        float_print(val, buf, size);
}

/*
 * A Cypher float as toString writes it.  Neo4j formats a float with Java's
 * Double.toString: the shortest digits that read back as the value,
 * positional when 1e-3 <= |x| < 1e7 (123456.7, 1.0, 0.001), otherwise one
 * digit before the point and an E exponent (1.0E20, 1.5E-7, 1.0E7); a
 * whole mantissa or value keeps a ".0".  NaN and the infinities are
 * Java's words.
 */
char *
cypher_float_display_text(double val)
{
    char        sb[DOUBLE_SHORTEST_DECIMAL_LEN];
    char        dig[DOUBLE_SHORTEST_DECIMAL_LEN];
    StringInfoData out;
    int         len, i, nd = 0, dot = -1, e10 = 0, lead = 0, n, exp10;
    double      mag = fabs(val);

    if (isnan(val))
        return pstrdup("NaN");
    if (isinf(val))
        return pstrdup(val > 0 ? "Infinity" : "-Infinity");
    if (val == 0.0)
        return pstrdup(signbit(val) ? "-0.0" : "0.0");

    /* the shortest form's digits and its decimal exponent */
    len = double_to_shortest_decimal_buf(val, sb);
    for (i = (sb[0] == '-') ? 1 : 0; i < len && sb[i] != 'e' && sb[i] != 'E'; i++)
    {
        if (sb[i] == '.')
            dot = nd;
        else
            dig[nd++] = sb[i];
    }
    if (dot < 0)
        dot = nd;
    if (i < len)
        e10 = atoi(sb + i + 1);
    while (lead < nd - 1 && dig[lead] == '0')
    {
        lead++;
        dot--;
    }
    n = nd - lead;
    while (n > 1 && dig[lead + n - 1] == '0')
        n--;
    exp10 = dot + e10 - 1;      /* d1.d2... x 10^exp10 */

    initStringInfo(&out);
    if (val < 0)
        appendStringInfoChar(&out, '-');
    if (mag >= 1e-3 && mag < 1e7)
    {
        if (exp10 >= 0)
        {
            for (i = 0; i <= exp10; i++)
                appendStringInfoChar(&out, i < n ? dig[lead + i] : '0');
            appendStringInfoChar(&out, '.');
            if (n > exp10 + 1)
                appendBinaryStringInfo(&out, dig + lead + exp10 + 1, n - exp10 - 1);
            else
                appendStringInfoChar(&out, '0');
        }
        else
        {
            appendStringInfoString(&out, "0.");
            for (i = 0; i < -exp10 - 1; i++)
                appendStringInfoChar(&out, '0');
            appendBinaryStringInfo(&out, dig + lead, n);
        }
    }
    else
    {
        appendStringInfoChar(&out, dig[lead]);
        appendStringInfoChar(&out, '.');
        if (n > 1)
            appendBinaryStringInfo(&out, dig + lead + 1, n - 1);
        else
            appendStringInfoChar(&out, '0');
        appendStringInfo(&out, "E%d", exp10);
    }
    return out.data;
}

/* A scalar as toString and string concatenation write it: a float (a
 * numeric with a fraction digit, or NaN or an infinity) as Neo4j writes
 * it, anything else as cypher_jsonb_to_cstring does. */
char *
cypher_jsonb_to_display_cstring(Datum jb_datum)
{
    Jsonb      *jb;
    JsonbValue  scalar;

    if (DatumGetPointer(jb_datum) == NULL)
        return NULL;
    jb = DatumGetJsonbP(jb_datum);
    if (JsonContainerIsScalar(&jb->root))
    {
        JsonbExtractScalar(&jb->root, &scalar);
        if (scalar.type == jbvNumeric &&
            (numeric_is_nan(scalar.val.numeric) ||
             numeric_is_inf(scalar.val.numeric) ||
             DatumGetInt32(DirectFunctionCall1(numeric_scale,
                                               NumericGetDatum(scalar.val.numeric))) > 0))
            return cypher_float_display_text(cypher_numeric_to_float8(scalar.val.numeric));
    }
    return cypher_jsonb_to_cstring(jb_datum);
}

/* The numeric of a float's text as float_text_mark leaves it. */
static Numeric
float_text_numeric(const char *buf)
{
    return DatumGetNumeric(DirectFunctionCall3(numeric_in,
                                               CStringGetDatum(buf),
                                               ObjectIdGetDatum(InvalidOid),
                                               Int32GetDatum(-1)));
}

/*
 * A double as the numeric a Cypher float is held as: the text float_print
 * writes (shortest digits, with a fraction digit), or PostgreSQL's numeric
 * NaN, Infinity and -Infinity.  Every numeric made from a double goes
 * through here, so a float keeps its fraction digit wherever it is made.
 */
Numeric
cypher_float_numeric(double val)
{
    char        buf[CYPHER_FLOAT_TEXT_LEN];
    Numeric     num;

    /*
     * NaN and the infinities are Cypher floats (Neo4j returns them), and
     * JSON has no number for them, so they are held as PostgreSQL's
     * numeric NaN, Infinity and -Infinity.  Comparison, sorting and the
     * float casts read the numeric, so NaN compares as IEEE says (NaN < x
     * is false, NaN <> NaN is true) and an infinity orders past every
     * finite number.  The JSONB's text shows the bare words, which is not
     * strict JSON; a property cannot store one (cypher_jsonb_refuse_nonfinite).
     */
    if (isnan(val) || isinf(val))
        return DatumGetNumeric(DirectFunctionCall3(numeric_in,
                                                   CStringGetDatum(isnan(val) ? "NaN" :
                                                                   val > 0 ? "Infinity" : "-Infinity"),
                                                   ObjectIdGetDatum(InvalidOid),
                                                   Int32GetDatum(-1)));

    /* Shortest round-trippable representation: the least precision of
     * 15, 16 and 17 whose text reparses to exactly val.  Most "nice"
     * doubles (3.14, 0.1, 1.5) round-trip at 15 digits; the awkward ones
     * need 17.  This avoids the cosmetically ugly `3.1400000000000001`
     * for values that the user wrote as `3.14`. */
    float_print(val, buf, sizeof(buf));
    if (plexaridb_jsonb_direct_verify)
    {
        char        tbuf[CYPHER_FLOAT_TEXT_LEN];

        float_print_reparse(val, tbuf, sizeof(tbuf));
        if (strcmp(buf, tbuf) != 0)
            ereport(ERROR,
                    (errcode(ERRCODE_INTERNAL_ERROR),
                     errmsg("float text \"%s\" differs from the reparse loop's \"%s\"",
                            buf, tbuf)));
    }

    num = float_text_numeric(buf);
    /* the numeric holds the text's exact value, which reads back as val;
     * a zero is left out (the numeric has no negative zero) */
    if (val != 0.0)
        num_memo_put(num, val);
    return num;
}

/*
 * A real as the numeric a Cypher float is held as: the shortest digits that
 * read back as the real (PostgreSQL's float4out digits), marked as a float
 * by float_text_mark.  Widening to a double first would print the double
 * nearest the real, 0.10000000149011612 for 0.1.  NaN and the infinities
 * are held as cypher_float_numeric holds them.
 */
Numeric
cypher_float4_numeric(float4 val)
{
    char        buf[CYPHER_FLOAT_TEXT_LEN];

    if (isnan(val) || isinf(val))
        return cypher_float_numeric((double) val);
    float_to_shortest_decimal_buf(val, buf);
    float_text_mark(buf, sizeof(buf));
    return float_text_numeric(buf);
}

Datum
cypher_make_jsonb_float(double val)
{
    JsonbValue  jv;

    jv.type = jbvNumeric;
    jv.val.numeric = cypher_float_numeric(val);
    if (isnan(val) || isinf(val))
        return JsonbPGetDatum(JsonbValueToJsonb(&jv));
    return JsonbPGetDatum(cypher_jsonb_from_scalar(&jv));
}

/*
 * A real as a Cypher float: its own shortest digits (cypher_float4_numeric),
 * so a real column reads the same through CALL, a function and the SQL
 * modules' _pdb_float_jsonb -- 0.1, not the double nearest it.
 */
Datum
cypher_make_jsonb_float4(float4 val)
{
    JsonbValue  jv;

    jv.type = jbvNumeric;
    jv.val.numeric = cypher_float4_numeric(val);
    if (isnan(val) || isinf(val))
        return JsonbPGetDatum(JsonbValueToJsonb(&jv));
    return JsonbPGetDatum(cypher_jsonb_from_scalar(&jv));
}

Datum
cypher_make_jsonb_string(const char *str)
{
    JsonbValue jv;

    jv.type = jbvString;
    jv.val.string.val = (char *) str;
    jv.val.string.len = strlen(str);

    return JsonbPGetDatum(cypher_jsonb_from_scalar(&jv));
}

/* File-scope singletons so cypher_jsonb_to_bool can pointer-compare for
 * the fast path.  Lazily built in TopMemoryContext on first use. */
static Datum cypher_cached_true = (Datum) 0;
static Datum cypher_cached_false = (Datum) 0;

Datum
cypher_make_jsonb_bool(bool val)
{
    /* Singleton cache: both JSONB bool values are immutable (no
     * caller pfrees them, comparisons read-only), and this call
     * happens millions of times during filter / comparison eval.  Build
     * each once in TopMemoryContext and return the cached Datum. */
    if (val ? (DatumGetPointer(cypher_cached_true) == NULL)
            : (DatumGetPointer(cypher_cached_false) == NULL))
    {
        MemoryContext old = MemoryContextSwitchTo(TopMemoryContext);
        JsonbValue jv;
        Datum d;
        jv.type = jbvBool;
        jv.val.boolean = val;
        d = JsonbPGetDatum(JsonbValueToJsonb(&jv));
        MemoryContextSwitchTo(old);
        if (val)
            cypher_cached_true = d;
        else
            cypher_cached_false = d;
    }
    return val ? cypher_cached_true : cypher_cached_false;
}

Datum
cypher_make_jsonb_array(Datum *elems, int n)
{
    JsonbParseState *ps = NULL;
    JsonbValue *result;
    int i;

    pushJsonbValue(&ps, WJB_BEGIN_ARRAY, NULL);
    for (i = 0; i < n; i++)
    {
        Jsonb      *elem = DatumGetJsonbP(elems[i]);
        JsonbValue  scalar;

        if (JsonContainerIsScalar(&elem->root))
        {
            JsonbExtractScalar(&elem->root, &scalar);
            pushJsonbValue(&ps, WJB_ELEM, &scalar);
        }
        else
        {
            JsonbValue bval;
            bval.type = jbvBinary;
            bval.val.binary.data = &elem->root;
            bval.val.binary.len = VARSIZE(elem) - VARHDRSZ;
            pushJsonbValue(&ps, WJB_ELEM, &bval);
        }
    }
    result = pushJsonbValue(&ps, WJB_END_ARRAY, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

Datum
cypher_make_jsonb_null(void)
{
    JsonbValue jv;

    jv.type = jbvNull;

    return JsonbPGetDatum(cypher_jsonb_from_scalar(&jv));
}

/*
 * Return a human-readable Cypher type name for a JSONB datum.
 * Used in error messages to give users actionable type information.
 */
const char *
cypher_jsonb_type_name(Datum jb_datum)
{
    Jsonb      *jb;
    JsonbValue  scalar;

    if (DatumGetPointer(jb_datum) == NULL)
        return "NULL";

    jb = DatumGetJsonbP(jb_datum);

    if (JsonContainerIsScalar(&jb->root))
    {
        JsonbExtractScalar(&jb->root, &scalar);
        switch (scalar.type)
        {
            case jbvNull:    return "NULL";
            case jbvString:  return "STRING";
            case jbvNumeric: return "NUMBER";
            case jbvBool:    return "BOOLEAN";
            default:         return "UNKNOWN";
        }
    }

    if (JsonContainerIsArray(&jb->root))
    {
        /* Bare arrays are always LIST.  Paths are produced wrapped as
         * {"_path": [...]} by path-construction sites — see
         * cypher_make_path_jsonb.  A literal `[n, r, m]` is a LIST
         * even though its shape resembles a path (Return2 [12]). */
        return "LIST";
    }

    if (JsonContainerIsObject(&jb->root))
    {
        /* Distinguish wrapped-paths, nodes, edges, and plain maps */
        JsonbValue key;
        key.type = jbvString;

        key.val.string.val = "_path";
        key.val.string.len = 5;
        if (findJsonbValueFromContainer(&jb->root, JB_FOBJECT, &key))
            return "PATH";

        key.val.string.val = PDB_KEY_SYS_LABELS;
        key.val.string.len = 7;
        if (findJsonbValueFromContainer(&jb->root, JB_FOBJECT, &key))
            return "NODE";

        key.val.string.val = PDB_KEY_SYS_TYPE;
        key.val.string.len = 5;
        if (findJsonbValueFromContainer(&jb->root, JB_FOBJECT, &key))
            return "RELATIONSHIP";

        return "MAP";
    }

    return "UNKNOWN";
}

/*
 * Return a short string preview of a JSONB value for error messages.
 * Truncates at 60 chars with "..." suffix if longer.
 */
static char *
cypher_jsonb_preview(Datum jb_datum)
{
    char *full;
    char *preview;

    if (DatumGetPointer(jb_datum) == NULL)
        return pstrdup("null");

    full = JsonbToCString(NULL,
                          &((Jsonb *)DatumGetPointer(jb_datum))->root,
                          VARSIZE(DatumGetPointer(jb_datum)));
    if (strlen(full) <= 60)
        return full;

    preview = palloc(64);
    memcpy(preview, full, 57);
    memcpy(preview + 57, "...", 4);  /* includes '\0' */
    pfree(full);
    return preview;
}

/* ============================================================================
 * JSONB Extraction Helpers
 * ============================================================================ */

/* Fast-path: extract an int64 from a JSONB object's numeric field
 * without allocating an intermediate Jsonb.  Many hot-path callers
 * (`_id`, `_start`, `_end` extraction) only want the integer value,
 * not a Jsonb-wrapped numeric.  Returns true on success and writes
 * to *out; false if the field is missing or non-numeric. */
bool
cypher_jsonb_get_field_int64(Datum jb_datum, const char *fieldname,
                             int64 *out)
{
    Jsonb      *jb;
    JsonbValue  key;
    JsonbValue *result;

    if (DatumGetPointer(jb_datum) == NULL)
        return false;

    jb = DatumGetJsonbP(jb_datum);
    if (!JsonContainerIsObject(&jb->root))
        return false;

    key.type = jbvString;
    key.val.string.val = (char *) fieldname;
    key.val.string.len = (int) strlen(fieldname);

    result = findJsonbValueFromContainer(&jb->root, JB_FOBJECT, &key);
    if (result == NULL || result->type != jbvNumeric)
        return false;

    /* Numeric → int64 directly without going through float8. */
    *out = DatumGetInt64(DirectFunctionCall1(
        numeric_int8, NumericGetDatum(result->val.numeric)));
    return true;
}

/* Extract a field from a JSONB object, returns (Datum) 0 if not found */
Datum
cypher_jsonb_get_field(Datum jb_datum, const char *fieldname)
{
    Jsonb      *jb;
    JsonbValue  key;
    JsonbValue *result;

    if (DatumGetPointer(jb_datum) == NULL)
        return (Datum) 0;

    jb = DatumGetJsonbP(jb_datum);

    if (!JsonContainerIsObject(&jb->root))
        return (Datum) 0;

    key.type = jbvString;
    key.val.string.val = (char *) fieldname;
    key.val.string.len = strlen(fieldname);

    result = findJsonbValueFromContainer(&jb->root, JB_FOBJECT, &key);
    if (result == NULL)
        return (Datum) 0;

    return JsonbPGetDatum(cypher_jsonb_from_scalar(result));
}

/* Check if a JSONB datum represents null: absent ((Datum) 0) or a stored
 * JSON null, which behaves exactly like a missing value.  A raw scalar is a
 * one-element pseudo-array, so its entry's type is read directly -- no
 * iterator, no allocation: the row hash and equality call this per slot. */
bool
cypher_jsonb_is_null_value(Datum jb_datum)
{
    Jsonb      *jb;

    if (DatumGetPointer(jb_datum) == NULL)
        return true;

    jb = DatumGetJsonbP(jb_datum);

    return JsonContainerIsScalar(&jb->root) &&
           JBE_ISNULL(jb->root.children[0]);
}

/* Extract a float8 from a JSONB numeric value */
double
cypher_jsonb_to_float8(Datum jb_datum)
{
    Jsonb      *jb;
    JsonbValue  scalar;

    if (DatumGetPointer(jb_datum) == NULL)
        return 0.0;

    jb = DatumGetJsonbP(jb_datum);

    if (JsonContainerIsScalar(&jb->root))
    {
        JsonbExtractScalar(&jb->root, &scalar);
        if (scalar.type == jbvNumeric)
        {
            return cypher_numeric_to_float8(scalar.val.numeric);
        }
        if (scalar.type == jbvBool)
            return scalar.val.boolean ? 1.0 : 0.0;
    }

    return 0.0;
}

/*
 * The int64 a numeric names: an integral one (display scale 0) exactly, by
 * numeric_int8, with its out-of-range error past int64; any other the
 * truncated float8 value, as a cast of cypher_numeric_to_float8 answers.
 * A double holds every integer only up to 2^53, so an id or an integer
 * argument read through float8 past it names a neighbouring value.
 */
int64
cypher_numeric_to_int64(Numeric n)
{
    double      d;

    if (!numeric_is_nan(n) && !numeric_is_inf(n) &&
        DatumGetInt32(DirectFunctionCall1(numeric_scale, NumericGetDatum(n))) == 0)
        return DatumGetInt64(DirectFunctionCall1(numeric_int8, NumericGetDatum(n)));

    /* A fraction, NaN or infinity: the float8 value, truncated. */
    d = cypher_numeric_to_float8(n);
    return cypher_float8_to_int64(d);
}

/*
 * A double truncated toward zero to int64, as Java's (long) cast does:
 * past int64 it is the nearest bound, NaN is 0.  A C cast of a double out
 * of range is undefined.
 */
int64
cypher_float8_to_int64(double d)
{
    if (isnan(d))
        return 0;
    if (d >= 9223372036854775808.0)
        return PG_INT64_MAX;
    if (d < -9223372036854775808.0)
        return PG_INT64_MIN;
    return (int64) d;
}

/*
 * The int64 a number names, for toInteger: an integer exactly, a float
 * truncated toward zero.  CYPHER_INT_RANGE when it does not fit int64
 * (NaN and infinity included): no int64 is the answer, and none is made up.
 */
CypherIntConv
cypher_numeric_to_int64_checked(Numeric n, int64 *out)
{
    JsonbValue  v;
    double      d;

    v.type = jbvNumeric;
    v.val.numeric = n;
    if (cypher_jsonb_exact_int64(JsonbPGetDatum(JsonbValueToJsonb(&v)), out))
        return CYPHER_INT_OK;
    if (numeric_is_nan(n) || numeric_is_inf(n))
        return CYPHER_INT_RANGE;
    d = cypher_numeric_to_float8(n);
    if (!(d > -9223372036854775809.0 && d < 9223372036854775808.0))
        return CYPHER_INT_RANGE;
    *out = cypher_float8_to_int64(d);
    return CYPHER_INT_OK;
}

/*
 * The int64 a string names, for toInteger and a cast to an integer type:
 * an integer's digits exactly (past 2^53 a double names a neighbour), a
 * number in any other form truncated toward zero.  CYPHER_INT_NOT_A_NUMBER
 * when the string is no number, CYPHER_INT_RANGE when the number does not
 * fit int64.  Surrounding whitespace is allowed.
 */
CypherIntConv
cypher_cstring_to_int64(const char *s, int64 *out)
{
    char       *end;
    long long   ll;
    double      d;

    while (*s == ' ' || *s == '\t')
        s++;
    errno = 0;
    ll = strtoll(s, &end, 10);
    if (end != s)
    {
        const char *rest = end;

        while (*rest == ' ' || *rest == '\t')
            rest++;
        if (*rest == '\0')
        {
            if (errno == ERANGE)
                return CYPHER_INT_RANGE;
            *out = (int64) ll;
            return CYPHER_INT_OK;
        }
    }
    d = strtod(s, &end);
    if (end == s)
        return CYPHER_INT_NOT_A_NUMBER;
    while (*end == ' ' || *end == '\t')
        end++;
    if (*end != '\0' || isnan(d))
        return CYPHER_INT_NOT_A_NUMBER;
    if (!(d > -9223372036854775809.0 && d < 9223372036854775808.0))
        return CYPHER_INT_RANGE;
    *out = cypher_float8_to_int64(d);
    return CYPHER_INT_OK;
}

/* The int64 a JSONB scalar names (cypher_numeric_to_int64); a boolean is 1
 * or 0, and anything else 0, as cypher_jsonb_to_float8 answers. */
int64
cypher_jsonb_to_int64(Datum jb_datum)
{
    Jsonb      *jb;
    JsonbValue  scalar;

    if (DatumGetPointer(jb_datum) == NULL)
        return 0;
    jb = DatumGetJsonbP(jb_datum);
    if (JsonContainerIsScalar(&jb->root))
    {
        JsonbExtractScalar(&jb->root, &scalar);
        if (scalar.type == jbvNumeric)
            return cypher_numeric_to_int64(scalar.val.numeric);
        if (scalar.type == jbvBool)
            return scalar.val.boolean ? 1 : 0;
    }
    return 0;
}

/* Extract a C string from a JSONB string value (palloc'd) */
char *
cypher_jsonb_to_cstring(Datum jb_datum)
{
    Jsonb      *jb;
    JsonbValue  scalar;

    if (DatumGetPointer(jb_datum) == NULL)
        return NULL;

    jb = DatumGetJsonbP(jb_datum);

    /* Guard against OOM from detoasting very large JSONB values */
    if (plexaridb_cypher_max_datum_size_mb > 0)
    {
        Size datum_size = VARSIZE_ANY(jb);
        Size limit = (Size) plexaridb_cypher_max_datum_size_mb * 1024UL * 1024UL;

        if (datum_size > limit)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("property value size (%zu MB) exceeds "
                            "plexaridb.cypher_max_datum_size_mb (%d MB)",
                            datum_size / (1024 * 1024),
                            plexaridb_cypher_max_datum_size_mb),
                     PDB_ERRDETAIL(PDB_ERR_LIMIT_DATUM_SIZE),
                     errhint("Reduce property size or increase "
                             "plexaridb.cypher_max_datum_size_mb.")));
    }

    if (JsonContainerIsScalar(&jb->root))
    {
        JsonbExtractScalar(&jb->root, &scalar);
        if (scalar.type == jbvString)
        {
            char *result = palloc(scalar.val.string.len + 1);
            memcpy(result, scalar.val.string.val, scalar.val.string.len);
            result[scalar.val.string.len] = '\0';
            return result;
        }
        if (scalar.type == jbvNumeric)
        {
            return DatumGetCString(
                DirectFunctionCall1(numeric_out,
                                    NumericGetDatum(scalar.val.numeric)));
        }
        if (scalar.type == jbvBool)
            return pstrdup(scalar.val.boolean ? "true" : "false");
        if (scalar.type == jbvNull)
            return NULL;
    }

    /* For objects/arrays, use JSONB output function */
    return DatumGetCString(DirectFunctionCall1(jsonb_out, jb_datum));
}

/* Type-strict boolean check used by AND/OR/XOR/NOT.  Per Cypher spec
 * these operators only accept BOOLEAN or NULL operands; anything else
 * is a type error.  Returns true when the operand is acceptable
 * (boolean or null); raises ERROR otherwise.  Raised at runtime
 * with "syntaxerror"-tagged messaging so callers (e.g. TCK matchers)
 * see it as a SyntaxError-class diagnostic — matching Cypher's spec
 * which classifies these as compile-time SyntaxErrors. */
static void
cypher_require_boolean_operand(Datum jb_datum, const char *op_label)
{
    Jsonb      *jb;
    JsonbValue  scalar;

    if (DatumGetPointer(jb_datum) == NULL)
        return;
    jb = DatumGetJsonbP(jb_datum);
    if (JsonContainerIsScalar(&jb->root))
    {
        JsonbExtractScalar(&jb->root, &scalar);
        if (scalar.type == jbvBool || scalar.type == jbvNull)
            return;
    }
    ereport(ERROR,
            (errcode(ERRCODE_DATATYPE_MISMATCH),
             errmsg("cypher SyntaxError: InvalidArgumentType — "
                    "operator %s expects BOOLEAN or NULL, got %s",
                    op_label, cypher_jsonb_type_name(jb_datum))));
}

/* Extract a boolean from a JSONB value */
bool
cypher_jsonb_to_bool(Datum jb_datum)
{
    Jsonb      *jb;
    JsonbValue  scalar;

    if (DatumGetPointer(jb_datum) == NULL)
        return false;

    /* Singleton fast path: most filter/comparison results are these
     * exact pointers (from cypher_make_jsonb_bool's cache).  Compare
     * by pointer to skip the scalar-extract dance entirely. */
    if (jb_datum == cypher_cached_true)
        return true;
    if (jb_datum == cypher_cached_false)
        return false;

    jb = DatumGetJsonbP(jb_datum);

    if (JsonContainerIsScalar(&jb->root))
    {
        JsonbExtractScalar(&jb->root, &scalar);
        if (scalar.type == jbvBool)
            return scalar.val.boolean;
        if (scalar.type == jbvNull)
            return false;
        if (scalar.type == jbvNumeric)
        {
            double d = cypher_numeric_to_float8(scalar.val.numeric);
            return d != 0.0;
        }
        /* Non-null string/object/array is truthy */
        return true;
    }

    /* Non-scalar JSONB (object/array) is truthy */
    return true;
}

/*
 * The truth of a value standing as a predicate -- a WHERE, a CASE WHEN, a
 * list quantifier's or comprehension's WHERE, a walk's or a subquery's
 * filter.  A boolean is itself; null (or no value) is not true, so the row
 * is dropped or the branch not taken; anything else is Cypher's type
 * error, the one NOT, AND, OR and XOR raise for such an operand.  No
 * truthiness: the string "true", the number 1 and the list [1] are not
 * predicates.  Every predicate reads its value here
 * (check-predicate-boolean.sh).
 */
bool
cypher_predicate_bool(Datum jb_datum)
{
    Jsonb      *jb;
    JsonbValue  scalar;

    if (DatumGetPointer(jb_datum) == NULL)
        return false;
    if (jb_datum == cypher_cached_true)
        return true;
    if (jb_datum == cypher_cached_false)
        return false;
    jb = DatumGetJsonbP(jb_datum);
    if (JsonContainerIsScalar(&jb->root))
    {
        JsonbExtractScalar(&jb->root, &scalar);
        if (scalar.type == jbvBool)
            return scalar.val.boolean;
        if (scalar.type == jbvNull)
            return false;
    }
    ereport(ERROR,
            (errcode(ERRCODE_DATATYPE_MISMATCH),
             errmsg("cypher SyntaxError: InvalidArgumentType — "
                    "a predicate expects BOOLEAN or NULL, got %s",
                    cypher_jsonb_type_name(jb_datum))));
    return false;               /* not reached */
}

/* ============================================================================
 * JSONB Type-Aware Comparison (Cypher ordering semantics)
 *
 * Cypher type ordering, ascending: MAP < NODE < REL < LIST < PATH <
 * STRING < BOOL < NUMBER < NULL (see cypher_jsonb_type_order).  Within
 * one type: natural ordering (element-wise for lists).
 * ============================================================================ */

/* Return type order for Cypher comparison semantics.
 *
 * Cypher TCK orders ASC as: MAP < NODE < REL < LIST < PATH < STRING <
 * BOOL < NUMBER < NaN < NULL.  Sub-bucket the containers so the
 * relative ordering matches.
 *
 *   10 = MAP (plain object, no graph sentinels)
 *   11 = NODE (object with _labels)
 *   12 = REL  (object with _type)
 *   13 = LIST (array, non-scalar)
 *   14 = PATH (array of objects with graph sentinels)
 *   20 = STRING
 *   30 = BOOL
 *   40 = NUMBER
 *   90 = NULL (sorts last)
 *
 * The container buckets (10-14) are identified by checking whether the
 * value is a JSONB container (object or array, but not a scalar
 * pseudo-array) and probing for graph sentinels; higher buckets are
 * scalars. */
static int
cypher_jsonb_type_order(Datum jb_datum)
{
    Jsonb      *jb;
    JsonbValue  scalar;

    if (DatumGetPointer(jb_datum) == NULL)
        return 90;  /* NULL sorts last */

    jb = DatumGetJsonbP(jb_datum);

    if (JsonContainerIsScalar(&jb->root))
    {
        JsonbExtractScalar(&jb->root, &scalar);
        switch (scalar.type)
        {
            case jbvNull:    return 90;
            case jbvString:  return 20;
            case jbvBool:    return 30;
            case jbvNumeric: return 40;
            default:         return 10;
        }
    }

    if (JsonContainerIsObject(&jb->root))
    {
        JsonbValue key;
        key.type = jbvString;
        key.val.string.val = "_path";
        key.val.string.len = 5;
        if (findJsonbValueFromContainer(&jb->root, JB_FOBJECT, &key))
            return 14;  /* PATH (wrapped) */
        key.val.string.val = PDB_KEY_SYS_LABELS;
        key.val.string.len = 7;
        if (findJsonbValueFromContainer(&jb->root, JB_FOBJECT, &key))
            return 11;  /* NODE */
        key.val.string.val = PDB_KEY_SYS_TYPE;
        key.val.string.len = 5;
        if (findJsonbValueFromContainer(&jb->root, JB_FOBJECT, &key))
            return 12;  /* REL */
        return 10;  /* plain MAP */
    }

    if (JsonContainerIsArray(&jb->root))
    {
        /* Bare arrays are LIST.  Paths come wrapped as {"_path": [...]}
         * which falls in the object branch below. */
        return 13;
    }

    return 10;  /* fallback */
}

/*
 * Compare two JSONB values using Cypher ordering semantics.
 * Returns -1, 0, or 1 like strcmp.
 *
 * Type ordering: by cypher_jsonb_type_order's buckets, NULL last.
 * Within type:
 *   BOOL:   false < true
 *   NUMBER: numeric comparison
 *   STRING: strcmp
 *   LIST:   element-wise comparison (shorter list is less if prefix-equal)
 *   MAP:    temporal values component by component, any other map by
 *           PostgreSQL's jsonb_cmp (deterministic canonical ordering)
 */
/*
 * The offset east of UTC, in seconds, of a temporal map's "timezone" at the
 * given local date and time, for ordering zoned values by instant.  No zone,
 * 'Z' and an offset ('+HH:MM', '-HH:MM', '+HH:MM:SS') are read directly.  A
 * zone name ('Europe/Berlin') is looked up in the time zone database and its
 * offset taken at that local time, daylight saving included; a value with
 * no date (a time) takes the offset the zone has on the current
 * transaction's date.  A name the database does not know raises an error:
 * no instant can be placed for it.
 */
static int
cypher_temporal_tz_offset(Datum d, bool has_date, int year, int month, int day,
                          int hour, int minute, int second)
{
    Datum tz_d = cypher_jsonb_get_field(d, "timezone");
    char *s;
    int off = 0;

    if (DatumGetPointer(tz_d) == NULL || cypher_jsonb_is_null_value(tz_d))
        return 0;
    s = cypher_jsonb_to_cstring(tz_d);
    if (s == NULL)
        return 0;
    if (s[0] == '+' || s[0] == '-')
    {
        int hh = 0, mm = 0, ss = 0;
        int sgn = (s[0] == '-') ? -1 : 1;

        (void) sscanf(s + 1, "%d:%d:%d", &hh, &mm, &ss);
        off = sgn * (hh * 3600 + mm * 60 + ss);
    }
    else if (s[0] != '\0' && strcmp(s, "Z") != 0)
    {
        pg_tz *tz = pg_tzset(s);
        struct pg_tm tm;

        if (tz == NULL)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("time zone \"%s\" is not recognized", s),
                     errdetail("A zoned temporal value is compared by its instant, "
                               "which needs the zone's offset.")));
        memset(&tm, 0, sizeof(tm));
        if (has_date)
        {
            tm.tm_year = year;
            tm.tm_mon = month;
            tm.tm_mday = day;
        }
        else
        {
            struct pg_tm now;
            fsec_t fsec;

            if (timestamp2tm(GetCurrentTransactionStartTimestamp(), NULL, &now,
                             &fsec, NULL, NULL) != 0)
                ereport(ERROR,
                        (errcode(ERRCODE_DATETIME_VALUE_OUT_OF_RANGE),
                         errmsg("timestamp out of range")));
            tm.tm_year = now.tm_year;
            tm.tm_mon = now.tm_mon;
            tm.tm_mday = now.tm_mday;
        }
        tm.tm_hour = hour;
        tm.tm_min = minute;
        tm.tm_sec = second;
        /* PostgreSQL counts the offset west of UTC. */
        off = -DetermineTimeZoneOffset(&tm, tz);
    }
    pfree(s);
    return off;
}

int
cypher_jsonb_compare(Datum a, Datum b)
{
    int type_a, type_b;
    Jsonb *ja, *jb;
    JsonbValue sa, sb;

    /* NULLs sort *after* everything else per Cypher spec.  Equal
     * NULLs are still equal; otherwise NULL > any concrete value.
     * This is a total order suitable for ORDER BY. */
    bool a_null = (DatumGetPointer(a) == NULL) || cypher_jsonb_is_null_value(a);
    bool b_null = (DatumGetPointer(b) == NULL) || cypher_jsonb_is_null_value(b);

    check_stack_depth();

    if (a_null && b_null) return 0;
    if (a_null) return 1;
    if (b_null) return -1;

    /* Hot path: when both sides are scalar Numerics (common for
     * ORDER BY n.id and similar integer-column sorts), extract the
     * JsonbValues once and dispatch directly to numeric_cmp.  Skips
     * the cypher_jsonb_type_order pair (which would re-extract both
     * scalars only to return a bucket integer). */
    ja = DatumGetJsonbP(a);
    jb = DatumGetJsonbP(b);
    if (JsonContainerIsScalar(&ja->root) && JsonContainerIsScalar(&jb->root))
    {
        JsonbExtractScalar(&ja->root, &sa);
        JsonbExtractScalar(&jb->root, &sb);
        if (sa.type == jbvNumeric && sb.type == jbvNumeric)
        {
            int ncmp = DatumGetInt32(DirectFunctionCall2(numeric_cmp,
                            NumericGetDatum(sa.val.numeric),
                            NumericGetDatum(sb.val.numeric)));
            return (ncmp < 0) ? -1 : (ncmp > 0) ? 1 : 0;
        }
        if (sa.type == jbvString && sb.type == jbvString)
        {
            int cmp = memcmp(sa.val.string.val, sb.val.string.val,
                             Min(sa.val.string.len, sb.val.string.len));
            if (cmp != 0) return (cmp < 0) ? -1 : 1;
            if (sa.val.string.len < sb.val.string.len) return -1;
            if (sa.val.string.len > sb.val.string.len) return 1;
            return 0;
        }
        if (sa.type == jbvBool && sb.type == jbvBool)
        {
            if (sa.val.boolean == sb.val.boolean) return 0;
            return sa.val.boolean ? 1 : -1;
        }
        /* Mixed scalar types or non-trivial scalars: fall through to
         * the type-order path below. */
    }

    type_a = cypher_jsonb_type_order(a);
    type_b = cypher_jsonb_type_order(b);

    /* Different types: order by type */
    if (type_a != type_b)
        return (type_a < type_b) ? -1 : 1;

    /* Same type comparisons.  Buckets: 10=MAP, 11=NODE, 12=REL,
     * 13=LIST, 14=PATH, 20=STRING, 30=BOOL, 40=NUMBER, 90=NULL. */
    if (type_a == 30)
    {
        JsonbExtractScalar(&ja->root, &sa);
        JsonbExtractScalar(&jb->root, &sb);
        if (sa.val.boolean == sb.val.boolean) return 0;
        return sa.val.boolean ? 1 : -1;  /* false < true */
    }
    if (type_a == 40)
    {
        JsonbExtractScalar(&ja->root, &sa);
        JsonbExtractScalar(&jb->root, &sb);
        {
            int ncmp = DatumGetInt32(DirectFunctionCall2(numeric_cmp,
                            NumericGetDatum(sa.val.numeric),
                            NumericGetDatum(sb.val.numeric)));
            return (ncmp < 0) ? -1 : (ncmp > 0) ? 1 : 0;
        }
    }
    if (type_a == 20)
    {
        int cmp;
        JsonbExtractScalar(&ja->root, &sa);
        JsonbExtractScalar(&jb->root, &sb);
        cmp = memcmp(sa.val.string.val, sb.val.string.val,
                     Min(sa.val.string.len, sb.val.string.len));
        if (cmp != 0) return (cmp < 0) ? -1 : 1;
        if (sa.val.string.len < sb.val.string.len) return -1;
        if (sa.val.string.len > sb.val.string.len) return 1;
        return 0;
    }
    /* Container types (LIST/PATH = arrays, MAP/NODE/REL = objects) */
    if (JsonContainerIsArray(&ja->root) && JsonContainerIsArray(&jb->root) &&
        !JsonContainerIsScalar(&ja->root) && !JsonContainerIsScalar(&jb->root))
    {
        JsonbIterator *ita, *itb;
        JsonbIteratorToken toka, tokb;
        JsonbValue va, vb;

        ita = JsonbIteratorInit(&ja->root);
        itb = JsonbIteratorInit(&jb->root);

        toka = JsonbIteratorNext(&ita, &va, true);
        tokb = JsonbIteratorNext(&itb, &vb, true);
        (void) toka;
        (void) tokb;

        for (;;)
        {
            int elem_cmp;
            Datum da, db;

            toka = JsonbIteratorNext(&ita, &va, true);
            tokb = JsonbIteratorNext(&itb, &vb, true);

            if (toka == WJB_END_ARRAY && tokb == WJB_END_ARRAY)
                return 0;
            if (toka == WJB_END_ARRAY)
                return -1;
            if (tokb == WJB_END_ARRAY)
                return 1;

            da = JsonbPGetDatum(JsonbValueToJsonb(&va));
            db = JsonbPGetDatum(JsonbValueToJsonb(&vb));
            elem_cmp = cypher_jsonb_compare(da, db);
            if (elem_cmp != 0)
                return elem_cmp;
        }
    }
    /* Map / object — fall through to the existing canonical-cmp body */
    {
        {
            /* Temporal maps need component-wise comparison in semantic
             * order (year, month, day, hour, minute, second,
             * nanosecond), not jsonb_cmp's alphabetical key order which
             * sorts by day -> month -> year and breaks ORDER BY on
             * dates / datetimes / times. */
            bool a_is_date = cypher_temporal_is_date(a);
            bool b_is_date = cypher_temporal_is_date(b);
            Datum f;
            bool a_has_hour, b_has_hour;
            int cmp;

            f = cypher_jsonb_get_field(a, "hour");
            a_has_hour = (DatumGetPointer(f) != NULL &&
                          !cypher_jsonb_is_null_value(f));
            f = cypher_jsonb_get_field(b, "hour");
            b_has_hour = (DatumGetPointer(f) != NULL &&
                          !cypher_jsonb_is_null_value(f));

            /* date / datetime / localdatetime — compare via JDN then time.
             * For zoned datetime/time, convert local components to UTC
             * seconds-of-day so values from different zones order by
             * absolute instant.  '12:35:15+05:00' (07:35:15 UTC) sorts
             * before '12:30:14+01:00' (11:30:14 UTC), and a zone name
             * takes its offset at that local time
             * (cypher_temporal_tz_offset). */
            {

                if (a_is_date && b_is_date)
                {
                    int ya = cypher_temporal_int_field(a, "year",   0);
                    int ma = cypher_temporal_int_field(a, "month",  1);
                    int da = cypher_temporal_int_field(a, "day",    1);
                    int yb = cypher_temporal_int_field(b, "year",   0);
                    int mb = cypher_temporal_int_field(b, "month",  1);
                    int db = cypher_temporal_int_field(b, "day",    1);
                    int64 ja = cypher_temporal_ymd_to_jdn(ya, ma, da);
                    int64 jb = cypher_temporal_ymd_to_jdn(yb, mb, db);

                    if (a_has_hour && b_has_hour)
                    {
                        /* Build UTC-seconds-since-1970 with sub-second nanos. */
                        int ha = cypher_temporal_int_field(a, "hour",   0);
                        int mia = cypher_temporal_int_field(a, "minute", 0);
                        int sa_ = cypher_temporal_int_field(a, "second", 0);
                        int hb = cypher_temporal_int_field(b, "hour",   0);
                        int mib = cypher_temporal_int_field(b, "minute", 0);
                        int sb_ = cypher_temporal_int_field(b, "second", 0);
                        int na = cypher_temporal_int_field(a, "nanosecond", 0);
                        int nb = cypher_temporal_int_field(b, "nanosecond", 0);
                        int tz_sa, tz_sb;
                        int64 utc_a, utc_b;
                        tz_sa = cypher_temporal_tz_offset(a, true, ya, ma, da,
                                                          ha, mia, sa_);
                        tz_sb = cypher_temporal_tz_offset(b, true, yb, mb, db,
                                                          hb, mib, sb_);
                        utc_a = ja * 86400 + ha * 3600 + mia * 60 + sa_ - tz_sa;
                        utc_b = jb * 86400 + hb * 3600 + mib * 60 + sb_ - tz_sb;
                        if (utc_a != utc_b)
                            return (utc_a < utc_b) ? -1 : 1;
                        if (na != nb) return (na < nb) ? -1 : 1;
                        return 0;
                    }
                    if (ja != jb) return (ja < jb) ? -1 : 1;
                    if (!a_has_hour && !b_has_hour) return 0;
                    /* one has time, other doesn't — fall through */
                    goto cmp_time_fields;
                }
                /* Pure time / localtime — convert each to UTC second-of-day. */
                if (!a_is_date && !b_is_date && a_has_hour && b_has_hour)
                {
                    int ha = cypher_temporal_int_field(a, "hour",   0);
                    int mia = cypher_temporal_int_field(a, "minute", 0);
                    int sa_ = cypher_temporal_int_field(a, "second", 0);
                    int hb = cypher_temporal_int_field(b, "hour",   0);
                    int mib = cypher_temporal_int_field(b, "minute", 0);
                    int sb_ = cypher_temporal_int_field(b, "second", 0);
                    int na = cypher_temporal_int_field(a, "nanosecond", 0);
                    int nb = cypher_temporal_int_field(b, "nanosecond", 0);
                    int tz_sa, tz_sb;
                    int64 utc_a, utc_b;
                    tz_sa = cypher_temporal_tz_offset(a, false, 0, 0, 0,
                                                      ha, mia, sa_);
                    tz_sb = cypher_temporal_tz_offset(b, false, 0, 0, 0,
                                                      hb, mib, sb_);
                    utc_a = ha * 3600 + mia * 60 + sa_ - tz_sa;
                    utc_b = hb * 3600 + mib * 60 + sb_ - tz_sb;
                    if (utc_a != utc_b)
                        return (utc_a < utc_b) ? -1 : 1;
                    if (na != nb) return (na < nb) ? -1 : 1;
                    return 0;
                }
            }

            /* Generic map fallback. */
            cmp = DatumGetInt32(DirectFunctionCall2(jsonb_cmp, a, b));
            return (cmp < 0) ? -1 : (cmp > 0) ? 1 : 0;

        cmp_time_fields:
            {
                int ha = cypher_temporal_int_field(a, "hour",   0);
                int mia = cypher_temporal_int_field(a, "minute", 0);
                int sa_ = cypher_temporal_int_field(a, "second", 0);
                int hb = cypher_temporal_int_field(b, "hour",   0);
                int mib = cypher_temporal_int_field(b, "minute", 0);
                int sb_ = cypher_temporal_int_field(b, "second", 0);
                int na = cypher_temporal_int_field(a, "nanosecond", 0);
                int nb = cypher_temporal_int_field(b, "nanosecond", 0);
                if (ha != hb) return (ha < hb) ? -1 : 1;
                if (mia != mib) return (mia < mib) ? -1 : 1;
                if (sa_ != sb_) return (sa_ < sb_) ? -1 : 1;
                if (na != nb) return (na < nb) ? -1 : 1;
                return 0;
            }
        }
    }
}

/* ============================================================================
 * Cypher's order as a btree operator class on jsonb
 *
 * plexaridb.pdb_cypher_order_ops: the support function and the five
 * operators over cypher_jsonb_compare, the comparator the executor's Sort
 * uses for every key it does not compare natively.  A pushdown that writes
 * an ORDER BY for a Cypher key orders by these operators
 * (cypher_append_sql_order_key), so the rows a pushed LIMIT keeps are the
 * rows the executor's Sort would keep: type order, byte-order strings,
 * lists element by element, temporals by component.
 * ============================================================================ */

PG_FUNCTION_INFO_V1(pdb_cypher_order_cmp);
Datum
pdb_cypher_order_cmp(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT32(cypher_jsonb_compare(PG_GETARG_DATUM(0),
                                         PG_GETARG_DATUM(1)));
}

PG_FUNCTION_INFO_V1(pdb_cypher_order_lt);
Datum
pdb_cypher_order_lt(PG_FUNCTION_ARGS)
{
    PG_RETURN_BOOL(cypher_jsonb_compare(PG_GETARG_DATUM(0),
                                        PG_GETARG_DATUM(1)) < 0);
}

PG_FUNCTION_INFO_V1(pdb_cypher_order_le);
Datum
pdb_cypher_order_le(PG_FUNCTION_ARGS)
{
    PG_RETURN_BOOL(cypher_jsonb_compare(PG_GETARG_DATUM(0),
                                        PG_GETARG_DATUM(1)) <= 0);
}

PG_FUNCTION_INFO_V1(pdb_cypher_order_eq);
Datum
pdb_cypher_order_eq(PG_FUNCTION_ARGS)
{
    PG_RETURN_BOOL(cypher_jsonb_compare(PG_GETARG_DATUM(0),
                                        PG_GETARG_DATUM(1)) == 0);
}

PG_FUNCTION_INFO_V1(pdb_cypher_order_ge);
Datum
pdb_cypher_order_ge(PG_FUNCTION_ARGS)
{
    PG_RETURN_BOOL(cypher_jsonb_compare(PG_GETARG_DATUM(0),
                                        PG_GETARG_DATUM(1)) >= 0);
}

PG_FUNCTION_INFO_V1(pdb_cypher_order_gt);
Datum
pdb_cypher_order_gt(PG_FUNCTION_ARGS)
{
    PG_RETURN_BOOL(cypher_jsonb_compare(PG_GETARG_DATUM(0),
                                        PG_GETARG_DATUM(1)) > 0);
}

/*
 * Appends one ORDER BY key for a Cypher value held as jsonb: `expr` is a
 * jsonb expression (a property read, `(n.properties->'k')`).  A JSON null
 * folds into SQL NULL first, so it ties with a missing key and the next
 * key decides; nulls go last ascending and first descending, as Cypher
 * orders them.
 */
void
cypher_append_sql_order_key(StringInfo sql, const char *expr, bool desc)
{
    appendStringInfo(sql,
                     "NULLIF(%s, 'null'::jsonb) USING OPERATOR(plexaridb.%s) %s",
                     expr, desc ? "~>~" : "~<~",
                     desc ? "NULLS FIRST" : "NULLS LAST");
}

/* ============================================================================
 * JSONB Entity Construction
 * ============================================================================ */

/* Build JSONB for a graph node: {_id: N, _labels: [label1, ...], ...props}
 *
 * node_type may be a comma-separated list of labels (e.g. "Person,Manager")
 * when read from array_to_string(node_labels, ','). Each label becomes a
 * separate element in the _labels array. */
static Datum
cypher_build_node_jsonb_general(int64 node_id, const char *node_type,
                                Datum properties, bool props_null)
{
    JsonbParseState *state = NULL;
    JsonbValue *result;
    JsonbValue  kv;

    pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);

    /* _id */
    kv.type = jbvString;
    kv.val.string.val = PDB_KEY_SYS_ID;
    kv.val.string.len = 3;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = int64_to_numeric(node_id);
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* _labels - split comma-separated labels into array elements */
    kv.type = jbvString;
    kv.val.string.val = PDB_KEY_SYS_LABELS;
    kv.val.string.len = 7;
    pushJsonbValue(&state, WJB_KEY, &kv);
    pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);
    if (node_type && node_type[0] != '\0')
    {
        /* Fast path: no comma → single label.  Avoid pstrdup +
         * strtok_r for the common single-label case. */
        const char *comma = strchr(node_type, ',');
        if (comma == NULL)
        {
            kv.type = jbvString;
            kv.val.string.val = (char *) node_type;
            kv.val.string.len = (int) strlen(node_type);
            pushJsonbValue(&state, WJB_ELEM, &kv);
        }
        else
        {
            char *labels_copy = pstrdup(node_type);
            char *saveptr = NULL;
            char *token;

            for (token = strtok_r(labels_copy, ",", &saveptr);
                 token != NULL;
                 token = strtok_r(NULL, ",", &saveptr))
            {
                kv.type = jbvString;
                kv.val.string.val = token;
                kv.val.string.len = strlen(token);
                pushJsonbValue(&state, WJB_ELEM, &kv);
            }
            /* Don't pfree labels_copy - pushJsonbValue holds pointers into it */
        }
    }
    pushJsonbValue(&state, WJB_END_ARRAY, NULL);

    /* Merge properties from JSONB */
    if (!props_null && DatumGetPointer(properties) != NULL)
    {
        Jsonb          *props = DatumGetJsonbP(properties);
        JsonbIterator  *it;
        JsonbValue      v;
        JsonbIteratorToken r;

        if (JsonContainerIsObject(&props->root))
        {
            bool skip_value = false;

            it = JsonbIteratorInit(&props->root);
            r = JsonbIteratorNext(&it, &v, true);  /* WJB_BEGIN_OBJECT */

            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
            {
                if (r == WJB_KEY)
                {
                    /* System fields win: a stored user property with a
                     * reserved key must not shadow entity identity. */
                    skip_value = pdb_is_reserved_prop_key(v.val.string.val,
                                                          v.val.string.len);
                    if (!skip_value)
                        pushJsonbValue(&state, WJB_KEY, &v);
                }
                else if (r == WJB_VALUE)
                {
                    if (!skip_value)
                        pushJsonbValue(&state, WJB_VALUE, &v);
                    skip_value = false;
                }
                else if (r == WJB_END_OBJECT)
                    break;
            }
        }
    }

    result = pushJsonbValue(&state, WJB_END_OBJECT, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* ----------------------------------------------------------------------------
 * Direct JSONB assembly
 *
 * The general builders above push every key and value token through a
 * parse state and serialise; a nested container pushed as jbvBinary is
 * re-tokenised in full and re-serialised (its keys re-sorted, its
 * padding recomputed).  The direct writers below produce the same bytes
 * without the token walk: an object is its header, 2n JEntries (keys
 * then values, the offset form at every JB_OFFSET_STRIDE-th entry over
 * both), the keys, then the values at their padded positions; a nested
 * container that is already canonical -- every container this engine
 * stores or builds is -- copies as bytes, re-padded at its new position.
 * The caller supplies the pairs in JSONB key order (shorter keys first,
 * then bytewise) with no duplicates; sorting and duplicate resolution
 * are the caller's, exactly as the general arm's uniqueify would decide
 * them.  Byte identity with the general arm is the contract:
 * pdb_edge_jsonb_check / pdb_node_jsonb_check prove it per entity and
 * plexaridb.jsonb_direct_verify builds every object both ways and
 * compares.
 * ---------------------------------------------------------------------- */

/* lengthCompareJsonbStringValue's order: length first, then bytes. */
int
pdb_jsonb_key_cmp(const char *a, int alen, const char *b, int blen)
{
    if (alen == blen)
        return memcmp(a, b, alen);
    return alen > blen ? 1 : -1;
}

/* Bytes a value contributes when written at container-relative
 * position pos (numerics and containers carry their leading padding). */
static inline int
direct_value_len(const JsonbValue *v, int pos)
{
    switch (v->type)
    {
        case jbvString:
            return v->val.string.len;
        case jbvNumeric:
            return (INTALIGN(pos) - pos) + (int) VARSIZE_ANY(v->val.numeric);
        case jbvBinary:
            return (INTALIGN(pos) - pos) + v->val.binary.len;
        default:                /* bool, null: zero-length entries */
            return 0;
    }
}

static void
direct_pair_numeric(JsonbDirectPair *p, const char *key, int klen, int64 value)
{
    p->key = key;
    p->klen = klen;
    p->val.type = jbvNumeric;
    p->val.val.numeric = int64_to_numeric(value);
}

/* Write a value's bytes at w (container-relative position pos), returning
 * its JEntry (type and length, no offset flag) and advancing *len. */
static inline JEntry
direct_write_value(const JsonbValue *v, char *w, int pos, int *len)
{
    JEntry meta;

    switch (v->type)
    {
        case jbvNull:
            meta = JENTRY_ISNULL;
            *len = 0;
            break;
        case jbvBool:
            meta = v->val.boolean ? JENTRY_ISBOOL_TRUE : JENTRY_ISBOOL_FALSE;
            *len = 0;
            break;
        case jbvString:
            memcpy(w, v->val.string.val, v->val.string.len);
            *len = v->val.string.len;
            meta = JENTRY_ISSTRING | (JEntry) *len;
            break;
        case jbvNumeric:
        {
            int pad = INTALIGN(pos) - pos;
            int numlen = (int) VARSIZE_ANY(v->val.numeric);

            memset(w, 0, pad);
            memcpy(w + pad, v->val.numeric, numlen);
            *len = pad + numlen;
            meta = JENTRY_ISNUMERIC | (JEntry) *len;
            break;
        }
        case jbvBinary:
        {
            int pad = INTALIGN(pos) - pos;

            memset(w, 0, pad);
            memcpy(w + pad, v->val.binary.data, v->val.binary.len);
            *len = pad + v->val.binary.len;
            meta = JENTRY_ISCONTAINER | (JEntry) *len;
            break;
        }
        default:
            elog(ERROR, "unexpected jsonb value type %d in direct assembly", (int) v->type);
    }
    return meta;
}

/* The object writer: pairs in key order, no duplicates.  The finished
 * varlena is allocated in result_cxt (CurrentMemoryContext when NULL)
 * at its exact size; the pairs' temporaries stay behind. */
Jsonb *
pdb_jsonb_write_object(const JsonbDirectPair *pairs, int n, MemoryContext result_cxt)
{
    int         i;
    int         total;
    uint64 head;
    uint64 data = 0;
    Jsonb      *res;
    char       *base;
    JEntry     *entries;
    char       *w;
    uint32      header;
    uint32      totallen = 0;

    /* Size pass: header, 2n entries, the keys, then the values at their
     * padded positions -- the container starts 4-aligned at VARHDRSZ.
     * The sizes are the caller's values, so they are summed in 64 bits and
     * held to the format's limit before anything is allocated or copied:
     * the write pass below copies each value before it checks. */
    head = sizeof(uint32) + (uint64)n * sizeof(JEntry) * 2;
    for (i = 0; i < n; i++)
        data += (uint64)pairs[i].klen;
    for (i = 0; i < n; i++)
    {
        if (data > JENTRY_OFFLENMASK || head + data > MaxAllocSize - VARHDRSZ)
            break;
        data += (uint64)direct_value_len(&pairs[i].val, (int)(head + data));
    }
    if (data > JENTRY_OFFLENMASK || head + data > MaxAllocSize - VARHDRSZ)
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("total size of jsonb object elements exceeds the maximum of %d bytes",
                        JENTRY_OFFLENMASK)));
    total = (int)(head + data);

    res = (Jsonb *) MemoryContextAlloc(result_cxt ? result_cxt : CurrentMemoryContext,
                                       VARHDRSZ + total);
    SET_VARSIZE(res, VARHDRSZ + total);
    base = (char *) res + VARHDRSZ;
    header = (uint32) n | JB_FOBJECT;
    memcpy(base, &header, sizeof(uint32));
    entries = (JEntry *) (base + sizeof(uint32));
    w = base + sizeof(uint32) + (Size) n * sizeof(JEntry) * 2;

    /* Keys: convertJsonbObject writes every key, then every value, with
     * the offset form at each JB_OFFSET_STRIDE-th entry over both. */
    for (i = 0; i < n; i++)
    {
        JEntry meta = (JEntry) pairs[i].klen;   /* JENTRY_ISSTRING is 0 */

        memcpy(w, pairs[i].key, pairs[i].klen);
        w += pairs[i].klen;
        totallen += pairs[i].klen;
        if ((i % JB_OFFSET_STRIDE) == 0)
            meta = (meta & JENTRY_TYPEMASK) | totallen | JENTRY_HAS_OFF;
        entries[i] = meta;
    }
    for (i = 0; i < n; i++)
    {
        JEntry meta;
        int    len;

        meta = direct_write_value(&pairs[i].val, w, (int) (w - base), &len);
        w += len;
        totallen += (uint32) len;
        if (totallen > JENTRY_OFFLENMASK)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("total size of jsonb object elements exceeds the maximum of %d bytes",
                            JENTRY_OFFLENMASK)));
        if (((i + n) % JB_OFFSET_STRIDE) == 0)
            meta = (meta & JENTRY_TYPEMASK) | totallen | JENTRY_HAS_OFF;
        entries[n + i] = meta;
    }
    Assert(w - base == total);
    return res;
}

/* An array of strings as a nested container (convertJsonbArray's layout:
 * header, one JEntry per element with the offset form at every stride,
 * then the strings), palloc'd at its exact size in the current context
 * for use as a jbvBinary value. */
void
pdb_jsonb_write_string_array(const char *const *strs, const int *lens, int n,
                             JsonbValue *out)
{
    int     i;
    int total;
    uint64 head = sizeof(uint32) + (uint64)n * sizeof(JEntry);
    uint64 data = 0;
    char   *buf;
    char   *w;
    JEntry *entries;
    uint32  header = (uint32) n | JB_FARRAY;
    uint32  totallen = 0;

    /* Summed in 64 bits and held to the format's limit before the copy
     * (see pdb_jsonb_write_object). */
    for (i = 0; i < n; i++)
        data += (uint64)lens[i];
    if (data > JENTRY_OFFLENMASK || head + data > MaxAllocSize)
        ereport(ERROR, (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                        errmsg("total size of jsonb array elements exceeds the maximum of %d bytes",
                               JENTRY_OFFLENMASK)));
    total = (int)(head + data);
    buf = palloc(total);
    memcpy(buf, &header, sizeof(uint32));
    entries = (JEntry *) (buf + sizeof(uint32));
    w = buf + sizeof(uint32) + (Size) n * sizeof(JEntry);
    for (i = 0; i < n; i++)
    {
        JEntry meta = (JEntry) lens[i];

        memcpy(w, strs[i], lens[i]);
        w += lens[i];
        totallen += (uint32) lens[i];
        if (totallen > JENTRY_OFFLENMASK)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("total size of jsonb array elements exceeds the maximum of %d bytes",
                            JENTRY_OFFLENMASK)));
        if ((i % JB_OFFSET_STRIDE) == 0)
            meta = (meta & JENTRY_TYPEMASK) | totallen | JENTRY_HAS_OFF;
        entries[i] = meta;
    }
    out->type = jbvBinary;
    out->val.binary.data = (JsonbContainer *) buf;
    out->val.binary.len = total;
}

/* Verify mode: the object built both ways must be the same bytes.  A
 * test reads the count to prove that the comparison ran. */
static int64 jsonb_direct_verified_count = 0;

void
pdb_jsonb_direct_verify(const char *what, int64 id, const Jsonb *general,
                        const Jsonb *direct)
{
    jsonb_direct_verified_count++;
    if (VARSIZE(general) != VARSIZE(direct) ||
        memcmp(general, direct, VARSIZE(general)) != 0)
    {
        Size n = Min(VARSIZE(general), VARSIZE(direct));
        Size at = 0;

        while (at < n && ((const char *) general)[at] == ((const char *) direct)[at])
            at++;
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("direct JSONB assembly differs from the general builder for %s %lld",
                        what, (long long) id),
                 errdetail("general %u bytes, direct %u bytes, first difference at byte %zu",
                           VARSIZE(general), VARSIZE(direct), at)));
    }
}

PG_FUNCTION_INFO_V1(pdb_jsonb_direct_verified);
Datum
pdb_jsonb_direct_verified(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT64(jsonb_direct_verified_count);
}

/* The node's direct arm: {_id, _labels, ...props} -- the two system
 * pairs (_id at length 3, _labels at 7) merged into the stored property
 * pairs in key order, reserved keys dropped, the label array written as
 * a nested container from the comma-separated label string. */
static Datum
cypher_build_node_jsonb_direct(int64 node_id, const char *node_type,
                               Jsonb *props, MemoryContext result_cxt,
                               const JsonbDirectPair *extra)
{
    JsonbDirectPair sys[3];
    int         nsys = 2;
    JsonbContainer *labels_data;
    JsonbDirectPair stack_pairs[64];
    JsonbDirectPair *pairs = stack_pairs;
    const char *lab_stack[8];
    int         len_stack[8];
    const char **labs = lab_stack;
    int        *lens = len_stack;
    int         nlab = 0;
    int         nprops = props ? (int) JsonContainerSize(&props->root) : 0;
    int         n = 0;
    int         s = 0;
    Jsonb      *res;

    direct_pair_numeric(&sys[0], PDB_KEY_SYS_ID, 3, node_id);
    if (node_type && node_type[0] != '\0')
    {
        const char *p = node_type;
        int         cap = 1;

        for (p = node_type; *p; p++)
            if (*p == ',')
                cap++;
        if (cap > (int) lengthof(lab_stack))
        {
            labs = palloc((Size) cap * sizeof(char *));
            lens = palloc((Size) cap * sizeof(int));
        }
        p = node_type;
        for (;;)
        {
            const char *comma = strchr(p, ',');
            int         l = comma ? (int) (comma - p) : (int) strlen(p);

            /* strtok_r's contract: empty tokens do not exist */
            if (l > 0)
            {
                labs[nlab] = p;
                lens[nlab] = l;
                nlab++;
            }
            if (comma == NULL)
                break;
            p = comma + 1;
        }
    }
    sys[1].key = PDB_KEY_SYS_LABELS;
    sys[1].klen = 7;
    /* cppcheck-suppress uninitvar ;
     * labs and lens hold nlab entries, each set above, and the call reads no
     * more than nlab. */
    pdb_jsonb_write_string_array(labs, lens, nlab, &sys[1].val);
    labels_data = sys[1].val.val.binary.data;
    /* An extra system pair (a stub's marker) takes its place in key
     * order among the two. */
    if (extra != NULL)
    {
        if (pdb_jsonb_key_cmp(extra->key, extra->klen, sys[1].key, sys[1].klen) < 0)
        {
            sys[2] = sys[1];
            sys[1] = *extra;
        }
        else
            sys[2] = *extra;
        nsys = 3;
    }

    if (nsys + nprops > (int) lengthof(stack_pairs))
        pairs = palloc((Size) (nsys + nprops) * sizeof(JsonbDirectPair));

    if (nprops > 0)
    {
        JsonbIterator *it = JsonbIteratorInit(&props->root);
        JsonbValue     k;
        JsonbValue     v;
        JsonbIteratorToken r;

        r = JsonbIteratorNext(&it, &k, true);   /* WJB_BEGIN_OBJECT */
        while ((r = JsonbIteratorNext(&it, &k, true)) == WJB_KEY)
        {
            r = JsonbIteratorNext(&it, &v, true);
            if (r != WJB_VALUE)
                elog(ERROR, "malformed jsonb property object");
            while (s < nsys && pdb_jsonb_key_cmp(sys[s].key, sys[s].klen,
                                                 k.val.string.val, k.val.string.len) < 0)
                pairs[n++] = sys[s++];
            if (pdb_is_reserved_prop_key(k.val.string.val, k.val.string.len))
                continue;
            if (extra != NULL &&
                pdb_jsonb_key_cmp(extra->key, extra->klen,
                                  k.val.string.val, k.val.string.len) == 0)
                continue;
            pairs[n].key = k.val.string.val;
            pairs[n].klen = k.val.string.len;
            pairs[n].val = v;
            n++;
        }
    }
    while (s < nsys)
        pairs[n++] = sys[s++];

    res = pdb_jsonb_write_object(pairs, n, result_cxt);
    pfree(sys[0].val.val.numeric);
    pfree(labels_data);
    if (pairs != stack_pairs)
        pfree(pairs);
    if (labs != lab_stack)
    {
        pfree(labs);
        pfree(lens);
    }
    return JsonbPGetDatum(res);
}

/* Node builder: the direct arm under plexaridb.node_jsonb_direct when the
 * property datum is an object (or null), the general arm otherwise, the
 * result in result_cxt when given.  Verify mode builds both and
 * compares. */
Datum
cypher_build_node_jsonb_n(int64 node_id, const char *node_type,
                          Datum properties, bool props_null,
                          MemoryContext result_cxt)
{
    Datum d;

    if (plexaridb_node_jsonb_direct)
    {
        Jsonb *props = NULL;
        bool   object = true;

        if (!props_null && DatumGetPointer(properties) != NULL)
        {
            props = DatumGetJsonbP(properties);
            object = JsonContainerIsObject(&props->root);
        }
        if (object)
        {
            d = cypher_build_node_jsonb_direct(node_id, node_type, props,
                                               result_cxt, NULL);
            if (plexaridb_jsonb_direct_verify)
            {
                Datum g = cypher_build_node_jsonb_general(node_id, node_type,
                                                          properties, props_null);

                pdb_jsonb_direct_verify("node", node_id, DatumGetJsonbP(g),
                                        DatumGetJsonbP(d));
            }
            return d;
        }
    }
    d = cypher_build_node_jsonb_general(node_id, node_type, properties,
                                        props_null);
    if (result_cxt != NULL && result_cxt != CurrentMemoryContext)
    {
        MemoryContext old = MemoryContextSwitchTo(result_cxt);

        d = datumCopy(d, false, -1);
        MemoryContextSwitchTo(old);
    }
    return d;
}

Datum
cypher_build_node_jsonb(int64 node_id, const char *node_type,
                        Datum properties, bool props_null)
{
    return cypher_build_node_jsonb_n(node_id, node_type, properties,
                                     props_null, NULL);
}

/* A late-materialized node's stub: {_id, _labels, _stub: marker, ...the
 * properties given} -- the object the node builder writes, plus the
 * marker pair the rehydration recognizes (cypher_lm_rehydrate).  The
 * properties are the keys the plan reads below its rehydration point. */
Datum
cypher_build_node_stub_jsonb(int64 node_id, const char *node_type,
                             Jsonb *props, int64 marker)
{
    JsonbDirectPair mk;
    Datum       d;

    direct_pair_numeric(&mk, PDB_KEY_LM_STUB, (int) strlen(PDB_KEY_LM_STUB), marker);
    if (props != NULL && !JsonContainerIsObject(&props->root))
        props = NULL;
    d = cypher_build_node_jsonb_direct(node_id, node_type, props, NULL, &mk);
    pfree(mk.val.val.numeric);
    return d;
}

/* The two jsonb checks read a row by whatever id they are given and say
 * whether it exists: an existence oracle.  They apply no engine scope, so
 * they refuse under one, and under row security, where the caller is a
 * tenant (they are a test's proof, never a tenant's read). */
static void
jsonb_check_refuse_scoped(const char *fn)
{
    if (pdb_session_restricted() || pdb_row_security_restricts())
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("%s is not available under an engine scope or row security", fn),
                 errdetail("It reads a row by any id it is given and applies neither.")));
}

/* pdb_node_jsonb_check(node_id): both arms from the stored row, bytes
 * compared -- a test's per-node proof.  NULL when the node does not
 * exist. */
PG_FUNCTION_INFO_V1(pdb_node_jsonb_check);
Datum
pdb_node_jsonb_check(PG_FUNCTION_ARGS)
{
    int64   node_id = PG_GETARG_INT64(0);
    Oid     argt[1] = {INT8OID};
    Datum   argv[1];
    bool    equal = false;
    bool    found = false;
    int     ret;

    jsonb_check_refuse_scoped("pdb_node_jsonb_check");
    argv[0] = Int64GetDatum(node_id);
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");
    ret = SPI_execute_with_args("SELECT array_to_string(node_labels, ','), properties "
                                "FROM pdb_nodes WHERE node_id = $1",
                                1, argt, argv, NULL, true, 1);
    if (ret == SPI_OK_SELECT && SPI_processed == 1)
    {
        HeapTuple   tup = SPI_tuptable->vals[0];
        TupleDesc   td = SPI_tuptable->tupdesc;
        char       *labels = SPI_getvalue(tup, td, 1);
        bool        pn;
        Datum       np = SPI_getbinval(tup, td, 2, &pn);
        Jsonb      *a;
        Jsonb      *b;

        a = DatumGetJsonbP(cypher_build_node_jsonb_general(node_id, labels ? labels : "", np, pn));
        if (pn || DatumGetPointer(np) == NULL ||
            !JsonContainerIsObject(&DatumGetJsonbP(np)->root))
            b = DatumGetJsonbP(cypher_build_node_jsonb_direct(node_id, labels ? labels : "",
                                                              NULL, NULL, NULL));
        else
            b = DatumGetJsonbP(cypher_build_node_jsonb_direct(node_id, labels ? labels : "",
                                                              DatumGetJsonbP(np), NULL, NULL));
        found = true;
        equal = (VARSIZE(a) == VARSIZE(b)) &&
            memcmp(a, b, VARSIZE(a)) == 0;
    }
    SPI_finish();
    if (!found)
        PG_RETURN_NULL();
    PG_RETURN_BOOL(equal);
}

/* Build JSONB for a graph edge: {_id: N, _type: T, _start: N, _end: N, ...props}
 *
 * The general arm pushes the four system pairs and every property token
 * through a parse state and serialises the object.  The direct arm
 * merges the four system pairs into the stored property pairs in JSONB
 * key order, reserved keys dropped, and hands them to the object
 * writer.  The two arms are byte-identical; pdb_edge_jsonb_check()
 * proves it per edge, and plexaridb.edge_jsonb_direct is the switch the
 * fast-path differential test turns off. */
static Datum
cypher_build_edge_jsonb_direct(int64 edge_id, int64 from_node, int64 to_node,
                               const char *edge_type, int type_len,
                               Jsonb *props, MemoryContext result_cxt)
{
    JsonbDirectPair sys[4];
    JsonbDirectPair stack_pairs[64];
    JsonbDirectPair *pairs = stack_pairs;
    int         nprops = props ? (int) JsonContainerSize(&props->root) : 0;
    int         n = 0;
    int         s = 0;
    Jsonb      *res;

    /* The system pairs in JSONB key order: _id (3), _end (4), _type (5),
     * _start (6). */
    direct_pair_numeric(&sys[0], PDB_KEY_SYS_ID, 3, edge_id);
    direct_pair_numeric(&sys[1], PDB_KEY_SYS_END, 4, to_node);
    sys[2].key = PDB_KEY_SYS_TYPE;
    sys[2].klen = 5;
    sys[2].val.type = jbvString;
    sys[2].val.val.string.val = (char *) (edge_type ? edge_type : "");
    sys[2].val.val.string.len = edge_type ? type_len : 0;
    direct_pair_numeric(&sys[3], PDB_KEY_SYS_START, 6, from_node);

    if (4 + nprops > (int) lengthof(stack_pairs))
        pairs = palloc((Size) (4 + nprops) * sizeof(JsonbDirectPair));

    if (nprops > 0)
    {
        JsonbIterator *it = JsonbIteratorInit(&props->root);
        JsonbValue     k;
        JsonbValue     v;
        JsonbIteratorToken r;

        r = JsonbIteratorNext(&it, &k, true);   /* WJB_BEGIN_OBJECT */
        while ((r = JsonbIteratorNext(&it, &k, true)) == WJB_KEY)
        {
            r = JsonbIteratorNext(&it, &v, true);
            if (r != WJB_VALUE)
                elog(ERROR, "malformed jsonb property object");
            while (s < 4 && pdb_jsonb_key_cmp(sys[s].key, sys[s].klen,
                                              k.val.string.val, k.val.string.len) < 0)
                pairs[n++] = sys[s++];
            /* System fields win: a stored user property with a reserved
             * key must not shadow entity identity. */
            if (pdb_is_reserved_prop_key(k.val.string.val, k.val.string.len))
                continue;
            pairs[n].key = k.val.string.val;
            pairs[n].klen = k.val.string.len;
            pairs[n].val = v;
            n++;
        }
    }
    while (s < 4)
        pairs[n++] = sys[s++];

    res = pdb_jsonb_write_object(pairs, n, result_cxt);
    pfree(sys[0].val.val.numeric);
    pfree(sys[1].val.val.numeric);
    pfree(sys[3].val.val.numeric);
    if (pairs != stack_pairs)
        pfree(pairs);
    return JsonbPGetDatum(res);
}

/* The general arm: parse state, sort, serialise. */
static Datum
cypher_build_edge_jsonb_general(int64 edge_id, int64 from_node, int64 to_node,
                                const char *edge_type, int type_len,
                                Datum properties, bool props_null)
{
    JsonbParseState *state = NULL;
    JsonbValue *result;
    JsonbValue  kv;

    pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);

    /* _id */
    kv.type = jbvString;
    kv.val.string.val = PDB_KEY_SYS_ID;
    kv.val.string.len = 3;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = int64_to_numeric(edge_id);
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* _type */
    kv.type = jbvString;
    kv.val.string.val = PDB_KEY_SYS_TYPE;
    kv.val.string.len = 5;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvString;
    kv.val.string.val = (char *) (edge_type ? edge_type : "");
    kv.val.string.len = edge_type ? type_len : 0;
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* _start */
    kv.type = jbvString;
    kv.val.string.val = PDB_KEY_SYS_START;
    kv.val.string.len = 6;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = int64_to_numeric(from_node);
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* _end */
    kv.type = jbvString;
    kv.val.string.val = PDB_KEY_SYS_END;
    kv.val.string.len = 4;
    pushJsonbValue(&state, WJB_KEY, &kv);
    kv.type = jbvNumeric;
    kv.val.numeric = int64_to_numeric(to_node);
    pushJsonbValue(&state, WJB_VALUE, &kv);

    /* Merge properties */
    if (!props_null && DatumGetPointer(properties) != NULL)
    {
        Jsonb          *props = DatumGetJsonbP(properties);
        JsonbIterator  *it;
        JsonbValue      v;
        JsonbIteratorToken r;

        if (JsonContainerIsObject(&props->root))
        {
            bool skip_value = false;

            it = JsonbIteratorInit(&props->root);
            r = JsonbIteratorNext(&it, &v, true);

            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
            {
                if (r == WJB_KEY)
                {
                    /* System fields win (see the node builder). */
                    skip_value = pdb_is_reserved_prop_key(v.val.string.val,
                                                          v.val.string.len);
                    if (!skip_value)
                        pushJsonbValue(&state, WJB_KEY, &v);
                }
                else if (r == WJB_VALUE)
                {
                    if (!skip_value)
                        pushJsonbValue(&state, WJB_VALUE, &v);
                    skip_value = false;
                }
                else if (r == WJB_END_OBJECT)
                    break;
            }
        }
    }

    result = pushJsonbValue(&state, WJB_END_OBJECT, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* The edge builder with the type as (ptr, len): the trail emitter passes
 * the text datum's bytes without making a C string.  With result_cxt
 * the finished datum lands there while the build's temporaries stay in
 * the current (scratch) context; NULL means the current context.  A
 * property datum whose root is not an object takes the general arm, so
 * the output contract never rests on the direct path. */
Datum
cypher_build_edge_jsonb_n(int64 edge_id, int64 from_node, int64 to_node,
                          const char *edge_type, int type_len,
                          Datum properties, bool props_null,
                          MemoryContext result_cxt)
{
    Datum d;

    if (plexaridb_edge_jsonb_direct)
    {
        Jsonb *props = NULL;
        bool   object = true;

        if (!props_null && DatumGetPointer(properties) != NULL)
        {
            props = DatumGetJsonbP(properties);
            object = JsonContainerIsObject(&props->root);
        }
        if (object)
        {
            d = cypher_build_edge_jsonb_direct(edge_id, from_node, to_node,
                                               edge_type, type_len, props,
                                               result_cxt);
            if (plexaridb_jsonb_direct_verify)
            {
                Datum g = cypher_build_edge_jsonb_general(edge_id, from_node,
                                                          to_node, edge_type,
                                                          type_len, properties,
                                                          props_null);

                pdb_jsonb_direct_verify("edge", edge_id, DatumGetJsonbP(g),
                                        DatumGetJsonbP(d));
            }
            return d;
        }
    }
    d = cypher_build_edge_jsonb_general(edge_id, from_node, to_node,
                                        edge_type, type_len,
                                        properties, props_null);
    if (result_cxt != NULL && result_cxt != CurrentMemoryContext)
    {
        MemoryContext old = MemoryContextSwitchTo(result_cxt);

        d = datumCopy(d, false, -1);
        MemoryContextSwitchTo(old);
    }
    return d;
}

Datum
cypher_build_edge_jsonb(int64 edge_id, int64 from_node, int64 to_node,
                        const char *edge_type,
                        Datum properties, bool props_null)
{
    return cypher_build_edge_jsonb_n(edge_id, from_node, to_node, edge_type,
                                     edge_type ? (int) strlen(edge_type) : 0,
                                     properties, props_null, NULL);
}

/* pdb_edge_jsonb_check(edge_id): build the edge's JSONB on both arms
 * from its stored row and compare the bytes -- a test's proof that
 * the direct writer produces the general builder's output.  NULL when
 * the edge does not exist. */
PG_FUNCTION_INFO_V1(pdb_edge_jsonb_check);
Datum
pdb_edge_jsonb_check(PG_FUNCTION_ARGS)
{
    int64   edge_id = PG_GETARG_INT64(0);
    Oid     argt[1] = {INT8OID};
    Datum   argv[1];
    bool    equal = false;
    bool    found = false;
    int     ret;

    jsonb_check_refuse_scoped("pdb_edge_jsonb_check");
    argv[0] = Int64GetDatum(edge_id);
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");
    ret = SPI_execute_with_args("SELECT edge_type, from_node, to_node, properties "
                                "FROM pdb_edges WHERE edge_id = $1",
                                1, argt, argv, NULL, true, 1);
    if (ret == SPI_OK_SELECT && SPI_processed == 1)
    {
        HeapTuple   tup = SPI_tuptable->vals[0];
        TupleDesc   td = SPI_tuptable->tupdesc;
        bool        isn;
        char       *et = SPI_getvalue(tup, td, 1);
        int64       ef = DatumGetInt64(SPI_getbinval(tup, td, 2, &isn));
        int64       eto = DatumGetInt64(SPI_getbinval(tup, td, 3, &isn));
        bool        pn;
        Datum       ep = SPI_getbinval(tup, td, 4, &pn);
        int         tlen = et ? (int) strlen(et) : 0;
        Jsonb      *a;
        Jsonb      *b;

        a = DatumGetJsonbP(cypher_build_edge_jsonb_general(edge_id, ef, eto, et, tlen, ep, pn));
        if (pn || DatumGetPointer(ep) == NULL ||
            !JsonContainerIsObject(&DatumGetJsonbP(ep)->root))
            b = DatumGetJsonbP(cypher_build_edge_jsonb_direct(edge_id, ef, eto, et, tlen, NULL, NULL));
        else
            b = DatumGetJsonbP(cypher_build_edge_jsonb_direct(edge_id, ef, eto, et, tlen,
                                                              DatumGetJsonbP(ep), NULL));
        found = true;
        equal = (VARSIZE(a) == VARSIZE(b)) &&
            memcmp(a, b, VARSIZE(a)) == 0;
    }
    SPI_finish();
    if (!found)
        PG_RETURN_NULL();
    PG_RETURN_BOOL(equal);
}

/* ============================================================================
 * List Construction Helper
 * ============================================================================ */

Datum
make_jsonb_list(Datum *elements, int count)
{
    JsonbParseState *state = NULL;
    JsonbValue *result;
    int i;

    pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);

    for (i = 0; i < count; i++)
    {
        Jsonb      *elem;
        JsonbValue  scalar;

        if (DatumGetPointer(elements[i]) == NULL)
        {
            JsonbValue nv;
            nv.type = jbvNull;
            pushJsonbValue(&state, WJB_ELEM, &nv);
            continue;
        }

        elem = DatumGetJsonbP(elements[i]);

        if (JsonContainerIsScalar(&elem->root))
        {
            JsonbExtractScalar(&elem->root, &scalar);
            pushJsonbValue(&state, WJB_ELEM, &scalar);
        }
        else
        {
            /* Nested object/array: embed directly */
            JsonbIterator  *it;
            JsonbValue      v;
            JsonbIteratorToken r;

            it = JsonbIteratorInit(&elem->root);
            while ((r = JsonbIteratorNext(&it, &v, false)) != WJB_DONE)
                pushJsonbValue(&state, r, r < WJB_BEGIN_ARRAY ? &v : NULL);
        }
    }

    result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* Wrap a list of alternating [node, edge, node, ...] elements as a
 * Cypher path JSONB: {"_path": [...]}.  The wrapper distinguishes a
 * path from a literal list of mixed nodes / relationships at render
 * time (Return2 [12]) and at function boundaries (nodes/relationships
 * /length unwrap the inner array). */
Datum
cypher_make_path_jsonb(Datum *elements, int count)
{
    const char *keys[1] = {"_path"};
    Datum vals[1];
    vals[0] = make_jsonb_list(elements, count);
    return make_jsonb_map(keys, vals, 1);
}

/* ---------------------------------------------------------------------
 * Direct container assembly: a path row costs its bytes.
 *
 * cypher_jsonb_array_of_containers writes [e0, e1, ...] and
 * cypher_make_path_jsonb_direct writes {"_path": [e0, ...]} straight in
 * the JSONB binary layout, copying each element's root container bytes
 * instead of walking its tokens through a parse state and serialising
 * again (make_jsonb_list walks them once, and the {"_path"} wrapper's
 * jbvBinary push a second time).  The general builders are canonical
 * -- sorted keys, the same convert* writers, INTALIGN padding decided
 * by absolute position, every container placed 4-aligned -- so the
 * copied bytes are the bytes they would produce; the regression tests
 * check that the renderings are equal.  Any element that is not an
 * object container (a scalar, an array, a NULL datum) falls back to the
 * general builders, so the output contract never rests on this path.
 * ------------------------------------------------------------------- */
static bool
jsonb_elems_all_objects(Datum *elements, int count)
{
    int i;

    for (i = 0; i < count; i++)
    {
        Jsonb *jb;

        if (DatumGetPointer(elements[i]) == NULL)
            return false;
        jb = DatumGetJsonbP(elements[i]);
        if (!JsonContainerIsObject(&jb->root))
            return false;
    }
    return true;
}

/* Zero padding to a 4-byte boundary, as padBufferToInt does. */
static void
jsonb_pad_int(StringInfo buf)
{
    int pad = INTALIGN(buf->len) - buf->len;

    if (pad > 0)
    {
        enlargeStringInfo(buf, pad);
        memset(buf->data + buf->len, 0, pad);
        buf->len += pad;
        buf->data[buf->len] = '\0';
    }
}

static void
jsonb_reserve_zeroed(StringInfo buf, int bytes)
{
    enlargeStringInfo(buf, bytes);
    memset(buf->data + buf->len, 0, bytes);
    buf->len += bytes;
    buf->data[buf->len] = '\0';
}

/* Write an array container whose elements are object containers at the
 * current position (leading padding counts as the container's own, as in
 * convertJsonbArray); returns the container's total length for the
 * parent's JEntry. */
static uint32
jsonb_write_container_array(StringInfo buf, Datum *elements, int count)
{
    int     base = buf->len;
    uint32  header;
    int     entries_at;
    uint32  total = 0;
    int     i;

    jsonb_pad_int(buf);
    header = (uint32) count | JB_FARRAY;
    appendBinaryStringInfo(buf, (const char *) &header, sizeof(uint32));
    entries_at = buf->len;
    jsonb_reserve_zeroed(buf, sizeof(JEntry) * count);

    for (i = 0; i < count; i++)
    {
        Jsonb  *jb = DatumGetJsonbP(elements[i]);
        int     clen = VARSIZE(jb) - VARHDRSZ;
        int     before = buf->len;
        uint32  len;
        JEntry  meta;

        jsonb_pad_int(buf);
        appendBinaryStringInfo(buf, (const char *) &jb->root, clen);
        len = (uint32) (buf->len - before);
        total += len;
        if (total > JENTRY_OFFLENMASK)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("total size of jsonb array elements exceeds the maximum of %d bytes",
                            JENTRY_OFFLENMASK)));
        meta = JENTRY_ISCONTAINER |
            (((i % JB_OFFSET_STRIDE) == 0) ? (total | JENTRY_HAS_OFF) : len);
        memcpy(buf->data + entries_at + (Size) i * sizeof(JEntry), &meta, sizeof(JEntry));
    }
    return (uint32) (buf->len - base);
}

Datum
cypher_jsonb_array_of_containers(Datum *elements, int count)
{
    StringInfoData buf;
    Jsonb *res;

    if (count <= 0 || !jsonb_elems_all_objects(elements, count))
        return make_jsonb_list(elements, count);

    initStringInfo(&buf);
    jsonb_reserve_zeroed(&buf, VARHDRSZ);
    (void) jsonb_write_container_array(&buf, elements, count);
    res = (Jsonb *) buf.data;
    SET_VARSIZE(res, buf.len);
    return JsonbPGetDatum(res);
}

Datum
cypher_make_path_jsonb_direct(Datum *elements, int count)
{
    StringInfoData buf;
    Jsonb  *res;
    uint32  header;
    int     entries_at;
    uint32  klen = 5;           /* "_path" */
    uint32  alen;
    JEntry  meta;

    if (count <= 0 || !jsonb_elems_all_objects(elements, count))
        return cypher_make_path_jsonb(elements, count);

    initStringInfo(&buf);
    jsonb_reserve_zeroed(&buf, VARHDRSZ);
    /* The one-pair object: header, two JEntries (key, then value), the
     * key's bytes, then the value container -- convertJsonbObject's
     * order.  Pair 0's key entry takes the offset form (i % stride ==
     * 0); the value entry ((i + nPairs) % stride != 0) the length form. */
    header = 1 | JB_FOBJECT;
    appendBinaryStringInfo(&buf, (const char *) &header, sizeof(uint32));
    entries_at = buf.len;
    jsonb_reserve_zeroed(&buf, sizeof(JEntry) * 2);
    appendBinaryStringInfo(&buf, "_path", klen);
    meta = klen | JENTRY_HAS_OFF;                   /* JENTRY_ISSTRING is 0 */
    memcpy(buf.data + entries_at, &meta, sizeof(JEntry));
    alen = jsonb_write_container_array(&buf, elements, count);
    if (klen + alen > JENTRY_OFFLENMASK)
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("total size of jsonb object elements exceeds the maximum of %d bytes",
                        JENTRY_OFFLENMASK)));
    meta = JENTRY_ISCONTAINER | alen;
    memcpy(buf.data + entries_at + sizeof(JEntry), &meta, sizeof(JEntry));
    res = (Jsonb *) buf.data;
    SET_VARSIZE(res, buf.len);
    return JsonbPGetDatum(res);
}

/* Append two elements to a JSONB array.  Used by Expand to extend a
 * named-path list with [edge, dst] for each subsequent hop in a chain
 * like (a)-[]->(b)-[]->(c).
 *
 * Accepts both bare arrays and the wrapped `{"_path": [...]}` form.
 * For wrapped input, the result is also wrapped (so paths stay paths
 * across appends). */
Datum
cypher_jsonb_list_append2(Datum existing, Datum elem1, Datum elem2)
{
    JsonbParseState *state = NULL;
    JsonbValue *result;
    Datum extras[2];
    int ei;
    bool wrapped = false;

    extras[0] = elem1;
    extras[1] = elem2;

    /* Detect & unwrap path wrapper. */
    if (DatumGetPointer(existing) != NULL)
    {
        Jsonb *jb = DatumGetJsonbP(existing);
        if (JsonContainerIsObject(&jb->root))
        {
            JsonbValue key;
            JsonbValue *inner;
            key.type = jbvString;
            key.val.string.val = "_path";
            key.val.string.len = 5;
            inner = findJsonbValueFromContainer(&jb->root, JB_FOBJECT, &key);
            if (inner != NULL && inner->type == jbvBinary)
            {
                wrapped = true;
                existing = JsonbPGetDatum(JsonbValueToJsonb(inner));
            }
        }
    }

    pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);

    /* Copy existing array elements. */
    if (DatumGetPointer(existing) != NULL)
    {
        Jsonb *arr = DatumGetJsonbP(existing);
        JsonbIterator *it = JsonbIteratorInit(&arr->root);
        JsonbValue v;
        JsonbIteratorToken r;
        int depth = 0;
        while ((r = JsonbIteratorNext(&it, &v, false)) != WJB_DONE)
        {
            if (r == WJB_BEGIN_ARRAY)
            {
                if (depth > 0)
                    pushJsonbValue(&state, r, NULL);
                depth++;
            }
            else if (r == WJB_END_ARRAY)
            {
                depth--;
                if (depth > 0)
                    pushJsonbValue(&state, r, NULL);
            }
            else
            {
                pushJsonbValue(&state, r,
                               r < WJB_BEGIN_ARRAY ? &v : NULL);
            }
        }
    }

    /* Append the two new elements. */
    for (ei = 0; ei < 2; ei++)
    {
        if (DatumGetPointer(extras[ei]) == NULL)
        {
            JsonbValue nv;
            nv.type = jbvNull;
            pushJsonbValue(&state, WJB_ELEM, &nv);
            continue;
        }
        {
            Jsonb *elem = DatumGetJsonbP(extras[ei]);
            if (JsonContainerIsScalar(&elem->root))
            {
                JsonbValue scalar;
                JsonbExtractScalar(&elem->root, &scalar);
                pushJsonbValue(&state, WJB_ELEM, &scalar);
            }
            else
            {
                JsonbIterator *it = JsonbIteratorInit(&elem->root);
                JsonbValue v;
                JsonbIteratorToken r;
                while ((r = JsonbIteratorNext(&it, &v, false)) != WJB_DONE)
                    pushJsonbValue(&state, r,
                                   r < WJB_BEGIN_ARRAY ? &v : NULL);
            }
        }
    }

    result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
    {
        Datum bare = JsonbPGetDatum(JsonbValueToJsonb(result));
        if (wrapped)
        {
            const char *pkeys[1] = {"_path"};
            Datum pvals[1] = {bare};
            return make_jsonb_map(pkeys, pvals, 1);
        }
        return bare;
    }
}

/* ============================================================================
 * Map Construction Helper
 * ============================================================================ */

/* One map value pushed as make_jsonb_map pushes it: a null pointer a JSON
 * null, a scalar its value, a list or map whole. */
static void
make_jsonb_map_push_value(JsonbParseState **state, Datum value)
{
    Jsonb      *val_jb;
    JsonbValue  v;

    if (DatumGetPointer(value) == NULL)
    {
        v.type = jbvNull;
        pushJsonbValue(state, WJB_VALUE, &v);
        return;
    }
    val_jb = DatumGetJsonbP(value);
    if (JsonContainerIsScalar(&val_jb->root))
    {
        /* A scalar is a one-element raw array: its element read
         * directly, without an iterator. */
        JsonbValue *ev = getIthJsonbValueFromContainer(&val_jb->root, 0);

        if (ev != NULL)
            pushJsonbValue(state, WJB_VALUE, ev);
        else
        {
            JsonbExtractScalar(&val_jb->root, &v);
            pushJsonbValue(state, WJB_VALUE, &v);
        }
    }
    else
    {
        /* For nested objects/arrays, use WJB_VALUE with jbvBinary */
        v.type = jbvBinary;
        v.val.binary.data = &val_jb->root;
        v.val.binary.len = VARSIZE(val_jb) - VARHDRSZ;
        pushJsonbValue(state, WJB_VALUE, &v);
    }
}

Datum
make_jsonb_map(const char **keys, Datum *values, int count)
{
    JsonbParseState *state = NULL;
    JsonbValue *result;
    JsonbValue  kv;
    int i;

    pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);

    for (i = 0; i < count; i++)
    {
        kv.type = jbvString;
        kv.val.string.val = (char *) keys[i];
        kv.val.string.len = strlen(keys[i]);
        pushJsonbValue(&state, WJB_KEY, &kv);
        make_jsonb_map_push_value(&state, values[i]);
    }

    result = pushJsonbValue(&state, WJB_END_OBJECT, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* ============================================================================
 * Binary Operator Evaluation
 * ============================================================================ */

/*
 * Does this AST evaluate to a Cypher FLOAT by its form?  "Yes" means
 * definitely float.  Used by the integer arithmetic to keep float
 * arithmetic when an operand syntactically forces float (literal float,
 * exponentiation result, float-returning func) — even if the runtime
 * value happens to be a whole number (e.g. 4^3 = 64.0).
 */
static bool
ast_is_float_typed(CypherAstNode *expr)
{
    check_stack_depth();

    if (expr == NULL)
        return false;

    switch (expr->tag)
    {
        case CYP_AST_LITERAL_FLOAT:
            return true;

        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *uo = (CypherAstUnaryOp *) expr;
            if (uo->op == CYP_UNARY_MINUS || uo->op == CYP_UNARY_PLUS)
                return ast_is_float_typed(uo->operand);
            return false;
        }

        case CYP_AST_BINARY_OP:
        {
            CypherAstBinaryOp *bo = (CypherAstBinaryOp *) expr;
            if (bo->op == CYP_OP_POW)
                return true;
            if (bo->op == CYP_OP_ADD || bo->op == CYP_OP_SUB ||
                bo->op == CYP_OP_MUL || bo->op == CYP_OP_DIV ||
                bo->op == CYP_OP_MOD)
                return ast_is_float_typed(bo->left) ||
                       ast_is_float_typed(bo->right);
            return false;
        }

        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) expr;
            const char *n = fc->func_name;
            if (n == NULL) return false;
            if (pg_strcasecmp(n, "tofloat") == 0 ||
                pg_strcasecmp(n, "tofloatornull") == 0)
                return true;
            return false;
        }

        default:
            return false;
    }
}

/*
 * Check if a JSONB datum is a numeric scalar (integer or float).
 * Used by arithmetic operators to reject type mismatches per openCypher.
 */
bool
cypher_jsonb_is_numeric(Datum jb_datum)
{
    Jsonb      *jb;
    JsonbValue  scalar;

    if (DatumGetPointer(jb_datum) == NULL)
        return false;

    jb = DatumGetJsonbP(jb_datum);
    if (!JsonContainerIsScalar(&jb->root))
        return false;

    JsonbExtractScalar(&jb->root, &scalar);
    return (scalar.type == jbvNumeric);
}

/*
 * The int64 a JSONB value holds exactly (cypher_exec.h).  Read from the
 * numeric itself, never through a double: past 2^53 a double names a
 * neighbouring integer.
 */
bool
cypher_jsonb_exact_int64(Datum jb_datum, int64 *out)
{
    static Numeric min_n = NULL,
                max_n = NULL;
    Jsonb      *jb;
    JsonbValue  scalar;
    Numeric     n;

    if (DatumGetPointer(jb_datum) == NULL)
        return false;
    jb = DatumGetJsonbP(jb_datum);
    if (!JsonContainerIsScalar(&jb->root) || !JsonbExtractScalar(&jb->root, &scalar) ||
        scalar.type != jbvNumeric)
        return false;
    n = scalar.val.numeric;
    if (numeric_is_nan(n) || numeric_is_inf(n) ||
        DatumGetInt32(DirectFunctionCall1(numeric_scale, NumericGetDatum(n))) != 0)
        return false;
    if (min_n == NULL)
    {
        MemoryContext old = MemoryContextSwitchTo(TopMemoryContext);

        min_n = int64_to_numeric(PG_INT64_MIN);
        max_n = int64_to_numeric(PG_INT64_MAX);
        MemoryContextSwitchTo(old);
    }
    if (DatumGetInt32(DirectFunctionCall2(numeric_cmp, NumericGetDatum(n),
                                          NumericGetDatum(min_n))) < 0 ||
        DatumGetInt32(DirectFunctionCall2(numeric_cmp, NumericGetDatum(n),
                                          NumericGetDatum(max_n))) > 0)
        return false;
    *out = DatumGetInt64(DirectFunctionCall1(numeric_int8, NumericGetDatum(n)));
    return true;
}

/* A Cypher INTEGER result past int64 (cypher_exec.h). */
void
cypher_integer_overflow(void)
{
    ereport(ERROR,
            (errcode(ERRCODE_NUMERIC_VALUE_OUT_OF_RANGE),
             errmsg("integer overflow"),
             PDB_ERRDETAIL(PDB_ERR_ARITHMETIC_INTEGER_OVERFLOW)));
}

/*
 * INTEGER op INTEGER, exact: checked, an overflow raising; division
 * truncates toward zero and the remainder takes the dividend's sign, as
 * in Java (Cypher's integers are Java's longs).
 */
static Datum
eval_int_arith(CypherBinOp op, int64 lv, int64 rv)
{
    int64       r = 0;

    switch (op)
    {
        case CYP_OP_ADD:
            if (pg_add_s64_overflow(lv, rv, &r))
                cypher_integer_overflow();
            break;
        case CYP_OP_SUB:
            if (pg_sub_s64_overflow(lv, rv, &r))
                cypher_integer_overflow();
            break;
        case CYP_OP_MUL:
            if (pg_mul_s64_overflow(lv, rv, &r))
                cypher_integer_overflow();
            break;
        case CYP_OP_DIV:
        case CYP_OP_MOD:
            /* Neo4j raises ArithmeticError ("/ by zero") for an integer
             * divided by 0; null would hide the mistake from the caller. */
            if (rv == 0)
                ereport(ERROR,
                        (errcode(ERRCODE_DIVISION_BY_ZERO),
                         errmsg("/ by zero")));
            if (rv == -1)
            {
                /* INT64_MIN / -1 is past int64; any x % -1 is 0 */
                if (op == CYP_OP_MOD)
                    r = 0;
                else if (lv == PG_INT64_MIN)
                    cypher_integer_overflow();
                else
                    r = -lv;
            }
            else
                r = (op == CYP_OP_DIV) ? lv / rv : lv % rv;
            break;
        default:
            elog(ERROR, "integer arithmetic: operator %d", (int) op);
    }
    return cypher_make_jsonb_int(r);
}

/*
 * Element-wise list equality with null propagation per openCypher spec.
 * Returns: true (equal), false (not equal), or null (indeterminate due to nulls).
 *
 * Rules:
 *   - Different lengths → false
 *   - If any element pair has a null on either side → mark indeterminate
 *   - If any non-null element pair differs → false
 *   - If all non-null pairs match and has_null → null
 *   - If all pairs match and no null → true
 *
 * For nested lists/maps, recurses via eval_binop(CYP_OP_EQ, ...).
 */
static Datum
cypher_list_eq(Datum left, Datum right)
{
    Jsonb          *ja = DatumGetJsonbP(left);
    Jsonb          *jb = DatumGetJsonbP(right);
    JsonbIterator  *ita, *itb;
    JsonbIteratorToken toka, tokb;
    JsonbValue      va, vb;
    bool            has_null = false;

    ita = JsonbIteratorInit(&ja->root);
    itb = JsonbIteratorInit(&jb->root);

    /* Skip WJB_BEGIN_ARRAY */
    toka = JsonbIteratorNext(&ita, &va, true);
    tokb = JsonbIteratorNext(&itb, &vb, true);
    (void) toka;
    (void) tokb;

    for (;;)
    {
        Datum   da, db;
        Datum   elem_result;
        bool    ea_null, eb_null;

        toka = JsonbIteratorNext(&ita, &va, true);
        tokb = JsonbIteratorNext(&itb, &vb, true);

        /* Both ended → equal (or null if any element was null) */
        if (toka == WJB_END_ARRAY && tokb == WJB_END_ARRAY)
            return has_null ? cypher_make_jsonb_null()
                           : cypher_make_jsonb_bool(true);

        /* Different lengths → false */
        if (toka == WJB_END_ARRAY || tokb == WJB_END_ARRAY)
            return cypher_make_jsonb_bool(false);

        da = JsonbPGetDatum(JsonbValueToJsonb(&va));
        db = JsonbPGetDatum(JsonbValueToJsonb(&vb));

        ea_null = cypher_jsonb_is_null_value(da);
        eb_null = cypher_jsonb_is_null_value(db);

        if (ea_null || eb_null)
        {
            has_null = true;
            continue;
        }

        /* Both are non-null: compare recursively via eval_binop */
        elem_result = eval_binop(CYP_OP_EQ, da, db);

        /* If element comparison returned null (nested null), propagate */
        if (DatumGetPointer(elem_result) == NULL ||
            cypher_jsonb_is_null_value(elem_result))
        {
            has_null = true;
            continue;
        }

        /* If elements are not equal → false immediately */
        if (!cypher_jsonb_to_bool(elem_result))
            return cypher_make_jsonb_bool(false);
    }
}

/* ------------------------------------------------------------------
 * Pattern comprehension support: the band a candidate anchor's first
 * hop reads, and a per-statement memo of (comprehension, start, end).
 *
 * A comprehension whose two ends are bound is driven from the end
 * whose first hop reads the smaller (type, direction) band of its run;
 * the store sorts runs so the band is a bisect.  -1 when the store
 * cannot say (not loaded, a pending delta, an unknown type): the
 * caller keeps the start.
 * ------------------------------------------------------------------ */
/* The degree of a touched endpoint from its merged copy (ids
 * without a base index): the entries of the type and direction asked,
 * an undirected pattern's two halves of a self-loop counted once, a
 * destination label checked through the base's type array by the
 * arrival's index.  An arrival the base does not hold has no type
 * there: the probe declines to its SQL form. */
static bool
degree_of_copy(const int64 *nbrs, const int16 *types, const int8 *dirs,
               int32 cnt, int16 type_id, int8 want_dir, int64 self_id,
               bool dst_check, int16 dst_tid, int64 *deg_out)
{
    const int16 *ntypes = dst_check ? graph_store_node_type_ids_base() : NULL;
    int64 deg = 0, self_entries = 0;
    int32 k;

    if (dst_check && ntypes == NULL)
        return false;
    for (k = 0; k < cnt; k++)
    {
        if (type_id >= 0 && types[k] != type_id)
            continue;
        if (want_dir >= 0 && dirs[k] != want_dir)
            continue;
        if (dst_check)
        {
            int32 idx = graph_store_node_index(nbrs[k]);

            if (idx < 0)
                return false;
            if (ntypes[idx] != dst_tid)
                continue;
        }
        if (want_dir < 0 && nbrs[k] == self_id)
            self_entries++;
        deg++;
    }
    if (want_dir < 0)
        deg -= self_entries / 2;
    *deg_out = deg;
    return true;
}

static int64
pattern_comp_first_hop_band(int64 node_id, CypherAstRelPattern *rp, bool reversed)
{
    int64  *nb; int16 *ty; int64 *eid; int8 *dirs; int32 n; int64 base;
    CypherRelDir d;
    int8    dir_arg;
    int64   total = 0;
    int     ti;

    /* An overlayable delta is admitted; a touched node's run comes back
     * as the view's copy (base -1), whose band is its whole length. */
    if (!graph_store_is_loaded() || graph_store_segments_edge_pending() != 0 ||
        !graph_store_edge_overlay_ready())
        return -1;
    if (!graph_store_get_neighbor_run_view(node_id, &nb, &ty, &eid, &dirs, &n, &base))
        return -1;
    d = rp->direction;
    if (reversed)
        d = (d == CYP_REL_RIGHT) ? CYP_REL_LEFT : (d == CYP_REL_LEFT) ? CYP_REL_RIGHT : d;
    dir_arg = (d == CYP_REL_RIGHT) ? 0 : (d == CYP_REL_LEFT) ? 1 : -1;
    if (rp->types.count == 0)
        return n;
    for (ti = 0; ti < rp->types.count; ti++)
    {
        CypherAstLiteralString *ts = (CypherAstLiteralString *) rp->types.items[ti];
        int16 type_id = graph_store_get_edge_type_id(ts->value);
        int32 lo = 0, hi = 0;

        if (type_id < 0)
            return -1;
        if (!graph_store_typed_run_range(base, n, type_id, dir_arg, &lo, &hi))
            return n;
        total += (hi > lo) ? (hi - lo) : 0;
    }
    return total;
}

static bool
is_literal_scalar_ast(CypherAstNode *e)
{
    return e != NULL && (e->tag == CYP_AST_LITERAL_INT || e->tag == CYP_AST_LITERAL_FLOAT ||
                         e->tag == CYP_AST_LITERAL_STRING || e->tag == CYP_AST_LITERAL_BOOL ||
                         e->tag == CYP_AST_LITERAL_NULL);
}

/* pattern_comp_native_count -- the number of paths of a comprehension's
 * pattern from `start_id` (to `end_id` when bound), walked hop by hop
 * over the store's typed bands with no SQL, such as
 * size([(a)-[:KNOWS]->(m)-[:KNOWS]->(b) | m]) for a bound pair a, b.
 * Eligible when the store is clean,
 * every hop is directed and typed with no properties or length, every
 * intermediate node pattern has no properties and at most one label
 * that the store can check as the node's type, and the comprehension
 * has no WHERE and a literal map.  The path count matches the SQL
 * chain's row count: one per edge sequence, no edge distinctness.
 * Returns false when not eligible; the SQL assembly answers. */
typedef struct PcFrontier { int64 node_id; int64 mult; } PcFrontier;

/* The sum of two path counts.  The count of paths grows with the product of
 * the hops' fan-outs, so a dense graph passes 64 bits in a few hops. */
static int64
pc_count_add(int64 a, int64 b)
{
    int64 sum;

    if (pg_add_s64_overflow(a, b, &sum))
        ereport(ERROR, (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                        errmsg("pattern comprehension matches more paths than can be counted"),
                        errhint("Add a WHERE filter or a label to the pattern.")));
    return sum;
}

static bool
pattern_comp_native_count(CypherAstPatternPath *path, bool flipped,
                          int64 start_id, bool end_bound, int64 end_id,
                          int64 *count_out)
{
    int     nhops = (path->elements.count - 1) / 2;
    int     h, i, k;
    HTAB   *cur = NULL, *nxt = NULL;
    HASHCTL ctl;
    const int16 *ntype_base;
    int64   total = 0;
    MemoryContext cx, old;

    if (nhops < 1 || nhops > 8)
        return false;
    /* The store holds every edge and judges none: under row security the
     * SQL assembly answers, under the caller's own policies (the caller
     * declines under a scope). */
    if (pdb_row_security_restricts())
        return false;
    /* Pending edge ops are overlaid per node -- a touched node's
     * run is read as the view's merged copy and scanned whole; a node
     * the base does not hold, reached through a copy with a label to
     * check, declines this row's count to the SQL assembly. */
    if (!graph_store_is_loaded() || graph_store_segments_edge_pending() != 0 ||
        !graph_store_edge_overlay_ready())
        return false;
    ntype_base = graph_store_node_type_ids_base();
    /* Every hop directed, typed, plain. */
    for (i = 1; i < path->elements.count; i += 2)
    {
        CypherAstRelPattern *rp = (CypherAstRelPattern *) path->elements.items[i];

        if (rp->direction == CYP_REL_BOTH || rp->var_length ||
            rp->properties != NULL || rp->types.count == 0)
            return false;
    }
    /* Every node plain.  The walk starts at the anchor and stops at a
     * bound end without reading either node, so labels or a map written
     * on one of them (holding the bound node to them) decline; every
     * other node, the far end of a flipped walk included, takes at most
     * one label the store checks as its type. */
    for (i = 0; i < path->elements.count; i += 2)
    {
        CypherAstNodePattern *np = (CypherAstNodePattern *) path->elements.items[i];
        bool        anchor = (i == (flipped ? path->elements.count - 1 : 0));
        bool        bound_end = end_bound &&
            (i == (flipped ? 0 : path->elements.count - 1));

        if (np->properties != NULL || np->label_or_groups.count > 0)
            return false;
        if (anchor || bound_end)
        {
            if (np->labels.count > 0)
                return false;
            continue;
        }
        if (np->labels.count > 1)
            return false;
        if (np->labels.count == 1)
        {
            int16 want;
            CypherAstLiteralString *ls = (CypherAstLiteralString *) np->labels.items[0];

            if (ntype_base == NULL || !graph_store_node_label_elidable(ls->value, &want))
                return false;
        }
    }

    cx = AllocSetContextCreate(CurrentMemoryContext, "pattern_comp_native",
                               ALLOCSET_DEFAULT_SIZES);
    old = MemoryContextSwitchTo(cx);
    memset(&ctl, 0, sizeof(ctl));
    ctl.keysize = sizeof(int64);
    ctl.entrysize = sizeof(PcFrontier);
    ctl.hcxt = cx;
    cur = hash_create("pattern_comp_frontier", 64, &ctl,
                      HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    {
        bool found;
        PcFrontier *f = hash_search(cur, &start_id, HASH_ENTER, &found);
        f->mult = 1;
    }

    for (h = 1; h <= nhops; h++)
    {
        /* The h-th hop from the anchor: element indexes follow the
         * anchor-flip mapping the SQL assembly uses. */
        int rev = flipped ? (nhops - h + 1) : h;
        CypherAstRelPattern *rp = (CypherAstRelPattern *) path->elements.items[rev * 2 - 1];
        CypherAstNodePattern *np = flipped
            ? (CypherAstNodePattern *) path->elements.items[(rev - 1) * 2]
            : (CypherAstNodePattern *) path->elements.items[rev * 2];
        CypherRelDir d = rp->direction;
        int8   dir_arg;
        int16  want = -1;
        bool   check_label = false;
        HASH_SEQ_STATUS seq;
        PcFrontier *f;

        if (flipped)
            d = (d == CYP_REL_RIGHT) ? CYP_REL_LEFT : CYP_REL_RIGHT;
        dir_arg = (d == CYP_REL_RIGHT) ? 0 : 1;
        if (np->labels.count == 1 && !(h == nhops && end_bound))
        {
            CypherAstLiteralString *ls = (CypherAstLiteralString *) np->labels.items[0];
            if (!graph_store_node_label_elidable(ls->value, &want))
            {
                MemoryContextSwitchTo(old);
                MemoryContextDelete(cx);
                return false;
            }
            check_label = true;
        }
        nxt = hash_create("pattern_comp_frontier_next", 64, &ctl,
                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        hash_seq_init(&seq, cur);
        while ((f = (PcFrontier *) hash_seq_search(&seq)) != NULL)
        {
            int64 *nb; int16 *ty; int64 *eid; int8 *dirs; int32 n; int64 base;
            int ti;

            bool copy;

            if (!graph_store_get_neighbor_run_view(f->node_id, &nb, &ty, &eid, &dirs, &n, &base))
                continue;
            copy = (base < 0);
            if (copy && (ty == NULL || dirs == NULL))
            {
                hash_seq_term(&seq);
                MemoryContextSwitchTo(old);
                MemoryContextDelete(cx);
                return false;
            }
            for (ti = 0; ti < rp->types.count; ti++)
            {
                CypherAstLiteralString *ts = (CypherAstLiteralString *) rp->types.items[ti];
                int16 type_id = graph_store_get_edge_type_id(ts->value);
                int32 lo = 0, hi = 0;

                if (type_id < 0)
                    continue;
                if (copy)
                {
                    lo = 0;
                    hi = n;
                }
                else if (!graph_store_typed_run_range(base, n, type_id, dir_arg, &lo, &hi))
                {
                    hash_seq_term(&seq);
                    MemoryContextSwitchTo(old);
                    MemoryContextDelete(cx);
                    return false;
                }
                for (k = lo; k < hi; k++)
                {
                    int64 nid;
                    bool  found;
                    PcFrontier *g;

                    if (copy && (ty[k] != type_id || dirs[k] != dir_arg))
                        continue;
                    nid = GS_RUN_ID(nb, base, k);
                    if (h == nhops && end_bound && nid != end_id)
                        continue;
                    if (check_label)
                    {
                        int32 idx = graph_store_node_index(nid);

                        if (idx < 0)
                        {
                            if (!copy)
                                continue;
                            hash_seq_term(&seq);
                            MemoryContextSwitchTo(old);
                            MemoryContextDelete(cx);
                            return false;
                        }
                        if (ntype_base[idx] != want)
                            continue;
                    }
                    g = hash_search(nxt, &nid, HASH_ENTER, &found);
                    if (!found)
                        g->mult = 0;
                    g->mult = pc_count_add(g->mult, f->mult);
                }
            }
        }
        hash_destroy(cur);
        cur = nxt;
        nxt = NULL;
    }
    {
        HASH_SEQ_STATUS seq;
        PcFrontier *f;
        hash_seq_init(&seq, cur);
        while ((f = (PcFrontier *) hash_seq_search(&seq)) != NULL)
            total = pc_count_add(total, f->mult);
    }
    MemoryContextSwitchTo(old);
    MemoryContextDelete(cx);
    graph_store_record_pattern_comp_native();
    *count_out = total;
    return true;
}

/*
 * The pattern comprehension's memo: one statement's lists, keyed by the
 * comprehension, its two bound ends and the command id, which every write
 * of the statement advances, so a list read before one of the statement's
 * own writes is never served after it.  The memo and its
 * lists live in their own context, dropped before and after every
 * statement (cypher_pattern_comp_memo_reset) and by nothing else, so
 * nothing in it outlives the statement, its snapshot or its role.  A hit
 * hands out a copy in the caller's context: a row keeps its list whatever
 * becomes of the memo.  No body planned per outer row (an EXISTS, COUNT or
 * COLLECT subquery) memoises: its plan, and so a comprehension's address,
 * is freed and may be reused by another between rows.
 */
typedef struct PatternCompMemoKey
{
    const void *pc;
    int64       start_id;
    int64       end_id;
    CommandId   cid;
} PatternCompMemoKey;

typedef struct PatternCompMemoEntry
{
    PatternCompMemoKey key;
    Datum              result;
} PatternCompMemoEntry;

static HTAB          *pattern_comp_memo = NULL;
static MemoryContext  pattern_comp_memo_cx = NULL;

void
cypher_pattern_comp_memo_reset(void)
{
    if (pattern_comp_memo_cx != NULL)
        MemoryContextDelete(pattern_comp_memo_cx);
    pattern_comp_memo_cx = NULL;
    pattern_comp_memo = NULL;
}

static void
pattern_comp_memo_key(PatternCompMemoKey *key, const void *pc, int64 start_id,
                      int64 end_id)
{
    memset(key, 0, sizeof(*key));
    key->pc = pc;
    key->start_id = start_id;
    key->end_id = end_id;
    key->cid = GetCurrentCommandId(false);
}

/* The memoised list, or (Datum) 0. */
static Datum
pattern_comp_memo_get(const void *pc, int64 start_id, int64 end_id)
{
    PatternCompMemoKey key;
    PatternCompMemoEntry *me;

    if (pattern_comp_memo == NULL)
        return (Datum) 0;
    pattern_comp_memo_key(&key, pc, start_id, end_id);
    me = (PatternCompMemoEntry *) hash_search(pattern_comp_memo, &key, HASH_FIND, NULL);
    if (me == NULL)
        return (Datum) 0;
    return PointerGetDatum(PG_DETOAST_DATUM_COPY(me->result));
}

/* Remember a list: a copy in the memo's context, since the caller's may be
 * a per-row one. */
static void
pattern_comp_memo_put(const void *pc, int64 start_id, int64 end_id, Datum list)
{
    PatternCompMemoKey key;
    PatternCompMemoEntry *me;
    MemoryContext old;
    Datum       copy;

    if (pattern_comp_memo == NULL)
    {
        HASHCTL ctl;

        pattern_comp_memo_cx = AllocSetContextCreate(TopMemoryContext,
                                                     "CypherPatternCompMemo",
                                                     ALLOCSET_DEFAULT_SIZES);
        memset(&ctl, 0, sizeof(ctl));
        ctl.keysize = sizeof(PatternCompMemoKey);
        ctl.entrysize = sizeof(PatternCompMemoEntry);
        ctl.hcxt = pattern_comp_memo_cx;
        pattern_comp_memo = hash_create("CypherPatternCompMemo", 64, &ctl,
                                        HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    }
    pattern_comp_memo_key(&key, pc, start_id, end_id);
    old = MemoryContextSwitchTo(pattern_comp_memo_cx);
    copy = PointerGetDatum(PG_DETOAST_DATUM_COPY(list));
    MemoryContextSwitchTo(old);
    /* entered only once the copy exists: no entry without its list */
    me = (PatternCompMemoEntry *) hash_search(pattern_comp_memo, &key, HASH_ENTER, NULL);
    me->result = copy;
}

/* The memo is valid only when the result depends on nothing but the
 * two ends: no WHERE, and a map expression that names no variable
 * outside the pattern (a literal, or the pattern's own nodes and
 * relationships). */
static bool
pattern_comp_expr_uses_only(CypherAstNode *expr, CypherAstPatternPath *path)
{
    int i;

    check_stack_depth();

    if (expr == NULL)
        return true;
    if (expr->tag == CYP_AST_IDENT)
    {
        const char *nm = ((CypherAstIdent *) expr)->name;

        for (i = 0; i < path->elements.count; i++)
        {
            CypherAstNode *el = path->elements.items[i];
            const char *v = (el->tag == CYP_AST_NODE_PATTERN)
                ? ((CypherAstNodePattern *) el)->variable
                : (el->tag == CYP_AST_REL_PATTERN)
                    ? ((CypherAstRelPattern *) el)->variable : NULL;

            if (v && strcmp(v, nm) == 0)
                return true;
        }
        return false;
    }
    switch (expr->tag)
    {
        case CYP_AST_LITERAL_INT:
        case CYP_AST_LITERAL_FLOAT:
        case CYP_AST_LITERAL_STRING:
        case CYP_AST_LITERAL_BOOL:
        case CYP_AST_LITERAL_NULL:
            return true;
        case CYP_AST_PROP_ACCESS:
            return pattern_comp_expr_uses_only(((CypherAstPropAccess *) expr)->expr, path);
        case CYP_AST_BINARY_OP:
        case CYP_AST_COMPARISON:
        {
            CypherAstBinaryOp *b = (CypherAstBinaryOp *) expr;
            return pattern_comp_expr_uses_only(b->left, path) &&
                   pattern_comp_expr_uses_only(b->right, path);
        }
        case CYP_AST_UNARY_OP:
            return pattern_comp_expr_uses_only(((CypherAstUnaryOp *) expr)->operand, path);
        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) expr;
            for (i = 0; i < fc->args.count; i++)
                if (!pattern_comp_expr_uses_only(fc->args.items[i], path))
                    return false;
            return true;
        }
        default:
            return false;
    }
}

/* ------------------------------------------------------------------
 * Memoised sorted array for the large-list IN path.
 *
 * One entry per backend, keyed by the list's bytes: a hit is the same
 * VARSIZE and a memcmp of the varlena, so a reused pointer with other
 * contents cannot match.  The entry lives in its own context under
 * TopMemoryContext and is dropped when a different list arrives or
 * when the statement ends (cypher_in_list_memo_reset).
 *
 * It holds the elements' in_scalar_key keys, sorted: two keys are equal
 * exactly when `=` answers true.  A list holding a map, a list or an
 * entity has no keys (scalars false) and is compared element by element.
 * ------------------------------------------------------------------ */
typedef struct InListMemo
{
    MemoryContext   cx;
    Jsonb          *key;        /* copy of the list's bytes */
    const Jsonb    *key_src;    /* the datum the copy was taken from */
    Size            key_len;
    char          **elems;      /* sorted keys of the non-null elements */
    int             count;
    bool            has_null;
    bool            scalars;    /* every non-null element has a key */
} InListMemo;

static InListMemo in_list_memo = {NULL, NULL, NULL, 0, NULL, 0, false, false};

static int
in_list_memo_cmp(const void *a, const void *b)
{
    return strcmp(*(char *const *) a, *(char *const *) b);
}

void
cypher_in_list_memo_reset(void)
{
    if (in_list_memo.cx != NULL)
        MemoryContextDelete(in_list_memo.cx);
    in_list_memo.cx = NULL;
    in_list_memo.key = NULL;
    in_list_memo.key_src = NULL;
    in_list_memo.key_len = 0;
    in_list_memo.elems = NULL;
    in_list_memo.count = 0;
    in_list_memo.has_null = false;
    in_list_memo.scalars = false;
}

/*
 * The key a scalar is filed under in IN's memo: a type letter and a
 * canonical text, two keys equal exactly when `=` answers true -- a
 * number by numeric_normalize (equal strings iff the values compare
 * equal: 1, 1.0 and 1e2 share a key), a string by its bytes, a boolean
 * by its value.  False for a null, NaN, a map, a list or an entity.
 */
static bool
in_scalar_key(const JsonbValue *v, StringInfo key)
{
    switch (v->type)
    {
        case jbvNumeric:
            /* NaN equals nothing, itself included: no key */
            if (numeric_is_nan(v->val.numeric))
                return false;
            appendStringInfoChar(key, 'n');
            appendStringInfoString(key, numeric_normalize(v->val.numeric));
            return true;
        case jbvString:
            appendStringInfoChar(key, 's');
            appendBinaryStringInfo(key, v->val.string.val, v->val.string.len);
            return true;
        case jbvBool:
            appendStringInfoString(key, v->val.boolean ? "bt" : "bf");
            return true;
        default:
            return false;
    }
}

/* in_scalar_key of a value: false unless it is a non-null scalar. */
static bool
in_datum_key(Datum d, StringInfo key)
{
    Jsonb      *jb = DatumGetJsonbP(d);
    JsonbValue  v;

    if (!JsonContainerIsScalar(&jb->root) ||
        !JsonbExtractScalar(&jb->root, &v))
        return false;
    return in_scalar_key(&v, key);
}

/* Set by the binary operator's caller, which knows the context: the IN
 * being evaluated runs inside a body planned per outer row. */
static bool in_list_in_per_row_body = false;

static const InListMemo *
in_list_memo_get(Jsonb *arr, bool per_row_body)
{
    Size len = VARSIZE(arr);

    /* A hit is the same bytes.  The same pointer with the same length
     * is the same bytes without reading them: a list carried through
     * the rows is one datum shared by every row (cypher_row_copy shares
     * parent values), nothing outside a body planned per outer row frees
     * a value a row holds before the statement ends, and the memo is
     * dropped with the statement, so the address cannot have been reused
     * for another list meanwhile.  Inside such a body (an EXISTS, COUNT
     * or COLLECT subquery, a FOREACH) the body's memory goes with each
     * outer row, so an address may come back holding another list of the
     * same length: there, and for a different pointer, the bytes are
     * compared. */
    if (in_list_memo.key != NULL && in_list_memo.key_len == len &&
        ((in_list_memo.key_src == arr && !per_row_body) ||
         memcmp(in_list_memo.key, arr, len) == 0))
    {
        in_list_memo.key_src = arr;
        return &in_list_memo;
    }

    cypher_in_list_memo_reset();
    in_list_memo.cx = AllocSetContextCreate(TopMemoryContext,
                                            "CypherInListMemo",
                                            ALLOCSET_DEFAULT_SIZES);
    {
        MemoryContext   old = MemoryContextSwitchTo(in_list_memo.cx);
        JsonbIterator  *it;
        JsonbValue      v;
        JsonbIteratorToken r;
        int             elem_count = 0;

        in_list_memo.key = (Jsonb *) palloc(len);
        memcpy(in_list_memo.key, arr, len);
        in_list_memo.key_src = arr;
        in_list_memo.key_len = len;
        in_list_memo.count = 0;
        in_list_memo.has_null = false;
        in_list_memo.scalars = true;

        /* Count first, then allocate exactly. */
        it = JsonbIteratorInit(&arr->root);
        while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
            if (r == WJB_ELEM)
                elem_count++;
        in_list_memo.elems = palloc(sizeof(char *) * (elem_count > 0 ? elem_count : 1));

        it = JsonbIteratorInit(&arr->root);
        while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            StringInfoData key;

            if (r != WJB_ELEM)
                continue;
            if (v.type == jbvNull)
            {
                in_list_memo.has_null = true;
                continue;
            }
            initStringInfo(&key);
            if (!in_scalar_key(&v, &key))
            {
                /* a map, a list or an entity: compared element by
                 * element, as `=` compares it */
                in_list_memo.scalars = false;
                in_list_memo.count = 0;
                break;
            }
            in_list_memo.elems[in_list_memo.count++] = key.data;
        }
        if (in_list_memo.count > 1)
            qsort(in_list_memo.elems, in_list_memo.count, sizeof(char *),
                  in_list_memo_cmp);
        MemoryContextSwitchTo(old);
    }
    return &in_list_memo;
}

/* A member of a JSON object, or NULL. */
static JsonbValue *
eq_member(Jsonb *jb, const char *name)
{
    JsonbValue  key;

    key.type = jbvString;
    key.val.string.val = (char *) name;
    key.val.string.len = (int) strlen(name);
    return findJsonbValueFromContainer(&jb->root, JB_FOBJECT, &key);
}

/*
 * The entity a JSON object stands for, by the shape the builders give it
 * (the shape write_value_holds_entity reads): 1 for a node (`_id` and
 * `_labels`), 2 for a relationship (`_id`, `_type`, `_start`, `_end`), 0
 * for a map.  *id gets the `_id`.
 */
static int
eq_entity_kind(Jsonb *jb, JsonbValue **id)
{
    JsonbValue *idv = eq_member(jb, PDB_KEY_SYS_ID);

    if (idv == NULL || idv->type != jbvNumeric)
        return 0;
    *id = idv;
    if (eq_member(jb, PDB_KEY_SYS_LABELS) != NULL)
        return 1;
    if (eq_member(jb, PDB_KEY_SYS_TYPE) != NULL &&
        eq_member(jb, PDB_KEY_SYS_START) != NULL &&
        eq_member(jb, PDB_KEY_SYS_END) != NULL)
        return 2;
    return 0;
}

/*
 * `=` between two JSON objects when either is a node or a relationship:
 * an entity equals the same kind of entity with the same id and nothing
 * else -- identity, never a comparison of members, where a property
 * stored as JSON null would make the answer null.  -1 when neither is an
 * entity (two maps, compared member by member).
 */
static int
eq_entities(Jsonb *l, Jsonb *r)
{
    JsonbValue *lid = NULL,
               *rid = NULL;
    int         lk = eq_entity_kind(l, &lid);
    int         rk = eq_entity_kind(r, &rid);

    if (lk == 0 && rk == 0)
        return -1;
    if (lk != rk)
        return 0;
    return DatumGetInt32(DirectFunctionCall2(numeric_cmp,
                                             NumericGetDatum(lid->val.numeric),
                                             NumericGetDatum(rid->val.numeric))) == 0;
}

static Datum
eval_binop(CypherBinOp op, Datum left, Datum right)
{
    bool left_null = (DatumGetPointer(left) == NULL) ||
                     cypher_jsonb_is_null_value(left);
    bool right_null = (DatumGetPointer(right) == NULL) ||
                      cypher_jsonb_is_null_value(right);

    check_stack_depth();

    /* Boolean operators: type-check both operands first.  Cypher spec
     * rejects non-boolean operands as InvalidArgumentType (compile-
     * time SyntaxError).  Enforced at runtime. */
    if (op == CYP_OP_AND || op == CYP_OP_OR || op == CYP_OP_XOR)
    {
        cypher_require_boolean_operand(left,
            op == CYP_OP_AND ? "AND" : op == CYP_OP_OR ? "OR" : "XOR");
        cypher_require_boolean_operand(right,
            op == CYP_OP_AND ? "AND" : op == CYP_OP_OR ? "OR" : "XOR");
    }

    /* NULL propagation for most operators */
    if (left_null || right_null)
    {
        /* AND/OR have special null handling */
        if (op == CYP_OP_AND)
        {
            if (left_null && right_null)
                return cypher_make_jsonb_null();
            if (!left_null && !cypher_jsonb_to_bool(left))
                return cypher_make_jsonb_bool(false);
            if (!right_null && !cypher_jsonb_to_bool(right))
                return cypher_make_jsonb_bool(false);
            return cypher_make_jsonb_null();
        }
        if (op == CYP_OP_OR)
        {
            if (!left_null && cypher_jsonb_to_bool(left))
                return cypher_make_jsonb_bool(true);
            if (!right_null && cypher_jsonb_to_bool(right))
                return cypher_make_jsonb_bool(true);
            /* Neither side is true, and one is NULL. */
            return cypher_make_jsonb_null();
        }
        /* IN has its own ternary null logic (handled in switch below) */
        if (op == CYP_OP_IN || op == CYP_OP_ARRAY_CONTAINS)
            goto eval_switch;
        /* EQ/NEQ with NULL */
        if (op == CYP_OP_EQ)
            return cypher_make_jsonb_null();
        if (op == CYP_OP_NEQ)
            return cypher_make_jsonb_null();
        return cypher_make_jsonb_null();
    }

eval_switch:

    switch (op)
    {
        /* Arithmetic */
        case CYP_OP_ADD:
        {
            /* Cypher + operator: list concat, string concat, or numeric add */
            Jsonb *ljb = DatumGetJsonbP(left);
            Jsonb *rjb = DatumGetJsonbP(right);
            bool left_is_array = JsonContainerIsArray(&ljb->root) &&
                                 !JsonContainerIsScalar(&ljb->root);
            bool right_is_array = JsonContainerIsArray(&rjb->root) &&
                                  !JsonContainerIsScalar(&rjb->root);
            bool left_is_string = false;
            bool right_is_string = false;

            /* List concatenation: [1,2] + [3,4] = [1,2,3,4] */
            if (left_is_array && right_is_array)
            {
                JsonbParseState *ps = NULL;
                JsonbIterator *it;
                JsonbValue v;
                JsonbIteratorToken r;
                JsonbValue *result;
                int depth;

                pushJsonbValue(&ps, WJB_BEGIN_ARRAY, NULL);

                /* Append all elements from left array (skip outermost delimiters only) */
                it = JsonbIteratorInit(&ljb->root);
                depth = 0;
                while ((r = JsonbIteratorNext(&it, &v, false)) != WJB_DONE)
                {
                    if (r == WJB_BEGIN_ARRAY)
                    {
                        depth++;
                        if (depth == 1) continue;  /* Skip outermost [ */
                    }
                    if (r == WJB_END_ARRAY)
                    {
                        depth--;
                        if (depth == 0) continue;  /* Skip outermost ] */
                    }
                    pushJsonbValue(&ps, r, r < WJB_BEGIN_ARRAY ? &v : NULL);
                }

                /* Append all elements from right array */
                it = JsonbIteratorInit(&rjb->root);
                depth = 0;
                while ((r = JsonbIteratorNext(&it, &v, false)) != WJB_DONE)
                {
                    if (r == WJB_BEGIN_ARRAY)
                    {
                        depth++;
                        if (depth == 1) continue;
                    }
                    if (r == WJB_END_ARRAY)
                    {
                        depth--;
                        if (depth == 0) continue;
                    }
                    pushJsonbValue(&ps, r, r < WJB_BEGIN_ARRAY ? &v : NULL);
                }

                result = pushJsonbValue(&ps, WJB_END_ARRAY, NULL);
                return JsonbPGetDatum(JsonbValueToJsonb(result));
            }

            /* List + scalar: append element to list */
            if (left_is_array && !right_is_array)
            {
                JsonbParseState *ps = NULL;
                JsonbIterator *it;
                JsonbValue v;
                JsonbIteratorToken r;
                JsonbValue *result;
                int depth;

                pushJsonbValue(&ps, WJB_BEGIN_ARRAY, NULL);

                it = JsonbIteratorInit(&ljb->root);
                depth = 0;
                while ((r = JsonbIteratorNext(&it, &v, false)) != WJB_DONE)
                {
                    if (r == WJB_BEGIN_ARRAY) { depth++; if (depth == 1) continue; }
                    if (r == WJB_END_ARRAY) { depth--; if (depth == 0) continue; }
                    pushJsonbValue(&ps, r, r < WJB_BEGIN_ARRAY ? &v : NULL);
                }

                /* Append scalar element */
                if (JsonContainerIsScalar(&rjb->root))
                {
                    JsonbValue sv;
                    JsonbExtractScalar(&rjb->root, &sv);
                    pushJsonbValue(&ps, WJB_ELEM, &sv);
                }
                else
                {
                    JsonbValue bval;
                    bval.type = jbvBinary;
                    bval.val.binary.data = &rjb->root;
                    bval.val.binary.len = VARSIZE(rjb) - VARHDRSZ;
                    pushJsonbValue(&ps, WJB_ELEM, &bval);
                }

                result = pushJsonbValue(&ps, WJB_END_ARRAY, NULL);
                return JsonbPGetDatum(JsonbValueToJsonb(result));
            }

            /* Scalar + list: prepend element to list */
            if (!left_is_array && right_is_array)
            {
                JsonbParseState *ps = NULL;
                JsonbIterator *it;
                JsonbValue v;
                JsonbIteratorToken r;
                JsonbValue *result;
                int depth;

                pushJsonbValue(&ps, WJB_BEGIN_ARRAY, NULL);

                /* Prepend scalar element */
                if (JsonContainerIsScalar(&ljb->root))
                {
                    JsonbValue sv;
                    JsonbExtractScalar(&ljb->root, &sv);
                    pushJsonbValue(&ps, WJB_ELEM, &sv);
                }
                else
                {
                    JsonbValue bval;
                    bval.type = jbvBinary;
                    bval.val.binary.data = &ljb->root;
                    bval.val.binary.len = VARSIZE(ljb) - VARHDRSZ;
                    pushJsonbValue(&ps, WJB_ELEM, &bval);
                }

                it = JsonbIteratorInit(&rjb->root);
                depth = 0;
                while ((r = JsonbIteratorNext(&it, &v, false)) != WJB_DONE)
                {
                    if (r == WJB_BEGIN_ARRAY) { depth++; if (depth == 1) continue; }
                    if (r == WJB_END_ARRAY) { depth--; if (depth == 0) continue; }
                    pushJsonbValue(&ps, r, r < WJB_BEGIN_ARRAY ? &v : NULL);
                }

                result = pushJsonbValue(&ps, WJB_END_ARRAY, NULL);
                return JsonbPGetDatum(JsonbValueToJsonb(result));
            }

            if (JsonContainerIsScalar(&ljb->root))
            {
                JsonbValue sv;
                JsonbExtractScalar(&ljb->root, &sv);
                left_is_string = (sv.type == jbvString);
            }
            if (JsonContainerIsScalar(&rjb->root))
            {
                JsonbValue sv;
                JsonbExtractScalar(&rjb->root, &sv);
                right_is_string = (sv.type == jbvString);
            }

            if (left_is_string || right_is_string)
            {
                /* String concatenation */
                char *ls = cypher_jsonb_to_display_cstring(left);
                char *rs = cypher_jsonb_to_display_cstring(right);
                char *combined;
                Datum result;

                if (!ls) ls = pstrdup("");
                if (!rs) rs = pstrdup("");
                combined = palloc(strlen(ls) + strlen(rs) + 1);
                sprintf(combined, "%s%s", ls, rs);
                result = cypher_make_jsonb_string(combined);
                pfree(combined);
                return result;
            }
            else
            {
                /* Temporal arithmetic: date/datetime/time/localtime + duration.
                 * cypher_temporal_add handles all cases — it reads
                 * year/month/day if present (else 0/1/1) and emits a
                 * map with the same shape as the input. */
                #define HAS_FIELD(d, k) ({ \
                    Datum _f = cypher_jsonb_get_field((d), (k)); \
                    DatumGetPointer(_f) != NULL && \
                        !cypher_jsonb_is_null_value(_f); \
                })
                bool left_is_temporal = cypher_temporal_is_date(left) ||
                    /* time/localtime: has hour but no year */
                    (HAS_FIELD(left, "hour") && !HAS_FIELD(left, "year"));
                bool right_is_temporal = cypher_temporal_is_date(right) ||
                    (HAS_FIELD(right, "hour") && !HAS_FIELD(right, "year"));
                #undef HAS_FIELD

                if (left_is_temporal && cypher_temporal_is_duration(right))
                    return cypher_temporal_add(left, right);
                if (cypher_temporal_is_duration(left) && right_is_temporal)
                    return cypher_temporal_add(right, left);
                /* duration + duration → combined duration */
                if (cypher_temporal_is_duration(left) && cypher_temporal_is_duration(right))
                    return cypher_temporal_duration_add(left, right);

                /*
                 * Numeric addition — return null if either operand is
                 * not a number (openCypher type safety).
                 */
                if (!cypher_jsonb_is_numeric(left) ||
                    !cypher_jsonb_is_numeric(right))
                    return cypher_make_jsonb_null();
                return cypher_make_jsonb_float(
                    cypher_jsonb_to_float8(left) +
                    cypher_jsonb_to_float8(right));
            }
        }
        case CYP_OP_CONCAT:
        {
            /* GQL/Cypher 25 || operator: string and list concatenation */
            Jsonb *ljb = DatumGetJsonbP(left);
            Jsonb *rjb = DatumGetJsonbP(right);
            bool left_is_array = JsonContainerIsArray(&ljb->root) &&
                                 !JsonContainerIsScalar(&ljb->root);
            bool right_is_array = JsonContainerIsArray(&rjb->root) &&
                                  !JsonContainerIsScalar(&rjb->root);

            /* List concatenation: [1,2] || [3,4] = [1,2,3,4] */
            if (left_is_array && right_is_array)
            {
                JsonbParseState *ps = NULL;
                JsonbIterator *it;
                JsonbValue v;
                JsonbIteratorToken r;
                JsonbValue *result;
                int depth;

                pushJsonbValue(&ps, WJB_BEGIN_ARRAY, NULL);

                it = JsonbIteratorInit(&ljb->root);
                depth = 0;
                while ((r = JsonbIteratorNext(&it, &v, false)) != WJB_DONE)
                {
                    if (r == WJB_BEGIN_ARRAY) { depth++; if (depth == 1) continue; }
                    if (r == WJB_END_ARRAY) { depth--; if (depth == 0) continue; }
                    pushJsonbValue(&ps, r, r < WJB_BEGIN_ARRAY ? &v : NULL);
                }

                it = JsonbIteratorInit(&rjb->root);
                depth = 0;
                while ((r = JsonbIteratorNext(&it, &v, false)) != WJB_DONE)
                {
                    if (r == WJB_BEGIN_ARRAY) { depth++; if (depth == 1) continue; }
                    if (r == WJB_END_ARRAY) { depth--; if (depth == 0) continue; }
                    pushJsonbValue(&ps, r, r < WJB_BEGIN_ARRAY ? &v : NULL);
                }

                result = pushJsonbValue(&ps, WJB_END_ARRAY, NULL);
                return JsonbPGetDatum(JsonbValueToJsonb(result));
            }

            /* List || scalar: append element */
            if (left_is_array && !right_is_array)
            {
                JsonbParseState *ps = NULL;
                JsonbIterator *it;
                JsonbValue v;
                JsonbIteratorToken r;
                JsonbValue *result;
                int depth;

                pushJsonbValue(&ps, WJB_BEGIN_ARRAY, NULL);

                it = JsonbIteratorInit(&ljb->root);
                depth = 0;
                while ((r = JsonbIteratorNext(&it, &v, false)) != WJB_DONE)
                {
                    if (r == WJB_BEGIN_ARRAY) { depth++; if (depth == 1) continue; }
                    if (r == WJB_END_ARRAY) { depth--; if (depth == 0) continue; }
                    pushJsonbValue(&ps, r, r < WJB_BEGIN_ARRAY ? &v : NULL);
                }

                if (JsonContainerIsScalar(&rjb->root))
                {
                    JsonbValue sv;
                    JsonbExtractScalar(&rjb->root, &sv);
                    pushJsonbValue(&ps, WJB_ELEM, &sv);
                }
                else
                {
                    JsonbValue bval;
                    bval.type = jbvBinary;
                    bval.val.binary.data = &rjb->root;
                    bval.val.binary.len = VARSIZE(rjb) - VARHDRSZ;
                    pushJsonbValue(&ps, WJB_ELEM, &bval);
                }

                result = pushJsonbValue(&ps, WJB_END_ARRAY, NULL);
                return JsonbPGetDatum(JsonbValueToJsonb(result));
            }

            /* Scalar || list: prepend element */
            if (!left_is_array && right_is_array)
            {
                JsonbParseState *ps = NULL;
                JsonbIterator *it;
                JsonbValue v;
                JsonbIteratorToken r;
                JsonbValue *result;
                int depth;

                pushJsonbValue(&ps, WJB_BEGIN_ARRAY, NULL);

                if (JsonContainerIsScalar(&ljb->root))
                {
                    JsonbValue sv;
                    JsonbExtractScalar(&ljb->root, &sv);
                    pushJsonbValue(&ps, WJB_ELEM, &sv);
                }
                else
                {
                    JsonbValue bval;
                    bval.type = jbvBinary;
                    bval.val.binary.data = &ljb->root;
                    bval.val.binary.len = VARSIZE(ljb) - VARHDRSZ;
                    pushJsonbValue(&ps, WJB_ELEM, &bval);
                }

                it = JsonbIteratorInit(&rjb->root);
                depth = 0;
                while ((r = JsonbIteratorNext(&it, &v, false)) != WJB_DONE)
                {
                    if (r == WJB_BEGIN_ARRAY) { depth++; if (depth == 1) continue; }
                    if (r == WJB_END_ARRAY) { depth--; if (depth == 0) continue; }
                    pushJsonbValue(&ps, r, r < WJB_BEGIN_ARRAY ? &v : NULL);
                }

                result = pushJsonbValue(&ps, WJB_END_ARRAY, NULL);
                return JsonbPGetDatum(JsonbValueToJsonb(result));
            }

            /* String concatenation (both scalars) */
            {
                char *ls = cypher_jsonb_to_display_cstring(left);
                char *rs = cypher_jsonb_to_display_cstring(right);
                char *combined;
                Datum result;

                if (!ls) ls = pstrdup("");
                if (!rs) rs = pstrdup("");
                combined = palloc(strlen(ls) + strlen(rs) + 1);
                sprintf(combined, "%s%s", ls, rs);
                result = cypher_make_jsonb_string(combined);
                pfree(combined);
                return result;
            }
        }
        case CYP_OP_SUB:
        {
            #define HAS_FIELD2(d, k) ({ \
                Datum _f = cypher_jsonb_get_field((d), (k)); \
                DatumGetPointer(_f) != NULL && \
                    !cypher_jsonb_is_null_value(_f); \
            })
            bool left_is_temporal = cypher_temporal_is_date(left) ||
                (HAS_FIELD2(left, "hour") && !HAS_FIELD2(left, "year"));
            #undef HAS_FIELD2

            /* Temporal arithmetic: date/datetime/time - duration */
            if (left_is_temporal && cypher_temporal_is_duration(right))
                return cypher_temporal_sub(left, right);
            /* datetime - datetime → duration */
            if (cypher_temporal_is_date(left) && cypher_temporal_is_date(right))
                return cypher_temporal_date_diff(right, left);

            /* duration - duration → combined duration: implement as
             * duration + (-duration). */
            if (cypher_temporal_is_duration(left) &&
                cypher_temporal_is_duration(right))
            {
                Datum neg_right = cypher_temporal_duration_mul(right,
                                  cypher_make_jsonb_int(-1));
                return cypher_temporal_duration_add(left, neg_right);
            }

            if (!cypher_jsonb_is_numeric(left) ||
                !cypher_jsonb_is_numeric(right))
                return cypher_make_jsonb_null();
            return cypher_make_jsonb_float(
                cypher_jsonb_to_float8(left) -
                cypher_jsonb_to_float8(right));
        }
        case CYP_OP_MUL:
        {
            /* duration * number or number * duration */
            if (cypher_temporal_is_duration(left) && cypher_jsonb_is_numeric(right))
                return cypher_temporal_duration_mul(left, right);
            if (cypher_jsonb_is_numeric(left) && cypher_temporal_is_duration(right))
                return cypher_temporal_duration_mul(right, left);
            if (!cypher_jsonb_is_numeric(left) ||
                !cypher_jsonb_is_numeric(right))
                return cypher_make_jsonb_null();
            return cypher_make_jsonb_float(
                cypher_jsonb_to_float8(left) *
                cypher_jsonb_to_float8(right));
        }
        case CYP_OP_DIV:
        {
            double rv, lv;
            /* duration / number */
            if (cypher_temporal_is_duration(left) && cypher_jsonb_is_numeric(right))
                return cypher_temporal_duration_div(left, right);
            if (!cypher_jsonb_is_numeric(left) ||
                !cypher_jsonb_is_numeric(right))
                return cypher_make_jsonb_null();
            lv = cypher_jsonb_to_float8(left);
            rv = cypher_jsonb_to_float8(right);
            /* A float divided by zero follows IEEE 754, as Java's double
             * division does in Neo4j: 0/0 is NaN, any other value over 0
             * is an infinity of its sign. */
            return cypher_make_jsonb_float(lv / rv);
        }
        case CYP_OP_MOD:
        {
            double rv;
            if (!cypher_jsonb_is_numeric(left) ||
                !cypher_jsonb_is_numeric(right))
                return cypher_make_jsonb_null();
            rv = cypher_jsonb_to_float8(right);
            /* A float remainder by zero is NaN, as Java's % gives. */
            return cypher_make_jsonb_float(
                fmod(cypher_jsonb_to_float8(left), rv));
        }
        case CYP_OP_POW:
        {
            if (!cypher_jsonb_is_numeric(left) ||
                !cypher_jsonb_is_numeric(right))
                return cypher_make_jsonb_null();
            return cypher_make_jsonb_float(
                pow(cypher_jsonb_to_float8(left),
                    cypher_jsonb_to_float8(right)));
        }

        /* Comparison */
        case CYP_OP_EQ:
        case CYP_OP_NEQ:
        {
            /* Lists: element-wise with null propagation. */
            Jsonb *lj = DatumGetJsonbP(left);
            Jsonb *rj = DatumGetJsonbP(right);
            bool l_arr = !JsonContainerIsScalar(&lj->root) &&
                         JsonContainerIsArray(&lj->root);
            bool r_arr = !JsonContainerIsScalar(&rj->root) &&
                         JsonContainerIsArray(&rj->root);
            if (l_arr && r_arr)
            {
                Datum eq_result = cypher_list_eq(left, right);
                if (op == CYP_OP_EQ)
                    return eq_result;
                if (DatumGetPointer(eq_result) == NULL ||
                    cypher_jsonb_is_null_value(eq_result))
                    return cypher_make_jsonb_null();
                return cypher_make_jsonb_bool(
                    !cypher_jsonb_to_bool(eq_result));
            }
            /* Type-mismatch: lists vs non-lists are unequal (no null-prop). */
            if (l_arr != r_arr)
                return cypher_make_jsonb_bool(op == CYP_OP_NEQ);

            /* Numeric: use PG numeric_cmp to preserve precision (float8
             * loses bits for ints above ~2^53).  NaN follows IEEE:
             * not equal to anything. */
            if (cypher_jsonb_is_numeric(left) &&
                cypher_jsonb_is_numeric(right))
            {
                double lv = cypher_jsonb_to_float8(left);
                double rv = cypher_jsonb_to_float8(right);
                bool eq;
                if (lv != lv || rv != rv)
                    eq = false;
                else
                {
                    int cmp = cypher_jsonb_compare(left, right);
                    eq = (cmp == 0);
                }
                return cypher_make_jsonb_bool(
                    op == CYP_OP_EQ ? eq : !eq);
            }
            /* Type-mismatch (e.g. string vs number): unequal. */
            {
                int type_l = cypher_jsonb_type_order(left);
                int type_r = cypher_jsonb_type_order(right);
                if (type_l != type_r)
                    return cypher_make_jsonb_bool(op == CYP_OP_NEQ);
            }
            /* Nodes and relationships: by identity (eq_entities). */
            if (!JsonContainerIsScalar(&lj->root) &&
                JsonContainerIsObject(&lj->root) &&
                !JsonContainerIsScalar(&rj->root) &&
                JsonContainerIsObject(&rj->root))
            {
                int         same = eq_entities(lj, rj);

                if (same >= 0)
                    return cypher_make_jsonb_bool(op == CYP_OP_EQ ? same == 1
                                                  : same == 0);
            }
            /* Maps: recurse with null propagation.  Two maps are
             * equal iff they have the same keys and all corresponding
             * values are equal; if any pair is equal-to-null
             * (because either side is null), the whole map result is
             * null. */
            if (!JsonContainerIsScalar(&lj->root) &&
                JsonContainerIsObject(&lj->root) &&
                !JsonContainerIsScalar(&rj->root) &&
                JsonContainerIsObject(&rj->root))
            {
                int n_l = (int) JsonContainerSize(&lj->root);
                int n_r = (int) JsonContainerSize(&rj->root);
                bool any_null = false;
                JsonbIterator *it;
                JsonbValue v;
                JsonbIteratorToken r_tok;

                if (n_l != n_r)
                    return cypher_make_jsonb_bool(op == CYP_OP_NEQ);

                /* Walk left's keys; for each, look up right's value
                 * and recurse on the pair. */
                it = JsonbIteratorInit(&lj->root);
                r_tok = JsonbIteratorNext(&it, &v, true);  /* BEGIN_OBJECT */
                while ((r_tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
                {
                    if (r_tok == WJB_KEY)
                    {
                        char *key = pnstrdup(v.val.string.val,
                                             v.val.string.len);
                        Datum lval, rval;
                        Datum sub_eq;

                        r_tok = JsonbIteratorNext(&it, &v, true);
                        lval = JsonbPGetDatum(JsonbValueToJsonb(&v));
                        rval = cypher_jsonb_get_field(right, key);

                        if (DatumGetPointer(rval) == NULL)
                        {
                            pfree(key);
                            return cypher_make_jsonb_bool(
                                op == CYP_OP_NEQ);
                        }

                        sub_eq = eval_binop(CYP_OP_EQ, lval, rval);
                        pfree(key);
                        if (DatumGetPointer(sub_eq) == NULL ||
                            cypher_jsonb_is_null_value(sub_eq))
                        {
                            any_null = true;
                            continue;
                        }
                        if (!cypher_jsonb_to_bool(sub_eq))
                            return cypher_make_jsonb_bool(
                                op == CYP_OP_NEQ);
                    }
                    else if (r_tok == WJB_END_OBJECT)
                        break;
                }
                if (any_null)
                    return cypher_make_jsonb_null();
                return cypher_make_jsonb_bool(op == CYP_OP_EQ);
            }
            /* Strings / bools / scalars: strcmp on serialized form. */
            {
                char *ls = cypher_jsonb_to_cstring(left);
                char *rs = cypher_jsonb_to_cstring(right);
                bool eq = (ls && rs) ? (strcmp(ls, rs) == 0) : false;
                if (ls) pfree(ls);
                if (rs) pfree(rs);
                return cypher_make_jsonb_bool(
                    op == CYP_OP_EQ ? eq : !eq);
            }
        }
        case CYP_OP_LT:
        case CYP_OP_GT:
        case CYP_OP_LTE:
        case CYP_OP_GTE:
        {
            /*
             * Per openCypher spec, ordering comparisons between incompatible
             * types (e.g., number vs string) return null.  ORDER BY still
             * uses cypher_jsonb_compare() (which needs a total order),
             * but WHERE-clause comparisons must return null for type mismatches.
             *
             * type_order groups MAP/NODE/REL into bucket 5; ordering must
             * distinguish them since `() < [:T]` should be null,
             * not a valid comparison.  Probe the JSONB shapes directly
             * for the entity-vs-entity / entity-vs-map cases.
             */
            int type_l = cypher_jsonb_type_order(left);
            int type_r = cypher_jsonb_type_order(right);

            if (type_l != type_r)
                return cypher_make_jsonb_null();

            /* Both bucket 5 — distinguish NODE / REL / plain MAP / PATH. */
            if (type_l == 5)
            {
                Jsonb *lj = DatumGetJsonbP(left);
                Jsonb *rj = DatumGetJsonbP(right);
                bool l_is_path = !JsonContainerIsScalar(&lj->root) &&
                                 JsonContainerIsArray(&lj->root);
                bool r_is_path = !JsonContainerIsScalar(&rj->root) &&
                                 JsonContainerIsArray(&rj->root);
                /* A path is an array here, not an object; only two
                 * objects are told apart below, by their system keys. */
                if (!l_is_path && !r_is_path)
                {
                    Datum l_type = cypher_jsonb_get_field(left, PDB_KEY_SYS_TYPE);
                    Datum l_lab  = cypher_jsonb_get_field(left, PDB_KEY_SYS_LABELS);
                    Datum r_type = cypher_jsonb_get_field(right, PDB_KEY_SYS_TYPE);
                    Datum r_lab  = cypher_jsonb_get_field(right, PDB_KEY_SYS_LABELS);
                    int l_kind = 0;  /* 0=map, 1=node, 2=rel */
                    int r_kind = 0;
                    if (DatumGetPointer(l_type) != NULL &&
                        !cypher_jsonb_is_null_value(l_type))
                        l_kind = 2;
                    else if (DatumGetPointer(l_lab) != NULL &&
                             !cypher_jsonb_is_null_value(l_lab))
                        l_kind = 1;
                    if (DatumGetPointer(r_type) != NULL &&
                        !cypher_jsonb_is_null_value(r_type))
                        r_kind = 2;
                    else if (DatumGetPointer(r_lab) != NULL &&
                             !cypher_jsonb_is_null_value(r_lab))
                        r_kind = 1;
                    if (l_kind != r_kind)
                        return cypher_make_jsonb_null();
                    /* Same entity kind: still null for ordering ops
                     * because nodes/rels don't have a natural order
                     * per Cypher spec. */
                    if (l_kind != 0)
                        return cypher_make_jsonb_null();
                }
            }
            /* Lists: ordering is element-wise but only when both are
             * lists (not list vs entity).  Null elements yield null
             * for the whole comparison (3-valued logic). */
            {
                Jsonb *lj = DatumGetJsonbP(left);
                Jsonb *rj = DatumGetJsonbP(right);
                bool l_arr = !JsonContainerIsScalar(&lj->root) &&
                             JsonContainerIsArray(&lj->root);
                bool r_arr = !JsonContainerIsScalar(&rj->root) &&
                             JsonContainerIsArray(&rj->root);
                if (l_arr && r_arr)
                {
                    JsonbIterator *it_l = JsonbIteratorInit(&lj->root);
                    JsonbIterator *it_r = JsonbIteratorInit(&rj->root);
                    JsonbValue v_l, v_r;
                    JsonbIteratorToken t_l, t_r;
                    int cmp_result = 0;
                    bool decided = false;
                    bool any_null = false;

                    (void) JsonbIteratorNext(&it_l, &v_l, true);
                    (void) JsonbIteratorNext(&it_r, &v_r, true);
                    for (;;)
                    {
                        Datum da, db;
                        bool ea_null, eb_null;
                        int elem_cmp;

                        t_l = JsonbIteratorNext(&it_l, &v_l, true);
                        t_r = JsonbIteratorNext(&it_r, &v_r, true);

                        if (t_l == WJB_END_ARRAY && t_r == WJB_END_ARRAY)
                            break;
                        if (t_l == WJB_END_ARRAY)
                        {
                            cmp_result = -1;
                            decided = true;
                            break;
                        }
                        if (t_r == WJB_END_ARRAY)
                        {
                            cmp_result = 1;
                            decided = true;
                            break;
                        }

                        da = JsonbPGetDatum(JsonbValueToJsonb(&v_l));
                        db = JsonbPGetDatum(JsonbValueToJsonb(&v_r));
                        ea_null = cypher_jsonb_is_null_value(da);
                        eb_null = cypher_jsonb_is_null_value(db);
                        if (ea_null || eb_null)
                        {
                            /* Any null element makes ordering undecidable */
                            any_null = true;
                            return cypher_make_jsonb_null();
                        }
                        elem_cmp = cypher_jsonb_compare(da, db);
                        if (elem_cmp != 0)
                        {
                            cmp_result = (elem_cmp < 0) ? -1 : 1;
                            decided = true;
                            break;
                        }
                    }

                    (void) any_null;
                    if (!decided)
                        cmp_result = 0;

                    switch (op)
                    {
                        case CYP_OP_LT:  return cypher_make_jsonb_bool(cmp_result < 0);
                        case CYP_OP_GT:  return cypher_make_jsonb_bool(cmp_result > 0);
                        case CYP_OP_LTE: return cypher_make_jsonb_bool(cmp_result <= 0);
                        case CYP_OP_GTE: return cypher_make_jsonb_bool(cmp_result >= 0);
                        default:         return cypher_make_jsonb_null();
                    }
                }
            }

            /* IEEE NaN: < <= >= > all return false vs anything. */
            if (cypher_jsonb_is_numeric(left) &&
                cypher_jsonb_is_numeric(right))
            {
                double lv = cypher_jsonb_to_float8(left);
                double rv = cypher_jsonb_to_float8(right);
                if (lv != lv || rv != rv)
                    return cypher_make_jsonb_bool(false);
            }
            {
                int cmp = cypher_jsonb_compare(left, right);
                switch (op)
                {
                    case CYP_OP_LT:  return cypher_make_jsonb_bool(cmp < 0);
                    case CYP_OP_GT:  return cypher_make_jsonb_bool(cmp > 0);
                    case CYP_OP_LTE: return cypher_make_jsonb_bool(cmp <= 0);
                    case CYP_OP_GTE: return cypher_make_jsonb_bool(cmp >= 0);
                    default:         return cypher_make_jsonb_null();
                }
            }
        }

        /* Boolean — operand type-checked at the top of eval_binop.
         * Null cases handled in the early NULL propagation block. */
        case CYP_OP_AND:
            return cypher_make_jsonb_bool(
                cypher_jsonb_to_bool(left) && cypher_jsonb_to_bool(right));
        case CYP_OP_OR:
            return cypher_make_jsonb_bool(
                cypher_jsonb_to_bool(left) || cypher_jsonb_to_bool(right));
        case CYP_OP_XOR:
            return cypher_make_jsonb_bool(
                cypher_jsonb_to_bool(left) != cypher_jsonb_to_bool(right));

        /* String predicates: non-string operand → null per Cypher spec */
        case CYP_OP_STARTS_WITH:
        case CYP_OP_ENDS_WITH:
        case CYP_OP_CONTAINS:
        {
            const char *l_type = cypher_jsonb_type_name(left);
            const char *r_type = cypher_jsonb_type_name(right);
            char *ls, *rs;
            bool result = false;

            if (strcmp(l_type, "STRING") != 0 ||
                strcmp(r_type, "STRING") != 0)
                return cypher_make_jsonb_null();

            ls = cypher_jsonb_to_cstring(left);
            rs = cypher_jsonb_to_cstring(right);
            if (ls && rs)
            {
                if (op == CYP_OP_STARTS_WITH)
                    result = (strncmp(ls, rs, strlen(rs)) == 0);
                else if (op == CYP_OP_ENDS_WITH)
                {
                    int llen = strlen(ls);
                    int rlen = strlen(rs);
                    if (rlen <= llen)
                        result = (strcmp(ls + llen - rlen, rs) == 0);
                }
                else  /* CYP_OP_CONTAINS */
                    result = (strstr(ls, rs) != NULL);
            }
            if (ls) pfree(ls);
            if (rs) pfree(rs);
            return cypher_make_jsonb_bool(result);
        }
        case CYP_OP_REGEX_MATCH:
        {
            /* Basic regex match using PostgreSQL's textregexeq.
             * Must pass DEFAULT_COLLATION_OID since textregexeq
             * requires an explicit collation to resolve the text
             * type's comparison semantics.
             * Non-string operand -> null, exactly as the STARTS
             * WITH family above: stringifying 123 must not let it
             * match '1.*'. */
            char *ls;
            char *rs;

            if (strcmp(cypher_jsonb_type_name(left), "STRING") != 0 ||
                strcmp(cypher_jsonb_type_name(right), "STRING") != 0)
                return cypher_make_jsonb_null();

            ls = cypher_jsonb_to_cstring(left);
            rs = cypher_jsonb_to_cstring(right);
            bool result = false;
            if (ls && rs)
            {
                result = DatumGetBool(
                    DirectFunctionCall2Coll(textregexeq,
                                           DEFAULT_COLLATION_OID,
                                           CStringGetTextDatum(ls),
                                           CStringGetTextDatum(rs)));
            }
            if (ls) pfree(ls);
            if (rs) pfree(rs);
            return cypher_make_jsonb_bool(result);
        }

        /* IN operator */
        case CYP_OP_IN:
        {
            /* Cypher IN with ternary null logic:
             * - null IN [] => false (empty list, nothing to compare)
             * - null IN [1,2] => null (can't determine membership)
             * - 1 IN [null] => null (comparison with null is unknown)
             * - 1 IN [1, null] => true (found a match)
             * - 1 IN [2, null] => null (no match, but null comparison)
             *
             * Every element is compared as `=` compares it: one by one
             * through eval_binop, or, for a long list of scalars, through
             * the memo's keys (in_scalar_key), which are equal exactly
             * when `=` answers true. */
            Jsonb *arr;
            JsonbIterator *it;
            JsonbValue v;
            JsonbIteratorToken r;
            bool found = false;
            bool has_null_elem = false;
            bool left_null;

            if (DatumGetPointer(right) == NULL || cypher_jsonb_is_null_value(right))
                return cypher_make_jsonb_null();

            arr = DatumGetJsonbP(right);
            if (!JsonContainerIsArray(&arr->root))
                return cypher_make_jsonb_bool(false);

            left_null = (DatumGetPointer(left) == NULL) ||
                        cypher_jsonb_is_null_value(left);

            /* null IN [] => false (empty list) */
            if (left_null)
            {
                /* Check if array has any elements */
                it = JsonbIteratorInit(&arr->root);
                while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
                {
                    if (r == WJB_ELEM)
                        return cypher_make_jsonb_null();
                }
                return cypher_make_jsonb_bool(false);
            }

            {
                /* The root container's header carries the element
                 * count; iterating the list to count it would cost a
                 * full pass over the list per row. */
                int elem_count = (int) JsonContainerSize(&arr->root);
                const InListMemo *memo = NULL;
                StringInfoData lkey;

                /* A long list of scalars and a scalar left side: sorted
                 * keys and a binary search.  The sorted array is
                 * memoised per list VALUE: a membership test against a
                 * list carried through the rows (a `WITH collect(...) AS
                 * l` then `WHERE x IN l`) evaluates once per row against
                 * the same list, and rebuilding the array per row would
                 * cost a sort and an allocation per element each time. */
                if (plexaridb_in_list_memo && elem_count >= 16)
                {
                    initStringInfo(&lkey);
                    if (in_datum_key(left, &lkey))
                    {
                        memo = in_list_memo_get(arr, in_list_in_per_row_body);
                        if (!memo->scalars)
                            memo = NULL;
                    }
                }

                if (memo != NULL)
                {
                    int lo = 0,
                        hi = memo->count - 1;

                    has_null_elem = memo->has_null;
                    while (lo <= hi)
                    {
                        int mid = lo + (hi - lo) / 2;
                        int cmp = strcmp(lkey.data, memo->elems[mid]);
                        if (cmp == 0) { found = true; break; }
                        else if (cmp < 0) hi = mid - 1;
                        else lo = mid + 1;
                    }
                }
                else
                {
                    /* Linear scan with type-aware equality.  Cypher
                     * IN must respect the same type rules as `=`:
                     * `1 IN ['1', '2']` is false (number vs string),
                     * `1 IN [null]` is null, etc. */
                    it = JsonbIteratorInit(&arr->root);
                    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
                    {
                        if (r == WJB_ELEM)
                        {
                            Datum elem_datum = JsonbPGetDatum(
                                                  JsonbValueToJsonb(&v));
                            Datum eq;

                            if (cypher_jsonb_is_null_value(elem_datum))
                            {
                                has_null_elem = true;
                                continue;
                            }
                            eq = eval_binop(CYP_OP_EQ, left, elem_datum);
                            if (DatumGetPointer(eq) == NULL ||
                                cypher_jsonb_is_null_value(eq))
                            {
                                has_null_elem = true;
                                continue;
                            }
                            if (cypher_jsonb_to_bool(eq))
                            {
                                found = true;
                                break;
                            }
                        }
                    }
                }
            }

            if (found)
                return cypher_make_jsonb_bool(true);
            if (has_null_elem)
                return cypher_make_jsonb_null();
            return cypher_make_jsonb_bool(false);
        }

        /* ARRAY_CONTAINS: left is array property, right is scalar value.
         * Internal op from planner normalization of "value IN array_prop".
         * Semantics: left array contains right value. */
        case CYP_OP_ARRAY_CONTAINS:
            /* `value IN list`, the operands swapped: one membership */
            return eval_binop(CYP_OP_IN, right, left);
    }

    return cypher_make_jsonb_null();
}

/* ============================================================================
 * IS :: TYPE Predicate Evaluation
 * ============================================================================ */

static Datum
eval_is_type(Datum operand, const char *type_name, bool negated)
{
    bool operand_null = (DatumGetPointer(operand) == NULL) ||
                        cypher_jsonb_is_null_value(operand);
    bool matches = false;

    if (pg_strcasecmp(type_name, "NULL") == 0)
    {
        matches = operand_null;
    }
    else if (operand_null)
    {
        /* null IS :: <non-null-type> is always false */
        matches = false;
    }
    else if (pg_strcasecmp(type_name, "INTEGER") == 0 ||
             pg_strcasecmp(type_name, "INT") == 0)
    {
        if (cypher_jsonb_is_numeric(operand))
        {
            double val = cypher_jsonb_to_float8(operand);
            matches = (val == floor(val) && !isinf(val) && !isnan(val));
        }
    }
    else if (pg_strcasecmp(type_name, "FLOAT") == 0 ||
             pg_strcasecmp(type_name, "DOUBLE") == 0)
    {
        matches = cypher_jsonb_is_numeric(operand);
    }
    else if (pg_strcasecmp(type_name, "STRING") == 0)
    {
        Jsonb *jb = DatumGetJsonbP(operand);
        JsonbValue scalar;
        if (JsonContainerIsScalar(&jb->root))
        {
            JsonbExtractScalar(&jb->root, &scalar);
            matches = (scalar.type == jbvString);
        }
    }
    else if (pg_strcasecmp(type_name, "BOOLEAN") == 0 ||
             pg_strcasecmp(type_name, "BOOL") == 0)
    {
        Jsonb *jb = DatumGetJsonbP(operand);
        JsonbValue scalar;
        if (JsonContainerIsScalar(&jb->root))
        {
            JsonbExtractScalar(&jb->root, &scalar);
            matches = (scalar.type == jbvBool);
        }
    }
    else if (pg_strcasecmp(type_name, "LIST") == 0)
    {
        Jsonb *jb = DatumGetJsonbP(operand);
        matches = JsonContainerIsArray(&jb->root) &&
                  !JsonContainerIsScalar(&jb->root);
    }
    else if (pg_strcasecmp(type_name, "MAP") == 0)
    {
        Jsonb *jb = DatumGetJsonbP(operand);
        matches = JsonContainerIsObject(&jb->root);
    }
    else if (pg_strcasecmp(type_name, "NODE") == 0)
    {
        Jsonb *jb = DatumGetJsonbP(operand);
        if (JsonContainerIsObject(&jb->root))
        {
            JsonbValue key;
            key.type = jbvString;
            key.val.string.val = PDB_KEY_SYS_LABELS;
            key.val.string.len = 7;
            matches = (findJsonbValueFromContainer(&jb->root, JB_FOBJECT, &key) != NULL);
        }
    }
    else if (pg_strcasecmp(type_name, "RELATIONSHIP") == 0 ||
             pg_strcasecmp(type_name, "EDGE") == 0)
    {
        Jsonb *jb = DatumGetJsonbP(operand);
        if (JsonContainerIsObject(&jb->root))
        {
            JsonbValue key;
            key.type = jbvString;
            key.val.string.val = PDB_KEY_SYS_TYPE;
            key.val.string.len = 5;
            matches = (findJsonbValueFromContainer(&jb->root, JB_FOBJECT, &key) != NULL);
        }
    }
    else
    {
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("cypher: unknown type name '%s' in IS :: TYPE predicate", type_name)));
    }

    return cypher_make_jsonb_bool(negated ? !matches : matches);
}

/* ============================================================================
 * Unary Operator Evaluation
 * ============================================================================ */

static Datum
eval_unaryop(CypherUnaryOp op, Datum operand)
{
    bool operand_null = (DatumGetPointer(operand) == NULL) ||
                        cypher_jsonb_is_null_value(operand);

    switch (op)
    {
        case CYP_UNARY_NOT:
            cypher_require_boolean_operand(operand, "NOT");
            if (operand_null)
                return cypher_make_jsonb_null();
            return cypher_make_jsonb_bool(!cypher_jsonb_to_bool(operand));

        case CYP_UNARY_MINUS:
            if (operand_null)
                return cypher_make_jsonb_null();
            if (!cypher_jsonb_is_numeric(operand))
                return cypher_make_jsonb_null();
            {
                /* An integer stays an integer, negated exactly; the
                 * smallest has no negation in int64. */
                int64       v;

                if (cypher_jsonb_exact_int64(operand, &v))
                {
                    if (v == PG_INT64_MIN)
                        cypher_integer_overflow();
                    return cypher_make_jsonb_int(-v);
                }
            }
            return cypher_make_jsonb_float(-cypher_jsonb_to_float8(operand));

        case CYP_UNARY_PLUS:
            return operand;

        case CYP_UNARY_IS_NULL:
            return cypher_make_jsonb_bool(operand_null);

        case CYP_UNARY_IS_NOT_NULL:
            return cypher_make_jsonb_bool(!operand_null);

        case CYP_UNARY_IS_NORMALIZED:
        case CYP_UNARY_IS_NOT_NORMALIZED:
        {
            bool is_norm;
            char *str;
            pg_wchar *wstr;
            pg_wchar *nstr;
            bool match;

            if (operand_null)
                return cypher_make_jsonb_null();

            str = cypher_jsonb_to_cstring(operand);
            wstr = (pg_wchar *) palloc((strlen(str) + 1) * sizeof(pg_wchar));
            {
                int wlen = pg_mb2wchar_with_len(str, wstr, strlen(str));
                wstr[wlen] = 0;
            }
            nstr = unicode_normalize(UNICODE_NFC, wstr);

            /* Compare wchar arrays */
            match = true;
            {
                int i;
                for (i = 0; wstr[i] || nstr[i]; i++)
                {
                    if (wstr[i] != nstr[i])
                    {
                        match = false;
                        break;
                    }
                }
            }

            pfree(wstr);
            pfree(nstr);
            pfree(str);

            is_norm = match;
            return cypher_make_jsonb_bool(
                op == CYP_UNARY_IS_NORMALIZED ? is_norm : !is_norm);
        }

        case CYP_UNARY_IS_TYPE:
        case CYP_UNARY_IS_NOT_TYPE:
            break;  /* handled separately */
    }

    return cypher_make_jsonb_null();
}

/* ============================================================================
 * EXISTS / COUNT Subquery SQL Generation
 * ============================================================================ */

/* Variable → node alias mapping for subquery SQL generation */
#define MAX_SUBQ_VARS 32

typedef struct
{
    const char *name;
    int         node_idx;   /* "nX" alias for nodes; "eX" alias for edges */
    bool        is_edge;
    int         table_idx;  /* same as node_idx, kept distinct for clarity */
} SubqVarBinding;

static int
subq_find_var(SubqVarBinding *binds, int count, const char *name)
{
    int i;
    if (!name) return -1;
    for (i = 0; i < count; i++)
    {
        if (binds[i].name && strcmp(binds[i].name, name) == 0)
            return binds[i].node_idx;
    }
    return -1;
}

static int
subq_find_var_full(SubqVarBinding *binds, int count, const char *name)
{
    int i;
    if (!name) return -1;
    for (i = 0; i < count; i++)
    {
        if (binds[i].name && strcmp(binds[i].name, name) == 0)
            return i;
    }
    return -1;
}

static void
subq_bind_var(SubqVarBinding *binds, int *count, const char *name, int node_idx)
{
    if (!name || *count >= MAX_SUBQ_VARS) return;
    /* Don't duplicate */
    if (subq_find_var(binds, *count, name) >= 0) return;
    binds[*count].name = name;
    binds[*count].node_idx = node_idx;
    binds[*count].is_edge = false;
    binds[*count].table_idx = node_idx;
    (*count)++;
}

static void
subq_bind_edge_var(SubqVarBinding *binds, int *count,
                   const char *name, int edge_idx)
{
    if (!name || *count >= MAX_SUBQ_VARS) return;
    if (subq_find_var(binds, *count, name) >= 0) return;
    binds[*count].name = name;
    binds[*count].node_idx = edge_idx;  /* not strictly a node */
    binds[*count].is_edge = true;
    binds[*count].table_idx = edge_idx;
    (*count)++;
}

/*
 * A one-hop subquery's WHERE as SQL, compared as Cypher compares.
 *
 * The predicate is read in negation normal form: a NOT is pushed down to
 * the leaves (AND and OR swap, a comparison takes its negated operator,
 * IS NULL becomes IS NOT NULL), so every leaf stands in a positive
 * context, where a comparison whose Cypher value is null drops its row
 * exactly as false does.  That is the context append_exact_prop_cmp_sql
 * renders for: equality across numeric types (10 = 10.0), none across
 * types (9 <> '9'), ordering only within a type.
 *
 * A leaf of another shape -- two properties, an outer value against a
 * literal, a property read as a boolean, a list or map value -- declines
 * (false), and subq_append_where leaves the whole WHERE to the residual
 * evaluator, which compares as MATCH does.  No leaf joins two operands
 * with a bare operator over ->> text (check-subquery-where-typed.sh).
 */

/* A scalar a leaf compares with: kind 'n' (numeric text), 's' (string),
 * 'b' ("true" / "false"), or 'z' (null: the comparison is null). */
typedef struct
{
    char        kind;
    char       *text;
} SubqScalar;

static bool
subq_scalar_of_value(const JsonbValue *v, SubqScalar *out)
{
    switch (v->type)
    {
        case jbvNull:
            out->kind = 'z';
            out->text = NULL;
            return true;
        case jbvString:
            out->kind = 's';
            out->text = pnstrdup(v->val.string.val, v->val.string.len);
            return true;
        case jbvNumeric:
            out->kind = 'n';
            out->text = DatumGetCString(DirectFunctionCall1(numeric_out,
                                        NumericGetDatum(v->val.numeric)));
            return true;
        case jbvBool:
            out->kind = 'b';
            out->text = pstrdup(v->val.boolean ? "true" : "false");
            return true;
        default:
            return false;
    }
}

static bool
subq_scalar_of_jsonb(Datum val, SubqScalar *out)
{
    Jsonb      *jb;
    JsonbValue  v;

    if (DatumGetPointer(val) == NULL || cypher_jsonb_is_null_value(val))
    {
        out->kind = 'z';
        out->text = NULL;
        return true;
    }
    jb = DatumGetJsonbP(val);
    /* A list or a map (a node, a relationship) is no scalar: decline, and
     * the residual evaluator compares it. */
    if (!JB_ROOT_IS_SCALAR(jb))
        return false;
    if (!JsonbExtractScalar(&jb->root, &v))
        return false;
    return subq_scalar_of_value(&v, out);
}


/*
 * The scalar an operand names without reading the subquery's rows: a
 * literal, a parameter, or an outer variable or one of its properties
 * read on the current row.  False for anything else, a list or a map
 * included.
 */
static bool
subq_operand_scalar(CypherAstNode *e, SubqVarBinding *binds, int bind_count,
                    CypherExecContext *ctx, CypherExecRow *row, SubqScalar *out)
{
    switch (e->tag)
    {
        case CYP_AST_LITERAL_INT:
            out->kind = 'n';
            out->text = psprintf("%lld", (long long) ((CypherAstLiteralInt *) e)->value);
            return true;
        case CYP_AST_LITERAL_FLOAT:
        {
            double      d = ((CypherAstLiteralFloat *) e)->value;

            if (isnan(d) || isinf(d))
                return false;
            out->kind = 'n';
            out->text = DatumGetCString(DirectFunctionCall1(float8out,
                                                            Float8GetDatum(d)));
            return true;
        }
        case CYP_AST_LITERAL_STRING:
            out->kind = 's';
            out->text = pstrdup(((CypherAstLiteralString *) e)->value);
            return true;
        case CYP_AST_LITERAL_BOOL:
            out->kind = 'b';
            out->text = pstrdup(((CypherAstLiteralBool *) e)->value ? "true" : "false");
            return true;
        case CYP_AST_LITERAL_NULL:
            out->kind = 'z';
            out->text = NULL;
            return true;
        case CYP_AST_PARAM:
        {
            JsonbValue  v;

            /* refuses a list or a map (and raises for a reserved name with
             * no value) */
            if (!resolve_param_value(e, &v))
                return false;
            return subq_scalar_of_value(&v, out);
        }
        case CYP_AST_IDENT:
        {
            CypherAstIdent *id = (CypherAstIdent *) e;
            int         slot;

            if (subq_find_var_full(binds, bind_count, id->name) >= 0)
                return false;   /* the subquery's own: not a constant */
            slot = cypher_var_table_lookup(ctx->vars, id->name);
            if (slot < 0 || slot >= row->slot_count)
                return false;
            if (row->nulls[slot])
                return subq_scalar_of_jsonb((Datum) 0, out);
            return subq_scalar_of_jsonb(row->values[slot], out);
        }
        case CYP_AST_PROP_ACCESS:
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *) e;
            CypherAstIdent *id;
            int         slot;

            if (!pa->expr || pa->expr->tag != CYP_AST_IDENT)
                return false;
            id = (CypherAstIdent *) pa->expr;
            if (subq_find_var_full(binds, bind_count, id->name) >= 0)
                return false;   /* an inner property: not a constant */
            slot = cypher_var_table_lookup(ctx->vars, id->name);
            if (slot < 0 || slot >= row->slot_count)
                return false;
            if (row->nulls[slot])
                return subq_scalar_of_jsonb((Datum) 0, out);
            return subq_scalar_of_jsonb(cypher_jsonb_get_field(row->values[slot],
                                                               pa->prop_name),
                                        out);
        }
        default:
            return false;
    }
}

/* A property of one of the subquery's own variables: its alias (nK / eK)
 * and the property's name. */
static bool
subq_inner_prop(CypherAstNode *e, SubqVarBinding *binds, int bind_count,
                char *alias, size_t alias_len, const char **prop)
{
    CypherAstPropAccess *pa;
    int         bi;

    if (e->tag != CYP_AST_PROP_ACCESS)
        return false;
    pa = (CypherAstPropAccess *) e;
    if (!pa->expr || pa->expr->tag != CYP_AST_IDENT || pa->prop_name == NULL)
        return false;
    bi = subq_find_var_full(binds, bind_count, ((CypherAstIdent *) pa->expr)->name);
    if (bi < 0)
        return false;
    snprintf(alias, alias_len, "%c%d", binds[bi].is_edge ? 'e' : 'n',
             binds[bi].table_idx);
    *prop = pa->prop_name;
    return true;
}

/* id(v) or type(r) of one of the subquery's own variables: the column it
 * reads ("n2.node_id", "e1.edge_type"); *is_type for type(). */
static bool
subq_inner_func(CypherAstNode *e, SubqVarBinding *binds, int bind_count,
                char *col, size_t col_len, bool *is_type)
{
    CypherAstFuncCall *fc;
    int         bi;

    if (e->tag != CYP_AST_FUNC_CALL)
        return false;
    fc = (CypherAstFuncCall *) e;
    if (fc->func_name == NULL || fc->args.count != 1 ||
        fc->args.items[0]->tag != CYP_AST_IDENT)
        return false;
    bi = subq_find_var_full(binds, bind_count,
                            ((CypherAstIdent *) fc->args.items[0])->name);
    if (bi < 0)
        return false;
    if (pg_strcasecmp(fc->func_name, "id") == 0)
    {
        snprintf(col, col_len, "%c%d.%s_id", binds[bi].is_edge ? 'e' : 'n',
                 binds[bi].table_idx, binds[bi].is_edge ? "edge" : "node");
        *is_type = false;
        return true;
    }
    if (pg_strcasecmp(fc->func_name, "type") == 0 && binds[bi].is_edge)
    {
        snprintf(col, col_len, "e%d.edge_type", binds[bi].table_idx);
        *is_type = true;
        return true;
    }
    return false;
}

static CypherBinOp
subq_negate_cmp(CypherBinOp op)
{
    switch (op)
    {
        case CYP_OP_EQ:  return CYP_OP_NEQ;
        case CYP_OP_NEQ: return CYP_OP_EQ;
        case CYP_OP_LT:  return CYP_OP_GTE;
        case CYP_OP_GTE: return CYP_OP_LT;
        case CYP_OP_GT:  return CYP_OP_LTE;
        default:         return CYP_OP_GT;     /* LTE */
    }
}

/* The operator with its operands exchanged: 10 > m.n is m.n < 10. */
static CypherBinOp
subq_mirror_cmp(CypherBinOp op)
{
    switch (op)
    {
        case CYP_OP_LT:  return CYP_OP_GT;
        case CYP_OP_GT:  return CYP_OP_LT;
        case CYP_OP_LTE: return CYP_OP_GTE;
        case CYP_OP_GTE: return CYP_OP_LTE;
        default:         return op;
    }
}

static const char *
subq_sql_op(CypherBinOp op)
{
    switch (op)
    {
        case CYP_OP_EQ:  return "=";
        case CYP_OP_NEQ: return "<>";
        case CYP_OP_LT:  return "<";
        case CYP_OP_GT:  return ">";
        case CYP_OP_LTE: return "<=";
        default:         return ">=";
    }
}

/* A property compared with a scalar, typed (append_exact_prop_cmp_sql),
 * as one parenthesized term.  A null scalar's comparison is null: FALSE
 * in a positive context. */
static void
subq_prop_cmp_sql(StringInfo sql, const char *alias, const char *prop,
                  CypherBinOp op, const SubqScalar *v)
{
    StringInfoData t;

    if (v->kind == 'z')
    {
        appendStringInfoString(sql, "FALSE");
        return;
    }
    initStringInfo(&t);
    append_exact_prop_cmp_sql(&t, alias, prop, op, v->kind, v->text);
    /* the comparator writes " AND <term>" */
    appendStringInfo(sql, "(%s)",
                     strncmp(t.data, " AND ", 5) == 0 ? t.data + 5 : t.data);
    pfree(t.data);
}

/* id() or type() compared with a scalar.  id() is a number and type() a
 * string: a scalar of another type is never equal, so = is FALSE, <> is
 * TRUE and an ordering is null (FALSE). */
static void
subq_func_cmp_sql(StringInfo sql, const char *col, bool is_type,
                  CypherBinOp op, const SubqScalar *v)
{
    char        want = is_type ? 's' : 'n';

    if (v->kind == 'z')
        appendStringInfoString(sql, "FALSE");
    else if (v->kind != want)
        appendStringInfoString(sql, op == CYP_OP_NEQ ? "TRUE" : "FALSE");
    else if (is_type)
    {
        char       *q = quote_literal_cstr(v->text);

        appendStringInfo(sql, "(%s COLLATE \"C\" %s %s)", col, subq_sql_op(op), q);
        pfree(q);
    }
    else
    {
        char       *q = quote_literal_cstr(v->text);

        appendStringInfo(sql, "(%s %s %s::numeric)", col, subq_sql_op(op), q);
        pfree(q);
    }
}

static bool subq_where_sql(CypherAstNode *expr, bool neg, SubqVarBinding *binds,
                           int bind_count, CypherExecContext *ctx,
                           CypherExecRow *row, StringInfo sql);

/* A comparison leaf (=, <>, <, >, <=, >=); neg reads it under a NOT. */
static bool
subq_cmp_sql(CypherAstBinaryOp *bo, bool neg, SubqVarBinding *binds,
             int bind_count, CypherExecContext *ctx, CypherExecRow *row,
             StringInfo sql)
{
    CypherBinOp op = neg ? subq_negate_cmp(bo->op) : bo->op;
    CypherAstNode *side[2] = {bo->left, bo->right};
    char        ref[64];
    const char *prop;
    bool        is_type;
    SubqScalar  v;
    int         s;

    if (bo->left == NULL || bo->right == NULL)
        return false;

    /* Node identity: m = n / m <> n between node variables, inner or
     * outer, as node ids.  A null outer node compares null (FALSE). */
    if ((op == CYP_OP_EQ || op == CYP_OP_NEQ) &&
        bo->left->tag == CYP_AST_IDENT && bo->right->tag == CYP_AST_IDENT)
    {
        const char *ln = ((CypherAstIdent *) bo->left)->name;
        const char *rn = ((CypherAstIdent *) bo->right)->name;
        int         li = subq_find_var_full(binds, bind_count, ln);
        int         ri = subq_find_var_full(binds, bind_count, rn);

        if ((li >= 0 && binds[li].is_edge) || (ri >= 0 && binds[ri].is_edge))
            return false;
        if (li >= 0 && ri >= 0)
        {
            appendStringInfo(sql, "(n%d.node_id %s n%d.node_id)",
                             binds[li].table_idx, subq_sql_op(op),
                             binds[ri].table_idx);
            return true;
        }
        if (li >= 0 || ri >= 0)
        {
            int         inner = (li >= 0) ? li : ri;
            const char *outer = (li >= 0) ? rn : ln;
            int         slot = cypher_var_table_lookup(ctx->vars, outer);
            int64       oid;

            if (slot < 0 || slot >= row->slot_count)
                return false;
            if (row->nulls[slot] || cypher_jsonb_is_null_value(row->values[slot]))
            {
                appendStringInfoString(sql, "FALSE");
                return true;
            }
            if (!cypher_jsonb_get_field_int64(row->values[slot], PDB_KEY_SYS_ID, &oid))
                return false;
            appendStringInfo(sql, "(n%d.node_id %s %lld)", binds[inner].table_idx,
                             subq_sql_op(op), (long long) oid);
            return true;
        }
        return false;
    }

    /* An inner property, id() or type() on one side, a scalar on the
     * other; with the property on the right the operator is mirrored. */
    for (s = 0; s < 2; s++)
    {
        CypherAstNode *mine = side[s];
        CypherAstNode *other = side[1 - s];
        CypherBinOp eff = (s == 0) ? op : subq_mirror_cmp(op);

        if (subq_inner_prop(mine, binds, bind_count, ref, sizeof(ref), &prop))
        {
            if (!subq_operand_scalar(other, binds, bind_count, ctx, row, &v))
                return false;
            subq_prop_cmp_sql(sql, ref, prop, eff, &v);
            return true;
        }
        if (subq_inner_func(mine, binds, bind_count, ref, sizeof(ref), &is_type))
        {
            if (!subq_operand_scalar(other, binds, bind_count, ctx, row, &v))
                return false;
            subq_func_cmp_sql(sql, ref, is_type, eff, &v);
            return true;
        }
    }
    return false;
}

/* x IN [literals]: one typed equality per element, ORed; under a NOT, one
 * inequality per element, ANDed.  A null element can only make the IN
 * null or true, so it is dropped from the OR; under a NOT it makes the
 * whole test null (FALSE). */
static bool
subq_in_sql(CypherAstBinaryOp *bo, bool neg, SubqVarBinding *binds,
            int bind_count, CypherExecContext *ctx, CypherExecRow *row,
            StringInfo sql)
{
    CypherAstLiteralList *list;
    char        ref[64];
    const char *prop;
    StringInfoData t;
    int         i;
    int         terms = 0;

    if (!bo->left || !bo->right || bo->right->tag != CYP_AST_LITERAL_LIST ||
        !subq_inner_prop(bo->left, binds, bind_count, ref, sizeof(ref), &prop))
        return false;
    list = (CypherAstLiteralList *) bo->right;
    initStringInfo(&t);
    for (i = 0; i < list->elements.count; i++)
    {
        CypherAstNode *el = list->elements.items[i];
        SubqScalar  v;

        if (el->tag != CYP_AST_LITERAL_INT && el->tag != CYP_AST_LITERAL_FLOAT &&
            el->tag != CYP_AST_LITERAL_STRING && el->tag != CYP_AST_LITERAL_BOOL &&
            el->tag != CYP_AST_LITERAL_NULL)
        {
            pfree(t.data);
            return false;
        }
        if (!subq_operand_scalar(el, binds, bind_count, ctx, row, &v))
        {
            pfree(t.data);
            return false;
        }
        if (v.kind == 'z')
        {
            if (neg)
            {
                pfree(t.data);
                appendStringInfoString(sql, "FALSE");
                return true;
            }
            continue;
        }
        if (terms++ > 0)
            appendStringInfoString(&t, neg ? " AND " : " OR ");
        subq_prop_cmp_sql(&t, ref, prop, neg ? CYP_OP_NEQ : CYP_OP_EQ, &v);
    }
    if (terms == 0)
        appendStringInfoString(sql, neg ? "TRUE" : "FALSE");
    else
        appendStringInfo(sql, "(%s)", t.data);
    pfree(t.data);
    return true;
}

/* STARTS WITH / ENDS WITH / CONTAINS: an inner property against a string
 * literal, true only for a string.  Under a NOT, a string that does not
 * match; anything else stays null (FALSE). */
static bool
subq_string_pred_sql(CypherAstBinaryOp *bo, bool neg, SubqVarBinding *binds,
                     int bind_count, StringInfo sql)
{
    char        ref[64];
    const char *prop;
    char       *q;
    StringInfoData pat;
    char       *qpat;
    const char *c;

    if (!bo->left || !bo->right || bo->right->tag != CYP_AST_LITERAL_STRING ||
        !subq_inner_prop(bo->left, binds, bind_count, ref, sizeof(ref), &prop))
        return false;
    /* The pattern is built apart, its LIKE metacharacters (and the
     * backslash LIKE escapes with) escaped, then quoted whole for SQL. */
    initStringInfo(&pat);
    if (bo->op != CYP_OP_STARTS_WITH)
        appendStringInfoChar(&pat, '%');
    for (c = ((CypherAstLiteralString *) bo->right)->value; *c; c++)
    {
        if (*c == '\\' || *c == '%' || *c == '_')
            appendStringInfoChar(&pat, '\\');
        appendStringInfoChar(&pat, *c);
    }
    if (bo->op != CYP_OP_ENDS_WITH)
        appendStringInfoChar(&pat, '%');
    q = quote_literal_cstr(prop);
    qpat = quote_literal_cstr(pat.data);
    appendStringInfo(sql,
                     "(jsonb_typeof(%s.properties->%s) = 'string'"
                     " AND %s(%s.properties->>%s LIKE %s))",
                     ref, q, neg ? "NOT " : "", ref, q, qpat);
    pfree(q);
    pfree(qpat);
    pfree(pat.data);
    return true;
}

/*
 * One condition of a subquery's WHERE that is not AND, OR or NOT, as SQL:
 * a comparison, IN, a string predicate, IS [NOT] NULL or a boolean
 * literal.  It is kept out of line so that its locals do not enlarge the
 * stack frame of subq_where_sql, which recurses once per AND or OR and so
 * as deep as a long chain of them.
 */
pg_noinline static bool
subq_leaf_sql(CypherAstNode *expr, bool neg, SubqVarBinding *binds,
              int bind_count, CypherExecContext *ctx, CypherExecRow *row,
              StringInfo sql)
{
    switch (expr->tag)
    {
        case CYP_AST_BINARY_OP:
        {
            CypherAstBinaryOp *bo = (CypherAstBinaryOp *) expr;

            switch (bo->op)
            {
                case CYP_OP_EQ:
                case CYP_OP_NEQ:
                case CYP_OP_LT:
                case CYP_OP_GT:
                case CYP_OP_LTE:
                case CYP_OP_GTE:
                    return subq_cmp_sql(bo, neg, binds, bind_count, ctx, row, sql);
                case CYP_OP_IN:
                    return subq_in_sql(bo, neg, binds, bind_count, ctx, row, sql);
                case CYP_OP_STARTS_WITH:
                case CYP_OP_ENDS_WITH:
                case CYP_OP_CONTAINS:
                    return subq_string_pred_sql(bo, neg, binds, bind_count, sql);
                default:
                    return false;
            }
        }

        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *uo = (CypherAstUnaryOp *) expr;
            bool        is_null;
            char        ref[64];
            const char *prop;
            SubqScalar  v;

            if (uo->op != CYP_UNARY_IS_NULL && uo->op != CYP_UNARY_IS_NOT_NULL)
                return false;
            is_null = (uo->op == CYP_UNARY_IS_NULL) != neg;
            if (uo->operand &&
                subq_inner_prop(uo->operand, binds, bind_count, ref, sizeof(ref), &prop))
            {
                char       *q = quote_literal_cstr(prop);

                appendStringInfo(sql, "(%s.properties->>%s IS %sNULL)", ref, q,
                                 is_null ? "" : "NOT ");
                pfree(q);
                return true;
            }
            if (uo->operand &&
                subq_operand_scalar(uo->operand, binds, bind_count, ctx, row, &v))
            {
                appendStringInfoString(sql, ((v.kind == 'z') == is_null) ? "TRUE" : "FALSE");
                return true;
            }
            return false;
        }

        case CYP_AST_LITERAL_BOOL:
            appendStringInfoString(sql,
                                   (((CypherAstLiteralBool *) expr)->value != neg)
                                   ? "TRUE" : "FALSE");
            return true;

        case CYP_AST_LITERAL_NULL:
            appendStringInfoString(sql, "FALSE");   /* null, NOT null: no row */
            return true;

        default:
            /* a property or a variable read as a boolean, a function, a
             * parameter: the residual evaluator answers */
            return false;
    }
}

/*
 * A subquery's WHERE as SQL, negated when neg is set; false when some part
 * has no SQL form.  It recurses through AND, OR and NOT only, and checks
 * its depth, so a long chain raises "stack depth limit exceeded" instead
 * of overflowing the stack.
 */
static bool
subq_where_sql(CypherAstNode *expr, bool neg, SubqVarBinding *binds,
               int bind_count, CypherExecContext *ctx, CypherExecRow *row,
               StringInfo sql)
{
    check_stack_depth();

    if (!expr)
        return false;

    if (expr->tag == CYP_AST_BINARY_OP &&
        (((CypherAstBinaryOp *) expr)->op == CYP_OP_AND ||
         ((CypherAstBinaryOp *) expr)->op == CYP_OP_OR))
    {
        CypherAstBinaryOp *bo = (CypherAstBinaryOp *) expr;
        /* under a NOT, AND and OR swap (De Morgan) */
        bool        conj = (bo->op == CYP_OP_AND) != neg;

        appendStringInfoChar(sql, '(');
        if (!subq_where_sql(bo->left, neg, binds, bind_count, ctx, row, sql))
            return false;
        appendStringInfoString(sql, conj ? " AND " : " OR ");
        if (!subq_where_sql(bo->right, neg, binds, bind_count, ctx, row, sql))
            return false;
        appendStringInfoChar(sql, ')');
        return true;
    }
    if (expr->tag == CYP_AST_UNARY_OP &&
        ((CypherAstUnaryOp *) expr)->op == CYP_UNARY_NOT)
        return subq_where_sql(((CypherAstUnaryOp *) expr)->operand, !neg, binds,
                              bind_count, ctx, row, sql);
    return subq_leaf_sql(expr, neg, binds, bind_count, ctx, row, sql);
}

/*
 * Append WHERE conditions from a MATCH clause's WHERE expression.
 * Only applied if the entire expression can be converted to SQL.
 */
static bool
subq_append_where(CypherAstNode *where_expr, SubqVarBinding *binds,
                  int bind_count, CypherExecContext *ctx, CypherExecRow *row,
                  StringInfo where_sql)
{
    StringInfoData tmp;
    bool ok;

    if (!where_expr) return true;

    initStringInfo(&tmp);
    ok = subq_where_sql(where_expr, false, binds, bind_count, ctx, row, &tmp);
    if (ok)
    {
        if (where_sql->len > 0)
            appendStringInfoString(where_sql, " AND ");
        appendStringInfoString(where_sql, tmp.data);
    }
    pfree(tmp.data);
    return ok;
}

/* Whether an EXISTS / COUNT body holds a pattern the evaluator below cannot
 * walk (cypher_pattern_needs_match): the parser gave it a MATCH query. */
static bool
subq_body_needs_match(CypherAstExistsSubquery *sub)
{
    int         mc;

    if (cypher_pattern_needs_match(sub->pattern))
        return true;
    for (mc = 0; mc < sub->match_clauses.count; mc++)
        if (cypher_pattern_needs_match(
                ((CypherAstMatch *) sub->match_clauses.items[mc])->pattern))
            return true;
    return false;
}

/* A node pattern's label expression over <alias>, ANDed onto a clause
 * that may still be empty. */
static void
append_node_labels_to_clause(StringInfo clause, const char *alias,
                             const CypherAstNodePattern *np)
{
    StringInfoData tmp;

    initStringInfo(&tmp);
    append_node_pattern_labels_sql(&tmp, alias, np);
    if (tmp.len > 0)
        appendStringInfoString(clause, clause->len > 0
                               ? tmp.data : tmp.data + strlen(" AND "));
    pfree(tmp.data);
}

/*
 * A node the row already binds, written again in a pattern with labels or
 * a map: the pattern holds the bound node to them (EXISTS { (a:L)-->() }
 * with a bound is false unless a is an L, as in a MATCH).  The evaluators
 * pin an edge to the bound id and read no node row for it, so the labels
 * and the map are tested here, against the node the id names.  Nothing
 * when the pattern writes neither.
 */
static void
append_bound_node_restated(StringInfo sql, CypherAstNodePattern *np, int64 id,
                           CypherExecRow *row, CypherExecContext *ctx)
{
    if (np == NULL || (np->labels.count == 0 &&
                       np->label_or_groups.count == 0 &&
                       np->properties == NULL))
        return;
    appendStringInfo(sql, " AND EXISTS (SELECT 1 FROM pdb_nodes nb"
                     " WHERE nb.node_id = " INT64_FORMAT, id);
    cypher_scope_clause(sql, "nb", PDB_SCOPE_NODE, ctx);
    append_node_pattern_labels_sql(sql, "nb", np);
    append_inline_props_sql_row(sql, "nb", np->properties, row, ctx);
    appendStringInfoChar(sql, ')');
}

/*
 * Process one pattern path and append SQL to from_sql and where_sql.
 * Tracks variable bindings across calls.
 */
/*
 * Inline property maps on pattern nodes/edges translate to jsonb
 * containment, and each list or map value to equality
 * (append_inline_container_eq_sql); without it, EXISTS
 * {(x)-[:T]->(:L {p: v})} would drop the {p: v} filter and match on the
 * label alone.
 */
static void
subq_append_props_containment(StringInfo sql, char alias_kind, int idx,
                              CypherAstNode *props,
                              CypherExecRow *row, CypherExecContext *ctx)
{
    Datum d;
    char *jtxt;
    char *q;

    if (props == NULL || props->tag != CYP_AST_LITERAL_MAP)
        return;
    d = cypher_eval_expr(props, row, ctx);
    if (DatumGetPointer(d) == NULL)
        return;
    jtxt = DatumGetCString(DirectFunctionCall1(jsonb_out, d));
    q = quote_literal_cstr(jtxt);
    appendStringInfo(sql, " AND %c%d.properties @> %s::jsonb",
                     alias_kind, idx, q);
    pfree(q);
    pfree(jtxt);
    {
        char        prefix[24];

        snprintf(prefix, sizeof(prefix), "%c%d.", alias_kind, idx);
        append_inline_container_eq_sql(sql, prefix, DatumGetJsonbP(d));
    }
}

/*
 * Scope predicates for the pattern-subquery translator: the membership
 * and the engine's scoping settings, through the scope builder.
 *
 * Never "e%d.graph_id = %d": the graph_id column is write-only provenance
 * and decides visibility nowhere, so in a multi-graph catalog EXISTS { }
 * would see an edge removed from the graph that MATCH and pattern
 * comprehension do not.  pdb_scope_clause() is the membership layer: the
 * default graph's in_default bit or a named graph's junction EXISTS,
 * elided on the single-graph fastpath, AND-prefixed -- so every call site
 * below must already have a clause to its left ("true" when it would
 * otherwise be first).
 */
static void
subq_scope_node(StringInfo buf, int ni, CypherExecContext *ctx)
{
    char alias[24];

    snprintf(alias, sizeof(alias), "n%d", ni);
    cypher_scope_clause(buf, alias, PDB_SCOPE_NODE, ctx);
}

static void
subq_scope_edge(StringInfo buf, int ei, CypherExecContext *ctx)
{
    char alias[24];

    snprintf(alias, sizeof(alias), "e%d", ei);
    cypher_scope_clause(buf, alias, PDB_SCOPE_EDGE, ctx);
}

/* Does the outer row bind `var` -- an outer name in scope (every name when
 * no scope was recorded) the row holds as a node or a relationship -- and
 * to which id? */
static bool
subq_row_binds(const char *var, char **scope, int scope_n, bool recorded,
               CypherExecRow *row, CypherExecContext *ctx, int64 *id_out)
{
    int         slot;
    int         k;
    bool        in_scope = !recorded;

    for (k = 0; k < scope_n && !in_scope; k++)
        in_scope = (scope[k] != NULL && strcmp(scope[k], var) == 0);
    if (!in_scope || row == NULL)
        return false;
    slot = cypher_var_table_lookup(ctx->vars, var);
    if (slot < 0 || slot >= row->slot_count ||
        cypher_row_binding(row, slot, true) != CYPHER_BINDING_VALUE)
        return false;
    return cypher_jsonb_get_field_int64(row->values[slot], PDB_KEY_SYS_ID, id_out);
}

/*
 * Under an audited scope (cypher_exec_scope_audited), the audit of a
 * pattern the one-hop evaluator answers in SQL -- an EXISTS, COUNT or
 * pattern predicate body, a pattern comprehension -- before the SQL runs:
 * its fixed steps, outward from its starts (cypher_acl_audit_pattern).  The
 * starts are `anchor_var` at `anchor_id` when given (the comprehension's
 * anchor), else every node of the pattern the outer row binds -- an outer
 * name in scope the row holds as a node.  A relationship the row binds
 * takes no step; a path no start reaches is not audited.
 */
static void
subq_pattern_audit(CypherAstNode *const *paths, int npaths,
                   char **scope, int scope_n, bool recorded,
                   const char *anchor_var, int64 anchor_id,
                   CypherExecRow *row, CypherExecContext *ctx)
{
    CypherAuditHop *hops;
    const char **start_vars;
    int64      *start_vals;
    const int64 **start_ids;
    int        *start_counts;
    int         nhops = 0;
    int         nstarts = 0;
    int         alloc = 0;
    int         p;
    int         i;

    for (p = 0; p < npaths; p++)
        if (paths[p] != NULL && paths[p]->tag == CYP_AST_PATTERN_PATH)
            alloc += ((const CypherAstPatternPath *) paths[p])->elements.count;
    if (alloc == 0)
        return;
    hops = palloc0(sizeof(CypherAuditHop) * alloc);
    start_vars = palloc0(sizeof(char *) * alloc);
    start_vals = palloc0(sizeof(int64) * alloc);
    start_ids = palloc0(sizeof(int64 *) * alloc);
    start_counts = palloc0(sizeof(int) * alloc);

    for (p = 0; p < npaths; p++)
    {
        const CypherAstPatternPath *pp;
        const char **names;

        if (paths[p] == NULL || paths[p]->tag != CYP_AST_PATTERN_PATH)
            continue;
        pp = (const CypherAstPatternPath *) paths[p];
        names = palloc0(sizeof(char *) * pp->elements.count);
        for (i = 0; i < pp->elements.count; i += 2)
        {
            const CypherAstNodePattern *np =
                (const CypherAstNodePattern *) pp->elements.items[i];
            int64       id;

            names[i] = np->variable != NULL ? np->variable
                       : psprintf("\x01%d.%d", p, i);
            if (anchor_var != NULL || np->variable == NULL)
                continue;
            if (subq_row_binds(np->variable, scope, scope_n, recorded, row, ctx, &id))
            {
                start_vars[nstarts] = np->variable;
                start_vals[nstarts] = id;
                start_ids[nstarts] = &start_vals[nstarts];
                start_counts[nstarts] = 1;
                nstarts++;
            }
        }
        for (i = 1; i + 1 < pp->elements.count; i += 2)
        {
            const CypherAstRelPattern *rp =
                (const CypherAstRelPattern *) pp->elements.items[i];
            int64       bound_id;
            int         t;

            if (rp->variable != NULL &&
                subq_row_binds(rp->variable, scope, scope_n, recorded, row, ctx,
                               &bound_id))
                continue;
            hops[nhops].direction = rp->direction;
            hops[nhops].edge_type_count = rp->types.count;
            hops[nhops].edge_types = rp->types.count > 0
                ? palloc(sizeof(char *) * rp->types.count) : NULL;
            for (t = 0; t < rp->types.count; t++)
                hops[nhops].edge_types[t] =
                    ((CypherAstLiteralString *) rp->types.items[t])->value;
            hops[nhops].src_var = names[i - 1];
            hops[nhops].dst_var = names[i + 1];
            nhops++;
        }
    }
    if (anchor_var != NULL)
    {
        start_vars[0] = anchor_var;
        start_vals[0] = anchor_id;
        start_ids[0] = &start_vals[0];
        start_counts[0] = 1;
        nstarts = 1;
    }
    if (nhops > 0 && nstarts > 0)
        cypher_acl_audit_pattern(ctx, hops, nhops, start_vars, start_ids,
                                 start_counts, nstarts);
}

static void
subq_process_pattern_path(CypherAstPatternPath *pp,
                          int *eidx, int *nidx, bool *first_table,
                          SubqVarBinding *binds, int *bind_count,
                          CypherExecContext *ctx, CypherExecRow *row,
                          StringInfo from_sql, StringInfo where_sql)
{
    int num_hops = (pp->elements.count - 1) / 2;
    int h;

    if (num_hops == 0 && pp->elements.count == 1)
    {
        /* Single-node pattern: (n:Label) */
        CypherAstNodePattern *np =
            (CypherAstNodePattern *) pp->elements.items[0];
        int existing = subq_find_var(binds, *bind_count, np->variable);

        if (existing < 0)
        {
            int ni = (*nidx)++;
            bool used_from = false;
            if (*first_table)
            {
                appendStringInfo(from_sql,
                    " FROM pdb_nodes n%d", ni);
                if (where_sql->len == 0)
                    appendStringInfoString(where_sql, "true");
                subq_scope_node(where_sql, ni, ctx);
                *first_table = false;
                used_from = true;
            }
            else
            {
                appendStringInfo(from_sql,
                    " JOIN pdb_nodes n%d ON true", ni);
                subq_scope_node(from_sql, ni, ctx);
            }

            /* Label expression — WHERE for FROM tables (which already
             * holds "true"), ON for JOIN tables */
            {
                char _al[32];

                snprintf(_al, sizeof(_al), "n%d", ni);
                append_node_pattern_labels_sql(used_from ? where_sql : from_sql,
                                               _al, np);
            }

            /* Inline props: (n:L {p: v}) — containment on either the
             * WHERE (FROM table) or the JOIN's ON clause. */
            subq_append_props_containment(used_from ? where_sql : from_sql,
                                          'n', ni, np->properties, row, ctx);

            /* Outer scope correlation: if variable is bound in the outer
             * query, pin this node to that specific node_id.  Without this,
             * EXISTS{MATCH(a)} checks "any node exists" instead of
             * "node a exists".  Mirrors the edge-pattern correlation below. */
            if (np->variable)
            {
                int outer_slot = cypher_var_table_lookup(ctx->vars,
                                                         np->variable);
                if (outer_slot >= 0 && outer_slot < row->slot_count &&
                    !row->nulls[outer_slot])
                {
                    Datum nid = cypher_jsonb_get_field(
                        row->values[outer_slot], PDB_KEY_SYS_ID);
                    if (DatumGetPointer(nid) != NULL)
                    {
                        int64 id = cypher_jsonb_to_int64(nid);
                        if (used_from)
                        {
                            if (where_sql->len > 0)
                                appendStringInfoString(where_sql, " AND ");
                            appendStringInfo(where_sql,
                                "n%d.node_id = %ld", ni, (long) id);
                        }
                        else
                        {
                            appendStringInfo(from_sql,
                                " AND n%d.node_id = %ld", ni, (long) id);
                        }
                    }
                }
            }

            subq_bind_var(binds, bind_count, np->variable, ni);
        }
        return;
    }

    /* Edge pattern: (src)-[r]->(dst)... */
    if (num_hops >= 1)
    {
        CypherAstNodePattern *src_np =
            (CypherAstNodePattern *) pp->elements.items[0];
        int first_ei = *eidx;  /* remember first edge index for source binding */
        int src_ni = -1;       /* source-node alias index (n<src_ni>) */

        /* Pre-allocate the source-node alias index when src has a named
         * variable that isn't already bound from a prior pattern path
         * AND isn't pinned to an outer-scope correlation.  Outer-bound
         * sources are pinned via WHERE e<first_ei>.from_node = <outer.id>
         * below; they don't need a pdb_nodes JOIN.  Only EXISTS
         * subqueries that *introduce* a new src variable need the JOIN
         * (so source-side WHERE like `WHERE src_var.prop = X` can push
         * to SQL instead of falling through to residual-eval where
         * src_var is unbound). */
        /* Allocate the source-node alias when src has a named variable
         * that's NOT already pattern-bound AND isn't pinned to a
         * non-null outer-scope value.  The analyzer registers inner
         * pattern variables in ctx->vars too (for scope tracking), so
         * presence alone in the outer table doesn't mean it's bound —
         * check the row's null bit to distinguish.  An outer-bound
         * value (e.g. parent MATCH already bound `p`) gets pinned via
         * the existing outer-correlation block below; this src_ni
         * allocation is only for fresh inner introductions. */
        if (src_np->variable &&
            subq_find_var(binds, *bind_count, src_np->variable) < 0)
        {
            int outer_slot =
                cypher_var_table_lookup(ctx->vars, src_np->variable);
            bool outer_has_value =
                (outer_slot >= 0 &&
                 outer_slot < row->slot_count &&
                 !row->nulls[outer_slot]);
            if (!outer_has_value)
                src_ni = (*nidx)++;
        }
        /* An anonymous source still filters by its labels and inline
         * map: it is joined like a named one, under no name. */
        else if (src_np->variable == NULL &&
                 (src_np->labels.count > 0 ||
                  src_np->label_or_groups.count > 0 ||
                  src_np->properties != NULL))
            src_ni = (*nidx)++;

        for (h = 0; h < num_hops; h++)
        {
            CypherAstRelPattern *rp =
                (CypherAstRelPattern *) pp->elements.items[h * 2 + 1];
            CypherAstNodePattern *dst_np =
                (CypherAstNodePattern *) pp->elements.items[h * 2 + 2];
            int ei = (*eidx)++;
            int ni = (*nidx)++;

            /* Bind edge variable so later WHERE refs (type(r), id(r))
             * resolve to the e<ei> alias. */
            if (rp->variable)
                subq_bind_edge_var(binds, bind_count, rp->variable, ei);

            /* --- Edge join --- */
            if (h == 0)
            {
                /* First hop: handle source node */
                int src_nidx = subq_find_var(binds, *bind_count,
                                              src_np->variable);
                if (*first_table)
                {
                    appendStringInfo(from_sql, " FROM pdb_edges e%d", ei);
                    if (where_sql->len == 0)
                        appendStringInfoString(where_sql, "true");
                    subq_scope_edge(where_sql, ei, ctx);
                    *first_table = false;
                }
                else if (src_nidx >= 0)
                {
                    /* Source bound from earlier MATCH */
                    if (rp->direction == CYP_REL_LEFT)
                        appendStringInfo(from_sql,
                            " JOIN pdb_edges e%d ON e%d.to_node = n%d.node_id",
                            ei, ei, src_nidx);
                    else if (rp->direction == CYP_REL_BOTH)
                        /* Undirected: edge endpoints in either order. */
                        appendStringInfo(from_sql,
                            " JOIN pdb_edges e%d ON (e%d.from_node = n%d.node_id"
                            " OR e%d.to_node = n%d.node_id)",
                            ei, ei, src_nidx, ei, src_nidx);
                    else
                        appendStringInfo(from_sql,
                            " JOIN pdb_edges e%d ON e%d.from_node = n%d.node_id",
                            ei, ei, src_nidx);
                    subq_scope_edge(from_sql, ei, ctx);
                    /* the labels and the map written on it here hold the
                     * node an earlier path bound */
                    {
                        char        al[32];

                        snprintf(al, sizeof(al), "n%d", src_nidx);
                        append_node_pattern_labels_sql(from_sql, al, src_np);
                        subq_append_props_containment(from_sql, 'n', src_nidx,
                                                      src_np->properties, row, ctx);
                    }
                }
                else
                {
                    /* Source not yet bound — join on graph_id only */
                    appendStringInfo(from_sql,
                        " JOIN pdb_edges e%d ON true", ei);
                    subq_scope_edge(from_sql, ei, ctx);
                }

                /* Source-node JOIN — added when src has a named variable
                 * that isn't already bound from an earlier pattern path
                 * AND isn't pinned to an outer-scope correlation.  Lets
                 * source-side WHERE expressions (a.name = ...) translate
                 * into SQL via subq_where_sql instead of falling through
                 * to residual-eval where `a` is unbound. */
                if (src_ni >= 0)
                {
                    const char *src_join_col =
                        (rp->direction == CYP_REL_LEFT)
                        ? "to_node" : "from_node";
                    appendStringInfo(from_sql,
                        " JOIN pdb_nodes n%d ON n%d.node_id = e%d.%s",
                        src_ni, src_ni, ei, src_join_col);
                    subq_scope_node(from_sql, src_ni, ctx);
                    /* Source label expression */
                    {
                        char _al[32];

                        snprintf(_al, sizeof(_al), "n%d", src_ni);
                        append_node_pattern_labels_sql(from_sql, _al, src_np);
                    }
                    subq_append_props_containment(from_sql, 'n', src_ni,
                                                  src_np->properties,
                                                  row, ctx);
                    /* Bind so subq_where_sql reads `a.name` from
                     * n<src_ni>.properties. */
                    if (src_np->variable)
                        subq_bind_var(binds, bind_count, src_np->variable, src_ni);
                }
            }
            else
            {
                /* Subsequent hop: chain from previous destination */
                int prev_ni = ni - 1;
                if (rp->direction == CYP_REL_LEFT)
                    appendStringInfo(from_sql,
                        " JOIN pdb_edges e%d ON e%d.to_node = n%d.node_id",
                        ei, ei, prev_ni);
                else
                    appendStringInfo(from_sql,
                        " JOIN pdb_edges e%d ON e%d.from_node = n%d.node_id",
                        ei, ei, prev_ni);
                subq_scope_edge(from_sql, ei, ctx);
            }

            /* --- Destination node join --- */
            if (rp->direction == CYP_REL_LEFT)
            {
                appendStringInfo(from_sql,
                    " JOIN pdb_nodes n%d ON n%d.node_id = e%d.from_node",
                    ni, ni, ei);
                subq_scope_node(from_sql, ni, ctx);
            }
            else if (rp->direction == CYP_REL_BOTH)
            {
                /* Undirected: dst is whichever endpoint isn't the src.
                 * Resolve src node_id: prefer an inner-bound var, else
                 * the outer correlation pinned above (look up the
                 * source variable in the outer scope), else fall back
                 * to "match either endpoint" (gives wrong dedup when
                 * the source is unconstrained — same as Neo4j's odd
                 * undirected-anonymous case). */
                int prev_ni;
                int64 outer_src_id = -1;

                if (h == 0)
                {
                    int src_nidx = subq_find_var(binds, *bind_count,
                                                  src_np->variable);
                    prev_ni = src_nidx;

                    if (prev_ni < 0 && src_np->variable)
                    {
                        int slot = cypher_var_table_lookup(ctx->vars,
                                                           src_np->variable);
                        if (slot >= 0 && slot < row->slot_count &&
                            !row->nulls[slot])
                        {
                            Datum nid = cypher_jsonb_get_field(
                                row->values[slot], PDB_KEY_SYS_ID);
                            if (DatumGetPointer(nid) != NULL)
                                outer_src_id = cypher_jsonb_to_int64(nid);
                        }
                    }
                }
                else
                    prev_ni = ni - 1;

                if (prev_ni >= 0)
                    appendStringInfo(from_sql,
                        " JOIN pdb_nodes n%d ON ((n%d.node_id = e%d.from_node"
                        " AND e%d.to_node = n%d.node_id) OR"
                        " (n%d.node_id = e%d.to_node"
                        " AND e%d.from_node = n%d.node_id))",
                        ni, ni, ei, ei, prev_ni,
                        ni, ei, ei, prev_ni);
                else if (outer_src_id >= 0)
                    appendStringInfo(from_sql,
                        " JOIN pdb_nodes n%d ON ((n%d.node_id = e%d.from_node"
                        " AND e%d.to_node = %ld) OR"
                        " (n%d.node_id = e%d.to_node"
                        " AND e%d.from_node = %ld))",
                        ni, ni, ei, ei, (long) outer_src_id,
                        ni, ei, ei, (long) outer_src_id);
                else
                    /* No bound source — match either endpoint */
                    appendStringInfo(from_sql,
                        " JOIN pdb_nodes n%d ON (n%d.node_id = e%d.from_node"
                        " OR n%d.node_id = e%d.to_node)",
                        ni, ni, ei, ni, ei);
                subq_scope_node(from_sql, ni, ctx);
            }
            else
            {
                appendStringInfo(from_sql,
                    " JOIN pdb_nodes n%d ON n%d.node_id = e%d.to_node",
                    ni, ni, ei);
                subq_scope_node(from_sql, ni, ctx);
            }

            /* Destination label expression */
            {
                char _al[32];

                snprintf(_al, sizeof(_al), "n%d", ni);
                append_node_pattern_labels_sql(from_sql, _al, dst_np);
            }

            /* Destination inline props: ...->(:L {p: v}) */
            subq_append_props_containment(from_sql, 'n', ni,
                                          dst_np->properties, row, ctx);

            /* Edge type filter (supports multiple types via IN-list) */
            if (rp->types.count > 0 && rp->types.items[0] &&
                rp->types.items[0]->tag == CYP_AST_LITERAL_STRING)
            {
                char edge_alias[8];
                if (where_sql->len > 0)
                    appendStringInfoString(where_sql, " AND ");
                snprintf(edge_alias, sizeof(edge_alias), "e%d", ei);
                if (rp->types.count == 1)
                {
                    CypherAstLiteralString *ts =
                        (CypherAstLiteralString *) rp->types.items[0];
                    char *q = quote_literal_cstr(ts->value);
                    appendStringInfo(where_sql,
                        "%s.edge_type = %s", edge_alias, q);
                    pfree(q);
                }
                else
                {
                    int ti;
                    appendStringInfo(where_sql, "%s.edge_type IN (", edge_alias);
                    for (ti = 0; ti < rp->types.count; ti++)
                    {
                        CypherAstLiteralString *ts =
                            (CypherAstLiteralString *) rp->types.items[ti];
                        char *q = quote_literal_cstr(ts->value);
                        if (ti > 0)
                            appendStringInfoChar(where_sql, ',');
                        appendStringInfoString(where_sql, q);
                        pfree(q);
                    }
                    appendStringInfoChar(where_sql, ')');
                }
            }

            /* Edge inline props: -[:T {p: v}]-> */
            if (rp->properties != NULL &&
                rp->properties->tag == CYP_AST_LITERAL_MAP)
            {
                if (where_sql->len > 0)
                    appendStringInfoString(where_sql, " AND true");
                else
                    appendStringInfoString(where_sql, "true");
                subq_append_props_containment(where_sql, 'e', ei,
                                              rp->properties, row, ctx);
            }

            /* Destination node: outer scope correlation.
             * If the destination variable references an outer-scope binding
             * (not yet bound internally), pin this node to that node_id.
             * Without this, EXISTS{(b)-[:r]->(a)} checks "b has any :r"
             * instead of "b has :r specifically to a". */
            if (dst_np->variable &&
                subq_find_var(binds, *bind_count, dst_np->variable) < 0)
            {
                int dst_slot = cypher_var_table_lookup(ctx->vars,
                                                       dst_np->variable);
                if (dst_slot >= 0 && dst_slot < row->slot_count &&
                    !row->nulls[dst_slot])
                {
                    Datum dst_nid = cypher_jsonb_get_field(
                        row->values[dst_slot], PDB_KEY_SYS_ID);
                    if (DatumGetPointer(dst_nid) != NULL)
                    {
                        int64 dst_id =
                            cypher_jsonb_to_int64(dst_nid);
                        if (where_sql->len > 0)
                            appendStringInfoString(where_sql, " AND ");
                        appendStringInfo(where_sql,
                            "n%d.node_id = %ld", ni, (long) dst_id);
                    }
                }
            }

            /* Record destination variable binding */
            subq_bind_var(binds, bind_count, dst_np->variable, ni);
        }

        /* Source node: outer scope correlation */
        if (src_np->variable &&
            subq_find_var(binds, *bind_count, src_np->variable) < 0)
        {
            int slot = cypher_var_table_lookup(ctx->vars, src_np->variable);
            if (slot >= 0 && slot < row->slot_count && !row->nulls[slot])
            {
                Datum nid = cypher_jsonb_get_field(
                    row->values[slot], PDB_KEY_SYS_ID);
                if (DatumGetPointer(nid) != NULL)
                {
                    CypherAstRelPattern *rp0 =
                        (CypherAstRelPattern *) pp->elements.items[1];
                    int64 id = cypher_jsonb_to_int64(nid);

                    if (where_sql->len > 0)
                        appendStringInfoString(where_sql, " AND ");
                    if (rp0->direction == CYP_REL_LEFT)
                        appendStringInfo(where_sql,
                            "e%d.to_node = %ld", first_ei, (long) id);
                    else if (rp0->direction == CYP_REL_BOTH)
                        appendStringInfo(where_sql,
                            "(e%d.from_node = %ld OR e%d.to_node = %ld)",
                            first_ei, (long) id, first_ei, (long) id);
                    else
                        appendStringInfo(where_sql,
                            "e%d.from_node = %ld", first_ei, (long) id);
                    append_bound_node_restated(where_sql, src_np, id, row, ctx);
                }
            }
        }
    }
}

/*
 * Unified evaluator for EXISTS and COUNT subqueries.
 * Handles both bare patterns and multi-MATCH clause bodies.
 */
/* Maximum residual WHEREs (typically just one). */
#define MAX_SUBQ_RESIDUAL 8

/* ----------------------------------------------------------------
 * The meet tier's reads (subq_evaluate): a bound node's typed band, and
 * the paths two bands make through a common middle node.
 * ---------------------------------------------------------------- */
static int64 subq_meet_probe_count = 0;

int64
cypher_subq_meet_probes(void)
{
    return subq_meet_probe_count;
}

/* The ids at the far end of node's edges of type t in direction dir (0
 * outgoing, 1 incoming, relative to node), from its run under the
 * overlay; a node the store holds no run for has none.  False when the
 * run carries no type or direction surface. */
static bool
meet_band_ids(int64 node, int16 t, int8 dir, int64 **ids_out, int32 *n_out)
{
    int64      *nbrs, *eids, *ids;
    int16      *types;
    int8       *dirs;
    int32       cnt = 0, lo = 0, hi, k, n = 0;
    int64       base = 0;

    *ids_out = NULL;
    *n_out = 0;
    if (!graph_store_get_neighbor_run_view(node, &nbrs, &types, &eids, &dirs, &cnt, &base))
        return true;
    if (types == NULL || dirs == NULL)
        return false;
    hi = cnt;
    if (!graph_store_typed_run_range(base, cnt, t, dir, &lo, &hi))
    {
        lo = 0;
        hi = cnt;
    }
    ids = palloc(sizeof(int64) * Max(hi - lo, 1));
    for (k = lo; k < hi; k++)
        if (types[k] == t && dirs[k] == dir)
            ids[n++] = GS_RUN_ID(nbrs, base, k);
    *ids_out = ids;
    *n_out = n;
    return true;
}

static int
meet_cmp_i64(const void *a, const void *b)
{
    int64       x = *(const int64 *) a;
    int64       y = *(const int64 *) b;

    return (x > y) - (x < y);
}

/* The paths through a common middle id: for each id both bands hold, the
 * product of its multiplicities (each a distinct edge).  With
 * exists_only, 1 at the first common id. */
static int64
meet_paths(int64 *a, int32 na, int64 *b, int32 nb, bool exists_only)
{
    int32       i = 0, j = 0;
    int64       total = 0;

    /* A side with no id has no meeting node.  Its array may be NULL (a node
     * with no run in the store), which qsort may not be given even with no
     * elements. */
    if (na <= 0 || nb <= 0)
        return 0;
    qsort(a, na, sizeof(int64), meet_cmp_i64);
    qsort(b, nb, sizeof(int64), meet_cmp_i64);
    while (i < na && j < nb)
    {
        if (a[i] < b[j])
            i++;
        else if (a[i] > b[j])
            j++;
        else
        {
            int64       v = a[i];
            int64       ra = 0, rb = 0;

            if (exists_only)
                return 1;
            while (i < na && a[i] == v)
                i++, ra++;
            while (j < nb && b[j] == v)
                j++, rb++;
            total += ra * rb;
        }
    }
    return total;
}

/*
 * A subquery expression's body imports the outer names in scope where the
 * expression stands (recorded by the analyzer; every outer name when
 * nothing was recorded) and plans them as a fixed base layer: no clause of
 * the body drops them.  The feed row carries exactly those names' values.
 */
static bool
subq_name_imported(const char *name, char **scope, int n, bool recorded)
{
    int         i;

    if (!recorded)
        return true;
    for (i = 0; i < n; i++)
        if (strcmp(scope[i], name) == 0)
            return true;
    return false;
}

static void
subq_set_imports(CypherExecContext *ctx, char **scope, int n, bool recorded)
{
    CypherVarTable *import = palloc0(sizeof(CypherVarTable));
    int         ri;

    cypher_var_table_init(import);
    for (ri = 0; ri < ctx->vars->count; ri++)
        if (subq_name_imported(ctx->vars->entries[ri].name, scope, n, recorded))
            cypher_var_table_add(import, ctx->vars->entries[ri].name,
                                 ctx->vars->entries[ri].kind);
    cypher_plan_set_import_context(import, true);
}

static void
subq_feed_row(CypherExecContext *ctx, CypherExecRow *row,
              CypherVarTable *inner_vars, char **scope, int n, bool recorded,
              CypherResultSet *feed_rs)
{
    CypherExecRow import_row;
    int         inner_slot_count = Max(inner_vars->count, 1);
    int         inner_slot = 0;
    int         k;

    cypher_row_init(&import_row, inner_slot_count);

    /* The body's table starts with the imports, in this table's order
     * (subq_set_imports adds them so, and cypher_plan_query seeds them
     * first), so the j-th imported name is the body's slot j.  A lookup
     * by name could land on a variable of the body's own. */
    for (k = 0; k < ctx->vars->count; k++)
    {
        if (!subq_name_imported(ctx->vars->entries[k].name, scope, n,
                                recorded))
            continue;
        if (inner_slot < inner_slot_count && k < row->slot_count &&
            !row->nulls[k])
        {
            import_row.values[inner_slot] = row->values[k];
            import_row.nulls[inner_slot] = false;
        }
        inner_slot++;
    }
    cypher_rs_add_row(feed_rs, &import_row);
}

/*
 * Whether one path of a pattern an expression matches names a node or a
 * relationship bound where the expression stands -- an outer name in scope
 * -- that the row holds as null.  Such a pattern matches nothing
 * (cypher_row_binding).  A name the pattern introduces is not in scope; a
 * value (a list's element, a comprehension's variable) is never a node
 * binding here.  Without a recorded scope nothing is known bound.
 */
static bool
pattern_path_binds_null(const CypherAstNode *pnode, char **scope, int scope_n,
                        bool recorded, CypherExecRow *row,
                        CypherExecContext *ctx)
{
    const CypherAstPatternPath *pp;
    int         i;

    if (!recorded || pnode == NULL || pnode->tag != CYP_AST_PATTERN_PATH)
        return false;
    pp = (const CypherAstPatternPath *) pnode;
    for (i = 0; i < pp->elements.count; i++)
    {
        const CypherAstNode *el = pp->elements.items[i];
        const char *v = NULL;
        int         slot, k;
        bool        in_scope = false;

        if (el->tag == CYP_AST_NODE_PATTERN)
            v = ((const CypherAstNodePattern *) el)->variable;
        else if (el->tag == CYP_AST_REL_PATTERN)
            v = ((const CypherAstRelPattern *) el)->variable;
        if (v == NULL)
            continue;
        for (k = 0; k < scope_n && !in_scope; k++)
            in_scope = (scope[k] != NULL && strcmp(scope[k], v) == 0);
        if (!in_scope)
            continue;
        slot = cypher_var_table_lookup(ctx->vars, v);
        if (slot < 0)
            continue;
        for (k = 0; k < ctx->vars->count; k++)
            if (ctx->vars->entries[k].slot == slot)
                break;
        if (k >= ctx->vars->count ||
            (ctx->vars->entries[k].kind != CYP_VAR_NODE &&
             ctx->vars->entries[k].kind != CYP_VAR_EDGE))
            continue;
        if (cypher_row_binding(row, slot, true) == CYPHER_BINDING_NULL)
            return true;
    }
    return false;
}

/* The same over a whole pattern (its comma-separated paths). */
static bool
pattern_binds_null(const CypherAstNode *pattern, char **scope, int scope_n,
                   bool recorded, CypherExecRow *row, CypherExecContext *ctx)
{
    int         i;

    if (pattern == NULL)
        return false;
    if (pattern->tag != CYP_AST_PATTERN)
        return pattern_path_binds_null(pattern, scope, scope_n, recorded,
                                       row, ctx);
    for (i = 0; i < ((const CypherAstPattern *) pattern)->paths.count; i++)
        if (pattern_path_binds_null(((const CypherAstPattern *) pattern)->paths.items[i],
                                    scope, scope_n, recorded, row, ctx))
            return true;
    return false;
}

/* The first column of each row a subquery body returns, as a list: a
 * COLLECT subquery, and a variable-length pattern comprehension's MATCH
 * query (`what` names it in an error).  Planned here, importing the names
 * in scope where the expression stands. */
static Datum
subq_collect_eval(CypherAstNode *inner_query, char **scope_names,
                  int scope_name_count, bool scope_recorded,
                  CypherExecRow *row, CypherExecContext *ctx, const char *what)
{
    MemoryContext plan_ctx, old_mctx;
    CypherPlanNode *inner_plan;
    CypherVarTable *inner_vars;
    CypherVarTable *saved_vars;
    uint64 saved_gen;
    CypherResultSet *inner_rs;
    CypherResultSet *feed_rs = palloc(sizeof(CypherResultSet));
    CypherResultSet *saved_feed;
    char *inner_err = NULL;
    JsonbParseState *jstate = NULL;
    JsonbValue *jresult;
    Jsonb *result;
    int ri;

    /* Create temp memory context for inner planning */
    plan_ctx = AllocSetContextCreate(ctx->exec_ctx,
                                     "COLLECT subquery",
                                     ALLOCSET_DEFAULT_SIZES);
    old_mctx = MemoryContextSwitchTo(plan_ctx);

    /* The names in scope here, as the body's base layer. */
    subq_set_imports(ctx, scope_names, scope_name_count,
                     scope_recorded);

    /* Plan inner query */
    inner_plan = cypher_plan_query(inner_query, plan_ctx,
                                   &inner_err);
    if (inner_plan == NULL)
    {
        char *plan_error;

        /* The planner's message lives in plan_ctx: copy it into the
         * caller's context before the delete. */
        MemoryContextSwitchTo(old_mctx);
        plan_error = pstrdup(inner_err ? inner_err : "unknown");
        MemoryContextDelete(plan_ctx);
        ereport(ERROR,
                (errcode(ERRCODE_SYNTAX_ERROR),
                 errmsg("%s error: %s", what, plan_error)));
    }

    /* This evaluation's own table: a subquery in the body is
     * planned while this one runs, and the planner reuses its
     * table. */
    inner_vars = cypher_plan_take_vars();

    /* The feed row: the imported names' values. */
    cypher_rs_init(feed_rs);
    subq_feed_row(ctx, row, inner_vars, scope_names,
                  scope_name_count, scope_recorded, feed_rs);

    /* Swap to inner var table and execute */
    saved_vars = ctx->vars;
    ctx->vars = inner_vars;
    saved_feed = ctx->foreach_feed_rs;
    ctx->foreach_feed_rs = feed_rs;

    /* Planned while its statement runs, so outside the plan the
     * statement's operations check walked. */
    cypher_check_allowed_operations(inner_plan);
    /* No row-invariant memo carried into the body: an enclosing Filter's
     * scan generation would keep, on the body's shared syntax tree, a value
     * evaluated into plan_ctx, which is deleted before the next outer row
     * evaluates the body again under the same generation.  An error
     * caught further out leaves it 0, which memoises nothing. */
    saved_gen = ctx->filter_scan_gen;
    ctx->filter_scan_gen = 0;
    inner_rs = cypher_exec_plan(inner_plan, ctx);
    ctx->filter_scan_gen = saved_gen;

    ctx->foreach_feed_rs = saved_feed;
    ctx->vars = saved_vars;

    MemoryContextSwitchTo(old_mctx);

    /*
     * Build JSONB array from inner query results.
     * Take first column (slot 0) from each result row.
     */
    pushJsonbValue(&jstate, WJB_BEGIN_ARRAY, NULL);

    if (inner_rs)
    {
        for (ri = 0; ri < inner_rs->row_count; ri++)
        {
            if (inner_rs->rows[ri].slot_count > 0 &&
                !inner_rs->rows[ri].nulls[0] &&
                DatumGetPointer(inner_rs->rows[ri].values[0]) != NULL)
            {
                Jsonb *elem = DatumGetJsonbP(
                    inner_rs->rows[ri].values[0]);

                if (JsonContainerIsScalar(&elem->root))
                {
                    JsonbValue scalar;
                    JsonbExtractScalar(&elem->root, &scalar);
                    pushJsonbValue(&jstate, WJB_ELEM, &scalar);
                }
                else
                {
                    JsonbValue bval;
                    bval.type = jbvBinary;
                    bval.val.binary.data = &elem->root;
                    bval.val.binary.len =
                        VARSIZE(elem) - VARHDRSZ;
                    pushJsonbValue(&jstate, WJB_ELEM, &bval);
                }
            }
            else
            {
                JsonbValue null_val;
                null_val.type = jbvNull;
                pushJsonbValue(&jstate, WJB_ELEM, &null_val);
            }
        }
    }

    jresult = pushJsonbValue(&jstate, WJB_END_ARRAY, NULL);

    /*
     * The array's elements still point into the inner rows, which live in
     * plan_ctx: flatten it into one Jsonb, in the caller's context, before
     * plan_ctx is deleted.
     */
    result = JsonbValueToJsonb(jresult);
    MemoryContextDelete(plan_ctx);
    return JsonbPGetDatum(result);
}

static Datum
subq_evaluate(CypherAstExistsSubquery *sub, CypherExecContext *ctx,
              CypherExecRow *row, bool is_count)
{
    StringInfoData from_sql;
    StringInfoData where_sql;
    StringInfoData result_sql;
    SubqVarBinding binds[MAX_SUBQ_VARS];
    int bind_count = 0;
    int eidx = 0;
    int nidx = 0;
    bool first_table = true;
    int ret;

    /* Full subquery body (with WITH / aggregation / etc).  Plan the
     * inner query as a standalone Cypher query, feed in outer var
     * values, and return true / count based on result row count
     * (openCypher TCK ExistentialSubquery2, scenario 2). */
    if (sub->inner_query != NULL)
    {
        MemoryContext plan_ctx, old_mctx;
        CypherPlanNode *inner_plan;
        CypherVarTable *inner_vars;
        CypherVarTable *saved_vars;
        uint64 saved_gen;
        CypherResultSet *inner_rs;
        CypherResultSet *feed_rs = palloc(sizeof(CypherResultSet));
        CypherResultSet *saved_feed;
        char *inner_err = NULL;
        int64 row_count;

        plan_ctx = AllocSetContextCreate(ctx->exec_ctx,
                                         "EXISTS subquery",
                                         ALLOCSET_DEFAULT_SIZES);
        old_mctx = MemoryContextSwitchTo(plan_ctx);

        subq_set_imports(ctx, sub->scope_names, sub->scope_name_count,
                         sub->scope_recorded);

        inner_plan = cypher_plan_query(sub->inner_query, plan_ctx,
                                       &inner_err);
        if (inner_plan == NULL)
        {
            char *plan_error;

            /* The planner's message lives in plan_ctx: copy it into the
             * caller's context before the delete. */
            MemoryContextSwitchTo(old_mctx);
            plan_error = pstrdup(inner_err ? inner_err : "unknown");
            MemoryContextDelete(plan_ctx);
            ereport(ERROR,
                    (errcode(ERRCODE_SYNTAX_ERROR),
                     errmsg("EXISTS subquery error: %s", plan_error)));
        }

        /* This evaluation's own table: a subquery in the body is planned
         * while this one runs, and the planner reuses its table. */
        inner_vars = cypher_plan_take_vars();

        cypher_rs_init(feed_rs);
        subq_feed_row(ctx, row, inner_vars, sub->scope_names,
                      sub->scope_name_count, sub->scope_recorded, feed_rs);

        saved_vars = ctx->vars;
        saved_feed = ctx->foreach_feed_rs;
        ctx->vars = inner_vars;
        ctx->foreach_feed_rs = feed_rs;

        /* Planned while its statement runs, so outside the plan the
         * statement's operations check walked. */
        cypher_check_allowed_operations(inner_plan);
        /* No row-invariant memo carried into the body, as in the COLLECT
         * subquery: plan_ctx, where the body evaluates, is deleted below. */
        saved_gen = ctx->filter_scan_gen;
        ctx->filter_scan_gen = 0;
        inner_rs = cypher_exec_plan(inner_plan, ctx);
        ctx->filter_scan_gen = saved_gen;

        ctx->vars = saved_vars;
        ctx->foreach_feed_rs = saved_feed;

        row_count = (inner_rs != NULL) ? (int64) inner_rs->row_count : 0;

        MemoryContextSwitchTo(old_mctx);
        MemoryContextDelete(plan_ctx);

        if (is_count)
            return cypher_make_jsonb_int(row_count);
        return cypher_make_jsonb_bool(row_count > 0);
    }

    /* A pattern naming an outer node or relationship that is null here
     * matches nothing: no row, before any tier below reads the row. */
    {
        bool        binds_null = pattern_binds_null(sub->pattern,
                                                    sub->scope_names,
                                                    sub->scope_name_count,
                                                    sub->scope_recorded,
                                                    row, ctx);
        int         mc;

        for (mc = 0; mc < sub->match_clauses.count && !binds_null; mc++)
        {
            const CypherAstMatch *m =
                (const CypherAstMatch *) sub->match_clauses.items[mc];

            if (!m->optional)
                binds_null = pattern_binds_null(m->pattern, sub->scope_names,
                                                sub->scope_name_count,
                                                sub->scope_recorded, row, ctx);
        }
        if (binds_null)
            return is_count ? cypher_make_jsonb_int(0)
                            : cypher_make_jsonb_bool(false);
    }

    /* Untranslatable WHEREs, evaluated by the expression evaluator
     * after the SQL pushdown provides candidate row bindings.  Used for
     * shapes like a nested EXISTS that references pattern-bound vars
     * (openCypher TCK ExistentialSubquery3, scenarios 1-3). */
    CypherAstNode *residual_wheres[MAX_SUBQ_RESIDUAL];
    int residual_count = 0;

    /* The anti-join shape NOT (a)-[:T]-(b) with BOTH endpoints bound
     * (excluding direct friends from friends of friends, for example) is
     * evaluated PER OUTER ROW.  Through the generic machinery each row
     * would build a fresh SQL string with inlined literals, parsed and
     * planned every row (parse/plan garbage accumulates in the SPI proc
     * context until SPI_finish, enough to exhaust host memory over a
     * large outer set), with a pointless pdb_nodes join.  This fast
     * path serves the shape with a PREPARED, parameterized, edge-only
     * existence probe: one parse per backend per shape, tuptable freed
     * immediately. */
    /* Degree tier -- a bare one-endpoint hop is a typed-run degree
     * read: COUNT { (n)-[:T]-() } is the run's degree, counting each
     * edge once and a self-loop once, and EXISTS is degree > 0.  One
     * endpoint must resolve to a row-bound id; the free side must be
     * anonymous or subquery-local and bare.  Serves from the default
     * graph under a fresh node epoch, a pending edge op overlaid per
     * touched endpoint; every decline falls through unchanged (the pair
     * probe below, then per-row SQL). */
    if (plexaridb_subq_degree_probe &&
        !cypher_exec_scope_active(ctx) &&
        sub->inner_query == NULL && sub->match_clauses.count == 0 &&
        sub->where == NULL && sub->pattern != NULL)
    {
        CypherAstNode *pnode = sub->pattern;

        if (pnode->tag == CYP_AST_PATTERN &&
            ((CypherAstPattern *) pnode)->paths.count == 1)
            pnode = ((CypherAstPattern *) pnode)->paths.items[0];

        if (pnode->tag == CYP_AST_PATTERN_PATH)
        {
            CypherAstPatternPath *pp = (CypherAstPatternPath *) pnode;

            if (pp->elements.count == 3 &&
                pp->elements.items[0]->tag == CYP_AST_NODE_PATTERN &&
                pp->elements.items[1]->tag == CYP_AST_REL_PATTERN &&
                pp->elements.items[2]->tag == CYP_AST_NODE_PATTERN)
            {
                CypherAstNodePattern *anp =
                    (CypherAstNodePattern *) pp->elements.items[0];
                CypherAstRelPattern *rp =
                    (CypherAstRelPattern *) pp->elements.items[1];
                CypherAstNodePattern *bnp =
                    (CypherAstNodePattern *) pp->elements.items[2];
                int aslot = anp->variable
                    ? cypher_var_table_lookup(ctx->vars, anp->variable) : -1;
                int bslot = bnp->variable
                    ? cypher_var_table_lookup(ctx->vars, bnp->variable) : -1;
                bool a_bound = (aslot >= 0 && aslot < row->slot_count &&
                                !row->nulls[aslot]);
                bool b_bound = (bslot >= 0 && bslot < row->slot_count &&
                                !row->nulls[bslot]);
                /* "Free": anonymous, or a name the outer scope never
                 * bound.  An outer variable that is NULL in this row is
                 * neither -- null propagation stays with the SQL path. */
                bool a_free = (anp->variable == NULL || aslot < 0);
                bool b_free = (bnp->variable == NULL || bslot < 0);
                CypherAstNodePattern *bound_np = NULL;
                CypherAstNodePattern *free_np = NULL;
                bool bound_is_first = false;
                int64 nid = 0;

                if (a_bound && b_free)
                {
                    bound_np = anp;
                    free_np = bnp;
                    bound_is_first = true;
                }
                else if (b_bound && a_free)
                {
                    bound_np = bnp;
                    free_np = anp;
                }

                if (bound_np != NULL &&
                    !rp->var_length && rp->properties == NULL &&
                    rp->types.count <= 1 &&
                    bound_np->labels.count == 0 &&
                    bound_np->label_or_groups.count == 0 &&
                    bound_np->properties == NULL &&
                    free_np->labels.count <= 1 &&   /* one label,
                                                     * elidability checked
                                                     * below */
                    free_np->label_or_groups.count == 0 &&
                    free_np->properties == NULL &&
                    cypher_jsonb_get_field_int64(
                        row->values[bound_is_first ? aslot : bslot],
                        PDB_KEY_SYS_ID, &nid) &&
                    pdb_ctx_default_graph(ctx) &&   /* the store is the default graph's */
                    graph_store_ensure_loaded() &&
                    graph_store_segments_edge_pending() == 0 &&
                    graph_store_edge_overlay_ready() &&   /* edge ops overlay per endpoint */
                    graph_store_node_epoch_fresh())
                {
                    int16 want_type = -1;
                    int8  want_dir = -1;
                    bool  type_dead = false;
                    bool  dst_check = false;
                    int16 dst_tid = 0;
                    bool  label_ok = true;

                    /* One label on the FREE node serves when it
                     * elides to a clean node type (the degree core then
                     * counts its neighbor-type sub-band); otherwise the
                     * SQL path keeps the shape. */
                    if (free_np->labels.count == 1)
                    {
                        CypherAstLiteralString *ls =
                            (CypherAstLiteralString *)
                                free_np->labels.items[0];

                        if (ls->value != NULL &&
                            graph_store_node_label_elidable(ls->value,
                                                            &dst_tid) &&
                            dst_tid > 0)
                            dst_check = true;
                        else
                            label_ok = false;
                    }

                    if (rp->types.count == 1)
                    {
                        CypherAstLiteralString *ts =
                            (CypherAstLiteralString *) rp->types.items[0];

                        want_type = graph_store_get_edge_type_id(ts->value);
                        if (want_type < 0)
                            type_dead = true;   /* clean store: zero edges */
                    }
                    /* dir bit is relative to the run's owner. */
                    if (rp->direction == CYP_REL_RIGHT)
                        want_dir = bound_is_first ? 0 : 1;
                    else if (rp->direction == CYP_REL_LEFT)
                        want_dir = bound_is_first ? 1 : 0;

                    if (type_dead)
                    {
                        graph_store_record_subq_csr_probe();
                        return is_count ? cypher_make_jsonb_int(0)
                                        : cypher_make_jsonb_bool(false);
                    }
                    {
                        int64 *nbrs; int16 *rtypes; int64 *eids; int8 *dirs;
                        int32  cnt = 0;
                        int64  base;
                        int64  deg = 0, ddeg = 0;
                        const int32 *nbi = graph_store_neighbor_indices_base();

                        if (!graph_store_get_neighbor_run_view(nid, &nbrs,
                                &rtypes, &eids, &dirs, &cnt, &base))
                        {
                            /* absent from the store with no pending op
                             * of its own: no edges */
                            graph_store_record_subq_csr_probe();
                            return is_count ? cypher_make_jsonb_int(0)
                                            : cypher_make_jsonb_bool(false);
                        }
                        if (base < 0)
                        {
                            /* A touched endpoint's merged copy has no
                             * index surface; count it whole. */
                            if (label_ok && rtypes != NULL && dirs != NULL &&
                                degree_of_copy(nbrs, rtypes, dirs, cnt,
                                               want_type, want_dir, nid,
                                               dst_check, dst_tid, &deg))
                            {
                                graph_store_record_subq_csr_probe();
                                return is_count ? cypher_make_jsonb_int(deg)
                                                : cypher_make_jsonb_bool(deg > 0);
                            }
                        }
                        /* The undirected arm reads neighbour indices for
                         * self-loop halving: require the index surface. */
                        else if (label_ok &&
                            (want_dir >= 0 || nbi != NULL) &&
                            degree_of_run(nbrs, rtypes, dirs, base, cnt,
                                          want_type, want_dir,
                                          graph_store_node_index(nid),
                                          false, dst_check, dst_tid, nbi,
                                          graph_store_node_type_ids_base(),
                                          &deg, &ddeg))
                        {
                            graph_store_record_subq_csr_probe();
                            return is_count ? cypher_make_jsonb_int(deg)
                                            : cypher_make_jsonb_bool(deg > 0);
                        }
                        /* type/dir surface missing: SQL serves */
                    }
                }
            }
        }
    }

    /* Meet tier -- (a)-[:T1]-(m)-[:T2]-(b) with both endpoints bound and
     * an anonymous plain middle, both hops directed and typed with
     * different types: the middle ids a's T1 band reaches against those
     * b's T2 band reaches.  EXISTS is a common id; COUNT sums, over the
     * common ids, the bands' multiplicities multiplied -- a path is a pair
     * of edges, and with the types different no edge serves both hops.
     * The pair probe's gates; any other shape, or a band the run cannot
     * give, falls through to the SQL below. */
    if (plexaridb_subq_meet_probe &&
        sub->inner_query == NULL && sub->match_clauses.count == 0 &&
        sub->where == NULL && sub->pattern != NULL &&
        !cypher_exec_scope_active(ctx) &&
        /* the bands are the store's, which no policy filters */
        !pdb_row_security_restricts())
    {
        CypherAstNode *pnode = sub->pattern;

        if (pnode->tag == CYP_AST_PATTERN &&
            ((CypherAstPattern *) pnode)->paths.count == 1)
            pnode = ((CypherAstPattern *) pnode)->paths.items[0];

        if (pnode->tag == CYP_AST_PATTERN_PATH &&
            ((CypherAstPatternPath *) pnode)->elements.count == 5)
        {
            CypherAstList *el = &((CypherAstPatternPath *) pnode)->elements;
            CypherAstNodePattern *anp = (CypherAstNodePattern *) el->items[0];
            CypherAstRelPattern *r1 = (CypherAstRelPattern *) el->items[1];
            CypherAstNodePattern *mnp = (CypherAstNodePattern *) el->items[2];
            CypherAstRelPattern *r2 = (CypherAstRelPattern *) el->items[3];
            CypherAstNodePattern *bnp = (CypherAstNodePattern *) el->items[4];
            int         aslot, bslot;
            int64       aid, bid;

            if (el->items[0]->tag == CYP_AST_NODE_PATTERN &&
                el->items[1]->tag == CYP_AST_REL_PATTERN &&
                el->items[2]->tag == CYP_AST_NODE_PATTERN &&
                el->items[3]->tag == CYP_AST_REL_PATTERN &&
                el->items[4]->tag == CYP_AST_NODE_PATTERN &&
                anp->variable != NULL && anp->labels.count == 0 && anp->properties == NULL &&
                bnp->variable != NULL && bnp->labels.count == 0 && bnp->properties == NULL &&
                mnp->variable == NULL && mnp->labels.count == 0 && mnp->properties == NULL &&
                anp->label_or_groups.count == 0 && bnp->label_or_groups.count == 0 &&
                mnp->label_or_groups.count == 0 &&
                r1->variable == NULL && !r1->var_length && r1->properties == NULL &&
                r2->variable == NULL && !r2->var_length && r2->properties == NULL &&
                r1->types.count == 1 && r2->types.count == 1 &&
                r1->direction != CYP_REL_BOTH && r2->direction != CYP_REL_BOTH &&
                strcmp(((CypherAstLiteralString *) r1->types.items[0])->value,
                       ((CypherAstLiteralString *) r2->types.items[0])->value) != 0 &&
                (aslot = cypher_var_table_lookup(ctx->vars, anp->variable)) >= 0 &&
                aslot < row->slot_count && !row->nulls[aslot] &&
                (bslot = cypher_var_table_lookup(ctx->vars, bnp->variable)) >= 0 &&
                bslot < row->slot_count && !row->nulls[bslot] &&
                cypher_jsonb_get_field_int64(row->values[aslot], PDB_KEY_SYS_ID, &aid) &&
                cypher_jsonb_get_field_int64(row->values[bslot], PDB_KEY_SYS_ID, &bid) &&
                pdb_ctx_default_graph(ctx) &&
                graph_store_ensure_loaded() &&
                graph_store_segments_edge_pending() == 0 &&
                graph_store_edge_overlay_ready())
            {
                int16       t1 = graph_store_get_edge_type_id(
                                ((CypherAstLiteralString *) r1->types.items[0])->value);
                int16       t2 = graph_store_get_edge_type_id(
                                ((CypherAstLiteralString *) r2->types.items[0])->value);
                /* the band's direction relative to its own endpoint: a's
                 * hop leaves a on ->, b's hop enters b on -> */
                int8        da = (r1->direction == CYP_REL_RIGHT) ? 0 : 1;
                int8        db = (r2->direction == CYP_REL_RIGHT) ? 1 : 0;
                int64      *ia = NULL, *ib = NULL;
                int32       na = 0, nb = 0;

                /* a type the clean store never saw has no edges */
                if (t1 < 0 || t2 < 0)
                {
                    subq_meet_probe_count++;
                    return is_count ? cypher_make_jsonb_int(0)
                                    : cypher_make_jsonb_bool(false);
                }
                if (meet_band_ids(aid, t1, da, &ia, &na) &&
                    meet_band_ids(bid, t2, db, &ib, &nb))
                {
                    int64       paths = meet_paths(ia, na, ib, nb, !is_count);

                    if (ia) pfree(ia);
                    if (ib) pfree(ib);
                    subq_meet_probe_count++;
                    return is_count ? cypher_make_jsonb_int(paths)
                                    : cypher_make_jsonb_bool(paths > 0);
                }
                if (ia) pfree(ia);
                if (ib) pfree(ib);
            }
        }
    }

    /* The pair probe: the store's runs and a cached SQL probe, neither
     * carrying the statement's scope -- none while one is set. */
    if (plexaridb_subq_pair_probe &&
        sub->inner_query == NULL && sub->match_clauses.count == 0 &&
        sub->where == NULL && sub->pattern != NULL && !is_count &&
        !cypher_exec_scope_active(ctx))
    {
        /* The pattern field may be the CYP_AST_PATTERN wrapper (one or
         * more paths) or a bare path; unwrap the single-path case. */
        CypherAstNode *pnode = sub->pattern;

        if (pnode->tag == CYP_AST_PATTERN &&
            ((CypherAstPattern *) pnode)->paths.count == 1)
            pnode = ((CypherAstPattern *) pnode)->paths.items[0];

        if (pnode->tag == CYP_AST_PATTERN_PATH)
        {
        CypherAstPatternPath *pp = (CypherAstPatternPath *) pnode;

        if (pp->elements.count == 3 &&
            pp->elements.items[0]->tag == CYP_AST_NODE_PATTERN &&
            pp->elements.items[1]->tag == CYP_AST_REL_PATTERN &&
            pp->elements.items[2]->tag == CYP_AST_NODE_PATTERN)
        {
            CypherAstNodePattern *anp = (CypherAstNodePattern *) pp->elements.items[0];
            CypherAstRelPattern  *rp  = (CypherAstRelPattern *) pp->elements.items[1];
            CypherAstNodePattern *bnp = (CypherAstNodePattern *) pp->elements.items[2];
            int aslot = anp->variable
                ? cypher_var_table_lookup(ctx->vars, anp->variable) : -1;
            int bslot = bnp->variable
                ? cypher_var_table_lookup(ctx->vars, bnp->variable) : -1;
            int64 aid, bid;

            if (!rp->var_length && rp->properties == NULL &&
                anp->labels.count == 0 && anp->properties == NULL &&
                bnp->labels.count == 0 && bnp->properties == NULL &&
                anp->label_or_groups.count == 0 && bnp->label_or_groups.count == 0 &&
                rp->types.count <= 1 &&
                aslot >= 0 && aslot < row->slot_count && !row->nulls[aslot] &&
                bslot >= 0 && bslot < row->slot_count && !row->nulls[bslot] &&
                cypher_jsonb_get_field_int64(row->values[aslot],
                                             PDB_KEY_SYS_ID, &aid) &&
                cypher_jsonb_get_field_int64(row->values[bslot],
                                             PDB_KEY_SYS_ID, &bid))
            {
                /* Tier 1: serve the probe from the CSR adjacency run --
                 * no SQL, no planner, one linear walk of an in-memory
                 * array.  Correct only when the store IS the committed
                 * adjacency: default graph, no pending edge op in the
                 * delta or the segments (the contract every CSR-topo
                 * serve relies on).  The SQL probe below can plan onto
                 * the edge-type btree before the store is attached, a
                 * scan of every edge of the type, and even attached it
                 * goes through an index pair per probe; the run walk
                 * reads one array and probes from the lower-degree
                 * endpoint. */
                if (pdb_ctx_default_graph(ctx) &&   /* the store is the default graph's */
                    graph_store_ensure_loaded() &&
                    graph_store_segments_edge_pending() == 0 &&
                    graph_store_edge_overlay_ready())   /* a touched endpoint reads its copy */
                {
                    int16 want_type = -1;
                    bool type_known = true;

                    if (rp->types.count == 1)
                    {
                        CypherAstLiteralString *ts =
                            (CypherAstLiteralString *) rp->types.items[0];

                        want_type = graph_store_get_edge_type_id(ts->value);
                        /* A type the clean store never saw has zero
                         * edges: the probe is a hard no. */
                        if (want_type < 0)
                            type_known = false;
                    }

                    if (!type_known)
                    {
                        graph_store_record_subq_csr_probe();
                        return cypher_make_jsonb_bool(false);
                    }

                    {
                        int64 *nbrs_a, *nbrs_b, *eids_scratch;
                        int16 *types_a, *types_b;
                        int8 *dirs_a, *dirs_b;
                        int32 cnt_a = 0, cnt_b = 0;
                        int64 base_a = 0, base_b = 0;
                        bool got_a, got_b;

                        got_a = graph_store_get_neighbor_run_view(aid,
                            &nbrs_a, &types_a, &eids_scratch, &dirs_a,
                            &cnt_a, &base_a);
                        got_b = graph_store_get_neighbor_run_view(bid,
                            &nbrs_b, &types_b, &eids_scratch, &dirs_b,
                            &cnt_b, &base_b);

                        /* No run in a clean store = no incident edges
                         * at all: a hard no from either endpoint. */
                        if (!got_a || !got_b)
                        {
                            graph_store_record_subq_csr_probe();
                            return cypher_make_jsonb_bool(false);
                        }

                        {
                            bool from_a = (cnt_a <= cnt_b);
                            int64 *nbrs = from_a ? nbrs_a : nbrs_b;
                            int64 base = from_a ? base_a : base_b;
                            int16 *ntypes = from_a ? types_a : types_b;
                            int8 *dirs = from_a ? dirs_a : dirs_b;
                            int32 cnt = from_a ? cnt_a : cnt_b;
                            int64 target = from_a ? bid : aid;
                            int want_dir = -1;  /* -1 = either */

                            /* dir bit is relative to the run's owner
                             * (0 = outgoing), so it flips when probing
                             * from b's run. */
                            if (rp->direction == CYP_REL_RIGHT)
                                want_dir = from_a ? 0 : 1;
                            else if (rp->direction == CYP_REL_LEFT)
                                want_dir = from_a ? 1 : 0;

                            if ((want_type < 0 || ntypes != NULL) &&
                                (want_dir < 0 || dirs != NULL))
                            {
                                bool found = false;
                                int32 k;

                                for (k = 0; k < cnt; k++)
                                {
                                    if (GS_RUN_ID(nbrs, base, k) != target)
                                        continue;
                                    if (want_type >= 0 &&
                                        ntypes[k] != want_type)
                                        continue;
                                    if (want_dir >= 0 &&
                                        dirs[k] != (int8) want_dir)
                                        continue;
                                    found = true;
                                    break;
                                }
                                graph_store_record_subq_csr_probe();
                                return cypher_make_jsonb_bool(found);
                            }
                            /* type/dir surface missing from this
                             * store: fall through to the SQL tier. */
                        }
                    }
                }

                /* Tier 2: prepared, parameterized SQL probe (one parse
                 * per backend per shape; tuptable freed per row).
                 * Slower than the run walk but still leak-free, and
                 * correct with pending deltas or named graphs. */
                {
                static SPIPlanPtr cached_plans[8];
                static char *cached_keys[8];
                StringInfoData psql;
                SPIPlanPtr plan = NULL;
                Oid argtypes[2] = {INT8OID, INT8OID};
                Datum argvals[2];
                int ci, ret2;
                bool found_edge;

                initStringInfo(&psql);
                appendStringInfoString(&psql,
                    "SELECT 1 FROM pdb_edges e WHERE ");
                if (rp->direction == CYP_REL_RIGHT)
                    appendStringInfoString(&psql,
                        "e.from_node = $1 AND e.to_node = $2");
                else if (rp->direction == CYP_REL_LEFT)
                    appendStringInfoString(&psql,
                        "e.from_node = $2 AND e.to_node = $1");
                else
                    appendStringInfoString(&psql,
                        "((e.from_node = $1 AND e.to_node = $2) OR "
                        "(e.from_node = $2 AND e.to_node = $1))");
                if (rp->types.count == 1)
                {
                    CypherAstLiteralString *ts =
                        (CypherAstLiteralString *) rp->types.items[0];
                    char *q = quote_literal_cstr(ts->value);

                    appendStringInfo(&psql, " AND e.edge_type = %s", q);
                    pfree(q);
                }
                cypher_scope_clause_declined(&psql, "e", PDB_SCOPE_EDGE, ctx);
                appendStringInfoString(&psql, " LIMIT 1");

                for (ci = 0; ci < 8; ci++)
                {
                    if (cached_keys[ci] == NULL)
                        break;
                    if (strcmp(cached_keys[ci], psql.data) == 0)
                    {
                        plan = cached_plans[ci];
                        break;
                    }
                }
                if (plan == NULL)
                {
                    plan = SPI_prepare(psql.data, 2, argtypes);
                    if (plan != NULL && ci < 8)
                    {
                        SPI_keepplan(plan);
                        cached_keys[ci] = MemoryContextStrdup(
                            TopMemoryContext, psql.data);
                        cached_plans[ci] = plan;
                    }
                }
                pfree(psql.data);
                if (plan != NULL)
                {
                    argvals[0] = Int64GetDatum(aid);
                    argvals[1] = Int64GetDatum(bid);
                    ret2 = SPI_execute_plan(plan, argvals, NULL, true, 1);
                    found_edge = (ret2 == SPI_OK_SELECT && SPI_processed > 0);
                    SPI_freetuptable(SPI_tuptable);
                    return cypher_make_jsonb_bool(found_edge);
                }
                /* prepare failed: fall through to the generic machinery */
                }
            }
        }
        }
    }

    /* Under an audited scope the pattern's steps are audited before the
     * SQL below answers it. */
    if (cypher_exec_scope_audited(ctx))
    {
        CypherAstNode **paths;
        int         npaths = 0;
        int         mc;
        int         pi;
        int         alloc = 0;

        for (mc = 0; mc < sub->match_clauses.count; mc++)
            alloc += ((CypherAstPattern *)
                      ((CypherAstMatch *) sub->match_clauses.items[mc])->pattern)->paths.count;
        if (sub->match_clauses.count == 0 && sub->pattern != NULL)
            alloc += sub->pattern->tag == CYP_AST_PATTERN
                ? ((CypherAstPattern *) sub->pattern)->paths.count : 1;
        paths = palloc0(sizeof(CypherAstNode *) * Max(alloc, 1));
        for (mc = 0; mc < sub->match_clauses.count; mc++)
        {
            CypherAstPattern *pat = (CypherAstPattern *)
                ((CypherAstMatch *) sub->match_clauses.items[mc])->pattern;

            for (pi = 0; pi < pat->paths.count; pi++)
                paths[npaths++] = pat->paths.items[pi];
        }
        if (sub->match_clauses.count == 0 && sub->pattern != NULL)
        {
            if (sub->pattern->tag == CYP_AST_PATTERN)
                for (pi = 0; pi < ((CypherAstPattern *) sub->pattern)->paths.count; pi++)
                    paths[npaths++] = ((CypherAstPattern *) sub->pattern)->paths.items[pi];
            else
                paths[npaths++] = sub->pattern;
        }
        subq_pattern_audit(paths, npaths, sub->scope_names, sub->scope_name_count,
                           sub->scope_recorded, NULL, 0, row, ctx);
        pfree(paths);
    }

    initStringInfo(&from_sql);
    initStringInfo(&where_sql);
    initStringInfo(&result_sql);

    /* A pattern the SQL below cannot walk -- variable-length, or two or
     * more relationships one edge could serve -- never reaches it: the
     * parser gave its body a MATCH query (inner_query, answered above). */
    if (subq_body_needs_match(sub))
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("a subquery pattern that needs a MATCH reached the one-hop evaluator")));

    if (sub->match_clauses.count > 0)
    {
        /* Multi-MATCH body */
        int mc;
        for (mc = 0; mc < sub->match_clauses.count; mc++)
        {
            CypherAstMatch *match =
                (CypherAstMatch *) sub->match_clauses.items[mc];
            CypherAstPattern *pat = (CypherAstPattern *) match->pattern;
            int pi;

            for (pi = 0; pi < pat->paths.count; pi++)
            {
                CypherAstPatternPath *pp =
                    (CypherAstPatternPath *) pat->paths.items[pi];

                subq_process_pattern_path(pp, &eidx, &nidx, &first_table,
                                          binds, &bind_count, ctx, row,
                                          &from_sql, &where_sql);
            }

            /* Apply this MATCH clause's WHERE.  If subq_append_where
             * couldn't translate it (e.g. nested EXISTS, function call
             * over pattern vars), stash it for residual evaluation by
             * the expression evaluator after candidate matches arrive
             * from SQL. */
            if (match->where)
            {
                if (!subq_append_where(match->where, binds, bind_count,
                                       ctx, row, &where_sql)
                    && residual_count < MAX_SUBQ_RESIDUAL)
                {
                    residual_wheres[residual_count++] = match->where;
                }
            }
        }
    }
    else if (sub->pattern)
    {
        /* A bare pattern */
        CypherAstPattern *pat = (CypherAstPattern *) sub->pattern;
        int pi;

        for (pi = 0; pi < pat->paths.count; pi++)
        {
            CypherAstPatternPath *pp =
                (CypherAstPatternPath *) pat->paths.items[pi];

            subq_process_pattern_path(pp, &eidx, &nidx, &first_table,
                                      binds, &bind_count, ctx, row,
                                      &from_sql, &where_sql);
        }

        /* The bare pattern's WHERE — the same residual-fallback policy. */
        if (sub->where)
        {
            if (!subq_append_where(sub->where, binds, bind_count,
                                   ctx, row, &where_sql)
                && residual_count < MAX_SUBQ_RESIDUAL)
            {
                residual_wheres[residual_count++] = sub->where;
            }
        }
    }

    /* Assemble final SQL */
    /* When residual WHEREs exist (e.g. nested EXISTS), the SQL alone
     * can't decide the predicate.  Switch to a residual-eval path:
     * fetch each bound node's (id, labels, properties) so the var
     * bindings can be materialized, injected into ctx->vars, and
     * run the residual via cypher_eval_expr_bool.  All residuals must
     * pass per row for it to count. */
    if (residual_count > 0)
    {
        int i;
        int node_bind_count = 0;
        int node_bind_idxs[MAX_SUBQ_VARS];
        int bind_cols[MAX_SUBQ_VARS];
        int ncols = 0;

        /* The named bindings the residual can read: nodes and
         * relationships alike, each materialized into its slot. */
        for (i = 0; i < bind_count; i++)
        {
            if (binds[i].name != NULL)
            {
                bind_cols[node_bind_count] = ncols + 1;
                ncols += binds[i].is_edge ? 5 : 3;
                node_bind_idxs[node_bind_count++] = i;
            }
        }

        if (node_bind_count == 0 || from_sql.len == 0)
        {
            /* Nothing of the pattern is named, so the residual reads only
             * the outer row: decide it once, then count the pattern. */
            for (i = 0; i < residual_count; i++)
            {
                if (!cypher_eval_expr_bool(residual_wheres[i], row, ctx))
                {
                    pfree(from_sql.data);
                    pfree(where_sql.data);
                    pfree(result_sql.data);
                    return is_count ? cypher_make_jsonb_int(0)
                                    : cypher_make_jsonb_bool(false);
                }
            }
            goto sql_only_path;
        }

        /* Build the projected columns: a node bind projects node_id,
         * comma-joined labels and properties; a relationship bind its
         * id, ends, type and properties. */
        resetStringInfo(&result_sql);
        appendStringInfoString(&result_sql, "SELECT ");
        for (i = 0; i < node_bind_count; i++)
        {
            int b = node_bind_idxs[i];
            if (i > 0)
                appendStringInfoString(&result_sql, ", ");
            if (binds[b].is_edge)
                appendStringInfo(&result_sql,
                    "e%d.edge_id, e%d.from_node, e%d.to_node, e%d.edge_type, e%d.properties",
                    binds[b].table_idx, binds[b].table_idx, binds[b].table_idx,
                    binds[b].table_idx, binds[b].table_idx);
            else
                appendStringInfo(&result_sql,
                    "n%d.node_id, array_to_string(n%d.node_labels, ','), n%d.properties",
                    binds[b].node_idx, binds[b].node_idx, binds[b].node_idx);
        }
        appendStringInfoString(&result_sql, from_sql.data);
        if (where_sql.len > 0)
        {
            appendStringInfoString(&result_sql, " WHERE ");
            appendStringInfoString(&result_sql, where_sql.data);
        }

        ret = SPI_execute(result_sql.data, false, 0);
        if (ret != SPI_OK_SELECT)
        {
            pfree(from_sql.data);
            pfree(where_sql.data);
            pfree(result_sql.data);
            return is_count ? cypher_make_jsonb_int(0)
                            : cypher_make_jsonb_bool(false);
        }

        /* Save outer var state so it can be restored.  ctx->vars is
         * extended temporarily with the node bind names, plus the row's
         * slot array grows to accommodate. */
        CypherVarTable *saved_vars = ctx->vars;
        CypherVarTable *extended_vars = palloc(sizeof(CypherVarTable));
        int saved_slot_count = row->slot_count;
        int new_slot_count = saved_slot_count + node_bind_count;

        /* Build an extended var table that includes the inner var names.
         * If a name already exists (analyzer pre-registered it in the
         * outer scope for visibility checks), reuse its existing slot
         * instead of appending a duplicate.  Without this reuse,
         * cypher_var_table_lookup returns the FIRST match's index, which
         * differs from the duplicate's slot — and the residual evaluator
         * writes to the duplicate's slot, so lookup-based reads see
         * NULL (the original pre-registered entry's empty slot).
         * Example: nested EXISTS where outer's MATCH (a)-[:R]->(b)
         * binds `b` for the subquery, and a nested
         * EXISTS { MATCH (b)-[:R]->(c) } must pin b's value; with a
         * duplicate slot the inner would see b as null and match ANY
         * b with an outgoing edge. */
        extended_vars->entries = palloc(
            (saved_vars->count + node_bind_count) * sizeof(CypherVarEntry));
        extended_vars->count = saved_vars->count;
        extended_vars->capacity = saved_vars->count + node_bind_count;
        for (i = 0; i < saved_vars->count; i++)
            extended_vars->entries[i] = saved_vars->entries[i];

        /* Record per-bind slot (may reuse an existing entry's slot). */
        int bind_slots[MAX_SUBQ_VARS];
        int append_count = 0;
        for (i = 0; i < node_bind_count; i++)
        {
            int b = node_bind_idxs[i];
            const char *bname = binds[b].name;
            int existing = cypher_var_table_lookup(extended_vars, bname);
            int new_slot;
            if (existing >= 0)
            {
                /* Reuse the existing entry's slot. */
                new_slot = extended_vars->entries[existing].slot;
            }
            else
            {
                /* Append a fresh entry at slot = saved_slot_count + append_count. */
                new_slot = saved_slot_count + append_count;
                extended_vars->entries[extended_vars->count].name =
                    pstrdup(bname);
                extended_vars->entries[extended_vars->count].name_len =
                    (int) strlen(bname);
                extended_vars->entries[extended_vars->count].kind =
                    binds[b].is_edge ? CYP_VAR_EDGE : CYP_VAR_NODE;
                extended_vars->entries[extended_vars->count].slot = new_slot;
                extended_vars->entries[extended_vars->count].scalar_is_literal = false;
                extended_vars->entries[extended_vars->count].scalar_is_list_or_map = false;
                extended_vars->count++;
                append_count++;
            }
            bind_slots[i] = new_slot;
        }
        /* Built by hand per call, where the next call's table can land
         * at the same address: its own stamp keeps slot caches apart. */
        cypher_var_table_restamp(extended_vars);
        /* Adjust new_slot_count to account for reuse: the row's value
         * array grows only by the count of FRESHLY appended entries. */
        new_slot_count = saved_slot_count + append_count;

        Datum *new_values = palloc(new_slot_count * sizeof(Datum));
        bool *new_nulls = palloc(new_slot_count * sizeof(bool));
        for (i = 0; i < saved_slot_count; i++)
        {
            new_values[i] = row->values[i];
            new_nulls[i] = row->nulls[i];
        }

        Datum *saved_values_ptr = row->values;
        bool *saved_nulls_ptr = row->nulls;
        row->values = new_values;
        row->nulls = new_nulls;
        row->slot_count = new_slot_count;
        ctx->vars = extended_vars;

        /* Materialize all node bindings BEFORE entering the residual
         * eval loop.  The residual is likely a nested EXISTS that
         * issues its own SPI_execute, which clobbers SPI_tuptable;
         * row data from the outer tuptable cannot be safely read
         * mid-iteration. */
        int n_rows = SPI_processed;
        Datum **row_bindings = palloc(n_rows * sizeof(Datum *));
        for (i = 0; i < n_rows; i++)
        {
            int j;
            row_bindings[i] = palloc(node_bind_count * sizeof(Datum));
            for (j = 0; j < node_bind_count; j++)
            {
                bool isnull;
                int col_id = bind_cols[j];
                int col_labels = bind_cols[j] + 1;
                int col_props = bind_cols[j] + 2;
                int64 nid;
                char *labels_csv;
                bool props_null;
                Datum props;

                if (binds[node_bind_idxs[j]].is_edge)
                {
                    HeapTuple   tup = SPI_tuptable->vals[i];
                    TupleDesc   td = SPI_tuptable->tupdesc;
                    int64       eid, efrom, eto;
                    char       *etype;
                    bool        eprops_null;
                    Datum       eprops;

                    eid = DatumGetInt64(SPI_getbinval(tup, td, bind_cols[j], &isnull));
                    efrom = DatumGetInt64(SPI_getbinval(tup, td, bind_cols[j] + 1, &isnull));
                    eto = DatumGetInt64(SPI_getbinval(tup, td, bind_cols[j] + 2, &isnull));
                    etype = SPI_getvalue(tup, td, bind_cols[j] + 3);
                    eprops = SPI_getbinval(tup, td, bind_cols[j] + 4, &eprops_null);
                    row_bindings[i][j] = cypher_build_edge_jsonb(eid, efrom, eto,
                                                                 etype ? etype : "",
                                                                 eprops, eprops_null);
                    if (etype)
                        pfree(etype);
                    continue;
                }
                nid = DatumGetInt64(SPI_getbinval(
                    SPI_tuptable->vals[i],
                    SPI_tuptable->tupdesc, col_id, &isnull));
                labels_csv = SPI_getvalue(
                    SPI_tuptable->vals[i],
                    SPI_tuptable->tupdesc, col_labels);
                props = SPI_getbinval(
                    SPI_tuptable->vals[i],
                    SPI_tuptable->tupdesc, col_props, &props_null);

                row_bindings[i][j] = cypher_build_node_jsonb(
                    nid, labels_csv ? labels_csv : "",
                    props, props_null);
                if (labels_csv) pfree(labels_csv);
            }
        }
        SPI_freetuptable(SPI_tuptable);

        /* Now evaluate residuals.  SPI_tuptable will get reused by
         * inner SPI_execute calls inside cypher_eval_expr_bool — but
         * everything needed has already been extracted. */
        int64 match_count = 0;
        for (i = 0; i < n_rows; i++)
        {
            int j;
            bool all_pass = true;
            for (j = 0; j < node_bind_count; j++)
            {
                /* Write to the slot recorded earlier (may reuse an existing
                 * outer-scope entry's slot, or be the newly-appended one). */
                int slot = bind_slots[j];
                row->values[slot] = row_bindings[i][j];
                row->nulls[slot] = false;
            }

            for (j = 0; j < residual_count; j++)
            {
                if (!cypher_eval_expr_bool(residual_wheres[j], row, ctx))
                {
                    all_pass = false;
                    break;
                }
            }
            if (all_pass)
            {
                match_count++;
                if (!is_count)
                    break;  /* EXISTS short-circuits */
            }
        }

        /* Free per-row bindings array. */
        for (i = 0; i < n_rows; i++)
            pfree(row_bindings[i]);
        pfree(row_bindings);

        /* Restore. */
        ctx->vars = saved_vars;
        row->values = saved_values_ptr;
        row->nulls = saved_nulls_ptr;
        row->slot_count = saved_slot_count;
        pfree(new_values);
        pfree(new_nulls);
        pfree(extended_vars->entries);

        pfree(from_sql.data);
        pfree(where_sql.data);
        pfree(result_sql.data);

        return is_count ? cypher_make_jsonb_int(match_count)
                        : cypher_make_jsonb_bool(match_count > 0);
    }

sql_only_path:
    if (is_count)
        appendStringInfoString(&result_sql, "SELECT COUNT(*)");
    else
        appendStringInfoString(&result_sql, "SELECT 1");

    if (from_sql.len > 0)
        appendStringInfoString(&result_sql, from_sql.data);
    else
    {
        /* Fallback: no pattern → count all nodes */
        appendStringInfoString(&result_sql, " FROM pdb_nodes WHERE true");
        cypher_scope_clause(&result_sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
        if (!is_count)
            appendStringInfoString(&result_sql, " LIMIT 1");

        ret = SPI_execute(result_sql.data, false, is_count ? 0 : 1);
        goto done;
    }

    if (where_sql.len > 0)
    {
        appendStringInfoString(&result_sql, " WHERE ");
        appendStringInfoString(&result_sql, where_sql.data);
    }

    if (!is_count)
        appendStringInfoString(&result_sql, " LIMIT 1");

    /* Use read_only=false so that within-query deletions (DETACH DELETE
     * earlier in the same Cypher statement) are visible to the EXISTS/COUNT
     * subquery.  With read_only=true the SPI snapshot may predate the DELETE,
     * causing EXISTS to incorrectly return true for deleted nodes. */
    ret = SPI_execute(result_sql.data, false, is_count ? 0 : 1);

done:
    pfree(from_sql.data);
    pfree(where_sql.data);

    if (is_count)
    {
        int64 count_val = 0;
        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            bool isnull;
            count_val = DatumGetInt64(
                SPI_getbinval(SPI_tuptable->vals[0],
                              SPI_tuptable->tupdesc, 1, &isnull));
            if (isnull) count_val = 0;
        }
        pfree(result_sql.data);
        /* Per-outer-row probe: free the tuptable NOW, not at SPI_finish,
         * or the tuptables of a large outer set pile up (see the
         * anti-join probe above). */
        SPI_freetuptable(SPI_tuptable);
        return cypher_make_jsonb_int(count_val);
    }
    else
    {
        bool result_val = (ret == SPI_OK_SELECT && SPI_processed > 0);
        pfree(result_sql.data);
        SPI_freetuptable(SPI_tuptable);
        return cypher_make_jsonb_bool(result_val);
    }
}

/* ----------------------------------------------------------------------------
 * Row-invariance test for filter-operand memoization.
 *
 * Returns true only when `expr` provably evaluates to the same value for
 * every row of a single filter scan, so it can be evaluated once instead of
 * per row.  Deliberately conservative: an allowlist of pure-value shapes,
 * defaulting to "not invariant" for anything unrecognized.
 *
 *   invariant:    literals; PARAM (fixed per query execution); unary / binary
 *                 ops over invariant operands; and a small allowlist of
 *                 stable temporal builtins (datetime/date/localdatetime/time/
 *                 duration) whose value is fixed for the statement.
 *   NOT invariant: IDENT, PROP_ACCESS (row data); subqueries, comprehensions,
 *                 CASE, map/list construction, and any function not on the
 *                 stable allowlist (e.g. rand(), which must vary per row).
 *
 * `datetime() - duration('P30D')` is the motivating case: no row reference,
 * yet re-evaluated per row unless cached, far slower than a constant literal.
 * ---------------------------------------------------------------------------- */
static bool
cypher_expr_is_row_invariant(CypherAstNode *expr)
{
    check_stack_depth();

    if (expr == NULL)
        return true;            /* NULL operand is a constant */

    switch (expr->tag)
    {
        case CYP_AST_LITERAL_INT:
        case CYP_AST_LITERAL_FLOAT:
        case CYP_AST_LITERAL_STRING:
        case CYP_AST_LITERAL_BOOL:
        case CYP_AST_LITERAL_NULL:
        case CYP_AST_PARAM:
            return true;

        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *op = (CypherAstUnaryOp *) expr;
            return cypher_expr_is_row_invariant(op->operand);
        }

        case CYP_AST_BINARY_OP:
        case CYP_AST_COMPARISON:
        {
            CypherAstBinaryOp *op = (CypherAstBinaryOp *) expr;
            return cypher_expr_is_row_invariant(op->left) &&
                   cypher_expr_is_row_invariant(op->right);
        }

        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) expr;
            int i;
            /* Only stable, statement-fixed builtins.  Anything else
             * (rand(), randomUUID(), user funcs, …) may legitimately vary
             * per row and must not be hoisted. */
            static const char *const stable_fns[] = {
                "datetime", "localdatetime", "date", "time",
                "localtime", "duration", NULL
            };
            bool stable = false;
            int k;

            if (fc->func_name == NULL)
                return false;
            for (k = 0; stable_fns[k] != NULL; k++)
            {
                if (pg_strcasecmp(fc->func_name, stable_fns[k]) == 0)
                {
                    stable = true;
                    break;
                }
            }
            if (!stable)
                return false;
            for (i = 0; i < fc->args.count; i++)
            {
                if (!cypher_expr_is_row_invariant(fc->args.items[i]))
                    return false;
            }
            return true;
        }

        default:
            /* IDENT, PROP_ACCESS, subqueries, comprehensions, CASE, map/list
             * construction, patterns — treat as row-dependent. */
            return false;
    }
}

/* Evaluate one operand of a binary op, memoizing it for the current filter
 * scan when it is row-invariant.  `slot` selects which operand's cache to use
 * (0 = left, 1 = right).  The classification (left/right_invariant) is computed
 * once and reused; the cached Datum is keyed by ctx->filter_scan_gen so it is
 * recomputed for each new scan and across distinct scopes.  Outside a filter
 * scan (gen == 0) nothing is cached — behaviour is identical to a plain eval. */
static Datum
cypher_eval_binop_operand(CypherAstBinaryOp *binop, int slot,
                          CypherExecRow *row, CypherExecContext *ctx)
{
    CypherAstNode *operand = (slot == 0) ? binop->left : binop->right;
    bool           invariant;

    if (!binop->inv_classified)
    {
        binop->left_invariant  = cypher_expr_is_row_invariant(binop->left) ? 1 : 0;
        binop->right_invariant = cypher_expr_is_row_invariant(binop->right) ? 1 : 0;
        binop->inv_classified  = 1;
    }
    invariant = (slot == 0) ? binop->left_invariant : binop->right_invariant;

    /* Only memoize inside an active filter scan; gen 0 means "no scan",
     * so fall through to a normal per-call eval. */
    if (invariant && ctx != NULL && ctx->filter_scan_gen != 0)
    {
        uint64 *gen   = (slot == 0) ? &binop->left_inv_gen  : &binop->right_inv_gen;
        Datum  *cache = (slot == 0) ? &binop->left_inv_cache : &binop->right_inv_cache;

        if (*gen != ctx->filter_scan_gen)
        {
            *cache = cypher_eval_expr(operand, row, ctx);
            *gen   = ctx->filter_scan_gen;
        }
        return *cache;
    }

    return cypher_eval_expr(operand, row, ctx);
}

/*
 * Whether a node holds one label of a label check.  `labels` are the
 * node's labels in order, the first its type.  A node pattern's label
 * expression stores two prefixed forms, read here as the scan SQL reads
 * them (append_label_filter): "!L" holds when the node lacks L, and "%P"
 * when the node's type matches P% under LIKE.
 */
static bool
label_atom_holds(char **labels, const int *lens, int count, const char *atom)
{
    const char *name = atom;
    bool        negated = false;
    int         i;

    if (atom[0] == '%')
    {
        char   *pattern;
        bool    like;

        if (count == 0)
            return false;
        pattern = psprintf("%s%%", atom + 1);
        like = DatumGetBool(DirectFunctionCall2Coll(textlike,
                                                    DEFAULT_COLLATION_OID,
                                                    PointerGetDatum(cstring_to_text_with_len(labels[0], lens[0])),
                                                    PointerGetDatum(cstring_to_text(pattern))));
        pfree(pattern);
        return like;
    }
    if (atom[0] == '!')
    {
        negated = true;
        name = atom + 1;
    }
    for (i = 0; i < count; i++)
    {
        if (lens[i] == (int) strlen(name) &&
            strncmp(labels[i], name, lens[i]) == 0)
            return !negated;
    }
    return negated;
}

/* ============================================================================
 * Main Expression Evaluator
 * ============================================================================ */

Datum
cypher_eval_expr(CypherAstNode *expr, CypherExecRow *row,
                 CypherExecContext *ctx)
{
    /* Deeply nested expressions recurse here through PROP_ACCESS,
     * BINOP, FUNC_CALL.  Guard against C-stack overflow from
     * pathological inputs (parser may admit thousands of nested
     * parens or chained ops). */
    check_stack_depth();

    if (expr == NULL)
        return cypher_make_jsonb_null();

    switch (expr->tag)
    {
        /* Variable reference */
        case CYP_AST_IDENT:
        {
            CypherAstIdent *id = (CypherAstIdent *) expr;
            int slot;

            /* Hot path: the slot cached by a prior eval against this
             * version of this var table (its stamp), which skips the
             * strcmp scan over ctx->vars.  Any other table, or the same
             * table after a change, misses and refreshes the cache.  A
             * zeroed table (stamp 0) never hits: a fresh node's cache
             * holds stamp 0 too. */
            if (id->slot_cache_stamp == ctx->vars->stamp &&
                ctx->vars->stamp != 0)
            {
                slot = id->slot_cache;
            }
            else
            {
                if (id->name[0] == '*' && id->name[1] == '\0')
                    return cypher_make_jsonb_null();
                slot = cypher_var_table_lookup(ctx->vars, id->name);
                id->slot_cache = slot;
                id->slot_cache_stamp = ctx->vars->stamp;
            }

            if (slot < 0 || slot >= row->slot_count)
                return cypher_make_jsonb_null();

            if (row->nulls[slot])
                return cypher_make_jsonb_null();

            return row->values[slot];
        }

        /* Property access: expr.prop */
        case CYP_AST_PROP_ACCESS:
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *) expr;
            Datum base = cypher_eval_expr(pa->expr, row, ctx);

            if (DatumGetPointer(base) == NULL ||
                cypher_jsonb_is_null_value(base))
                return cypher_make_jsonb_null();

            {
                Jsonb *jb = DatumGetJsonbP(base);

                /* Property access on a non-map (and non-node, non-rel)
                 * value is a runtime TypeError per Cypher spec
                 * (InvalidArgumentType). */
                if (!JsonContainerIsObject(&jb->root))
                {
                    ereport(ERROR,
                            (errcode(ERRCODE_DATATYPE_MISMATCH),
                             errmsg("TypeError: InvalidArgumentType — "
                                    "property access .%s requires a "
                                    "NODE, RELATIONSHIP, or MAP, got %s",
                                    pa->prop_name,
                                    cypher_jsonb_type_name(base)),
                             PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentType")));
                }

                /* Cypher EntityNotFound: accessing properties of a node
                 * or relationship that has been deleted in this query
                 * raises DeletedEntityAccess.  Skip the deleted-set
                 * check entirely when the set is empty (the common
                 * case in non-mutating queries) — saves two JSONB
                 * field lookups per property access. */
                if (ctx != NULL &&
                    (ctx->deleted.node_count > 0 || ctx->deleted.edge_count > 0))
                {
                    int64 eid;
                    if (cypher_jsonb_get_field_int64(base, PDB_KEY_SYS_ID, &eid))
                    {
                        /* _type presence indicates edge.  Use cheap
                         * findJsonbValue probe without wrapping. */
                        bool is_edge;
                        {
                            JsonbValue key;
                            JsonbValue *res;
                            key.type = jbvString;
                            key.val.string.val = PDB_KEY_SYS_TYPE;
                            key.val.string.len = 5;
                            res = findJsonbValueFromContainer(
                                &jb->root, JB_FOBJECT, &key);
                            is_edge = (res != NULL);
                        }
                        bool deleted = is_edge
                            ? cypher_deleted_set_contains_edge(&ctx->deleted, eid)
                            : cypher_deleted_set_contains_node(&ctx->deleted, eid);
                        if (deleted)
                            ereport(ERROR,
                                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                                     errmsg("EntityNotFound: DeletedEntityAccess — "
                                            "%s was deleted in this query; "
                                            "cannot access property '%s'",
                                            is_edge ? "relationship" : "node",
                                            pa->prop_name),
                                     PDB_ERRDETAIL("PDB.EntityNotFound.DeletedEntityAccess")));
                    }
                }

                {
                    Datum field = cypher_jsonb_get_field(base, pa->prop_name);

                    /* Durations: computed accessors override any
                     * literally-stored field (because `dur.seconds`
                     * means "total time-portion seconds", not the raw
                     * seconds component which is what the field
                     * literally stores). */
                    if (cypher_temporal_is_duration(base))
                    {
                        Datum computed =
                            cypher_temporal_computed_accessor(
                                base, pa->prop_name);
                        if (DatumGetPointer(computed) != NULL)
                            return computed;
                    }

                    if (DatumGetPointer(field) == NULL)
                    {
                        /* Per openCypher spec, n.id is a regular property
                         * lookup — `id(n)` is the function that returns
                         * the row identifier.  No fallback to _id here. */

                        /* Check for computed temporal accessors */
                        Datum computed = cypher_temporal_computed_accessor(
                            base, pa->prop_name);
                        if (DatumGetPointer(computed) == NULL)
                            computed = cypher_point_computed_accessor(base, pa->prop_name);
                        if (DatumGetPointer(computed) != NULL)
                            return computed;
                        return cypher_make_jsonb_null();
                    }
                    return field;
                }
            }
        }

        /* Literals */
        case CYP_AST_LITERAL_INT:
        {
            CypherAstLiteralInt *lit = (CypherAstLiteralInt *) expr;
            /* Hot path: pre-built JSONB cached on the AST.  Built lazily
             * in the AST node's own MemoryContext so the cached Datum
             * lives exactly as long as the AST does (and is freed
             * automatically when the plan-cache entry is evicted). */
            if (lit->jsonb_built)
                return lit->cached_jsonb;
            {
                MemoryContext ast_ctx = GetMemoryChunkContext(lit);
                MemoryContext old = MemoryContextSwitchTo(ast_ctx);
                lit->cached_jsonb = cypher_make_jsonb_int(lit->value);
                lit->jsonb_built = true;
                MemoryContextSwitchTo(old);
                return lit->cached_jsonb;
            }
        }

        case CYP_AST_LITERAL_FLOAT:
        {
            CypherAstLiteralFloat *lit = (CypherAstLiteralFloat *) expr;
            if (lit->jsonb_built)
                return lit->cached_jsonb;
            {
                MemoryContext ast_ctx = GetMemoryChunkContext(lit);
                MemoryContext old = MemoryContextSwitchTo(ast_ctx);
                lit->cached_jsonb = cypher_make_jsonb_float(lit->value);
                lit->jsonb_built = true;
                MemoryContextSwitchTo(old);
                return lit->cached_jsonb;
            }
        }

        case CYP_AST_LITERAL_STRING:
        {
            CypherAstLiteralString *lit = (CypherAstLiteralString *) expr;
            if (lit->jsonb_built)
                return lit->cached_jsonb;
            {
                MemoryContext ast_ctx = GetMemoryChunkContext(lit);
                MemoryContext old = MemoryContextSwitchTo(ast_ctx);
                lit->cached_jsonb = cypher_make_jsonb_string(lit->value);
                lit->jsonb_built = true;
                MemoryContextSwitchTo(old);
                return lit->cached_jsonb;
            }
        }

        case CYP_AST_LITERAL_BOOL:
        {
            CypherAstLiteralBool *lit = (CypherAstLiteralBool *) expr;
            if (lit->jsonb_built)
                return lit->cached_jsonb;
            {
                MemoryContext ast_ctx = GetMemoryChunkContext(lit);
                MemoryContext old = MemoryContextSwitchTo(ast_ctx);
                lit->cached_jsonb = cypher_make_jsonb_bool(lit->value);
                lit->jsonb_built = true;
                MemoryContextSwitchTo(old);
                return lit->cached_jsonb;
            }
        }

        case CYP_AST_LITERAL_NULL:
            return cypher_make_jsonb_null();

        case CYP_AST_LITERAL_LIST:
        {
            CypherAstLiteralList *list = (CypherAstLiteralList *) expr;
            Datum *elements;
            int i;
            Datum result;

            elements = palloc(list->elements.count * sizeof(Datum));
            for (i = 0; i < list->elements.count; i++)
                elements[i] = cypher_eval_expr(list->elements.items[i],
                                                row, ctx);

            result = make_jsonb_list(elements, list->elements.count);
            pfree(elements);
            return result;
        }

        case CYP_AST_LITERAL_MAP:
        {
            CypherAstLiteralMap *map = (CypherAstLiteralMap *) expr;
            int i;
            bool has_spread = false;

            /* Check if any entry uses spread syntax */
            for (i = 0; i < map->entries.count; i++)
            {
                CypherAstMapEntry *entry =
                    (CypherAstMapEntry *) map->entries.items[i];
                if (entry->is_spread)
                {
                    has_spread = true;
                    break;
                }
            }

            if (!has_spread)
            {
                /* No spread: the entries pushed in order.  An entry that
                 * reads a field of a variable's map (`r.id`) pushes the
                 * field's value as it sits in the map, when the property
                 * access would return that same value: the base a map,
                 * not a duration (whose accessors override its fields),
                 * the field present, no entity deleted in the statement.
                 * Anything else is evaluated as any expression is. */
                JsonbParseState *state = NULL;
                JsonbValue  kv;
                Datum       dur_base = (Datum) 0;
                bool        dur = false;
                bool        no_deleted = ctx == NULL ||
                    (ctx->deleted.node_count == 0 && ctx->deleted.edge_count == 0);

                pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);
                for (i = 0; i < map->entries.count; i++)
                {
                    CypherAstMapEntry *entry =
                        (CypherAstMapEntry *) map->entries.items[i];
                    JsonbValue *fv = NULL;
                    Datum       v;

                    kv.type = jbvString;
                    kv.val.string.val = entry->key;
                    kv.val.string.len = strlen(entry->key);
                    pushJsonbValue(&state, WJB_KEY, &kv);

                    if (no_deleted && entry->value != NULL &&
                        entry->value->tag == CYP_AST_PROP_ACCESS &&
                        ((CypherAstPropAccess *) entry->value)->expr != NULL &&
                        ((CypherAstPropAccess *) entry->value)->expr->tag == CYP_AST_IDENT)
                    {
                        CypherAstPropAccess *pa = (CypherAstPropAccess *) entry->value;
                        Datum       base = cypher_eval_expr(pa->expr, row, ctx);

                        if (DatumGetPointer(base) != NULL &&
                            JsonContainerIsObject(&DatumGetJsonbP(base)->root))
                        {
                            JsonbValue  fk;

                            if (base != dur_base)
                            {
                                dur = cypher_temporal_is_duration(base);
                                dur_base = base;
                            }
                            fk.type = jbvString;
                            fk.val.string.val = pa->prop_name;
                            fk.val.string.len = strlen(pa->prop_name);
                            if (!dur)
                                fv = findJsonbValueFromContainer(&DatumGetJsonbP(base)->root,
                                                                 JB_FOBJECT, &fk);
                        }
                    }
                    if (fv != NULL)
                    {
                        pushJsonbValue(&state, WJB_VALUE, fv);
                        continue;
                    }
                    v = cypher_eval_expr(entry->value, row, ctx);
                    make_jsonb_map_push_value(&state, v);
                }
                return JsonbPGetDatum(JsonbValueToJsonb(
                    pushJsonbValue(&state, WJB_END_OBJECT, NULL)));
            }
            else
            {
                /* Spread path: build JSONB incrementally, merging spread sources */
                JsonbParseState *state = NULL;
                JsonbValue *result_jbv;
                JsonbValue  kv;

                pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);

                for (i = 0; i < map->entries.count; i++)
                {
                    CypherAstMapEntry *entry =
                        (CypherAstMapEntry *) map->entries.items[i];

                    if (entry->is_spread)
                    {
                        /* Spread: iterate source object's key-value pairs */
                        Datum spread_val = cypher_eval_expr(entry->value, row, ctx);
                        if (DatumGetPointer(spread_val) != NULL)
                        {
                            Jsonb *spread_jb = DatumGetJsonbP(spread_val);
                            if (!JsonContainerIsScalar(&spread_jb->root) &&
                                !JsonContainerIsArray(&spread_jb->root))
                            {
                                JsonbIterator *it = JsonbIteratorInit(&spread_jb->root);
                                JsonbIteratorToken tok;
                                JsonbValue  v;

                                /* Skip WJB_BEGIN_OBJECT */
                                tok = JsonbIteratorNext(&it, &v, true);
                                (void) tok;

                                /* Iterate top-level key-value pairs.
                                 * With skipNested=true, nested objects/arrays
                                 * are returned as jbvBinary in WJB_VALUE. */
                                while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_END_OBJECT)
                                {
                                    if (tok == WJB_KEY)
                                        pushJsonbValue(&state, WJB_KEY, &v);
                                    else if (tok == WJB_VALUE)
                                        pushJsonbValue(&state, WJB_VALUE, &v);
                                }
                            }
                            /* If spread source is not an object, silently skip */
                        }
                    }
                    else
                    {
                        /* Normal entry: key: value */
                        Datum val = cypher_eval_expr(entry->value, row, ctx);

                        kv.type = jbvString;
                        kv.val.string.val = entry->key;
                        kv.val.string.len = strlen(entry->key);
                        pushJsonbValue(&state, WJB_KEY, &kv);

                        if (DatumGetPointer(val) == NULL)
                        {
                            kv.type = jbvNull;
                            pushJsonbValue(&state, WJB_VALUE, &kv);
                        }
                        else
                        {
                            Jsonb *val_jb = DatumGetJsonbP(val);
                            if (JsonContainerIsScalar(&val_jb->root))
                            {
                                JsonbValue scalar;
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
                }

                result_jbv = pushJsonbValue(&state, WJB_END_OBJECT, NULL);
                return JsonbPGetDatum(JsonbValueToJsonb(result_jbv));
            }
        }

        /* Binary operation */
        case CYP_AST_BINARY_OP:
        {
            CypherAstBinaryOp *binop = (CypherAstBinaryOp *) expr;
            Datum left, right;

            /* Short-circuit evaluation for AND/OR.  Type-check the left
             * operand before short-circuiting — otherwise `0 AND x`
             * would silently coerce to false when spec says raise. */
            if (binop->op == CYP_OP_AND)
            {
                left = cypher_eval_expr(binop->left, row, ctx);
                cypher_require_boolean_operand(left, "AND");
                bool left_null = (DatumGetPointer(left) == NULL) ||
                                 cypher_jsonb_is_null_value(left);
                if (!left_null && !cypher_jsonb_to_bool(left))
                {
                    /* Even on short-circuit, the right operand's type
                     * must be valid per spec (Cypher requires both
                     * sides to type-check before evaluation). */
                    right = cypher_eval_expr(binop->right, row, ctx);
                    cypher_require_boolean_operand(right, "AND");
                    return cypher_make_jsonb_bool(false);
                }
                right = cypher_eval_expr(binop->right, row, ctx);
                return eval_binop(CYP_OP_AND, left, right);
            }
            if (binop->op == CYP_OP_OR)
            {
                left = cypher_eval_expr(binop->left, row, ctx);
                cypher_require_boolean_operand(left, "OR");
                bool left_null = (DatumGetPointer(left) == NULL) ||
                                 cypher_jsonb_is_null_value(left);
                if (!left_null && cypher_jsonb_to_bool(left))
                {
                    right = cypher_eval_expr(binop->right, row, ctx);
                    cypher_require_boolean_operand(right, "OR");
                    return cypher_make_jsonb_bool(true);
                }
                right = cypher_eval_expr(binop->right, row, ctx);
                return eval_binop(CYP_OP_OR, left, right);
            }

            /* Memoize a row-invariant operand (e.g. the RHS of
             * `n.t > datetime() - duration('P30D')`) once per filter scan
             * instead of re-evaluating it for every row. */
            left = cypher_eval_binop_operand(binop, 0, row, ctx);
            right = cypher_eval_binop_operand(binop, 1, row, ctx);

            /* Cypher integer arithmetic: INT op INT -> INT.  Detect
             * by both AST shape AND runtime value — variables/property
             * accesses are statically "unknown" but at runtime carry an
             * integer numeric, and INT op INT should stay INT
             * (UNWIND [10, 20] AS x ... x * 2 should give 20, not
             * 20.0).  The runtime check inspects the JSONB numeric's
             * fractional part: if both sides are zero-fraction, treat
             * as int.  Otherwise every arithmetic result would be a
             * float, rendered with a `.0` suffix. */
            if (binop->op == CYP_OP_ADD ||
                binop->op == CYP_OP_SUB ||
                binop->op == CYP_OP_MUL ||
                binop->op == CYP_OP_DIV ||
                binop->op == CYP_OP_MOD)
            {
                /* Both integers (written without fraction digits: a FLOAT
                 * 3.0 keeps its scale) in int64, and neither operand a
                 * float by its form (a float literal, a ^ result, a
                 * float-returning function): exact integer arithmetic,
                 * the values read from the numerics themselves. */
                int64       lv,
                            rv;

                if (cypher_jsonb_exact_int64(left, &lv) &&
                    cypher_jsonb_exact_int64(right, &rv) &&
                    !ast_is_float_typed(binop->left) &&
                    !ast_is_float_typed(binop->right))
                    return eval_int_arith(binop->op, lv, rv);
            }

            in_list_in_per_row_body = ctx->foreach_feed_rs != NULL;
            return eval_binop(binop->op, left, right);
        }

        /* Unary operation */
        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *uop = (CypherAstUnaryOp *) expr;
            Datum operand = cypher_eval_expr(uop->operand, row, ctx);
            if (uop->op == CYP_UNARY_IS_TYPE || uop->op == CYP_UNARY_IS_NOT_TYPE)
                return eval_is_type(operand, uop->type_name,
                                    uop->op == CYP_UNARY_IS_NOT_TYPE);
            return eval_unaryop(uop->op, operand);
        }

        /* Function call */
        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) expr;
            Datum *args;
            bool *arg_nulls;
            int i;
            Datum result;

            /* Short-circuit: return pre-computed aggregate result */
            if (ctx->agg_override_node == expr)
                return ctx->agg_override_result;
            /* Multi-aggregate CASE override: check array of overrides */
            if (ctx->agg_override_count > 0)
            {
                int oi;
                for (oi = 0; oi < ctx->agg_override_count; oi++)
                {
                    if (ctx->agg_override_nodes[oi] == expr)
                        return ctx->agg_override_results[oi];
                }
            }

            /* range() only accepts integer arguments per Cypher spec.
             * A float literal (even one with an integral value like
             * 0.0 or -0.0) is rejected at compile/eval time as
             * ArgumentError InvalidArgumentType.  Catch the AST tag
             * here, including the parser's UnaryOp(NEG, FloatLit) form
             * for negative literals like -0.0. */
            if (fc->func_name != NULL &&
                pg_strcasecmp(fc->func_name, "range") == 0)
            {
                for (i = 0; i < fc->args.count; i++)
                {
                    CypherAstNode *a = fc->args.items[i];
                    bool is_float_lit = false;
                    if (a == NULL)
                        continue;
                    if (a->tag == CYP_AST_LITERAL_FLOAT)
                        is_float_lit = true;
                    else if (a->tag == CYP_AST_UNARY_OP)
                    {
                        CypherAstUnaryOp *uo = (CypherAstUnaryOp *) a;
                        if (uo->operand != NULL &&
                            uo->operand->tag == CYP_AST_LITERAL_FLOAT)
                            is_float_lit = true;
                    }
                    if (is_float_lit)
                    {
                        ereport(ERROR,
                                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                                 errmsg("ArgumentError: range() requires "
                                        "integer arguments, got float "
                                        "literal"),
                                 PDB_ERRDETAIL("PDB.Argument.InvalidType")));
                    }
                }
            }

            args = palloc(Max(fc->args.count, 1) * sizeof(Datum));
            arg_nulls = palloc0(Max(fc->args.count, 1) * sizeof(bool));

            for (i = 0; i < fc->args.count; i++)
            {
                args[i] = cypher_eval_expr(fc->args.items[i], row, ctx);
                arg_nulls[i] = (DatumGetPointer(args[i]) == NULL) ||
                               cypher_jsonb_is_null_value(args[i]);
            }

            {
                /* Make exec ctx available to function bodies for runtime
                 * tombstone checks, etc.  Save/restore handles nested
                 * cypher_eval_expr calls (subqueries, FOREACH). */
                CypherExecContext *saved_func_ctx =
                    cypher_get_current_func_context();

                /* A function the name walk reaches by a plain call is
                 * kept on the node, and called directly. */
                if (!fc->direct_resolved)
                {
                    fc->direct_fn = (void *) cypher_func_direct(fc->func_name);
                    fc->direct_resolved = true;
                }
                cypher_set_current_func_context(ctx);
                if (fc->direct_fn != NULL)
                {
                    func_direct_calls++;
                    result = ((CypherFuncImpl) fc->direct_fn) (args, arg_nulls,
                                                               fc->args.count);
                    if (plexaridb_jsonb_direct_verify)
                    {
                        Datum   walked = cypher_call_func(fc->func_name, args, arg_nulls,
                                                          fc->args.count, fc->distinct);

                        if ((DatumGetPointer(result) == NULL) != (DatumGetPointer(walked) == NULL) ||
                            (DatumGetPointer(result) != NULL &&
                             (VARSIZE_ANY(DatumGetPointer(result)) != VARSIZE_ANY(DatumGetPointer(walked)) ||
                              memcmp(DatumGetPointer(result), DatumGetPointer(walked),
                                     VARSIZE_ANY(DatumGetPointer(result))) != 0)))
                            ereport(ERROR,
                                    (errcode(ERRCODE_INTERNAL_ERROR),
                                     errmsg("direct call of %s differs from the name walk's",
                                            fc->func_name)));
                    }
                }
                else
                    result = cypher_call_func(fc->func_name, args, arg_nulls,
                                              fc->args.count, fc->distinct);
                cypher_set_current_func_context(saved_func_ctx);
            }

            pfree(args);
            pfree(arg_nulls);
            return result;
        }

        /* CASE expression */
        case CYP_AST_CASE:
        {
            CypherAstCase *cas = (CypherAstCase *) expr;
            int i;

            if (cas->test_expr)
            {
                /* Simple CASE: CASE test WHEN val THEN result */
                Datum test_val = cypher_eval_expr(cas->test_expr, row, ctx);

                for (i = 0; i < cas->whens.count; i++)
                {
                    CypherAstCaseWhen *cw =
                        (CypherAstCaseWhen *) cas->whens.items[i];
                    Datum when_val = cypher_eval_expr(cw->when_expr, row, ctx);
                    Datum eq = eval_binop(CYP_OP_EQ, test_val, when_val);

                    if (cypher_jsonb_to_bool(eq))
                        return cypher_eval_expr(cw->then_expr, row, ctx);
                }
            }
            else
            {
                /* Searched CASE: CASE WHEN cond THEN result */
                for (i = 0; i < cas->whens.count; i++)
                {
                    CypherAstCaseWhen *cw =
                        (CypherAstCaseWhen *) cas->whens.items[i];
                    Datum cond = cypher_eval_expr(cw->when_expr, row, ctx);

                    if (cypher_predicate_bool(cond))
                        return cypher_eval_expr(cw->then_expr, row, ctx);
                }
            }

            /* ELSE branch or NULL */
            if (cas->else_expr)
                return cypher_eval_expr(cas->else_expr, row, ctx);

            return cypher_make_jsonb_null();
        }

        /* Parameter reference: $name */
        case CYP_AST_PARAM:
        {
            CypherAstParam *param = (CypherAstParam *) expr;

            if (ctx->params_null || DatumGetPointer(ctx->params) == NULL)
                ereport(ERROR,
                        (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                         errmsg("cypher: parameter $%s referenced but no params provided",
                                param->name)));

            {
                Datum field = cypher_jsonb_get_field(ctx->params, param->name);
                if (DatumGetPointer(field) == NULL)
                    ereport(ERROR,
                            (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                             errmsg("cypher: parameter $%s not found in params",
                                    param->name)));
                return field;
            }
        }

        /* Subscript: expr[index] */
        case CYP_AST_SUBSCRIPT:
        {
            CypherAstSubscript *sub = (CypherAstSubscript *) expr;
            Datum base = cypher_eval_expr(sub->expr, row, ctx);
            Datum idx = cypher_eval_expr(sub->index, row, ctx);
            Jsonb *jb;
            int index_val;

            if (DatumGetPointer(base) == NULL ||
                cypher_jsonb_is_null_value(base))
                return cypher_make_jsonb_null();

            jb = DatumGetJsonbP(base);

            /* String-keyed subscript on a map: m["key"] is equivalent to
             * m.key.  Distinct from list-positional subscript, which
             * requires an integer index.  Non-string index on a map is
             * a runtime TypeError MapElementAccessByNonString per
             * Cypher spec (Map2 [6][7]). */
            if (JsonContainerIsObject(&jb->root))
            {
                Jsonb *idx_jb;
                JsonbValue idx_scalar;
                char *key;
                Datum field;

                if (DatumGetPointer(idx) == NULL ||
                    cypher_jsonb_is_null_value(idx))
                    return cypher_make_jsonb_null();

                idx_jb = DatumGetJsonbP(idx);
                if (!JsonContainerIsScalar(&idx_jb->root))
                    ereport(ERROR,
                            (errcode(ERRCODE_DATATYPE_MISMATCH),
                             errmsg("TypeError: MapElementAccessByNonString — "
                                    "map index must be a STRING, got %s",
                                    cypher_jsonb_type_name(idx)),
                             PDB_ERRDETAIL("PDB.TypeError.MapElementAccessByNonString")));

                JsonbExtractScalar(&idx_jb->root, &idx_scalar);
                if (idx_scalar.type != jbvString)
                    ereport(ERROR,
                            (errcode(ERRCODE_DATATYPE_MISMATCH),
                             errmsg("TypeError: MapElementAccessByNonString — "
                                    "map index must be a STRING, got %s",
                                    cypher_jsonb_type_name(idx)),
                             PDB_ERRDETAIL("PDB.TypeError.MapElementAccessByNonString")));

                key = pnstrdup(idx_scalar.val.string.val,
                               idx_scalar.val.string.len);
                field = cypher_jsonb_get_field(base, key);
                pfree(key);
                if (DatumGetPointer(field) == NULL)
                    return cypher_make_jsonb_null();
                return field;
            }

            /* PG JSONB stores scalars as a special pseudo-array; the
             * JsonContainerIsArray test includes those, so scalars
             * must be excluded explicitly. */
            if (!JsonContainerIsArray(&jb->root) ||
                JsonContainerIsScalar(&jb->root))
            {
                /* Subscripting a non-list / non-map value is a runtime
                 * TypeError per Cypher spec (InvalidArgumentType). */
                ereport(ERROR,
                        (errcode(ERRCODE_DATATYPE_MISMATCH),
                         errmsg("TypeError: InvalidArgumentType — "
                                "subscript operator requires a LIST "
                                "or MAP, got %s",
                                cypher_jsonb_type_name(base)),
                         PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentType")));
            }

            /* Index into a list must be an integer.  Null index returns
             * null (Cypher null propagation).  Non-integer (string,
             * boolean, float, list, map) is a TypeError. */
            if (DatumGetPointer(idx) == NULL ||
                cypher_jsonb_is_null_value(idx))
                return cypher_make_jsonb_null();
            {
                Jsonb *idx_jb = DatumGetJsonbP(idx);
                JsonbValue idx_scalar;
                bool is_int = false;
                if (JsonContainerIsScalar(&idx_jb->root))
                {
                    JsonbExtractScalar(&idx_jb->root, &idx_scalar);
                    if (idx_scalar.type == jbvNumeric)
                    {
                        int64 iv;

                        /* an integer, or a whole float in int64's range */
                        is_int = cypher_jsonb_exact_int64(idx, &iv);
                        if (!is_int)
                        {
                            double d = cypher_jsonb_to_float8(idx);

                            is_int = isfinite(d) && d == trunc(d) &&
                                d >= -9223372036854775808.0 && d < 9223372036854775808.0;
                        }
                    }
                }
                if (!is_int)
                {
                    ereport(ERROR,
                            (errcode(ERRCODE_DATATYPE_MISMATCH),
                             errmsg("TypeError: InvalidArgumentType — "
                                    "list index must be an integer, "
                                    "got %s",
                                    cypher_jsonb_type_name(idx)),
                             PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentType")));
                }
            }

            index_val = (int) cypher_jsonb_to_float8(idx);

            /*
             * openCypher uses 0-based indexing with negative wrap-around:
             * [0] = first, [-1] = last, [-2] = second-to-last, etc.
             * Out-of-bounds indices return null.
             *
             * Use getIthJsonbValueFromContainer for positional access —
             * findJsonbValueFromContainer(JB_FARRAY) does value matching,
             * not positional lookup.
             */
            {
                int len = JsonContainerSize(&jb->root);
                JsonbValue *result;

                if (index_val < 0)
                    index_val = len + index_val;

                if (index_val < 0 || index_val >= len)
                    return cypher_make_jsonb_null();

                result = getIthJsonbValueFromContainer(&jb->root, index_val);
                if (result == NULL)
                    return cypher_make_jsonb_null();
                return JsonbPGetDatum(JsonbValueToJsonb(result));
            }
        }

        /* Slice: list[start..end], list[..end], list[start..]
         * Half-open like Python: includes start, excludes end.
         * NULL start = 0, NULL end = length.  Negative indexes count
         * from the back. */
        case CYP_AST_SLICE:
        {
            CypherAstSlice *sl = (CypherAstSlice *) expr;
            Datum base = cypher_eval_expr(sl->expr, row, ctx);
            Jsonb *jb;
            int len, s, e;
            Datum *elems;
            int count = 0;
            Datum result;
            int i;

            if (DatumGetPointer(base) == NULL ||
                cypher_jsonb_is_null_value(base))
                return cypher_make_jsonb_null();

            jb = DatumGetJsonbP(base);

            /* String slicing: "hello"[1..3] -> "el".  Cypher codepoint-
             * indexed half-open range matching list slicing semantics. */
            if (JsonContainerIsScalar(&jb->root))
            {
                JsonbValue scalar;
                int total_cp, cp_s, cp_e, byte_s, byte_e;
                char *str;

                JsonbExtractScalar(&jb->root, &scalar);
                if (scalar.type != jbvString)
                    return cypher_make_jsonb_null();

                str = pnstrdup(scalar.val.string.val, scalar.val.string.len);
                total_cp = pg_mbstrlen(str);

                if (sl->start)
                {
                    Datum sv = cypher_eval_expr(sl->start, row, ctx);
                    if (DatumGetPointer(sv) == NULL ||
                        cypher_jsonb_is_null_value(sv))
                    {
                        pfree(str);
                        return cypher_make_jsonb_null();
                    }
                    cp_s = (int) cypher_jsonb_to_float8(sv);
                    if (cp_s < 0) cp_s += total_cp;
                    if (cp_s < 0) cp_s = 0;
                    if (cp_s > total_cp) cp_s = total_cp;
                }
                else
                    cp_s = 0;

                if (sl->end)
                {
                    Datum ev = cypher_eval_expr(sl->end, row, ctx);
                    if (DatumGetPointer(ev) == NULL ||
                        cypher_jsonb_is_null_value(ev))
                    {
                        pfree(str);
                        return cypher_make_jsonb_null();
                    }
                    cp_e = (int) cypher_jsonb_to_float8(ev);
                    if (cp_e < 0) cp_e += total_cp;
                    if (cp_e < 0) cp_e = 0;
                    if (cp_e > total_cp) cp_e = total_cp;
                }
                else
                    cp_e = total_cp;

                if (cp_s >= cp_e)
                {
                    pfree(str);
                    return cypher_make_jsonb_string("");
                }

                byte_s = (cp_s > 0)
                    ? pg_mbcharcliplen(str, scalar.val.string.len, cp_s)
                    : 0;
                byte_e = (cp_e >= total_cp)
                    ? scalar.val.string.len
                    : pg_mbcharcliplen(str, scalar.val.string.len, cp_e);
                {
                    char *slice = pnstrdup(str + byte_s, byte_e - byte_s);
                    Datum out = cypher_make_jsonb_string(slice);
                    pfree(slice); pfree(str);
                    return out;
                }
            }

            if (!JsonContainerIsArray(&jb->root))
                return cypher_make_jsonb_null();

            len = JsonContainerSize(&jb->root);

            if (sl->start)
            {
                Datum sv = cypher_eval_expr(sl->start, row, ctx);
                if (DatumGetPointer(sv) == NULL ||
                    cypher_jsonb_is_null_value(sv))
                    return cypher_make_jsonb_null();
                s = (int) cypher_jsonb_to_float8(sv);
                if (s < 0) s += len;
                if (s < 0) s = 0;
                if (s > len) s = len;
            }
            else
                s = 0;

            if (sl->end)
            {
                Datum ev = cypher_eval_expr(sl->end, row, ctx);
                if (DatumGetPointer(ev) == NULL ||
                    cypher_jsonb_is_null_value(ev))
                    return cypher_make_jsonb_null();
                e = (int) cypher_jsonb_to_float8(ev);
                if (e < 0) e += len;
                if (e < 0) e = 0;
                if (e > len) e = len;
            }
            else
                e = len;

            if (s >= e)
                return make_jsonb_list(NULL, 0);

            elems = palloc((e - s) * sizeof(Datum));
            for (i = s; i < e; i++)
            {
                JsonbValue *v = getIthJsonbValueFromContainer(&jb->root, i);
                if (v != NULL)
                    elems[count++] = JsonbPGetDatum(JsonbValueToJsonb(v));
            }
            result = make_jsonb_list(elems, count);
            pfree(elems);
            return result;
        }

        /* List comprehension: [var IN list WHERE pred | map_expr] */
        case CYP_AST_LIST_COMP:
        {
            CypherAstListComp *lc = (CypherAstListComp *) expr;
            Datum list_val = cypher_eval_expr(lc->list_expr, row, ctx);
            Jsonb *jb;
            JsonbIterator *it;
            JsonbValue v;
            JsonbIteratorToken r;
            int comp_slot;
            Datum saved_val = (Datum) 0;
            bool saved_null = true;
            int capacity = 16;
            int count = 0;
            Datum *results;
            Datum list_result;

            if (DatumGetPointer(list_val) == NULL ||
                cypher_jsonb_is_null_value(list_val))
                return make_jsonb_list(NULL, 0);

            jb = DatumGetJsonbP(list_val);
            if (JsonContainerIsScalar(&jb->root) ||
                !JsonContainerIsArray(&jb->root))
                return make_jsonb_list(NULL, 0);

            /* Find or allocate slot for comprehension variable */
            comp_slot = cypher_var_table_lookup(ctx->vars, lc->variable);
            if (comp_slot < 0)
                return make_jsonb_list(NULL, 0);

            /* Save current value in case of nesting */
            if (comp_slot < row->slot_count)
            {
                saved_val = row->values[comp_slot];
                saved_null = row->nulls[comp_slot];
            }

            results = palloc(capacity * sizeof(Datum));

            it = JsonbIteratorInit(&jb->root);
            r = JsonbIteratorNext(&it, &v, true);   /* WJB_BEGIN_ARRAY */

            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_END_ARRAY)
            {
                Datum elem;
                bool passes;

                if (r != WJB_ELEM)
                    continue;

                elem = JsonbPGetDatum(JsonbValueToJsonb(&v));

                /* Bind variable */
                row->values[comp_slot] = elem;
                row->nulls[comp_slot] = false;

                /* WHERE filter */
                if (lc->where_expr)
                {
                    passes = cypher_eval_expr_bool(lc->where_expr, row, ctx);
                    if (!passes)
                        continue;
                }

                /* Guard against list comprehension memory explosion */
                if (plexaridb_cypher_max_list_size > 0 &&
                    count >= plexaridb_cypher_max_list_size)
                {
                    pfree(results);
                    row->values[comp_slot] = saved_val;
                    row->nulls[comp_slot] = saved_null;
                    ereport(ERROR,
                            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                             errmsg("list comprehension exceeded maximum size (%d)",
                                    plexaridb_cypher_max_list_size),
                             errhint("Add a WHERE filter or increase "
                                     "plexaridb.cypher_max_list_size.")));
                }

                /* Map expression or pass-through */
                if (count >= capacity)
                {
                    if (capacity > INT_MAX / 2)
                        ereport(ERROR,
                                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                 errmsg("list comprehension produced too many elements")));
                    capacity *= 2;
                    results = repalloc(results, capacity * sizeof(Datum));
                }
                if (lc->map_expr)
                    results[count++] = cypher_eval_expr(lc->map_expr, row, ctx);
                else
                    results[count++] = elem;
            }

            /* Restore saved value */
            row->values[comp_slot] = saved_val;
            row->nulls[comp_slot] = saved_null;

            list_result = make_jsonb_list(results, count);
            pfree(results);
            return list_result;
        }

        /* Pattern comprehension: [(n)-[:TYPE]->(m) WHERE pred | expr] */
        case CYP_AST_PATTERN_COMP:
        {
            CypherAstPatternComp *pc = (CypherAstPatternComp *) expr;
            CypherAstPatternPath *path;
            CypherAstNodePattern *start_np, *end_np;
            CypherAstRelPattern *rel_np;
            int start_slot, end_slot, rel_slot;
            Datum saved_end = (Datum) 0, saved_rel = (Datum) 0;
            bool saved_end_null = true, saved_rel_null = true;
            int64 start_id;
            Datum start_val, id_datum;
            StringInfoData sql;
            int ret, j;
            int capacity = 16, count = 0;
            Datum *results;
            bool anchor_flipped = false;
            bool end_bound = false;
            int64 bound_end_id = 0;
            bool memo_ok = false;
            bool unanchored = false;    /* neither end bound: a free match */
            int  saved_start_slot = -1;
            Datum saved_start = (Datum) 0;
            bool saved_start_null = true;

            /* A variable-length pattern: its MATCH query, which the planner
             * walks with the driver a MATCH uses (bounds, the zero-length
             * row, trails, maps); nothing below walks one. */
            if (pc->inner_query != NULL)
                return subq_collect_eval(pc->inner_query, pc->scope_names,
                                         pc->scope_name_count, pc->scope_recorded,
                                         row, ctx, "pattern comprehension");

            if (pc->pattern == NULL ||
                pc->pattern->tag != CYP_AST_PATTERN_PATH)
                return make_jsonb_list(NULL, 0);

            /* an outer node or relationship it names, null here: no match */
            if (pattern_binds_null(pc->pattern, pc->scope_names,
                                   pc->scope_name_count, pc->scope_recorded,
                                   row, ctx))
                return make_jsonb_list(NULL, 0);

            path = (CypherAstPatternPath *) pc->pattern;

            /* A pattern the evaluation below cannot walk -- variable-length,
             * or two or more relationships one edge could serve -- never
             * reaches it: the parser gave it a MATCH query (inner_query,
             * answered above). */
            if (cypher_pattern_needs_match(pc->pattern))
                ereport(ERROR,
                        (errcode(ERRCODE_INTERNAL_ERROR),
                         errmsg("a pattern comprehension that needs a MATCH reached the one-hop evaluator")));

            /* Single-node pattern: [(m:Label) WHERE pred | expr]
             * Scan all nodes matching the label, apply WHERE, collect results */
            if (path->elements.count == 1 &&
                path->elements.items[0]->tag == CYP_AST_NODE_PATTERN)
            {
                CypherAstNodePattern *np =
                    (CypherAstNodePattern *) path->elements.items[0];
                int node_slot;
                Datum saved_node = (Datum) 0;
                bool saved_node_null = true;
                StringInfoData nsql;

                /* Resolve slot for the pattern variable */
                node_slot = np->variable
                    ? cypher_var_table_lookup(ctx->vars, np->variable)
                    : -1;

                /* Save current value for nesting safety */
                if (node_slot >= 0 && node_slot < row->slot_count)
                {
                    saved_node = row->values[node_slot];
                    saved_node_null = row->nulls[node_slot];
                }

                /* Build node scan query */
                initStringInfo(&nsql);
                appendStringInfoString(&nsql,
                    "SELECT n.node_id, array_to_string(n.node_labels, ','), n.properties "
                    "FROM pdb_nodes n WHERE true");
                cypher_scope_clause(&nsql, "n", PDB_SCOPE_NODE, ctx);
                append_node_pattern_labels_sql(&nsql, "n", np);
                /* Its inline map, read on this row: a value from an outer
                 * variable takes the row's value. */
                append_inline_props_sql_row(&nsql, "n", np->properties, row, ctx);

                /* Limit SPI scan to prevent full-table memory explosion */
                {
                    long spi_limit = 0;  /* 0 = no limit */
                    if (plexaridb_cypher_max_list_size > 0)
                        spi_limit = (long) plexaridb_cypher_max_list_size + 1;
                    ret = SPI_execute(nsql.data, true, spi_limit);
                }
                pfree(nsql.data);

                if (ret != SPI_OK_SELECT)
                    return make_jsonb_list(NULL, 0);

                if (plexaridb_cypher_max_list_size > 0 &&
                    (int) SPI_processed > plexaridb_cypher_max_list_size)
                {
                    ereport(ERROR,
                            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                             errmsg("pattern comprehension scan returned too many rows (%u), "
                                    "exceeding limit of %d",
                                    (unsigned int) SPI_processed,
                                    plexaridb_cypher_max_list_size),
                             errhint("Add a WHERE filter or increase "
                                     "plexaridb.cypher_max_list_size.")));
                }

                results = palloc(capacity * sizeof(Datum));

                {
                /* Rows read through locals: the WHERE and map expressions
                 * evaluated per row can run statements of their own (a nested
                 * comprehension, a subquery), replacing SPI_tuptable and
                 * SPI_processed. */
                SPITupleTable *pc_tt = SPI_tuptable;
                int pc_nrows = (int) SPI_processed;

                for (j = 0; j < pc_nrows; j++)
                {
                    bool isnull;
                    int64 nid;
                    char *ntype;
                    Datum nprops;
                    bool nprops_null;
                    Datum node_jb;

                    nid = DatumGetInt64(SPI_getbinval(
                        pc_tt->vals[j], pc_tt->tupdesc,
                        1, &isnull));
                    ntype = SPI_getvalue(
                        pc_tt->vals[j], pc_tt->tupdesc, 2);
                    nprops = SPI_getbinval(
                        pc_tt->vals[j], pc_tt->tupdesc,
                        3, &nprops_null);

                    node_jb = cypher_build_node_jsonb(nid,
                        ntype ? ntype : "", nprops, nprops_null);

                    /* Bind node to row slot */
                    if (node_slot >= 0)
                    {
                        if (node_slot >= row->slot_count)
                        {
                            int new_count = node_slot + 1;
                            Datum *nv = palloc0(new_count * sizeof(Datum));
                            bool *nn = palloc0(new_count * sizeof(bool));
                            memcpy(nv, row->values,
                                   row->slot_count * sizeof(Datum));
                            memcpy(nn, row->nulls,
                                   row->slot_count * sizeof(bool));
                            memset(nn + row->slot_count, 1,
                                   (new_count - row->slot_count) * sizeof(bool));
                            row->values = nv;
                            row->nulls = nn;
                            row->slot_count = new_count;
                        }
                        row->values[node_slot] = node_jb;
                        row->nulls[node_slot] = false;
                    }

                    /* WHERE filter */
                    if (pc->where_expr)
                    {
                        bool passes = cypher_eval_expr_bool(
                            pc->where_expr, row, ctx);
                        if (!passes)
                            continue;
                    }

                    /* Map expression */
                    if (count >= capacity)
                    {
                        if (capacity > INT_MAX / 2)
                            ereport(ERROR,
                                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                     errmsg("pattern comprehension produced too many elements")));
                        capacity *= 2;
                        results = repalloc(results, capacity * sizeof(Datum));
                    }
                    results[count++] = cypher_eval_expr(
                        pc->map_expr, row, ctx);

                    if (ntype) pfree(ntype);
                }
                }

                /* Restore saved value */
                if (node_slot >= 0 && node_slot < row->slot_count)
                {
                    row->values[node_slot] = saved_node;
                    row->nulls[node_slot] = saved_node_null;
                }

                {
                    Datum list_result = make_jsonb_list(results, count);
                    pfree(results);
                    return list_result;
                }
            }

            /* Pattern must have >= 3 elements and be odd (node-rel-node...) */
            if (path->elements.count < 3 || path->elements.count % 2 == 0)
                return make_jsonb_list(NULL, 0);

            start_np = (CypherAstNodePattern *) path->elements.items[0];
            end_np = (CypherAstNodePattern *)
                path->elements.items[path->elements.count - 1];
            rel_np = (CypherAstRelPattern *) path->elements.items[1];

            /* Get anchor node from current row.
             * Prefer start node (items[0]), but if unbound, try end node
             * and flip the traversal direction to anchor from the
             * already-bound variable instead of doing a full scan. */
            {
                int anchor_slot = -1;

                if (start_np->variable != NULL)
                {
                    anchor_slot = cypher_var_table_lookup(ctx->vars,
                                                         start_np->variable);
                    if (anchor_slot >= 0 && anchor_slot < row->slot_count &&
                        !row->nulls[anchor_slot])
                    {
                        /* Start node is bound — use it as anchor (normal path) */
                        anchor_flipped = false;
                    }
                    else
                        anchor_slot = -1;
                }

                /* Both ends bound: drive from the end whose first hop
                 * reads the smaller band.  (s)<-[:HAS_CREATOR]-(:Comment)
                 * ... ->(e) from a person with thousands of comments
                 * joins them all before the far end is compared; from
                 * the other end the same pattern reads a handful of
                 * posts.  The store answers the bands by bisect. */
                if (anchor_slot >= 0 && end_np->variable != NULL &&
                    path->elements.count >= 3)
                {
                    int es = cypher_var_table_lookup(ctx->vars, end_np->variable);

                    if (es >= 0 && es < row->slot_count && !row->nulls[es] &&
                        DatumGetPointer(row->values[es]) != NULL)
                    {
                        int64 sid = 0, eid = 0;

                        if (cypher_jsonb_get_field_int64(row->values[anchor_slot],
                                                         PDB_KEY_SYS_ID, &sid) &&
                            cypher_jsonb_get_field_int64(row->values[es],
                                                         PDB_KEY_SYS_ID, &eid) &&
                            sid != eid)
                        {
                            CypherAstRelPattern *first_rp =
                                (CypherAstRelPattern *) path->elements.items[1];
                            CypherAstRelPattern *last_rp =
                                (CypherAstRelPattern *) path->elements.items[path->elements.count - 2];
                            int64 sband = pattern_comp_first_hop_band(sid, first_rp, false);
                            int64 eband = pattern_comp_first_hop_band(eid, last_rp, true);

                            if (sband >= 0 && eband >= 0 && eband < sband)
                            {
                                CypherAstNodePattern *tmp_np = start_np;
                                start_np = end_np;
                                end_np = tmp_np;
                                anchor_flipped = true;
                                anchor_slot = es;
                            }
                        }
                    }
                }

                if (anchor_slot < 0 && end_np->variable != NULL)
                {
                    anchor_slot = cypher_var_table_lookup(ctx->vars,
                                                         end_np->variable);
                    if (anchor_slot >= 0 && anchor_slot < row->slot_count &&
                        !row->nulls[anchor_slot])
                    {
                        /* End node is bound — flip anchor */
                        CypherAstNodePattern *tmp_np = start_np;
                        start_np = end_np;
                        end_np = tmp_np;
                        anchor_flipped = true;
                    }
                    else
                        anchor_slot = -1;
                }

                if (anchor_slot < 0)
                {
                    /* Neither end is bound: the pattern introduces every
                     * node it names and is a free match, evaluated once
                     * per outer row (openCypher; Neo4j). */
                    if (path->elements.count < 3)
                        return make_jsonb_list(NULL, 0);
                    unanchored = true;
                    anchor_flipped = false;
                }

                start_slot = anchor_slot;
            }

            if (!unanchored)
            {
                start_val = row->values[start_slot];
                id_datum = cypher_jsonb_get_field(start_val, PDB_KEY_SYS_ID);
                if (DatumGetPointer(id_datum) == NULL)
                    return make_jsonb_list(NULL, 0);
                start_id = cypher_jsonb_to_int64(id_datum);
            }
            else
                start_id = 0;

            /* Under an audited scope the pattern's steps are audited from
             * its anchor before any route below answers it. */
            if (!unanchored && cypher_exec_scope_audited(ctx))
                subq_pattern_audit(&pc->pattern, 1, pc->scope_names,
                                   pc->scope_name_count, pc->scope_recorded,
                                   anchor_flipped ? end_np->variable
                                                  : start_np->variable,
                                   start_id, row, ctx);

            /* A bound far end constrains the walk: (s)-...->(e) with e
             * from an earlier clause counts the paths that reach e, not
             * every path from s.  The multi-hop SQL carries it on the
             * final node and every row loop below refuses another node;
             * without it the comprehension would bind e to whatever the
             * chain reached and over-count. */
            if (!unanchored && end_np->variable != NULL)
            {
                int es = cypher_var_table_lookup(ctx->vars, end_np->variable);

                if (es >= 0 && es < row->slot_count && !row->nulls[es] &&
                    DatumGetPointer(row->values[es]) != NULL &&
                    cypher_jsonb_get_field_int64(row->values[es],
                                                 PDB_KEY_SYS_ID,
                                                 &bound_end_id))
                    end_bound = true;
            }

            /* A pair evaluated once per statement: the same
             * comprehension over the same two bound ends returns the
             * memoised list.  A query that scores every consecutive pair
             * of many paths meets the same pairs again and again.  Only
             * when the result depends on the ends alone. */
            memo_ok = end_bound && pc->where_expr == NULL &&
                      ctx->foreach_feed_rs == NULL &&   /* no per-row body */
                      pattern_comp_expr_uses_only(pc->map_expr, path);
            if (memo_ok)
            {
                Datum memoised = pattern_comp_memo_get(pc, start_id, bound_end_id);

                if (memoised != (Datum) 0)
                {
                    if (plexaridb_log_expand_sql)
                        elog(DEBUG1, "pdb_expand_sql[pattern_comp memo]: start=%lld end=%lld",
                             (long long) start_id, (long long) bound_end_id);
                    return memoised;
                }
            }

            /* The count in C: a literal map and no WHERE ask only how
             * many paths there are, and the store answers hop by hop
             * without a statement. */
            if (!unanchored && pc->where_expr == NULL && pc->map_expr != NULL &&
                is_literal_scalar_ast(pc->map_expr) &&
                !cypher_exec_scope_active(ctx))
            {
                int64 npaths = 0;

                if (pattern_comp_native_count(path, anchor_flipped, start_id,
                                              end_bound, bound_end_id, &npaths))
                {
                    Datum  list_result;
                    Datum *elems;
                    int64  ei;

                    if (plexaridb_cypher_max_list_size > 0 &&
                        npaths > plexaridb_cypher_max_list_size)
                        ereport(ERROR,
                                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                 errmsg("pattern comprehension scan returned too many rows (%lld), "
                                        "exceeding limit of %d",
                                        (long long) npaths,
                                        plexaridb_cypher_max_list_size),
                                 errhint("Add a WHERE filter or increase "
                                         "plexaridb.cypher_max_list_size.")));
                    if (plexaridb_log_expand_sql)
                        elog(DEBUG1, "pdb_expand_sql[pattern_comp native]: start=%lld end=%lld hops=%d paths=%lld",
                             (long long) start_id,
                             end_bound ? (long long) bound_end_id : -1LL,
                             (path->elements.count - 1) / 2, (long long) npaths);
                    /* one list element a path: the list is held in memory */
                    if (npaths < 0 || npaths > (int64)(MaxAllocSize / sizeof(Datum)))
                        ereport(ERROR,
                                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                 errmsg("pattern comprehension scan returned too many rows (%lld)",
                                        (long long)npaths),
                                 errhint("Add a WHERE filter or a label to the pattern.")));
                    elems = palloc((Size) (npaths > 0 ? npaths : 1) * sizeof(Datum));
                    for (ei = 0; ei < npaths; ei++)
                        elems[ei] = cypher_eval_expr(pc->map_expr, row, ctx);
                    list_result = make_jsonb_list(elems, (int) npaths);
                    pfree(elems);
                    if (memo_ok)
                        pattern_comp_memo_put(pc, start_id, bound_end_id, list_result);
                    return list_result;
                }
            }

            /* Build multi-hop JOIN query for pattern comprehension */
            {
                int num_hops = (path->elements.count - 1) / 2;
                int hop;
                CypherRelDir last_eff_dir = CYP_REL_BOTH;
                StringInfoData select_cols;
                StringInfoData from_clause;
                StringInfoData where_clause;
                StringInfoData props_clause;    /* each hop's inline maps */

                initStringInfo(&select_cols);
                initStringInfo(&from_clause);
                initStringInfo(&where_clause);
                initStringInfo(&props_clause);

                /* SELECT: final destination node columns + edge columns per hop */
                appendStringInfo(&select_cols,
                    "n%d.node_id, array_to_string(n%d.node_labels, ','), n%d.properties",
                    num_hops, num_hops, num_hops);
                /* Also include last-hop edge columns for rel binding */
                appendStringInfo(&select_cols,
                    ", e%d.edge_id, e%d.from_node, e%d.to_node, "
                    "e%d.edge_type, e%d.properties",
                    num_hops, num_hops, num_hops, num_hops, num_hops);
                /* A free start: its columns too (9-11), and the chain
                 * starts from a node scan filtered by its labels. */
                if (unanchored)
                    appendStringInfoString(&select_cols,
                        ", n0.node_id, array_to_string(n0.node_labels, ','), n0.properties");

                /* FROM: chain of edge/node JOINs */
                if (unanchored)
                {
                    CypherAstRelPattern *rp0 = (CypherAstRelPattern *) path->elements.items[1];

                    if (rp0->direction == CYP_REL_RIGHT)
                        appendStringInfoString(&from_clause,
                            "pdb_nodes n0 JOIN pdb_edges e1 ON e1.from_node = n0.node_id");
                    else if (rp0->direction == CYP_REL_LEFT)
                        appendStringInfoString(&from_clause,
                            "pdb_nodes n0 JOIN pdb_edges e1 ON e1.to_node = n0.node_id");
                    else
                        appendStringInfoString(&from_clause,
                            "pdb_nodes n0 JOIN pdb_edges e1 ON "
                            "(e1.from_node = n0.node_id OR e1.to_node = n0.node_id)");
                    append_node_labels_to_clause(&where_clause, "n0", start_np);
                }
                else
                    appendStringInfoString(&from_clause, "pdb_edges e1");

                for (hop = 1; hop <= num_hops; hop++)
                {
                    /* When anchor_flipped, the path is traversed in reverse:
                     * use elements from the opposite end and flip directions.
                     * rev_hop maps hop index to reversed element positions. */
                    int rev_hop = anchor_flipped ? (num_hops - hop + 1) : hop;
                    CypherAstRelPattern *hop_rp =
                        (CypherAstRelPattern *) path->elements.items[rev_hop * 2 - 1];
                    CypherAstNodePattern *hop_np = anchor_flipped
                        ? (CypherAstNodePattern *) path->elements.items[(rev_hop - 1) * 2]
                        : (CypherAstNodePattern *) path->elements.items[rev_hop * 2];
                    CypherRelDir eff_dir = hop_rp->direction;

                    /* Flip direction when traversing in reverse */
                    if (anchor_flipped)
                    {
                        if (eff_dir == CYP_REL_RIGHT)
                            eff_dir = CYP_REL_LEFT;
                        else if (eff_dir == CYP_REL_LEFT)
                            eff_dir = CYP_REL_RIGHT;
                    }

                    /* Node JOIN for this hop's destination.  For
                     * undirected hops the dst is the OTHER endpoint
                     * relative to the anchor (first hop: start_id;
                     * later hops: previous n).  Without this pin the
                     * JOIN emits two rows per edge (one for each
                     * endpoint), inflating pattern-comprehension
                     * results (Pattern2 [8/11]). */
                    if (hop == num_hops)
                        last_eff_dir = eff_dir;
                    if (eff_dir == CYP_REL_RIGHT)
                        appendStringInfo(&from_clause,
                            " JOIN pdb_nodes n%d ON n%d.node_id = e%d.to_node",
                            hop, hop, hop);
                    else if (eff_dir == CYP_REL_LEFT)
                        appendStringInfo(&from_clause,
                            " JOIN pdb_nodes n%d ON n%d.node_id = e%d.from_node",
                            hop, hop, hop);
                    else if (hop == 1)
                        /* First-hop BOTH: anchor is start_id. */
                        if (unanchored)
                            appendStringInfo(&from_clause,
                                " JOIN pdb_nodes n%d ON "
                                "((n%d.node_id = e%d.to_node AND e%d.from_node = n0.node_id)"
                                " OR (n%d.node_id = e%d.from_node AND e%d.to_node = n0.node_id))",
                                hop, hop, hop, hop, hop, hop, hop);
                        else
                            appendStringInfo(&from_clause,
                                " JOIN pdb_nodes n%d ON "
                                "((n%d.node_id = e%d.to_node AND e%d.from_node = %ld)"
                                " OR (n%d.node_id = e%d.from_node AND e%d.to_node = %ld))",
                                hop, hop, hop, hop, (long) start_id,
                                hop, hop, hop, (long) start_id);
                    else
                        /* Later-hop BOTH: anchor is the previous n. */
                        appendStringInfo(&from_clause,
                            " JOIN pdb_nodes n%d ON "
                            "((n%d.node_id = e%d.to_node AND e%d.from_node = n%d.node_id)"
                            " OR (n%d.node_id = e%d.from_node AND e%d.to_node = n%d.node_id))",
                            hop, hop, hop, hop, hop - 1,
                            hop, hop, hop, hop - 1);
                    subq_scope_node(&from_clause, hop, ctx);

                    /* Next edge JOIN (if not the last hop) */
                    if (hop < num_hops)
                    {
                        int next_rev = anchor_flipped ? (num_hops - hop) : (hop + 1);
                        CypherAstRelPattern *next_rp =
                            (CypherAstRelPattern *) path->elements.items[next_rev * 2 - 1];
                        CypherRelDir next_dir = next_rp->direction;

                        if (anchor_flipped)
                        {
                            if (next_dir == CYP_REL_RIGHT)
                                next_dir = CYP_REL_LEFT;
                            else if (next_dir == CYP_REL_LEFT)
                                next_dir = CYP_REL_RIGHT;
                        }

                        if (next_dir == CYP_REL_RIGHT)
                            appendStringInfo(&from_clause,
                                " JOIN pdb_edges e%d ON e%d.from_node = n%d.node_id",
                                hop + 1, hop + 1, hop);
                        else if (next_dir == CYP_REL_LEFT)
                            appendStringInfo(&from_clause,
                                " JOIN pdb_edges e%d ON e%d.to_node = n%d.node_id",
                                hop + 1, hop + 1, hop);
                        else
                            appendStringInfo(&from_clause,
                                " JOIN pdb_edges e%d ON "
                                "(e%d.from_node = n%d.node_id OR e%d.to_node = n%d.node_id)",
                                hop + 1, hop + 1, hop, hop + 1, hop);
                        subq_scope_edge(&from_clause, hop + 1, ctx);
                    }

                    /* Edge type filter for this hop */
                    if (hop_rp->types.count == 1)
                    {
                        CypherAstLiteralString *ts =
                            (CypherAstLiteralString *) hop_rp->types.items[0];
                        char *q = quote_literal_cstr(ts->value);
                        if (where_clause.len > 0)
                            appendStringInfoString(&where_clause, " AND ");
                        appendStringInfo(&where_clause,
                            "e%d.edge_type = %s", hop, q);
                        pfree(q);
                    }
                    else if (hop_rp->types.count > 1)
                    {
                        int ti;
                        if (where_clause.len > 0)
                            appendStringInfoString(&where_clause, " AND ");
                        appendStringInfo(&where_clause, "e%d.edge_type IN (", hop);
                        for (ti = 0; ti < hop_rp->types.count; ti++)
                        {
                            CypherAstLiteralString *ts =
                                (CypherAstLiteralString *) hop_rp->types.items[ti];
                            char *q = quote_literal_cstr(ts->value);
                            if (ti > 0) appendStringInfoChar(&where_clause, ',');
                            appendStringInfoString(&where_clause, q);
                            pfree(q);
                        }
                        appendStringInfoChar(&where_clause, ')');
                    }

                    /* Destination node label expression */
                    {
                        char _al[32];

                        snprintf(_al, sizeof(_al), "n%d", hop);
                        append_node_labels_to_clause(&where_clause, _al, hop_np);
                    }

                    /* This hop's node and relationship inline maps, read
                     * on the comprehension's row: a value from an outer
                     * variable takes the row's value. */
                    {
                        char n_al[16], e_al[16];

                        snprintf(n_al, sizeof(n_al), "n%d", hop);
                        snprintf(e_al, sizeof(e_al), "e%d", hop);
                        append_inline_props_sql_row(&props_clause, n_al,
                                                    hop_np->properties, row, ctx);
                        append_inline_props_sql_row(&props_clause, e_al,
                                                    hop_rp->properties, row, ctx);
                    }
                }

                /* Source node correlation: first hop edge connects to anchor node */
                if (!unanchored)
                {
                    /* When flipped, use the last relationship in original path */
                    int corr_idx = anchor_flipped
                        ? (path->elements.count - 2)
                        : 1;
                    CypherAstRelPattern *rp0 =
                        (CypherAstRelPattern *) path->elements.items[corr_idx];
                    CypherRelDir corr_dir = rp0->direction;

                    if (anchor_flipped)
                    {
                        if (corr_dir == CYP_REL_RIGHT)
                            corr_dir = CYP_REL_LEFT;
                        else if (corr_dir == CYP_REL_LEFT)
                            corr_dir = CYP_REL_RIGHT;
                    }

                    if (where_clause.len > 0)
                        appendStringInfoString(&where_clause, " AND ");
                    if (corr_dir == CYP_REL_RIGHT)
                        appendStringInfo(&where_clause,
                            "e1.from_node = %ld", (long) start_id);
                    else if (corr_dir == CYP_REL_LEFT)
                        appendStringInfo(&where_clause,
                            "e1.to_node = %ld", (long) start_id);
                    else
                        appendStringInfo(&where_clause,
                            "(e1.from_node = %ld OR e1.to_node = %ld)",
                            (long) start_id, (long) start_id);
                    /* start_np is the anchor's pattern, flipped or not */
                    append_bound_node_restated(&where_clause, start_np, start_id,
                                               row, ctx);
                }

                if (end_bound)
                {
                    /* On the final node and on the final edge's column,
                     * so the planner may start the join from either end. */
                    appendStringInfo(&where_clause,
                        " AND n%d.node_id = %ld", num_hops,
                        (long) bound_end_id);
                    if (last_eff_dir == CYP_REL_RIGHT)
                        appendStringInfo(&where_clause,
                            " AND e%d.to_node = %ld", num_hops, (long) bound_end_id);
                    else if (last_eff_dir == CYP_REL_LEFT)
                        appendStringInfo(&where_clause,
                            " AND e%d.from_node = %ld", num_hops, (long) bound_end_id);
                    else
                        appendStringInfo(&where_clause,
                            " AND (e%d.to_node = %ld OR e%d.from_node = %ld)",
                            num_hops, (long) bound_end_id, num_hops, (long) bound_end_id);
                }

                /* Assemble final SQL */
                initStringInfo(&sql);
                appendStringInfo(&sql, "SELECT %s FROM %s",
                    select_cols.data, from_clause.data);
                appendStringInfoString(&sql, " WHERE true");
                cypher_scope_clause(&sql, "e1", PDB_SCOPE_EDGE, ctx);
                if (where_clause.len > 0)
                    appendStringInfo(&sql, " AND %s", where_clause.data);
                if (unanchored && start_np->properties != NULL)
                    append_inline_props_sql_row(&sql, "n0", start_np->properties,
                                                row, ctx);
                appendStringInfoString(&sql, props_clause.data);
                pfree(props_clause.data);

                pfree(select_cols.data);
                pfree(from_clause.data);
                pfree(where_clause.data);
            }

            if (plexaridb_log_expand_sql)
                elog(DEBUG1, "pdb_expand_sql[pattern_comp]: %s", sql.data);
            {
                long spi_limit = 0;
                if (plexaridb_cypher_max_list_size > 0)
                    spi_limit = (long) plexaridb_cypher_max_list_size + 1;
                ret = SPI_execute(sql.data, true, spi_limit);
            }
            pfree(sql.data);

            if (ret != SPI_OK_SELECT)
                return make_jsonb_list(NULL, 0);

            if (plexaridb_cypher_max_list_size > 0 &&
                (int) SPI_processed > plexaridb_cypher_max_list_size)
            {
                ereport(ERROR,
                        (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                         errmsg("pattern comprehension scan returned too many rows (%u), "
                                "exceeding limit of %d",
                                (unsigned int) SPI_processed,
                                plexaridb_cypher_max_list_size),
                         errhint("Add a WHERE filter or increase "
                                 "plexaridb.cypher_max_list_size.")));
            }

            /* Look up variable slots for end node, last relationship,
             * and the optional named path variable (`p =` form). */
            if (unanchored && start_np->variable != NULL)
            {
                saved_start_slot = cypher_var_table_lookup(ctx->vars, start_np->variable);
                if (saved_start_slot >= 0 && saved_start_slot < row->slot_count)
                {
                    saved_start = row->values[saved_start_slot];
                    saved_start_null = row->nulls[saved_start_slot];
                }
                start_slot = saved_start_slot;
            }
            end_slot = end_np->variable
                ? cypher_var_table_lookup(ctx->vars, end_np->variable)
                : -1;
            rel_slot = rel_np->variable
                ? cypher_var_table_lookup(ctx->vars, rel_np->variable)
                : -1;
            int path_slot = path->variable
                ? cypher_var_table_lookup(ctx->vars, path->variable)
                : -1;
            Datum saved_path = (Datum) 0;
            bool saved_path_null = true;

            /* Save current values for nesting safety */
            if (end_slot >= 0 && end_slot < row->slot_count)
            {
                saved_end = row->values[end_slot];
                saved_end_null = row->nulls[end_slot];
            }
            if (rel_slot >= 0 && rel_slot < row->slot_count)
            {
                saved_rel = row->values[rel_slot];
                saved_rel_null = row->nulls[rel_slot];
            }
            if (path_slot >= 0 && path_slot < row->slot_count)
            {
                saved_path = row->values[path_slot];
                saved_path_null = row->nulls[path_slot];
            }

            results = palloc(capacity * sizeof(Datum));

            /* Result columns: node_id, node_type, node_props,
             *                 edge_id, from_node, to_node, edge_type, edge_props */
            {
            /* Rows read through locals: the WHERE and map expressions
             * evaluated per row can run statements of their own (a nested
             * comprehension, a subquery), replacing SPI_tuptable and
             * SPI_processed. */
            SPITupleTable *pc_tt = SPI_tuptable;
            int pc_nrows = (int) SPI_processed;

            for (j = 0; j < pc_nrows; j++)
            {
                bool isnull;
                int64 dst_node_id, edge_id, from_node, to_node;
                char *dst_node_type, *edge_type_str;
                Datum dst_props, edge_props;
                bool dst_props_null, edge_props_null;
                Datum dst_jb, edge_jb;
                bool passes;

                if (j % 1000 == 0)
                    CHECK_FOR_INTERRUPTS();

                /* Extract destination node columns (1-3) */
                dst_node_id = DatumGetInt64(SPI_getbinval(
                    pc_tt->vals[j], pc_tt->tupdesc,
                    1, &isnull));
                if (end_bound && dst_node_id != bound_end_id)
                    continue;
                dst_node_type = SPI_getvalue(
                    pc_tt->vals[j], pc_tt->tupdesc, 2);
                dst_props = SPI_getbinval(
                    pc_tt->vals[j], pc_tt->tupdesc,
                    3, &dst_props_null);

                /* Extract last-hop edge columns (4-8) */
                edge_id = DatumGetInt64(SPI_getbinval(
                    pc_tt->vals[j], pc_tt->tupdesc,
                    4, &isnull));
                from_node = DatumGetInt64(SPI_getbinval(
                    pc_tt->vals[j], pc_tt->tupdesc,
                    5, &isnull));
                to_node = DatumGetInt64(SPI_getbinval(
                    pc_tt->vals[j], pc_tt->tupdesc,
                    6, &isnull));
                edge_type_str = SPI_getvalue(
                    pc_tt->vals[j], pc_tt->tupdesc, 7);
                edge_props = SPI_getbinval(
                    pc_tt->vals[j], pc_tt->tupdesc,
                    8, &edge_props_null);

                /* Build JSONB for edge and destination node */
                edge_jb = cypher_build_edge_jsonb(edge_id, from_node, to_node,
                    edge_type_str ? edge_type_str : "",
                    edge_props, edge_props_null);
                dst_jb = cypher_build_node_jsonb(dst_node_id,
                    dst_node_type ? dst_node_type : "",
                    dst_props, dst_props_null);

                /* A free start: bind its node (columns 9-11) so the
                 * WHERE and the map see it, as they see the end. */
                if (unanchored && saved_start_slot >= 0)
                {
                    bool  sn;
                    int64 s_id = DatumGetInt64(SPI_getbinval(
                        pc_tt->vals[j], pc_tt->tupdesc, 9, &sn));
                    char *s_type = SPI_getvalue(
                        pc_tt->vals[j], pc_tt->tupdesc, 10);
                    bool  sp_null;
                    Datum s_props = SPI_getbinval(
                        pc_tt->vals[j], pc_tt->tupdesc, 11, &sp_null);
                    Datum s_jb = cypher_build_node_jsonb(s_id, s_type ? s_type : "",
                                                         s_props, sp_null);

                    if (saved_start_slot >= row->slot_count)
                    {
                        int    new_count = saved_start_slot + 1;
                        Datum *nv = palloc0(new_count * sizeof(Datum));
                        bool  *nn = palloc0(new_count * sizeof(bool));

                        memcpy(nv, row->values, row->slot_count * sizeof(Datum));
                        memcpy(nn, row->nulls, row->slot_count * sizeof(bool));
                        memset(nn + row->slot_count, 1,
                               (new_count - row->slot_count) * sizeof(bool));
                        row->values = nv;
                        row->nulls = nn;
                        row->slot_count = new_count;
                    }
                    row->values[saved_start_slot] = s_jb;
                    row->nulls[saved_start_slot] = false;
                    if (s_type)
                        pfree(s_type);
                }

                /* Bind end node and relationship to row slots */
                if (end_slot >= 0)
                {
                    if (end_slot >= row->slot_count)
                    {
                        /* Grow row if needed */
                        int new_count;
                        Datum *nv;
                        bool *nn;

                        new_count = end_slot + 1;
                        if (rel_slot >= new_count)
                            new_count = rel_slot + 1;
                        if (path_slot >= new_count)
                            new_count = path_slot + 1;
                        nv = palloc0(new_count * sizeof(Datum));
                        nn = palloc0(new_count * sizeof(bool));
                        memcpy(nv, row->values,
                               row->slot_count * sizeof(Datum));
                        memcpy(nn, row->nulls,
                               row->slot_count * sizeof(bool));
                        memset(nn + row->slot_count, 1,
                               (new_count - row->slot_count) * sizeof(bool));
                        row->values = nv;
                        row->nulls = nn;
                        row->slot_count = new_count;
                    }
                    row->values[end_slot] = dst_jb;
                    row->nulls[end_slot] = false;
                }
                if (rel_slot >= 0 && rel_slot < row->slot_count)
                {
                    row->values[rel_slot] = edge_jb;
                    row->nulls[rel_slot] = false;
                }

                /* Bind named path variable for single-hop case
                 * ([p = (a)-->(b) | p]).  Multi-hop pattern paths
                 * aren't projected by the SQL above, so the path
                 * can't be reconstructed faithfully — leave null. */
                if (path_slot >= 0 && path_slot < row->slot_count
                    && path->elements.count == 3)
                {
                    Datum src_jb = (start_slot >= 0 &&
                                    start_slot < row->slot_count &&
                                    !row->nulls[start_slot])
                        ? row->values[start_slot]
                        : cypher_make_jsonb_null();
                    Datum path_elems[3];
                    /* If the pattern was anchor-flipped (anchor was end_np
                     * in the original AST), restore source/destination
                     * order so the path reads start -> end. */
                    if (anchor_flipped)
                    {
                        path_elems[0] = dst_jb;
                        path_elems[1] = edge_jb;
                        path_elems[2] = src_jb;
                    }
                    else
                    {
                        path_elems[0] = src_jb;
                        path_elems[1] = edge_jb;
                        path_elems[2] = dst_jb;
                    }
                    row->values[path_slot] = cypher_make_path_jsonb(path_elems, 3);
                    row->nulls[path_slot] = false;
                }

                /* Also bind intermediate variables to slots */
                {
                    int num_hops = (path->elements.count - 1) / 2;
                    int hop;
                    for (hop = 1; hop < num_hops; hop++)
                    {
                        CypherAstNodePattern *mid_np =
                            (CypherAstNodePattern *) path->elements.items[hop * 2];
                        if (mid_np->variable)
                        {
                            int mid_slot = cypher_var_table_lookup(
                                ctx->vars, mid_np->variable);
                            /* Intermediate nodes aren't in SELECT for simplicity;
                             * they are available if the WHERE/map only uses
                             * start and end variables. For full intermediate
                             * binding, the query would need to SELECT them too. */
                            (void) mid_slot;
                        }
                    }
                }

                /* WHERE filter */
                if (pc->where_expr)
                {
                    passes = cypher_eval_expr_bool(pc->where_expr, row, ctx);
                    if (!passes)
                    {
                        if (edge_type_str) pfree(edge_type_str);
                        if (dst_node_type) pfree(dst_node_type);
                        continue;
                    }
                }

                /* Map expression */
                if (count >= capacity)
                {
                    if (capacity > INT_MAX / 2)
                        ereport(ERROR,
                                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                 errmsg("pattern comprehension produced too many elements")));
                    capacity *= 2;
                    results = repalloc(results, capacity * sizeof(Datum));
                }
                results[count++] = cypher_eval_expr(pc->map_expr, row, ctx);

                if (edge_type_str) pfree(edge_type_str);
                if (dst_node_type) pfree(dst_node_type);
            }
            }

            /* Restore saved values */
            if (end_slot >= 0 && end_slot < row->slot_count)
            {
                row->values[end_slot] = saved_end;
                row->nulls[end_slot] = saved_end_null;
            }
            if (rel_slot >= 0 && rel_slot < row->slot_count)
            {
                row->values[rel_slot] = saved_rel;
                row->nulls[rel_slot] = saved_rel_null;
            }
            if (path_slot >= 0 && path_slot < row->slot_count)
            {
                row->values[path_slot] = saved_path;
                row->nulls[path_slot] = saved_path_null;
            }

            if (unanchored && saved_start_slot >= 0 && saved_start_slot < row->slot_count)
            {
                row->values[saved_start_slot] = saved_start;
                row->nulls[saved_start_slot] = saved_start_null;
            }
            {
                Datum list_result = make_jsonb_list(results, count);
                pfree(results);
                if (memo_ok)
                    pattern_comp_memo_put(pc, start_id, bound_end_id, list_result);
                return list_result;
            }
        }

        /* Quantified predicate: any/all/none/single(var IN list WHERE pred) */
        case CYP_AST_QUANTIFIED_EXPR:
        {
            CypherAstQuantifiedExpr *qe = (CypherAstQuantifiedExpr *) expr;
            Datum list_val = cypher_eval_expr(qe->list_expr, row, ctx);
            Jsonb *jb;
            JsonbIterator *it;
            JsonbValue v;
            JsonbIteratorToken r;
            int comp_slot;
            Datum saved_val = (Datum) 0;
            bool saved_null = true;
            int match_count = 0;
            int total_count = 0;
            int null_count = 0;     /* track null/unknown predicate results */

            if (DatumGetPointer(list_val) == NULL ||
                cypher_jsonb_is_null_value(list_val))
                return cypher_make_jsonb_null();

            jb = DatumGetJsonbP(list_val);
            if (JsonContainerIsScalar(&jb->root) ||
                !JsonContainerIsArray(&jb->root))
                return cypher_make_jsonb_bool(false);

            comp_slot = cypher_var_table_lookup(ctx->vars, qe->variable);
            if (comp_slot < 0)
                return cypher_make_jsonb_bool(false);

            /* Save current value */
            if (comp_slot < row->slot_count)
            {
                saved_val = row->values[comp_slot];
                saved_null = row->nulls[comp_slot];
            }

            it = JsonbIteratorInit(&jb->root);
            r = JsonbIteratorNext(&it, &v, true);   /* WJB_BEGIN_ARRAY */

            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_END_ARRAY)
            {
                Datum elem;

                if (r != WJB_ELEM)
                    continue;

                total_count++;
                elem = JsonbPGetDatum(JsonbValueToJsonb(&v));

                row->values[comp_slot] = elem;
                row->nulls[comp_slot] = false;

                if (qe->where_expr)
                {
                    /*
                     * Evaluate predicate with three-valued logic: check
                     * whether the result is null before converting to bool.
                     */
                    Datum pred_result = cypher_eval_expr(
                        qe->where_expr, row, ctx);
                    bool is_null = (DatumGetPointer(pred_result) == NULL) ||
                                   cypher_jsonb_is_null_value(pred_result);

                    if (is_null)
                        null_count++;
                    else if (cypher_predicate_bool(pred_result))
                        match_count++;
                }
                else
                {
                    /* No WHERE clause — element always passes */
                    match_count++;
                }

                /* Short-circuit: stop iterating once outcome is determined */
                if (strcmp(qe->quantifier, "any") == 0 && match_count > 0)
                    break;
                if (strcmp(qe->quantifier, "all") == 0 &&
                    total_count - match_count - null_count > 0)
                    break;  /* definite non-match found → all() is false */
                if (strcmp(qe->quantifier, "none") == 0 && match_count > 0)
                    break;
                if (strcmp(qe->quantifier, "single") == 0 && match_count > 1)
                    break;
            }

            /* Restore */
            row->values[comp_slot] = saved_val;
            row->nulls[comp_slot] = saved_null;

            /*
             * Evaluate quantifier with three-valued logic (openCypher spec):
             *
             * any():    true if match>0; null if match==0 && null>0; else false
             * all():    true if match==total && null==0; null if null>0; else false
             * none():   true if match==0 && null==0; null if match==0 && null>0; else false
             * single(): true if match==1 && null==0; null if null>0 && match<=1; else false
             */
            if (strcmp(qe->quantifier, "any") == 0)
            {
                if (match_count > 0)
                    return cypher_make_jsonb_bool(true);
                if (null_count > 0)
                    return cypher_make_jsonb_null();
                return cypher_make_jsonb_bool(false);
            }
            else if (strcmp(qe->quantifier, "all") == 0)
            {
                if (match_count + null_count < total_count)
                    return cypher_make_jsonb_bool(false);
                if (null_count > 0)
                    return cypher_make_jsonb_null();
                /* All matched (or vacuously true for empty list) */
                return cypher_make_jsonb_bool(true);
            }
            else if (strcmp(qe->quantifier, "none") == 0)
            {
                if (match_count > 0)
                    return cypher_make_jsonb_bool(false);
                if (null_count > 0)
                    return cypher_make_jsonb_null();
                return cypher_make_jsonb_bool(true);
            }
            else if (strcmp(qe->quantifier, "single") == 0)
            {
                if (match_count > 1)
                    return cypher_make_jsonb_bool(false);
                if (null_count > 0)
                    return cypher_make_jsonb_null();
                return cypher_make_jsonb_bool(match_count == 1);
            }
            else
                return cypher_make_jsonb_bool(false);
        }

        /* Map projection: source { .prop, key: expr } */
        case CYP_AST_MAP_PROJECTION:
        {
            CypherAstMapProjection *mp = (CypherAstMapProjection *) expr;
            Datum source_val = cypher_eval_expr(mp->source, row, ctx);
            const char **keys;
            Datum *values;
            int capacity;
            int count = 0;
            int i;
            Datum result;

            /* Capacity sized for the common case (one slot per entry).
             * `.*` entries expand at runtime; grow when they fire. */
            capacity = mp->entries.count > 0 ? mp->entries.count : 1;
            keys = palloc(capacity * sizeof(char *));
            values = palloc(capacity * sizeof(Datum));

            for (i = 0; i < mp->entries.count; i++)
            {
                CypherAstMapEntry *entry =
                    (CypherAstMapEntry *) mp->entries.items[i];

                /* `.*` wildcard: copy every field from the source into
                 * the result but the engine's own keys
                 * (pdb_is_engine_key: _id, _labels, ... and the managed
                 * names) — matches Neo4j's `n { .* }` semantics; a user
                 * key starting with `_` is copied.
                 *
                 * Two-pass: collect key names from the source, then
                 * re-fetch each via cypher_jsonb_get_field (which
                 * returns a properly-wrapped Jsonb Datum).  The
                 * key-name extraction can't reuse the iterator's
                 * value because nested values share the iterator's
                 * internal state. */
                if (entry->key != NULL && entry->value == NULL
                    && strcmp(entry->key, "*") == 0)
                {
                    if (DatumGetPointer(source_val) != NULL
                        && !cypher_jsonb_is_null_value(source_val))
                    {
                        Jsonb *src_jb = DatumGetJsonbP(source_val);
                        if (JsonContainerIsObject(&src_jb->root))
                        {
                            JsonbIterator *it =
                                JsonbIteratorInit(&src_jb->root);
                            JsonbValue v;
                            JsonbIteratorToken tok;
                            char **collected = NULL;
                            int collected_count = 0;
                            int collected_capacity = 0;
                            int ki;

                            while ((tok = JsonbIteratorNext(&it, &v, true))
                                   != WJB_DONE)
                            {
                                if (tok == WJB_KEY
                                    && v.type == jbvString
                                    && !pdb_is_engine_key(v.val.string.val,
                                                          v.val.string.len))
                                {
                                    if (collected_count >= collected_capacity)
                                    {
                                        collected_capacity =
                                            collected_capacity > 0
                                            ? collected_capacity * 2 : 8;
                                        collected = collected
                                            ? repalloc(collected,
                                                collected_capacity * sizeof(char *))
                                            : palloc(collected_capacity * sizeof(char *));
                                    }
                                    collected[collected_count++] =
                                        pnstrdup(v.val.string.val,
                                                 v.val.string.len);
                                }
                            }

                            for (ki = 0; ki < collected_count; ki++)
                            {
                                Datum field;
                                if (count >= capacity)
                                {
                                    if (capacity > INT_MAX / 2)
                                        ereport(ERROR,
                                                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                                 errmsg("object projection has too many fields")));
                                    capacity *= 2;
                                    keys = repalloc(keys,
                                        capacity * sizeof(char *));
                                    values = repalloc(values,
                                        capacity * sizeof(Datum));
                                }
                                field = cypher_jsonb_get_field(source_val,
                                                               collected[ki]);
                                keys[count] = collected[ki];
                                values[count] =
                                    (DatumGetPointer(field) != NULL)
                                    ? field : cypher_make_jsonb_null();
                                count++;
                            }
                            if (collected) pfree(collected);
                        }
                    }
                    continue;
                }

                if (count >= capacity)
                {
                    if (capacity > INT_MAX / 2)
                        ereport(ERROR,
                                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                 errmsg("map literal has too many entries")));
                    capacity *= 2;
                    keys = repalloc(keys, capacity * sizeof(char *));
                    values = repalloc(values, capacity * sizeof(Datum));
                }
                keys[count] = entry->key;

                if (entry->value == NULL)
                {
                    /* .prop shorthand: extract from source */
                    if (DatumGetPointer(source_val) != NULL &&
                        !cypher_jsonb_is_null_value(source_val))
                    {
                        Datum field = cypher_jsonb_get_field(source_val,
                                                             entry->key);
                        values[count] = (DatumGetPointer(field) != NULL)
                            ? field : cypher_make_jsonb_null();
                    }
                    else
                        values[count] = cypher_make_jsonb_null();
                }
                else
                {
                    /* key: expr */
                    values[count] = cypher_eval_expr(entry->value, row, ctx);
                }
                count++;
            }

            result = make_jsonb_map(keys, values, count);
            pfree(keys);
            pfree(values);
            return result;
        }

        /* REDUCE expression: reduce(acc = init, x IN list | expr) */
        case CYP_AST_REDUCE:
        {
            CypherAstReduce *red = (CypherAstReduce *) expr;
            Datum list_val = cypher_eval_expr(red->list_expr, row, ctx);
            Datum acc_val;
            Jsonb *jb;
            JsonbIterator *it;
            JsonbValue v;
            JsonbIteratorToken r;
            int acc_slot, var_slot;
            Datum saved_acc = (Datum) 0, saved_var = (Datum) 0;
            bool saved_acc_null = true, saved_var_null = true;

            /* Evaluate initial accumulator value */
            acc_val = cypher_eval_expr(red->init_expr, row, ctx);

            if (DatumGetPointer(list_val) == NULL ||
                cypher_jsonb_is_null_value(list_val))
                return acc_val;

            jb = DatumGetJsonbP(list_val);
            if (JsonContainerIsScalar(&jb->root) ||
                !JsonContainerIsArray(&jb->root))
                return acc_val;

            /* Find variable slots */
            acc_slot = cypher_var_table_lookup(ctx->vars, red->accumulator);
            var_slot = cypher_var_table_lookup(ctx->vars, red->variable);
            if (acc_slot < 0 || var_slot < 0)
                return acc_val;

            /* Save current values */
            if (acc_slot < row->slot_count)
            {
                saved_acc = row->values[acc_slot];
                saved_acc_null = row->nulls[acc_slot];
            }
            if (var_slot < row->slot_count)
            {
                saved_var = row->values[var_slot];
                saved_var_null = row->nulls[var_slot];
            }

            /* Bind initial accumulator value */
            row->values[acc_slot] = acc_val;
            row->nulls[acc_slot] = false;

            /* Iterate list, updating accumulator each step */
            it = JsonbIteratorInit(&jb->root);
            r = JsonbIteratorNext(&it, &v, true);   /* WJB_BEGIN_ARRAY */

            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_END_ARRAY)
            {
                Datum elem;

                if (r != WJB_ELEM)
                    continue;

                elem = JsonbPGetDatum(JsonbValueToJsonb(&v));

                /* Bind iteration variable */
                row->values[var_slot] = elem;
                row->nulls[var_slot] = false;

                /* Evaluate expression and update accumulator */
                acc_val = cypher_eval_expr(red->expr, row, ctx);
                row->values[acc_slot] = acc_val;
                row->nulls[acc_slot] = false;
            }

            /* Restore saved values */
            row->values[acc_slot] = saved_acc;
            row->nulls[acc_slot] = saved_acc_null;
            row->values[var_slot] = saved_var;
            row->nulls[var_slot] = saved_var_null;

            return acc_val;
        }

        /* allReduce(acc = init, x IN list | reducer, predicate) */
        case CYP_AST_ALLREDUCE:
        {
            CypherAstAllReduce *ar = (CypherAstAllReduce *) expr;
            Datum list_val = cypher_eval_expr(ar->list_expr, row, ctx);
            Datum acc_val;
            Datum pred_val;
            Jsonb *jb;
            JsonbIterator *it;
            JsonbValue v;
            JsonbIteratorToken r;
            int acc_slot, var_slot;
            Datum saved_acc = (Datum) 0, saved_var = (Datum) 0;
            bool saved_acc_null = true, saved_var_null = true;
            bool result = true;

            /* Evaluate initial accumulator value */
            acc_val = cypher_eval_expr(ar->init_expr, row, ctx);

            if (DatumGetPointer(list_val) == NULL ||
                cypher_jsonb_is_null_value(list_val))
                return cypher_make_jsonb_bool(true);

            jb = DatumGetJsonbP(list_val);
            if (JsonContainerIsScalar(&jb->root) ||
                !JsonContainerIsArray(&jb->root))
                return cypher_make_jsonb_bool(true);

            /* Find variable slots */
            acc_slot = cypher_var_table_lookup(ctx->vars, ar->accumulator);
            var_slot = cypher_var_table_lookup(ctx->vars, ar->variable);
            if (acc_slot < 0 || var_slot < 0)
                return cypher_make_jsonb_bool(true);

            /* Save current values */
            if (acc_slot < row->slot_count)
            {
                saved_acc = row->values[acc_slot];
                saved_acc_null = row->nulls[acc_slot];
            }
            if (var_slot < row->slot_count)
            {
                saved_var = row->values[var_slot];
                saved_var_null = row->nulls[var_slot];
            }

            /* Bind initial accumulator value */
            row->values[acc_slot] = acc_val;
            row->nulls[acc_slot] = false;

            /* Iterate list, updating accumulator and checking predicate */
            it = JsonbIteratorInit(&jb->root);
            r = JsonbIteratorNext(&it, &v, true);   /* WJB_BEGIN_ARRAY */

            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_END_ARRAY)
            {
                Datum elem;

                if (r != WJB_ELEM)
                    continue;

                elem = JsonbPGetDatum(JsonbValueToJsonb(&v));

                /* Bind iteration variable */
                row->values[var_slot] = elem;
                row->nulls[var_slot] = false;

                /* Evaluate reducer and update accumulator */
                acc_val = cypher_eval_expr(ar->expr, row, ctx);
                row->values[acc_slot] = acc_val;
                row->nulls[acc_slot] = false;

                /* Check predicate */
                pred_val = cypher_eval_expr(ar->predicate, row, ctx);
                if (!cypher_predicate_bool(pred_val))
                {
                    result = false;
                    break;
                }
            }

            /* Restore saved values */
            row->values[acc_slot] = saved_acc;
            row->nulls[acc_slot] = saved_acc_null;
            row->values[var_slot] = saved_var;
            row->nulls[var_slot] = saved_var_null;

            return cypher_make_jsonb_bool(result);
        }

        /* EXISTS { pattern } / EXISTS { MATCH ... MATCH ... } */
        case CYP_AST_EXISTS_SUBQUERY:
        {
            CypherAstExistsSubquery *exists = (CypherAstExistsSubquery *) expr;
            return subq_evaluate(exists, ctx, row, false);
        }

        /* COUNT { pattern } / COUNT { MATCH ... MATCH ... } */
        case CYP_AST_COUNT_SUBQUERY:
        {
            CypherAstExistsSubquery *cnt_sub = (CypherAstExistsSubquery *) expr;
            return subq_evaluate(cnt_sub, ctx, row, true);
        }

        /*
         * COLLECT { inner_query } — evaluate inner query, collect RETURN
         * values into a JSONB array.  Supports full query body including
         * MATCH, WITH, CALL {}, UNWIND, and nested WITH scope chains.
         */
        case CYP_AST_COLLECT_SUBQUERY:
        {
            CypherAstCollectSubquery *cs = (CypherAstCollectSubquery *) expr;

            return subq_collect_eval(cs->inner_query, cs->scope_names,
                                     cs->scope_name_count, cs->scope_recorded,
                                     row, ctx, "COLLECT subquery");
        }

        /* Label/type check: n:Label or r:TYPE */
        case CYP_AST_LABEL_CHECK:
        {
            CypherAstLabelCheck *lc = (CypherAstLabelCheck *) expr;
            Datum entity_datum = cypher_eval_expr(lc->expr, row, ctx);
            Jsonb *jb;
            JsonbValue key, *found;

            /* Null entity → null label-check (Cypher 3-valued logic).
             * Graph5 [5]: OPTIONAL MATCH that produces no row leaves the
             * variable null, and `m:TYPE` should propagate null. */
            if (DatumGetPointer(entity_datum) == NULL ||
                cypher_jsonb_is_null_value(entity_datum))
                return cypher_make_jsonb_null();

            jb = DatumGetJsonbP(entity_datum);
            if (!JsonContainerIsObject(&jb->root))
                return cypher_make_jsonb_bool(false);

            /* Check _labels array (nodes) first */
            key.type = jbvString;
            key.val.string.val = PDB_KEY_SYS_LABELS;
            key.val.string.len = 7;
            found = findJsonbValueFromContainer(&jb->root,
                                                JB_FOBJECT, &key);
            if (found != NULL)
            {
                /* Node: _labels is an array of label strings.  Need
                 * conjunctive (AND: all of {label} ∪ and_labels) when
                 * and_labels is set, else disjunctive (OR: any of
                 * {label} ∪ or_labels).  Collect node's labels into
                 * an array first so membership can be checked both
                 * ways. */
                if (found->type == jbvBinary)
                {
                    JsonbIterator *it;
                    JsonbIteratorToken r;
                    JsonbValue v;
                    char **node_labels = NULL;
                    int *node_label_lens = NULL;
                    int nl_count = 0, nl_cap = 8;

                    node_labels = palloc(nl_cap * sizeof(char *));
                    node_label_lens = palloc(nl_cap * sizeof(int));

                    it = JsonbIteratorInit(found->val.binary.data);
                    r = JsonbIteratorNext(&it, &v, true);
                    (void) r;
                    while ((r = JsonbIteratorNext(&it, &v, true))
                           != WJB_END_ARRAY)
                    {
                        if (r == WJB_ELEM && v.type == jbvString)
                        {
                            if (nl_count >= nl_cap)
                            {
                                if (nl_cap > INT_MAX / 2)
                                    ereport(ERROR,
                                            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                             errmsg("node has too many labels")));
                                nl_cap *= 2;
                                node_labels = repalloc(node_labels,
                                    nl_cap * sizeof(char *));
                                node_label_lens = repalloc(node_label_lens,
                                    nl_cap * sizeof(int));
                            }
                            node_labels[nl_count] = v.val.string.val;
                            node_label_lens[nl_count] = v.val.string.len;
                            nl_count++;
                        }
                    }

                    {
                        bool result = false;
                        bool primary_present;

                        primary_present = label_atom_holds(node_labels,
                                                           node_label_lens,
                                                           nl_count, lc->label);

                        if (lc->and_label_count > 0)
                        {
                            /* Conjunctive: primary AND all and_labels */
                            result = primary_present;
                            if (result)
                            {
                                int ai;
                                for (ai = 0; ai < lc->and_label_count; ai++)
                                {
                                    if (!label_atom_holds(node_labels,
                                                          node_label_lens,
                                                          nl_count,
                                                          lc->and_labels[ai]))
                                    {
                                        result = false;
                                        break;
                                    }
                                }
                            }
                        }
                        else
                        {
                            /* Disjunctive: primary OR any or_label */
                            result = primary_present;
                            if (!result && lc->or_labels)
                            {
                                int oi;
                                for (oi = 0; oi < lc->or_label_count; oi++)
                                {
                                    if (label_atom_holds(node_labels,
                                                         node_label_lens,
                                                         nl_count,
                                                         lc->or_labels[oi]))
                                    {
                                        result = true;
                                        break;
                                    }
                                }
                            }
                        }
                        pfree(node_labels);
                        pfree(node_label_lens);
                        return cypher_make_jsonb_bool(result);
                    }
                }
                return cypher_make_jsonb_bool(false);
            }

            /* Check _type string (relationships) */
            key.val.string.val = PDB_KEY_SYS_TYPE;
            key.val.string.len = 5;
            found = findJsonbValueFromContainer(&jb->root,
                                                JB_FOBJECT, &key);
            if (found != NULL && found->type == jbvString)
            {
                /* Check primary type */
                if (found->val.string.len == (int) strlen(lc->label) &&
                    strncmp(found->val.string.val, lc->label,
                            found->val.string.len) == 0)
                    return cypher_make_jsonb_bool(true);

                /* Check OR types */
                if (lc->or_labels)
                {
                    int oi;
                    for (oi = 0; oi < lc->or_label_count; oi++)
                    {
                        if (found->val.string.len == (int) strlen(lc->or_labels[oi]) &&
                            strncmp(found->val.string.val, lc->or_labels[oi],
                                    found->val.string.len) == 0)
                            return cypher_make_jsonb_bool(true);
                    }
                }
                return cypher_make_jsonb_bool(false);
            }

            return cypher_make_jsonb_bool(false);
        }

        case CYP_AST_TYPE_CAST:
        {
            CypherAstTypeCast *cast = (CypherAstTypeCast *) expr;
            Datum value = cypher_eval_expr(cast->expr, row, ctx);
            const char *type_name;

            if (DatumGetPointer(value) == NULL ||
                cypher_jsonb_is_null_value(value))
                return cypher_make_jsonb_null();

            type_name = cast->target_type;

            /* ::int, ::integer, ::bigint — convert to integer */
            if (pg_strcasecmp(type_name, "int") == 0 ||
                pg_strcasecmp(type_name, "int4") == 0 ||
                pg_strcasecmp(type_name, "integer") == 0 ||
                pg_strcasecmp(type_name, "bigint") == 0 ||
                pg_strcasecmp(type_name, "int8") == 0)
            {
                Jsonb *jb = DatumGetJsonbP(value);
                if (JsonContainerIsScalar(&jb->root))
                {
                    JsonbValue sv;
                    JsonbExtractScalar(&jb->root, &sv);
                    if (sv.type == jbvString)
                    {
                        char *s = pnstrdup(sv.val.string.val, sv.val.string.len);
                        int64 iv = 0;
                        CypherIntConv r = cypher_cstring_to_int64(s, &iv);

                        pfree(s);
                        /* a number past int64 has no int64, and raises; a
                         * string that names no number casts to 0 */
                        if (r == CYPHER_INT_RANGE)
                            cypher_integer_overflow();
                        return cypher_make_jsonb_int(r == CYPHER_INT_OK ? iv : 0);
                    }
                    if (sv.type == jbvBool)
                        return cypher_make_jsonb_int(sv.val.boolean ? 1 : 0);
                    if (sv.type == jbvNumeric)
                    {
                        int64 iv;

                        /* a number past int64 has no int64 */
                        if (cypher_numeric_to_int64_checked(sv.val.numeric, &iv) != CYPHER_INT_OK)
                            cypher_integer_overflow();
                        return cypher_make_jsonb_int(iv);
                    }
                }
                return cypher_make_jsonb_int(cypher_jsonb_to_int64(value));
            }

            /* ::float, ::double, ::real, ::numeric — convert to float */
            if (pg_strcasecmp(type_name, "float") == 0 ||
                pg_strcasecmp(type_name, "float4") == 0 ||
                pg_strcasecmp(type_name, "float8") == 0 ||
                pg_strcasecmp(type_name, "double") == 0 ||
                pg_strcasecmp(type_name, "real") == 0 ||
                pg_strcasecmp(type_name, "numeric") == 0)
            {
                Jsonb *jb = DatumGetJsonbP(value);
                if (JsonContainerIsScalar(&jb->root))
                {
                    JsonbValue sv;
                    JsonbExtractScalar(&jb->root, &sv);
                    if (sv.type == jbvString)
                    {
                        char *s = pnstrdup(sv.val.string.val, sv.val.string.len);
                        double d = strtod(s, NULL);
                        pfree(s);
                        return cypher_make_jsonb_float(d);
                    }
                    if (sv.type == jbvBool)
                        return cypher_make_jsonb_float(sv.val.boolean ? 1.0 : 0.0);
                }
                return cypher_make_jsonb_float(cypher_jsonb_to_float8(value));
            }

            /* ::text, ::string, ::varchar — convert to string */
            if (pg_strcasecmp(type_name, "text") == 0 ||
                pg_strcasecmp(type_name, "string") == 0 ||
                pg_strcasecmp(type_name, "varchar") == 0)
            {
                char *s = cypher_jsonb_to_cstring(value);
                Datum result = cypher_make_jsonb_string(s);
                if (s) pfree(s);
                return result;
            }

            /* ::boolean, ::bool — convert to boolean */
            if (pg_strcasecmp(type_name, "boolean") == 0 ||
                pg_strcasecmp(type_name, "bool") == 0)
            {
                Jsonb *jb = DatumGetJsonbP(value);
                JsonbIterator *it = JsonbIteratorInit(&jb->root);
                JsonbValue v;
                JsonbIteratorToken tok;
                bool result = false;

                while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
                {
                    if (tok == WJB_ELEM || tok == WJB_VALUE)
                    {
                        if (v.type == jbvBool)
                            result = v.val.boolean;
                        else if (v.type == jbvNumeric)
                            result = (cypher_numeric_to_float8(v.val.numeric) != 0.0);
                        else if (v.type == jbvString)
                            result = (v.val.string.len > 0 &&
                                      pg_strcasecmp(v.val.string.val, "false") != 0 &&
                                      strcmp(v.val.string.val, "0") != 0);
                        break;
                    }
                }
                return cypher_make_jsonb_bool(result);
            }

            /* Unknown cast target type — report with context */
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("cannot cast %s value to unknown type \"%s\"",
                            cypher_jsonb_type_name(value), type_name),
                     errhint("Supported cast types: integer, float, text, boolean. "
                             "Value: %s", cypher_jsonb_preview(value))));
            return cypher_make_jsonb_null();  /* unreachable — suppress fallthrough warning */
        }

        default:
            return cypher_make_jsonb_null();
    }
}

/* ============================================================================
 * Convenience Wrappers
 * ============================================================================ */

bool
cypher_eval_expr_bool(CypherAstNode *expr, CypherExecRow *row,
                      CypherExecContext *ctx)
{
    Datum result = cypher_eval_expr(expr, row, ctx);
    return cypher_predicate_bool(result);
}

double
cypher_eval_expr_float(CypherAstNode *expr, CypherExecRow *row,
                       CypherExecContext *ctx)
{
    Datum result = cypher_eval_expr(expr, row, ctx);
    return cypher_jsonb_to_float8(result);
}
