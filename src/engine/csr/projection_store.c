/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * projection_store.c — Persistent disk-backed projection store
 *
 * Projection files are written to $plexaridb.projection_dir (default
 * plexaridb_projections under the data directory), mode 0600, atomically
 * via tmp, fsync and rename(2), and any backend mmaps the result.
 *
 * A projection belongs to the role that built it (see projection_store.h):
 * the registry, the file name and the file header all carry the creator,
 * and every accessor resolves a name to the caller's own projection or to
 * nothing (projection_resolve_owner).
 *
 * A shared-memory registry holds one slot per (db_oid, creator, name).
 * Each slot carries a generation counter, which a rebuild bumps
 * atomically; a backend compares the generation it cached with the
 * slot's on every lookup, so a lookup of an unchanged projection makes no
 * system call.  A drop bumps the counter too, so cache holders see the
 * deletion.
 *
 * The file is the durable copy; the registry only makes lookups cheap and
 * signals invalidation.  After a restart a file with no slot is claimed a
 * slot when it is first read (projection_cache_lookup).
 *
 * File format: see projection_store.h
 */
#include "postgres.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "executor/spi.h"
#include "utils/memutils.h"
#include "utils/builtins.h"
#include "utils/jsonb.h"
#include "utils/timestamp.h"
#include "utils/hsearch.h"
#include "utils/guc.h"
#include "utils/acl.h"
#include "access/xact.h"
#include "storage/proc.h"
#include "storage/procarray.h"
#include "access/htup_details.h"
#include "catalog/pg_authid.h"
#include "catalog/pg_database.h"
#include "catalog/pg_type.h"
#include "utils/inval.h"
#include "utils/syscache.h"
#include "storage/fd.h"
#include "storage/ipc.h"
#include "storage/lwlock.h"
#include "storage/shmem.h"
#include "port/atomics.h"

#include <sys/types.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>
#include <dirent.h>

#include "plexaridb.h"
#include "pdb_file_trailer.h"
#include "projection_store.h"

/*
 * A run's neighbors ascend by index after the build: the fill takes its
 * slots in the edge query's row order under an OpenMP loop, so without
 * this a run's order would depend on the rows and on thread timing, and
 * every consumer that wants order (the triangle counts among them) would
 * sort again.  Each run is sorted in place with its weights; a run
 * already ascending is left as it is.  Parallel over nodes, no palloc in
 * the loop.  False when a run's scratch could not be allocated.
 */
/* The build's node id -> dense index entry (dynahash, key first). */
typedef struct ProjIdIdx
{
    int64   nid;
    int32   idx;
} ProjIdIdx;

typedef struct ProjNbrW
{
    int32   nb;
    float8  w;
} ProjNbrW;

static int
proj_nbrw_cmp(const void *a, const void *b)
{
    int32 x = ((const ProjNbrW *) a)->nb, y = ((const ProjNbrW *) b)->nb;

    return (x > y) - (x < y);
}

static bool
projection_sort_runs(int32 node_count, const int64 *off, int32 *nb, float8 *w)
{
    int     failed = 0;
    int32   i;

#ifdef _OPENMP
    #pragma omp parallel for schedule(dynamic, 1024)
#endif
    for (i = 0; i < node_count; i++)
    {
        int64   s = off[i], e = off[i + 1], n = e - s, j;

        if (n < 2 || __atomic_load_n(&failed, __ATOMIC_RELAXED))
            continue;
        for (j = s + 1; j < e && nb[j - 1] <= nb[j]; j++)
            ;
        if (j == e)
            continue;               /* already ascending */
        if (n <= 32)
        {
            for (j = s + 1; j < e; j++)
            {
                int32   kn = nb[j];
                float8  kw = w[j];
                int64   k = j - 1;

                while (k >= s && nb[k] > kn)
                {
                    nb[k + 1] = nb[k];
                    w[k + 1] = w[k];
                    k--;
                }
                nb[k + 1] = kn;
                w[k + 1] = kw;
            }
        }
        else
        {
            ProjNbrW *tmp = malloc((size_t) n * sizeof(ProjNbrW));

            if (tmp == NULL)
            {
                __atomic_store_n(&failed, 1, __ATOMIC_RELAXED);
                continue;
            }
            for (j = 0; j < n; j++)
            {
                tmp[j].nb = nb[s + j];
                tmp[j].w = w[s + j];
            }
            qsort(tmp, (size_t) n, sizeof(ProjNbrW), proj_nbrw_cmp);
            for (j = 0; j < n; j++)
            {
                nb[s + j] = tmp[j].nb;
                w[s + j] = tmp[j].w;
            }
            free(tmp);
        }
    }
    return failed == 0;
}

/* ============================================================================
 * Shmem registry types & state
 * ============================================================================ */

#define PROJECTION_SLOTS_DEFAULT 32
#define PROJECTION_SLOTS_LIMIT   256
#define PROJECTION_FILE_PREFIX "plexaridb_projection_"

/* PROJ_ALIGN_TO — round offset up to alignment (power of 2).  The file
 * pads between typed sections; without the padding, int64/float8 arrays
 * following int32 blocks land on 4-byte boundaries instead of 8, a
 * misaligned load that UBSan reports. */
#define PROJ_ALIGN_TO(off, align) (((off) + (align) - 1) & ~((size_t)((align) - 1)))

/* Per-(db, name) slot. Lives in shmem; flat-allocated. */
typedef struct ProjectionRegistrySlot
{
    Oid                db_oid;        /* InvalidOid = unused slot */
    Oid                owner;         /* the creator */
    char               name[PROJECTION_NAME_MAX];

    /* Bumped on every (re)bind, rebuild, and drop. Backends cache this
     * at mmap time and compare on every lookup. Lock-free reads via
     * pg_atomic_read_u64(); writes happen under registry_lock. */
    pg_atomic_uint64   generation;

    /* Latest metadata. Set on (re)bind; readers may use without lock —
     * may briefly lag behind a concurrent rebuild but never tears (each
     * field is naturally aligned and the slot is only "alive" once
     * db_oid != InvalidOid). For exact reads, take registry_lock shared. */
    int32              node_count;
    int32              reserved;      /* alignment padding */
    int64              edge_count;
    int64              file_size;
    int64              created_at;

    /* LRU bookkeeping: monotonic counter bumped on bind/lookup. The slot
     * with the smallest non-zero value is the LRU candidate. Stored as
     * atomic so lookups can update without taking the registry lock. */
    pg_atomic_uint64   last_used;
} ProjectionRegistrySlot;

typedef struct ProjectionRegistry
{
    LWLock                  *registry_lock;
    int32                    n_slots;
    int32                    reserved;
    pg_atomic_uint64         lru_clock;   /* monotonic timestamp source */
    ProjectionRegistrySlot   slots[FLEXIBLE_ARRAY_MEMBER];
} ProjectionRegistry;

static ProjectionRegistry *projection_registry = NULL;
static int plexaridb_projection_slots = PROJECTION_SLOTS_DEFAULT;
static char *plexaridb_projection_dir = NULL;  /* GUC: dir for *.bin files */
static int  plexaridb_projection_max_file_mb = 4096;  /* GUC: one file's cap */
static int  plexaridb_projection_slots_per_role = 8;  /* GUC: one role's share */

/* The configured projection directory, or plexaridb_projections under the
 * data directory: the server's own, not a directory every OS user reads.
 * Never NULL. */
static const char *
projection_dir_get(void)
{
    static char default_dir[MAXPGPATH];

    if (plexaridb_projection_dir && plexaridb_projection_dir[0] != '\0')
        return plexaridb_projection_dir;
    if (default_dir[0] == '\0')
    {
        /* room for the longest file name the store makes in it */
        if (strlen(DataDir) + strlen("/plexaridb_projections") >
            MAXPGPATH - PROJECTION_NAME_MAX - 64)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("projection_store: the data directory's path is too long for "
                            "the default projection directory"),
                     errhint("Set plexaridb.projection_dir to a shorter absolute path.")));
        snprintf(default_dir, sizeof(default_dir), "%s/plexaridb_projections", DataDir);
    }
    return default_dir;
}

/* The directory, created on first use mode 0700, and before any file goes
 * in, checked: a real directory (not a link), the server's, mode 0700.  Its
 * path goes to the server log, not to the client. */
static void
projection_dir_ensure(void)
{
    const char *dir = projection_dir_get();
    struct stat st;

    if (mkdir(dir, S_IRWXU) != 0 && errno != EEXIST)
    {
        elog(LOG, "projection_store: cannot create directory \"%s\": %m", dir);
        ereport(ERROR,
                (errcode_for_file_access(),
                 errmsg("projection_store: cannot create the projection directory: %m")));
    }
    if (lstat(dir, &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != geteuid() ||
        (st.st_mode & (S_IRWXG | S_IRWXO)) != 0)
    {
        elog(LOG, "projection_store: \"%s\" is not a directory of the server's, mode 0700", dir);
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("projection_store: the projection directory is not the server's own"),
                 errdetail("It must be a directory, not a link, owned by the server, mode 0700.")));
    }
}

/* plexaridb.projection_dir: empty (the default directory), or absolute. */
static bool
projection_dir_check(char **newval, void **extra, GucSource source)
{
    (void) extra;
    (void) source;
    if (*newval == NULL || (*newval)[0] == '\0')
        return true;
    if (!is_absolute_path(*newval))
    {
        GUC_check_errdetail("plexaridb.projection_dir must be an absolute path.");
        return false;
    }
    /* room for the longest file name the store makes in it */
    if (strlen(*newval) > MAXPGPATH - PROJECTION_NAME_MAX - 64)
    {
        GUC_check_errdetail("plexaridb.projection_dir is longer than %d bytes.",
                            MAXPGPATH - PROJECTION_NAME_MAX - 64);
        return false;
    }
    return true;
}

/* An open projection file the server may map: a regular file (not a link,
 * O_NOFOLLOW), the server's, readable by no one else; its size is the
 * descriptor's (fstat), so a file swapped in after a stat() is never read
 * past its end.  -1, with *st unset, when it is not one. */
static int
projection_open_checked(const char *path, int flags, struct stat *st)
{
    int     fd = open(path, flags | O_NOFOLLOW | O_NONBLOCK);

    if (fd < 0)
        return -1;
    if (fstat(fd, st) != 0 || !S_ISREG(st->st_mode) || st->st_uid != geteuid() ||
        (st->st_mode & (S_IRWXG | S_IRWXO)) != 0)
    {
        elog(LOG, "projection_store: refusing %s: not a regular file of the server's, mode 0600",
             path);
        close(fd);
        return -1;
    }
    return fd;
}

/* May the caller list a projection the role owner created?  Its creator,
 * or a superuser listing every role's for maintenance.  Using one --
 * reading, writing from, dropping -- is its creator's alone
 * (projection_resolve_owner): another role uses it as that role (SET ROLE).
 * A projection with no creator (owner 0) is no one's but a listing
 * superuser's. */
static bool
projection_may_list(Oid owner)
{
    if (superuser())
        return true;
    return OidIsValid(owner) && owner == GetUserId();
}

/* Shmem hook chain pointers */
static shmem_request_hook_type prev_projection_shmem_request_hook = NULL;
static shmem_startup_hook_type prev_projection_shmem_startup_hook = NULL;

/* ============================================================================
 * Shmem registry — internal helpers
 * ============================================================================ */

static Size
projection_registry_shmem_size(void)
{
    int n = plexaridb_projection_slots;
    if (n < 1) n = 1;
    if (n > PROJECTION_SLOTS_LIMIT) n = PROJECTION_SLOTS_LIMIT;
    return offsetof(ProjectionRegistry, slots)
         + (Size) n * sizeof(ProjectionRegistrySlot);
}

static void
projection_store_shmem_startup_hook(void)
{
    bool found;

    if (prev_projection_shmem_startup_hook)
        prev_projection_shmem_startup_hook();

    LWLockAcquire(AddinShmemInitLock, LW_EXCLUSIVE);

    projection_registry = ShmemInitStruct("plexaridb_projection_registry",
                                          projection_registry_shmem_size(),
                                          &found);

    if (!found)
    {
        LWLockPadded *tranche = GetNamedLWLockTranche("plexaridb_projection");
        int n = plexaridb_projection_slots;
        int i;

        if (n < 1) n = 1;
        if (n > PROJECTION_SLOTS_LIMIT) n = PROJECTION_SLOTS_LIMIT;

        projection_registry->registry_lock = &tranche[0].lock;
        projection_registry->n_slots       = n;
        projection_registry->reserved      = 0;
        pg_atomic_init_u64(&projection_registry->lru_clock, 0);

        for (i = 0; i < n; i++)
        {
            ProjectionRegistrySlot *s = &projection_registry->slots[i];
            s->db_oid     = InvalidOid;
            s->owner      = InvalidOid;
            pg_atomic_init_u64(&s->generation, 0);
            pg_atomic_init_u64(&s->last_used, 0);
            s->name[0]    = '\0';
            s->node_count = 0;
            s->edge_count = 0;
            s->file_size  = 0;
            s->created_at = 0;
        }
    }

    LWLockRelease(AddinShmemInitLock);
}

