/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_udf.c - user-defined Cypher functions (UDFs)
 *
 * Provides:
 *   pdb_register_cypher_function(name, body, param_count, description)
 *   cypher_call_udf(name, args, arg_nulls, nargs) - internal dispatch for UDF calls
 *
 * Dropping and listing user functions are plain SQL over pdb_cypher_udfs,
 * defined beside the registrar in sql/modules/utilities/core.sql.
 *
 * A UDF body is one Cypher expression that names its arguments $1, $2, ...
 * At call time the arguments are packed into a JSONB params object, the
 * body is parsed as an expression, and cypher_eval_expr evaluates it
 * directly; no plan is built for the call itself.
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "executor/spi.h"
#include "utils/datum.h"
#include "utils/builtins.h"
#include "utils/jsonb.h"
#include "utils/memutils.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"

#include "cypher_ast.h"
#include "cypher_plan.h"
#include "cypher_exec.h"
#include "plexaridb.h"

#include <string.h>
#include <ctype.h>

/* From cypher_parser.c */
extern CypherAstNode *cypher_parse(const char *query, int query_len,
                                    MemoryContext ctx, char **error_msg);

/* Copy a string read from an SPI result into the current memory context. */
static char *
SPI_copy_string(const char *str)
{
    if (str == NULL)
        return NULL;
    return pstrdup(str);
}

/* ============================================================================
 * SQL-Callable Functions
 * ============================================================================ */

/*
 * udf_name_valid -- is the name two or more identifiers joined by dots?
 *
 * Cypher's own functions live in the root namespace (an undotted name), and
 * the query analyzer refuses an undotted name it does not know before a
 * user function could be looked up, so an undotted user function could be
 * registered but never called.  Neo4j refuses such a name at registration
 * for the same reason, and so does this.  Each identifier is an ASCII
 * letter or underscore followed by ASCII letters, digits or underscores;
 * the test is by byte range, not ctype, so the server's locale cannot
 * admit other bytes.
 */
#define UDF_NAME_START(c) (((c) >= 'A' && (c) <= 'Z') || ((c) >= 'a' && (c) <= 'z') || (c) == '_')
#define UDF_NAME_PART(c)  (UDF_NAME_START(c) || ((c) >= '0' && (c) <= '9'))

static bool
udf_name_valid(const char *name)
{
    const char *p = name;
    int         parts = 0;

    for (;;)
    {
        if (!UDF_NAME_START(*p))
            return false;
        p++;
        while (UDF_NAME_PART(*p))
            p++;
        parts++;
        if (*p == '\0')
            return parts >= 2;
        if (*p != '.')
            return false;
        p++;
    }
}

PG_FUNCTION_INFO_V1(pdb_register_cypher_function);

/*
 * pdb_register_cypher_function(func_name, body, param_count, description)
 *
 * Validates that:
 *  - func_name is two or more identifiers joined by dots (udf_name_valid)
 *  - param_count >= 0
 *  - body parses as a Cypher expression
 *
 * Then inserts or updates the function's row in pdb_cypher_udfs.
 */
