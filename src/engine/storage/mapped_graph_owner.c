/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * mapped_graph_owner.c -- a mapped graph reads its sources as its owner.
 *
 * A registered graph has one owner, the role that first registered into it
 * (pdb_mapped_graph_owner).  Whatever reads its sources on the graph's
 * behalf -- a refresh, the janitor, the WAL apply worker, a registration's
 * sync -- runs as that owner inside a security-restricted operation, the
 * model of REFRESH MATERIALIZED VIEW: a view's function or a policy the
 * owner wrote never runs as a superuser who did not choose to run it.
 *
 *   _pdb_mapped_as_owner(graph, action, args)  switches to the owner and
 *       runs one of a fixed set of actions; the caller must have the
 *       privileges of the owner.
 *   _pdb_mapped_owner_guard(graph)  is the first statement of each
 *       refresh function, which then runs only inside that switch, for its
 *       own graph.
 *   _pdb_mapped_as_caller(action)  is the one way back out of the switch,
 *       for a fixed action over the extension's own tables (the store
 *       build, ANALYZE).
 *   _pdb_mapped_claim_owner(graph_id)  records a registration's claim to
 *       own the graph.
 *   _pdb_mapped_owner_check, _pdb_mapped_owns and
 *       _pdb_mapped_release_owner  check, test and forget ownership.
 *   _pdb_mapped_change_log_guard  is the change log's statement trigger.
 *   pdb_mapped_refresh_isolated  is the background workers' loop, which
 *       refreshes one graph at a time.
 */

#include "postgres.h"
#include "fmgr.h"
#include "miscadmin.h"

#include "access/relation.h"
#include "access/table.h"
#include "access/xact.h"
#include "catalog/namespace.h"
#include "catalog/pg_authid.h"
#include "catalog/pg_class.h"
#include "catalog/pg_depend.h"
#include "catalog/pg_rewrite.h"
#include "catalog/pg_namespace.h"
#include "catalog/pg_type.h"
#include "commands/trigger.h"
#include "executor/spi.h"
#include "funcapi.h"
#include "lib/stringinfo.h"
#include "nodes/primnodes.h"
#include "rewrite/rewriteHandler.h"
#include "utils/acl.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/resowner.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"

#include "plexaridb.h"
#include "pdb_error_codes.h"
#include "tenant_guard.h"

PG_FUNCTION_INFO_V1(_pdb_mapped_as_owner);
PG_FUNCTION_INFO_V1(_pdb_mapped_owner_guard);
PG_FUNCTION_INFO_V1(_pdb_mapped_as_caller);
PG_FUNCTION_INFO_V1(_pdb_mapped_claim_owner);
PG_FUNCTION_INFO_V1(_pdb_mapped_owner_check);
PG_FUNCTION_INFO_V1(_pdb_mapped_owns);
PG_FUNCTION_INFO_V1(_pdb_mapped_release_owner);
PG_FUNCTION_INFO_V1(_pdb_mapped_change_log_guard);
PG_FUNCTION_INFO_V1(_pdb_mapped_mappings_guard);
PG_FUNCTION_INFO_V1(_pdb_mapped_graph_row_guard);
PG_FUNCTION_INFO_V1(_pdb_mapped_anchor_put);
PG_FUNCTION_INFO_V1(_pdb_mapped_anchor_drop);
PG_FUNCTION_INFO_V1(_pdb_mapped_anchor_columns);
PG_FUNCTION_INFO_V1(_pdb_mapped_anchor_internal);
PG_FUNCTION_INFO_V1(_pdb_mapped_require_verified);

/*
 * The owner switch in force in this backend.  It is a static variable, not
 * a setting, so nothing a role can SET reaches it.  caller is the role the
 * outermost switch started from, which the store build runs as.
 */
typedef struct OwnerSwitch
{
    bool        active;
    int32       graph_id;
    Oid         owner;
    Oid         caller;
    int         caller_sec;
} OwnerSwitch;

static OwnerSwitch owner_switch = {false, 0, InvalidOid, InvalidOid, 0};

static Oid anchor_namespace(void);

/* The extension's schema, quoted, for the fixed SQL below (palloc'd). */
static char *
ext_schema(void)
{
    Oid         nsp = pdb_extension_namespace();
    char       *name = OidIsValid(nsp) ? get_namespace_name(nsp) : NULL;

    if (name == NULL)
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_SCHEMA),
                 errmsg("the plexaridb extension's schema is not found")));
    return pstrdup(quote_identifier(name));
}

/*
 * Run one statement as the owner of an extension table no role is granted.
 * The caller is connected to SPI.
 */
static int
spi_as_table_owner(const char *relname, const char *sql, int nargs,
                   Oid *types, Datum *values, bool read_only)
{
    Oid             save_userid;
    int             save_sec;
    volatile int    ret = 0;
    int             nest;
    Oid             owner = pdb_rel_owner(relname);

    if (!OidIsValid(owner))
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_TABLE),
                 errmsg("the plexaridb table %s is not found", relname)));
    GetUserIdAndSecContext(&save_userid, &save_sec);
    nest = pdb_owner_search_path_pin();
    SetUserIdAndSecContext(owner, save_sec | SECURITY_LOCAL_USERID_CHANGE |
                           SECURITY_RESTRICTED_OPERATION);
    PG_TRY();
    {
        ret = SPI_execute_with_args(sql, nargs, types, values, NULL, read_only, 0);
    }
    PG_FINALLY();
    {
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
    return ret;
}

/* The graph's name, for messages: its mappings' name, else pdb_graphs'. */
static char *
graph_display_name(int32 graph_id)
{
    StringInfoData sql;
    Oid         types[1] = {INT4OID};
    Datum       vals[1];
    char       *name = NULL;
    char       *nsp = ext_schema();

    vals[0] = Int32GetDatum(graph_id);
    initStringInfo(&sql);
    appendStringInfo(&sql,
                     "SELECT COALESCE((SELECT m.graph_name FROM %s.pdb_mapped_graph_mappings m"
                     " WHERE m.graph_id = $1 LIMIT 1),"
                     " (SELECT g.graph_name FROM %s.pdb_graphs g WHERE g.graph_id = $1))",
                     nsp, nsp);
    if (spi_as_table_owner("pdb_mapped_graph_mappings", sql.data, 1, types, vals,
                           false) == SPI_OK_SELECT && SPI_processed > 0)
        name = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
    return name ? name : psprintf("%d", graph_id);
}

/* The graph registered under this name, or -1. */
static int32
graph_id_by_name(const char *graph_name)
{
    StringInfoData sql;
    Oid         types[1] = {TEXTOID};
    Datum       vals[1];
    bool        isnull;
    int32       gid = -1;

    vals[0] = CStringGetTextDatum(graph_name);
    initStringInfo(&sql);
    appendStringInfo(&sql,
                     "SELECT m.graph_id FROM %s.pdb_mapped_graph_mappings m"
                     " WHERE m.graph_name = $1 LIMIT 1", ext_schema());
    if (spi_as_table_owner("pdb_mapped_graph_mappings", sql.data, 1, types, vals,
                           false) == SPI_OK_SELECT && SPI_processed > 0)
    {
        Datum       d = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
                                      1, &isnull);

        if (!isnull)
            gid = DatumGetInt32(d);
    }
    return gid;
}