static void
projection_store_shmem_request_hook(void)
{
    if (prev_projection_shmem_request_hook)
        prev_projection_shmem_request_hook();

    RequestAddinShmemSpace(projection_registry_shmem_size());
    /* One tranche slot for the registry_lock. Per-slot data isn't lock
     * protected — readers go through atomic generation comparison. */
    RequestNamedLWLockTranche("plexaridb_projection", 1);
}

void
projection_store_register_shmem_hooks(void)
{
    /* GUC first — drives shmem sizing below. */
    DefineCustomIntVariable(
        "plexaridb.projection_slots",
        "Projection slots in shared memory, one pool for every database and role.",
        "Each persistent projection takes one slot, whichever database holds it. "
        "The count is fixed at server start. Default 32; max 256. "
        "Persistent projection files on disk can outlive their slot; "
        "such orphans are reclaimed lazily via "
        "pdb_projection_reclaim_orphaned_slots() or at next bind.",
        &plexaridb_projection_slots,
        PROJECTION_SLOTS_DEFAULT,
        1, PROJECTION_SLOTS_LIMIT,
        PGC_POSTMASTER,
        0, NULL, NULL, NULL);

    DefineCustomStringVariable(
        "plexaridb.projection_dir",
        "Directory for persistent CSR projection files.",
        "Each projection is materialized as a single .bin file in this "
        "directory (one per (database, creator, projection_name)), mode 0600. "
        "Empty/unset uses plexaridb_projections under the data directory. "
        "An absolute path to a directory the server owns, mode 0700 (checked "
        "before a file goes in). Changes apply to projections built after the "
        "change; existing files at the old path remain there. Set in the "
        "server's configuration: the server writes and removes files there.",
        &plexaridb_projection_dir,
        "",       /* default: empty → plexaridb_projections under the data directory */
        PGC_SIGHUP,
        0, projection_dir_check, NULL, NULL);

    DefineCustomIntVariable(
        "plexaridb.projection_max_file_mb",
        "Largest projection file, in megabytes.",
        "A build whose file would be larger is refused before it allocates "
        "the file. The files share the data directory's volume (and the WAL "
        "with it) unless plexaridb.projection_dir says otherwise.",
        &plexaridb_projection_max_file_mb,
        4096, 1, INT_MAX / 2,
        PGC_SIGHUP,
        GUC_UNIT_MB, NULL, NULL, NULL);

    DefineCustomIntVariable(
        "plexaridb.projection_slots_per_role",
        "Most projection slots one role may hold.",
        "The slots are shared by every database and role "
        "(plexaridb.projection_slots); a role holding its share builds "
        "more only by dropping one of its own. A superuser is not limited.",
        &plexaridb_projection_slots_per_role,
        8, 1, PROJECTION_SLOTS_LIMIT,
        PGC_SIGHUP,
        0, NULL, NULL, NULL);

    prev_projection_shmem_request_hook = shmem_request_hook;
    shmem_request_hook = projection_store_shmem_request_hook;

    prev_projection_shmem_startup_hook = shmem_startup_hook;
    shmem_startup_hook = projection_store_shmem_startup_hook;
}

/*
 * Look up the slot for (MyDatabaseId, owner, name). Returns NULL if not
 * found.  Caller must hold registry_lock (shared or exclusive).
 */
static ProjectionRegistrySlot *
projection_registry_find_locked(Oid owner, const char *name)
{
    int i;
    if (projection_registry == NULL)
        return NULL;
    for (i = 0; i < projection_registry->n_slots; i++)
    {
        ProjectionRegistrySlot *s = &projection_registry->slots[i];
        if (s->db_oid == MyDatabaseId && s->owner == owner && strcmp(s->name, name) == 0)
        {
            /* Touch LRU clock — atomic, so no exclusive lock is needed. */
            pg_atomic_write_u64(&s->last_used,
                pg_atomic_fetch_add_u64(&projection_registry->lru_clock, 1) + 1);
            return s;
        }
    }
    return NULL;
}

/*
 * Find or claim a slot for (MyDatabaseId, owner, name). On claim, the
 * caller is expected to populate metadata and bump generation. Returns
 * NULL if the pool is full and owner has no slot of its own to give up.
 *
 * Must be called under registry_lock LW_EXCLUSIVE.
 */
/* The error a refused claim raises. */
static void
projection_claim_error(const char *name, int why)
{
    if (why == 1)
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("projection \"%s\": this role holds its share of the "
                        "projection slots (plexaridb.projection_slots_per_role = %d)",
                        name, plexaridb_projection_slots_per_role),
                 errhint("Drop one of this role's projections.")));
    ereport(ERROR,
            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
             errmsg("projection registry full: no slot to hold projection \"%s\"", name),
             errhint("Drop one of your projections, or raise "
                     "plexaridb.projection_slots and restart.")));
}

/* Why the last claim found no slot. */
typedef enum ProjectionClaimRefusal
{
    PROJECTION_CLAIM_FULL,      /* every slot taken, none of the role's to give up */
    PROJECTION_CLAIM_QUOTA      /* the role holds its share already */
} ProjectionClaimRefusal;

static ProjectionClaimRefusal projection_claim_refusal = PROJECTION_CLAIM_FULL;

static ProjectionRegistrySlot *
projection_registry_find_or_claim_locked(Oid owner, const char *name, int quota,
                                         bool may_evict)
{
    ProjectionRegistrySlot *existing;
    int i, free_slot = -1;

    if (projection_registry == NULL)
        return NULL;

    existing = projection_registry_find_locked(owner, name);
    if (existing != NULL)
        return existing;

    /* A role's share of the shared pool: its slots in every database.  One
     * role filling the pool would block every other role's builds. */
    if (quota > 0)
    {
        int held = 0;

        for (i = 0; i < projection_registry->n_slots; i++)
            if (projection_registry->slots[i].db_oid != InvalidOid &&
                projection_registry->slots[i].owner == owner)
                held++;
        if (held >= quota)
        {
            projection_claim_refusal = PROJECTION_CLAIM_QUOTA;
            return NULL;
        }
    }

    for (i = 0; i < projection_registry->n_slots; i++)
    {
        ProjectionRegistrySlot *s = &projection_registry->slots[i];
        if (s->db_oid == InvalidOid)
        {
            free_slot = i;
            break;
        }
    }

    if (free_slot < 0 && !may_evict)
    {
        /* a reader adopting a file never removes another of the creator's */
        projection_claim_refusal = PROJECTION_CLAIM_FULL;
        return NULL;
    }
    if (free_slot < 0)
    {
        /* LRU eviction: the least-recently-used slot of THIS database and
         * of the same creator -- never another database's (this backend
         * does not own its filesystem state) and never another role's (a
         * role may not remove what another built).  If one is found, unlink
         * its file, bump its generation so any cached mmap holders re-bind,
         * and reuse the slot. */
        int32  victim       = -1;
        uint64 victim_lu    = UINT64_MAX;

        for (i = 0; i < projection_registry->n_slots; i++)
        {
            ProjectionRegistrySlot *s = &projection_registry->slots[i];
            uint64 lu;
            if (s->db_oid != MyDatabaseId || s->owner != owner)
                continue;
            lu = pg_atomic_read_u64(&s->last_used);
            if (lu < victim_lu)
            {
                victim_lu = lu;
                victim    = i;
            }
        }

        if (victim >= 0)
        {
            ProjectionRegistrySlot *v = &projection_registry->slots[victim];
            char path[MAXPGPATH];
            snprintf(path, sizeof(path),
                     "%s/%s%u_%u_%s.bin",
                     projection_dir_get(), PROJECTION_FILE_PREFIX,
                     v->db_oid, v->owner, v->name);
            (void) unlink(path);  /* best-effort; orphan reclaim catches stragglers */
            pg_atomic_fetch_add_u64(&v->generation, 1);
            elog(LOG, "plexaridb: LRU-evicted projection '%s' to make room for '%s' "
                      "(last_used=%lu)",
                      v->name, name, (unsigned long) victim_lu);
            free_slot = victim;
        }
        else
        {
            projection_claim_refusal = PROJECTION_CLAIM_FULL;
            return NULL;
        }
    }

    {
        ProjectionRegistrySlot *s = &projection_registry->slots[free_slot];
        s->db_oid = MyDatabaseId;
        s->owner  = owner;
        strlcpy(s->name, name, sizeof(s->name));
        s->node_count = 0;
        s->edge_count = 0;
        s->file_size  = 0;
        s->created_at = 0;
        pg_atomic_write_u64(&s->last_used,
            pg_atomic_fetch_add_u64(&projection_registry->lru_clock, 1) + 1);
        return s;
    }
}

/*
 * Before a build does its work (the scan, the allocation of up to
 * plexaridb.projection_max_file_mb): would the claim it makes at the end be
 * refused?  A peek under the shared lock; the claim itself, under the
 * exclusive lock, still decides.
 */
static int32 projection_reclaim_dead_slots(void);

static void
projection_claim_precheck(Oid owner, const char *name, int quota)
{
    int     i, held;
    bool    own, free_slot, evictable;
    bool    retried = false;

    if (projection_registry == NULL)
        return;
again:
    held = 0;
    own = free_slot = evictable = false;
    LWLockAcquire(projection_registry->registry_lock, LW_SHARED);
    for (i = 0; i < projection_registry->n_slots; i++)
    {
        ProjectionRegistrySlot *s = &projection_registry->slots[i];

        if (s->db_oid == InvalidOid)
        {
            free_slot = true;
            continue;
        }
        if (s->owner != owner)
            continue;
        held++;
        if (s->db_oid == MyDatabaseId)
        {
            evictable = true;
            if (strcmp(s->name, name) == 0)
                own = true;
        }
    }
    LWLockRelease(projection_registry->registry_lock);
    if (own)
        return;
    if ((quota > 0 && held >= quota) || (!free_slot && !evictable))
    {
        /* Before refusing: slots of a database or role that is gone count
         * against nobody.  Freed, the peek is made again, once. */
        if (!retried && projection_reclaim_dead_slots() > 0)
        {
            retried = true;
            goto again;
        }
        if (quota > 0 && held >= quota)
            projection_claim_error(name, 1);
        projection_claim_error(name, 0);
    }
}

int32
projection_store_reclaim_orphaned_slots(void)
{
    int32 n = 0;
    int i;

    if (projection_registry == NULL)
        return 0;

    /* temporary files a killed build left: this database's, of a process
     * that no longer runs (the files live on the data volume) */
    {
        DIR        *d = opendir(projection_dir_get());
        struct dirent *de;
        char        prefix[64];

        snprintf(prefix, sizeof(prefix), "%s%u_", PROJECTION_FILE_PREFIX, MyDatabaseId);
        if (d != NULL)
        {
            while ((de = readdir(d)) != NULL)
            {
                const char *tmp = strstr(de->d_name, ".bin.tmp.");
                char        path[MAXPGPATH];
                long        pid;
                char       *end;

                if (strncmp(de->d_name, prefix, strlen(prefix)) != 0 || tmp == NULL)
                    continue;
                pid = strtol(tmp + strlen(".bin.tmp."), &end, 10);
                if (*end != '\0' || pid <= 0 || pid == MyProcPid ||
                    BackendPidGetProc((int) pid) != NULL)
                    continue;
                if (snprintf(path, sizeof(path), "%s/%s", projection_dir_get(),
                             de->d_name) < (int) sizeof(path) && unlink(path) == 0)
                    elog(LOG, "projection_store: removed %s, left by a build that did not finish",
                         path);
            }
            closedir(d);
        }
    }

    LWLockAcquire(projection_registry->registry_lock, LW_EXCLUSIVE);
    for (i = 0; i < projection_registry->n_slots; i++)
    {
        ProjectionRegistrySlot *s = &projection_registry->slots[i];
        if (s->db_oid == InvalidOid)
            continue;
        /* Only reclaim this backend's own DB slots, to avoid filesystem
         * races on other DBs. The caller's DB defines the eligible set. */
        if (s->db_oid != MyDatabaseId)
            continue;
        {
            char path[MAXPGPATH];
            struct stat st;
            snprintf(path, sizeof(path),
                     "%s/%s%u_%u_%s.bin",
                     projection_dir_get(), PROJECTION_FILE_PREFIX,
                     s->db_oid, s->owner, s->name);
            if (stat(path, &st) != 0)
            {
                /* File gone — bump generation so any cache holders
                 * invalidate, then mark slot free. */
                pg_atomic_fetch_add_u64(&s->generation, 1);
                s->db_oid     = InvalidOid;
                s->owner      = InvalidOid;
                s->name[0]    = '\0';
                s->node_count = 0;
                s->edge_count = 0;
                s->file_size  = 0;
                s->created_at = 0;
                n++;
            }
        }
    }
    LWLockRelease(projection_registry->registry_lock);
    return n;
}

/* ============================================================================
 * Slots and files of a dropped database or role
 *
 * A file is named by the database's and the creator's OIDs, and a slot
 * holds them; both outlive the database or role unless something removes
 * them, and an OID is given out again once its database or role is gone.
 * Four things remove them:
 *   - the COMMIT of the DROP DATABASE or DROP ROLE (projection_store_note_drop,
 *     from the object-access hook): every slot and file naming the OID;
 *   - the creation of a database or role (projection_store_purge_new_oid):
 *     anything already naming its new OID is a dropped one's leftover, which
 *     a crash between a drop's COMMIT and its release leaves behind;
 *   - a claim that finds the pool full: before it refuses, it frees the
 *     slots of databases and roles no longer in the catalog;
 *   - the janitor launcher's backstop (projection_store_reclaim_dead), which
 *     frees those slots too, and removes a file only when its database or
 *     creator was missing at two of its passes in a row.
 * The header's lifetime identity (projection_header_valid) refuses a file
 * any of them missed.
 * ============================================================================ */

