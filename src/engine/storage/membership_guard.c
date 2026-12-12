/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * membership_guard.c -- under plexaridb.tenant_id a named graph's membership
 * names only the tenant's nodes and relationships, and under
 * plexaridb.current_user_id with user isolation on, only the user's.
 *
 * A graph belongs to no tenant or user; a membership row is judged by what
 * it names.  pdb_node_graphs (node_id, graph_id) and pdb_edge_scope
 * (edge_id, graph_id) are heap tables written by the membership functions,
 * the node and relationship tables' maintenance triggers, the pdb_graphs
 * cascade and raw DML.  One statement-level guard on each command of each
 * table, with its transition tables, judges every row written or removed:
 *
 *   a node row      the node exists and carries the session's tenant
 *                   (or, under a user, its creator_id is the user);
 *   a relationship  it exists and both its endpoints are the tenant's (or,
 *                   under a user, its creator_id is the user);
 *   a removed row   whose node or relationship is gone passes only when
 *                   this transaction deleted it under the same setting's
 *                   guard -- the cascade after the node or relationship
 *                   delete.  A gone one any other way (an orphan, a store
 *                   that does not hold the row) is refused;
 *   a null id       is refused.
 *
 * Each node is read once per statement under its SHARE lock, so the answer
 * -- the setting's, another's, or missing -- holds to the end of the
 * transaction; relationships and nodes are cached per statement in all
 * three states.  A refusal rolls the statement back.  The tenant's entry
 * point is attached with the tables; user isolation attaches the user's.
 * Each tests its own setting first, so an unscoped statement pays one
 * comparison.
 *
 * The node guards and the relationship guards record what their deletes
 * let go (pdb_membership_note_deleted), in a set that lives as long as the
 * transaction and loses what a rolled-back subtransaction recorded.  The
 * relationship guard's delete trigger enters through
 * pdb_edge_tenant_delete_guard here: the guard first, then the record.
 *
 * TRUNCATE never fires a row's guard, and the graph store's part of a
 * TRUNCATE cannot be rolled back, so under a tenant or a user it is refused
 * before anything is emptied: a BEFORE TRUNCATE statement trigger on the
 * store's tables, the membership tables and the node's satellites
 * (pdb_scope_truncate_guard).  The graph catalog, pdb_graphs, is written
 * only without either setting (pdb_graph_catalog_guard, and
 * pdb_graph_catalog_refuse at pdb_create_graph and pdb_drop_graph).
 */
#include "postgres.h"

#include "access/htup_details.h"
#include "access/table.h"
#include "access/xact.h"
#include "commands/trigger.h"
#include "executor/executor.h"
#include "executor/tuptable.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "utils/jsonb.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/tuplestore.h"

#include "plexaridb.h"
#include "tenant_guard.h"

/* ------------------------------------------------------------------------
 * The deleted set: what this transaction's guards let go
 * ------------------------------------------------------------------------ */

typedef struct DeletedKey
{
    int64       id;
    int32       kind;           /* PDB_MEMBER_NODE, PDB_MEMBER_EDGE */
    int32       user;           /* 1: the user's guard, 0: the tenant's */
} DeletedKey;

typedef struct DeletedEntry
{
    DeletedKey  key;
    SubTransactionId subid;     /* the subtransaction that holds the record */
    int         owner;          /* index into deleted_owners */
} DeletedEntry;

/* All in TopTransactionContext; reset at the transaction's end. */
static HTAB *deleted_set = NULL;
static char **deleted_owners = NULL;    /* the settings' values recorded */
static int  deleted_owners_n = 0;
static int  deleted_owners_cap = 0;
static SubTransactionId deleted_top_subid = InvalidSubTransactionId;
static bool deleted_callbacks = false;

static void
deleted_xact_callback(XactEvent event, void *arg)
{
    (void) arg;
    switch (event)
    {
        case XACT_EVENT_COMMIT:
        case XACT_EVENT_PARALLEL_COMMIT:
        case XACT_EVENT_ABORT:
        case XACT_EVENT_PARALLEL_ABORT:
        case XACT_EVENT_PREPARE:
            deleted_set = NULL;
            deleted_owners = NULL;
            deleted_owners_n = deleted_owners_cap = 0;
            deleted_top_subid = InvalidSubTransactionId;
            break;
        default:
            break;
    }
}

