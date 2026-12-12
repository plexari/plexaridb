/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * apoc_coll.c - APOC collection functions (C implementations)
 *
 * Implements apoc.coll.flatten - recursive JSONB array flattening.
 */

#include "postgres.h"
#include "miscadmin.h"
#include "fmgr.h"
#include "utils/jsonb.h"

PG_FUNCTION_INFO_V1(apoc_coll_flatten);

/*
 * Recursively flatten a JSONB array.
 * depth = -1 means unlimited depth.
 */
static void
flatten_array(JsonbValue *arr, JsonbParseState **state, int depth)
{
    JsonbIterator *it;
    JsonbIteratorToken tok;
    JsonbValue val;

    /* Each nesting level costs one stack frame, so a deeply nested array
     * raises an ordinary error at the stack limit instead of crashing. */
    check_stack_depth();

    if (arr->type != jbvBinary)
        return;

    it = JsonbIteratorInit(arr->val.binary.data);

    tok = JsonbIteratorNext(&it, &val, true);
    if (tok != WJB_BEGIN_ARRAY)
        return;

    while ((tok = JsonbIteratorNext(&it, &val, true)) != WJB_END_ARRAY) {
        CHECK_FOR_INTERRUPTS();
        if (tok == WJB_ELEM) {
            if (depth != 0 && val.type == jbvBinary) {
                /* Check if inner value is an array */
                JsonbContainer *jc = val.val.binary.data;
                if (JsonContainerIsArray(jc)) {
                    flatten_array(&val, state, depth > 0 ? depth - 1 : -1);
                    continue;
                }
            }
            (void) pushJsonbValue(state, WJB_ELEM, &val);
        }
    }
}

/*
 * apoc_coll_flatten(arr JSONB, depth INTEGER DEFAULT -1) RETURNS JSONB
 *
 * Recursively flattens nested arrays up to the given depth.
 * depth = -1 means fully flatten.
 */
Datum
apoc_coll_flatten(PG_FUNCTION_ARGS)
{
    Jsonb *jb = PG_GETARG_JSONB_P(0);
    int depth = PG_GETARG_INT32(1);
    JsonbParseState *state = NULL;
    JsonbValue *result;
    JsonbValue root_val;

    /* Must be an array */
    if (!JsonContainerIsArray(&jb->root)) {
        PG_RETURN_JSONB_P(jb);
    }

    /* Wrap in a JsonbValue for recursive helper */
    root_val.type = jbvBinary;
    root_val.val.binary.data = &jb->root;
    root_val.val.binary.len = VARSIZE(jb) - VARHDRSZ;

    (void) pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);
    flatten_array(&root_val, &state, depth);
    result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);

    PG_RETURN_JSONB_P(JsonbValueToJsonb(result));
}
