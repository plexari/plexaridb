/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * edge_type_lock.c - The locks a new edge type is registered under.
 *
 * _pdb_edge_type_register (001_schema.sql) takes two kinds of lock, both
 * advisory locks in the extension's own fields (plexaridb.h), not
 * pg_advisory keys in the user's space, and both withheld from PUBLIC:
 *   - the registrant's lock (PDB_EDGE_TYPE_LOCK_FIELD, keyed by the
 *     registrant), to transaction end: one registrant's registrations take
 *     turns, so its quota count is exact; two registrants never wait on
 *     each other here, so one holding a registration open stalls only its
 *     own, where a single lock for the database would stall everyone's;
 *   - an id's lock (PDB_EDGE_TYPE_ID_LOCK_FIELD), taken without waiting by
 *     _pdb_edge_type_reserve: the lowest id no committed type holds and no
 *     registration in flight has reserved.  A registration never waits on
 *     another's id; an id whose registration rolls back is free again.
 * Two registrations of one new name still wait on each other, on the
 * name's unique index (one name has one id).
 *
 * Under REPEATABLE READ or SERIALIZABLE the registration's snapshot can
 * predate a type another session registered, so the catalog is read under
 * the latest snapshot (_pdb_edge_type_latest, _pdb_edge_type_reserve), as a
 * foreign-key check reads the referenced table.
 *
 * Each new type is charged to its registrant: the tenant when
 * plexaridb.tenant_id is set (pdb_edge_types.registered_tenant), else the
 * outer role -- the one SET ROLE or a login chose, which the registration's
 * SECURITY DEFINER frame does not change -- held by its identifier
 * (pdb_edge_types.registered_role), so a rename keeps the charge and a new
 * role under an old name starts uncharged.  The key is computed here, never passed in, so a
 * caller cannot charge another.  plexaridb.edge_type_quota caps the types
 * one key may register; a superuser or the catalog's owner is exempt, but
 * only with no tenant set: a tenant is charged whoever its login is.
 */

#include "postgres.h"

#include "access/htup_details.h"
#include "catalog/pg_class.h"
#include "catalog/pg_type.h"
#include "common/hashfn.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "storage/lock.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"

#include "plexaridb.h"
#include "tenant_guard.h"

static char *edge_type_registrant(bool *quota_applies, char **tenant, Oid *role);

PG_FUNCTION_INFO_V1(pdb_edge_type_lock);

/* _pdb_edge_type_lock(): the registrant's lock, to the end of the
 * transaction (keyed by edge_type_registrant, never by an argument). */
