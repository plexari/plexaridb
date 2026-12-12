/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * apoc_do.c - APOC conditional execution functions (C implementations)
 *
 * Implements:
 * - apoc.do.when: Execute if_query or else_query based on condition
 * - apoc.do.case: Multi-branch conditional execution
 *
 * Note: RETURNS TABLE (value JSONB) with a single column is treated as
 * SETOF JSONB by PostgreSQL (TYPEFUNC_SCALAR), so the JSONB datum is
 * returned directly via SRF_RETURN_NEXT, not wrapped in heap_form_tuple.
 */

#include "postgres.h"
#include "miscadmin.h"
#include "funcapi.h"
#include "fmgr.h"
#include "executor/spi.h"
#include "utils/builtins.h"
#include "utils/jsonb.h"
#include "utils/lsyscache.h"
#include "plexaridb.h"   /* pdb_refuse_sql_text_under_scope */
#include "pdb_args.h"

PG_FUNCTION_INFO_V1(apoc_do_when);
PG_FUNCTION_INFO_V1(apoc_do_case);

/*
 * Execute a query via SPI and return results as JSON text strings.
 * Wraps the query in row_to_json() so PostgreSQL handles type conversion.
 * Strings are allocated in result_ctx so they survive SPI_finish().
 */
static void
exec_query_to_json_strs(const char *query_str, char ***out_strs, int *out_count,
                        MemoryContext result_ctx)
{
    int ret;
    int i;
    MemoryContext old;
    StringInfoData wrapped;

    *out_count = 0;
    *out_strs = NULL;

    if (!query_str || query_str[0] == '\0')
        return;

    /* Wrap query so each row comes back as a JSON text string.
     * Use a CTE instead of a subquery so DML (INSERT/UPDATE/DELETE
     * with RETURNING) works in addition to plain SELECTs. */
    initStringInfo(&wrapped);
    appendStringInfo(&wrapped,
        "WITH t AS (%s) SELECT row_to_json(t)::TEXT AS _jval FROM t",
        query_str);

    ret = SPI_execute(wrapped.data, false, 0);
    pfree(wrapped.data);

    if (ret < 0)
        return;

    if (SPI_processed == 0)
        return;

    /* Copy JSON strings to result_ctx */
    {
        int total = (int)SPI_processed;
        char **strs;

        old = MemoryContextSwitchTo(result_ctx);
        strs = palloc_extended(sizeof(char *) * total, MCXT_ALLOC_HUGE);
        MemoryContextSwitchTo(old);

        for (i = 0; i < total; i++) {
            char *val = SPI_getvalue(SPI_tuptable->vals[i],
                                     SPI_tuptable->tupdesc, 1);
            old = MemoryContextSwitchTo(result_ctx);
            strs[i] = pstrdup(val ? val : "{}");
            MemoryContextSwitchTo(old);
        }

        *out_strs = strs;
        *out_count = total;
    }
}

/* SRF state for do functions - stores JSON strings, converts per-call */
typedef struct DoState {
    char  **json_strs;
    int     count;
    int     current;
} DoState;

/*
 * apoc_do_when(condition, if_query, else_query, params)
 * RETURNS TABLE (value JSONB)
 */