/* The owner row: false when the graph has none. */
static bool
owner_row(int32 graph_id, Oid *owner_oid, char **owner_name)
{
    StringInfoData sql;
    Oid         types[1] = {INT4OID};
    Datum       vals[1];
    bool        isnull;

    vals[0] = Int32GetDatum(graph_id);
    initStringInfo(&sql);
    appendStringInfo(&sql,
                     "SELECT o.owner_oid, o.owner_name::text FROM %s.pdb_mapped_graph_owner o"
                     " WHERE o.graph_id = $1", ext_schema());
    if (spi_as_table_owner("pdb_mapped_graph_owner", sql.data, 1, types, vals,
                           false) != SPI_OK_SELECT || SPI_processed == 0)
        return false;
    *owner_oid = DatumGetObjectId(SPI_getbinval(SPI_tuptable->vals[0],
                                                SPI_tuptable->tupdesc, 1, &isnull));
    *owner_name = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2);
    return true;
}

/* Whether any mapping names the graph.  The caller is connected to SPI. */
static bool
graph_has_mappings(int32 graph_id)
{
    Oid types[1] = {INT4OID};
    Datum vals[1];
    bool isnull;

    vals[0] = Int32GetDatum(graph_id);
    if (spi_as_table_owner("pdb_mapped_graph_mappings",
                           psprintf("SELECT EXISTS (SELECT 1 FROM %s.pdb_mapped_graph_mappings m"
                                    " WHERE m.graph_id = $1)",
                                    ext_schema()),
                           1, types, vals, false) != SPI_OK_SELECT ||
        SPI_processed != 1)
        elog(ERROR, "mapped graph %d: its mappings could not be read", graph_id);
    return DatumGetBool(SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
}

/*
 * The graph's owner, refused (55000) when it has none, when its role was
 * dropped, or when the OID now names another role.  With check, the current
 * role must also have the owner's privileges (42501).  Without raise, a
 * refusal returns InvalidOid.  The caller is connected to SPI.
 */
static Oid
resolve_owner(int32 graph_id, bool check, bool raise)
{
    Oid         owner;
    char       *recorded;
    char       *current;

    if (!owner_row(graph_id, &owner, &recorded))
    {
        if (!raise)
            return InvalidOid;
        {
            char       *g = graph_display_name(graph_id);

            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                     errmsg("mapped graph \"%s\" has no owner", g),
                     errhint("A superuser assigns one with pdb_mapped_graph_set_owner('%s', role).",
                             g)));
        }
    }
    current = GetUserNameFromId(owner, true);
    if (current == NULL || strcmp(current, recorded) != 0)
    {
        if (!raise)
            return InvalidOid;
        {
            char       *g = graph_display_name(graph_id);

            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                     errmsg("the owner of mapped graph \"%s\", role \"%s\", no longer exists",
                            g, recorded),
                     errhint("A superuser assigns one with pdb_mapped_graph_set_owner('%s', role).",
                             g)));
        }
    }
    if (check && !has_privs_of_role(GetUserId(), owner))
    {
        if (!raise)
            return InvalidOid;
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("permission denied for mapped graph \"%s\"",
                        graph_display_name(graph_id)),
                 errdetail("It is owned by role \"%s\".", recorded)));
    }
    return owner;
}

/*
 * A registration a restore brought back (graph_dump.c) is not verified until
 * pdb_mapped_graph_verify has checked it against the restored tables: the
 * restore could not read the sources, which load beside the graph, nor judge
 * the owner's privileges, which are granted after it.  Until then nothing
 * reads its sources on its behalf.  The caller is connected to SPI.
 */
static void
require_verified(int32 graph_id)
{
    StringInfoData sql;
    Oid         types[1] = {INT4OID};
    Datum       vals[1];
    bool        isnull;
    char       *g;

    vals[0] = Int32GetDatum(graph_id);
    initStringInfo(&sql);
    appendStringInfo(&sql,
                     "SELECT EXISTS (SELECT 1 FROM %s.pdb_mapped_graph_mappings m"
                     " WHERE m.graph_id = $1 AND NOT m.verified)", ext_schema());
    if (spi_as_table_owner("pdb_mapped_graph_mappings", sql.data, 1, types, vals,
                           true) != SPI_OK_SELECT || SPI_processed != 1)
        elog(ERROR, "mapped graph %d: whether it is verified could not be read", graph_id);
    if (!DatumGetBool(SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull)))
        return;
    g = graph_display_name(graph_id);
    ereport(ERROR,
            (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
             errmsg("mapped graph \"%s\" was brought back by a restore and is not verified yet", g),
             errdetail("Nothing syncs it or reads its sources until it is checked against the "
                       "restored tables."),
             errhint("A superuser runs SELECT * FROM pdb_mapped_graph_verify('%s').", g)));
}

/*
 * _pdb_mapped_require_verified(graph_id) RETURNS void -- the check, for SQL.
 * With NULL it asks for the graph the owner switch runs for, and for none
 * outside it.
 */
Datum
_pdb_mapped_require_verified(PG_FUNCTION_ARGS)
{
    int32       gid;

    if (!PG_ARGISNULL(0))
        gid = PG_GETARG_INT32(0);
    else if (owner_switch.active)
        gid = owner_switch.graph_id;
    else
        PG_RETURN_VOID();
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "_pdb_mapped_require_verified: SPI_connect failed");
    require_verified(gid);
    SPI_finish();
    PG_RETURN_VOID();
}

/* An action is one of a fixed list; anything else is refused. */
static void
validate_mapped_action(const char *action)
{
    static const char *const actions[] = {"refresh", "refresh_incremental", "sync_nodes",
                                          "sync_edges", "sync_join", "verify"};

    for (int i = 0; i < lengthof(actions); i++)
        if (strcmp(action, actions[i]) == 0)
            return;
    ereport(ERROR,
            (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
             errmsg("unknown mapped graph action \"%s\"", action)));
}

/*
 * The fixed statement for each action, over $1 (the graph's name) and $2 (a
 * text array of the action's further arguments).  Its one result column is
 * text.
 */
static char *
action_sql(const char *action)
{
    char       *nsp = ext_schema();

    if (strcmp(action, "refresh") == 0)
        return psprintf("SELECT COALESCE(pg_catalog.jsonb_agg(r), '[]')::text"
                        " FROM %s._pdb_mapped_graph_refresh_body($1) r", nsp);
    if (strcmp(action, "refresh_incremental") == 0)
        return psprintf("SELECT COALESCE(pg_catalog.jsonb_agg(r), '[]')::text"
                        " FROM %s._pdb_mapped_graph_refresh_incremental_body($1) r", nsp);
    if (strcmp(action, "sync_nodes") == 0)
        return psprintf("SELECT %s._pdb_mapped_sync_nodes_body($1, $2[1], $2[2])::text", nsp);
    if (strcmp(action, "sync_edges") == 0)
        return psprintf("SELECT %s._pdb_mapped_sync_edges_body($1, $2[1], $2[2], $2[3]::text[],"
                        " $2[4], $2[5], $2[6])::text", nsp);
    if (strcmp(action, "sync_join") == 0)
        return psprintf("SELECT %s._pdb_mapped_sync_join($2[1]::integer)::text", nsp);
    if (strcmp(action, "verify") == 0)
        return psprintf("SELECT %s._pdb_mapped_verify_body($1, $2[1]::boolean)::text", nsp);
    /* Not in validate_mapped_action's list: no SQL call names it, only
     * pdb_mapped_follow_as_owner below. */
    if (strcmp(action, "follow") == 0)
        return psprintf("SELECT %s._pdb_mapped_follow_node($2[1]::integer, $2[2]::oid, $2[3],"
                        " $2[4], $2[5]::text[])::text",
                        nsp);
    ereport(ERROR,
            (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
             errmsg("unknown mapped graph action \"%s\"", action)));
    return NULL;                /* keep compiler quiet */
}

/*
 * Run an action for a graph as its owner.  The caller is connected to SPI;
 * the result is allocated in the caller's memory context (NULL for a NULL).
 * With check, the current role must have the owner's rights; without, the
 * caller has established by other means that the action is due.
 */
