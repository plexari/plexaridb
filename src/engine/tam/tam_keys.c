/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * tam_keys.c - one key of a store-backed node's properties, read from its
 * column
 *
 * `properties ->> 'k'` and `properties -> 'k'` on a node table's row are
 * the reads the SQL workload and the Cypher emitters make, and each one
 * costs the row's whole container assembled from the typed columns and
 * the payload record.  A planner hook rewrites, in the query tree before
 * planning, such an operator whose left operand is the properties column
 * of a store-backed node relation and whose right operand is a constant
 * key into pdb_node_key_scan_text / pdb_node_key_scan(node_id, 'k',
 * <token>).  Those readers answer from the node's typed column when the
 * node is in the base, the column holds the key, and the node is not a
 * touched node; otherwise they answer from the row the access method
 * would return.  Both give the same value.
 * After the rewrite the query no longer names the properties column, and
 * the node kind's row builder (tam_columns.c) skips the assembly.
 *
 * A rewritten call reads the property of the row its scan produced: the
 * id is that same range-table entry's node_id, and row security's quals on
 * the row run first (the readers are not leakproof).  A call written in
 * SQL could pass any id, so the scan readers take a third argument of
 * pdb_scan_token, a type SQL cannot make a value of (its input raises, it
 * has no binary input, no cast, and USAGE is withheld): only this hook's
 * Const carries one, and a call written in SQL passes NULL, which the
 * STRICT readers answer with NULL.  pdb_node_key and pdb_node_key_text,
 * the readers by any id, refuse under row security like every store
 * reader.
 *
 * Only SELECT query levels are rewritten, with their subqueries and
 * sublinks.  A data-modifying level -- a CTE's UPDATE, its WITH CHECK
 * quals, SET list and RETURNING, an ON CONFLICT or MERGE action -- reads
 * the row as written, which the store does not hold yet.  Rewritten there,
 * row security's WITH CHECK would test the old value instead of the new
 * one.
 *
 * Not rewritten: containment (@>), the existence operators, path
 * operators, a key read through a variable, a Var of an outer query, and
 * a Var of a result relation or of ON CONFLICT's excluded row.
 *
 * Inside a row-security policy's quals a second pass goes one step
 * further: the rewritten read compared with = to a value that reads no
 * column becomes one boolean call, pdb_node_key_scan_eq.  A call on the
 * token has no statistics, so the planner would take PostgreSQL's 0.5%
 * default for the comparison, which a tenant policy makes on every row;
 * the call's support function estimates it as the comparison written,
 * properties -> 'k' = value, from whatever statistics the table has on
 * that expression.  Only policy quals are changed this way: the fast
 * paths and pushdowns match the read compared with a constant, and the
 * user's own quals keep that form.
 */
#include "postgres.h"
#include "access/table.h"
#include "miscadmin.h"
#include "catalog/namespace.h"
#include "catalog/pg_collation.h"
#include "catalog/pg_type.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "nodes/supportnodes.h"
#include "optimizer/optimizer.h"
#include "optimizer/pathnode.h"
#include "optimizer/plancat.h"
#include "optimizer/planner.h"
#include "parser/parse_func.h"
#include "parser/parse_oper.h"
#include "parser/parsetree.h"
#include "rewrite/rewriteManip.h"
#include "utils/guc.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/fmgrprotos.h"
#include "utils/jsonb.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"
#include "utils/syscache.h"

#include "plexaridb.h"

PG_FUNCTION_INFO_V1(pdb_node_key);
PG_FUNCTION_INFO_V1(pdb_node_key_text);
PG_FUNCTION_INFO_V1(pdb_node_key_scan);
PG_FUNCTION_INFO_V1(pdb_node_key_scan_text);
PG_FUNCTION_INFO_V1(pdb_scan_token_in);
PG_FUNCTION_INFO_V1(pdb_scan_token_out);
PG_FUNCTION_INFO_V1(pdb_node_key_scan_eq);
PG_FUNCTION_INFO_V1(pdb_node_key_scan_eq_support);
PG_FUNCTION_INFO_V1(pdb_node_key_scan_eq_setting);
PG_FUNCTION_INFO_V1(pdb_scope_key_eq);
PG_FUNCTION_INFO_V1(pdb_scope_key_eq_support);

/* The token's one value, as the hook's Const carries it.  Not a secret:
 * EXPLAIN VERBOSE shows it.  What SQL cannot do is make one. */
#define PDB_SCAN_TOKEN_VALUE    1

static Datum
node_key_jsonb(int64 node_id, text *key_text)
{
    char   *key = text_to_cstring(key_text);
    Jsonb  *out = graph_store_node_key_jsonb(node_id, key);

    pfree(key);
    return out == NULL ? (Datum) 0 : JsonbPGetDatum(out);
}

static Datum
node_key_text(int64 node_id, text *key_text)
{
    char   *key = text_to_cstring(key_text);
    text   *out = graph_store_node_key_text(node_id, key);

    pfree(key);
    return out == NULL ? (Datum) 0 : PointerGetDatum(out);
}

/* pdb_node_key(node_id, key): the key's value as jsonb (the -> operator)
 * for any node by id: NULL when the node or the key is absent, a jsonb
 * null when the value is null.  Refused under row security. */
