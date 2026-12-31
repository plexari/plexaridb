/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * tenant_guard.c -- a node written under plexaridb.tenant_id is the
 * tenant's, and one written under plexaridb.current_user_id with user
 * isolation on is the user's, on every path that writes one.
 *
 * Under a tenant T (the setting is not empty):
 *   INSERT  a node without tenant_id gets T; T is kept; any other value --
 *           another tenant, a non-string, JSON null -- is refused, and so
 *           are properties that are not an object;
 *   UPDATE  only a node that carries T may be updated; then the new
 *           properties are checked as an INSERT's (a dropped tenant_id
 *           comes back as T);
 *   DELETE  only a node that carries T may be deleted.
 * An untagged node is no tenant's: it is read-only to every tenant.  An
 * unscoped session (no tenant) is not touched.
 *
 * One BEFORE ROW trigger on pdb_nodes does this, named to fire before every
 * other BEFORE trigger there, so they see the stamped row; row security's
 * WITH CHECK runs after BEFORE triggers, so a stamped row passes it.  When
 * no tenant is set the trigger's first test returns the row unchanged.
 *
 * User isolation (pdb_enable_user_isolation) installs a second entry point,
 * pdb_node_creator_guard, with the same rules for creator_id and the user
 * plexaridb.current_user_id names: an unowned node is read-only to users.
 * Relationships carry their creator_id in their properties: the same rules
 * hold pdb_edge_payload (pdb_payload_creator_guard), and only a
 * relationship's creator may update or delete it (pdb_edge_creator_guard,
 * on pdb_edges_topology).  Each entry point tests its own setting first and
 * shares the rest; none takes trigger arguments.
 *
 * User isolation's relationship policies read a relationship's creator_id
 * through pdb_edge_creator_admits and pdb_edge_creator_owns: the payload
 * read from the store directly, never through the payload's own policies,
 * which follow the relationship -- an inline read would recurse.  Each
 * answers only about the session's own user.
 *
 * The store's access method backs the tenant trigger up
 * (pdb_tenant_store_backstop): a node row that reaches the store under T
 * without T's tag is refused there -- a disabled trigger, replica mode,
 * table_multi_insert, or a later trigger stripping the tag.  It never
 * stamps.  A relationship is the tenant's by its endpoints
 * (edge_tenant_guard.c), so its properties need no tag: the store refuses
 * only one naming another tenant (pdb_tenant_payload_backstop).  The
 * owner's tools that write outside the triggers refuse to run under a
 * tenant or a user (pdb_tenant_refuse_owner_tool).
 */
#include "postgres.h"

#include "access/genam.h"
#include "access/htup_details.h"
#include "access/table.h"
#include "catalog/pg_policy.h"
#include "commands/trigger.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "utils/acl.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/jsonb.h"
#include "utils/numeric.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"

#include "plexaridb.h"
#include "tenant_guard.h"

#define PDB_TENANT_KEY "tenant_id"

/*
 * What a row guard stamps and checks: the property key, the setting whose
 * value is the session's owner of a row, the owner's name in messages, and
 * the table's properties column (a fixed position, its name checked) with
 * the row's noun.  The tenant's node guard and user isolation's node and
 * relationship-properties guards share everything else.
 */
typedef struct NodeGuardKey
{
    const char *key;            /* the property: "tenant_id", "creator_id" */
    const char *setting;        /* "plexaridb.tenant_id", ... */
    const char *owner;          /* "tenant", "user" */
    const char *fn;             /* the entry point, for protocol errors */
    int         attnum;         /* the properties column */
    const char *rows;           /* "nodes", "relationships" */
    const char *row;            /* "node", "relationship" */
} NodeGuardKey;

/* pdb_nodes' properties column and pdb_edge_payload's, where the store's
 * row builders put them (graph_tam.c) */
#define GUARD_NODE_PROPS_ATTNUM 3
#define GUARD_PAYLOAD_PROPS_ATTNUM 2

static const NodeGuardKey tenant_guard_key = {
    "tenant_id", "plexaridb.tenant_id", "tenant", "pdb_node_tenant_guard",
    GUARD_NODE_PROPS_ATTNUM, "nodes", "node"
};
static const NodeGuardKey creator_guard_key = {
    "creator_id", "plexaridb.current_user_id", "user", "pdb_node_creator_guard",
    GUARD_NODE_PROPS_ATTNUM, "nodes", "node"
};
static const NodeGuardKey payload_creator_key = {
    "creator_id", "plexaridb.current_user_id", "user", "pdb_payload_creator_guard",
    GUARD_PAYLOAD_PROPS_ATTNUM, "relationships", "relationship"
};