Datum
pdb_edge_type_lock(PG_FUNCTION_ARGS)
{
    LOCKTAG     tag;
    bool        quota_applies;
    char       *tenant;
    Oid         role;
    char       *key = edge_type_registrant(&quota_applies, &tenant, &role);
    uint64      h = hash_bytes_extended((const unsigned char *) key, (int) strlen(key), 0);

    SET_LOCKTAG_ADVISORY(tag, MyDatabaseId, (uint32) (h >> 32), (uint32) h,
                         PDB_EDGE_TYPE_LOCK_FIELD);
    (void) LockAcquire(&tag, ExclusiveLock, false, false);
    PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(pdb_edge_type_reserve);

/*
 * _pdb_edge_type_reserve(limit): an id for a new type, below limit when one
 * is free, reserved to transaction end.  Tries, lowest first, each id no
 * committed type holds (the latest snapshot), then the ids above them: an
 * id whose lock another registration holds is skipped, never waited for;
 * one taken is checked again under a new latest snapshot (a holder that
 * committed released its lock only after its row became visible).  A
 * lock this transaction already held is its own reservation, whose row
 * the check then finds.  Answers limit when every id below it is taken.
 */
Datum
pdb_edge_type_reserve(PG_FUNCTION_ARGS)
{
    int32       limit = PG_GETARG_INT32(0);
    Oid         argtype = INT4OID;
    SPIPlanPtr  used;
    int32      *free_ids;
    int         nfree;
    int32       c = -1;
    int32       next;
    int         i;

    SPIPlanPtr  frees;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "_pdb_edge_type_reserve: SPI_connect failed");
    frees = SPI_prepare("SELECT s::int FROM generate_series(0, "
                        "  (SELECT COALESCE(max(type_id) + 1, 0) FROM pdb_edge_types)) s "
                        "WHERE NOT EXISTS (SELECT 1 FROM pdb_edge_types t WHERE t.type_id = s) "
                        "ORDER BY s", 0, NULL);
    if (frees == NULL)
        elog(ERROR, "_pdb_edge_type_reserve: SPI_prepare failed");
    if (SPI_execute_snapshot(frees, NULL, NULL, GetLatestSnapshot(), InvalidSnapshot,
                             true, false, 0) != SPI_OK_SELECT)
        elog(ERROR, "_pdb_edge_type_reserve: reading the free ids failed");
    nfree = (int) SPI_processed;
    free_ids = palloc_extended(sizeof(int32) * Max(nfree, 1), MCXT_ALLOC_HUGE);
    for (i = 0; i < nfree; i++)
    {
        bool        isnull;

        free_ids[i] = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[i],
                                                  SPI_tuptable->tupdesc, 1, &isnull));
    }
    used = SPI_prepare("SELECT 1 FROM pdb_edge_types WHERE type_id = $1", 1, &argtype);
    if (used == NULL)
        elog(ERROR, "_pdb_edge_type_reserve: SPI_prepare failed");

    next = nfree > 0 ? free_ids[nfree - 1] : 0;
    for (i = 0;; i++)
    {
        LOCKTAG     tag;
        LockAcquireResult got;
        Datum       arg;

        CHECK_FOR_INTERRUPTS();
        c = i < nfree ? free_ids[i] : ++next;
        if (c >= limit)
        {
            if (i < nfree)
                continue;
            c = limit;
            break;
        }
        SET_LOCKTAG_ADVISORY(tag, MyDatabaseId, (uint32) c, 0,
                             PDB_EDGE_TYPE_ID_LOCK_FIELD);
        got = LockAcquire(&tag, ExclusiveLock, false, true);
        if (got == LOCKACQUIRE_NOT_AVAIL)
            continue;
        arg = Int32GetDatum(c);
        if (SPI_execute_snapshot(used, &arg, NULL, GetLatestSnapshot(), InvalidSnapshot,
                                 true, false, 1) != SPI_OK_SELECT)
            elog(ERROR, "_pdb_edge_type_reserve: checking id %d failed", c);
        if (SPI_processed == 0)
            break;
        /* Taken: committed since the read, or this transaction's own.  A
         * lock taken just now is released; one this transaction already
         * held is its own reservation and is kept. */
        if (got == LOCKACQUIRE_OK)
            (void) LockRelease(&tag, ExclusiveLock, false);
    }
    SPI_finish();
    PG_RETURN_INT32(c);
}

/* The registrant: its lock key, whether the quota applies to it, and who it
 * is -- *tenant (the tenant id) under a tenant, else *role (the outer
 * role's identifier); the other is NULL or InvalidOid.  The lock key names
 * the role by identifier, so a renamed role keeps its lock. */
static char *
edge_type_registrant(bool *quota_applies, char **tenant, Oid *role)
{
    Oid         outer = GetOuterUserId();

    *tenant = NULL;
    *role = InvalidOid;
    if (pdb_tenant_active())
    {
        *quota_applies = true;
        *tenant = pstrdup(plexaridb_tenant_id);
        return psprintf("tenant:%s", plexaridb_tenant_id);
    }
    *quota_applies = true;
    if (superuser_arg(outer))
        *quota_applies = false;
    else
    {
        Oid         relid = pdb_relid("pdb_edge_types");
        HeapTuple   tup;

        if (OidIsValid(relid) &&
            (tup = SearchSysCache1(RELOID, ObjectIdGetDatum(relid))) != NULL)
        {
            if (((Form_pg_class) GETSTRUCT(tup))->relowner == outer)
                *quota_applies = false;
            ReleaseSysCache(tup);
        }
    }
    *role = outer;
    return psprintf("role:%u", outer);
}

PG_FUNCTION_INFO_V1(pdb_edge_type_registrant);

/* _pdb_edge_type_registrant(): the registrant a new type is charged to, as
 * a message names it: tenant:<id>, or role:<the role's current name>. */