Datum
pdb_node_key(PG_FUNCTION_ARGS)
{
    Datum   out;

    gs_refuse_under_row_security();
    out = node_key_jsonb(PG_GETARG_INT64(0), PG_GETARG_TEXT_PP(1));
    if (DatumGetPointer(out) == NULL)
        PG_RETURN_NULL();
    PG_RETURN_DATUM(out);
}

/* pdb_node_key_text(node_id, key): the same as text (the ->> operator); a
 * container as its JSON text.  Refused under row security. */
Datum
pdb_node_key_text(PG_FUNCTION_ARGS)
{
    Datum   out;

    gs_refuse_under_row_security();
    out = node_key_text(PG_GETARG_INT64(0), PG_GETARG_TEXT_PP(1));
    if (DatumGetPointer(out) == NULL)
        PG_RETURN_NULL();
    PG_RETURN_DATUM(out);
}

/* pdb_node_key_scan(node_id, key, token): the rewrite's target.  STRICT:
 * a call written in SQL can pass only a NULL token, and answers NULL. */
Datum
pdb_node_key_scan(PG_FUNCTION_ARGS)
{
    Datum   out = node_key_jsonb(PG_GETARG_INT64(0), PG_GETARG_TEXT_PP(1));

    if (DatumGetPointer(out) == NULL)
        PG_RETURN_NULL();
    PG_RETURN_DATUM(out);
}

/* pdb_node_key_scan_text(node_id, key, token): the same as text. */
Datum
pdb_node_key_scan_text(PG_FUNCTION_ARGS)
{
    Datum   out = node_key_text(PG_GETARG_INT64(0), PG_GETARG_TEXT_PP(1));

    if (DatumGetPointer(out) == NULL)
        PG_RETURN_NULL();
    PG_RETURN_DATUM(out);
}

/* pdb_node_key_scan_eq(node_id, key, token, value): whether the key's
 * value equals value, with jsonb's own equality (1 and 1.0 are equal).
 * STRICT like the readers; NULL when the node lacks the key, as = gives
 * for a NULL operand. */
Datum
pdb_node_key_scan_eq(PG_FUNCTION_ARGS)
{
    Datum   out = node_key_jsonb(PG_GETARG_INT64(0), PG_GETARG_TEXT_PP(1));

    if (DatumGetPointer(out) == NULL)
        PG_RETURN_NULL();
    PG_RETURN_DATUM(DirectFunctionCall2(jsonb_eq, out, PG_GETARG_DATUM(3)));
}

/* A string as jsonb, as to_jsonb(text) gives it: a string scalar of the
 * same bytes (text's output depends on no setting). */
static Jsonb *
key_text_jsonb(const char *str, int len)
{
    JsonbValue  jv;

    jv.type = jbvString;
    jv.val.string.val = unconstify(char *, str);
    jv.val.string.len = len;
    return JsonbValueToJsonb(&jv);
}

/* What one call site of pdb_node_key_scan_eq_setting keeps between rows:
 * the setting's name and value it last read, and that value as jsonb. */
typedef struct KeySettingCache
{
    text       *name;           /* the setting's name, as the call passes it */
    char       *setting;        /* its value when last read; NULL: none yet */
    Jsonb      *value;          /* to_jsonb(setting) */
} KeySettingCache;

/*
 * pdb_node_key_scan_eq_setting(node_id, key, token, name): the policy
 * pass's form of properties -> key = to_jsonb(current_setting(name,
 * true)).  Each row reads the setting as current_setting does, by the
 * same call (so its privilege check, an absent setting's NULL and an empty
 * one's '' are current_setting's), and compares it by content with the
 * value read for the row before: the jsonb is rebuilt only when it
 * differs.  The answer is the one the written comparison gives for each
 * row, a setting changed in the middle of a statement included.
 */
Datum
pdb_node_key_scan_eq_setting(PG_FUNCTION_ARGS)
{
    text           *name = PG_GETARG_TEXT_PP(3);
    KeySettingCache *c = (KeySettingCache *) fcinfo->flinfo->fn_extra;
    char           *cname;
    char           *now;
    Datum           out;

    if (c == NULL || VARSIZE_ANY_EXHDR(c->name) != VARSIZE_ANY_EXHDR(name) ||
        memcmp(VARDATA_ANY(c->name), VARDATA_ANY(name), VARSIZE_ANY_EXHDR(name)) != 0)
    {
        MemoryContext old = MemoryContextSwitchTo(fcinfo->flinfo->fn_mcxt);

        c = palloc0(sizeof(KeySettingCache));
        c->name = (text *) PG_DETOAST_DATUM_COPY(PG_GETARG_DATUM(3));
        MemoryContextSwitchTo(old);
        fcinfo->flinfo->fn_extra = c;
    }
    cname = text_to_cstring(name);
    now = GetConfigOptionByName(cname, NULL, true);
    pfree(cname);
    if (now == NULL)
        PG_RETURN_NULL();
    if (c->setting == NULL || strcmp(c->setting, now) != 0)
    {
        MemoryContext old = MemoryContextSwitchTo(fcinfo->flinfo->fn_mcxt);
        char       *keep = pstrdup(now);
        Jsonb      *value = key_text_jsonb(keep, (int) strlen(keep));

        MemoryContextSwitchTo(old);
        if (c->setting != NULL)
            pfree(c->setting);
        if (c->value != NULL)
            pfree(c->value);
        c->setting = keep;
        c->value = value;
    }
    pfree(now);
    out = node_key_jsonb(PG_GETARG_INT64(0), PG_GETARG_TEXT_PP(1));
    if (DatumGetPointer(out) == NULL)
        PG_RETURN_NULL();
    PG_RETURN_DATUM(DirectFunctionCall2(jsonb_eq, out, JsonbPGetDatum(c->value)));
}

