/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * edge_tenant_guard.c -- under plexaridb.tenant_id a relationship is the
 * tenant's by its endpoints, and no write touches another tenant's.
 *
 * Under a tenant T, an INSERT, UPDATE or DELETE on the relationship tables
 * (pdb_edges_topology, pdb_edge_payload) may touch a relationship only when
 * both its endpoints exist and carry T's tenant_id.  One statement-level
 * trigger function, attached AFTER each command with its transition table,
 * checks the rows the statement wrote:
 *
 *   topology INSERT   the new rows' endpoints;
 *   topology UPDATE   the old rows' and the new rows' endpoints;
 *   topology DELETE   the old rows' endpoints;
 *   payload  INSERT   the endpoints of the new rows' relationships, when the
 *                     relationship exists: a payload written before its
 *                     relationship is checked with the relationship's own
 *                     insert, and the store refuses at commit one whose
 *                     relationship this transaction never created;
 *   payload  UPDATE   the endpoints of the new rows' relationships;
 *   payload  DELETE   the endpoints of the old rows' relationships.
 *
 * A refusal raises 42501 and the statement rolls back.  The endpoints are
 * read from the store directly (pdb_tam_node_of_tenant), so neither the
 * role's policies nor its privileges hide one, and each is locked at SHARE
 * as Cypher's write locks an endpoint.  An endpoint that does not exist --
 * not yet written, with the endpoint keys deferred -- is refused, and so is
 * one without a tenant_id.  When no tenant is set it returns at its opening
 * comparison.  Replica mode and disabled triggers skip the guard: replica
 * mode is a superuser's, and a table's owner may disable its triggers, so
 * neither belongs in a session a tenant reaches.  Every path that writes
 * the tables through SQL -- the pdb_edges view, pdb_create_edge, Cypher,
 * REST, APOC, batch import, COPY -- meets it; the store's own writers
 * refuse to run under a tenant.
 */
#include "postgres.h"

#include "access/table.h"
#include "commands/trigger.h"
#include "executor/executor.h"
#include "executor/tuptable.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "parser/parse_relation.h"
#include "utils/hsearch.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/tuplestore.h"

#include "plexaridb.h"
#include "tenant_guard.h"

/* The endpoints this statement has already checked: each node is locked and
 * read once, however many of the statement's relationships name it. */
typedef struct EdgeGuardState
{
    Relation        nrel;           /* pdb_nodes */
    TupleTableSlot *nslot;          /* a row of it, for the probe */
    HTAB           *checked;        /* node_id -> its answer */
} EdgeGuardState;

typedef struct EdgeGuardNode
{
    int64       node_id;
    bool        ok;
} EdgeGuardNode;

static bool
edge_guard_node_ok(EdgeGuardState *st, int64 node_id)
{
    EdgeGuardNode *e;
    bool        found;

    e = (EdgeGuardNode *) hash_search(st->checked, &node_id, HASH_ENTER, &found);
    if (!found)
        e->ok = pdb_tam_node_of_tenant(st->nrel, st->nslot, node_id);
    return e->ok;
}

static void
edge_guard_check(EdgeGuardState *st, int64 edge_id, int64 from_node, int64 to_node)
{
    int64       bad;

    if (!edge_guard_node_ok(st, from_node))
        bad = from_node;
    else if (!edge_guard_node_ok(st, to_node))
        bad = to_node;
    else
        return;
    ereport(ERROR,
            (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
             errmsg("under plexaridb.tenant_id a relationship may join only the tenant's own nodes"),
             errdetail("Relationship %lld joins node %lld, which carries another tenant_id or "
                       "none, or does not exist.",
                       (long long) edge_id, (long long) bad)));
}

static int
edge_guard_attnum(Relation rel, const char *name)
{
    int         att = attnameAttNum(rel, name, false);

    if (att <= 0)
        elog(ERROR, "pdb_edge_tenant_guard: \"%s\" has no %s column",
             RelationGetRelationName(rel), name);
    return att;
}

/* Each row of a transition table: the relationship it names and, for a
 * topology row, its endpoints; for a payload row, the relationship's
 * endpoints from the store.  missing_ok: a payload row whose relationship
 * is not live yet is passed (its relationship's insert is checked). */
