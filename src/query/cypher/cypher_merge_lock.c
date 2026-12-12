/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_merge_lock.c - The lock every MERGE takes before it looks for its
 * pattern, and the creator table that keeps it from creating a duplicate
 * under a transaction snapshot.
 *
 * MERGE matches its pattern and creates it when nothing matched.  A row
 * lock covers only rows that exist, so two transactions could both see
 * nothing and both create; MERGE is the product's only uniqueness tool.
 * Every MERGE therefore takes a lock named by its pattern first:
 *
 *   - the pattern is canonical (cypher_merge_lock.h): one lock for every
 *     spelling of one pattern;
 *   - the lock is the pattern's 64-bit hash on one of
 *     PDB_MERGE_LOCK_STRIPES stripes, an advisory lock in the extension's
 *     own field (PDB_MERGE_LOCK_FIELD), with the database and the graph in
 *     the tag: graphs never wait on each other, no user lock waits on it,
 *     and a transaction holds at most that many per graph (plexaridb.h).
 *     Two patterns on one stripe wait for each other needlessly, once in
 *     PDB_MERGE_LOCK_STRIPES;
 *   - under plexaridb.tenant_id, a tenant's MERGE matches and creates only
 *     rows tagged for the tenant (the scope predicate, the stamp trigger,
 *     the store's backstop, the relationship guard), so two tenants'
 *     MERGEs never need each other's lock.  A tenant takes the stripe in
 *     share mode and its own stripe (PDB_MERGE_TENANT_LOCK_FIELD, the
 *     tenant in the tag) exclusively; a session with no tenant, which
 *     matches every tenant's rows, takes the stripe exclusively.
 *     Tenants wait for each other only on a tag collision, and every
 *     tenant still waits for, and holds up, an unscoped MERGE of the
 *     stripe -- and for each other while one is queued for it;
 *   - held to the end of the transaction;
 *   - a statement that takes PDB_MERGE_GATE_STRIPES stripes or more takes
 *     its graph's gate before the first of them (merge_gate).  Stripes
 *     are sorted within a statement only, so two transactions of several
 *     such statements would each wait for a stripe the other holds; at
 *     the gate the later one waits holding no stripe.  The gate orders
 *     waits and nothing else: a MERGE of few patterns takes none, and
 *     every pattern's stripe is taken under it as without it.  A
 *     session whose plexaridb.tenant_id changes between two such
 *     statements of one transaction holds the graph's gate in share mode
 *     and then asks for it exclusively; two of those deadlock.
 *
 * Under READ COMMITTED that is enough: a MERGE that waited matches under a
 * new snapshot and sees what the other created.  Under REPEATABLE READ and
 * SERIALIZABLE it is not: the MERGE matches under its transaction's
 * snapshot, which does not see a creation committed after it was taken --
 * whether this MERGE waited for the creator or found the lock already
 * free.  The graph tables take no predicate locks, so serializable
 * snapshot isolation (SSI) does not see the conflict either.  The creator
 * table closes it: a transaction that
 * created a pattern records its xid against the pattern's hash when it
 * commits, and a MERGE about to create under a transaction snapshot raises
 * a serialization failure if the pattern's last creator committed but is
 * invisible to its snapshot.  The table is bounded; what it cannot hold it
 * answers conservatively (merge_check_unseen).  Its entries are per
 * pattern and tenant, because the writers that take turns on one lock are
 * one tenant's, or the unscoped sessions'.
 */

#include "postgres.h"

#include "access/transam.h"
#include "access/twophase.h"
#include "access/xact.h"
#include "catalog/pg_type.h"
#include "common/hashfn.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "port/atomics.h"
#include "storage/ipc.h"
#include "storage/lock.h"
#include "storage/lwlock.h"
#include "storage/procarray.h"
#include "storage/shmem.h"
#include "storage/spin.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/jsonb.h"
#include "utils/memutils.h"
#include "utils/snapmgr.h"
#include "utils/acl.h"

#include "plexaridb.h"
#include "cypher_exec.h"
#include "cypher_merge_lock.h"

/* The creator table: 4096 sets of 4 entries in shared memory (about
 * 576 kB on a 64-bit build).  A pattern's set is chosen by its hash with
 * the database and the graph, not by its lock stripe. */
#define PDB_MERGE_CREATOR_WAYS      4
#define PDB_MERGE_CREATOR_SETS      4096
/* Horizons a set keeps, one bucket for the databases that hash to it. */
#define PDB_MERGE_HORIZON_BUCKETS   16

/* ============================================================================
 * The canonical pattern
 * ============================================================================ */

static int
merge_label_cmp(const void *a, const void *b)
{
    return strcmp(*(const char *const *) a, *(const char *const *) b);
}

static uint64
merge_hash_str(const char *s)
{
    return hash_bytes_extended((const unsigned char *) s, (int) strlen(s), 0);
}

/* A pattern's properties, when it has any: an empty map is none. */
static bool
merge_props_present(Datum props)
{
    Jsonb      *jb;

    if (DatumGetPointer(props) == NULL)
        return false;
    jb = DatumGetJsonbP(props);
    return !(JB_ROOT_IS_OBJECT(jb) && JB_ROOT_COUNT(jb) == 0);
}

/* The pattern's 64-bit hash: the kind; a node's labels sorted, each once;
 * a relationship's type and its endpoints in id order; the properties by
 * jsonb's equality-consistent hash. */
static uint64
merge_desc_hash(const CypherMergeLockDesc *d)
{
    uint64      h = hash_bytes_uint32_extended((uint32) d->kind, 0);

    if (d->kind == CYPHER_MERGE_LOCK_NODE)
    {
        int         kept = 0;

        if (d->label_count > 0)
        {
            const char **sorted = palloc(sizeof(char *) * d->label_count);
            const char *prev = NULL;
            int         i;

            memcpy(sorted, d->labels, sizeof(char *) * d->label_count);
            qsort(sorted, d->label_count, sizeof(char *), merge_label_cmp);
            for (i = 0; i < d->label_count; i++)
            {
                if (sorted[i][0] == '\0')
                    continue;
                if (prev != NULL && strcmp(prev, sorted[i]) == 0)
                    continue;
                h = hash_combine64(h, merge_hash_str(sorted[i]));
                prev = sorted[i];
                kept++;
            }
            pfree(sorted);
        }
        h = hash_combine64(h, (uint64) kept);
    }
    else
    {
        int64       lo = Min(d->start_id, d->end_id);
        int64       hi = Max(d->start_id, d->end_id);

        h = hash_combine64(h, merge_hash_str(d->rel_type ? d->rel_type : ""));
        h = hash_combine64(h, hash_bytes_extended((const unsigned char *) &lo,
                                                  sizeof(lo), 0));
        h = hash_combine64(h, hash_bytes_extended((const unsigned char *) &hi,
                                                  sizeof(hi), 0));
    }
    if (merge_props_present(d->properties))
        h = hash_combine64(h, DatumGetUInt64(DirectFunctionCall2(jsonb_hash_extended,
                                                                 d->properties,
                                                                 UInt64GetDatum(0))));
    return h;
}

uint64
cypher_merge_lock_pattern_key(const CypherMergeLockDesc *d)
{
    return merge_desc_hash(d);
}

/* ============================================================================
 * The lock
 * ============================================================================ */

/* A tenant as the lock and the creator table name it: 0 for none, never 0
 * for one. */
static uint64
merge_tenant_hash(const char *tenant)
{
    uint64      h;

    if (tenant == NULL || tenant[0] == '\0')
        return 0;
    h = merge_hash_str(tenant);
    return h != 0 ? h : 1;
}

typedef struct MergeLockKey
{
    int32       graph_id;
    uint32      stripe;
    uint64      tenant;         /* merge_tenant_hash */
} MergeLockKey;

static MergeLockKey
merge_lock_key(const CypherMergeLockDesc *d)
{
    MergeLockKey k;

    k.graph_id = d->graph_id;
    k.stripe = (uint32) (merge_desc_hash(d) % PDB_MERGE_LOCK_STRIPES);
    k.tenant = merge_tenant_hash(d->tenant);
    return k;
}

/* The tenant's own stripe: the stripe and the tenant in one 32-bit field,
 * so a tenant holds at most PDB_MERGE_LOCK_STRIPES of them per graph. */
static uint32
merge_tenant_stripe(MergeLockKey k)
{
    return (uint32) hash_combine64(k.tenant, (uint64) k.stripe);
}

static bool
merge_lock_tag(LOCKTAG *tag, LOCKMODE mode)
{
    if (LockAcquire(tag, mode, false, true) != LOCKACQUIRE_NOT_AVAIL)
        return false;
    (void) LockAcquire(tag, mode, false, false);
    return true;
}

/* The shared stripe: exclusive with no tenant, shared under one. */
static bool
merge_lock_shared_stripe(MergeLockKey k)
{
    LOCKTAG     tag;

    SET_LOCKTAG_ADVISORY(tag, MyDatabaseId, (uint32) k.graph_id, k.stripe,
                         PDB_MERGE_LOCK_FIELD);
    return merge_lock_tag(&tag, k.tenant != 0 ? ShareLock : ExclusiveLock);
}

static bool
merge_lock_own_stripe(MergeLockKey k)
{
    LOCKTAG     tag;

    SET_LOCKTAG_ADVISORY(tag, MyDatabaseId, (uint32) k.graph_id,
                         merge_tenant_stripe(k), PDB_MERGE_TENANT_LOCK_FIELD);
    return merge_lock_tag(&tag, ExclusiveLock);
}

/* Take a pattern's locks; true when another transaction held one. */
static bool
merge_lock_stripe(MergeLockKey k)
{
    bool        waited = merge_lock_shared_stripe(k);

    if (k.tenant != 0 && merge_lock_own_stripe(k))
        waited = true;
    return waited;
}

/*
 * The gate of a statement of many patterns.  With no tenant, the graph's
 * gate exclusively: one such transaction at a time in the graph.  Under a
 * tenant, the graph's gate in share mode and the tenant's own
 * exclusively: one at a time in the tenant, none beside an unscoped one,
 * and no tenant holding up another's.  Held to the end of the
 * transaction, as the stripes are.
 */
static void
merge_gate(int32 graph_id, uint64 tenant)
{
    LOCKTAG     tag;

    SET_LOCKTAG_ADVISORY(tag, MyDatabaseId, (uint32) graph_id, 0,
                         PDB_MERGE_GATE_LOCK_FIELD);
    (void) merge_lock_tag(&tag, tenant != 0 ? ShareLock : ExclusiveLock);
    if (tenant == 0)
        return;
    SET_LOCKTAG_ADVISORY(tag, MyDatabaseId, (uint32) graph_id,
                         (uint32) (tenant ^ (tenant >> 32)),
                         PDB_MERGE_TENANT_GATE_LOCK_FIELD);
    (void) merge_lock_tag(&tag, ExclusiveLock);
}

bool
cypher_merge_lock(const CypherMergeLockDesc *d)
{
    return merge_lock_stripe(merge_lock_key(d));
}

static int
merge_key_cmp(const void *a, const void *b)
{
    const MergeLockKey *x = (const MergeLockKey *) a;
    const MergeLockKey *y = (const MergeLockKey *) b;

    if (x->graph_id != y->graph_id)
        return x->graph_id < y->graph_id ? -1 : 1;
    if (x->stripe != y->stripe)
        return x->stripe < y->stripe ? -1 : 1;
    if (x->tenant != y->tenant)
        return x->tenant < y->tenant ? -1 : 1;
    return 0;
}

static int
merge_own_cmp(const void *a, const void *b)
{
    const MergeLockKey *x = (const MergeLockKey *) a;
    const MergeLockKey *y = (const MergeLockKey *) b;
    uint32      sx = merge_tenant_stripe(*x);
    uint32      sy = merge_tenant_stripe(*y);

    if (x->graph_id != y->graph_id)
        return x->graph_id < y->graph_id ? -1 : 1;
    if (sx != sy)
        return sx < sy ? -1 : 1;
    if (x->tenant != y->tenant)
        return x->tenant < y->tenant ? -1 : 1;
    return 0;
}

/* The gate of every graph in which the call takes many stripes, then
 * every shared stripe in one sorted order, then every tenant stripe in
 * another: a tenant never waits on another tenant's shared stripe, so the
 * waits between transactions are on shared stripes (one order) or within
 * one tenant on its own stripes (one order, after them). */
void
cypher_merge_lock_all(const CypherMergeLockDesc *descs, int n)
{
    MergeLockKey *keys;
    int         i;
    bool        tenants = false;

    if (n <= 0)
        return;
    keys = palloc(sizeof(MergeLockKey) * n);
    for (i = 0; i < n; i++)
    {
        keys[i] = merge_lock_key(&descs[i]);
        tenants |= keys[i].tenant != 0;
        /* One statement's patterns, so one tenant's or none's. */
        Assert(keys[i].tenant == keys[0].tenant);
    }
    qsort(keys, n, sizeof(MergeLockKey), merge_key_cmp);
    for (i = 0; i < n;)
    {
        int         first = i;
        int         stripes = 0;

        for (; i < n && keys[i].graph_id == keys[first].graph_id; i++)
            if (i == first || keys[i].stripe != keys[i - 1].stripe)
                stripes++;
        if (stripes >= PDB_MERGE_GATE_STRIPES)
            merge_gate(keys[first].graph_id, keys[first].tenant);
    }
    for (i = 0; i < n; i++)
    {
        if (i > 0 && keys[i - 1].graph_id == keys[i].graph_id &&
            keys[i - 1].stripe == keys[i].stripe &&
            (keys[i - 1].tenant != 0) == (keys[i].tenant != 0))
            continue;
        (void) merge_lock_shared_stripe(keys[i]);
    }
    if (!tenants)
    {
        pfree(keys);            /* no tenant stripe to take */
        return;
    }
    qsort(keys, n, sizeof(MergeLockKey), merge_own_cmp);
    for (i = 0; i < n; i++)
    {
        if (keys[i].tenant == 0 ||
            (i > 0 && keys[i - 1].tenant != 0 && merge_own_cmp(&keys[i - 1], &keys[i]) == 0))
            continue;
        (void) merge_lock_own_stripe(keys[i]);
    }
    pfree(keys);
}

/* ============================================================================
 * The creator table
 *
 * Set-associative by the pattern's hash, the database and the graph: each
 * entry holds the last committed (or prepared) creator of one pattern for
 * one tenant (or for the unscoped sessions), its full xid beside the hash.
 * Those writers take turns on one lock -- a tenant's on its own stripe,
 * the unscoped ones on the shared stripe -- and each records itself while
 * it holds the lock, so the entry's creator is that chain's latest and an
 * earlier one committed before it began.  Every chain of a pattern lands
 * in one set.  An entry is replaced by preference when it is empty or dead --
 * its creator older than every running snapshot, so seen by all of them
 * and by every later one.  Displacing a live entry (or a pattern's own
 * live predecessor) folds its xid first into the set's horizon for the
 * entry's database (merge_horizon_of): a set is shared by every database,
 * and a creator in one database is no reason to refuse a MERGE in another.  The
 * table is in shared memory, so a restart clears it; a transaction
 * prepared before the restart is covered by the restart bound
 * (merge_restart_bound, merge_restart_hides_creator).
 * ============================================================================ */

typedef struct MergeCreatorEntry
{
    Oid         dbid;
    int32       graph_id;
    uint64      hash;
    uint64      tenant;         /* merge_tenant_hash; 0 for no tenant */
    uint64      creator;        /* a FullTransactionId; 0 when empty */
} MergeCreatorEntry;

typedef struct MergeCreatorSet
{
    slock_t     mutex;
    /* By database (merge_horizon_of): the highest xid of a creator of that
     * database displaced from this set that some snapshot might not see; 0
     * when none.  Only ever raised. */
    pg_atomic_uint64 horizon[PDB_MERGE_HORIZON_BUCKETS];
    MergeCreatorEntry way[PDB_MERGE_CREATOR_WAYS];
} MergeCreatorSet;

typedef struct MergeCreatorTable
{
    /* An xid above every transaction that began before the server started;
     * 0 until the first use (merge_restart_bound). */
    pg_atomic_uint64 restart_bound;
    MergeCreatorSet sets[PDB_MERGE_CREATOR_SETS];
} MergeCreatorTable;

static MergeCreatorTable *merge_creators = NULL;

static MergeCreatorSet *
merge_set(Oid dbid, int32 graph_id, uint64 hash)
{
    uint64      h = hash_combine64(hash, ((uint64) dbid << 32) | (uint32) graph_id);

    return &merge_creators->sets[h % PDB_MERGE_CREATOR_SETS];
}

/* The horizon of a set that a database's displaced creators are folded
 * into and its MERGEs read.  Databases outnumbering the buckets share
 * them: one then refuses for the other's displaced creators too, which
 * costs a retry and never hides a creator.  The set's index is hashed in,
 * so two databases that share a bucket in one set do not in every set. */
static pg_atomic_uint64 *
merge_horizon_of(MergeCreatorSet *set, Oid dbid)
{
    uint32      idx = (uint32) (set - merge_creators->sets);

    return &set->horizon[murmurhash32(dbid ^ murmurhash32(idx)) %
                         PDB_MERGE_HORIZON_BUCKETS];
}

/* An entry of the pattern, any tenant's. */
static bool
merge_entry_of(const MergeCreatorEntry *e, Oid dbid, int32 graph_id, uint64 hash)
{
    return e->creator != 0 && e->dbid == dbid && e->graph_id == graph_id &&
        e->hash == hash;
}

static bool
merge_entry_is(const MergeCreatorEntry *e, Oid dbid, int32 graph_id, uint64 hash,
               uint64 tenant)
{
    return merge_entry_of(e, dbid, graph_id, hash) && e->tenant == tenant;
}

/* Raise a horizon to xid; atomics only, so callable under a spinlock. */
static void
merge_horizon_fold(pg_atomic_uint64 *hz, uint64 xid)
{
    uint64      cur = pg_atomic_read_u64(hz);

    while (cur < xid && !pg_atomic_compare_exchange_u64(hz, &cur, xid))
        ;
}

/* A 32-bit xid no older than 2^31 transactions, as a full xid. */
static FullTransactionId
merge_full_xid(TransactionId xid)
{
    FullTransactionId next = ReadNextFullTransactionId();
    uint32      epoch = EpochFromFullTransactionId(next);

    if (xid > XidFromFullTransactionId(next) && epoch > 0)
        epoch--;
    return FullTransactionIdFromEpochAndXid(epoch, xid);
}

/*
 * The table starts empty at every server start, but a transaction prepared
 * before the restart keeps its locks and may still commit a creation the
 * table never saw.  Every such transaction has an xid below the next xid
 * at the first use after the start, which is kept as the restart bound;
 * every transaction that began before the start and is not prepared ended
 * with it.  Where prepared transactions cannot exist the bound is below
 * every xid, and nothing is asked of it.
 */
static uint64
merge_restart_bound(void)
{
    uint64      bound = pg_atomic_read_u64(&merge_creators->restart_bound);
    uint64      mine;

    if (bound != 0)
        return bound;
    mine = max_prepared_xacts > 0
        ? U64FromFullTransactionId(ReadNextFullTransactionId())
        : U64FromFullTransactionId(FirstNormalFullTransactionId);
    if (pg_atomic_compare_exchange_u64(&merge_creators->restart_bound, &bound, mine))
        return mine;
    return bound;               /* another backend set it first */
}


/* The creations this transaction made, recorded when it commits.  A
 * creation in a subtransaction that rolls back is dropped with it: the
 * subtransaction's lock is released then, and an entry written without the
 * lock could hide the pattern's next creator. */
typedef struct MergePending
{
    Oid         dbid;
    int32       graph_id;
    uint64      hash;
    uint64      tenant;
    SubTransactionId subid;
} MergePending;

static MergePending *merge_pending = NULL;
static int  merge_pending_n = 0;
static int  merge_pending_cap = 0;
static bool merge_callback_registered = false;

/* The transactions this transaction's snapshot saw in progress below the
 * restart bound and that have not been seen to roll back
 * (merge_restart_hides_creator); found at the first check of a
 * transaction, and forgotten when it ends. */
static TransactionId *merge_restart_watch = NULL;
static int  merge_restart_watch_n = 0;
static bool merge_restart_watched = false;

/* Write one creation into its set; the set's spinlock is held. */
static void
merge_record_one(MergeCreatorSet *set, const MergePending *p, uint64 me,
                 uint64 oldest)
{
    MergeCreatorEntry *slot = NULL;
    int         w;

    /* The pattern's own entry first, then an empty one, then a dead one,
     * then the oldest live one. */
    for (w = 0; w < PDB_MERGE_CREATOR_WAYS && slot == NULL; w++)
        if (merge_entry_is(&set->way[w], p->dbid, p->graph_id, p->hash, p->tenant))
            slot = &set->way[w];
    for (w = 0; w < PDB_MERGE_CREATOR_WAYS && slot == NULL; w++)
        if (set->way[w].creator == 0)
            slot = &set->way[w];
    for (w = 0; w < PDB_MERGE_CREATOR_WAYS && slot == NULL; w++)
        if (set->way[w].creator < oldest)
            slot = &set->way[w];
    if (slot == NULL)
    {
        slot = &set->way[0];
        for (w = 1; w < PDB_MERGE_CREATOR_WAYS; w++)
            if (set->way[w].creator < slot->creator)
                slot = &set->way[w];
    }
    /* Folded before the entry changes: a checker sees the displaced
     * creator in the set or in the horizon, never in neither.  Into the
     * horizon of the displaced entry's database, which is the one whose
     * MERGEs might not see it. */
    if (slot->creator != 0 && slot->creator != me && slot->creator >= oldest)
        merge_horizon_fold(merge_horizon_of(set, slot->dbid), slot->creator);
    slot->dbid = p->dbid;
    slot->graph_id = p->graph_id;
    slot->hash = p->hash;
    slot->tenant = p->tenant;
    slot->creator = me;
}

static void
merge_record_pending(void)
{
    FullTransactionId me;
    uint64      oldest;
    int         i;

    if (merge_pending_n == 0 || merge_creators == NULL)
        return;
    me = GetTopFullTransactionIdIfAny();
    if (!FullTransactionIdIsValid(me))
        return;
    (void) merge_restart_bound();
    /* A creator older than every running snapshot is seen by all of them,
     * and by every later one: displacing it needs no horizon. */
    oldest = U64FromFullTransactionId(
        merge_full_xid(GetOldestNonRemovableTransactionId(NULL)));
    for (i = 0; i < merge_pending_n; i++)
    {
        MergePending *p = &merge_pending[i];
        MergeCreatorSet *set = merge_set(p->dbid, p->graph_id, p->hash);

        SpinLockAcquire(&set->mutex);
        merge_record_one(set, p, U64FromFullTransactionId(me), oldest);
        SpinLockRelease(&set->mutex);
    }
}

static void
merge_xact_callback(XactEvent event, void *arg)
{
    switch (event)
    {
        case XACT_EVENT_PRE_COMMIT:
        case XACT_EVENT_PRE_PREPARE:
            /* Every pending creation's lock is still held (a rolled-back
             * subtransaction's creations were dropped with its lock): a
             * MERGE that checks the set after taking the lock finds this
             * transaction ended, committed or aborted, never in progress. */
            merge_record_pending();
            break;
        case XACT_EVENT_COMMIT:
        case XACT_EVENT_ABORT:
        case XACT_EVENT_PREPARE:
        case XACT_EVENT_PARALLEL_COMMIT:
        case XACT_EVENT_PARALLEL_ABORT:
            /* The array lived in the transaction's memory. */
            merge_pending = NULL;
            merge_pending_n = 0;
            merge_pending_cap = 0;
            merge_restart_watch = NULL;
            merge_restart_watch_n = 0;
            merge_restart_watched = false;
            break;
        default:
            break;
    }
}

static void
merge_subxact_callback(SubXactEvent event, SubTransactionId mySubid,
                       SubTransactionId parentSubid, void *arg)
{
    int         i;

    /* The ending subtransaction's creations are the array's tail.  An
     * entry is appended under the subtransaction current at the time;
     * while this one was current, anything appended was its own or a
     * child's, and a child's entries were passed up to it or dropped
     * when the child ended.  So only the tail is read: a statement that
     * runs a subtransaction for each row it writes would otherwise read
     * every earlier row's entries at each one's end. */
    switch (event)
    {
        case SUBXACT_EVENT_COMMIT_SUB:
            /* Its locks pass to the parent; so do its creations. */
            for (i = merge_pending_n - 1;
                 i >= 0 && merge_pending[i].subid == mySubid; i--)
                merge_pending[i].subid = parentSubid;
            break;
        case SUBXACT_EVENT_ABORT_SUB:
            for (i = merge_pending_n - 1;
                 i >= 0 && merge_pending[i].subid == mySubid; i--)
                ;
            merge_pending_n = i + 1;
            break;
        default:
            return;
    }
#ifdef USE_ASSERT_CHECKING
    for (; i >= 0; i--)
        Assert(merge_pending[i].subid != mySubid);
#endif
}

static void
merge_register_callbacks(void)
{
    if (merge_callback_registered)
        return;
    RegisterXactCallback(merge_xact_callback, NULL);
    RegisterSubXactCallback(merge_subxact_callback, NULL);
    merge_callback_registered = true;
}

static void
merge_note_pending(Oid dbid, int32 graph_id, uint64 hash, uint64 tenant)
{
    merge_register_callbacks();
    if (merge_pending_n == merge_pending_cap)
    {
        int         cap = merge_pending_cap == 0 ? 16 : merge_pending_cap * 2;

        if (merge_pending == NULL)
            merge_pending = MemoryContextAlloc(TopTransactionContext,
                                               sizeof(MergePending) * cap);
        else
            merge_pending = repalloc(merge_pending, sizeof(MergePending) * cap);
        merge_pending_cap = cap;
    }
    merge_pending[merge_pending_n].dbid = dbid;
    merge_pending[merge_pending_n].graph_id = graph_id;
    merge_pending[merge_pending_n].hash = hash;
    merge_pending[merge_pending_n].tenant = tenant;
    merge_pending[merge_pending_n].subid = GetCurrentSubTransactionId();
    merge_pending_n++;
}

/*
 * Might a transaction prepared before the restart have committed a creation
 * the snapshot does not see?  Only if the snapshot saw a transaction below
 * the restart bound in progress and that transaction has committed since.
 * One still in progress has not created this pattern: the caller holds the
 * pattern's lock, which a prepared creator of it would hold until it ends.
 * A transaction below the bound that began after the start recorded itself
 * in the table, so answering yes for it costs a retry and hides nothing;
 * that is the whole of what another database's transactions can cost here.
 * Only the snapshot's list of transactions in progress is read.  A
 * transaction prepared before the start is in it, because a start sets
 * the newest completed xid above every earlier one; an xid at or above
 * the snapshot's upper bound began after the start.
 *
 * The snapshot is the transaction's, the same at every call, so the
 * transactions it saw in progress below the bound are found once and kept
 * for the transaction (merge_restart_watch).  A later call asks again only
 * about those: one that rolled back is dropped, one that committed stays
 * and refuses every later creation, and with none left nothing is asked.
 */
static bool
merge_restart_hides_creator(Snapshot snap, uint64 bound)
{
    int         i;
    int         kept = 0;
    bool        hidden = false;

    if (!merge_restart_watched)
    {
        FullTransactionId next = ReadNextFullTransactionId();
        uint32      j;

        merge_register_callbacks();
        merge_restart_watch = MemoryContextAlloc(TopTransactionContext,
                                                 sizeof(TransactionId) * Max(snap->xcnt, 1));
        merge_restart_watch_n = 0;
        for (j = 0; j < snap->xcnt; j++)
        {
            TransactionId xid = snap->xip[j];
            uint32      epoch = EpochFromFullTransactionId(next);

            /* Widened as merge_full_xid does, against the one reading. */
            if (xid > XidFromFullTransactionId(next) && epoch > 0)
                epoch--;
            if (U64FromFullTransactionId(FullTransactionIdFromEpochAndXid(epoch, xid)) < bound)
                merge_restart_watch[merge_restart_watch_n++] = xid;
        }
        merge_restart_watched = true;
    }
    for (i = 0; i < merge_restart_watch_n; i++)
    {
        TransactionId xid = merge_restart_watch[i];

        if (!TransactionIdIsInProgress(xid))
        {
            if (!TransactionIdDidCommit(xid))
                continue;       /* rolled back: never asked about again */
            hidden = true;
        }
        merge_restart_watch[kept++] = xid;
    }
    merge_restart_watch_n = kept;
    return hidden;
}

static void
merge_refuse(bool by_horizon)
{
    ereport(ERROR,
            (errcode(ERRCODE_T_R_SERIALIZATION_FAILURE),
             errmsg("could not serialize access due to a concurrent MERGE"),
             by_horizon
             ? errdetail("This MERGE cannot rule out that another transaction "
                         "created its pattern after this transaction's snapshot "
                         "was taken.")
             : errdetail("Another transaction created the pattern this MERGE "
                         "would create after this transaction's snapshot was "
                         "taken."),
             errhint("The transaction might succeed if retried.")));
}

/*
 * Under a transaction snapshot, refuse to create a pattern that another
 * transaction created where the snapshot cannot see it.  The pattern's
 * lock is held.
 *
 * Each chain of the pattern -- one tenant's creators, or the unscoped
 * sessions' -- has its last creator in the set, or not.  A chain's last
 * creator:
 *   - ended before the snapshot (below its xmin, or not in progress per
 *     it): what it made is visible, or it aborted -- and every creator of
 *     the chain it displaced ended before it took the chain's lock, so
 *     before the snapshot too.  Nothing to refuse;
 *   - is invisible to the snapshot and committed: refuse.  It cannot be in
 *     progress: it recorded itself at PRE_COMMIT holding a lock this
 *     transaction's conflicts with (its own stripe, or the shared one);
 *   - is invisible and aborted after recording itself: it may have
 *     displaced a creator the snapshot does not see, so the horizon
 *     decides, as for no entry.
 * A tenant's MERGE reads two chains: its own, and the unscoped sessions'
 * (which may create a row tagged for it).  An unscoped MERGE reads every
 * chain, and the horizon whatever it found: a tenant's chain it cannot
 * name may have been displaced without trace.
 * The horizon is the highest displaced xid of the set some snapshot might
 * not see.  The highest xid is not the last to commit, so "the horizon is
 * invisible" could miss a lower one; at or above the snapshot's xmin, some
 * displaced creator may have been running when the snapshot was taken, and
 * the MERGE refuses.  A lost entry costs a retry, never a duplicate.
 * Where the horizon is consulted, so is the restart bound: a transaction
 * prepared before the server started is in no chain and no horizon
 * (merge_restart_hides_creator).
 */
static void
merge_check_unseen(Oid dbid, int32 graph_id, uint64 hash, uint64 tenant)
{
    Snapshot    snap = GetTransactionSnapshot();
    MergeCreatorSet *set;
    MergeCreatorEntry found[PDB_MERGE_CREATOR_WAYS];
    int         nfound = 0;
    bool        own_seen = false;
    bool        unscoped_seen = false;
    bool        need_horizon;
    uint64      xmin_full;
    uint64      horizon;
    uint64      bound;
    int         w;

    if (merge_creators == NULL)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("MERGE under REPEATABLE READ or SERIALIZABLE needs "
                        "plexaridb in shared_preload_libraries")));
    bound = merge_restart_bound();

    set = merge_set(dbid, graph_id, hash);
    SpinLockAcquire(&set->mutex);
    for (w = 0; w < PDB_MERGE_CREATOR_WAYS; w++)
    {
        const MergeCreatorEntry *e = &set->way[w];

        if (!merge_entry_of(e, dbid, graph_id, hash))
            continue;
        /* a tenant reads its own chain and the unscoped one only */
        if (tenant != 0 && e->tenant != tenant && e->tenant != 0)
            continue;
        found[nfound++] = *e;
    }
    horizon = pg_atomic_read_u64(merge_horizon_of(set, dbid));
    SpinLockRelease(&set->mutex);

    xmin_full = U64FromFullTransactionId(merge_full_xid(snap->xmin));
    need_horizon = (tenant == 0);
    for (w = 0; w < nfound; w++)
    {
        uint64      creator = found[w].creator;
        TransactionId xid = XidFromFullTransactionId(FullTransactionIdFromU64(creator));

        if (found[w].tenant == 0)
            unscoped_seen = true;
        if (found[w].tenant == tenant)
            own_seen = true;
        if (creator < xmin_full || !XidInMVCCSnapshot(xid, snap))
            continue;
        if (TransactionIdDidCommit(xid))
            merge_refuse(false);
        need_horizon = true;
    }
    if (!own_seen || !unscoped_seen)
        need_horizon = true;
    if (need_horizon && horizon != 0 && horizon >= xmin_full)
        merge_refuse(true);
    if (need_horizon && xmin_full < bound && merge_restart_hides_creator(snap, bound))
        merge_refuse(true);
}