/* A subtransaction's records: dropped when it rolls back, handed to its
 * parent when it commits.  Only a set holding records at or below the
 * subtransaction is walked. */
static void
deleted_subxact_callback(SubXactEvent event, SubTransactionId mySubid,
                         SubTransactionId parentSubid, void *arg)
{
    HASH_SEQ_STATUS seq;
    DeletedEntry *e;

    (void) arg;
    if (deleted_set == NULL || deleted_top_subid < mySubid)
        return;
    if (event != SUBXACT_EVENT_ABORT_SUB && event != SUBXACT_EVENT_COMMIT_SUB)
        return;
    hash_seq_init(&seq, deleted_set);
    while ((e = (DeletedEntry *) hash_seq_search(&seq)) != NULL)
    {
        if (e->subid < mySubid)
            continue;
        if (event == SUBXACT_EVENT_ABORT_SUB)
            (void) hash_search(deleted_set, &e->key, HASH_REMOVE, NULL);
        else
            e->subid = parentSubid;
    }
    deleted_top_subid = parentSubid;
}

/* The setting's value as the record's owner, one copy per value. */
static int
deleted_owner_index(const char *value)
{
    int         i;

    for (i = 0; i < deleted_owners_n; i++)
        if (strcmp(deleted_owners[i], value) == 0)
            return i;
    if (deleted_owners_n == deleted_owners_cap)
    {
        deleted_owners_cap = deleted_owners_cap == 0 ? 4 : deleted_owners_cap * 2;
        deleted_owners = deleted_owners == NULL
            ? MemoryContextAllocExtended(TopTransactionContext, deleted_owners_cap * sizeof(char *), MCXT_ALLOC_HUGE)
            : repalloc_huge(deleted_owners, deleted_owners_cap * sizeof(char *));
    }
    deleted_owners[deleted_owners_n] = MemoryContextStrdup(TopTransactionContext, value);
    return deleted_owners_n++;
}

void
pdb_membership_note_deleted(int kind, int64 id, bool user)
{
    const char *owner = user ? plexaridb_current_user_id : plexaridb_tenant_id;
    DeletedKey  key;
    DeletedEntry *e;
    bool        found;

    if (owner == NULL || owner[0] == '\0')
        return;
    if (!deleted_callbacks)
    {
        RegisterXactCallback(deleted_xact_callback, NULL);
        RegisterSubXactCallback(deleted_subxact_callback, NULL);
        deleted_callbacks = true;
    }
    if (deleted_set == NULL)
    {
        HASHCTL     ctl;

        memset(&ctl, 0, sizeof(ctl));
        ctl.keysize = sizeof(DeletedKey);
        ctl.entrysize = sizeof(DeletedEntry);
        ctl.hcxt = TopTransactionContext;
        deleted_set = hash_create("pdb membership: deleted under a guard", 64, &ctl,
                                  HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    }
    memset(&key, 0, sizeof(key));
    key.id = id;
    key.kind = kind;
    key.user = user ? 1 : 0;
    e = (DeletedEntry *) hash_search(deleted_set, &key, HASH_ENTER, &found);
    if (!found)
    {
        /* An earlier record keeps its (outer) subtransaction: rolling back
         * this one leaves the earlier delete standing. */
        e->subid = GetCurrentSubTransactionId();
        e->owner = deleted_owner_index(owner);
        if (e->subid > deleted_top_subid)
            deleted_top_subid = e->subid;
    }
}

/* Did this transaction delete it under the setting's guard, with the
 * setting's present value? */
static bool
deleted_under_guard(int kind, int64 id, bool user)
{
    const char *owner = user ? plexaridb_current_user_id : plexaridb_tenant_id;
    DeletedKey  key;
    DeletedEntry *e;

    if (deleted_set == NULL)
        return false;
    memset(&key, 0, sizeof(key));
    key.id = id;
    key.kind = kind;
    key.user = user ? 1 : 0;
    e = (DeletedEntry *) hash_search(deleted_set, &key, HASH_FIND, NULL);
    return e != NULL && strcmp(deleted_owners[e->owner], owner) == 0;
}

/* ------------------------------------------------------------------------
 * The membership guard
 * ------------------------------------------------------------------------ */

typedef struct MemberVerdict
{
    int64       id;
    int         state;          /* PDB_NODE_MISSING, _OWN, _OTHER */
} MemberVerdict;

typedef struct MemberCtx
{
    bool        user;           /* the user's guard, or the tenant's */
    int         kind;           /* PDB_MEMBER_NODE, PDB_MEMBER_EDGE */
    const char *fn;
    const char *setting;
    Relation    nrel;           /* pdb_nodes, for the node probe */
    TupleTableSlot *nslot;
    HTAB       *nodes;          /* node id -> state, this statement */
    HTAB       *edges;          /* relationship id -> state, this statement */
} MemberCtx;

/* The extension's membership table this is, by identity: PDB_MEMBER_NODE
 * or PDB_MEMBER_EDGE, or -1. */
static int
membership_relid_kind(Oid relid)
{
    if (relid == pdb_relid("pdb_node_graphs"))
        return PDB_MEMBER_NODE;
    if (relid == pdb_relid("pdb_edge_scope"))
        return PDB_MEMBER_EDGE;
    return -1;
}

/* The store holds name's rows, or the guard cannot answer: an ERROR, never
 * "missing" from a store that does not hold the table. */
static void
membership_store_require(const char *name, int kind, const char *fn)
{
    Oid         relid = pdb_relid(name);

    if (!OidIsValid(relid) || pdb_store_relid_kind(relid) != kind)
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("%s reads the graph store, and %s is not the store's table", fn, name)));
}

