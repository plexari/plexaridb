/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * _pdb_float_jsonb and _pdb_row_jsonb: floats from the SQL modules, written
 * as Cypher writes them.
 *
 * PostgreSQL's JSON builders (to_jsonb, jsonb_build_object, jsonb_agg) write
 * a double precision or real value with float8out's text, so a whole value
 * loses its fraction digit: to_jsonb(3::float8) is 3, and reaches Cypher, Bolt
 * and every driver as an integer.  The SQL modules write each float through
 * these functions instead: a float, an array of floats (nested as to_jsonb
 * nests a multidimensional array) or a row whose float columns are written
 * this way and whose other columns as row_to_json writes them.  A double is
 * written by cypher_make_jsonb_float, a real by cypher_make_jsonb_float4.
 * scripts/check-float-jsonb.sh holds the SQL to them.  Nothing here reads a
 * table or runs a query: Cypher's pure APOC functions call them
 * (check-cypher-sql-scope.sh reviews this file).
 */

#include "postgres.h"

#include "access/htup_details.h"
#include "catalog/pg_type.h"
#include "fmgr.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/jsonb.h"
#include "utils/lsyscache.h"
#include "utils/typcache.h"

#include "cypher_exec.h"

/* A float or an array of floats -- d of type typid, a base type -- as the
 * JSONB value it is written as; false for any other type. */
static bool
float_jsonb_value(Datum d, Oid typid, JsonbValue *out);

static Jsonb *
float_array_jsonb(ArrayType *arr)
{
    Oid         elem = ARR_ELEMTYPE(arr);
    int         ndim = ARR_NDIM(arr);
    int        *dims = ARR_DIMS(arr);
    int16       elmlen;
    bool        elmbyval;
    char        elmalign;
    Datum      *vals;
    bool       *nulls;
    int         n;
    int         k = 0;
    int         idx[MAXDIM];
    int         level = 0;
    JsonbParseState *st = NULL;
    JsonbValue *res;

    get_typlenbyvalalign(elem, &elmlen, &elmbyval, &elmalign);
    deconstruct_array(arr, elem, elmlen, elmbyval, elmalign, &vals, &nulls, &n);

    if (ndim == 0)
    {
        pushJsonbValue(&st, WJB_BEGIN_ARRAY, NULL);
        res = pushJsonbValue(&st, WJB_END_ARRAY, NULL);
        return JsonbValueToJsonb(res);
    }

    /* walk the dimensions as nested arrays, the last one holding elements */
    memset(idx, 0, sizeof(idx));
    pushJsonbValue(&st, WJB_BEGIN_ARRAY, NULL);
    for (;;)
    {
        if (level < ndim - 1)
        {
            if (idx[level] < dims[level])
            {
                pushJsonbValue(&st, WJB_BEGIN_ARRAY, NULL);
                level++;
                idx[level] = 0;
                continue;
            }
        }
        else
        {
            while (idx[level] < dims[level])
            {
                JsonbValue  jv;

                if (nulls[k])
                    jv.type = jbvNull;
                else
                    (void) float_jsonb_value(vals[k], elem, &jv);
                pushJsonbValue(&st, WJB_ELEM, &jv);
                k++;
                idx[level]++;
            }
        }
        /* this level is done: close it and step its parent */
        res = pushJsonbValue(&st, WJB_END_ARRAY, NULL);
        if (level == 0)
            break;
        level--;
        idx[level]++;
    }
    return JsonbValueToJsonb(res);
}

static bool
float_jsonb_value(Datum d, Oid typid, JsonbValue *out)
{
    check_stack_depth();

    switch (typid)
    {
        case FLOAT8OID:
            out->type = jbvNumeric;
            out->val.numeric = cypher_float_numeric(DatumGetFloat8(d));
            return true;
        case FLOAT4OID:
            out->type = jbvNumeric;
            out->val.numeric = cypher_float4_numeric(DatumGetFloat4(d));
            return true;
        case FLOAT8ARRAYOID:
        case FLOAT4ARRAYOID:
        {
            Jsonb      *jb = float_array_jsonb(DatumGetArrayTypeP(d));

            out->type = jbvBinary;
            out->val.binary.data = &jb->root;
            out->val.binary.len = VARSIZE(jb) - VARHDRSZ;
            return true;
        }
        default:
            return false;
    }
}

PG_FUNCTION_INFO_V1(pdb_float_jsonb);
Datum
pdb_float_jsonb(PG_FUNCTION_ARGS)
{
    PG_RETURN_DATUM(cypher_make_jsonb_float(PG_GETARG_FLOAT8(0)));
}

PG_FUNCTION_INFO_V1(pdb_float4_jsonb);
Datum
pdb_float4_jsonb(PG_FUNCTION_ARGS)
{
    PG_RETURN_DATUM(cypher_make_jsonb_float4(PG_GETARG_FLOAT4(0)));
}

/* float8[] or real[] */
PG_FUNCTION_INFO_V1(pdb_float_array_jsonb);
Datum
pdb_float_array_jsonb(PG_FUNCTION_ARGS)
{
    PG_RETURN_JSONB_P(float_array_jsonb(PG_GETARG_ARRAYTYPE_P(0)));
}

/* A row: its float and float-array columns (domains over them included)
 * written as above, every other column as row_to_json writes it. */
PG_FUNCTION_INFO_V1(pdb_row_jsonb);
Datum
pdb_row_jsonb(PG_FUNCTION_ARGS)
{
    HeapTupleHeader rec = PG_GETARG_HEAPTUPLEHEADER(0);
    TupleDesc   tupdesc = lookup_rowtype_tupdesc(HeapTupleHeaderGetTypeId(rec),
                                                 HeapTupleHeaderGetTypMod(rec));
    HeapTupleData tuple;
    Jsonb      *plain;
    JsonbParseState *st = NULL;
    JsonbValue *res;
    int         i;

    tuple.t_len = HeapTupleHeaderGetDatumLength(rec);
    ItemPointerSetInvalid(&tuple.t_self);
    tuple.t_tableOid = InvalidOid;
    tuple.t_data = rec;

    plain = DatumGetJsonbP(DirectFunctionCall1(jsonb_in,
                CStringGetDatum(TextDatumGetCString(
                    DirectFunctionCall1(row_to_json, PointerGetDatum(rec))))));

    pushJsonbValue(&st, WJB_BEGIN_OBJECT, NULL);
    for (i = 0; i < tupdesc->natts; i++)
    {
        Form_pg_attribute att = TupleDescAttr(tupdesc, i);
        const char *name = NameStr(att->attname);
        JsonbValue  key;
        JsonbValue  val;
        JsonbValue *found;
        Datum       d;
        bool        isnull;

        if (att->attisdropped)
            continue;
        key.type = jbvString;
        key.val.string.val = (char *) name;
        key.val.string.len = strlen(name);
        pushJsonbValue(&st, WJB_KEY, &key);

        d = heap_getattr(&tuple, i + 1, tupdesc, &isnull);
        if (!isnull && float_jsonb_value(d, getBaseType(att->atttypid), &val))
        {
            pushJsonbValue(&st, WJB_VALUE, &val);
            continue;
        }
        found = getKeyJsonValueFromContainer(&plain->root, name, strlen(name), NULL);
        if (found == NULL)
        {
            val.type = jbvNull;
            found = &val;
        }
        pushJsonbValue(&st, WJB_VALUE, found);
    }
    res = pushJsonbValue(&st, WJB_END_OBJECT, NULL);
    ReleaseTupleDesc(tupdesc);
    PG_RETURN_JSONB_P(JsonbValueToJsonb(res));
}