void
cypher_merge_creating(const CypherMergeLockDesc *d)
{
    uint64      hash = merge_desc_hash(d);
    uint64      tenant = merge_tenant_hash(d->tenant);

    /* The row is stamped with the tenant set now (tenant_guard.c); the
     * lock and the check were the statement's tenant's. */
    if (tenant != merge_tenant_hash(cypher_exec_scope_tenant_now()) ||
        (tenant != 0 && strcmp(d->tenant, cypher_exec_scope_tenant_now()) != 0))
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("plexaridb.tenant_id changed during a MERGE"),
                 errdetail("The MERGE matched and locked for one tenant and "
                           "would create for another.")));
    /* Held already on every path; taken again in this subtransaction, so
     * the creation and its lock end together if it rolls back. */
    (void) cypher_merge_lock(d);
    if (IsolationUsesXactSnapshot())
        merge_check_unseen(MyDatabaseId, d->graph_id, hash, tenant);
    merge_note_pending(MyDatabaseId, d->graph_id, hash, tenant);
}

/* ============================================================================
 * Shared memory
 * ============================================================================ */

static shmem_request_hook_type prev_merge_shmem_request_hook = NULL;
static shmem_startup_hook_type prev_merge_shmem_startup_hook = NULL;

static void
merge_shmem_startup(void)
{
    bool        found;

    if (prev_merge_shmem_startup_hook)
        prev_merge_shmem_startup_hook();

    LWLockAcquire(AddinShmemInitLock, LW_EXCLUSIVE);
    merge_creators = ShmemInitStruct("plexaridb_merge_creators",
                                     sizeof(MergeCreatorTable), &found);
    if (!found)
    {
        int         i;
        int         b;

        pg_atomic_init_u64(&merge_creators->restart_bound, 0);
        for (i = 0; i < PDB_MERGE_CREATOR_SETS; i++)
        {
            SpinLockInit(&merge_creators->sets[i].mutex);
            for (b = 0; b < PDB_MERGE_HORIZON_BUCKETS; b++)
                pg_atomic_init_u64(&merge_creators->sets[i].horizon[b], 0);
            memset(merge_creators->sets[i].way, 0,
                   sizeof(merge_creators->sets[i].way));
        }
    }
    LWLockRelease(AddinShmemInitLock);
}