/* The raw xmin of a database's (DATABASEOID) or role's (AUTHOID) catalog
 * row, or 0 when there is none.  Freezing a row keeps its raw xmin, so the
 * value lasts as long as the row; a new row for the same OID has another. */
static uint32
projection_row_xmin(int cacheid, Oid oid)
{
    HeapTuple   tup;
    uint32      xmin = 0;

    if (!OidIsValid(oid))
        return 0;
    tup = SearchSysCache1(cacheid, ObjectIdGetDatum(oid));
    if (HeapTupleIsValid(tup))
    {
        xmin = (uint32) HeapTupleHeaderGetRawXmin(tup->t_data);
        ReleaseSysCache(tup);
    }
    return xmin;
}

/* The projection directory, without raising: false when there is none to
 * name.  Used where an error must not be raised (a COMMIT callback). */
static bool
projection_dir_peek(char *out, size_t len)
{
    if (plexaridb_projection_dir && plexaridb_projection_dir[0] != '\0')
        return strlcpy(out, plexaridb_projection_dir, len) < len;
    if (DataDir == NULL)
        return false;
    return snprintf(out, len, "%s/plexaridb_projections", DataDir) < (int) len;
}

/* The database and creator OIDs a file name in the projection directory
 * names, for a live file or a build's temporary one:
 * <prefix><dbid>_<creator>_<name>.bin[.tmp.<pid>].  False for any other
 * name.  Never raises. */
static bool
projection_file_oids(const char *fname, Oid *db, Oid *owner)
{
    size_t      plen = strlen(PROJECTION_FILE_PREFIX);
    const char *p;
    char       *end;
    unsigned long d, o;

    if (strncmp(fname, PROJECTION_FILE_PREFIX, plen) != 0)
        return false;
    p = fname + plen;
    if (*p < '0' || *p > '9')
        return false;
    errno = 0;
    d = strtoul(p, &end, 10);
    if (errno != 0 || *end != '_' || d > PG_UINT32_MAX)
        return false;
    p = end + 1;
    if (*p < '0' || *p > '9')
        return false;
    o = strtoul(p, &end, 10);
    if (errno != 0 || *end != '_' || o > PG_UINT32_MAX)
        return false;
    *db = (Oid) d;
    *owner = (Oid) o;
    return true;
}

/* Clear a slot: the generation first, so a backend holding it sees it
 * change before any field does.  Under the exclusive registry lock. */
static void
projection_slot_clear_locked(ProjectionRegistrySlot *s)
{
    pg_atomic_fetch_add_u64(&s->generation, 1);
    s->db_oid     = InvalidOid;
    s->owner      = InvalidOid;
    s->name[0]    = '\0';
    s->node_count = 0;
    s->edge_count = 0;
    s->file_size  = 0;
    s->created_at = 0;
    pg_atomic_write_u64(&s->last_used, 0);
}

/*
 * Remove every slot and file of a database (DatabaseRelationId) or a
 * creator (AuthIdRelationId, in every database), temporary files included.
 * Returns the slots freed plus the files removed.  Raises no error: it runs
 * in a COMMIT callback and in the hook of a CREATE.
 */
static int
projection_release_oid(Oid classId, Oid oid)
{
    int         removed = 0;
    char        dir[MAXPGPATH];
    DIR        *d;
    struct dirent *de;

    if (!OidIsValid(oid))
        return 0;
    if (projection_registry != NULL)
    {
        int         i;

        LWLockAcquire(projection_registry->registry_lock, LW_EXCLUSIVE);
        for (i = 0; i < projection_registry->n_slots; i++)
        {
            ProjectionRegistrySlot *s = &projection_registry->slots[i];

            if (s->db_oid == InvalidOid)
                continue;
            if (classId == DatabaseRelationId ? s->db_oid == oid : s->owner == oid)
            {
                projection_slot_clear_locked(s);
                removed++;
            }
        }
        LWLockRelease(projection_registry->registry_lock);
    }
    if (!projection_dir_peek(dir, sizeof(dir)) || (d = opendir(dir)) == NULL)
        return removed;
    while ((de = readdir(d)) != NULL)
    {
        Oid         fdb, fowner;
        char        path[MAXPGPATH];

        if (!projection_file_oids(de->d_name, &fdb, &fowner))
            continue;
        if (classId == DatabaseRelationId ? fdb != oid : fowner != oid)
            continue;
        if (snprintf(path, sizeof(path), "%s/%s", dir, de->d_name) < (int) sizeof(path) &&
            unlink(path) == 0)
            removed++;
    }
    closedir(d);
    return removed;
}

/* The databases and roles the current transaction drops, each with the
 * subtransaction level that dropped it (TopMemoryContext). */
typedef struct ProjectionDrop
{
    Oid         classId;
    Oid         oid;
    int         level;
} ProjectionDrop;

static ProjectionDrop *projection_drops = NULL;
static int  projection_drops_n = 0;
static int  projection_drops_cap = 0;
static bool projection_drop_callbacks = false;

static void
projection_drop_xact(XactEvent event, void *arg)
{
    int         i;

    (void) arg;
    switch (event)
    {
        case XACT_EVENT_COMMIT:
        case XACT_EVENT_PARALLEL_COMMIT:
            for (i = 0; i < projection_drops_n; i++)
            {
                int         n = projection_release_oid(projection_drops[i].classId,
                                                       projection_drops[i].oid);

                if (n > 0)
                    elog(LOG, "projection_store: the drop of %s %u removed %d projection slot(s) and file(s)",
                         projection_drops[i].classId == DatabaseRelationId ? "database" : "role",
                         projection_drops[i].oid, n);
            }
            projection_drops_n = 0;
            break;
        case XACT_EVENT_ABORT:
        case XACT_EVENT_PARALLEL_ABORT:
        case XACT_EVENT_PREPARE:
            /* A prepared DROP ROLE commits in whichever backend finishes
             * it; its slots and files are the launcher's backstop's. */
            projection_drops_n = 0;
            break;
        default:
            break;
    }
}

static void
projection_drop_subxact(SubXactEvent event, SubTransactionId mySubid,
                        SubTransactionId parentSubid, void *arg)
{
    int         level = GetCurrentTransactionNestLevel();
    int         i, kept = 0;

    (void) mySubid;
    (void) parentSubid;
    (void) arg;
    if (event == SUBXACT_EVENT_COMMIT_SUB)
    {
        /* its drops are its parent's now */
        for (i = 0; i < projection_drops_n; i++)
            if (projection_drops[i].level == level)
                projection_drops[i].level = level - 1;
    }
    else if (event == SUBXACT_EVENT_ABORT_SUB)
    {
        /* a drop made at this level or inside it is rolled back */
        for (i = 0; i < projection_drops_n; i++)
            if (projection_drops[i].level < level)
                projection_drops[kept++] = projection_drops[i];
        projection_drops_n = kept;
    }
}

void
projection_store_note_drop(Oid classId, Oid objectId)
{
    if (classId != DatabaseRelationId && classId != AuthIdRelationId)
        return;
    if (!projection_drop_callbacks)
    {
        RegisterXactCallback(projection_drop_xact, NULL);
        RegisterSubXactCallback(projection_drop_subxact, NULL);
        projection_drop_callbacks = true;
    }
    if (projection_drops_n == projection_drops_cap)
    {
        int         cap = projection_drops_cap > 0 ? projection_drops_cap * 2 : 8;

        projection_drops = projection_drops == NULL
            ? MemoryContextAllocExtended(TopMemoryContext, cap * sizeof(ProjectionDrop),
                                         MCXT_ALLOC_HUGE)
            : repalloc_huge(projection_drops, cap * sizeof(ProjectionDrop));
        projection_drops_cap = cap;
    }
    projection_drops[projection_drops_n].classId = classId;
    projection_drops[projection_drops_n].oid = objectId;
    projection_drops[projection_drops_n].level = GetCurrentTransactionNestLevel();
    projection_drops_n++;
}

void
projection_store_purge_new_oid(Oid classId, Oid objectId)
{
    int         n;

    if (classId != DatabaseRelationId && classId != AuthIdRelationId)
        return;
    n = projection_release_oid(classId, objectId);
    if (n > 0)
        elog(LOG, "projection_store: a new %s got OID %u; removed %d projection slot(s) and file(s) a dropped one left",
             classId == DatabaseRelationId ? "database" : "role", objectId, n);
}

/* Whether a database, and the creator when it is a role, are in the
 * catalog.  The caller has accepted the invalidations first.  A database
 * or role whose CREATE has not committed is not there yet: a projection
 * built under it inside that open transaction may lose its slot to a
 * reclaim (and its file, if the transaction stays open across two of the
 * launcher's passes), and is built again. */
static bool
projection_owner_lives(Oid db, Oid owner)
{
    if (!SearchSysCacheExists1(DATABASEOID, ObjectIdGetDatum(db)))
        return false;
    return !OidIsValid(owner) || SearchSysCacheExists1(AUTHOID, ObjectIdGetDatum(owner));
}

/*
 * Free the slots whose database or creator is no longer in the catalog.
 * The slots are read first, the catalog after, and a slot is freed only if
 * it still holds what was read (database, creator and generation): a slot
 * given back and claimed again meanwhile -- by a new database that got the
 * OID, say -- has another generation and is left alone.  Inside a
 * transaction; the catalog read is never made under the registry lock.
 */
static int32
projection_reclaim_dead_slots(void)
{
    typedef struct
    {
        int         idx;
        Oid         db;
        Oid         owner;
        uint64      gen;
    } SlotSeen;
    SlotSeen   *seen;
    int         n = 0, i;
    int32       freed = 0;

    if (projection_registry == NULL)
        return 0;
    seen = palloc_extended(sizeof(SlotSeen) * projection_registry->n_slots, MCXT_ALLOC_HUGE);
    LWLockAcquire(projection_registry->registry_lock, LW_SHARED);
    for (i = 0; i < projection_registry->n_slots; i++)
    {
        ProjectionRegistrySlot *s = &projection_registry->slots[i];

        if (s->db_oid == InvalidOid)
            continue;
        seen[n].idx = i;
        seen[n].db = s->db_oid;
        seen[n].owner = s->owner;
        seen[n].gen = pg_atomic_read_u64(&s->generation);
        n++;
    }
    LWLockRelease(projection_registry->registry_lock);

    AcceptInvalidationMessages();
    for (i = 0; i < n; i++)
        if (projection_owner_lives(seen[i].db, seen[i].owner))
            seen[i].idx = -1;

    LWLockAcquire(projection_registry->registry_lock, LW_EXCLUSIVE);
    for (i = 0; i < n; i++)
    {
        ProjectionRegistrySlot *s;

        if (seen[i].idx < 0)
            continue;
        s = &projection_registry->slots[seen[i].idx];
        if (s->db_oid != seen[i].db || s->owner != seen[i].owner ||
            pg_atomic_read_u64(&s->generation) != seen[i].gen)
            continue;
        projection_slot_clear_locked(s);
        freed++;
    }
    LWLockRelease(projection_registry->registry_lock);
    pfree(seen);
    return freed;
}

/* The (database, creator) pairs the backstop found missing at its last
 * pass: a file is removed only when its pair is missing at two passes in a
 * row.  The launcher's own memory (TopMemoryContext). */
typedef struct ProjectionDeadPair
{
    Oid         db;
    Oid         owner;
} ProjectionDeadPair;

static ProjectionDeadPair *projection_dead_prev = NULL;
static int  projection_dead_prev_n = 0;

void
projection_store_reclaim_forget(void)
{
    if (projection_dead_prev != NULL)
        pfree(projection_dead_prev);
    projection_dead_prev = NULL;
    projection_dead_prev_n = 0;
}