static char *
as_owner_run(int32 graph_id, const char *graph_name, const char *action, Datum args, bool args_null,
             bool check)
{
    Oid owner = resolve_owner(graph_id, check, true);
    char           *sql;
    Oid             save_userid;
    int             save_sec;
    int             nest;
    OwnerSwitch     saved = owner_switch;
    MemoryContext   caller_cxt = CurrentMemoryContext;
    char           *volatile result = NULL;
    Oid             types[2] = {TEXTOID, TEXTARRAYOID};
    Datum           vals[2];
    char            nulls[2] = {' ', args_null ? 'n' : ' '};

    /* Every action but the verify's own reads is refused for a graph not
     * yet verified. */
    if (strcmp(action, "verify") != 0)
        require_verified(graph_id);
    sql = action_sql(action);
    vals[0] = CStringGetTextDatum(graph_name);
    vals[1] = args;

    GetUserIdAndSecContext(&save_userid, &save_sec);
    nest = pdb_owner_search_path_pin();
    SetUserIdAndSecContext(owner, save_sec | SECURITY_LOCAL_USERID_CHANGE |
                           SECURITY_RESTRICTED_OPERATION);
    owner_switch.active = true;
    owner_switch.graph_id = graph_id;
    owner_switch.owner = owner;
    owner_switch.caller = saved.active ? saved.caller : save_userid;
    owner_switch.caller_sec = saved.active ? saved.caller_sec : save_sec;
    PG_TRY();
    {
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "mapped graph owner switch: SPI_connect failed");
        if (SPI_execute_with_args(sql, 2, types, vals, nulls, false, 0) != SPI_OK_SELECT)
            elog(ERROR, "mapped graph action \"%s\" did not run", action);
        if (SPI_processed > 0)
        {
            char       *v = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);

            if (v != NULL)
                result = MemoryContextStrdup(caller_cxt, v);
        }
        SPI_finish();
    }
    PG_FINALLY();
    {
        owner_switch = saved;
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
    return result;
}

/*
 * pdb_mapped_follow_as_owner -- the sync of one source row a Cypher write
 * just created or deleted, run as the graph's recorded owner like every
 * other sync of the graph.  The writer need not have the owner's rights:
 * the access method checked its right to write the source row before it
 * wrote, and the follow only brings the graph in step with that row.  The
 * sync reads the source and evaluates what the source's types define, which
 * is why it runs as the role that chose the source and not as the
 * extension's owner.  Returns the node's id, or -1 when its row is gone.
 * The caller is connected to SPI; not SQL-callable.
 */
int64
pdb_mapped_follow_as_owner(int32 graph_id, Oid source, const char *schema, const char *table,
                           Datum pk)
{
    Datum elems[5];
    ArrayType *args;
    char *result;
    Oid out;
    bool varlena;

    getTypeOutputInfo(TEXTARRAYOID, &out, &varlena);
    elems[0] = CStringGetTextDatum(psprintf("%d", graph_id));
    elems[1] = CStringGetTextDatum(psprintf("%u", source));
    elems[2] = CStringGetTextDatum(schema);
    elems[3] = CStringGetTextDatum(table);
    elems[4] = CStringGetTextDatum(OidOutputFunctionCall(out, pk));
    args = construct_array(elems, 5, TEXTOID, -1, false, TYPALIGN_INT);
    result = as_owner_run(graph_id, graph_display_name(graph_id), "follow", PointerGetDatum(args),
                          false, false);
    return result ? pg_strtoint64(result) : -1;
}

/*
 * _pdb_mapped_as_owner(graph_name, action, args) RETURNS text
 */
Datum
_pdb_mapped_as_owner(PG_FUNCTION_ARGS)
{
    char       *graph_name;
    char       *action;
    int32       gid;
    char       *result;
    MemoryContext fn_cxt = CurrentMemoryContext;

    if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
        ereport(ERROR,
                (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                 errmsg("a mapped graph action needs a graph and an action")));
    graph_name = text_to_cstring(PG_GETARG_TEXT_PP(0));
    action = text_to_cstring(PG_GETARG_TEXT_PP(1));
    validate_mapped_action(action);
    /*
     * The actions are owner tools that write outside the node triggers, so
     * a session that sets plexaridb.tenant_id or plexaridb.current_user_id
     * is refused here, before the graph's name is looked up.
     */
    pdb_tenant_refuse_owner_tool("mapped graph sync");

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "_pdb_mapped_as_owner: SPI_connect failed");
    gid = graph_id_by_name(graph_name);
    if (gid < 0)
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_OBJECT),
                 errmsg("Mapped graph \"%s\" does not exist", graph_name)));
    result = as_owner_run(gid, graph_name, action, PG_ARGISNULL(2) ? (Datum)0 : PG_GETARG_DATUM(2),
                          PG_ARGISNULL(2), true);
    if (result != NULL)
        result = MemoryContextStrdup(fn_cxt, result);
    SPI_finish();
    if (result == NULL)
        PG_RETURN_NULL();
    PG_RETURN_TEXT_P(cstring_to_text(result));
}

/*
 * _pdb_mapped_owner_guard(graph_name) RETURNS void -- refuses unless this
 * runs inside the owner switch, for this graph, as its owner.
 */
Datum
_pdb_mapped_owner_guard(PG_FUNCTION_ARGS)
{
    int32       gid = -1;

    if (owner_switch.active && !PG_ARGISNULL(0))
    {
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "_pdb_mapped_owner_guard: SPI_connect failed");
        gid = graph_id_by_name(text_to_cstring(PG_GETARG_TEXT_PP(0)));
        SPI_finish();
    }
    if (!owner_switch.active || gid != owner_switch.graph_id ||
        GetUserId() != owner_switch.owner || !InSecurityRestrictedOperation())
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("a mapped graph's refresh runs only as its owner"),
                 errhint("Call pdb_mapped_graph_refresh or pdb_mapped_graph_refresh_incremental.")));
    PG_RETURN_VOID();
}

/*
 * _pdb_mapped_as_caller(action) RETURNS void -- inside the owner switch,
 * runs a fixed action over the extension's own tables as the role the switch
 * started from; outside it, as the current role.
 */
Datum
_pdb_mapped_as_caller(PG_FUNCTION_ARGS)
{
    char           *action = text_to_cstring(PG_GETARG_TEXT_PP(0));
    char           *nsp = ext_schema();
    char           *sql;
    OwnerSwitch     saved = owner_switch;
    Oid             save_userid;
    int             save_sec;
    int             nest;

    if (strcmp(action, "build") == 0)
        sql = psprintf("SELECT %s.pdb_graph_store_build()", nsp);
    else if (strcmp(action, "analyze_edges") == 0)
        sql = psprintf("ANALYZE %s.pdb_edges_topology", nsp);
    else
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("unknown mapped graph action \"%s\"", action)));

    if (saved.active &&
        (GetUserId() != saved.owner || !InSecurityRestrictedOperation()))
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("a mapped graph's refresh steps run only as its owner")));

    GetUserIdAndSecContext(&save_userid, &save_sec);
    nest = pdb_owner_search_path_pin();
    if (saved.active)
        SetUserIdAndSecContext(saved.caller, saved.caller_sec);
    owner_switch.active = false;
    PG_TRY();
    {
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "_pdb_mapped_as_caller: SPI_connect failed");
        if (SPI_execute(sql, false, 0) < 0)
            elog(ERROR, "mapped graph action \"%s\" did not run", action);
        SPI_finish();
    }
    PG_FINALLY();
    {
        owner_switch = saved;
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
    PG_RETURN_VOID();
}