/* pdb_scope_key_eq(a, b): jsonb's own equality, a = b.  The Cypher
 * engine writes its tenant filter with it rather than with = so that the
 * planner support below can estimate the filter; it admits and refuses
 * exactly the rows = would.  STRICT: a missing key gives NULL, as =
 * does. */
Datum
pdb_scope_key_eq(PG_FUNCTION_ARGS)
{
    PG_RETURN_DATUM(DirectFunctionCall2(jsonb_eq, PG_GETARG_DATUM(0),
                                        PG_GETARG_DATUM(1)));
}

/* pdb_scan_token's input: no text makes a token. */
Datum
pdb_scan_token_in(PG_FUNCTION_ARGS)
{
    ereport(ERROR,
            (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
             errmsg("pdb_scan_token has no input: only the planner makes one")));
    PG_RETURN_NULL();                   /* keep the compiler quiet */
}

/* pdb_scan_token's output, for EXPLAIN VERBOSE and plan dumps. */
Datum
pdb_scan_token_out(PG_FUNCTION_ARGS)
{
    PG_RETURN_CSTRING(pstrdup("planner"));
}

/* ---- the rewrite ------------------------------------------------------ */

static planner_hook_type prev_planner_hook = NULL;
static bool key_rewrite_enabled = true;      /* plexaridb.node_key_rewrite */

/* The number of planner runs in this backend.  Tests read it to check
 * that a repeated statement reuses its kept plans rather than planning
 * its SQL again. */
static int64 planner_runs = 0;

int64
pdb_planner_runs(void)
{
    return planner_runs;
}

/* The operators and functions, resolved once per backend by name and
 * checked against the catalog before each use (a re-created extension
 * gets new function OIDs). */
static Oid  op_arrow = InvalidOid;           /* jsonb -> text */
static Oid  op_arrow_text = InvalidOid;      /* jsonb ->> text */
static Oid  token_type = InvalidOid;         /* pdb_scan_token */
static Oid  fn_scan = InvalidOid;            /* pdb_node_key_scan(bigint, text, pdb_scan_token) */
static Oid  fn_scan_text = InvalidOid;       /* pdb_node_key_scan_text(...) */
static Oid  op_jsonb_eq = InvalidOid;        /* jsonb = jsonb */
static Oid  fn_scan_eq = InvalidOid;         /* pdb_node_key_scan_eq(..., jsonb) */
static Oid  fn_scope_unset = InvalidOid;     /* pdb_scope_unset(text) */
static Oid  fn_scan_eq_setting = InvalidOid; /* pdb_node_key_scan_eq_setting(..., text) */

static bool
key_resolve_catalog(void)
{
    if (!OidIsValid(op_arrow) || !OidIsValid(op_arrow_text))
    {
        /* The catalog's operators, named with their schema: an operator of
         * the same name in a schema on the session's path is not jsonb's. */
        op_arrow = OpernameGetOprid(list_make2(makeString("pg_catalog"), makeString("->")),
                                    JSONBOID, TEXTOID);
        op_arrow_text = OpernameGetOprid(list_make2(makeString("pg_catalog"), makeString("->>")),
                                         JSONBOID, TEXTOID);
        if (!OidIsValid(op_arrow) || !OidIsValid(op_arrow_text))
            return false;
    }
    if (!OidIsValid(fn_scan) || !OidIsValid(fn_scan_text) || !OidIsValid(token_type) ||
        !SearchSysCacheExists1(PROCOID, ObjectIdGetDatum(fn_scan)) ||
        !SearchSysCacheExists1(PROCOID, ObjectIdGetDatum(fn_scan_text)) ||
        !SearchSysCacheExists1(TYPEOID, ObjectIdGetDatum(token_type)))
    {
        /* The extension's own type and functions, in the schema pg_extension
         * records; never a schema a session names. */
        Oid         nsp = pdb_extension_namespace();
        const char *schema = OidIsValid(nsp) ? get_namespace_name(nsp) : NULL;
        Oid         argtypes[3];

        if (schema == NULL)
            return false;
        token_type = GetSysCacheOid2(TYPENAMENSP, Anum_pg_type_oid,
                                     CStringGetDatum("pdb_scan_token"),
                                     ObjectIdGetDatum(nsp));
        if (!OidIsValid(token_type))
            return false;
        argtypes[0] = INT8OID;
        argtypes[1] = TEXTOID;
        argtypes[2] = token_type;
        fn_scan = LookupFuncName(list_make2(makeString(pstrdup(schema)),
                                            makeString("pdb_node_key_scan")),
                                 3, argtypes, true);
        fn_scan_text = LookupFuncName(list_make2(makeString(pstrdup(schema)),
                                                 makeString("pdb_node_key_scan_text")),
                                      3, argtypes, true);
        if (!OidIsValid(fn_scan) || !OidIsValid(fn_scan_text))
            return false;
    }
    return true;
}

/* The policy pass's operator and function.  Resolved apart from the
 * readers, so that without them (an older install) the policy pass is
 * skipped and the reads are still rewritten. */