static HTAB *
verdict_table(const char *name)
{
    HASHCTL     ctl;

    memset(&ctl, 0, sizeof(ctl));
    ctl.keysize = sizeof(int64);
    ctl.entrysize = sizeof(MemberVerdict);
    ctl.hcxt = CurrentMemoryContext;
    return hash_create(name, 64, &ctl, HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
}

static int
node_state(MemberCtx *c, int64 id)
{
    MemberVerdict *v;
    bool        found;

    v = (MemberVerdict *) hash_search(c->nodes, &id, HASH_ENTER, &found);
    if (!found)
        v->state = pdb_tam_node_owner_state(c->nrel, c->nslot, id,
                                            c->user ? pdb_user_props_own
                                                    : pdb_tenant_props_carry);
    return v->state;
}

/* A relationship: missing, the setting's (under a tenant both endpoints
 * are the tenant's; under a user its creator_id is the user's), or
 * another's. */
static int
edge_state(MemberCtx *c, int64 id)
{
    MemberVerdict *v;
    bool        found;
    int64       from_node, to_node;

    v = (MemberVerdict *) hash_search(c->edges, &id, HASH_ENTER, &found);
    if (found)
        return v->state;
    if (!pdb_tam_edge_endpoints(id, &from_node, &to_node))
        v->state = PDB_NODE_MISSING;
    else if (c->user)
        v->state = pdb_edge_creator_is_user(id, c->fn) ? PDB_NODE_OWN : PDB_NODE_OTHER;
    else
        v->state = (node_state(c, from_node) == PDB_NODE_OWN &&
                    node_state(c, to_node) == PDB_NODE_OWN) ? PDB_NODE_OWN : PDB_NODE_OTHER;
    return v->state;
}

static void
membership_refuse(MemberCtx *c, int64 id, int state, bool is_new)
{
    const char *what = c->kind == PDB_MEMBER_NODE ? "Node" : "Relationship";
    const char *owner = c->user ? "user" : "tenant";

    if (state == PDB_NODE_OTHER)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("under %s a graph membership may name only the %s's own nodes and relationships",
                        c->setting, owner),
                 c->kind == PDB_MEMBER_NODE
                 ? errdetail("Node %lld carries another %s, or none.", (long long) id,
                             c->user ? "creator_id" : "tenant_id")
                 : c->user
                 ? errdetail("Relationship %lld carries another creator_id, or none.", (long long) id)
                 : errdetail("Relationship %lld joins a node that is not the tenant's.", (long long) id)));
    ereport(ERROR,
            (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
             errmsg("under %s a graph membership may name only the %s's own nodes and relationships",
                    c->setting, owner),
             is_new
             ? errdetail("%s %lld does not exist.", what, (long long) id)
             : errdetail("%s %lld no longer exists, and this transaction did not delete it as the %s's.",
                         what, (long long) id, owner)));
}

/* Every row of one transition table, read through a read pointer of its
 * own (the table's other readers keep theirs). */