Datum
pdb_edge_type_registrant(PG_FUNCTION_ARGS)
{
    bool        quota_applies;
    char       *tenant;
    Oid         role;

    (void) edge_type_registrant(&quota_applies, &tenant, &role);
    if (tenant)
        PG_RETURN_TEXT_P(cstring_to_text(psprintf("tenant:%s", tenant)));
    PG_RETURN_TEXT_P(cstring_to_text(psprintf("role:%s", GetUserNameFromId(role, false))));
}

PG_FUNCTION_INFO_V1(pdb_edge_type_registrant_tenant);

/* _pdb_edge_type_registrant_tenant(): the tenant a new type is charged to,
 * or NULL when it is charged to a role. */
Datum
pdb_edge_type_registrant_tenant(PG_FUNCTION_ARGS)
{
    bool        quota_applies;
    char       *tenant;
    Oid         role;

    (void) edge_type_registrant(&quota_applies, &tenant, &role);
    if (!tenant)
        PG_RETURN_NULL();
    PG_RETURN_TEXT_P(cstring_to_text(tenant));
}

PG_FUNCTION_INFO_V1(pdb_edge_type_registrant_role);

/* _pdb_edge_type_registrant_role(): the role a new type is charged to, by
 * identifier, or NULL when it is charged to a tenant. */
Datum
pdb_edge_type_registrant_role(PG_FUNCTION_ARGS)
{
    bool        quota_applies;
    char       *tenant;
    Oid         role;

    (void) edge_type_registrant(&quota_applies, &tenant, &role);
    if (!OidIsValid(role))
        PG_RETURN_NULL();
    PG_RETURN_OID(role);
}

PG_FUNCTION_INFO_V1(pdb_edge_type_latest);

/* _pdb_edge_type_latest(name): {the name's id or NULL, the next free id,
 * the types the registrant has registered, the quota that applies to it
 * (0: none)}, read under the latest snapshot.  The caller holds the
 * registration lock, so no other registration commits between this read
 * and its insert. */
Datum
pdb_edge_type_latest(PG_FUNCTION_ARGS)
{
    Datum       args[3];
    char        argnulls[3] = {' ', ' ', ' '};
    Oid         argtypes[3] = {TEXTOID, TEXTOID, REGROLEOID};
    SPIPlanPtr  plan;
    Datum       elems[4];
    bool        nulls[4];
    int         dims[1] = {4};
    int         lbs[1] = {1};
    ArrayType  *result;
    bool        quota_applies;
    char       *tenant;
    Oid         role;
    int         i;

    (void) edge_type_registrant(&quota_applies, &tenant, &role);
    args[0] = PG_GETARG_DATUM(0);
    args[1] = tenant ? CStringGetTextDatum(tenant) : (Datum) 0;
    argnulls[1] = tenant ? ' ' : 'n';
    args[2] = ObjectIdGetDatum(role);
    argnulls[2] = OidIsValid(role) ? ' ' : 'n';
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "_pdb_edge_type_latest: SPI_connect failed");
    plan = SPI_prepare("SELECT (SELECT type_id::int FROM pdb_edge_types WHERE edge_type = $1), "
                       "(SELECT COALESCE(max(type_id) + 1, 0)::int FROM pdb_edge_types), "
                       "(SELECT count(*)::int FROM pdb_edge_types "
                       " WHERE registered_tenant = $2 OR registered_role = $3)",
                       3, argtypes);
    if (plan == NULL)
        elog(ERROR, "_pdb_edge_type_latest: SPI_prepare failed");
    if (SPI_execute_snapshot(plan, args, argnulls, GetLatestSnapshot(), InvalidSnapshot,
                             true, false, 1) != SPI_OK_SELECT || SPI_processed != 1)
        elog(ERROR, "_pdb_edge_type_latest: the read failed");
    for (i = 0; i < 3; i++)
        elems[i] = Int32GetDatum(DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                                                             SPI_tuptable->tupdesc,
                                                             i + 1, &nulls[i])));
    SPI_finish();

    elems[3] = Int32GetDatum(quota_applies ? plexaridb_edge_type_quota : 0);
    nulls[3] = false;
    result = construct_md_array(elems, nulls, 1, dims, lbs, INT4OID, 4, true, TYPALIGN_INT);
    PG_RETURN_ARRAYTYPE_P(result);
}
