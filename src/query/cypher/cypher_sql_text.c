/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_sql_text.c - the check a pdb_sql() text passes before the engine
 * inlines it.
 *
 * The text runs as SQL inside the engine's own statement, as the session's
 * user, placed as `... IN (<text>)` or `... FROM (<text>) AS ...`.  Every
 * session holds it to one SELECT that cannot leave those parentheses.  A
 * restricted session (a scope setting, plexaridb.allowed_operations among
 * them; row security confining the role; a switched identity) also has the
 * text analysed and rewritten, and every function, relation and type it
 * reaches classified.  Read-only SPI is no defence: a volatile function in
 * a SELECT still writes, so this check is the barrier.
 *
 * There the text calls only built-in functions, PlexariDB's own that write
 * nothing and are IMMUTABLE, and pgvector's -- none VOLATILE, SECURITY
 * DEFINER or setting more than search_path, all parallel safe, none taking
 * or returning a catalog type, and a STABLE built-in only by reviewed name
 * (no catalog, setting, session or server reader); reads only tables,
 * partitions and materialized views (views expanded) outside the system
 * catalogs, an extension's only under row security; uses only built-in,
 * pgvector, enum and composite types and no domain of its own; and names
 * every relation with its schema (an unqualified name could bind to the
 * engine's own WITH queries once inlined).  Row-security policy
 * expressions are the table owner's: they are held to writing nothing, not
 * to the session's reading rules.
 */
#include "postgres.h"

#include "access/htup_details.h"
#include "catalog/dependency.h"
#include "catalog/namespace.h"
#include "catalog/pg_aggregate.h"
#include "catalog/pg_class.h"
#include "catalog/pg_extension.h"
#include "catalog/pg_language.h"
#include "catalog/pg_namespace.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_type.h"
#include "commands/extension.h"
#include "miscadmin.h"
#include "nodes/nodeFuncs.h"
#include "parser/analyze.h"
#include "parser/parse_node.h"
#include "parser/parse_relation.h"
#include "parser/parser.h"
#include "rewrite/rewriteHandler.h"
#include "utils/builtins.h"
#include "utils/lsyscache.h"
#include "utils/rls.h"
#include "utils/syscache.h"
#include "utils/typcache.h"

#include "cypher_exec.h"
#include "cypher_exec_helpers.h"

typedef struct SqlTextCheck
{
    CypherSqlTextMode mode;
    const char *text;
    Oid         plexaridb_ext;
    Oid         vector_ext;
    List       *queries;        /* the Query whose range table is walked, innermost first */
    bool        in_policy;      /* walking a row-security policy expression */
    List       *unqualified;    /* relation names the text gives without a schema */
} SqlTextCheck;

/*
 * STABLE built-ins a restricted session's text may call, by exact name:
 * time and date, text search, JSON and text conversions, and the output
 * functions of containers.  A STABLE built-in not named here -- a catalog,
 * privilege, setting, session or server reader -- is refused, and so is
 * any added in a later release.  The list is kept sorted for bsearch.
 */
static const char *const stable_reviewed[] = {
    "age", "anyarray_out", "anycompatiblearray_out",
    "anycompatiblemultirange_out", "anycompatiblerange_out", "anyenum_out",
    "anymultirange_out", "anyrange_out", "anytextcat", "array_out",
    "array_to_json", "array_to_string", "cash_in", "cash_out", "concat",
    "concat_ws", "convert", "convert_from", "convert_to", "date", "date_add",
    "date_cmp_timestamptz", "date_eq_timestamptz", "date_ge_timestamptz",
    "date_gt_timestamptz", "date_in", "date_le_timestamptz",
    "date_lt_timestamptz", "date_ne_timestamptz", "date_out", "date_part",
    "date_subtract", "date_trunc", "enum_first", "enum_last", "enum_out",
    "enum_range", "extract", "format", "generate_series", "in_range",
    "interval_out", "interval_pl_timestamptz", "json_agg", "json_agg_strict",
    "json_agg_strict_transfn", "json_agg_transfn", "json_build_array",
    "json_build_object", "json_object_agg", "json_object_agg_strict",
    "json_object_agg_strict_transfn", "json_object_agg_transfn",
    "json_object_agg_unique", "json_object_agg_unique_strict",
    "json_object_agg_unique_strict_transfn", "json_object_agg_unique_transfn",
    "json_populate_record", "json_populate_recordset", "json_to_record",
    "json_to_recordset", "json_to_tsvector", "jsonb_agg", "jsonb_agg_finalfn",
    "jsonb_agg_strict", "jsonb_agg_strict_transfn", "jsonb_agg_transfn",
    "jsonb_build_array", "jsonb_build_object", "jsonb_object_agg_finalfn",
    "jsonb_object_agg_strict_transfn", "jsonb_object_agg_transfn",
    "jsonb_object_agg_unique_strict_transfn", "jsonb_object_agg_unique_transfn",
    "jsonb_path_exists_tz", "jsonb_path_match_tz", "jsonb_path_query_array_tz",
    "jsonb_path_query_first_tz", "jsonb_path_query_tz", "jsonb_populate_record",
    "jsonb_populate_recordset", "jsonb_to_record", "jsonb_to_recordset",
    "jsonb_to_tsvector", "length", "make_timestamptz", "money",
    "multirange_out", "now", "numeric", "overlaps", "phraseto_tsquery",
    "plainto_tsquery", "quote_literal", "quote_nullable", "range_out",
    "record_out", "row_to_json", "statement_timestamp", "textanycat", "time",
    "timestamp", "timestamp_cmp_timestamptz", "timestamp_eq_timestamptz",
    "timestamp_ge_timestamptz", "timestamp_gt_timestamptz",
    "timestamp_le_timestamptz", "timestamp_lt_timestamptz",
    "timestamp_ne_timestamptz", "timestamp_out", "timestamptz",
    "timestamptz_cmp_date", "timestamptz_cmp_timestamp", "timestamptz_eq_date",
    "timestamptz_eq_timestamp", "timestamptz_ge_date",
    "timestamptz_ge_timestamp", "timestamptz_gt_date",
    "timestamptz_gt_timestamp", "timestamptz_le_date",
    "timestamptz_le_timestamp", "timestamptz_lt_date",
    "timestamptz_lt_timestamp", "timestamptz_mi_interval",
    "timestamptz_ne_date", "timestamptz_ne_timestamp", "timestamptz_out",
    "timestamptz_pl_interval", "timetz", "timezone", "to_char", "to_date",
    "to_json", "to_jsonb", "to_number", "to_timestamp", "to_tsquery",
    "to_tsvector", "transaction_timestamp", "ts_headline", "ts_match_tq",
    "ts_match_tt", "websearch_to_tsquery",
};

static int
name_cmp(const void *a, const void *b)
{
    return strcmp(*(const char *const *) a, *(const char *const *) b);
}

static void
refuse(const SqlTextCheck *c, const char *what)
{
    if (c->mode == CYPHER_SQL_TEXT_OPEN)
        ereport(ERROR,
                (errcode(ERRCODE_SYNTAX_ERROR),
                 errmsg("pdb_sql() text refused: it %s", what)));
    ereport(ERROR,
            (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
             errmsg("pdb_sql() text refused: it %s", what),
             errdetail("In a restricted session, pdb_sql() text may call only built-in, "
                       "PlexariDB and pgvector functions that write nothing and read no "
                       "catalog, setting, session or server state, and read only tables "
                       "outside the system catalogs, an extension's only under row "
                       "security, each named with its schema.")));
}

/* A type naming a catalog row: reg* and oid, and arrays of them.  A text
 * search configuration or dictionary (regconfig, regdictionary) is not
 * one: to_tsvector('english', ...) names its configuration so. */
static bool
catalog_type(Oid typid)
{
    Oid         elem = get_element_type(typid);

    if (OidIsValid(elem))
        typid = elem;
    switch (typid)
    {
        case OIDOID:
        case OIDVECTOROID:
        case REGCLASSOID:
        case REGCOLLATIONOID:
        case REGNAMESPACEOID:
        case REGOPEROID:
        case REGOPERATOROID:
        case REGPROCOID:
        case REGPROCEDUREOID:
        case REGROLEOID:
        case REGTYPEOID:
            return true;
        default:
            return false;
    }
}

/* An extension's owner. */
static Oid
extension_owner(Oid extoid)
{
    HeapTuple   tup = SearchSysCache1(EXTENSIONOID, ObjectIdGetDatum(extoid));
    Oid         owner;

    if (!HeapTupleIsValid(tup))
        return InvalidOid;
    owner = ((Form_pg_extension) GETSTRUCT(tup))->extowner;
    ReleaseSysCache(tup);
    return owner;
}

/* An object of extension ext, which a superuser installed. */
static bool
of_reviewed_extension(Oid classid, Oid objid, Oid ext)
{
    Oid         owner;

    if (!OidIsValid(ext) || getExtensionOfObject(classid, objid) != ext)
        return false;
    owner = extension_owner(ext);
    return OidIsValid(owner) && superuser_arg(owner);
}

/* Whether a function's SET clause sets anything but search_path. */
static bool
sets_more_than_search_path(HeapTuple proctup)
{
    bool        isnull;
    Datum       d = SysCacheGetAttr(PROCOID, proctup, Anum_pg_proc_proconfig, &isnull);
    ArrayType  *arr;
    Datum      *elems;
    int         n;
    int         i;

    if (isnull)
        return false;
    arr = DatumGetArrayTypeP(d);
    deconstruct_array(arr, TEXTOID, -1, false, TYPALIGN_INT, &elems, NULL, &n);
    for (i = 0; i < n; i++)
    {
        char       *item = TextDatumGetCString(elems[i]);

        if (pg_strncasecmp(item, "search_path=", 12) != 0)
            return true;
    }
    return false;
}

/* Refuse a function the text may not call. */
static void
classify_function(SqlTextCheck *c, Oid fnoid)
{
    HeapTuple   tup = SearchSysCache1(PROCOID, ObjectIdGetDatum(fnoid));
    Form_pg_proc p;
    char       *name;
    bool        builtin = fnoid < FirstNormalObjectId;
    bool        scoped = !c->in_policy;
    int         i;

    if (!HeapTupleIsValid(tup))
        elog(ERROR, "cache lookup failed for function %u", fnoid);
    p = (Form_pg_proc) GETSTRUCT(tup);
    name = pstrdup(NameStr(p->proname));

    if (p->provolatile == PROVOLATILE_VOLATILE)
        refuse(c, psprintf("calls %s, which is VOLATILE and may write", name));
    if (!builtin && !c->in_policy)
    {
        bool        owned = superuser_arg(p->proowner);

        if (owned && of_reviewed_extension(ProcedureRelationId, fnoid, c->plexaridb_ext))
        {
            if (cypher_fn_policy_required_ops(fnoid) != 0)
                refuse(c, psprintf("calls %s, which is not reviewed to write nothing", name));
            if (scoped && p->provolatile != PROVOLATILE_IMMUTABLE)
                refuse(c, psprintf("calls %s, which reads the graph outside the session's scope",
                                   name));
        }
        else if (owned && of_reviewed_extension(ProcedureRelationId, fnoid, c->vector_ext))
        {
            bool        isnull;
            Datum       bin = SysCacheGetAttr(PROCOID, tup, Anum_pg_proc_probin, &isnull);

            if (!(p->prolang == INTERNALlanguageId ||
                  (p->prolang == ClanguageId && !isnull &&
                   strcmp(TextDatumGetCString(bin), "$libdir/vector") == 0)))
                refuse(c, psprintf("calls %s, which is not one of pgvector's own functions",
                                   name));
        }
        else
            refuse(c, psprintf("calls %s, which is not a built-in, PlexariDB or pgvector "
                               "function", name));
        if (scoped && p->prosecdef)
            refuse(c, psprintf("calls %s, which runs as its owner (SECURITY DEFINER)", name));
        if (scoped && sets_more_than_search_path(tup))
            refuse(c, psprintf("calls %s, whose SET clause changes a setting", name));
    }
    if (scoped)
    {
        if (p->proparallel != PROPARALLEL_SAFE)
            refuse(c, psprintf("calls %s, which reads session or server state "
                               "(not parallel safe)", name));
        if (catalog_type(p->prorettype))
            refuse(c, psprintf("calls %s, which looks up the catalogs", name));
        for (i = 0; i < p->pronargs; i++)
            if (catalog_type(p->proargtypes.values[i]))
                refuse(c, psprintf("calls %s, which looks up the catalogs", name));
        if (builtin && p->provolatile == PROVOLATILE_STABLE &&
            bsearch(&name, stable_reviewed, lengthof(stable_reviewed),
                    sizeof(char *), name_cmp) == NULL)
            refuse(c, psprintf("calls %s, which reads catalog, setting, session or "
                               "server state", name));
    }
    ReleaseSysCache(tup);
    pfree(name);
}

static bool
check_function(Oid fnoid, void *arg)
{
    classify_function((SqlTextCheck *) arg, fnoid);
    return false;
}

/* An aggregate's support functions, which its call does not name. */
static void
classify_aggregate(SqlTextCheck *c, Oid aggfnoid)
{
    HeapTuple   tup = SearchSysCache1(AGGFNOID, ObjectIdGetDatum(aggfnoid));
    Form_pg_aggregate a;
    Oid         fns[8];
    int         i;

    if (!HeapTupleIsValid(tup))
        return;                 /* a plain window function */
    a = (Form_pg_aggregate) GETSTRUCT(tup);
    fns[0] = a->aggtransfn;
    fns[1] = a->aggfinalfn;
    fns[2] = a->aggcombinefn;
    fns[3] = a->aggserialfn;
    fns[4] = a->aggdeserialfn;
    fns[5] = a->aggmtransfn;
    fns[6] = a->aggminvtransfn;
    fns[7] = a->aggmfinalfn;
    ReleaseSysCache(tup);
    for (i = 0; i < (int) lengthof(fns); i++)
        if (OidIsValid(fns[i]))
            classify_function(c, fns[i]);
}

/* Whether the text may use values of a type: built-in, pgvector's, an
 * enum, or a composite or array of such; a domain by its base type. */
static bool
type_admitted(SqlTextCheck *c, Oid typid, int depth)
{
    HeapTuple   tup;
    Form_pg_type t;
    bool        ok;

    check_stack_depth();

    if (depth > 8)
        return false;
    if (typid < FirstNormalObjectId)
        return true;
    tup = SearchSysCache1(TYPEOID, ObjectIdGetDatum(typid));
    if (!HeapTupleIsValid(tup))
        return false;
    t = (Form_pg_type) GETSTRUCT(tup);
    switch (t->typtype)
    {
        case TYPTYPE_ENUM:
            ok = true;
            break;
        case TYPTYPE_DOMAIN:
            ok = type_admitted(c, t->typbasetype, depth + 1);
            break;
        case TYPTYPE_COMPOSITE:
            {
                TupleDesc   desc = lookup_rowtype_tupdesc(typid, -1);
                int         i;

                ok = true;
                for (i = 0; ok && i < desc->natts; i++)
                    if (!TupleDescAttr(desc, i)->attisdropped)
                        ok = type_admitted(c, TupleDescAttr(desc, i)->atttypid, depth + 1);
                ReleaseTupleDesc(desc);
                break;
            }
        default:
            {
                Oid         elem = get_element_type(typid);

                ok = OidIsValid(elem) ? type_admitted(c, elem, depth + 1)
                    : of_reviewed_extension(TypeRelationId, typid, c->vector_ext);
                break;
            }
    }
    ReleaseSysCache(tup);
    return ok;
}

/* The type of an expression node, or InvalidOid for a node that is none. */
static Oid
expression_type(Node *node)
{
    switch (nodeTag(node))
    {
        case T_Var:
        case T_Const:
        case T_Param:
        case T_Aggref:
        case T_WindowFunc:
        case T_SubscriptingRef:
        case T_FuncExpr:
        case T_OpExpr:
        case T_DistinctExpr:
        case T_NullIfExpr:
        case T_FieldSelect:
        case T_FieldStore:
        case T_RelabelType:
        case T_CoerceViaIO:
        case T_ArrayCoerceExpr:
        case T_ConvertRowtypeExpr:
        case T_CollateExpr:
        case T_CaseExpr:
        case T_CaseTestExpr:
        case T_ArrayExpr:
        case T_RowExpr:
        case T_CoalesceExpr:
        case T_MinMaxExpr:
        case T_CoerceToDomain:
        case T_CoerceToDomainValue:
            return exprType(node);
        default:
            return InvalidOid;
    }
}

static bool check_walker(Node *node, SqlTextCheck *c);

/* A relation the text reads, after rewrite. */
static void
check_relation(SqlTextCheck *c, RangeTblEntry *rte)
{
    char        relkind = get_rel_relkind(rte->relid);
    char       *name;
    Oid         nsp;
    Oid         check_as;

    if (relkind == RELKIND_VIEW)
        return;                 /* a view body's placeholder; views are expanded */
    name = get_rel_name(rte->relid);
    if (relkind != RELKIND_RELATION && relkind != RELKIND_PARTITIONED_TABLE &&
        relkind != RELKIND_MATVIEW)
        refuse(c, psprintf("reads %s, which is not a table, partition, view or "
                           "materialized view", name ? name : "a relation"));
#if PG_VERSION_NUM >= 160000
    if (rte->perminfoindex == 0)
        refuse(c, psprintf("reads %s, which carries no permission check", name));
    check_as = getRTEPermissionInfo(((Query *) linitial(c->queries))->rteperminfos,
                                    rte)->checkAsUser;
#else
    check_as = rte->checkAsUser;
#endif
    nsp = get_rel_namespace(rte->relid);
    if (nsp == PG_CATALOG_NAMESPACE || nsp == PG_TOAST_NAMESPACE ||
        nsp == get_namespace_oid("information_schema", true))
        refuse(c, psprintf("reads %s, a system catalog", name));
    if (OidIsValid(getExtensionOfObject(RelationRelationId, rte->relid)) &&
        check_enable_rls(rte->relid, check_as, true) != RLS_ENABLED)
        refuse(c, psprintf("reads %s, an extension's table whose rows row security does "
                           "not confine for this session", name));
}

static void
check_rte(SqlTextCheck *c, RangeTblEntry *rte)
{
    if (rte->rtekind == RTE_RELATION && !c->in_policy)
    {
        check_relation(c, rte);
        if (rte->tablesample != NULL)
            classify_function(c, rte->tablesample->tsmhandler);
    }
    /* A row-security policy expression is the table owner's: it may not
     * write, but it may read what the session's own text may not. */
    if (rte->securityQuals != NIL)
    {
        bool        was = c->in_policy;

        c->in_policy = true;
        (void) check_walker((Node *) rte->securityQuals, c);
        c->in_policy = was;
        rte->securityQuals = NIL;   /* walked; the copy is never run */
    }
}

static void
check_query(SqlTextCheck *c, Query *q)
{
    ListCell   *lc;

    check_stack_depth();
    if (q->commandType != CMD_SELECT || q->utilityStmt != NULL)
        refuse(c, "runs a statement other than a SELECT");
    if (q->rowMarks != NIL)
        refuse(c, "locks rows (FOR UPDATE or FOR SHARE)");
    if (q->hasModifyingCTE)
        refuse(c, "modifies data in a WITH query");
    foreach(lc, list_concat_copy(list_concat_copy(q->sortClause, q->groupClause),
                                 q->distinctClause))
    {
        SortGroupClause *sgc = lfirst_node(SortGroupClause, lc);

        if (OidIsValid(sgc->eqop))
            classify_function(c, get_opcode(sgc->eqop));
        if (OidIsValid(sgc->sortop))
            classify_function(c, get_opcode(sgc->sortop));
    }
    foreach(lc, q->windowClause)
    {
        WindowClause *wc = lfirst_node(WindowClause, lc);

        if (OidIsValid(wc->startInRangeFunc))
            classify_function(c, wc->startInRangeFunc);
        if (OidIsValid(wc->endInRangeFunc))
            classify_function(c, wc->endInRangeFunc);
    }
    c->queries = lcons(q, c->queries);
    /* the relations first: a catalog read is refused as one, not by the
     * first comparison its view body makes */
    foreach(lc, q->rtable)
    {
        RangeTblEntry *rte = lfirst_node(RangeTblEntry, lc);

        if (rte->rtekind == RTE_RELATION && !c->in_policy)
            check_relation(c, rte);
    }
    (void) query_tree_walker(q, check_walker, c, QTW_EXAMINE_RTES_BEFORE);
    c->queries = list_delete_first(c->queries);
}

static bool
check_walker(Node *node, SqlTextCheck *c)
{
    Oid         type;

    if (node == NULL)
        return false;
    check_stack_depth();
    if (IsA(node, Query))
    {
        check_query(c, (Query *) node);
        return false;
    }
    if (IsA(node, RangeTblEntry))
    {
        check_rte(c, (RangeTblEntry *) node);
        return false;
    }
    if (IsA(node, NextValueExpr))
        refuse(c, "advances a sequence");
    if (IsA(node, CoerceToDomain) &&
        ((CoerceToDomain *) node)->resulttype >= FirstNormalObjectId)
        refuse(c, psprintf("coerces to the domain %s, whose constraints run unclassified code",
                           format_type_be(((CoerceToDomain *) node)->resulttype)));
    if (IsA(node, SQLValueFunction) && !c->in_policy)
    {
        switch (((SQLValueFunction *) node)->op)
        {
            case SVFOP_CURRENT_ROLE:
            case SVFOP_CURRENT_USER:
            case SVFOP_USER:
            case SVFOP_SESSION_USER:
            case SVFOP_CURRENT_CATALOG:
            case SVFOP_CURRENT_SCHEMA:
                refuse(c, "reads the session's identity or schema");
                break;
            default:
                break;
        }
    }
    if (IsA(node, Aggref))
        classify_aggregate(c, ((Aggref *) node)->aggfnoid);
    if (IsA(node, WindowFunc))
        classify_aggregate(c, ((WindowFunc *) node)->winfnoid);
    if (!c->in_policy)
    {
        type = expression_type(node);
        if (OidIsValid(type) && !type_admitted(c, type, 0))
            refuse(c, psprintf("uses the type %s, which is not built-in or pgvector's",
                               format_type_be(type)));
    }
    (void) check_functions_in_node(node, check_function, c);
    return expression_tree_walker(node, check_walker, c);
}

/* Before analysis: the relations named without a schema; and since
 * analysis runs input functions and looks names up, a cast to a catalog
 * type, or a constant passed where a function of that name and arity takes
 * one, is refused before it can be looked up -- whether the name exists
 * would otherwise show. */
static bool
raw_walker(Node *node, SqlTextCheck *c)
{
    if (node == NULL)
        return false;
    check_stack_depth();
    if (IsA(node, RangeVar))
    {
        RangeVar   *rv = (RangeVar *) node;

        if (rv->schemaname == NULL)
            c->unqualified = lappend(c->unqualified, rv->relname);
        return false;
    }
    if (IsA(node, TypeCast))
    {
        TypeName   *tn = ((TypeCast *) node)->typeName;
        const char *tname = strVal(llast(tn->names));

        if ((strncmp(tname, "reg", 3) == 0 && strcmp(tname, "regconfig") != 0 &&
             strcmp(tname, "regdictionary") != 0) ||
            strcmp(tname, "oid") == 0)
            refuse(c, psprintf("casts to %s, which looks up the catalogs", tname));
    }
    if (IsA(node, FuncCall))
    {
        FuncCall   *fc = (FuncCall *) node;
        int         nargs = list_length(fc->args);
        FuncCandidateList cand = FuncnameGetCandidates(fc->funcname, nargs, NIL,
                                                       false, false, false, true);

        for (; cand != NULL; cand = cand->next)
        {
            int         i;

            for (i = 0; i < nargs && i < cand->nargs; i++)
                if (catalog_type(cand->args[i]) && IsA(list_nth(fc->args, i), A_Const))
                    refuse(c, psprintf("passes a constant to %s where it takes a catalog "
                                       "name", NameListToString(fc->funcname)));
        }
    }
    return raw_expression_tree_walker(node, raw_walker, c);
}

/* A relation the analysed text names without a schema. */
static bool
unqualified_walker(Node *node, SqlTextCheck *c)
{
    check_stack_depth();

    if (node == NULL)
        return false;
    if (IsA(node, Query))
        return query_tree_walker((Query *) node, unqualified_walker, c,
                                 QTW_EXAMINE_RTES_BEFORE);
    if (IsA(node, RangeTblEntry))
    {
        RangeTblEntry *rte = (RangeTblEntry *) node;
        ListCell   *lc;

        if (rte->rtekind == RTE_RELATION)
        {
            char       *name = get_rel_name(rte->relid);

            foreach(lc, c->unqualified)
                if (name != NULL && strcmp(name, (char *) lfirst(lc)) == 0)
                    refuse(c, psprintf("names the relation %s without its schema, which "
                                       "could bind to the engine's own WITH queries", name));
        }
        return false;
    }
    return expression_tree_walker(node, unqualified_walker, c);
}

/* Report a parse or analysis error at its place in the text. */
static void
sql_text_error_callback(void *arg)
{
    const char *text = (const char *) arg;
    int         pos = geterrposition();

    if (pos > 0)
    {
        errposition(0);
        internalerrposition(pos);
        internalerrquery(text);
    }
    errcontext("pdb_sql() text");
}

/*
 * Check a pdb_sql() text in the session's mode, and return it to inline:
 * followed by a newline, so a trailing line comment ends before the
 * engine's closing parenthesis.
 */
const char *
cypher_sql_text_checked(const char *text, CypherSqlTextMode mode)
{
    ErrorContextCallback errcb;
    SqlTextCheck c;
    List       *raw;
    RawStmt    *rs;
    SelectStmt *sel;

    check_stack_depth();
    memset(&c, 0, sizeof(c));
    c.mode = mode;
    c.text = text;

    errcb.callback = sql_text_error_callback;
    errcb.arg = (void *) text;
    errcb.previous = error_context_stack;
    error_context_stack = &errcb;

    raw = raw_parser(text, RAW_PARSE_DEFAULT);
    if (list_length(raw) != 1)
        refuse(&c, psprintf("holds %d statements; it must be one SELECT", list_length(raw)));
    rs = linitial_node(RawStmt, raw);
    if (rs->stmt_location != 0 || rs->stmt_len != 0)
        refuse(&c, "holds a semicolon; it must be one SELECT");
    if (!IsA(rs->stmt, SelectStmt))
        refuse(&c, "is not a SELECT");
    for (sel = (SelectStmt *) rs->stmt; sel != NULL; sel = sel->larg)
        if (sel->intoClause != NULL)
            refuse(&c, "creates a table (SELECT INTO)");

    if (mode == CYPHER_SQL_TEXT_SCOPED)
    {
        ParseState *pstate;
        Query      *query;
        List       *rewritten;

        c.plexaridb_ext = get_extension_oid("plexaridb", true);
        c.vector_ext = get_extension_oid("vector", true);
        (void) raw_walker(rs->stmt, &c);

        pstate = make_parsestate(NULL);
        pstate->p_sourcetext = text;
        query = transformTopLevelStmt(pstate, rs);
        free_parsestate(pstate);
        (void) unqualified_walker((Node *) query, &c);

        rewritten = QueryRewrite(query);
        if (list_length(rewritten) != 1)
            refuse(&c, "rewrites to more than one statement");
        check_query(&c, linitial_node(Query, rewritten));
    }

    error_context_stack = errcb.previous;
    return psprintf("%s\n", text);
}