static void
merge_shmem_request(void)
{
    if (prev_merge_shmem_request_hook)
        prev_merge_shmem_request_hook();
    RequestAddinShmemSpace(sizeof(MergeCreatorTable));
}

void
cypher_merge_lock_register_shmem_hooks(void)
{
    prev_merge_shmem_request_hook = shmem_request_hook;
    shmem_request_hook = merge_shmem_request;
    prev_merge_shmem_startup_hook = shmem_startup_hook;
    shmem_startup_hook = merge_shmem_startup;
}

/* ============================================================================
 * SQL: the same lock for apoc.merge.node and apoc.merge.relationship
 * ============================================================================ */

/* The statement's graph -- its USE, or the session's -- as the engine's
 * own clauses and the APOC procedures resolve it (cypher_exec.c); a name
 * no graph has is refused rather than merged into another graph. */
static int32
merge_statement_graph(void)
{
    int         gid = cypher_statement_graph_id();

    if (gid < 1)
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_OBJECT),
                 errmsg("the statement's graph (USE, or plexaridb.current_graph) does not exist")));
    return (int32) gid;
}

PG_FUNCTION_INFO_V1(pdb_merge_lock_node);
PG_FUNCTION_INFO_V1(pdb_merge_lock_relationship);

/*
 * pdb_merge_lock_node(labels text[], props jsonb, creating boolean)
 * Take the lock a Cypher MERGE of the node pattern takes, in the statement's
 * graph; with creating, also the check and the record a MERGE that creates
 * makes.  Returns the graph's id: the graph to match and create in.
 */