int32
projection_store_reclaim_dead(void)
{
    int32       freed = projection_reclaim_dead_slots();
    char        dir[MAXPGPATH];
    DIR        *d;
    struct dirent *de;
    ProjectionDeadPair *now = NULL;
    int         now_n = 0, now_cap = 0;
    int         removed = 0;

    if (!projection_dir_peek(dir, sizeof(dir)) || (d = opendir(dir)) == NULL)
        return freed;
    /* the directory first, the catalog after it (as for the slots) */
    {
        typedef struct
        {
            char        name[NAMEDATALEN + PROJECTION_NAME_MAX + 64];
            Oid         db;
            Oid         owner;
        } FileSeen;
        FileSeen   *files = NULL;
        int         nf = 0, cap = 0, i, j;

        while ((de = readdir(d)) != NULL)
        {
            Oid         fdb, fowner;

            if (!projection_file_oids(de->d_name, &fdb, &fowner) ||
                strlen(de->d_name) >= sizeof(files[0].name))
                continue;
            if (nf == cap)
            {
                cap = cap > 0 ? cap * 2 : 32;
                files = files == NULL ? palloc_extended(cap * sizeof(FileSeen), MCXT_ALLOC_HUGE)
                                      : repalloc_huge(files, cap * sizeof(FileSeen));
            }
            strlcpy(files[nf].name, de->d_name, sizeof(files[nf].name));
            files[nf].db = fdb;
            files[nf].owner = fowner;
            nf++;
        }
        closedir(d);

        AcceptInvalidationMessages();
        for (i = 0; i < nf; i++)
        {
            bool        before = false;
            char        path[MAXPGPATH];

            if (projection_owner_lives(files[i].db, files[i].owner))
                continue;
            for (j = 0; j < projection_dead_prev_n; j++)
                if (projection_dead_prev[j].db == files[i].db &&
                    projection_dead_prev[j].owner == files[i].owner)
                    before = true;
            if (before)
            {
                /* Asked again just before the unlink: a database or role
                 * that got the OID since the catalog was read above may
                 * have built a file of the same name. */
                AcceptInvalidationMessages();
                if (!projection_owner_lives(files[i].db, files[i].owner) &&
                    snprintf(path, sizeof(path), "%s/%s", dir, files[i].name) < (int) sizeof(path) &&
                    unlink(path) == 0)
                    removed++;
                continue;
            }
            if (now_n == now_cap)
            {
                now_cap = now_cap > 0 ? now_cap * 2 : 16;
                now = now == NULL
                    ? MemoryContextAllocExtended(TopMemoryContext,
                                                 now_cap * sizeof(ProjectionDeadPair),
                                                 MCXT_ALLOC_HUGE)
                    : repalloc_huge(now, now_cap * sizeof(ProjectionDeadPair));
            }
            now[now_n].db = files[i].db;
            now[now_n].owner = files[i].owner;
            now_n++;
        }
        if (files != NULL)
            pfree(files);
    }
    if (projection_dead_prev != NULL)
        pfree(projection_dead_prev);
    projection_dead_prev = now;
    projection_dead_prev_n = now_n;
    if (removed > 0)
        elog(LOG, "projection_store: removed %d projection file(s) of databases or roles that no longer exist",
             removed);
    return freed;
}

/* ============================================================================
 * Path helpers
 * ============================================================================ */

/* Validate that a projection name is safe to interpolate into a
 * filesystem path.  The path helpers below build
 *   <projection_dir>/<prefix><dbid>_<creator>_<name>.bin
 * and call this first, so no caller reaches a path from a name that holds
 * '/' or '..': only alphanumeric, underscore and dash. */
static void
validate_projection_name(const char *name)
{
    if (name[0] == '\0')
        elog(ERROR, "projection name cannot be empty");
    if (strlen(name) >= PROJECTION_NAME_MAX)
        elog(ERROR, "projection name too long (max %d chars)",
             PROJECTION_NAME_MAX - 1);
    for (const char *p = name; *p; p++) {
        unsigned char c = (unsigned char) *p;
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '_' || c == '-'))
            elog(ERROR,
                 "projection name must contain only alphanumeric, "
                 "underscore, or dash characters (got 0x%02x at offset %d)",
                 (unsigned) c, (int) (p - name));
    }
}

static void
projection_live_path(Oid owner, const char *name, char *out, size_t outlen)
{
    validate_projection_name(name);
    snprintf(out, outlen, "%s/%s%u_%u_%s.bin",
             projection_dir_get(), PROJECTION_FILE_PREFIX,
             MyDatabaseId, owner, name);
}

static void
projection_tmp_path(Oid owner, const char *name, char *out, size_t outlen)
{
    validate_projection_name(name);
    snprintf(out, outlen, "%s/%s%u_%u_%s.bin.tmp.%d",
             projection_dir_get(), PROJECTION_FILE_PREFIX,
             MyDatabaseId, owner, name, MyProcPid);
}

/* A file name of this database's: its creator and name, or false.
 * <prefix><dbid>_<creator>_<name>.bin, no temporary file. */
static bool
projection_parse_file(const char *fname, Oid *owner, char *name)
{
    char        prefix[64];
    size_t      plen, flen;
    const char *p;
    char       *end;
    unsigned long o;
    size_t      nlen;

    snprintf(prefix, sizeof(prefix), "%s%u_", PROJECTION_FILE_PREFIX, MyDatabaseId);
    plen = strlen(prefix);
    flen = strlen(fname);
    if (strncmp(fname, prefix, plen) != 0 || flen < plen + 4 ||
        strcmp(fname + flen - 4, ".bin") != 0 || strstr(fname + plen, ".bin.tmp.") != NULL)
        return false;
    p = fname + plen;
    errno = 0;
    o = strtoul(p, &end, 10);
    if (errno != 0 || end == p || *end != '_' || o > PG_UINT32_MAX)
        return false;
    nlen = (size_t) (fname + flen - 4 - (end + 1));
    if (nlen == 0 || nlen >= PROJECTION_NAME_MAX)
        return false;
    memcpy(name, end + 1, nlen);
    name[nlen] = '\0';
    *owner = (Oid) o;
    return true;
}


/*
 * The creator of the projection the caller means by name: the caller
 * itself, when it built one by that name (in the registry, or a file that
 * outlived its slot).  No other role's projection is ever meant: a name
 * another role chose cannot stand in for the caller's (an operator's job
 * reading "nightly" would otherwise read whatever graph a role that named
 * its projection so had projected).  False when the caller has none --
 * which every caller answers exactly as it answers a missing name.
 */
static bool projection_file_header_ok(const char *path, Oid owner);

static bool
projection_resolve_owner(const char *name, Oid *owner)
{
    Oid         me = GetUserId();
    char        path[MAXPGPATH];
    struct stat st;
    bool        found = false;

    validate_projection_name(name);
    if (projection_registry != NULL)
    {
        LWLockAcquire(projection_registry->registry_lock, LW_SHARED);
        found = projection_registry_find_locked(me, name) != NULL;
        LWLockRelease(projection_registry->registry_lock);
    }
    if (!found)
    {
        /* a file alone is the caller's only when its header says it was
         * built in this database's and this role's lifetimes */
        projection_live_path(me, name, path, sizeof(path));
        found = stat(path, &st) == 0 && projection_file_header_ok(path, me);
    }
    if (found)
        *owner = me;
    return found;
}

/* ============================================================================
 * Per-backend mmap cache
 * ============================================================================ */

/* A backend's mapping is keyed by the role it resolved for and the name:
 * another role in the same backend (SET ROLE) resolves afresh. */
typedef struct ProjectionCacheKey
{
    Oid         user;
    char        name[PROJECTION_NAME_MAX];
} ProjectionCacheKey;

typedef struct ProjectionCacheEntry
{
    ProjectionCacheKey key;                   /* hash key */
    Oid         owner;                        /* the creator it resolved to */
    void       *base;                         /* mmap base */
    size_t      size;                         /* mmap length */
    ino_t       inode;                        /* file inode at map time */
    dev_t       dev;                          /* file device at map time */
    time_t      mtime;                        /* file mtime at map time */
    bool        handed_out;                   /* get_csr handed out pointers into
                                               * this mapping in this transaction */
    int32       node_count;                   /* from header (cached) */
    int64       edge_count;                   /* from header (cached) */
    uint32      flags;                        /* from header (cached) */
    int64      *node_ids;                     /* node_count entries */

    /* forward and reverse CSR, optional weights (projection_store.h) */
    int64      *fwd_offsets;                  /* node_count + 1 */
    int32      *fwd_neighbors;                /* edge_count, DENSE indices */
    float8     *fwd_weights;                  /* edge_count or NULL */
    int64      *rev_offsets;                  /* node_count + 1 */
    int32      *rev_neighbors;                /* edge_count, DENSE indices */
    float8     *rev_weights;                  /* edge_count or NULL */

    /* shmem registry binding. The slot pointer itself is
     * stable for the lifetime of the postmaster (slots never move), but
     * the slot's identity may change if reclaimed. cached_generation is
     * snapshotted at bind; every lookup re-reads the slot's generation
     * atomically and compares. Mismatch = invalidate. */
    ProjectionRegistrySlot *slot;
    uint64                  cached_generation;
} ProjectionCacheEntry;

static HTAB *projection_cache = NULL;

static void projection_retired_release(XactEvent event, void *arg);

static void
projection_cache_init(void)
{
    HASHCTL ctl;
    if (projection_cache != NULL)
        return;
    memset(&ctl, 0, sizeof(ctl));
    ctl.keysize   = sizeof(ProjectionCacheKey);
    ctl.entrysize = sizeof(ProjectionCacheEntry);
    ctl.hcxt      = TopMemoryContext;
    projection_cache = hash_create("projection_store_cache", 32, &ctl,
                                   HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    RegisterXactCallback(projection_retired_release, NULL);
}

static void projection_cache_unmap(ProjectionCacheEntry *e);

static void
projection_cache_key(ProjectionCacheKey *key, const char *name)
{
    memset(key, 0, sizeof(*key));
    key->user = GetUserId();
    strlcpy(key->name, name, sizeof(key->name));
}

/* An entry back to empty, its key kept. */
static void
projection_cache_clear(ProjectionCacheEntry *e)
{
    ProjectionCacheKey key = e->key;

    memset(e, 0, sizeof(*e));
    e->key = key;
}

/* Drop the caller's mapping of a name, if it has one. */
static void
projection_cache_forget(const char *name)
{
    ProjectionCacheKey key;
    ProjectionCacheEntry *e;
    bool        found;

    if (projection_cache == NULL)
        return;
    projection_cache_key(&key, name);
    e = (ProjectionCacheEntry *) hash_search(projection_cache, &key, HASH_FIND, &found);
    if (found)
    {
        projection_cache_unmap(e);
        hash_search(projection_cache, &key, HASH_REMOVE, &found);
    }
}

/*
 * A mapping is never unmapped while the transaction that may hold pointers
 * into it runs: get_csr hands out pointers into the mapping, and a later
 * lookup of the name in the same transaction that remaps it must not pull
 * the memory from under them.  Such a mapping is retired and unmapped at
 * the transaction's end; every other accessor copies, so a mapping get_csr
 * did not hand out is unmapped at once.  A transaction retires at most
 * PROJECTION_RETIRED_MAX mappings and four times
 * plexaridb.projection_max_file_mb: each pins its unlinked file on the
 * volume and a map entry until the end.
 */
#define PROJECTION_RETIRED_MAX 16
typedef struct ProjectionRetired
{
    void   *base;
    size_t  size;
} ProjectionRetired;

static ProjectionRetired *projection_retired = NULL;   /* TopMemoryContext */
static int  projection_retired_n = 0;
static int  projection_retired_cap = 0;
static uint64 projection_retired_bytes = 0;

static void
projection_retired_release(XactEvent event, void *arg)
{
    int     i;

    (void) arg;
    if (event != XACT_EVENT_COMMIT && event != XACT_EVENT_ABORT &&
        event != XACT_EVENT_PARALLEL_COMMIT && event != XACT_EVENT_PARALLEL_ABORT &&
        event != XACT_EVENT_PREPARE)
        return;
    for (i = 0; i < projection_retired_n; i++)
        (void) munmap(projection_retired[i].base, projection_retired[i].size);
    projection_retired_n = 0;
    projection_retired_bytes = 0;
    /* the transaction's pointers are gone with it */
    if (projection_cache != NULL)
    {
        HASH_SEQ_STATUS s;
        ProjectionCacheEntry *e;

        hash_seq_init(&s, projection_cache);
        while ((e = (ProjectionCacheEntry *) hash_seq_search(&s)) != NULL)
            e->handed_out = false;
    }
}

/* Whether an entry's mapping may be retired now: 0, or the limit retiring
 * it would pass (1 the count, 2 the bytes).  A mapping get_csr handed
 * nothing out of is unmapped at once and passes none. */
static int
projection_retire_refusal(const ProjectionCacheEntry *e)
{
    if (e->base == NULL || e->base == MAP_FAILED || !e->handed_out)
        return 0;
    if (projection_retired_n >= PROJECTION_RETIRED_MAX)
        return 1;
    if (projection_retired_bytes + e->size >
        (uint64) plexaridb_projection_max_file_mb * 4 * 1024 * 1024)
        return 2;
    return 0;
}

static void
projection_retire_error(const char *name, int why)
{
    if (why == 2)
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("projection \"%s\" was replaced too often while this "
                        "transaction read it", name),
                 errdetail("A transaction keeps every projection file it read "
                           "mapped until it ends, at most four times "
                           "plexaridb.projection_max_file_mb (%d MB) of them.",
                           plexaridb_projection_max_file_mb),
                 errhint("Read the rebuilt projection in a new transaction.")));
    ereport(ERROR,
            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
             errmsg("projection \"%s\" was replaced too often while this "
                    "transaction read it", name),
             errdetail("A transaction keeps every projection file it read "
                       "mapped until it ends, at most %d of them.",
                       PROJECTION_RETIRED_MAX),
             errhint("Read the rebuilt projection in a new transaction.")));
}

/* Would forgetting the caller's mapping of a name pass a limit?  0, or
 * which (projection_retire_refusal).  The build asks before it publishes:
 * its forget after the publish must not fail the statement. */