/* The key's value in props, or NULL when the key is absent. */
static JsonbValue *
guard_key_value(Jsonb *props, const char *keyname)
{
    JsonbValue  key;

    key.type = jbvString;
    key.val.string.val = unconstify(char *, keyname);
    key.val.string.len = strlen(keyname);
    return findJsonbValueFromContainer(&props->root, JB_FOBJECT, &key);
}

/* v is the session's value, as a JSON string. */
static bool
guard_value_is(const JsonbValue *v, const char *session)
{
    size_t      len = strlen(session);

    return v != NULL && v->type == jbvString &&
        (size_t) v->val.string.len == len &&
        memcmp(v->val.string.val, session, len) == 0;
}

/* The tenant_id value in props, or NULL when the key is absent. */
static JsonbValue *
tenant_value(Jsonb *props)
{
    return guard_key_value(props, PDB_TENANT_KEY);
}

/* v is the session's tenant, as a JSON string. */
static bool
tenant_value_is_session(const JsonbValue *v)
{
    return guard_value_is(v, plexaridb_tenant_id);
}

bool
pdb_tenant_props_carry(Jsonb *props)
{
    if (props == NULL || !JB_ROOT_IS_OBJECT(props) || JB_ROOT_IS_SCALAR(props))
        return false;
    return tenant_value_is_session(tenant_value(props));
}

bool
pdb_user_props_own(Jsonb *props)
{
    if (props == NULL || !JB_ROOT_IS_OBJECT(props) || JB_ROOT_IS_SCALAR(props) ||
        !pdb_user_active())
        return false;
    return guard_value_is(guard_key_value(props, "creator_id"), plexaridb_current_user_id);
}

void
pdb_tenant_store_backstop(Datum props, bool isnull, const char *what)
{
    if (!pdb_tenant_active())
        return;
    if (isnull || !pdb_tenant_props_carry(DatumGetJsonbP(props)))
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("a %s written under plexaridb.tenant_id must carry the tenant's tenant_id",
                        what),
                 errhint("A node's tenant_id is stamped by its trigger.")));
}

void
pdb_tenant_payload_backstop(Datum props, bool isnull)
{
    JsonbValue *v;

    if (!pdb_tenant_active() || isnull)
        return;
    v = tenant_value(DatumGetJsonbP(props));
    if (v != NULL && !tenant_value_is_session(v))
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("a relationship's properties written under plexaridb.tenant_id may give "
                        "tenant_id only the session's tenant"),
                 errdetail("A relationship is the tenant's by its endpoints; its own tenant_id, "
                           "when it has one, must not name another tenant.")));
}

void
pdb_tenant_refuse_owner_tool(const char *tool)
{
    if (pdb_tenant_active())
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("%s does not run under plexaridb.tenant_id", tool),
                 errdetail("It writes graph rows outside the trigger that gives them the "
                           "tenant's tenant_id."),
                 errhint("Run it in a session without a tenant.")));
    if (pdb_user_active())
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("%s does not run under plexaridb.current_user_id", tool),
                 errdetail("It writes graph rows outside the trigger that gives them the "
                           "user's creator_id."),
                 errhint("Run it in a session without plexaridb.current_user_id.")));
}

/* The properties a write under the session's owner may store: props itself
 * when it carries the owner, props with the key added when it lacks it;
 * ERROR for anything else. */