/* The SQL entry points take a lock every MERGE of the pattern waits on:
 * only a role that could write what the MERGE writes -- INSERT and UPDATE
 * on the table, as the caller (current_user) -- may take it, so a role that
 * cannot write cannot hold up writers.  The relation is the extension's
 * own (pdb_relid). */
static void
merge_lock_require_write(const char *relname)
{
    Oid         relid = pdb_relid(relname);

    if (!OidIsValid(relid) ||
        pg_class_aclcheck(relid, GetUserId(), ACL_INSERT) != ACLCHECK_OK ||
        pg_class_aclcheck(relid, GetUserId(), ACL_UPDATE) != ACLCHECK_OK)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("permission denied: the MERGE lock needs INSERT and UPDATE on %s",
                        relname)));
}

Datum
pdb_merge_lock_node(PG_FUNCTION_ARGS)
{
    CypherMergeLockDesc d;
    char      **labels = NULL;
    int         n = 0;

    merge_lock_require_write("pdb_nodes");
    memset(&d, 0, sizeof(d));
    if (!PG_ARGISNULL(0))
    {
        ArrayType  *arr = PG_GETARG_ARRAYTYPE_P(0);
        Datum      *elems;
        bool       *nulls;
        int         i;

        deconstruct_array(arr, TEXTOID, -1, false, TYPALIGN_INT,
                          &elems, &nulls, &n);
        labels = palloc(sizeof(char *) * Max(n, 1));
        for (i = 0; i < n; i++)
            labels[i] = nulls[i] ? pstrdup("") : TextDatumGetCString(elems[i]);
    }
    d.kind = CYPHER_MERGE_LOCK_NODE;
    d.tenant = cypher_exec_scope_tenant_now();
    d.graph_id = merge_statement_graph();
    d.label_count = n;
    d.labels = (const char *const *) labels;
    d.properties = PG_ARGISNULL(1) ? (Datum) 0 : PG_GETARG_DATUM(1);
    (void) cypher_merge_lock(&d);
    if (!PG_ARGISNULL(2) && PG_GETARG_BOOL(2))
        cypher_merge_creating(&d);
    PG_RETURN_INT32(d.graph_id);
}