/*
 * _pdb_mapped_claim_owner(graph_id) RETURNS void -- the first registrant
 * owns the graph; a later one must have the owner's privileges.
 */
Datum
_pdb_mapped_claim_owner(PG_FUNCTION_ARGS)
{
    int32       gid = PG_GETARG_INT32(0);
    Oid         me = GetUserId();
    Oid         types[3] = {INT4OID, OIDOID, TEXTOID};
    Datum       vals[3];
    Oid         owner;
    char       *name;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "_pdb_mapped_claim_owner: SPI_connect failed");
    vals[0] = Int32GetDatum(gid);
    vals[1] = ObjectIdGetDatum(me);
    vals[2] = CStringGetTextDatum(GetUserNameFromId(me, false));
    /* The first registrant owns a graph that has no registration yet.  A
     * graph that has registrations and no owner lost its owner row; whoever
     * registered next would become the owner of what another role
     * registered, so only a superuser's pdb_mapped_graph_set_owner gives it
     * one. */
    if (!owner_row(gid, &owner, &name) && graph_has_mappings(gid))
    {
        char *g = graph_display_name(gid);

        ereport(
            ERROR,
            (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
             errmsg("mapped graph \"%s\" has no owner", g),
             errhint("A superuser assigns one with pdb_mapped_graph_set_owner('%s', role).", g)));
    }
    if (spi_as_table_owner("pdb_mapped_graph_owner",
                           psprintf("INSERT INTO %s.pdb_mapped_graph_owner"
                                    " (graph_id, owner_oid, owner_name) VALUES ($1, $2, $3)"
                                    " ON CONFLICT (graph_id) DO NOTHING", ext_schema()),
                           3, types, vals, false) != SPI_OK_INSERT)
        elog(ERROR, "_pdb_mapped_claim_owner: the owner row was not written");
    /* Another transaction's claim this snapshot cannot see is a retry. */
    if (!owner_row(gid, &owner, &name))
        ereport(ERROR,
                (errcode(ERRCODE_T_R_SERIALIZATION_FAILURE),
                 errmsg("mapped graph \"%s\" was claimed by a concurrent registration",
                        graph_display_name(gid))));
    (void) resolve_owner(gid, true, true);
    /* A registration into a graph a restore brought back waits for its
     * verify: the registration's sync would read the sources. */
    require_verified(gid);
    SPI_finish();
    PG_RETURN_VOID();
}

/* _pdb_mapped_owner_check(graph_id) RETURNS void */
Datum
_pdb_mapped_owner_check(PG_FUNCTION_ARGS)
{
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "_pdb_mapped_owner_check: SPI_connect failed");
    (void) resolve_owner(PG_GETARG_INT32(0), true, true);
    SPI_finish();
    PG_RETURN_VOID();
}

/* _pdb_mapped_owns(graph_id) RETURNS boolean -- the check, as an answer. */
Datum
_pdb_mapped_owns(PG_FUNCTION_ARGS)
{
    Oid         owner;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "_pdb_mapped_owns: SPI_connect failed");
    owner = resolve_owner(PG_GETARG_INT32(0), true, false);
    SPI_finish();
    PG_RETURN_BOOL(OidIsValid(owner));
}

/*
 * _pdb_mapped_release_owner(graph_id) RETURNS void -- forgets the owner of
 * a graph that has no mapping left.  The caller must have the owner's
 * privileges, or the graph must have no valid owner.
 */
Datum
_pdb_mapped_release_owner(PG_FUNCTION_ARGS)
{
    int32       gid = PG_GETARG_INT32(0);
    Oid         types[1] = {INT4OID};
    Datum       vals[1];
    Oid         owner;
    char       *name;
    char       *nsp;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "_pdb_mapped_release_owner: SPI_connect failed");
    nsp = ext_schema();
    if (owner_row(gid, &owner, &name))
    {
        char       *current = GetUserNameFromId(owner, true);

        if (current != NULL && strcmp(current, name) == 0 &&
            !has_privs_of_role(GetUserId(), owner))
            ereport(ERROR,
                    (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                     errmsg("permission denied for mapped graph \"%s\"",
                            graph_display_name(gid)),
                     errdetail("It is owned by role \"%s\".", name)));
        vals[0] = Int32GetDatum(gid);
        if (spi_as_table_owner("pdb_mapped_graph_owner",
                               psprintf("DELETE FROM %s.pdb_mapped_graph_owner o"
                                        " WHERE o.graph_id = $1 AND NOT EXISTS"
                                        " (SELECT 1 FROM %s.pdb_mapped_graph_mappings m"
                                        " WHERE m.graph_id = $1)", nsp, nsp),
                               1, types, vals, false) != SPI_OK_DELETE)
            elog(ERROR, "_pdb_mapped_release_owner: the owner row was not removed");
    }
    SPI_finish();
    PG_RETURN_VOID();
}

/*
 * _pdb_mapped_change_log_guard() -- a statement trigger on the change log:
 * only a role with its owner's privileges writes it (the change-log triggers,
 * which run as that owner, and the workers), or a refresh inside the owner
 * switch.  A role an administrator granted the table cannot forge a change
 * that makes a refresh read, or erase one.
 */
Datum
_pdb_mapped_change_log_guard(PG_FUNCTION_ARGS)
{
    TriggerData *td = (TriggerData *) fcinfo->context;
    Oid         log_owner;

    if (!CALLED_AS_TRIGGER(fcinfo) || !TRIGGER_FIRED_FOR_STATEMENT(td->tg_event))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("_pdb_mapped_change_log_guard runs as a statement trigger")));
    if (owner_switch.active && GetUserId() == owner_switch.owner)
        return PointerGetDatum(NULL);
    log_owner = td->tg_relation->rd_rel->relowner;
    if (!has_privs_of_role(GetUserId(), log_owner))
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("permission denied for the mapped graph change log"),
                 errdetail("The change log is written by the incremental triggers and the refresh.")));
    return PointerGetDatum(NULL);
}

/*
 * The registration tables are granted to every role that registers mapped
 * graphs, and a refresh reads them as the graph's owner.  The two row
 * triggers below hold a writer of those tables to the graphs it has the
 * owner's rights on, whatever statement the write comes from.
 */

/* A column of a trigger's row by name; *isnull tells a null. */
static Datum
guard_attr(HeapTuple tup, TupleDesc desc, const char *name, bool *isnull)
{
    int att = SPI_fnumber(desc, name);

    if (att <= 0)
        elog(ERROR, "the guarded table has no column %s", name);
    return heap_getattr(tup, att, desc, isnull);
}

/*
 * Whether the current user may read nothing of `rel`: neither the table
 * nor any column of it.  *missing is set when the relation is gone.
 */
static bool
missing_ok_select(Oid rel, bool *missing)
{
    if (pg_class_aclcheck_ext(rel, GetUserId(), ACL_SELECT, missing) == ACLCHECK_OK)
        return false;
    if (*missing)
        return true;
    return pg_attribute_aclcheck_all(rel, GetUserId(), ACL_SELECT, ACLMASK_ANY) != ACLCHECK_OK;
}

/* Whether the current role writes the guarded table as one of its owner's
 * roles: a superuser, the extension's owner, and the extension's definer
 * functions, which run as that owner. */
static bool
guard_table_owner(TriggerData *td)
{
    return has_privs_of_role(GetUserId(), td->tg_relation->rd_rel->relowner);
}

/* Refuse unless the current role has the rights of the graph's recorded
 * owner; a graph with no owner row is refused too.  A refresh inside the
 * owner switch is the owner.  The caller is connected to SPI. */
static void
guard_graph_owner(int32 graph_id)
{
    if (owner_switch.active && owner_switch.graph_id == graph_id &&
        GetUserId() == owner_switch.owner)
        return;
    (void)resolve_owner(graph_id, true, true);
}