static Jsonb *
guard_props_for_write(Jsonb *props, const NodeGuardKey *k, const char *session)
{
    JsonbValue *v;
    JsonbParseState *state = NULL;
    JsonbIterator *it;
    JsonbIteratorToken tok;
    JsonbValue  item;
    JsonbValue  key;
    JsonbValue  val;
    JsonbValue *res = NULL;

    if (props == NULL)
        props = DatumGetJsonbP(DirectFunctionCall1(jsonb_in, CStringGetDatum("{}")));
    if (!JB_ROOT_IS_OBJECT(props) || JB_ROOT_IS_SCALAR(props))
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("a node's properties must be a JSON object under %s", k->setting)));
    v = guard_key_value(props, k->key);
    if (v != NULL)
    {
        if (guard_value_is(v, session))
            return props;
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("a write under %s may give %s only the session's %s",
                        k->setting, k->key, k->owner),
                 errdetail("The row names another %s, or a %s that is not a string.",
                           k->owner, k->key)));
    }

    /* The object's own pairs, then the tag as a JSON string, in one pass
     * (the key is absent, so nothing is replaced). */
    key.type = jbvString;
    key.val.string.val = unconstify(char *, k->key);
    key.val.string.len = strlen(k->key);
    val.type = jbvString;
    val.val.string.val = unconstify(char *, session);
    val.val.string.len = strlen(session);
    it = JsonbIteratorInit(&props->root);
    while ((tok = JsonbIteratorNext(&it, &item, true)) != WJB_DONE)
    {
        if (tok == WJB_END_OBJECT)
        {
            (void) pushJsonbValue(&state, WJB_KEY, &key);
            (void) pushJsonbValue(&state, WJB_VALUE, &val);
        }
        res = pushJsonbValue(&state, tok, tok < WJB_BEGIN_ARRAY ? &item : NULL);
    }
    return JsonbValueToJsonb(res);
}

/* The guarded table's properties column, at its fixed position.  A
 * relation laid out otherwise is refused, not guessed at. */
static int
guard_properties_attnum(Relation rel, const NodeGuardKey *k)
{
    TupleDesc   desc = RelationGetDescr(rel);

    if (desc->natts < k->attnum ||
        strcmp(NameStr(TupleDescAttr(desc, k->attnum - 1)->attname), "properties") != 0)
        elog(ERROR, "%s: \"%s\" has no properties column at position %d",
             k->fn, RelationGetRelationName(rel), k->attnum);
    return k->attnum;
}

/* A store table's row id, the first column (checked by name): a
 * relationship table's edge_id, the node table's node_id. */
static int64
guard_row_id(Relation rel, HeapTuple row, const char *column, const char *fn)
{
    TupleDesc   desc = RelationGetDescr(rel);
    bool        isnull;
    Datum       d;

    if (desc->natts < 1 || strcmp(NameStr(TupleDescAttr(desc, 0)->attname), column) != 0)
        elog(ERROR, "%s: \"%s\" has no %s column at position 1",
             fn, RelationGetRelationName(rel), column);
    d = heap_getattr(row, 1, desc, &isnull);
    return isnull ? 0 : DatumGetInt64(d);
}

static int64
guard_edge_id(Relation rel, HeapTuple row, const char *fn)
{
    return guard_row_id(rel, row, "edge_id", fn);
}

/* The row passes unchanged: the guard's setting is not set. */
static Datum
guard_pass(FunctionCallInfo fcinfo, const char *fn)
{
    TriggerData *td;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "%s: not called as a trigger", fn);
    td = (TriggerData *) fcinfo->context;
    return PointerGetDatum(td->tg_newtuple != NULL ? td->tg_newtuple : td->tg_trigtuple);
}

/* The guard itself, under a set owner (session is the setting's value). */
static Datum
node_guard(FunctionCallInfo fcinfo, const NodeGuardKey *k, const char *session)
{
    TriggerData *td;
    TupleDesc   desc;
    HeapTuple   row;
    Datum       d;
    bool        isnull;
    int         att;
    Jsonb      *props;
    Jsonb      *stored;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "%s: not called as a trigger", k->fn);
    td = (TriggerData *) fcinfo->context;
    if (!TRIGGER_FIRED_BEFORE(td->tg_event) || !TRIGGER_FIRED_FOR_ROW(td->tg_event))
        elog(ERROR, "%s: must fire BEFORE, FOR EACH ROW", k->fn);
    desc = RelationGetDescr(td->tg_relation);
    att = guard_properties_attnum(td->tg_relation, k);

    /* UPDATE and DELETE: only the owner's own node. */
    if (TRIGGER_FIRED_BY_UPDATE(td->tg_event) || TRIGGER_FIRED_BY_DELETE(td->tg_event))
    {
        Jsonb      *old;

        d = heap_getattr(td->tg_trigtuple, att, desc, &isnull);
        old = isnull ? NULL : DatumGetJsonbP(d);
        if (old == NULL || !JB_ROOT_IS_OBJECT(old) || JB_ROOT_IS_SCALAR(old) ||
            !guard_value_is(guard_key_value(old, k->key), session))
            ereport(ERROR,
                    (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                     errmsg("under %s only the %s's own %s can be %s",
                            k->setting, k->owner, k->rows,
                            TRIGGER_FIRED_BY_DELETE(td->tg_event) ? "deleted" : "updated"),
                     errdetail("The %s carries another %s, or none.", k->row, k->key)));
        if (TRIGGER_FIRED_BY_DELETE(td->tg_event))
        {
            /* The node goes as the owner's: its named-graph memberships,
             * removed once it is gone, pass the membership guard. */
            if (k == &tenant_guard_key || k == &creator_guard_key)
                pdb_membership_note_deleted(PDB_MEMBER_NODE,
                                            guard_row_id(td->tg_relation, td->tg_trigtuple,
                                                         "node_id", k->fn),
                                            k == &creator_guard_key);
            return PointerGetDatum(td->tg_trigtuple);
        }
        row = td->tg_newtuple;
    }
    else
        row = td->tg_trigtuple;

    /* INSERT and the new row of an UPDATE: stamped, or kept, or refused. */
    d = heap_getattr(row, att, desc, &isnull);
    props = isnull ? NULL : DatumGetJsonbP(d);
    stored = guard_props_for_write(props, k, session);
    if (stored == props)
        return PointerGetDatum(row);
    {
        Datum       val = JsonbPGetDatum(stored);
        bool        nul = false;

        return PointerGetDatum(heap_modify_tuple_by_cols(row, desc, 1, &att, &val, &nul));
    }
}