static bool
key_resolve_policy_catalog(void)
{
    if (!OidIsValid(op_jsonb_eq))
        op_jsonb_eq = OpernameGetOprid(list_make2(makeString("pg_catalog"), makeString("=")),
                                       JSONBOID, JSONBOID);
    if (!OidIsValid(fn_scan_eq) ||
        !SearchSysCacheExists1(PROCOID, ObjectIdGetDatum(fn_scan_eq)))
    {
        Oid         nsp = pdb_extension_namespace();
        const char *schema = OidIsValid(nsp) ? get_namespace_name(nsp) : NULL;
        Oid         argtypes[4];

        fn_scan_eq = InvalidOid;
        if (schema == NULL || !OidIsValid(token_type))
            return false;
        argtypes[0] = INT8OID;
        argtypes[1] = TEXTOID;
        argtypes[2] = token_type;
        argtypes[3] = JSONBOID;
        fn_scan_eq = LookupFuncName(list_make2(makeString(pstrdup(schema)),
                                               makeString("pdb_node_key_scan_eq")),
                                    4, argtypes, true);
        /* The policies' test of an unset setting, which the tenant filter's
         * estimate looks past (pdb_scope_key_eq_support); optional. */
        fn_scope_unset = LookupFuncName(list_make2(makeString(pstrdup(schema)),
                                                   makeString("pdb_scope_unset")),
                                        1, argtypes + 1, true);
        /* The same comparison against a setting read by name; optional:
         * without it the policy pass builds pdb_node_key_scan_eq. */
        argtypes[3] = TEXTOID;
        fn_scan_eq_setting = LookupFuncName(list_make2(makeString(pstrdup(schema)),
                                                       makeString("pdb_node_key_scan_eq_setting")),
                                            4, argtypes, true);
    }
    return OidIsValid(op_jsonb_eq) && OidIsValid(fn_scan_eq);
}

/* Whether a relation is the extension's store-backed node table, by
 * identity: a table of the node's columns -- a TEMP heap of anyone's -- is
 * not, and its properties must not be read from the store. */
static bool
key_relid_is_node(Oid relid)
{
    return pdb_store_relid_kind(relid) == PDB_TAM_KIND_NODE;
}

typedef struct KeyRewrite
{
    Query      *query;          /* the query whose range table the Vars name */
    bool        changed;
} KeyRewrite;

static Node *key_mutator(Node *node, KeyRewrite *ctx);
static void key_rewrite_policy_quals(Query *query);

static Node *
key_rewrite_query(Query *query, KeyRewrite *outer)
{
    KeyRewrite  ctx;
    Query      *out;

    /* A data-modifying level, and everything under it, stays as written:
     * its quals and expressions read the row as written, which the store
     * does not hold yet. */
    if (query->commandType != CMD_SELECT)
        return (Node *) query;
    ctx.query = query;
    ctx.changed = false;
    out = query_tree_mutator(query, key_mutator, &ctx, 0);
    if (ctx.changed)
    {
        outer->changed = true;
        key_rewrite_policy_quals(out);
    }
    return (Node *) out;
}

static Node *
key_mutator(Node *node, KeyRewrite *ctx)
{
    if (node == NULL)
        return NULL;
    if (IsA(node, Query))
        return key_rewrite_query((Query *) node, ctx);
    if (IsA(node, OpExpr))
    {
        OpExpr *op = (OpExpr *) node;

        if ((op->opno == op_arrow || op->opno == op_arrow_text) &&
            list_length(op->args) == 2)
        {
            Node   *l = (Node *) linitial(op->args);
            Node   *r = (Node *) lsecond(op->args);

            if (IsA(l, Var) && IsA(r, Const))
            {
                Var    *v = (Var *) l;
                Const  *c = (Const *) r;

                if (v->varlevelsup == 0 &&
                    v->varattno == PDB_TAM_NODE_PROPS_ATTNO &&
                    v->vartype == JSONBOID &&
                    !c->constisnull && c->consttype == TEXTOID &&
                    v->varno >= 1 && v->varno <= list_length(ctx->query->rtable) &&
                    v->varno != ctx->query->resultRelation &&
                    !(ctx->query->onConflict != NULL &&
                      v->varno == ctx->query->onConflict->exclRelIndex))
                {
                    RangeTblEntry *rte = rt_fetch(v->varno, ctx->query->rtable);

                    if (rte->rtekind == RTE_RELATION && key_relid_is_node(rte->relid))
                    {
                        bool    as_text = (op->opno == op_arrow_text);
                        Var    *idvar = makeVar(v->varno, 1, INT8OID, -1, InvalidOid,
                                                v->varlevelsup);
                        Const  *token = makeConst(token_type, -1, InvalidOid,
                                                  sizeof(int32),
                                                  Int32GetDatum(PDB_SCAN_TOKEN_VALUE),
                                                  false, true);
                        FuncExpr *f;

                        idvar->location = v->location;
#if PG_VERSION_NUM >= 160000
                        /* nulled by the same outer joins as the column */
                        idvar->varnullingrels = bms_copy(v->varnullingrels);
#endif
#if PG_VERSION_NUM >= 180000
                        idvar->varreturningtype = v->varreturningtype;
#endif
                        f = makeFuncExpr(as_text ? fn_scan_text : fn_scan,
                                         as_text ? TEXTOID : JSONBOID,
                                         list_make3(idvar, copyObjectImpl(c), token),
                                         InvalidOid, InvalidOid, COERCE_EXPLICIT_CALL);
                        f->location = op->location;
                        /* Keep the operator's result collation (text
                         * carries the default one): CREATE TABLE AS
                         * derives the new column's collation from it. */
                        f->funccollid = op->opcollid;
                        f->inputcollid = op->inputcollid;
                        ctx->changed = true;
                        return (Node *) f;
                    }
                }
            }
        }
    }
    return expression_tree_mutator(node, key_mutator, ctx);
}