/* Refuse a mapping whose graph_name is not the name pdb_graphs holds for its
 * graph_id: the registration functions find a graph by name and its owner
 * by id, and the two must be one graph.  The caller is connected to SPI. */
static void
guard_graph_name(int32 graph_id, const char *graph_name)
{
    Oid types[1] = {INT4OID};
    Datum vals[1];
    char *held = NULL;

    vals[0] = Int32GetDatum(graph_id);
    if (spi_as_table_owner(
            "pdb_graphs",
            psprintf("SELECT g.graph_name FROM %s.pdb_graphs g WHERE g.graph_id = $1",
                     ext_schema()),
            1, types, vals, false) == SPI_OK_SELECT &&
        SPI_processed == 1)
        held = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
    if (held == NULL || strcmp(held, graph_name) != 0)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("a mapping must carry the name of the graph its graph_id names"),
                 errdetail("The mapping names \"%s\"; graph %d is %s%s%s.", graph_name, graph_id,
                           held ? "\"" : "", held ? held : "not in pdb_graphs", held ? "\"" : "")));
}

/* Refuse an anchor that is not a view of the anchors' schema over the
 * mapping's own source: dropping a graph drops the anchors its mappings
 * name, and an anchor is what keeps another graph's source from being
 * dropped or altered. */
static void
guard_anchor(Oid anchor, Oid source)
{
    HeapTuple tp = SearchSysCache1(RELOID, ObjectIdGetDatum(anchor));
    bool ok = false;

    if (HeapTupleIsValid(tp))
    {
        Form_pg_class c = (Form_pg_class)GETSTRUCT(tp);

        /* An anchor belongs to its graph's owner, so one of another
         * owner's graph over the same source is refused here.  One role
         * that owns both graphs may name either's. */
        ok = c->relkind == RELKIND_VIEW && c->relnamespace == anchor_namespace() &&
             has_privs_of_role(GetUserId(), c->relowner);
        ReleaseSysCache(tp);
    }
    if (ok && OidIsValid(source))
    {
        Oid types[2] = {OIDOID, OIDOID};
        Datum vals[2];
        bool isnull;

        vals[0] = ObjectIdGetDatum(anchor);
        vals[1] = ObjectIdGetDatum(source);
        ok = SPI_execute_with_args(
                 "SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_rewrite r"
                 " JOIN pg_catalog.pg_depend d ON d.classid OPERATOR(pg_catalog.=) "
                 "'pg_catalog.pg_rewrite'::pg_catalog.regclass"
                 " AND d.objid OPERATOR(pg_catalog.=) r.oid"
                 " AND d.refclassid OPERATOR(pg_catalog.=) "
                 "'pg_catalog.pg_class'::pg_catalog.regclass"
                 " WHERE r.ev_class OPERATOR(pg_catalog.=) $1"
                 " AND d.refobjid OPERATOR(pg_catalog.=) $2)",
                 2, types, vals, NULL, true, 1) == SPI_OK_SELECT &&
             SPI_processed == 1 &&
             DatumGetBool(SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
    }
    else
        ok = false;
    if (!ok)
        ereport(ERROR, (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                        errmsg("a mapping's anchor must be the anchor of its own source")));
}

/*
 * _pdb_mapped_mappings_guard() -- a row trigger on
 * pdb_mapped_graph_mappings, before every insert, update and delete, and a
 * statement trigger before a truncate, which only the table's owner runs.  A
 * role that is not one of the table owner's must have the rights of the
 * recorded owner of the graph the row names, before the write and after
 * it; the row's graph name and graph id must be one graph; a source it
 * sets must be a relation the role may read; and an anchor it sets must be
 * the anchor of that source.
 */
Datum
_pdb_mapped_mappings_guard(PG_FUNCTION_ARGS)
{
    TriggerData *td = (TriggerData *)fcinfo->context;
    TupleDesc desc;
    HeapTuple oldtup = NULL;
    HeapTuple newtup = NULL;
    HeapTuple result;
    bool isnull;

    if (!CALLED_AS_TRIGGER(fcinfo) || !TRIGGER_FIRED_BEFORE(td->tg_event))
        ereport(ERROR, (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                        errmsg("_pdb_mapped_mappings_guard runs as a trigger before the write")));
    /* A TRUNCATE empties every graph's registrations at once, so it is the
     * table owner's alone. */
    if (TRIGGER_FIRED_BY_TRUNCATE(td->tg_event))
    {
        if (!guard_table_owner(td))
            ereport(ERROR, (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                            errmsg("only the owner of \"%s\" may truncate it",
                                   RelationGetRelationName(td->tg_relation))));
        return PointerGetDatum(NULL);
    }
    if (!TRIGGER_FIRED_FOR_ROW(td->tg_event))
        ereport(
            ERROR,
            (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
             errmsg(
                 "_pdb_mapped_mappings_guard runs for each row of an insert, update or delete")));
    desc = RelationGetDescr(td->tg_relation);
    if (TRIGGER_FIRED_BY_INSERT(td->tg_event))
        result = newtup = td->tg_trigtuple;
    else if (TRIGGER_FIRED_BY_UPDATE(td->tg_event))
    {
        oldtup = td->tg_trigtuple;
        result = newtup = td->tg_newtuple;
    }
    else
        result = oldtup = td->tg_trigtuple;
    if (guard_table_owner(td))
        return PointerGetDatum(result);

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "_pdb_mapped_mappings_guard: SPI_connect failed");
    if (oldtup != NULL)
        guard_graph_owner(DatumGetInt32(guard_attr(oldtup, desc, "graph_id", &isnull)));
    if (newtup != NULL)
    {
        int32 gid = DatumGetInt32(guard_attr(newtup, desc, "graph_id", &isnull));
        Datum d;
        Oid source = InvalidOid;
        Oid anchor = InvalidOid;
        Oid old_source = InvalidOid;
        Oid old_anchor = InvalidOid;

        guard_graph_owner(gid);
        d = guard_attr(newtup, desc, "graph_name", &isnull);
        guard_graph_name(gid, isnull ? "" : TextDatumGetCString(d));
        d = guard_attr(newtup, desc, "source_oid", &isnull);
        if (!isnull)
            source = DatumGetObjectId(d);
        d = guard_attr(newtup, desc, "anchor_oid", &isnull);
        if (!isnull)
            anchor = DatumGetObjectId(d);
        if (oldtup != NULL)
        {
            d = guard_attr(oldtup, desc, "source_oid", &isnull);
            if (!isnull)
                old_source = DatumGetObjectId(d);
            d = guard_attr(oldtup, desc, "anchor_oid", &isnull);
            if (!isnull)
                old_anchor = DatumGetObjectId(d);
        }
        if (OidIsValid(source) && source != old_source)
        {
            bool missing = false;

            /* SELECT on the table, or on any column of it: an owner may
             * hold only the columns the graph reads, and the refresh,
             * which runs as that owner, is what reads them. */
            if (missing_ok_select(source, &missing) || missing)
                ereport(ERROR,
                        (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                         errmsg("a mapping's source must be a relation its writer may read")));
        }
        if (OidIsValid(anchor) && (anchor != old_anchor || source != old_source))
            guard_anchor(anchor, source);
    }
    SPI_finish();
    return PointerGetDatum(result);
}

/*
 * _pdb_mapped_graph_row_guard() -- a row trigger on pdb_graphs, before an
 * update or a delete.  A graph that has an owner row or a registration is
 * renamed, renumbered or deleted only by a role with its owner's rights: the owner row goes
 * with the graph's row, and the mappings find their graph by its name.
 */