PG_FUNCTION_INFO_V1(pdb_node_tenant_guard);

/* Under plexaridb.tenant_id: the tenant's tenant_id. */
Datum
pdb_node_tenant_guard(PG_FUNCTION_ARGS)
{
    if (plexaridb_tenant_id == NULL || plexaridb_tenant_id[0] == '\0')
        return guard_pass(fcinfo, tenant_guard_key.fn);
    return node_guard(fcinfo, &tenant_guard_key, plexaridb_tenant_id);
}

PG_FUNCTION_INFO_V1(pdb_node_creator_guard);

/* Under plexaridb.current_user_id, with user isolation on: the user's
 * creator_id, stamped, kept or refused the same way. */
Datum
pdb_node_creator_guard(PG_FUNCTION_ARGS)
{
    if (plexaridb_current_user_id == NULL || plexaridb_current_user_id[0] == '\0')
        return guard_pass(fcinfo, creator_guard_key.fn);
    return node_guard(fcinfo, &creator_guard_key, plexaridb_current_user_id);
}

/* The guarded table is the extension's store table of the kind: attached
 * elsewhere a guard that reads the store by id would answer for a table of
 * anyone's. */
static void
guard_require_store_table(Relation rel, int kind, const char *fn)
{
    if (pdb_store_relid_identity(RelationGetRelid(rel)) != kind)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("%s fires only on the extension's own table, not on \"%s\"",
                        fn, RelationGetRelationName(rel))));
}

/*
 * User isolation's relationship-properties guard, under a set user.  The
 * node guard's rules for creator_id on pdb_edge_payload -- an insert
 * stamped, kept or refused, an update only of the user's own -- and two of
 * its own:
 *   - an insert is only for the user's new relationship: properties for a
 *     relationship that exists apart from this transaction's own writes
 *     (graph_store_edge_committed) would claim one with no creator_id, which
 *     is read-only to users (another's has properties already, updated not
 *     inserted);
 *   - no delete: a relationship's properties carry its creator_id, so they
 *     are replaced, not removed.  A deleted relationship takes its
 *     properties with it inside the store, not through this table.
 */
static Datum
payload_guard(FunctionCallInfo fcinfo, const char *session)
{
    const NodeGuardKey *k = &payload_creator_key;
    TriggerData *td;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "%s: not called as a trigger", k->fn);
    td = (TriggerData *) fcinfo->context;
    if (!TRIGGER_FIRED_BEFORE(td->tg_event) || !TRIGGER_FIRED_FOR_ROW(td->tg_event))
        elog(ERROR, "%s: must fire BEFORE, FOR EACH ROW", k->fn);
    guard_require_store_table(td->tg_relation, PDB_TAM_KIND_PAYLOAD, k->fn);
    if (TRIGGER_FIRED_BY_DELETE(td->tg_event))
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("under %s a relationship's properties are replaced, not deleted", k->setting),
                 errdetail("They carry the relationship's %s.", k->key),
                 errhint("Set the properties, or delete the relationship.")));
    if (TRIGGER_FIRED_BY_INSERT(td->tg_event))
    {
        int64       edge_id = guard_edge_id(td->tg_relation, td->tg_trigtuple, k->fn);

        if (graph_store_edge_committed(edge_id))
            ereport(ERROR,
                    (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                     errmsg("under %s properties are inserted only for the %s's new relationships",
                            k->setting, k->owner),
                     errdetail("Relationship %lld exists already: one with no %s is read-only to "
                               "users, and one with properties has them updated.",
                               (long long) edge_id, k->key)));
    }
    return node_guard(fcinfo, k, session);
}