static int
projection_cache_forget_refusal(const char *name)
{
    ProjectionCacheKey key;
    ProjectionCacheEntry *e;

    if (projection_cache == NULL)
        return 0;
    projection_cache_key(&key, name);
    e = (ProjectionCacheEntry *) hash_search(projection_cache, &key, HASH_FIND, NULL);
    return e == NULL ? 0 : projection_retire_refusal(e);
}

/* Drop a single cache entry's mmap (does NOT remove from HTAB): unmapped
 * now when get_csr handed out nothing from it in this transaction, else
 * retired and unmapped when the transaction ends. */
static void
projection_cache_unmap(ProjectionCacheEntry *e)
{
    int         why;

    if (e->base != NULL && e->base != MAP_FAILED && !e->handed_out)
    {
        (void) munmap(e->base, e->size);
        e->base = NULL;
        e->size = 0;
    }
    if (e->base != NULL && e->base != MAP_FAILED)
    {
        why = projection_retire_refusal(e);
        if (why != 0)
            projection_retire_error(e->key.name, why);
        if (projection_retired_n == projection_retired_cap)
        {
            int     cap = projection_retired_cap ? projection_retired_cap * 2 : 8;

            projection_retired = projection_retired == NULL
                ? MemoryContextAllocExtended(TopMemoryContext, cap * sizeof(ProjectionRetired), MCXT_ALLOC_HUGE)
                : repalloc_huge(projection_retired, cap * sizeof(ProjectionRetired));
            projection_retired_cap = cap;
        }
        projection_retired[projection_retired_n].base = e->base;
        projection_retired[projection_retired_n].size = e->size;
        projection_retired_n++;
        projection_retired_bytes += e->size;
        e->base    = NULL;
        e->size    = 0;
    }
}

/*
 * Wire cache-entry pointers into the mmap region (helper used after open).
 *
 * The layout, in order (each section after an int32 one is padded to 8
 * bytes):
 *   ProjectionHeader (64B)
 *   node_ids[node_count]                int64
 *   fwd_offsets[node_count+1]           int64
 *   fwd_neighbors[edge_count]           int32 (dense)
 *   fwd_weights[edge_count]             float8 (only if HAS_WEIGHTS)
 *   rev_offsets[node_count+1]           int64
 *   rev_neighbors[edge_count]           int32 (dense)
 *   rev_weights[edge_count]             float8 (only if HAS_WEIGHTS)
 *   zero bytes up to the trailer
 *   PdbFileTrailer                      the file's last 8 bytes
 */
/* Returns true on success, false if the header section sizes overflow
 * the actual mapped region.  Same defense-in-depth rationale as
 * graph_store.c:ensure_loaded — the file is
 * server-written, but a corrupted on-disk header would otherwise let
 * derived pointers walk past the mapped region. */
static bool
projection_cache_wire(ProjectionCacheEntry *e, void *base, size_t size, ino_t inode)
{
    ProjectionHeader *h = (ProjectionHeader *) base;
    size_t off = sizeof(ProjectionHeader);
    bool   has_weights;

    /* counts the mapping can hold: no negative count, and none whose
     * section alone would pass the end, so no offset below overflows */
    if (h->node_count < 0 || h->edge_count < 0 ||
        (uint64) h->node_count > size / sizeof(int64) ||
        (uint64) h->edge_count > size / sizeof(int32))
    {
        elog(LOG, "projection_store: header counts (%d nodes, %lld edges) do not fit "
             "the mapped size (%zu)", h->node_count, (long long) h->edge_count, size);
        return false;
    }

    e->base       = base;
    e->size       = size;
    e->inode      = inode;
    e->node_count = h->node_count;
    e->edge_count = h->edge_count;
    e->flags      = h->flags;
    has_weights   = (h->flags & PROJECTION_FLAG_HAS_WEIGHTS) != 0;

    /* Alignment: int32 sections (the neighbors) leave offset on a
     * 4-byte boundary, but int64/float8 sections need 8-byte alignment when
     * edge_count is odd.  Align before each wider cast; writer applies
     * matching padding (ftruncate already zeroed the pad bytes). */
    e->node_ids   = (int64 *) ((char *) base + off);
    off += (size_t) h->node_count * sizeof(int64);

    off = PROJ_ALIGN_TO(off, 8);
    e->fwd_offsets    = (int64 *) ((char *) base + off);
    off += ((size_t) h->node_count + 1) * sizeof(int64);

    e->fwd_neighbors  = (int32 *) ((char *) base + off);
    off += (size_t) h->edge_count * sizeof(int32);

    if (has_weights)
    {
        off = PROJ_ALIGN_TO(off, 8);
        e->fwd_weights = (float8 *) ((char *) base + off);
        off += (size_t) h->edge_count * sizeof(float8);
    }
    else
    {
        e->fwd_weights = NULL;
    }

    off = PROJ_ALIGN_TO(off, 8);
    e->rev_offsets    = (int64 *) ((char *) base + off);
    off += ((size_t) h->node_count + 1) * sizeof(int64);

    e->rev_neighbors  = (int32 *) ((char *) base + off);
    off += (size_t) h->edge_count * sizeof(int32);

    if (has_weights)
    {
        off = PROJ_ALIGN_TO(off, 8);
        e->rev_weights = (float8 *) ((char *) base + off);
        off += (size_t) h->edge_count * sizeof(float8);
    }
    else
    {
        e->rev_weights = NULL;
    }

    /* Bounds check — the accumulated section offsets must not exceed
     * the mapped file size.  If they do, the header is corrupted and
     * subsequent pointer dereferences would walk past the mapping. */
    if (off + sizeof(PdbFileTrailer) > size)
    {
        elog(LOG, "projection_store: header section sizes (%zu) "
             "exceed mapped file size (%zu); header corrupted",
             off, size);
        return false;
    }
    return true;
}

/*
 * Open the live file, validate header, mmap, and wire pointers. Returns
 * true on success; false (with the cache entry zeroed) on missing/invalid
 * file. fd is closed before return either way.
 */
/* The header is this version's, names the creator its file name names,
 * was built in this database and creator's lifetimes (not a dropped one's
 * whose OID they got), and holds nothing it does not account for. */
static bool
projection_header_valid(const ProjectionHeader *hdr, Oid owner)
{
    return hdr->magic == PROJECTION_FILE_MAGIC && hdr->version == PROJECTION_FILE_VERSION &&
           hdr->creator == owner && hdr->database == MyDatabaseId &&
           hdr->database_xmin == projection_row_xmin(DATABASEOID, MyDatabaseId) &&
           hdr->creator_xmin == projection_row_xmin(AUTHOID, owner) && hdr->reserved1 == 0 &&
           hdr->reserved2 == 0 && hdr->reserved3 == 0 && hdr->build_id != 0 &&
           (hdr->flags & ~(PROJECTION_FLAG_HAS_WEIGHTS | PROJECTION_FLAG_SORTED_RUNS)) == 0;
}

/* Read and check the header of the projection file open at fd: false when it
 * is not one of owner's, or when the file does not end where the header's
 * build ended (pdb_file_trailer.h), which the server log then says. */
static bool
projection_header_read(int fd, const struct stat *st, const char *path, Oid owner,
                       ProjectionHeader *hdr)
{
    PdbFileTrailer trailer;
    const char *why;

    if (st->st_size < (off_t)(sizeof(*hdr) + sizeof(trailer)) ||
        pread(fd, hdr, sizeof(*hdr), 0) != (ssize_t)sizeof(*hdr) ||
        !projection_header_valid(hdr, owner))
        return false;
    if (pread(fd, &trailer, sizeof(trailer), st->st_size - (off_t)sizeof(trailer)) !=
        (ssize_t)sizeof(trailer))
        why = "its end cannot be read";
    else
        why = pdb_file_trailer_invalid(&trailer, hdr->build_id);
    if (why != NULL)
        elog(LOG, "projection_store: %s is not read: %s", path, why);
    return why == NULL;
}

/* Whether the file at path is a projection of owner's that the header
 * check accepts. */
static bool
projection_file_header_ok(const char *path, Oid owner)
{
    struct stat st;
    ProjectionHeader hdr;
    int         fd = projection_open_checked(path, O_RDONLY, &st);
    bool        ok;

    if (fd < 0)
        return false;
    ok = projection_header_read(fd, &st, path, owner, &hdr);
    close(fd);
    return ok;
}