/* Whether an expression is the first pass's rewritten read of a key:
 * pdb_node_key_scan(<Var of this level>, <key>, <the token>). */
static bool
key_is_scan_read(Node *node)
{
    FuncExpr   *f;
    Node       *id;
    Node       *key;
    Node       *token;

    if (node == NULL || !IsA(node, FuncExpr))
        return false;
    f = (FuncExpr *) node;
    if (f->funcid != fn_scan || list_length(f->args) != 3)
        return false;
    id = (Node *) linitial(f->args);
    key = (Node *) lsecond(f->args);
    token = (Node *) lthird(f->args);
    return IsA(id, Var) && ((Var *) id)->varlevelsup == 0 &&
        IsA(key, Const) && !((Const *) key)->constisnull &&
        IsA(token, Const) && ((Const *) token)->consttype == token_type &&
        !((Const *) token)->constisnull;
}

/* Whether an expression reads a column of any query level. */
static bool
key_reads_column_walker(Node *node, void *ctx)
{
    if (node == NULL)
        return false;
    if (IsA(node, Var) || IsA(node, PlaceHolderVar))
        return true;
    return expression_tree_walker(node, key_reads_column_walker, ctx);
}

/* Whether the other side of the comparison can be estimated as a value:
 * it reads no column of any level, holds no sublink and calls nothing
 * volatile. */
static bool
key_is_policy_value(Node *node)
{
    return exprType(node) == JSONBOID &&
        !key_reads_column_walker(node, NULL) &&
        !checkExprHasSubLink(node) &&
        !contain_volatile_functions(node);
}

/* The setting's name when a policy's value is exactly
 * to_jsonb(current_setting(<name>, true)), with the name a text constant
 * and nothing around either call; NULL otherwise. */
static Const *
key_setting_name(Node *value)
{
    FuncExpr   *tj;
    FuncExpr   *cs;
    Const      *name;
    Const      *missing_ok;

    if (value == NULL || !IsA(value, FuncExpr))
        return NULL;
    tj = (FuncExpr *) value;
    if (tj->funcid != F_TO_JSONB || tj->funcresulttype != JSONBOID ||
        list_length(tj->args) != 1 || !IsA(linitial(tj->args), FuncExpr))
        return NULL;
    cs = (FuncExpr *) linitial(tj->args);
    if (cs->funcid != F_CURRENT_SETTING_TEXT_BOOL || list_length(cs->args) != 2)
        return NULL;
    name = (Const *) linitial(cs->args);
    missing_ok = (Const *) lsecond(cs->args);
    if (!IsA(name, Const) || name->constisnull || name->consttype != TEXTOID ||
        !IsA(missing_ok, Const) || missing_ok->constisnull ||
        missing_ok->consttype != BOOLOID || !DatumGetBool(missing_ok->constvalue))
        return NULL;
    return name;
}

static Node *
key_policy_mutator(Node *node, void *ctx)
{
    if (node == NULL)
        return NULL;
    /* A sublink's query, a policy's EXISTS among them, is not policy text
     * of this level: its own range table's policies had their own pass. */
    if (IsA(node, SubLink) || IsA(node, Query))
        return node;
    if (IsA(node, OpExpr))
    {
        OpExpr *op = (OpExpr *) node;

        if (op->opno == op_jsonb_eq && list_length(op->args) == 2)
        {
            Node   *l = (Node *) linitial(op->args);
            Node   *r = (Node *) lsecond(op->args);
            Node   *read = NULL;
            Node   *value = NULL;

            if (key_is_scan_read(l) && key_is_policy_value(r))
                read = l, value = r;
            else if (key_is_scan_read(r) && key_is_policy_value(l))
                read = r, value = l;
            if (read != NULL)
            {
                FuncExpr   *rf = (FuncExpr *) read;
                FuncExpr   *f;
                Const      *setting = OidIsValid(fn_scan_eq_setting) ?
                    key_setting_name(value) : NULL;

                /* A value that is the setting as current_setting reads it
                 * is passed by name and read once a row, not built. */
                f = makeFuncExpr(setting != NULL ? fn_scan_eq_setting : fn_scan_eq, BOOLOID,
                                 list_make4(copyObjectImpl(linitial(rf->args)),
                                            copyObjectImpl(lsecond(rf->args)),
                                            copyObjectImpl(lthird(rf->args)),
                                            setting != NULL ? copyObjectImpl(setting)
                                            : copyObjectImpl(value)),
                                 InvalidOid, op->inputcollid, COERCE_EXPLICIT_CALL);
                f->location = op->location;
                return (Node *) f;
            }
        }
    }
    return expression_tree_mutator(node, key_policy_mutator, ctx);
}

/* The policy pass over one query level: each range-table entry's
 * securityQuals, the quals row security put there, and nothing else. */