PG_FUNCTION_INFO_V1(pdb_payload_creator_guard);

/* Under plexaridb.current_user_id, with user isolation on: a relationship's
 * properties carry the user's creator_id (payload_guard). */
Datum
pdb_payload_creator_guard(PG_FUNCTION_ARGS)
{
    if (plexaridb_current_user_id == NULL || plexaridb_current_user_id[0] == '\0')
        return guard_pass(fcinfo, payload_creator_key.fn);
    return payload_guard(fcinfo, plexaridb_current_user_id);
}

/*
 * User isolation's relationship guard, under a set user: only the user's
 * own relationship (its properties' creator_id) may be updated or deleted,
 * for every role -- row security's policies hold the roles they apply to,
 * this one holds the rest.  The creator is read from the store directly
 * (pdb_tam_edge_props_by_id), before the delete takes the properties with
 * the relationship.
 */
static Datum
edge_guard(FunctionCallInfo fcinfo, const char *session)
{
    TriggerData *td;
    int64       edge_id;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "pdb_edge_creator_guard: not called as a trigger");
    td = (TriggerData *) fcinfo->context;
    if (!TRIGGER_FIRED_BEFORE(td->tg_event) || !TRIGGER_FIRED_FOR_ROW(td->tg_event) ||
        TRIGGER_FIRED_BY_INSERT(td->tg_event))
        elog(ERROR, "pdb_edge_creator_guard: must fire BEFORE UPDATE OR DELETE, FOR EACH ROW");
    guard_require_store_table(td->tg_relation, PDB_TAM_KIND_TOPOLOGY, "pdb_edge_creator_guard");
    edge_id = guard_edge_id(td->tg_relation, td->tg_trigtuple, "pdb_edge_creator_guard");
    {
        Jsonb      *props = pdb_tam_edge_props_by_id(edge_id);

        if (props == NULL || !JB_ROOT_IS_OBJECT(props) || JB_ROOT_IS_SCALAR(props) ||
            !guard_value_is(guard_key_value(props, "creator_id"), session))
            ereport(ERROR,
                    (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                     errmsg("under plexaridb.current_user_id only the user's own relationships can be %s",
                            TRIGGER_FIRED_BY_DELETE(td->tg_event) ? "deleted" : "updated"),
                     errdetail("The relationship's properties carry another creator_id, or none.")));
    }
    if (TRIGGER_FIRED_BY_DELETE(td->tg_event))
    {
        /* It goes as the user's: its scope rows, removed once it is gone,
         * pass the membership guard. */
        pdb_membership_note_deleted(PDB_MEMBER_EDGE, edge_id, true);
        return PointerGetDatum(td->tg_trigtuple);
    }
    return PointerGetDatum(td->tg_newtuple);
}

PG_FUNCTION_INFO_V1(pdb_edge_creator_guard);

/* Under plexaridb.current_user_id, with user isolation on: a relationship
 * is updated or deleted only by its creator (edge_guard). */
Datum
pdb_edge_creator_guard(PG_FUNCTION_ARGS)
{
    if (plexaridb_current_user_id == NULL || plexaridb_current_user_id[0] == '\0')
        return guard_pass(fcinfo, "pdb_edge_creator_guard");
    return edge_guard(fcinfo, plexaridb_current_user_id);
}

PG_FUNCTION_INFO_V1(pdb_tenant_refuse_statement);

/* A statement trigger that refuses under a tenant.  TG_ARGV[0] names the
 * tool.  Releases before 0.4.0 put it on pdb_nodes_staging, and a database
 * keeps that table until ALTER EXTENSION plexaridb UPDATE drops it: without
 * this function, nobody could move the table's rows out of it first. */