Datum
pdb_register_cypher_function(PG_FUNCTION_ARGS)
{
    text       *name_text;
    text       *body_text;
    int         param_count;
    char       *func_name;
    char       *body;
    char       *desc = NULL;
    int         ret;
    CypherAstNode  *ast;
    char           *error_msg;
    MemoryContext    parse_ctx;

    if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
        ereport(ERROR,
                (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                 errmsg("func_name and body cannot be NULL")));

    name_text = PG_GETARG_TEXT_PP(0);
    body_text = PG_GETARG_TEXT_PP(1);
    func_name = text_to_cstring(name_text);
    body = text_to_cstring(body_text);

    param_count = PG_ARGISNULL(2) ? 0 : PG_GETARG_INT32(2);
    if (!PG_ARGISNULL(3))
        desc = text_to_cstring(PG_GETARG_TEXT_PP(3));

    if (!udf_name_valid(func_name))
    {
        /*
         * The refused name is echoed only when it is short printable ASCII,
         * so a name cannot put control characters or a flood of text into
         * the server log.
         */
        const char *shown = func_name;
        const char *q;

        for (q = func_name; *q; q++)
            if (*q < 0x20 || *q > 0x7e)
                break;
        if (*q != '\0' || q - func_name > 128)
            shown = "(name not shown)";

        /*
         * A name with no dot gets Neo4j's reason, as Neo4j words it, and a
         * namespaced example when the name itself is a valid identifier.
         */
        if (strchr(func_name, '.') == NULL)
        {
            char   *example = psprintf("my.%s", func_name);

            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("cannot register Cypher function \"%s\": it is not allowed to define functions in the root namespace",
                            shown),
                     udf_name_valid(example)
                     ? errhint("Name it with a namespace, such as \"%s\".", example)
                     : errdetail("A name is two or more identifiers joined by dots, each an ASCII letter or underscore followed by ASCII letters, digits or underscores.")));
        }
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("cannot register Cypher function \"%s\": a name is two or more identifiers joined by dots",
                        shown),
                 errdetail("Each identifier is an ASCII letter or underscore followed by ASCII letters, digits or underscores.")));
    }

    if (param_count < 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("param_count must be >= 0")));

    /* The body must parse as a Cypher expression. */
    {
        extern CypherAstNode *cypher_parse_expression(const char *expr_text,
                                                       int expr_len,
                                                       MemoryContext ctx,
                                                       char **error_msg);

        parse_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                           "UDF Validate",
                                           ALLOCSET_DEFAULT_SIZES);
        error_msg = NULL;
        ast = cypher_parse_expression(body, strlen(body), parse_ctx, &error_msg);

        if (ast == NULL)
        {
            /* The message lives in parse_ctx: copy it before the delete. */
            char *parse_error = pstrdup(error_msg ? error_msg : "parse error");

            MemoryContextDelete(parse_ctx);
            ereport(ERROR,
                    (errcode(ERRCODE_SYNTAX_ERROR),
                     errmsg("invalid Cypher expression in function body: %s",
                            parse_error)));
        }
        MemoryContextDelete(parse_ctx);
    }

    /* Insert the function, or replace an existing one of the same name. */
    {
        /* The table is named with its schema, whatever the search path. */
        char   *upsert_sql = psprintf(
            "INSERT INTO %s (func_name, body, param_count, description) "
            "VALUES ($1, $2, $3, $4) "
            "ON CONFLICT (func_name) DO UPDATE "
            "SET body = EXCLUDED.body, param_count = EXCLUDED.param_count, "
            "description = EXCLUDED.description, created_at = NOW()",
            pdb_ext_qualified("pdb_cypher_udfs"));
        Oid     argtypes[4] = {TEXTOID, TEXTOID, INT4OID, TEXTOID};
        Datum   values[4];
        char    nulls_arr[4] = {' ', ' ', ' ', ' '};

        if (SPI_connect() != SPI_OK_CONNECT)
            ereport(ERROR, (errmsg("SPI_connect failed")));

        values[0] = CStringGetTextDatum(func_name);
        values[1] = CStringGetTextDatum(body);
        values[2] = Int32GetDatum(param_count);
        if (desc)
            values[3] = CStringGetTextDatum(desc);
        else
            nulls_arr[3] = 'n';

        ret = SPI_execute_with_args(upsert_sql, 4, argtypes, values, nulls_arr,
                                     false, 0);
        if (ret != SPI_OK_INSERT)
        {
            SPI_finish();
            ereport(ERROR, (errmsg("failed to register Cypher function '%s'",
                                    func_name)));
        }

        SPI_finish();
    }

    PG_RETURN_VOID();
}

/* ============================================================================
 * UDF Dispatch — Called from cypher_call_func() when built-in lookup fails
 *
 * Looks up the UDF body in pdb_cypher_udfs by the name exactly as called,
 * parses it as an expression, builds a JSONB params object mapping
 * "1" -> arg1, "2" -> arg2 and so on, and evaluates it directly with
 * cypher_eval_expr.
 * ============================================================================ */

/* From cypher_parser.c */
extern CypherAstNode *cypher_parse_expression(const char *expr_text, int expr_len,
                                               MemoryContext ctx, char **error_msg);

/*
 * cypher_call_udf - attempt to call a user-defined function.
 *
 * Returns true and sets *result when a UDF of that name exists, false when
 * none does.  Raises when the argument count differs from the registered
 * one or the body does not parse.  On false the caller (cypher_call_func)
 * goes on to its remaining lookups and finally reports an unknown function.
 */
