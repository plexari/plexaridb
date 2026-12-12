/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * apoc_map.c - APOC map functions (C implementations)
 *
 * Implements:
 * - apoc.map.fromPairs: [[k,v],...] -> {k:v,...}
 * - apoc.map.fromLists: [k,...] + [v,...] -> {k:v,...}
 */

#include "postgres.h"
#include "miscadmin.h"
#include "fmgr.h"
#include "utils/jsonb.h"
#include "utils/fmgrprotos.h"

PG_FUNCTION_INFO_V1(apoc_map_frompairs);
PG_FUNCTION_INFO_V1(apoc_map_fromlists);

/*
 * apoc_map_frompairs(pairs JSONB) RETURNS JSONB
 *
 * Converts [[key1, val1], [key2, val2], ...] into {key1: val1, key2: val2, ...}
 */
Datum
apoc_map_frompairs(PG_FUNCTION_ARGS)
{
    Jsonb *jb = PG_GETARG_JSONB_P(0);
    JsonbIterator *outer_it;
    JsonbIteratorToken tok;
    JsonbValue val;
    JsonbParseState *state = NULL;
    JsonbValue *result;

    if (!JsonContainerIsArray(&jb->root))
        ereport(ERROR, (errmsg("apoc_map_frompairs: argument must be an array")));

    (void) pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);

    outer_it = JsonbIteratorInit(&jb->root);
    tok = JsonbIteratorNext(&outer_it, &val, false); /* WJB_BEGIN_ARRAY */

    while ((tok = JsonbIteratorNext(&outer_it, &val, false)) != WJB_END_ARRAY) {
        CHECK_FOR_INTERRUPTS();
        if (tok == WJB_BEGIN_ARRAY) {
            /* Read key */
            JsonbValue key_val, val_val;
            tok = JsonbIteratorNext(&outer_it, &key_val, true);
            if (tok != WJB_ELEM)
                continue;

            /* Read value */
            tok = JsonbIteratorNext(&outer_it, &val_val, true);
            if (tok != WJB_ELEM) {
                /* Skip to end of inner array */
                while (tok != WJB_END_ARRAY && tok != WJB_DONE)
                    tok = JsonbIteratorNext(&outer_it, &val_val, true);
                continue;
            }

            /* Convert key to string */
            if (key_val.type == jbvString) {
                (void) pushJsonbValue(&state, WJB_KEY, &key_val);
                (void) pushJsonbValue(&state, WJB_VALUE, &val_val);
            } else if (key_val.type == jbvNumeric) {
                /* Numeric key: convert to string */
                char *str = DatumGetCString(DirectFunctionCall1(numeric_out,
                    NumericGetDatum(key_val.val.numeric)));
                key_val.type = jbvString;
                key_val.val.string.len = strlen(str);
                key_val.val.string.val = str;
                (void) pushJsonbValue(&state, WJB_KEY, &key_val);
                (void) pushJsonbValue(&state, WJB_VALUE, &val_val);
            }

            /* Skip remaining elements and end of inner array */
            while (tok != WJB_END_ARRAY && tok != WJB_DONE)
                tok = JsonbIteratorNext(&outer_it, &val_val, true);
        }
    }

    result = pushJsonbValue(&state, WJB_END_OBJECT, NULL);
    PG_RETURN_JSONB_P(JsonbValueToJsonb(result));
}

/*
 * apoc_map_fromlists(keys JSONB, vals JSONB) RETURNS JSONB
 *
 * Converts [key1, key2, ...] + [val1, val2, ...] into {key1: val1, key2: val2, ...}
 */
Datum
apoc_map_fromlists(PG_FUNCTION_ARGS)
{
    Jsonb *keys_jb = PG_GETARG_JSONB_P(0);
    Jsonb *vals_jb = PG_GETARG_JSONB_P(1);
    JsonbIterator *keys_it, *vals_it;
    JsonbIteratorToken ktok, vtok;
    JsonbValue kval, vval;
    JsonbParseState *state = NULL;
    JsonbValue *result;

    if (!JsonContainerIsArray(&keys_jb->root))
        ereport(ERROR, (errmsg("apoc_map_fromlists: keys must be an array")));
    if (!JsonContainerIsArray(&vals_jb->root))
        ereport(ERROR, (errmsg("apoc_map_fromlists: values must be an array")));

    (void) pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);

    keys_it = JsonbIteratorInit(&keys_jb->root);
    vals_it = JsonbIteratorInit(&vals_jb->root);

    /* Skip BEGIN_ARRAY */
    JsonbIteratorNext(&keys_it, &kval, true);
    JsonbIteratorNext(&vals_it, &vval, true);

    while (true) {
        ktok = JsonbIteratorNext(&keys_it, &kval, true);
        vtok = JsonbIteratorNext(&vals_it, &vval, true);

        if (ktok != WJB_ELEM || vtok != WJB_ELEM)
            break;

        /* Key must be a string */
        if (kval.type == jbvString) {
            (void) pushJsonbValue(&state, WJB_KEY, &kval);
            (void) pushJsonbValue(&state, WJB_VALUE, &vval);
        } else if (kval.type == jbvNumeric) {
            char *str = DatumGetCString(DirectFunctionCall1(numeric_out,
                NumericGetDatum(kval.val.numeric)));
            kval.type = jbvString;
            kval.val.string.len = strlen(str);
            kval.val.string.val = str;
            (void) pushJsonbValue(&state, WJB_KEY, &kval);
            (void) pushJsonbValue(&state, WJB_VALUE, &vval);
        }
    }

    result = pushJsonbValue(&state, WJB_END_OBJECT, NULL);
    PG_RETURN_JSONB_P(JsonbValueToJsonb(result));
}