Datum
pdb_tenant_refuse_statement(PG_FUNCTION_ARGS)
{
    TriggerData *td;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "pdb_tenant_refuse_statement: not called as a trigger");
    td = (TriggerData *) fcinfo->context;
    pdb_tenant_refuse_owner_tool(td->tg_trigger->tgnargs > 0
                                 ? td->tg_trigger->tgargs[0]
                                 : RelationGetRelationName(td->tg_relation));
    return PointerGetDatum(NULL);
}

PG_FUNCTION_INFO_V1(pdb_tenant_refuse_tool);

/* SQL: the owner's SQL tools call this first.  ERROR under a tenant. */
Datum
pdb_tenant_refuse_tool(PG_FUNCTION_ARGS)
{
    pdb_tenant_refuse_owner_tool(PG_ARGISNULL(0) ? "this tool"
                                 : text_to_cstring(PG_GETARG_TEXT_PP(0)));
    PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(pdb_rls_policies_remain);

/*
 * SQL: rel has a row security policy.  Read through the catalog snapshot,
 * which the lock _pdb_rls_settle() takes brings up to date, not the
 * caller's: in REPEATABLE READ a policy another session committed while
 * this one waited for the lock is counted, so settling never switches row
 * security off under policies it could not see.
 */
Datum
pdb_rls_policies_remain(PG_FUNCTION_ARGS)
{
    Oid         relid = PG_GETARG_OID(0);
    Relation    catalog;
    ScanKeyData key;
    SysScanDesc scan;
    bool        found;

    catalog = table_open(PolicyRelationId, AccessShareLock);
    ScanKeyInit(&key, Anum_pg_policy_polrelid, BTEqualStrategyNumber, F_OIDEQ,
                ObjectIdGetDatum(relid));
    scan = systable_beginscan(catalog, PolicyPolrelidPolnameIndexId, true, NULL, 1, &key);
    found = HeapTupleIsValid(systable_getnext(scan));
    systable_endscan(scan);
    table_close(catalog, AccessShareLock);
    PG_RETURN_BOOL(found);
}

/* fn reads the graph store for the table name: raise unless that table is
 * the extension's own, on the graph access method.  Never an answer from a
 * store that does not hold its rows (false would hide rows, true would
 * admit them), and never a read through SPI, which would apply the table's
 * policies and recurse. */
static void
store_table_require(const char *name, int kind, const char *fn)
{
    Oid         relid = pdb_relid(name);
    Relation    rel;
    int         got;

    if (!OidIsValid(relid))
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_TABLE),
                 errmsg("%s: the extension's %s does not exist", fn, name)));
    rel = table_open(relid, AccessShareLock);
    got = pdb_store_relation_kind(rel);
    table_close(rel, AccessShareLock);
    if (got != kind)
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("%s reads the graph store, and %s is not the store's table", fn, name)));
}

/* The text props ->> key renders: a string as itself, a number or a
 * boolean as its JSON text, an object or an array as its JSON; NULL for an
 * absent key, JSON null, or properties that are not an object. */
static char *
guard_key_text(Jsonb *props, const char *keyname)
{
    JsonbValue *v;

    if (props == NULL || !JB_ROOT_IS_OBJECT(props) || JB_ROOT_IS_SCALAR(props))
        return NULL;
    v = guard_key_value(props, keyname);
    if (v == NULL)
        return NULL;
    switch (v->type)
    {
        case jbvNull:
            return NULL;
        case jbvString:
            return pnstrdup(v->val.string.val, v->val.string.len);
        case jbvBool:
            return pstrdup(v->val.boolean ? "true" : "false");
        case jbvNumeric:
            return DatumGetCString(DirectFunctionCall1(numeric_out,
                                                       NumericGetDatum(v->val.numeric)));
        default:
            return JsonbToCString(NULL, v->val.binary.data, v->val.binary.len);
    }
}

/* The relationship predicates read a relationship's properties from the
 * store, which checks no privilege: a caller without SELECT on the payload
 * is refused as a read of the table would be, rather than told whether
 * another user created the relationship.  Inside a policy the caller is
 * the role reading the table, which holds that privilege. */
static void
payload_select_require(const char *fn)
{
    Oid         relid = pdb_relid("pdb_edge_payload");

    if (OidIsValid(relid) &&
        pg_class_aclcheck(relid, GetUserId(), ACL_SELECT) != ACLCHECK_OK)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("%s: permission denied for table pdb_edge_payload", fn)));
}

PG_FUNCTION_INFO_V1(pdb_edge_creator_admits);