static void
membership_judge_rows(MemberCtx *c, Relation rel, Tuplestorestate *ts, bool is_new)
{
    TupleTableSlot *slot = MakeSingleTupleTableSlot(RelationGetDescr(rel), &TTSOpsMinimalTuple);
    int         ptr = tuplestore_alloc_read_pointer(ts, EXEC_FLAG_REWIND);

    tuplestore_select_read_pointer(ts, ptr);
    tuplestore_rescan(ts);
    while (tuplestore_gettupleslot(ts, true, false, slot))
    {
        bool        isnull;
        Datum       d = slot_getattr(slot, 1, &isnull);
        int64       id;
        int         state;

        CHECK_FOR_INTERRUPTS();

        if (isnull)
            ereport(ERROR,
                    (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                     errmsg("under %s a graph membership must name a %s",
                            c->setting, c->kind == PDB_MEMBER_NODE ? "node" : "relationship")));
        id = DatumGetInt64(d);
        state = c->kind == PDB_MEMBER_NODE ? node_state(c, id) : edge_state(c, id);
        if (state == PDB_NODE_OWN)
            continue;
        if (state == PDB_NODE_MISSING && !is_new && deleted_under_guard(c->kind, id, c->user))
            continue;
        membership_refuse(c, id, state, is_new);
    }
    tuplestore_select_read_pointer(ts, 0);
    ExecDropSingleTupleTableSlot(slot);
}

/* The guard, under a set tenant (user false) or user (user true). */
static Datum
membership_guard(FunctionCallInfo fcinfo, bool user)
{
    TriggerData *td;
    MemberCtx   c;
    TupleDesc   desc;
    const char *column;

    memset(&c, 0, sizeof(c));
    c.user = user;
    c.fn = user ? "pdb_membership_user_guard" : "pdb_membership_tenant_guard";
    c.setting = user ? "plexaridb.current_user_id" : "plexaridb.tenant_id";
    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "%s: not called as a trigger", c.fn);
    td = (TriggerData *) fcinfo->context;
    if (!TRIGGER_FIRED_AFTER(td->tg_event) || !TRIGGER_FIRED_FOR_STATEMENT(td->tg_event) ||
        TRIGGER_FIRED_BY_TRUNCATE(td->tg_event))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("%s must fire AFTER INSERT, UPDATE or DELETE, FOR EACH STATEMENT", c.fn)));
    /* The extension's membership tables only, by identity: attached
     * elsewhere it would answer whose a node is to a table of anyone's. */
    c.kind = membership_relid_kind(RelationGetRelid(td->tg_relation));
    if (c.kind < 0)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("%s fires only on the extension's pdb_node_graphs and pdb_edge_scope, not on \"%s\"",
                        c.fn, RelationGetRelationName(td->tg_relation))));
    if (((TRIGGER_FIRED_BY_INSERT(td->tg_event) || TRIGGER_FIRED_BY_UPDATE(td->tg_event)) &&
         td->tg_newtable == NULL) ||
        ((TRIGGER_FIRED_BY_DELETE(td->tg_event) || TRIGGER_FIRED_BY_UPDATE(td->tg_event)) &&
         td->tg_oldtable == NULL))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("%s needs its transition tables (REFERENCING NEW TABLE, OLD TABLE)", c.fn)));
    desc = RelationGetDescr(td->tg_relation);
    column = c.kind == PDB_MEMBER_NODE ? "node_id" : "edge_id";
    if (desc->natts < 1 || strcmp(NameStr(TupleDescAttr(desc, 0)->attname), column) != 0)
        elog(ERROR, "%s: \"%s\" has no %s column at position 1",
             c.fn, RelationGetRelationName(td->tg_relation), column);

    membership_store_require("pdb_nodes", PDB_TAM_KIND_NODE, c.fn);
    if (c.kind == PDB_MEMBER_EDGE)
        membership_store_require("pdb_edges_topology", PDB_TAM_KIND_TOPOLOGY, c.fn);
    c.nrel = table_open(pdb_relid("pdb_nodes"), AccessShareLock);
    c.nslot = MakeSingleTupleTableSlot(RelationGetDescr(c.nrel), &TTSOpsVirtual);
    c.nodes = verdict_table("pdb membership: nodes");
    c.edges = verdict_table("pdb membership: relationships");

    if (td->tg_newtable != NULL)
        membership_judge_rows(&c, td->tg_relation, td->tg_newtable, true);
    if (td->tg_oldtable != NULL)
        membership_judge_rows(&c, td->tg_relation, td->tg_oldtable, false);

    ExecDropSingleTupleTableSlot(c.nslot);
    table_close(c.nrel, AccessShareLock);
    hash_destroy(c.nodes);
    hash_destroy(c.edges);
    return PointerGetDatum(NULL);
}