Datum
_pdb_mapped_graph_row_guard(PG_FUNCTION_ARGS)
{
    TriggerData *td = (TriggerData *)fcinfo->context;
    TupleDesc desc;
    HeapTuple oldtup;
    HeapTuple result;
    int32 gid;
    bool isnull;
    Oid owner;
    char *name;

    if (!CALLED_AS_TRIGGER(fcinfo) || !TRIGGER_FIRED_FOR_ROW(td->tg_event) ||
        !TRIGGER_FIRED_BEFORE(td->tg_event) || TRIGGER_FIRED_BY_INSERT(td->tg_event))
        ereport(ERROR, (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                        errmsg("_pdb_mapped_graph_row_guard runs as a row trigger before an update "
                               "or a delete")));
    desc = RelationGetDescr(td->tg_relation);
    oldtup = td->tg_trigtuple;
    result = TRIGGER_FIRED_BY_UPDATE(td->tg_event) ? td->tg_newtuple : oldtup;
    if (guard_table_owner(td))
        return PointerGetDatum(result);
    gid = DatumGetInt32(guard_attr(oldtup, desc, "graph_id", &isnull));
    if (TRIGGER_FIRED_BY_UPDATE(td->tg_event))
    {
        char *was = TextDatumGetCString(guard_attr(oldtup, desc, "graph_name", &isnull));
        char *now = TextDatumGetCString(guard_attr(td->tg_newtuple, desc, "graph_name", &isnull));

        if (gid == DatumGetInt32(guard_attr(td->tg_newtuple, desc, "graph_id", &isnull)) &&
            strcmp(was, now) == 0)
            return PointerGetDatum(result);
    }
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "_pdb_mapped_graph_row_guard: SPI_connect failed");
    /* With no owner row and registrations, guard_graph_owner refuses: such
     * a graph waits for a superuser to name its owner. */
    if (owner_row(gid, &owner, &name) || graph_has_mappings(gid))
        guard_graph_owner(gid);
    SPI_finish();
    return PointerGetDatum(result);
}

/*
 * pdb_mapped_refresh_isolated -- the janitor's and the WAL apply worker's
 * refresh: each graph with changes not yet applied (of gids, when given), as
 * its owner, in its own subtransaction.  A graph's failure is reported to the
 * log and backs that graph off (doubling to an hour); the others go on.  A
 * cancel stops the loop.  Returns true when a graph failed or waits out its
 * back-off, so the caller looks again.  Runs inside the caller's transaction
 * with a snapshot pushed; not SQL-callable.
 */
bool
pdb_mapped_refresh_isolated(int ngids, const int32 *gids)
{
    char           *nsp;
    StringInfoData  sql;
    int             n;
    int32          *ids;
    char          **names;
    bool           *due;
    bool            again = false;
    int             i;
    MemoryContext   cxt = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "pdb_mapped_refresh_isolated: SPI_connect failed");
    nsp = ext_schema();
    initStringInfo(&sql);
    appendStringInfo(&sql,
                     "SELECT p.graph_id,"
                     "       (SELECT m.graph_name FROM %s.pdb_mapped_graph_mappings m"
                     "         WHERE m.graph_id = p.graph_id LIMIT 1),"
                     "       COALESCE(rs.retry_after <= pg_catalog.now(), true)"
                     "  FROM (SELECT DISTINCT l.graph_id FROM %s.pdb_mapped_change_log l"
                     "         WHERE l.applied_at IS NULL%s) p"
                     "  LEFT JOIN %s.pdb_mapped_refresh_state rs ON rs.graph_id = p.graph_id"
                     /* A graph a restore brought back waits for its verify,
                      * which the owner switch would refuse; it is not
                      * tried, so it neither backs off nor fills the log. */
                     " WHERE NOT EXISTS (SELECT 1 FROM %s.pdb_mapped_graph_mappings uv"
                     "                    WHERE uv.graph_id = p.graph_id AND NOT uv.verified)"
                     " ORDER BY p.graph_id",
                     nsp, nsp, ngids > 0 ? " AND l.graph_id = ANY($1)" : "", nsp, nsp);
    {
        Oid         types[1] = {INT4ARRAYOID};
        Datum       vals[1] = {(Datum) 0};

        if (ngids > 0)
        {
            Datum      *elems = palloc_extended(sizeof(Datum) * ngids, MCXT_ALLOC_HUGE);

            for (i = 0; i < ngids; i++)
                elems[i] = Int32GetDatum(gids[i]);
            vals[0] = PointerGetDatum(construct_array(elems, ngids, INT4OID, sizeof(int32),
                                                      true, TYPALIGN_INT));
        }
        if (SPI_execute_with_args(sql.data, ngids > 0 ? 1 : 0, types, vals, NULL,
                                  true, 0) != SPI_OK_SELECT)
            elog(ERROR, "pdb_mapped_refresh_isolated: the pending graphs were not read");
    }
    n = (int) SPI_processed;
    ids = MemoryContextAllocExtended(cxt, sizeof(int32) * Max(n, 1), MCXT_ALLOC_HUGE);
    names = MemoryContextAllocExtended(cxt, sizeof(char *) * Max(n, 1), MCXT_ALLOC_HUGE);
    due = MemoryContextAllocExtended(cxt, sizeof(bool) * Max(n, 1), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
    {
        bool        isnull;
        char       *nm;

        ids[i] = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc,
                                             1, &isnull));
        nm = SPI_getvalue(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 2);
        names[i] = nm ? MemoryContextStrdup(cxt, nm) : NULL;
        due[i] = DatumGetBool(SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc,
                                            3, &isnull));
    }

    for (i = 0; i < n; i++)
    {
        ResourceOwner   oldowner = CurrentResourceOwner;
        MemoryContext   oldcxt = CurrentMemoryContext;
        bool            failed = false;

        if (names[i] == NULL)
            continue;           /* no mapping: nothing reads the row */
        if (!due[i])
        {
            again = true;
            continue;
        }

        BeginInternalSubTransaction(NULL);
        MemoryContextSwitchTo(oldcxt);
        PG_TRY();
        {
            (void)as_owner_run(ids[i], names[i], "refresh_incremental", (Datum)0, true, true);
            ReleaseCurrentSubTransaction();
            MemoryContextSwitchTo(oldcxt);
            CurrentResourceOwner = oldowner;
        }
        PG_CATCH();
        {
            ErrorData  *edata;
            bool        cancel;

            MemoryContextSwitchTo(oldcxt);
            edata = CopyErrorData();
            cancel = (edata->sqlerrcode == ERRCODE_QUERY_CANCELED);
            if (!cancel)
                EmitErrorReport();
            FlushErrorState();
            RollbackAndReleaseCurrentSubTransaction();
            MemoryContextSwitchTo(oldcxt);
            CurrentResourceOwner = oldowner;
            if (cancel)
                ReThrowError(edata);
            ereport(WARNING,
                    (errmsg("mapped graph \"%s\" was not refreshed; it is retried after a back-off",
                            names[i])));
            FreeErrorData(edata);
            failed = true;
        }
        PG_END_TRY();

        if (failed)
        {
            Oid         types[1] = {INT4OID};
            Datum       vals[1];

            again = true;
            vals[0] = Int32GetDatum(ids[i]);
            if (SPI_execute_with_args(
                    psprintf("INSERT INTO %s.pdb_mapped_refresh_state AS rs"
                             " (graph_id, last_processed_seq, failures, retry_after)"
                             " VALUES ($1, 0, 1, pg_catalog.now() + interval '10 seconds')"
                             " ON CONFLICT (graph_id) DO UPDATE"
                             " SET failures = rs.failures + 1,"
                             "     retry_after = pg_catalog.now() + LEAST(interval '1 hour',"
                             "         interval '10 seconds' * pg_catalog.power(2, LEAST(rs.failures, 20)))",
                             nsp),
                    1, types, vals, NULL, false, 0) != SPI_OK_INSERT)
                elog(ERROR, "pdb_mapped_refresh_isolated: the back-off was not recorded");
        }
    }
    SPI_finish();
    return again;
}