bool
cypher_call_udf(const char *func_name, Datum *args, bool *arg_nulls,
                int nargs, Datum *result)
{
    int             ret;
    bool            found = false;
    char           *body = NULL;
    int             param_count = 0;

    /*
     * Look up the function through SPI.  The statement that calls it is
     * already connected to SPI (pdb_cypher connected it), so this runs
     * without connecting again.
     */
    {
        Oid     argtypes[1] = {TEXTOID};
        Datum   values[1];

        values[0] = CStringGetTextDatum(func_name);

        /* The body is read as the registry's owner, by its exact name: the
         * tenant grant withholds the bodies, and a function the session may
         * call is still found.  The body runs as the caller, under the
         * caller's scope. */
        ret = pdb_read_as_owner("pdb_cypher_udfs",
            psprintf("SELECT body, param_count FROM %s WHERE func_name = $1",
                     pdb_ext_qualified("pdb_cypher_udfs")),
            1, argtypes, values, 1);

        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            bool    isnull;
            Datum   d;

            d = SPI_getbinval(SPI_tuptable->vals[0],
                              SPI_tuptable->tupdesc, 1, &isnull);
            if (!isnull)
                body = SPI_copy_string(TextDatumGetCString(d));

            d = SPI_getbinval(SPI_tuptable->vals[0],
                              SPI_tuptable->tupdesc, 2, &isnull);
            if (!isnull)
                param_count = DatumGetInt32(d);

            found = true;
        }
    }

    if (!found || body == NULL)
        return false;

    /* Validate argument count */
    if (nargs != param_count)
        ereport(ERROR,
                (errcode(ERRCODE_WRONG_OBJECT_TYPE),
                 errmsg("cypher: function '%s' expects %d arguments, got %d",
                        func_name, param_count, nargs)));

    /* Build the params, parse the body as an expression, evaluate it. */
    {
        MemoryContext    parse_ctx;
        CypherAstNode   *expr_ast;
        char            *error_msg;
        CypherExecContext ectx;
        CypherExecRow    dummy_row;
        CypherVarTable   empty_vars;
        Datum            params_datum;
        JsonbParseState *jstate = NULL;
        JsonbValue      *jresult_val;
        JsonbValue       kv;
        int              i;

        /* Build JSONB params: {"1": arg1, "2": arg2, ...} */
        pushJsonbValue(&jstate, WJB_BEGIN_OBJECT, NULL);
        for (i = 0; i < nargs; i++)
        {
            char *keystr;

            keystr = psprintf("%d", i + 1);

            kv.type = jbvString;
            kv.val.string.val = keystr;
            kv.val.string.len = strlen(keystr);
            pushJsonbValue(&jstate, WJB_KEY, &kv);

            if (arg_nulls[i])
            {
                kv.type = jbvNull;
                pushJsonbValue(&jstate, WJB_VALUE, &kv);
            }
            else
            {
                /* args[i] is a JSONB Datum: a scalar is unwrapped from
                 * its one-element root, anything else is pushed whole. */
                Jsonb *arg_jb = DatumGetJsonbP(args[i]);
                if (JB_ROOT_IS_SCALAR(arg_jb))
                {
                    JsonbValue      scalar;
                    JsonbIterator  *it;
                    JsonbIteratorToken tok;

                    it = JsonbIteratorInit(&arg_jb->root);
                    tok = JsonbIteratorNext(&it, &scalar, true);
                    (void) tok;
                    tok = JsonbIteratorNext(&it, &scalar, true);
                    (void) tok;
                    pushJsonbValue(&jstate, WJB_VALUE, &scalar);
                }
                else
                {
                    kv.type = jbvBinary;
                    kv.val.binary.data = &arg_jb->root;
                    kv.val.binary.len = VARSIZE(arg_jb) - VARHDRSZ;
                    pushJsonbValue(&jstate, WJB_VALUE, &kv);
                }
            }
        }
        jresult_val = pushJsonbValue(&jstate, WJB_END_OBJECT, NULL);
        params_datum = JsonbPGetDatum(JsonbValueToJsonb(jresult_val));

        /* Parse the body as an expression */
        parse_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                           "UDF Parse",
                                           ALLOCSET_SMALL_SIZES);
        error_msg = NULL;
        expr_ast = cypher_parse_expression(body, strlen(body),
                                            parse_ctx, &error_msg);
        if (expr_ast == NULL)
        {
            /* The message lives in parse_ctx: copy it before the delete. */
            char *parse_error = pstrdup(error_msg ? error_msg : "unknown");

            MemoryContextDelete(parse_ctx);
            ereport(ERROR,
                    (errcode(ERRCODE_SYNTAX_ERROR),
                     errmsg("cypher UDF '%s': parse error: %s",
                            func_name, parse_error)));
        }

        /* An execution context with the arguments as params, under the
         * session's scope: a subquery in the body runs a plan under it. */
        cypher_var_table_init(&empty_vars);
        memset(&dummy_row, 0, sizeof(dummy_row));
        cypher_exec_context_init(&ectx, &empty_vars, CurrentMemoryContext,
                                 params_datum, false, false);

        /* Evaluate the expression directly.  A literal evaluates to the
         * value the parser stored in its node, which lives in parse_ctx, so
         * the result is copied out before that context is deleted. */
        *result = cypher_eval_expr(expr_ast, &dummy_row, &ectx);
        if (DatumGetPointer(*result) != NULL)
            *result = datumCopy(*result, false, -1);

        MemoryContextDelete(parse_ctx);
        pfree(body);
    }

    return true;
}