static void
key_rewrite_policy_quals(Query *query)
{
    ListCell   *lc;

    if (!key_resolve_policy_catalog())
        return;
    foreach(lc, query->rtable)
    {
        RangeTblEntry *rte = (RangeTblEntry *) lfirst(lc);

        if (rte->securityQuals != NIL)
            rte->securityQuals = (List *)
                key_policy_mutator((Node *) rte->securityQuals, NULL);
    }
}

/* The estimate of properties -> key = value on the table `like` (a Var
 * of it) names, as PostgreSQL gives it for that comparison written. */
static Selectivity
key_estimate_eq(SupportRequestSelectivity *req, Var *like, Const *key, Node *value)
{
    Var        *props;
    Expr       *read;

    props = makeVar(like->varno, PDB_TAM_NODE_PROPS_ATTNO, JSONBOID, -1, InvalidOid, 0);
#if PG_VERSION_NUM >= 160000
    props->varnullingrels = bms_copy(like->varnullingrels);
#endif
#if PG_VERSION_NUM >= 180000
    props->varreturningtype = like->varreturningtype;
#endif
    /* The operator's input collation is the key's, as the parser gives
     * it: statistics on the expression match it only with equal(). */
    read = make_opclause(op_arrow, JSONBOID, false, (Expr *) props,
                         (Expr *) copyObjectImpl(key), InvalidOid, key->constcollid);
    return restriction_selectivity(req->root, op_jsonb_eq,
                                   list_make2(read, copyObjectImpl(value)),
                                   InvalidOid, req->varRelid);
}

/*
 * pdb_node_key_scan_eq's planner support.  For a restriction it builds the
 * comparison the call stands for, properties -> 'k' = value over the same
 * table, and asks PostgreSQL's estimator for it: statistics on that
 * expression then count as they would for the comparison written,
 * including PostgreSQL's own rules for a table under row security.  It
 * declines (the default estimate) unless the call is the policy pass's,
 * on a store node table of the query.
 */
Datum
pdb_node_key_scan_eq_support(PG_FUNCTION_ARGS)
{
    Node       *rawreq = (Node *) PG_GETARG_POINTER(0);
    SupportRequestSelectivity *req;
    Var        *id;
    Node       *key;
    Node       *token;
    Node       *value;
    RangeTblEntry *rte;

    if (!IsA(rawreq, SupportRequestSelectivity))
        PG_RETURN_POINTER(NULL);
    req = (SupportRequestSelectivity *) rawreq;
    /* The operators and the token's type were resolved by the planner hook,
     * in this backend, before it built the call; without them, decline. */
    if (req->is_join || req->root == NULL || list_length(req->args) != 4 ||
        !OidIsValid(op_arrow) || !OidIsValid(op_jsonb_eq) || !OidIsValid(token_type))
        PG_RETURN_POINTER(NULL);
    id = (Var *) linitial(req->args);
    key = (Node *) lsecond(req->args);
    token = (Node *) lthird(req->args);
    value = (Node *) lfourth(req->args);
    if (!IsA(id, Var) || id->varlevelsup != 0 || id->varattno != 1 ||
        id->varno < 1 || (int) id->varno >= req->root->simple_rel_array_size)
        PG_RETURN_POINTER(NULL);
    if (!IsA(key, Const) || ((Const *) key)->constisnull ||
        ((Const *) key)->consttype != TEXTOID)
        PG_RETURN_POINTER(NULL);
    if (!IsA(token, Const) || ((Const *) token)->constisnull ||
        ((Const *) token)->consttype != token_type)
        PG_RETURN_POINTER(NULL);
    /* The setting form passes the setting's name: it is estimated as the
     * comparison it stands for, with to_jsonb(current_setting(name, true)). */
    if (OidIsValid(fn_scan_eq_setting) && req->funcid == fn_scan_eq_setting)
    {
        if (!IsA(value, Const) || ((Const *) value)->constisnull ||
            ((Const *) value)->consttype != TEXTOID)
            PG_RETURN_POINTER(NULL);
        value = (Node *) makeFuncExpr(F_TO_JSONB, JSONBOID,
                                      list_make1(makeFuncExpr(F_CURRENT_SETTING_TEXT_BOOL, TEXTOID,
                                                              list_make2(copyObjectImpl(value),
                                                                         makeBoolConst(true, false)),
                                                              InvalidOid, DEFAULT_COLLATION_OID,
                                                              COERCE_EXPLICIT_CALL)),
                                      InvalidOid, InvalidOid, COERCE_EXPLICIT_CALL);
    }
    if (!key_is_policy_value(value))
        PG_RETURN_POINTER(NULL);
    rte = planner_rt_fetch(id->varno, req->root);
    if (rte == NULL || rte->rtekind != RTE_RELATION || !key_relid_is_node(rte->relid))
        PG_RETURN_POINTER(NULL);

    req->selectivity = key_estimate_eq(req, id, (Const *) key, value);
    PG_RETURN_POINTER(req);
}

/* Whether one of a relation's security quals is a comparison of the
 * same key with =: the policy pass's pdb_node_key_scan_eq call, or
 * properties -> 'k' = value as the policy wrote it.  Only the quals'
 * top-level conjuncts count, and an OR whose other arms are all
 * pdb_scope_unset calls: the tenant policies' "no tenant set, or the
 * tenant's", whose first arm is false whenever the engine writes its
 * filter.  A comparison under any other OR, or under NOT, does not. */