/*
 * The anchors of topology sources.
 *
 * A topology graph reads its values from tables whose catalog entries know
 * nothing of the graph.  An anchor is an ordinary view in the schema
 * plexaridb_sources over the columns the graph reads from one source table,
 * returning no row (WHERE false).  Through its dependencies PostgreSQL itself
 * refuses a DROP TABLE, a DROP COLUMN or an ALTER COLUMN TYPE that would break
 * the graph; a CASCADE drops the anchor, and the sql_drop event trigger then
 * takes the source, or the dropped property columns, out of the graph.  Its
 * output columns name the graph's columns, and the view binds each to a
 * column number, so after a rename the anchor still tells which column a name
 * meant.
 *
 * Only these functions make or drop an anchor, as the schema's owner, after
 * checking that the caller may change the graph and owns the source table.
 * The anchor belongs to the graph's owner.  While they drop one,
 * _pdb_mapped_anchor_internal() is true, so the event trigger tells their
 * drops from a user's.
 */
#define ANCHOR_SCHEMA "plexaridb_sources"

static bool anchor_internal = false;

static Oid
anchor_namespace(void)
{
    Oid         nsp = get_namespace_oid(ANCHOR_SCHEMA, true);

    if (!OidIsValid(nsp))
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_SCHEMA),
                 errmsg("the schema %s of the plexaridb extension is not found", ANCHOR_SCHEMA)));
    return nsp;
}

/* Is relid an anchor: a view in the anchors' schema? */
static bool
anchor_is_anchor(Oid relid, Oid nsp)
{
    HeapTuple   tp = SearchSysCache1(RELOID, ObjectIdGetDatum(relid));
    bool        is;

    if (!HeapTupleIsValid(tp))
        return false;
    is = ((Form_pg_class) GETSTRUCT(tp))->relnamespace == nsp &&
        ((Form_pg_class) GETSTRUCT(tp))->relkind == RELKIND_VIEW;
    ReleaseSysCache(tp);
    return is;
}

/*
 * The caller may change graph gid's anchor on source: a superuser, or a role
 * with the graph owner's privileges that is a member of the role owning the
 * source table, the rule registration holds.  Returns the graph's owner, or
 * for a superuser InvalidOid when the graph has none.  The caller is
 * connected to SPI.
 */
static Oid
anchor_check_caller(int32 gid, Oid source)
{
    bool        su = superuser();
    Oid         owner = resolve_owner(gid, !su, !su);
    Oid         relowner;
    HeapTuple   tp;

    if (su || !OidIsValid(source))
        return owner;
    tp = SearchSysCache1(RELOID, ObjectIdGetDatum(source));
    if (!HeapTupleIsValid(tp))
        return owner;
    relowner = ((Form_pg_class) GETSTRUCT(tp))->relowner;
    ReleaseSysCache(tp);
    if (!is_member_of_role(GetUserId(), relowner))
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("only a member of the role owning \"%s\" may change how graph \"%s\" holds it",
                        get_rel_name(source), graph_display_name(gid))));
    return owner;
}

/* Run one statement as the owner of the anchors' schema (the extension's
 * owner, who also owns the anchors' sequence).  Returns SPI's code; a result
 * is in SPI_tuptable. */
static int
anchor_exec(Oid nsp, const char *sql)
{
    HeapTuple   tp = SearchSysCache1(NAMESPACEOID, ObjectIdGetDatum(nsp));
    Oid         schema_owner;
    Oid         save_userid;
    int         save_sec;
    int         nest;
    bool        save_internal = anchor_internal;
    volatile int ret = 0;

    if (!HeapTupleIsValid(tp))
        elog(ERROR, "the schema %s is not found", ANCHOR_SCHEMA);
    schema_owner = ((Form_pg_namespace) GETSTRUCT(tp))->nspowner;
    ReleaseSysCache(tp);

    GetUserIdAndSecContext(&save_userid, &save_sec);
    nest = pdb_owner_search_path_pin();
    SetUserIdAndSecContext(schema_owner, save_sec | SECURITY_LOCAL_USERID_CHANGE);
    anchor_internal = true;
    PG_TRY();
    {
        ret = SPI_execute(sql, false, 0);
        if (ret < 0)
            elog(ERROR, "an anchor statement failed: %s", SPI_result_code_string(ret));
    }
    PG_FINALLY();
    {
        anchor_internal = save_internal;
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
    return ret;
}

/* Drop the anchor relid, when it is one. */
static void
anchor_drop_one(Oid relid, Oid nsp)
{
    char       *name;

    if (!OidIsValid(relid) || !anchor_is_anchor(relid, nsp))
        return;
    name = get_rel_name(relid);
    (void) anchor_exec(nsp, psprintf("DROP VIEW %s", quote_qualified_identifier(ANCHOR_SCHEMA, name)));
}

/* A text[] argument as C strings (no nulls). */
static int
anchor_text_array(ArrayType *arr, char ***out)
{
    Datum      *elems;
    bool       *nulls;
    int         n, i;

    deconstruct_array(arr, TEXTOID, -1, false, TYPALIGN_INT, &elems, &nulls, &n);
    *out = palloc_extended(sizeof(char *) * Max(n, 1), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
    {
        if (nulls[i])
            ereport(ERROR,
                    (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                     errmsg("an anchor column cannot be null")));
        (*out)[i] = TextDatumGetCString(elems[i]);
    }
    return n;
}

/*
 * _pdb_mapped_anchor_put(graph_id, source, names text[], columns text[],
 *                          old oid) RETURNS oid
 *
 * Makes graph_id's anchor on source: one output column per name, reading the
 * column of the same position in columns, and drops the anchor old, when it
 * is one.  The name comes from a sequence, so no two anchors, nor an anchor
 * and one a restore brought back, ever share it.
 */
Datum
_pdb_mapped_anchor_put(PG_FUNCTION_ARGS)
{
    int32       gid;
    Oid         source;
    char      **names, **cols;
    int         nnames, ncols, i;
    Oid         old;
    Oid         nsp = anchor_namespace();
    Oid         owner;
    char        relkind;
    char       *relname, *relnsp, *anchor, *seq;
    StringInfoData q;
    int64       n;
    bool        isnull;
    Oid         result;

    if (PG_ARGISNULL(0) || PG_ARGISNULL(1) || PG_ARGISNULL(2) || PG_ARGISNULL(3))
        ereport(ERROR,
                (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                 errmsg("an anchor needs its graph, its source and its columns")));
    gid = PG_GETARG_INT32(0);
    source = PG_GETARG_OID(1);
    nnames = anchor_text_array(PG_GETARG_ARRAYTYPE_P(2), &names);
    ncols = anchor_text_array(PG_GETARG_ARRAYTYPE_P(3), &cols);
    old = PG_ARGISNULL(4) ? InvalidOid : PG_GETARG_OID(4);
    if (nnames != ncols)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("an anchor names each of its columns")));

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "_pdb_mapped_anchor_put: SPI_connect failed");
    owner = anchor_check_caller(gid, source);
    relkind = get_rel_relkind(source);
    if (relkind != RELKIND_RELATION && relkind != RELKIND_PARTITIONED_TABLE)
        ereport(ERROR,
                (errcode(ERRCODE_WRONG_OBJECT_TYPE),
                 errmsg("the source of a topology graph must be a table")));
    for (i = 0; i < ncols; i++)
        if (get_attnum(source, cols[i]) == InvalidAttrNumber)
            ereport(ERROR,
                    (errcode(ERRCODE_UNDEFINED_COLUMN),
                     errmsg("column \"%s\" of \"%s\" does not exist", cols[i],
                            get_rel_name(source))));
    relname = get_rel_name(source);
    relnsp = get_namespace_name(get_rel_namespace(source));

    anchor_drop_one(old, nsp);

    seq = psprintf("SELECT pg_catalog.nextval('%s.pdb_mapped_anchor_seq'::pg_catalog.regclass)",
                   ext_schema());
    if (anchor_exec(nsp, seq) != SPI_OK_SELECT || SPI_processed != 1)
        elog(ERROR, "_pdb_mapped_anchor_put: no anchor number");
    n = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
    anchor = psprintf("a" INT64_FORMAT, n);

    initStringInfo(&q);
    appendStringInfo(&q, "CREATE VIEW %s WITH (security_invoker = true) AS SELECT ",
                     quote_qualified_identifier(ANCHOR_SCHEMA, anchor));
    for (i = 0; i < ncols; i++)
        appendStringInfo(&q, "%ss.%s AS %s", i > 0 ? ", " : "", quote_identifier(cols[i]),
                         quote_identifier(names[i]));
    appendStringInfo(&q, " FROM %s s WHERE false", quote_qualified_identifier(relnsp, relname));
    (void) anchor_exec(nsp, q.data);
    (void) anchor_exec(nsp, psprintf("REVOKE ALL ON %s FROM PUBLIC",
                              quote_qualified_identifier(ANCHOR_SCHEMA, anchor)));
    /* A graph whose owner role is gone (a superuser's call) leaves the
     * anchor with the schema's owner. */
    if (OidIsValid(owner))
        (void) anchor_exec(nsp, psprintf("ALTER VIEW %s OWNER TO %s",
                                  quote_qualified_identifier(ANCHOR_SCHEMA, anchor),
                                  quote_identifier(GetUserNameFromId(owner, false))));
    CommandCounterIncrement();
    result = get_relname_relid(anchor, nsp);
    SPI_finish();
    if (!OidIsValid(result))
        elog(ERROR, "_pdb_mapped_anchor_put: the anchor was not made");
    PG_RETURN_OID(result);
}