PG_FUNCTION_INFO_V1(pdb_membership_tenant_guard);

/* Under plexaridb.tenant_id: every membership row names the tenant's. */
Datum
pdb_membership_tenant_guard(PG_FUNCTION_ARGS)
{
    if (plexaridb_tenant_id == NULL || plexaridb_tenant_id[0] == '\0')
        return PointerGetDatum(NULL);
    return membership_guard(fcinfo, false);
}

PG_FUNCTION_INFO_V1(pdb_membership_user_guard);

/* Under plexaridb.current_user_id, with user isolation on: every
 * membership row names the user's own. */
Datum
pdb_membership_user_guard(PG_FUNCTION_ARGS)
{
    if (plexaridb_current_user_id == NULL || plexaridb_current_user_id[0] == '\0')
        return PointerGetDatum(NULL);
    return membership_guard(fcinfo, true);
}

/* ------------------------------------------------------------------------
 * The relationship guard's delete entry
 * ------------------------------------------------------------------------ */

extern Datum pdb_edge_tenant_guard(PG_FUNCTION_ARGS);

PG_FUNCTION_INFO_V1(pdb_edge_tenant_delete_guard);

/*
 * The relationship guard's DELETE trigger on pdb_edges_topology: the guard
 * itself (pdb_edge_tenant_guard, edge_tenant_guard.c), and then, the
 * statement's relationships being the tenant's, each recorded as deleted
 * under the guard, so that their scope rows' removal passes the membership
 * guard once they are gone.  A refusal raises before anything is recorded.
 */
Datum
pdb_edge_tenant_delete_guard(PG_FUNCTION_ARGS)
{
    TriggerData *td;
    Datum       result;
    TupleTableSlot *slot;
    int         ptr;

    if (plexaridb_tenant_id == NULL || plexaridb_tenant_id[0] == '\0')
        return PointerGetDatum(NULL);
    result = pdb_edge_tenant_guard(fcinfo);
    td = (TriggerData *) fcinfo->context;
    if (!TRIGGER_FIRED_BY_DELETE(td->tg_event) || td->tg_oldtable == NULL ||
        pdb_store_relid_identity(RelationGetRelid(td->tg_relation)) != PDB_TAM_KIND_TOPOLOGY)
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_edge_tenant_delete_guard must fire AFTER DELETE on the extension's "
                        "pdb_edges_topology, REFERENCING OLD TABLE")));
    if (RelationGetDescr(td->tg_relation)->natts < 1 ||
        strcmp(NameStr(TupleDescAttr(RelationGetDescr(td->tg_relation), 0)->attname), "edge_id") != 0)
        elog(ERROR, "pdb_edge_tenant_delete_guard: \"%s\" has no edge_id column at position 1",
             RelationGetRelationName(td->tg_relation));
    slot = MakeSingleTupleTableSlot(RelationGetDescr(td->tg_relation), &TTSOpsMinimalTuple);
    ptr = tuplestore_alloc_read_pointer(td->tg_oldtable, EXEC_FLAG_REWIND);
    tuplestore_select_read_pointer(td->tg_oldtable, ptr);
    tuplestore_rescan(td->tg_oldtable);
    while (tuplestore_gettupleslot(td->tg_oldtable, true, false, slot))
    {
        bool        isnull;
        Datum       d = slot_getattr(slot, 1, &isnull);

        CHECK_FOR_INTERRUPTS();
        if (!isnull)
            pdb_membership_note_deleted(PDB_MEMBER_EDGE, DatumGetInt64(d), false);
    }
    tuplestore_select_read_pointer(td->tg_oldtable, 0);
    ExecDropSingleTupleTableSlot(slot);
    return result;
}

/* ------------------------------------------------------------------------
 * TRUNCATE and the graph catalog
 * ------------------------------------------------------------------------ */

/* The tables a TRUNCATE under a tenant or a user is refused on: the store's
 * three, the membership tables and the node's satellites. */
static const char *const truncate_guarded[] = {
    "pdb_nodes", "pdb_edges_topology", "pdb_edge_payload",
    "pdb_node_graphs", "pdb_edge_scope",
    "pdb_node_embeddings", "pdb_node_fulltext",
};