Datum
apoc_do_when(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "condition", 1, "if_query");
    FuncCallContext *funcctx;
    DoState *state;

    pdb_refuse_sql_text_under_scope("apoc.do.when");
    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        bool condition = PG_GETARG_BOOL(0);
        char *if_query = text_to_cstring(PG_GETARG_TEXT_PP(1));
        char *else_query = PG_ARGISNULL(2) ? "" : text_to_cstring(PG_GETARG_TEXT_PP(2));
        const char *chosen_query;
        char **strs = NULL;
        int count = 0;

        funcctx = SRF_FIRSTCALL_INIT();

        chosen_query = condition ? if_query : else_query;

        /* Do all SPI work first, collecting JSON strings into multi_call ctx */
        SPI_connect();
        exec_query_to_json_strs(chosen_query, &strs, &count,
                                funcctx->multi_call_memory_ctx);
        SPI_finish();

        /* Now set up SRF state in multi_call_memory_ctx */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = palloc(sizeof(DoState));
        state->json_strs = strs;
        state->count = count;
        state->current = 0;

        funcctx->user_fctx = state;
        funcctx->max_calls = count;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (DoState *) funcctx->user_fctx;

    if (state->current < state->count) {
        Datum result;
        Oid typinput, typioparam;

        /* Convert JSON string to JSONB in per-call context */
        getTypeInputInfo(JSONBOID, &typinput, &typioparam);
        result = OidInputFunctionCall(typinput,
                     state->json_strs[state->current],
                     typioparam, -1);
        state->current++;

        /* RETURNS TABLE with single column is TYPEFUNC_SCALAR: return datum directly */
        SRF_RETURN_NEXT(funcctx, result);
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * apoc_do_case(conditionals, else_query, params)
 * RETURNS TABLE (value JSONB)
 *
 * conditionals is a JSONB array of [condition_query, action_query] pairs.
 * Evaluates condition queries in order, executes the first that returns true.
 */
Datum
apoc_do_case(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "conditionals");
    FuncCallContext *funcctx;
    DoState *state;

    pdb_refuse_sql_text_under_scope("apoc.do.case");
    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        Jsonb *conditionals = PG_GETARG_JSONB_P(0);
        char *else_query = PG_ARGISNULL(1) ? "" : text_to_cstring(PG_GETARG_TEXT_PP(1));
        JsonbIterator *it;
        JsonbIteratorToken tok;
        JsonbValue val;
        const char *chosen_query = else_query;
        char **strs = NULL;
        int count = 0;

        funcctx = SRF_FIRSTCALL_INIT();

        SPI_connect();

        /* Parse conditionals array: [[cond1, action1], [cond2, action2], ...] */
        if (JsonContainerIsArray(&conditionals->root)) {
            it = JsonbIteratorInit(&conditionals->root);
            tok = JsonbIteratorNext(&it, &val, false); /* WJB_BEGIN_ARRAY */

            while ((tok = JsonbIteratorNext(&it, &val, false)) != WJB_END_ARRAY) {
                CHECK_FOR_INTERRUPTS();
                if (tok == WJB_BEGIN_ARRAY) {
                    /* Read condition string */
                    JsonbValue cond_val, action_val;
                    int ret;
                    char *cond_str;

                    tok = JsonbIteratorNext(&it, &cond_val, true);
                    if (tok != WJB_ELEM || cond_val.type != jbvString)
                        goto skip_pair;

                    /* Read action string */
                    tok = JsonbIteratorNext(&it, &action_val, true);
                    if (tok != WJB_ELEM || action_val.type != jbvString)
                        goto skip_pair;

                    /* Evaluate condition */
                    cond_str = pnstrdup(cond_val.val.string.val,
                                        cond_val.val.string.len);
                    ret = SPI_execute(cond_str, true, 1);

                    if (ret == SPI_OK_SELECT && SPI_processed > 0) {
                        chosen_query = pnstrdup(action_val.val.string.val,
                                                 action_val.val.string.len);
                        /* Skip to end of conditionals */
                        while (tok != WJB_END_ARRAY && tok != WJB_DONE)
                            tok = JsonbIteratorNext(&it, &val, true);
                        goto execute;
                    }

                skip_pair:
                    /* Skip to end of inner array */
                    while (tok != WJB_END_ARRAY && tok != WJB_DONE)
                        tok = JsonbIteratorNext(&it, &val, true);
                }
            }
        }

    execute:
        exec_query_to_json_strs(chosen_query, &strs, &count,
                                funcctx->multi_call_memory_ctx);
        SPI_finish();

        /* Set up SRF state in multi_call_memory_ctx */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = palloc(sizeof(DoState));
        state->json_strs = strs;
        state->count = count;
        state->current = 0;

        funcctx->user_fctx = state;
        funcctx->max_calls = count;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (DoState *) funcctx->user_fctx;

    if (state->current < state->count) {
        Datum result;
        Oid typinput, typioparam;

        /* Convert JSON string to JSONB in per-call context */
        getTypeInputInfo(JSONBOID, &typinput, &typioparam);
        result = OidInputFunctionCall(typinput,
                     state->json_strs[state->current],
                     typioparam, -1);
        state->current++;

        /* RETURNS TABLE with single column is TYPEFUNC_SCALAR: return datum directly */
        SRF_RETURN_NEXT(funcctx, result);
    }

    SRF_RETURN_DONE(funcctx);
}