/*
 * _pdb_mapped_anchor_drop(graph_id, anchor oid, source oid) RETURNS void
 *
 * Drops graph_id's anchor, when it is one.  source, the table it is over, is
 * checked as _pdb_mapped_anchor_put checks it.  With no graph, it drops an
 * anchor no mapping holds (one a restore brought back without its graph):
 * a superuser or a role with the anchor owner's privileges may.
 */
Datum
_pdb_mapped_anchor_drop(PG_FUNCTION_ARGS)
{
    Oid         nsp = anchor_namespace();
    Oid         relid;

    if (PG_ARGISNULL(1))
        PG_RETURN_VOID();
    relid = PG_GETARG_OID(1);
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "_pdb_mapped_anchor_drop: SPI_connect failed");
    if (!PG_ARGISNULL(0))
        (void) anchor_check_caller(PG_GETARG_INT32(0),
                                   PG_ARGISNULL(2) ? InvalidOid : PG_GETARG_OID(2));
    else if (anchor_is_anchor(relid, nsp))
    {
        Oid         types[1] = {OIDOID};
        Datum       vals[1] = {ObjectIdGetDatum(relid)};
        HeapTuple   tp = SearchSysCache1(RELOID, ObjectIdGetDatum(relid));
        Oid         relowner = InvalidOid;

        if (HeapTupleIsValid(tp))
        {
            relowner = ((Form_pg_class) GETSTRUCT(tp))->relowner;
            ReleaseSysCache(tp);
        }
        if (!superuser() && !has_privs_of_role(GetUserId(), relowner))
            ereport(ERROR,
                    (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                     errmsg("permission denied to drop the anchor %s", get_rel_name(relid))));
        if (spi_as_table_owner("pdb_mapped_graph_mappings",
                               psprintf("SELECT 1 FROM %s.pdb_mapped_graph_mappings m"
                                        " WHERE m.anchor_oid = $1", ext_schema()),
                               1, types, vals, true) != SPI_OK_SELECT)
            elog(ERROR, "_pdb_mapped_anchor_drop: the mappings were not read");
        if (SPI_processed > 0)
            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_IN_USE),
                     errmsg("the anchor %s holds a source of a topology graph", get_rel_name(relid)),
                     errhint("Remove the source with pdb_mapped_source_unregister().")));
    }
    anchor_drop_one(relid, nsp);
    SPI_finish();
    PG_RETURN_VOID();
}

/*
 * _pdb_mapped_anchor_columns(anchor oid)
 *     RETURNS TABLE(name text, attnum int2)
 *
 * Each output column of an anchor and the number of the source column it
 * reads, from the view's query: the column a name of the graph means now,
 * whatever it was renamed to.  No row when the anchor is gone.
 */
Datum
_pdb_mapped_anchor_columns(PG_FUNCTION_ARGS)
{
    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    Oid         relid = PG_GETARG_OID(0);
    Relation    rel;
    Query      *query;
    ListCell   *lc;

    InitMaterializedSRF(fcinfo, 0);
    if (!anchor_is_anchor(relid, anchor_namespace()))
        PG_RETURN_VOID();
    rel = relation_open(relid, AccessShareLock);
    query = get_view_query(rel);
    foreach(lc, query->targetList)
    {
        TargetEntry *te = lfirst_node(TargetEntry, lc);
        Datum       vals[2];
        bool        nulls[2] = {false, false};

        if (te->resjunk || te->resname == NULL || !IsA(te->expr, Var))
            continue;
        vals[0] = CStringGetTextDatum(te->resname);
        vals[1] = Int16GetDatum(((Var *) te->expr)->varattno);
        tuplestore_putvalues(rsinfo->setResult, rsinfo->setDesc, vals, nulls);
    }
    relation_close(rel, AccessShareLock);
    PG_RETURN_VOID();
}

/* _pdb_mapped_anchor_internal() RETURNS boolean: is an anchor function
 * dropping an anchor now? */
Datum
_pdb_mapped_anchor_internal(PG_FUNCTION_ARGS)
{
    PG_RETURN_BOOL(anchor_internal);
}

/*
 * The column of source an anchor reads under name, or InvalidAttrNumber when
 * it has no column of that name; *found is false when anchor is no anchor
 * (gone, or never made).  For the topology read, which checks the columns it
 * names against the anchor before it plans.
 */
AttrNumber
pdb_mapped_anchor_attnum(Oid anchor, const char *name, bool *found)
{
    Relation    rel;
    Query      *query;
    ListCell   *lc;
    AttrNumber  att = InvalidAttrNumber;
    Oid         nsp = get_namespace_oid(ANCHOR_SCHEMA, true);

    *found = false;
    if (!OidIsValid(anchor) || !OidIsValid(nsp) || !anchor_is_anchor(anchor, nsp))
        return InvalidAttrNumber;
    rel = try_relation_open(anchor, AccessShareLock);
    if (rel == NULL)
        return InvalidAttrNumber;
    *found = true;
    query = get_view_query(rel);
    foreach(lc, query->targetList)
    {
        TargetEntry *te = lfirst_node(TargetEntry, lc);

        if (!te->resjunk && te->resname != NULL && IsA(te->expr, Var) &&
            strcmp(te->resname, name) == 0)
        {
            att = ((Var *) te->expr)->varattno;
            break;
        }
    }
    relation_close(rel, AccessShareLock);
    return att;
}