static bool
projection_cache_remap(ProjectionCacheEntry *e, Oid owner, const char *name)
{
    char        path[MAXPGPATH];
    struct stat st;
    int         fd;
    void       *base;
    ProjectionHeader hdr;

    projection_live_path(owner, name, path, sizeof(path));

    fd = projection_open_checked(path, O_RDONLY, &st);
    if (fd < 0)
        return false;

    if (!projection_header_read(fd, &st, path, owner, &hdr))
    {
        elog(LOG, "projection_store: invalid header at %s", path);
        close(fd);
        return false;
    }

    /* the descriptor's size: the file this mapping is of */
    base = mmap(NULL, st.st_size, PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (base == MAP_FAILED)
    {
        elog(LOG, "projection_store: mmap failed for %s: %m", path);
        return false;
    }

    e->mtime = st.st_mtime;
    e->dev = st.st_dev;
    if (!projection_cache_wire(e, base, st.st_size, st.st_ino))
    {
        munmap(base, st.st_size);
        e->base = NULL;
        e->size = 0;
        return false;
    }
    return true;
}

/*
 * Resolve a projection name to a cached mmap entry: the caller's own
 * projection by that name (projection_resolve_owner), or NULL.
 *
 * Hot path: the caller's (role, name) entry and its slot's generation
 * unchanged: the cached mmap, with no syscall.  A slotless entry: the
 * cached mmap while the file is the same file (one stat).
 *
 * Cold path: resolve the creator, re-resolve the slot, reopen the file,
 * snapshot the generation.
 */
/* An entry back to empty, its mapping released. */
static void
projection_cache_reset(ProjectionCacheEntry *e)
{
    projection_cache_unmap(e);
    projection_cache_clear(e);
}

static ProjectionCacheEntry *
projection_cache_lookup(const char *name)
{
    ProjectionCacheKey    key;
    ProjectionCacheEntry *e;
    bool                  found;
    ProjectionRegistrySlot *slot;
    uint64                cur_gen = 0;
    Oid                   owner;

    if (name == NULL || name[0] == '\0')
        return NULL;
    if (strlen(name) >= PROJECTION_NAME_MAX)
        return NULL;

    projection_cache_init();
    projection_cache_key(&key, name);
    e = (ProjectionCacheEntry *) hash_search(projection_cache, &key, HASH_FIND, NULL);

    /* A slotless mapping (read without a registry slot: the pool was full)
     * is kept while its file is the same file, unchanged: a remap at every
     * lookup would replace it under a statement's pointers. */
    if (e != NULL && e->base != NULL && e->slot == NULL && e->owner == key.user)
    {
        char        path[MAXPGPATH];
        struct stat st;

        projection_live_path(e->owner, name, path, sizeof(path));
        if (stat(path, &st) == 0 && st.st_dev == e->dev && st.st_ino == e->inode &&
            st.st_mtime == e->mtime &&
            (size_t) st.st_size == e->size)
            return e;
        projection_cache_reset(e);
    }
    /* Hot path: the caller's cached mapping and an unchanged generation.
     * No syscalls. */
    if (e != NULL && e->base != NULL && e->slot != NULL)
    {
        cur_gen = pg_atomic_read_u64(&e->slot->generation);
        if (cur_gen == e->cached_generation && e->owner == key.user)
            return e;
        /* Generation mismatch — slot was rebuilt, dropped, or reclaimed.
         * The cold path below re-resolves it. */
        projection_cache_reset(e);
    }

    if (!projection_resolve_owner(name, &owner))
    {
        /* nothing the caller may use: no entry kept for a failed lookup */
        if (e != NULL)
        {
            projection_cache_reset(e);
            hash_search(projection_cache, &key, HASH_REMOVE, NULL);
        }
        return NULL;
    }
    if (e == NULL)
    {
        e = (ProjectionCacheEntry *) hash_search(projection_cache, &key,
                                                  HASH_ENTER, &found);
        projection_cache_clear(e);
    }
    else
        projection_cache_reset(e);

    /* Cold path. */
    slot = NULL;
    if (projection_registry != NULL)
    {
        LWLockAcquire(projection_registry->registry_lock, LW_SHARED);
        slot = projection_registry_find_locked(owner, name);
        if (slot == NULL)
        {
            /* No slot: a file from before this postmaster started.  Claim
             * one for it under the exclusive lock -- the creator's quota
             * does not bind a reader adopting it, and a reader never evicts
             * the creator's other projections.  With the pool full, the
             * file is read without a slot: a reader is never told its
             * projection does not exist. */
            LWLockRelease(projection_registry->registry_lock);
            LWLockAcquire(projection_registry->registry_lock, LW_EXCLUSIVE);
            slot = projection_registry_find_or_claim_locked(owner, name, 0, false);
        }
        if (slot != NULL)
            cur_gen = pg_atomic_read_u64(&slot->generation);
        LWLockRelease(projection_registry->registry_lock);
    }

    if (!projection_cache_remap(e, owner, name))
    {
        /* File vanished between slot resolve and open — race with
         * concurrent drop. Treat as missing. */
        projection_cache_clear(e);
        hash_search(projection_cache, &key, HASH_REMOVE, NULL);
        return NULL;
    }
    e->owner             = owner;
    e->slot              = slot;
    e->cached_generation = cur_gen;

    return e;
}

/* ============================================================================
 * Build: SPI scan → write tmp file → atomic rename → invalidate cache
 * ============================================================================ */

bool
projection_store_build(const char *name, void *config_jsonb)
{
    Jsonb          *config = (Jsonb *) config_jsonb;
    char           *node_type_filter = NULL;
    char           *edge_type_filter = NULL;
    int32           max_nodes = 0;
    StringInfoData  q;
    int             ret;
    int32           node_count = 0;
    int64           edge_count = 0;
    int64          *node_ids = NULL;
    int32          *edge_from = NULL;       /* dense from idx, edge_count entries */
    int32          *edge_to = NULL;         /* dense to idx */
    float8         *edge_weight = NULL;     /* parallel weights (always written) */
    int64          *fwd_offsets = NULL;
    int32          *fwd_neighbors = NULL;
    float8         *fwd_weights = NULL;
    int64          *rev_offsets = NULL;
    int32          *rev_neighbors = NULL;
    float8         *rev_weights = NULL;
    HTAB           *id_to_idx = NULL;
    HASHCTL         ctl;
    MemoryContext   caller_ctx;
    char            tmp_path[MAXPGPATH];
    char            live_path[MAXPGPATH];
    Oid             owner = GetUserId();    /* a projection is its builder's */
    int             fd = -1;
    size_t          file_size = 0;
    void           *base = MAP_FAILED;
    ProjectionHeader hdr;
    uint32 build_id;
    PdbFileTrailer trailer;

    /* The name becomes a file name: checked before any work, whichever
     * entry called; and the slot it will need, before the work too. */
    validate_projection_name(name);
    projection_claim_precheck(owner, name,
                              superuser() ? 0 : plexaridb_projection_slots_per_role);
    elog(LOG, "projection_store_build: starting for name=%s", name);

    /* CRITICAL: capture caller's MemoryContext BEFORE SPI_connect, because
     * SPI switches CurrentMemoryContext to its own context, which gets
     * freed by SPI_finish. Anything needed past SPI_finish must be
     * allocated in caller_ctx. */
    caller_ctx = CurrentMemoryContext;

    /* Parse config JSONB.  The config is a map of the keys below, each
     * of its one type; anything else is refused.  Read leniently, a list
     * of labels or a misspelt key would be skipped and the projection
     * would hold the whole graph, as though no filter had been asked
     * for. */
    if (config != NULL)
    {
        JsonbIterator *it;
        JsonbValue     v;
        JsonbIteratorToken tok;
        char          *key = NULL;

        if (!JB_ROOT_IS_OBJECT(config))
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("a projection's config must be a JSON object")));

        it = JsonbIteratorInit(&config->root);
        while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            if (tok == WJB_KEY)
                key = pnstrdup(v.val.string.val, v.val.string.len);
            else if (tok == WJB_VALUE && key != NULL)
            {
                bool is_max = strcmp(key, "max_nodes") == 0;
                bool is_node = strcmp(key, "node_types") == 0 ||
                               strcmp(key, "node_labels") == 0;
                bool is_edge = strcmp(key, "edge_types") == 0 ||
                               strcmp(key, "edge_labels") == 0;

                if (!is_max && !is_node && !is_edge)
                    ereport(ERROR,
                            (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                             errmsg("a projection's config has no key \"%s\"", key),
                             errhint("The keys are node_types (or node_labels), "
                                     "edge_types (or edge_labels) and max_nodes.")));
                if (is_max ? v.type != jbvNumeric : v.type != jbvString)
                    ereport(ERROR,
                            (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                             errmsg("a projection's config key \"%s\" must be %s",
                                    key, is_max ? "a number" : "one name, a string")));
                if (is_max)
                    max_nodes = DatumGetInt32(
                        DirectFunctionCall1(numeric_int4,
                            NumericGetDatum(v.val.numeric)));
                else if (is_node)
                    node_type_filter = pnstrdup(v.val.string.val, v.val.string.len);
                else
                    edge_type_filter = pnstrdup(v.val.string.val, v.val.string.len);
                pfree(key);
                key = NULL;
            }
        }
    }

    /* Connect SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "projection_store_build: SPI_connect failed");

    /* Step 1: scan node IDs scoped to current graph */
    {
        int gid = get_current_graph_id();
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        if (node_type_filter != NULL)
        {
            /* The type's nodes carry it as a label unless a label was
             * removed, so the label predicate -- served from the store's
             * label-keyed section on a store-backed node table -- narrows
             * the scan and the type check keeps the meaning exact; the
             * type check alone would read every node of the table. */
            char *qt = quote_literal_cstr(node_type_filter);

            appendStringInfo(&q, " WHERE n.node_labels @> ARRAY[%s]::text[] AND n.node_type = %s",
                             qt, qt);
            pfree(qt);
        }
        appendStringInfoString(&q, " ORDER BY n.node_id");
        if (max_nodes > 0)
            appendStringInfo(&q, " LIMIT %d", max_nodes);
    }

    if (plexaridb_log_expand_sql)
        elog(LOG, "pdb_projection_sql[nodes]: %s", q.data);
    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);
    if (ret != SPI_OK_SELECT)
    {
        SPI_finish();
        elog(ERROR, "projection_store_build: node scan failed");
    }

    node_count = SPI_processed;
    elog(LOG, "projection_store_build: node scan returned %d rows", node_count);

    if (node_count == 0)
    {
        SPI_finish();
        elog(LOG, "projection_store_build: zero nodes for '%s', returning false", name);
        return false;
    }

    /* Allocate node_ids in caller_ctx (will outlive SPI_finish) */
    node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);

    {
        int i;
        for (i = 0; i < node_count; i++)
        {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                      SPI_tuptable->tupdesc,
                                                      1, &isnull));
        }
    }

    /* Build node_id → dense_index map (in caller_ctx) */
    {
        MemoryContext old_ctx = MemoryContextSwitchTo(caller_ctx);
        memset(&ctl, 0, sizeof(ctl));
        ctl.keysize   = sizeof(int64);
        ctl.entrysize = sizeof(ProjIdIdx);
        ctl.hcxt = caller_ctx;
        id_to_idx = hash_create("projection_build_idx",
                                node_count * 2, &ctl,
                                HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        MemoryContextSwitchTo(old_ctx);
    }

    {
        int i;
        for (i = 0; i < node_count; i++)
        {
            bool found;
            ProjIdIdx *e;
            int64 nid = node_ids[i];
            e = hash_search(id_to_idx, &nid, HASH_ENTER, &found);
            e->idx = i;
        }
    }

    /* Step 2: scan edges scoped to current graph (now also captures weight) */
    {
        int gid = get_current_graph_id();
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node, "
            "       COALESCE(e.weight, 1.0)::float8 AS w "
            "FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        /* pdb_scope_join appends a JOIN, not a WHERE, and appends nothing
         * at all on the default graph when no membership join is needed.
         * So the edge-type predicate introduces its own WHERE; chaining it
         * with AND would give `FROM pdb_edges e  AND ...`. */
        if (edge_type_filter != NULL)
            appendStringInfo(&q, " WHERE e.edge_type = %s",
                             quote_literal_cstr(edge_type_filter));
    }

    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);
    if (ret != SPI_OK_SELECT)
    {
        SPI_finish();
        elog(ERROR, "projection_store_build: edge scan failed");
    }

    {
        int     i;
        int32   raw_count = SPI_processed;
        int32  *tmp_from = (int32 *) palloc_extended(raw_count * sizeof(int32) + 1, MCXT_ALLOC_HUGE);
        int32  *tmp_to   = (int32 *) palloc_extended(raw_count * sizeof(int32) + 1, MCXT_ALLOC_HUGE);
        float8 *tmp_w    = (float8 *) palloc_extended(raw_count * sizeof(float8) + 1, MCXT_ALLOC_HUGE);
        int32   kept = 0;

        for (i = 0; i < raw_count; i++)
        {
            bool isnull;
            int64 from_id, to_id;
            float8 w;
            ProjIdIdx *fe, *te;

            from_id = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                  SPI_tuptable->tupdesc, 1, &isnull));
            to_id   = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                  SPI_tuptable->tupdesc, 2, &isnull));
            w       = DatumGetFloat8(SPI_getbinval(SPI_tuptable->vals[i],
                                                   SPI_tuptable->tupdesc, 3, &isnull));

            fe = hash_search(id_to_idx, &from_id, HASH_FIND, &isnull);
            if (!isnull) continue;
            te = hash_search(id_to_idx, &to_id,   HASH_FIND, &isnull);
            if (!isnull) continue;

            tmp_from[kept] = fe->idx;
            tmp_to[kept]   = te->idx;
            tmp_w[kept]    = w;
            kept++;
        }

        edge_count = kept;
        edge_from = (int32 *) MemoryContextAllocExtended(caller_ctx, kept * sizeof(int32) + 1, MCXT_ALLOC_HUGE);
        edge_to   = (int32 *) MemoryContextAllocExtended(caller_ctx, kept * sizeof(int32) + 1, MCXT_ALLOC_HUGE);
        edge_weight = (float8 *) MemoryContextAllocExtended(caller_ctx, kept * sizeof(float8) + 1, MCXT_ALLOC_HUGE);
        memcpy(edge_from, tmp_from, kept * sizeof(int32));
        memcpy(edge_to,   tmp_to,   kept * sizeof(int32));
        memcpy(edge_weight, tmp_w,  kept * sizeof(float8));
        pfree(tmp_from);
        pfree(tmp_to);
        pfree(tmp_w);
    }

    SPI_finish();
    elog(LOG, "projection_store_build: SPI_finish done, node_count=%d edge_count=%lld",
         node_count, (long long) edge_count);

    /* Step 3: build forward CSR (dense indices) + parallel weights.
     * Histogram + prefix sum is sequential (cheap, integer adds);
     * the fill loop uses atomic increments on write_pos for OpenMP. */
    fwd_offsets = (int64 *) MemoryContextAllocExtended(caller_ctx, ((size_t) node_count + 1) * sizeof(int64), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    {
        int i;
        for (i = 0; i < edge_count; i++)
            fwd_offsets[edge_from[i] + 1]++;
        for (i = 1; i <= node_count; i++)
            fwd_offsets[i] += fwd_offsets[i - 1];
    }
    fwd_neighbors = (int32 *) MemoryContextAllocExtended(caller_ctx, (size_t) (edge_count + 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    fwd_weights = (float8 *) MemoryContextAllocExtended(caller_ctx, (size_t) (edge_count + 1) * sizeof(float8), MCXT_ALLOC_HUGE);
    {
        int64 *write_pos = (int64 *) palloc_extended((size_t) node_count * sizeof(int64), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int64  i;
        #ifdef _OPENMP
        #pragma omp parallel for schedule(static)
        #endif
        for (i = 0; i < edge_count; i++)
        {
            int32 fi = edge_from[i];
            int32 ti = edge_to[i];
            int64 slot;
            int64 pos;
            #ifdef _OPENMP
            slot = __sync_fetch_and_add(&write_pos[fi], 1);
            #else
            slot = write_pos[fi]++;
            #endif
            pos = fwd_offsets[fi] + slot;
            fwd_neighbors[pos] = ti;
            fwd_weights[pos]   = edge_weight[i];
        }
        pfree(write_pos);
    }
    elog(LOG, "projection_store_build: forward CSR filled");

    /* Step 4: build reverse CSR (dense indices) + parallel weights.
     * Reverse adjacency: rev_neighbors[i] = predecessors of node i. */
    rev_offsets = (int64 *) MemoryContextAllocExtended(caller_ctx, ((size_t) node_count + 1) * sizeof(int64), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    {
        int i;
        for (i = 0; i < edge_count; i++)
            rev_offsets[edge_to[i] + 1]++;
        for (i = 1; i <= node_count; i++)
            rev_offsets[i] += rev_offsets[i - 1];
    }
    rev_neighbors = (int32 *) MemoryContextAllocExtended(caller_ctx, (size_t) (edge_count + 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    rev_weights = (float8 *) MemoryContextAllocExtended(caller_ctx, (size_t) (edge_count + 1) * sizeof(float8), MCXT_ALLOC_HUGE);
    {
        int64 *write_pos = (int64 *) palloc_extended((size_t) node_count * sizeof(int64), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int64  i;
        #ifdef _OPENMP
        #pragma omp parallel for schedule(static)
        #endif
        for (i = 0; i < edge_count; i++)
        {
            int32 fi = edge_from[i];
            int32 ti = edge_to[i];
            int64 slot;
            int64 pos;
            #ifdef _OPENMP
            slot = __sync_fetch_and_add(&write_pos[ti], 1);
            #else
            slot = write_pos[ti]++;
            #endif
            pos = rev_offsets[ti] + slot;
            rev_neighbors[pos] = fi;
            rev_weights[pos]   = edge_weight[i];
        }
        pfree(write_pos);
    }
    elog(LOG, "projection_store_build: reverse CSR filled");

    if (!projection_sort_runs(node_count, fwd_offsets, fwd_neighbors, fwd_weights) ||
        !projection_sort_runs(node_count, rev_offsets, rev_neighbors, rev_weights))
        ereport(ERROR,
                (errcode(ERRCODE_OUT_OF_MEMORY),
                 errmsg("projection_store_build: out of memory sorting neighbor runs")));
    elog(LOG, "projection_store_build: runs sorted");

    /* Step 5: compute file size and write tmp file. */
    file_size = sizeof(ProjectionHeader) + (size_t)node_count * sizeof(int64) /* node_ids */
                + ((size_t)node_count + 1) * sizeof(int64)                    /* fwd_offsets */
                + (size_t)edge_count * sizeof(int32)                          /* fwd_neighbors */
                + (size_t)edge_count * sizeof(float8)                         /* fwd_weights */
                + ((size_t)node_count + 1) * sizeof(int64)                    /* rev_offsets */
                + (size_t)edge_count * sizeof(int32)                          /* rev_neighbors */
                + (size_t)edge_count * sizeof(float8)                         /* rev_weights */
                + 32 /* alignment: up to 4 bytes before each of 7 sections, rounded up */
                + sizeof(PdbFileTrailer); /* the file's last bytes */

    /* Pad to at least one page to avoid mmap quirks on tiny files. Linux
     * is fine but POSIX is strictly only required to map page-aligned
     * regions. The file is always a multiple of 4096 bytes. */
    {
        size_t page = 4096;
        if (file_size < page)
            file_size = page;
        else if (file_size % page != 0)
            file_size = ((file_size / page) + 1) * page;
    }

    /* One file's cap: the files share a volume, the WAL's by default. */
    if (file_size > (size_t) plexaridb_projection_max_file_mb * 1024 * 1024)
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("projection \"%s\" would need %zu MB, above "
                        "plexaridb.projection_max_file_mb (%d)",
                        name, file_size / (1024 * 1024) + 1, plexaridb_projection_max_file_mb),
                 errhint("Project fewer nodes or edges (node_types, edge_types, max_nodes).")));

    projection_tmp_path(owner, name, tmp_path, sizeof(tmp_path));
    projection_live_path(owner, name, live_path, sizeof(live_path));
    projection_dir_ensure();
    elog(LOG, "projection_store_build: tmp_path=%s live_path=%s file_size=%zu",
         tmp_path, live_path, file_size);

    if (!pdb_file_build_id_draw(&build_id))
        ereport(ERROR, (errcode(ERRCODE_INTERNAL_ERROR),
                        errmsg("projection_store_build: could not draw a build id")));

    /* Clean stale tmp from a previous crashed build. */
    (void) unlink(tmp_path);

    /* the owner's only: the file holds what the creator could read */
    fd = open(tmp_path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR);
    if (fd < 0)
    {
        elog(LOG, "projection_store_build: cannot create %s: %m", tmp_path);
        ereport(ERROR,
                (errcode_for_file_access(),
                 errmsg("projection_store_build: cannot create the projection's file: %m")));
    }

    /* Every block allocated before a byte is written through the mapping:
     * a store into a hole the volume cannot fill would kill the backend
     * (SIGBUS), where an allocation that fails here is an error. */
    {
        int rc = posix_fallocate(fd, 0, (off_t) file_size);

        if (rc != 0)
        {
            close(fd);
            (void) unlink(tmp_path);
            errno = rc;
            ereport(ERROR,
                    (errcode(rc == ENOSPC ? ERRCODE_DISK_FULL : ERRCODE_IO_ERROR),
                     errmsg("projection_store_build: cannot allocate %zu bytes for the "
                            "projection's file: %m", file_size)));
        }
    }

    base = mmap(NULL, file_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (base == MAP_FAILED)
    {
        int e = errno;
        close(fd);
        (void) unlink(tmp_path);
        errno = e;
        elog(ERROR, "projection_store_build: mmap failed: %m");
    }
    elog(LOG, "projection_store_build: mmap done at %p", base);

    /* Write header */
    memset(&hdr, 0, sizeof(hdr));
    hdr.magic      = PROJECTION_FILE_MAGIC;
    hdr.version    = PROJECTION_FILE_VERSION;
    hdr.node_count = node_count;
    hdr.edge_count = edge_count;
    hdr.flags      = PROJECTION_FLAG_HAS_WEIGHTS | PROJECTION_FLAG_SORTED_RUNS;
    hdr.created_at = (int64) GetCurrentTimestamp();
    hdr.creator    = owner;
    hdr.database   = MyDatabaseId;
    hdr.database_xmin = projection_row_xmin(DATABASEOID, MyDatabaseId);
    hdr.creator_xmin  = projection_row_xmin(AUTHOID, owner);
    hdr.build_id = build_id;
    memcpy(base, &hdr, sizeof(hdr));
    elog(LOG, "projection_store_build: header written");

    /* Write every section in order — alignment must match the reader's
     * PROJ_ALIGN_TO before each int64/float8 cast.  ftruncate zeroed the
     * file so the pad bytes are already 0; the offset just advances. */
    {
        size_t off = sizeof(ProjectionHeader);

        memcpy((char *) base + off, node_ids, (size_t) node_count * sizeof(int64));
        off += (size_t) node_count * sizeof(int64);

        off = PROJ_ALIGN_TO(off, 8);
        memcpy((char *) base + off, fwd_offsets,
               ((size_t) node_count + 1) * sizeof(int64));
        off += ((size_t) node_count + 1) * sizeof(int64);

        if (edge_count > 0)
            memcpy((char *) base + off, fwd_neighbors,
                   (size_t) edge_count * sizeof(int32));
        off += (size_t) edge_count * sizeof(int32);

        off = PROJ_ALIGN_TO(off, 8);
        if (edge_count > 0)
            memcpy((char *) base + off, fwd_weights,
                   (size_t) edge_count * sizeof(float8));
        off += (size_t) edge_count * sizeof(float8);

        off = PROJ_ALIGN_TO(off, 8);
        memcpy((char *) base + off, rev_offsets,
               ((size_t) node_count + 1) * sizeof(int64));
        off += ((size_t) node_count + 1) * sizeof(int64);

        if (edge_count > 0)
            memcpy((char *) base + off, rev_neighbors,
                   (size_t) edge_count * sizeof(int32));
        off += (size_t) edge_count * sizeof(int32);

        off = PROJ_ALIGN_TO(off, 8);
        if (edge_count > 0)
            memcpy((char *) base + off, rev_weights,
                   (size_t) edge_count * sizeof(float8));

        trailer = pdb_file_trailer(build_id);
        memcpy((char *)base + file_size - sizeof(trailer), &trailer, sizeof(trailer));

        elog(LOG, "projection_store_build: sections written (nodes=%d edges=%lld)",
             node_count, (long long) edge_count);
    }

    /* With fsync on, the whole file is on disk before the rename publishes
     * it.  Otherwise a crash of the operating system could keep the new name
     * and lose some of the pages behind it, and the trailer, one of the pages
     * that may have been written, would not show it. */
    PG_TRY();
    {
        if ((enableFsync && gs_msync_pieces(base, file_size) != 0) || pg_fsync(fd) != 0)
            ereport(ERROR,
                    (errcode_for_file_access(),
                     errmsg("projection_store_build: cannot sync the projection's file: %m")));
    }
    PG_CATCH();
    {
        munmap(base, file_size);
        close(fd);
        (void)unlink(tmp_path);
        PG_RE_THROW();
    }
    PG_END_TRY();
    munmap(base, file_size);
    base = MAP_FAILED;
    close(fd);
    fd = -1;
    elog(LOG, "projection_store_build: tmp file closed");

    /* This backend's mapping of the name is forgotten after the publish;
     * a transaction whose kept mappings that would pass their limit is
     * refused here, before the publish, so the statement never fails with
     * the new projection already live. */
    {
        int         why = projection_cache_forget_refusal(name);

        if (why != 0)
        {
            (void) unlink(tmp_path);
            projection_retire_error(name, why);
        }
    }

    /* The slot first, then the publish: a build that finds no slot leaves
     * the caller's previous projection (file and slot) as it was.  The
     * rename runs under the registry lock, so no other build of the name
     * publishes between the claim and the bind. */
    if (projection_registry != NULL)
    {
        ProjectionRegistrySlot *slot;
        bool        had = false;
        int         quota = superuser() ? 0 : plexaridb_projection_slots_per_role;
        struct stat st;

        LWLockAcquire(projection_registry->registry_lock, LW_EXCLUSIVE);
        had = projection_registry_find_locked(owner, name) != NULL;
        slot = projection_registry_find_or_claim_locked(owner, name, quota, true);
        if (slot == NULL)
        {
            /* Before refusing: free the slots of a database or role that is
             * gone (the catalog read with the lock released), and try once
             * more. */
            LWLockRelease(projection_registry->registry_lock);
            if (projection_reclaim_dead_slots() > 0)
            {
                LWLockAcquire(projection_registry->registry_lock, LW_EXCLUSIVE);
                had = projection_registry_find_locked(owner, name) != NULL;
                slot = projection_registry_find_or_claim_locked(owner, name, quota, true);
                if (slot == NULL)
                    LWLockRelease(projection_registry->registry_lock);
            }
        }
        if (slot == NULL)
        {
            ProjectionClaimRefusal why = projection_claim_refusal;

            (void) unlink(tmp_path);
            projection_claim_error(name, why == PROJECTION_CLAIM_QUOTA ? 1 : 0);
        }
        if (rename(tmp_path, live_path) != 0)
        {
            int e = errno;

            if (!had)
            {
                /* the slot claimed for this build holds nothing */
                pg_atomic_fetch_add_u64(&slot->generation, 1);
                slot->db_oid = InvalidOid;
                slot->owner = InvalidOid;
                slot->name[0] = '\0';
            }
            LWLockRelease(projection_registry->registry_lock);
            (void) unlink(tmp_path);
            elog(LOG, "projection_store_build: rename %s -> %s failed: %m", tmp_path, live_path);
            errno = e;
            ereport(ERROR,
                    (errcode_for_file_access(),
                     errmsg("projection_store_build: cannot publish the projection's file: %m")));
        }
        slot->node_count = node_count;
        slot->edge_count = edge_count;
        if (stat(live_path, &st) == 0)
            slot->file_size = st.st_size;
        slot->created_at = (int64) GetCurrentTimestamp();
        /* Bump LAST so concurrent readers either see the old slot
         * (full generation, all metadata) or the new slot with the
         * new generation. Atomic guarantees lock-free read-side. */
        pg_atomic_fetch_add_u64(&slot->generation, 1);
        LWLockRelease(projection_registry->registry_lock);
    }
    else if (rename(tmp_path, live_path) != 0)
    {
        int e = errno;

        (void) unlink(tmp_path);
        elog(LOG, "projection_store_build: rename %s -> %s failed: %m", tmp_path, live_path);
        errno = e;
        ereport(ERROR,
                (errcode_for_file_access(),
                 errmsg("projection_store_build: cannot publish the projection's file: %m")));
    }
    elog(LOG, "projection_store_build: projection '%s' published", name);

    /* Invalidate this backend's cache for this name so the next read
     * picks up the new inode. (The generation bump above invalidates
     * other backends.) */
    projection_cache_forget(name);

    return true;
}

/* ============================================================================
 * Drop / exists / list
 * ============================================================================ */

bool
projection_store_drop(const char *name)
{
    char path[MAXPGPATH];
    Oid  owner;

    if (name == NULL || name[0] == '\0' || strlen(name) >= PROJECTION_NAME_MAX)
        return false;
    /* only the caller's own: another's is not there */
    if (!projection_resolve_owner(name, &owner))
        return false;

    projection_live_path(owner, name, path, sizeof(path));

    /* Drop the cached mmap first so the unlink doesn't leave this
     * backend holding a dangling mapping. */
    projection_cache_forget(name);

    /* free the registry slot (if any) and bump generation
     * so other backends invalidate their cached mmap on next lookup.
     * Bump BEFORE marking the slot free so any reader between bump and
     * free either sees the bumped (no longer matching) generation or
     * misses the slot entirely. */
    if (projection_registry != NULL)
    {
        ProjectionRegistrySlot *slot;
        LWLockAcquire(projection_registry->registry_lock, LW_EXCLUSIVE);
        slot = projection_registry_find_locked(owner, name);
        if (slot != NULL)
        {
            pg_atomic_fetch_add_u64(&slot->generation, 1);
            slot->db_oid     = InvalidOid;
            slot->owner      = InvalidOid;
            slot->name[0]    = '\0';
            slot->node_count = 0;
            slot->edge_count = 0;
            slot->file_size  = 0;
            slot->created_at = 0;
        }
        LWLockRelease(projection_registry->registry_lock);
    }

    return unlink(path) == 0;
}

bool
projection_store_exists(const char *name)
{
    Oid owner;

    if (name == NULL || name[0] == '\0' || strlen(name) >= PROJECTION_NAME_MAX)
        return false;
    return projection_resolve_owner(name, &owner);
}

/* The statistics of owner's projection by name, from its file's header. */
static bool
projection_stats_of(Oid owner, const char *name, ProjectionStoreStats *out)
{
    char path[MAXPGPATH];
    struct stat st;
    int fd;
    ProjectionHeader hdr;

    projection_live_path(owner, name, path, sizeof(path));
    fd = projection_open_checked(path, O_RDONLY, &st);
    if (fd < 0)
        return false;
    if (!projection_header_read(fd, &st, path, owner, &hdr))
    {
        close(fd);
        return false;
    }
    close(fd);

    memset(out, 0, sizeof(*out));
    strlcpy(out->name, name, sizeof(out->name));
    out->node_count = hdr.node_count;
    out->edge_count = hdr.edge_count;
    out->file_size  = st.st_size;
    out->created_at = hdr.created_at;
    return true;
}

bool
projection_store_stats(const char *name, ProjectionStoreStats *out)
{
    Oid owner;

    if (name == NULL || name[0] == '\0' || strlen(name) >= PROJECTION_NAME_MAX)
        return false;
    if (!projection_resolve_owner(name, &owner))
        return false;
    return projection_stats_of(owner, name, out);
}

/* The projections of this database the caller may list (its own; a
 * superuser's, every role's): the registry's, and files that outlived
 * their slots.  Each (creator, name) once. */
ProjectionStoreStats *
projection_store_list(int *count)
{
    DIR *d;
    struct dirent *de;
    ProjectionStoreStats *out = NULL;
    Oid *owners = NULL;
    int cap = 0, n = 0, i;
    ProjectionStoreStats *reg = NULL;
    Oid *reg_owner = NULL;
    int nreg = 0;

    *count = 0;

    if (projection_registry != NULL)
    {
        reg = palloc_extended(projection_registry->n_slots * sizeof(ProjectionStoreStats), MCXT_ALLOC_HUGE);
        reg_owner = palloc_extended(projection_registry->n_slots * sizeof(Oid), MCXT_ALLOC_HUGE);
        LWLockAcquire(projection_registry->registry_lock, LW_SHARED);
        for (i = 0; i < projection_registry->n_slots; i++)
        {
            ProjectionRegistrySlot *s = &projection_registry->slots[i];
            if (s->db_oid != MyDatabaseId)
                continue;
            memset(&reg[nreg], 0, sizeof(reg[nreg]));
            strlcpy(reg[nreg].name, s->name, sizeof(reg[nreg].name));
            reg[nreg].node_count = s->node_count;
            reg[nreg].edge_count = s->edge_count;
            reg[nreg].file_size  = s->file_size;
            reg[nreg].created_at = s->created_at;
            reg_owner[nreg] = s->owner;
            nreg++;
        }
        LWLockRelease(projection_registry->registry_lock);
    }

    /* the access checks run with no lock held: they may read the catalog */
    for (i = 0; i < nreg; i++)
    {
        if (!projection_may_list(reg_owner[i]))
            continue;
        if (n >= cap)
        {
            cap = cap == 0 ? 8 : cap * 2;
            out = out == NULL ? palloc_extended(cap * sizeof(ProjectionStoreStats), MCXT_ALLOC_HUGE)
                              : repalloc_huge(out, cap * sizeof(ProjectionStoreStats));
            owners = owners == NULL ? palloc_extended(cap * sizeof(Oid), MCXT_ALLOC_HUGE)
                                    : repalloc_huge(owners, cap * sizeof(Oid));
        }
        out[n] = reg[i];
        owners[n] = reg_owner[i];
        n++;
    }

    d = opendir(projection_dir_get());
    if (d != NULL)
    {
        while ((de = readdir(d)) != NULL)
        {
            Oid     owner;
            char    name[PROJECTION_NAME_MAX];
            ProjectionStoreStats st;
            bool    dup = false;
            int     j;

            if (!projection_parse_file(de->d_name, &owner, name))
                continue;
            for (j = 0; j < n && !dup; j++)
                dup = owners[j] == owner && strcmp(out[j].name, name) == 0;
            if (dup || !projection_may_list(owner) || !projection_stats_of(owner, name, &st))
                continue;
            if (n >= cap)
            {
                cap = cap == 0 ? 8 : cap * 2;
                out = out == NULL ? palloc_extended(cap * sizeof(ProjectionStoreStats), MCXT_ALLOC_HUGE)
                                  : repalloc_huge(out, cap * sizeof(ProjectionStoreStats));
                owners = owners == NULL ? palloc_extended(cap * sizeof(Oid), MCXT_ALLOC_HUGE)
                                        : repalloc_huge(owners, cap * sizeof(Oid));
            }
            out[n] = st;
            owners[n] = owner;
            n++;
        }
        closedir(d);
    }

    *count = n;
    return out;
}

/* ============================================================================
 * Public read accessors (mmap-cached, per backend)
 * ============================================================================ */

int32
projection_store_node_count(const char *name)
{
    ProjectionCacheEntry *e = projection_cache_lookup(name);
    return e ? e->node_count : 0;
}

int64
projection_store_edge_count(const char *name)
{
    ProjectionCacheEntry *e = projection_cache_lookup(name);
    return e ? e->edge_count : 0;
}

int64 *
projection_store_get_all_nodes(const char *name, int32 *count)
{
    ProjectionCacheEntry *e = projection_cache_lookup(name);
    int64 *result;

    *count = 0;
    if (e == NULL || e->node_count == 0)
        return NULL;

    result = (int64 *) palloc_extended(e->node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    memcpy(result, e->node_ids, e->node_count * sizeof(int64));
    *count = e->node_count;
    return result;
}

/* Binary search node_ids for original ID; returns -1 if not present */
static int32
projection_lookup_idx(const ProjectionCacheEntry *e, int64 node_id)
{
    int32 lo = 0, hi = e->node_count - 1;
    while (lo <= hi)
    {
        int32 mid = (lo + hi) >> 1;
        int64 v = e->node_ids[mid];
        if (v == node_id) return mid;
        if (v < node_id)  lo = mid + 1;
        else              hi = mid - 1;
    }
    return -1;
}

int64 *
projection_store_get_neighbors(const char *name, int64 node_id, int32 *count)
{
    ProjectionCacheEntry *e = projection_cache_lookup(name);
    int32 idx;
    int64 start, end;
    int32 nbr_count;
    int64 *result;
    int32 i;

    *count = 0;
    if (e == NULL || e->node_count == 0)
        return NULL;

    idx = projection_lookup_idx(e, node_id);
    if (idx < 0)
        return NULL;

    start = e->fwd_offsets[idx];
    end   = e->fwd_offsets[idx + 1];
    nbr_count = (int32) (end - start);
    if (nbr_count <= 0)
        return NULL;

    /* Translate dense indices stored on disk back to original node IDs
     * for the public API. */
    result = (int64 *) palloc_extended(nbr_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < nbr_count; i++)
        result[i] = e->node_ids[e->fwd_neighbors[start + i]];
    *count = nbr_count;
    return result;
}

bool
projection_store_get_csr(const char *name, ProjectionCSR *out)
{
    ProjectionCacheEntry *e = projection_cache_lookup(name);
    if (e == NULL)
        return false;
    /* the pointers below live until the transaction ends: this mapping
     * is retired, not unmapped, if the name is remapped before then */
    e->handed_out      = true;
    out->file_size     = (int64) e->size;
    out->node_count    = e->node_count;
    out->edge_count    = e->edge_count;
    out->flags         = e->flags;
    out->node_ids      = e->node_ids;
    out->fwd_offsets   = e->fwd_offsets;
    out->fwd_neighbors = e->fwd_neighbors;
    out->fwd_weights   = e->fwd_weights;
    out->rev_offsets   = e->rev_offsets;
    out->rev_neighbors = e->rev_neighbors;
    out->rev_weights   = e->rev_weights;
    return true;
}

/* The dense index of an original node id in the handle get_csr filled, or
 * -1.  Indexes come from the handle the caller already holds: the name
 * may resolve to a rebuilt file by now, whose indexes do not fit arrays
 * sized by this one's node_count. */
int32
projection_csr_idx_of(const ProjectionCSR *csr, int64 node_id)
{
    int32 lo = 0, hi = csr->node_count - 1;

    while (lo <= hi)
    {
        int32 mid = (lo + hi) >> 1;
        int64 v = csr->node_ids[mid];

        if (v == node_id) return mid;
        if (v < node_id)  lo = mid + 1;
        else              hi = mid - 1;
    }
    return -1;
}

/* ============================================================================
 * SQL-callable wrappers
 * ============================================================================ */

#include "funcapi.h"
#include "pdb_args.h"

PG_FUNCTION_INFO_V1(pdb_projection_create_pg);
Datum
pdb_projection_create_pg(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "projection_name");
    text  *name_text = PG_GETARG_TEXT_PP(0);
    Jsonb *config    = PG_ARGISNULL(1) ? NULL : PG_GETARG_JSONB_P(1);
    char  *name      = text_to_cstring(name_text);
    bool   ok;

    validate_projection_name(name);

    ok = projection_store_build(name, (void *) config);
    if (!ok)
        elog(ERROR, "projection '%s' matched zero nodes", name);

    PG_RETURN_INT32(projection_store_node_count(name));
}

PG_FUNCTION_INFO_V1(pdb_projection_drop_pg);
Datum
pdb_projection_drop_pg(PG_FUNCTION_ARGS)
{
    text *name_text = PG_GETARG_TEXT_PP(0);
    char *name      = text_to_cstring(name_text);
    bool  deleted;
    validate_projection_name(name);  /* prevent path-traversal via name */
    deleted = projection_store_drop(name);
    pfree(name);
    PG_RETURN_BOOL(deleted);
}

PG_FUNCTION_INFO_V1(pdb_projection_list_pg);
Datum
pdb_projection_list_pg(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;
    ProjectionStoreStats *list;
    int *idx;

    if (SRF_IS_FIRSTCALL())
    {
        TupleDesc tupdesc;
        MemoryContext oldctx;
        int n;

        funcctx = SRF_FIRSTCALL_INIT();
        oldctx = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "function returning record called in unexpected context");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        list = projection_store_list(&n);
        funcctx->user_fctx = list;
        funcctx->max_calls = n;

        idx = (int *) palloc(sizeof(int));
        *idx = 0;
        funcctx->call_cntr = 0;

        MemoryContextSwitchTo(oldctx);
    }

    funcctx = SRF_PERCALL_SETUP();
    list = (ProjectionStoreStats *) funcctx->user_fctx;

    if (funcctx->call_cntr < funcctx->max_calls)
    {
        Datum values[5];
        bool  nulls[5] = {false, false, false, false, false};
        HeapTuple tuple;
        ProjectionStoreStats *s = &list[funcctx->call_cntr];

        values[0] = CStringGetTextDatum(s->name);
        values[1] = Int32GetDatum(s->node_count);
        values[2] = Int64GetDatum(s->edge_count);
        values[3] = Int64GetDatum(s->file_size);
        values[4] = TimestampTzGetDatum((TimestampTz) s->created_at);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

PG_FUNCTION_INFO_V1(pdb_projection_node_count_pg);
Datum
pdb_projection_node_count_pg(PG_FUNCTION_ARGS)
{
    text *name_text = PG_GETARG_TEXT_PP(0);
    char *name      = text_to_cstring(name_text);
    int32 n;
    validate_projection_name(name);  /* prevent path-traversal via name */
    n = projection_store_node_count(name);
    pfree(name);
    PG_RETURN_INT32(n);
}

/*
 * pdb_projection_runs_sorted(name) -> boolean: the header declares sorted
 * runs and every node's forward and reverse run ascends by neighbor
 * index.  NULL when the projection does not exist.  The regress
 * instrument for the build's sort; it reads every run.
 */
PG_FUNCTION_INFO_V1(pdb_projection_runs_sorted_pg);
Datum
pdb_projection_runs_sorted_pg(PG_FUNCTION_ARGS)
{
    char       *name = text_to_cstring(PG_GETARG_TEXT_PP(0));
    ProjectionCSR csr;
    int32       i;
    int64       j;
    bool        sorted;

    validate_projection_name(name);  /* prevent path-traversal via name */
    if (!projection_store_get_csr(name, &csr))
    {
        pfree(name);
        PG_RETURN_NULL();
    }
    sorted = (csr.flags & PROJECTION_FLAG_SORTED_RUNS) != 0;
    for (i = 0; sorted && i < csr.node_count; i++)
    {
        for (j = csr.fwd_offsets[i] + 1; sorted && j < csr.fwd_offsets[i + 1]; j++)
            sorted = csr.fwd_neighbors[j - 1] <= csr.fwd_neighbors[j];
        for (j = csr.rev_offsets[i] + 1; sorted && j < csr.rev_offsets[i + 1]; j++)
            sorted = csr.rev_neighbors[j - 1] <= csr.rev_neighbors[j];
    }
    pfree(name);
    PG_RETURN_BOOL(sorted);
}

PG_FUNCTION_INFO_V1(pdb_projection_edge_count_pg);
Datum
pdb_projection_edge_count_pg(PG_FUNCTION_ARGS)
{
    text *name_text = PG_GETARG_TEXT_PP(0);
    char *name      = text_to_cstring(name_text);
    int64 n;
    validate_projection_name(name);  /* prevent path-traversal via name */
    n = projection_store_edge_count(name);
    pfree(name);
    PG_RETURN_INT64(n);
}

PG_FUNCTION_INFO_V1(pdb_projection_reclaim_orphaned_slots_pg);
Datum
pdb_projection_reclaim_orphaned_slots_pg(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT32(projection_store_reclaim_orphaned_slots());
}