static void
edge_guard_rows(EdgeGuardState *st, Relation rel, bool topology,
                Tuplestorestate *rows, bool missing_ok)
{
    TupleTableSlot *slot;
    int         eid_att = edge_guard_attnum(rel, "edge_id");
    int         from_att = topology ? edge_guard_attnum(rel, "from_node") : 0;
    int         to_att = topology ? edge_guard_attnum(rel, "to_node") : 0;

    if (rows == NULL)
        elog(ERROR, "pdb_edge_tenant_guard: the trigger has no transition table");
    slot = MakeSingleTupleTableSlot(RelationGetDescr(rel), &TTSOpsMinimalTuple);
    tuplestore_rescan(rows);
    while (tuplestore_gettupleslot(rows, true, false, slot))
    {
        bool        isnull;
        int64       edge_id, from_node, to_node;

        CHECK_FOR_INTERRUPTS();
        edge_id = DatumGetInt64(slot_getattr(slot, eid_att, &isnull));
        if (isnull)
            continue;
        if (topology)
        {
            bool        fnull, tnull;

            from_node = DatumGetInt64(slot_getattr(slot, from_att, &fnull));
            to_node = DatumGetInt64(slot_getattr(slot, to_att, &tnull));
            if (fnull || tnull)
                ereport(ERROR,
                        (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                         errmsg("under plexaridb.tenant_id a relationship may join only the tenant's own nodes"),
                         errdetail("Relationship %lld names no endpoint.", (long long) edge_id)));
        }
        else if (!pdb_tam_edge_endpoints(edge_id, &from_node, &to_node))
        {
            if (missing_ok)
                continue;
            ereport(ERROR,
                    (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                     errmsg("under plexaridb.tenant_id a relationship's properties may be changed "
                            "only on the tenant's own relationships"),
                     errdetail("Relationship %lld does not exist.", (long long) edge_id)));
        }
        edge_guard_check(st, edge_id, from_node, to_node);
    }
    ExecDropSingleTupleTableSlot(slot);
}

PG_FUNCTION_INFO_V1(pdb_edge_tenant_guard);

Datum
pdb_edge_tenant_guard(PG_FUNCTION_ARGS)
{
    TriggerData *td;
    Relation    rel;
    int         kind;
    bool        topology;
    EdgeGuardState st;
    HASHCTL     ctl;

    if (plexaridb_tenant_id == NULL || plexaridb_tenant_id[0] == '\0')
        return PointerGetDatum(NULL);

    if (!CALLED_AS_TRIGGER(fcinfo))
        elog(ERROR, "pdb_edge_tenant_guard: not called as a trigger");
    td = (TriggerData *) fcinfo->context;
    if (!TRIGGER_FIRED_AFTER(td->tg_event) || !TRIGGER_FIRED_FOR_STATEMENT(td->tg_event))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_edge_tenant_guard must fire AFTER, FOR EACH STATEMENT")));
    rel = td->tg_relation;
    /* The extension's relationship tables only, by identity: attached
     * elsewhere it would answer whether a node is a tenant's to a table of
     * anyone's. */
    kind = pdb_store_relid_identity(RelationGetRelid(rel));
    if (kind != PDB_TAM_KIND_TOPOLOGY && kind != PDB_TAM_KIND_PAYLOAD)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("pdb_edge_tenant_guard fires only on the extension's pdb_edges_topology "
                        "and pdb_edge_payload, not on \"%s\"",
                        RelationGetRelationName(rel))));
    topology = (kind == PDB_TAM_KIND_TOPOLOGY);

    st.nrel = table_open(pdb_relid("pdb_nodes"), AccessShareLock);
    st.nslot = MakeSingleTupleTableSlot(RelationGetDescr(st.nrel), &TTSOpsVirtual);
    memset(&ctl, 0, sizeof(ctl));
    ctl.keysize = sizeof(int64);
    ctl.entrysize = sizeof(EdgeGuardNode);
    ctl.hcxt = CurrentMemoryContext;
    st.checked = hash_create("pdb_edge_tenant_guard nodes", 64, &ctl,
                             HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    if (TRIGGER_FIRED_BY_INSERT(td->tg_event))
        edge_guard_rows(&st, rel, topology, td->tg_newtable, !topology);
    else if (TRIGGER_FIRED_BY_UPDATE(td->tg_event))
    {
        /* A topology update may move a relationship: its old endpoints and
         * its new ones.  A payload update keeps its relationship. */
        if (topology)
            edge_guard_rows(&st, rel, true, td->tg_oldtable, false);
        edge_guard_rows(&st, rel, topology, td->tg_newtable, false);
    }
    else if (TRIGGER_FIRED_BY_DELETE(td->tg_event))
        edge_guard_rows(&st, rel, topology, td->tg_oldtable, false);
    else
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_edge_tenant_guard fires on INSERT, UPDATE or DELETE")));

    hash_destroy(st.checked);
    ExecDropSingleTupleTableSlot(st.nslot);
    table_close(st.nrel, AccessShareLock);
    return PointerGetDatum(NULL);
}