static bool
key_policy_compares(List *quals, Const *key)
{
    ListCell   *lc;

    check_stack_depth();
    foreach(lc, quals)
    {
        Node       *q = (Node *) lfirst(lc);
        Node       *l;

        if (IsA(q, List))
        {
            if (key_policy_compares((List *) q, key))
                return true;
            continue;
        }
        if (is_andclause(q))
        {
            if (key_policy_compares(((BoolExpr *) q)->args, key))
                return true;
            continue;
        }
        if (is_orclause(q))
        {
            ListCell   *arm;
            Node       *other = NULL;
            int         others = 0;

            foreach(arm, ((BoolExpr *) q)->args)
            {
                Node       *a = (Node *) lfirst(arm);

                if (OidIsValid(fn_scope_unset) && IsA(a, FuncExpr) &&
                    ((FuncExpr *) a)->funcid == fn_scope_unset)
                    continue;
                other = a;
                others++;
            }
            if (others == 1 && key_policy_compares(list_make1(other), key))
                return true;
            continue;
        }
        if (IsA(q, FuncExpr) &&
            (((FuncExpr *) q)->funcid == fn_scan_eq ||
             (OidIsValid(fn_scan_eq_setting) && ((FuncExpr *) q)->funcid == fn_scan_eq_setting)) &&
            list_length(((FuncExpr *) q)->args) == 4)
        {
            if (equal(lsecond(((FuncExpr *) q)->args), key))
                return true;
            continue;
        }
        if (!IsA(q, OpExpr) || ((OpExpr *) q)->opno != op_jsonb_eq ||
            list_length(((OpExpr *) q)->args) != 2)
            continue;
        l = (Node *) linitial(((OpExpr *) q)->args);
        if (!IsA(l, OpExpr))
            l = (Node *) lsecond(((OpExpr *) q)->args);
        if (IsA(l, OpExpr) && ((OpExpr *) l)->opno == op_arrow &&
            list_length(((OpExpr *) l)->args) == 2 &&
            IsA(linitial(((OpExpr *) l)->args), Var) &&
            equal(lsecond(((OpExpr *) l)->args), key))
            return true;
    }
    return false;
}

/*
 * pdb_scope_key_eq's planner support, for the Cypher engine's tenant
 * filter.  The filter reaches the planner in one of two shapes:
 * properties -> 'k' over a store node table (a node scan, once its
 * subquery is pulled up), or the key rewrite's pdb_node_key_scan(node_id,
 * 'k', token) (an end-node probe).  For either it builds
 * properties -> 'k' = value over the same table and asks PostgreSQL's
 * estimator, as pdb_node_key_scan_eq_support does.  When the table's row
 * security policy already compares the same key, the policy's own
 * estimate counts the tenant once and the filter is estimated to keep
 * every row the policy keeps.  It declines anything else: any role can
 * call the function, on any arguments.
 */
Datum
pdb_scope_key_eq_support(PG_FUNCTION_ARGS)
{
    Node       *rawreq = (Node *) PG_GETARG_POINTER(0);
    SupportRequestSelectivity *req;
    Node       *read;
    Node       *value;
    Var        *like;
    Const      *key;
    RangeTblEntry *rte;

    /* The engine writes the tenant as to_jsonb(<text constant>), which
     * PostgreSQL does not fold (to_jsonb is STABLE for its other types)
     * and so evaluates per row.  For text it is a string scalar of the
     * same bytes whatever the settings: fold it to that jsonb constant. */
    if (IsA(rawreq, SupportRequestSimplify))
    {
        FuncExpr   *call = ((SupportRequestSimplify *) rawreq)->fcall;
        FuncExpr   *tj;
        Const      *t;
        FuncExpr   *out;

        if (list_length(call->args) != 2 || !IsA(lsecond(call->args), FuncExpr))
            PG_RETURN_POINTER(NULL);
        tj = (FuncExpr *) lsecond(call->args);
        if (tj->funcid != F_TO_JSONB || list_length(tj->args) != 1 ||
            !IsA(linitial(tj->args), Const))
            PG_RETURN_POINTER(NULL);
        t = (Const *) linitial(tj->args);
        if (t->constisnull || t->consttype != TEXTOID)
            PG_RETURN_POINTER(NULL);
        {
            text       *tv = DatumGetTextPP(t->constvalue);

            out = (FuncExpr *) copyObjectImpl(call);
            lsecond(out->args) = makeConst(JSONBOID, -1, InvalidOid, -1,
                                           JsonbPGetDatum(key_text_jsonb(VARDATA_ANY(tv),
                                                                         VARSIZE_ANY_EXHDR(tv))),
                                           false, false);
        }
        PG_RETURN_POINTER(out);
    }
    if (!IsA(rawreq, SupportRequestSelectivity))
        PG_RETURN_POINTER(NULL);
    req = (SupportRequestSelectivity *) rawreq;
    /* The operators, the reader and the token's type were resolved by the
     * planner hook in this backend; without them, decline. */
    if (req->is_join || req->root == NULL || list_length(req->args) != 2 ||
        !OidIsValid(op_arrow) || !OidIsValid(op_jsonb_eq) ||
        !OidIsValid(token_type) || !OidIsValid(fn_scan))
        PG_RETURN_POINTER(NULL);
    read = (Node *) linitial(req->args);
    value = (Node *) lsecond(req->args);
    if (IsA(read, OpExpr) && ((OpExpr *) read)->opno == op_arrow &&
        list_length(((OpExpr *) read)->args) == 2)
    {
        like = (Var *) linitial(((OpExpr *) read)->args);
        key = (Const *) lsecond(((OpExpr *) read)->args);
        if (!IsA(like, Var) || like->varattno != PDB_TAM_NODE_PROPS_ATTNO)
            PG_RETURN_POINTER(NULL);
    }
    else if (key_is_scan_read(read))
    {
        like = (Var *) linitial(((FuncExpr *) read)->args);
        key = (Const *) lsecond(((FuncExpr *) read)->args);
        if (like->varattno != 1)
            PG_RETURN_POINTER(NULL);
    }
    else
        PG_RETURN_POINTER(NULL);
    if (like->varlevelsup != 0 || like->varno < 1 ||
        (int) like->varno >= req->root->simple_rel_array_size)
        PG_RETURN_POINTER(NULL);
    if (!IsA(key, Const) || key->constisnull || key->consttype != TEXTOID)
        PG_RETURN_POINTER(NULL);
    if (!key_is_policy_value(value))
        PG_RETURN_POINTER(NULL);
    rte = planner_rt_fetch(like->varno, req->root);
    if (rte == NULL || rte->rtekind != RTE_RELATION || !key_relid_is_node(rte->relid))
        PG_RETURN_POINTER(NULL);

    if (key_policy_compares(rte->securityQuals, key))
        req->selectivity = 1.0;
    else
        req->selectivity = key_estimate_eq(req, like, key, value);
    PG_RETURN_POINTER(req);
}