/*
 * SQL, for user isolation's relationship read policy: may the session's
 * user see the relationship edge_id?  True with no user set, and when the
 * relationship's properties name the user as creator_id, name no creator,
 * or are shared ("shared" is "true") -- the node read policy's rule, on the
 * payload, compared as ->> renders it.  False says only that another user
 * owns the relationship.
 */
Datum
pdb_edge_creator_admits(PG_FUNCTION_ARGS)
{
    Jsonb      *props;
    char       *creator;
    char       *shared;

    if (!pdb_user_active())
        PG_RETURN_BOOL(true);
    payload_select_require("pdb_edge_creator_admits");
    pdb_tam_worker_store_read_check("pdb_edge_creator_admits");
    store_table_require("pdb_edge_payload", PDB_TAM_KIND_PAYLOAD, "pdb_edge_creator_admits");
    props = pdb_tam_edge_props_by_id(PG_GETARG_INT64(0));
    creator = guard_key_text(props, "creator_id");
    if (creator == NULL || strcmp(creator, plexaridb_current_user_id) == 0)
        PG_RETURN_BOOL(true);
    shared = guard_key_text(props, "shared");
    PG_RETURN_BOOL(shared != NULL && strcmp(shared, "true") == 0);
}

PG_FUNCTION_INFO_V1(pdb_edge_creator_owns);

/*
 * SQL, for user isolation's relationship update and delete policies: is the
 * relationship edge_id the session's user's?  True with no user set; false
 * for a relationship with no creator_id, which is read-only to users.
 */
Datum
pdb_edge_creator_owns(PG_FUNCTION_ARGS)
{
    if (!pdb_user_active())
        PG_RETURN_BOOL(true);
    payload_select_require("pdb_edge_creator_owns");
    PG_RETURN_BOOL(pdb_edge_creator_is_user(PG_GETARG_INT64(0), "pdb_edge_creator_owns"));
}

bool
pdb_edge_creator_is_user(int64 edge_id, const char *fn)
{
    char       *creator;

    if (!pdb_user_active())
        return false;
    pdb_tam_worker_store_read_check(fn);
    store_table_require("pdb_edge_payload", PDB_TAM_KIND_PAYLOAD, fn);
    creator = guard_key_text(pdb_tam_edge_props_by_id(edge_id), "creator_id");
    return creator != NULL && strcmp(creator, plexaridb_current_user_id) == 0;
}

PG_FUNCTION_INFO_V1(pdb_edge_committed);

/*
 * SQL, for the relationship properties' insert policy: does the
 * relationship edge_id exist apart from this transaction's own writes,
 * under the statement's snapshot?  False exactly when the store attaches
 * properties written for the id to this transaction's own new relationship
 * (graph_store_edge_committed).  It says whether an id is taken, as an
 * insert under the id does through its unique violation, to a role that
 * may insert relationships or their properties; to no other.
 */
Datum
pdb_edge_committed(PG_FUNCTION_ARGS)
{
    Oid         topo = pdb_relid("pdb_edges_topology");
    Oid         payload = pdb_relid("pdb_edge_payload");
    Oid         user = GetUserId();

    /* The insert policy's question, for the policy's caller: a role that
     * may insert edges or their properties (INSERT on either table, or on
     * any of its columns).  It reads the store, which applies no policy,
     * so a reader -- SELECT only, perhaps under row security -- is refused:
     * it would learn whether an id it may not see is taken. */
    if (!((OidIsValid(topo) &&
           (pg_class_aclcheck(topo, user, ACL_INSERT) == ACLCHECK_OK ||
            pg_attribute_aclcheck_all(topo, user, ACL_INSERT, ACLMASK_ANY) == ACLCHECK_OK)) ||
          (OidIsValid(payload) &&
           (pg_class_aclcheck(payload, user, ACL_INSERT) == ACLCHECK_OK ||
            pg_attribute_aclcheck_all(payload, user, ACL_INSERT, ACLMASK_ANY) == ACLCHECK_OK))))
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("pdb_edge_committed: permission denied for table pdb_edge_payload"),
                 errdetail("It answers the relationship insert policy, for a role "
                           "that may insert relationships.")));
    store_table_require("pdb_edges_topology", PDB_TAM_KIND_TOPOLOGY, "pdb_edge_committed");
    PG_RETURN_BOOL(graph_store_edge_committed(PG_GETARG_INT64(0)));
}