static const char *
scope_setting(void)
{
    return pdb_tenant_active() ? "plexaridb.tenant_id" : "plexaridb.current_user_id";
}

PG_FUNCTION_INFO_V1(pdb_scope_truncate_guard);

/*
 * BEFORE TRUNCATE, FOR EACH STATEMENT: refused under a tenant or a user.
 * TRUNCATE fires no row's guard and empties every tenant's rows, and the
 * store's part of it cannot be rolled back, so it is refused before any
 * table in the statement is emptied.  It refuses to run on any table but
 * the extension's own, matched by identity.  When no tenant or user is set
 * the TRUNCATE goes ahead; on pdb_nodes, graph_store_truncate_hold_tables()
 * first locks the store's relationship tables, which it also empties.
 */
Datum
pdb_scope_truncate_guard(PG_FUNCTION_ARGS)
{
    TriggerData *td;
    Oid         relid;
    int         i;
    bool        ours = false;

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "pdb_scope_truncate_guard: not called as a trigger");
    td = (TriggerData *) fcinfo->context;
    if (!TRIGGER_FIRED_BEFORE(td->tg_event) || !TRIGGER_FIRED_BY_TRUNCATE(td->tg_event))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_scope_truncate_guard must fire BEFORE TRUNCATE")));
    if (!pdb_tenant_active() && !pdb_user_active())
    {
        graph_store_truncate_hold_tables(td->tg_relation);
        return PointerGetDatum(NULL);
    }
    relid = RelationGetRelid(td->tg_relation);
    for (i = 0; i < (int) lengthof(truncate_guarded); i++)
        if (relid == pdb_relid(truncate_guarded[i]))
            ours = true;
    if (!ours)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("pdb_scope_truncate_guard fires only on the extension's graph tables, not on \"%s\"",
                        RelationGetRelationName(td->tg_relation))));
    ereport(ERROR,
            (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
             errmsg("TRUNCATE %s is refused under %s",
                    RelationGetRelationName(td->tg_relation), scope_setting()),
             errdetail("It would empty every %s's rows, and the graph store's part of it cannot "
                       "be rolled back.", pdb_tenant_active() ? "tenant" : "user"),
             errhint("Delete the rows, or truncate in a session without a tenant or a user.")));
    return PointerGetDatum(NULL);   /* keep the compiler quiet */
}

void
pdb_graph_catalog_refuse(const char *tool)
{
    if (!pdb_tenant_active() && !pdb_user_active())
        return;
    ereport(ERROR,
            (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
             errmsg("%s does not run under %s", tool, scope_setting()),
             errdetail("Graphs belong to no tenant or user: the graph catalog is written only in "
                       "a session without either."),
             errhint("Create and drop graphs in a session without a tenant or a user.")));
}

PG_FUNCTION_INFO_V1(pdb_graph_catalog_guard);

/* BEFORE INSERT, UPDATE, DELETE or TRUNCATE on pdb_graphs, FOR EACH
 * STATEMENT: refused under a tenant or a user. */
Datum
pdb_graph_catalog_guard(PG_FUNCTION_ARGS)
{
    TriggerData *td;

    if (!pdb_tenant_active() && !pdb_user_active())
        return PointerGetDatum(NULL);
    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "pdb_graph_catalog_guard: not called as a trigger");
    td = (TriggerData *) fcinfo->context;
    if (!TRIGGER_FIRED_BEFORE(td->tg_event) || !TRIGGER_FIRED_FOR_STATEMENT(td->tg_event))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_graph_catalog_guard must fire BEFORE, FOR EACH STATEMENT")));
    if (RelationGetRelid(td->tg_relation) != pdb_relid("pdb_graphs"))
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("pdb_graph_catalog_guard fires only on the extension's pdb_graphs, not on \"%s\"",
                        RelationGetRelationName(td->tg_relation))));
    pdb_graph_catalog_refuse(TRIGGER_FIRED_BY_INSERT(td->tg_event) ? "an INSERT into pdb_graphs"
                             : TRIGGER_FIRED_BY_UPDATE(td->tg_event) ? "an UPDATE of pdb_graphs"
                             : TRIGGER_FIRED_BY_DELETE(td->tg_event) ? "a DELETE from pdb_graphs"
                             : "a TRUNCATE of pdb_graphs");
    return PointerGetDatum(NULL);
}