/* Whether any range table of the query names a store-backed node table.
 * The planner hook asks this cheap question before it copies and walks
 * the query tree. */
static bool
key_query_names_node(Query *query)
{
    ListCell   *lc;

    foreach(lc, query->rtable)
    {
        RangeTblEntry *rte = (RangeTblEntry *) lfirst(lc);

        if (rte->rtekind == RTE_RELATION && key_relid_is_node(rte->relid))
            return true;
        if (rte->rtekind == RTE_SUBQUERY && rte->subquery != NULL &&
            key_query_names_node(rte->subquery))
            return true;
    }
    foreach(lc, query->cteList)
    {
        CommonTableExpr *cte = (CommonTableExpr *) lfirst(lc);

        if (cte->ctequery != NULL && IsA(cte->ctequery, Query) &&
            key_query_names_node((Query *) cte->ctequery))
            return true;
    }
    return false;
}

/* Whether a query reads a store table, in any of its subqueries. */
static bool
key_reads_store_walker(Node *node, void *ctx)
{
    if (node == NULL)
        return false;
    if (IsA(node, RangeTblEntry))
    {
        RangeTblEntry *rte = (RangeTblEntry *) node;

        return rte->rtekind == RTE_RELATION &&
            pdb_store_relid_kind(rte->relid) != PDB_TAM_KIND_NONE;
    }
    if (IsA(node, Query))
        return query_tree_walker((Query *) node, key_reads_store_walker, ctx,
                                 QTW_EXAMINE_RTES_BEFORE);
    return expression_tree_walker(node, key_reads_store_walker, ctx);
}

static PlannedStmt *
key_planner(Query *parse, const char *query_string, int cursorOptions,
            ParamListInfo boundParams)
{
    planner_runs++;
    /*
     * A transaction with uncommitted store writes plans its store reads
     * serially.  Its parallel workers would have to read those writes, so a
     * parallel plan ships them to every worker at each execution
     * (graph_store_ship_staging).  A statement run once per row, as in a
     * bulk load's triggers, would copy the growing set of writes once per
     * row.  A plan cached before the writes still runs in parallel and
     * ships them.
     */
    if ((cursorOptions & CURSOR_OPT_PARALLEL_OK) &&
        graph_store_has_staged_writes() &&
        key_reads_store_walker((Node *) parse, NULL))
        cursorOptions &= ~CURSOR_OPT_PARALLEL_OK;
    /* While a topology graph is registered the rewrite is skipped.  Its
     * property values come from the source table and are read once per row
     * with the row; rewritten, each key would be a separate read of the
     * source.  A plan made before the graph was registered still returns
     * the right value, because gs_node_key_value reads a topology graph's
     * source too. */
    if (key_rewrite_enabled && parse->commandType == CMD_SELECT &&
        key_query_names_node(parse) && key_resolve_catalog() && !pdb_external_any())
    {
        KeyRewrite  ctx = {NULL, false};
        Query      *copy = (Query *) copyObjectImpl(parse);
        Query      *out = (Query *) key_rewrite_query(copy, &ctx);

        if (ctx.changed)
            parse = out;
    }
    if (prev_planner_hook)
        return prev_planner_hook(parse, query_string, cursorOptions, boundParams);
    return standard_planner(parse, query_string, cursorOptions, boundParams);
}

void
pdb_tam_keys_install_hooks(void)
{
    DefineCustomBoolVariable("plexaridb.node_key_rewrite",
                             "Rewrite properties->'k' and properties->>'k' on a store-backed node table into a read of the key's column.",
                             NULL, &key_rewrite_enabled, true, PGC_USERSET, 0, NULL, NULL, NULL);
    prev_planner_hook = planner_hook;
    planner_hook = key_planner;
}