/*
 * pdb_merge_lock_relationship(start_id bigint, end_id bigint, rel_type text,
 *                             props jsonb, creating boolean)
 * The same for a relationship pattern between two nodes, either way round.
 */
Datum
pdb_merge_lock_relationship(PG_FUNCTION_ARGS)
{
    CypherMergeLockDesc d;

    if (PG_ARGISNULL(0) || PG_ARGISNULL(1) || PG_ARGISNULL(2))
        ereport(ERROR,
                (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                 errmsg("a relationship MERGE lock needs both endpoints and a type")));
    merge_lock_require_write("pdb_edges_topology");
    memset(&d, 0, sizeof(d));
    d.kind = CYPHER_MERGE_LOCK_RELATIONSHIP;
    d.tenant = cypher_exec_scope_tenant_now();
    d.graph_id = merge_statement_graph();
    d.start_id = PG_GETARG_INT64(0);
    d.end_id = PG_GETARG_INT64(1);
    d.rel_type = text_to_cstring(PG_GETARG_TEXT_PP(2));
    d.properties = PG_ARGISNULL(3) ? (Datum) 0 : PG_GETARG_DATUM(3);
    (void) cypher_merge_lock(&d);
    if (!PG_ARGISNULL(4) && PG_GETARG_BOOL(4))
        cypher_merge_creating(&d);
    PG_RETURN_INT32(d.graph_id);
}
