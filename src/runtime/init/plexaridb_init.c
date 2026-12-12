/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * plexaridb_init.c — what runs when PostgreSQL loads the extension
 *
 * Holds the load-time code that does not belong in the storage layer, and
 * the session and SPI helpers that other files call:
 *   - PG_MODULE_MAGIC               — exactly one translation unit per
 *                                     shared library declares it
 *   - _PG_init                      — defines settings, installs hooks and
 *                                     registers background workers
 *   - _PG_fini                      — the unload hook
 *   - pdb_extension_abi_version()   — the version other extensions check
 *   - pdb_extension_namespace(), pdb_relid(), pdb_rel_owner()
 *                                   — find the extension's own schema and
 *                                     tables
 *   - pdb_ensure_schema_path()      — put the extension's schema on an SPI
 *                                     caller's search_path
 *   - pdb_disable_parallel_for_nextval() — keep SPI inserts that call
 *                                     nextval() out of parallel plans
 *
 * _PG_init hands the settings to pdb_register_gucs (in runtime/guc/), then
 * calls the other files' init functions (SIMD detection, shared memory,
 * background workers) in that order.
 *
 * The `initialized` guard makes a second call a no-op: walsender backends
 * that load the logical-decoding plugin (pdb_logical.so, a symlink to
 * plexaridb.so) call _PG_init again.
 * `process_shared_preload_libraries_in_progress` is true only during the
 * postmaster's preload pass, so the PGC_POSTMASTER settings, the
 * shared-memory requests and the background workers are registered only
 * then.
 */

#include <malloc.h>
#include "plexaridb.h"
#include "plexaridb_abi.h"
#include "runtime/guc/plexaridb_guc.h"

#include "access/genam.h"
#include "access/twophase.h"     /* max_prepared_xacts */
#include "access/htup_details.h"
#include "access/table.h"
#include "catalog/indexing.h"
#include "catalog/pg_class.h"
#include "catalog/pg_extension.h"
#include "executor/spi.h"
#include "miscadmin.h"
#include "optimizer/cost.h"
#include "storage/lock.h"        /* max_locks_per_xact */
#include "utils/guc.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/inval.h"
#include "utils/lsyscache.h"
#include "utils/syscache.h"

#include <string.h>

/* The module magic block; exactly one translation unit per shared library
 * declares it. */
PG_MODULE_MAGIC;

/*
 * The ABI version other extensions check.  Raise PLEXARIDB_ABI_VERSION in
 * src/include/plexaridb_abi.h when any exported symbol's signature or
 * meaning changes; the enterprise extension's _PG_init refuses to load on a
 * mismatch (enterprise/src/plexaridb_enterprise.c).
 */
PLEXARIDB_ABI_EXPORT int
pdb_extension_abi_version(void)
{
    return PLEXARIDB_ABI_VERSION;
}

/* The init functions other files define, which _PG_init calls. */
extern void pdb_simd_init(void);
extern void graph_store_register_shmem_hooks(void);
extern void cypher_merge_lock_register_shmem_hooks(void);
extern void projection_store_register_shmem_hooks(void);
extern void pdb_register_mapped_graph_gucs(void);
extern void pdb_wal_apply_register_gucs(void);
extern void pdb_wal_apply_register_worker(void);
extern void pdb_csr_janitor_register_gucs(void);
extern void pdb_csr_janitor_register_worker(void);
extern void pdb_store_flusher_register_gucs(void);
extern void pdb_store_flusher_register_worker(void);

/*
 * Check the lock table's size against bulk graph writes.  A node, edge or
 * MERGE write holds a lock-table entry for every lock stripe it touches, up
 * to each family's stripe count (plexaridb.h), and writers that never wait on
 * each other keep theirs side by side.  The shared lock table holds about
 * max_locks_per_transaction x (max_connections + max_prepared_transactions)
 * entries; warn at start when that is less than PDB_BULK_WRITERS bulk writers
 * of nodes and edges need, since past it the next lock of every session fails
 * with "out of shared memory".  A warning, not a refusal: a server with few
 * writers runs as it is.
 */
static void
pdb_lock_table_check(void)
{
    long        table = (long) max_locks_per_xact *
                        (long) (MaxConnections + max_prepared_xacts);
    long        needed = (long) PDB_BULK_WRITERS * PDB_BULK_WRITER_LOCKS;

    if (table < needed)
        ereport(WARNING,
                (errmsg("plexaridb: the lock table holds %ld locks, fewer than %d concurrent bulk graph writers need (%ld)",
                        table, PDB_BULK_WRITERS, needed),
                 errdetail("A transaction that writes many nodes and relationships holds up to %d locks; "
                           "the lock table holds max_locks_per_transaction (%d) x (max_connections (%d) + max_prepared_transactions (%d)).",
                           PDB_BULK_WRITER_LOCKS, max_locks_per_xact, MaxConnections, max_prepared_xacts),
                 errhint("Raise max_locks_per_transaction to at least %ld and restart the server.",
                         (needed + MaxConnections + max_prepared_xacts - 1) /
                         (MaxConnections + max_prepared_xacts))));
}

/*
 * Initialize the extension.  It is guarded against a second call because
 * walsender backends that load the logical-decoding plugin (pdb_logical.so,
 * a symlink to plexaridb.so) call _PG_init again, which would otherwise try
 * to define the settings a second time.
 */
void
_PG_init(void)
{
    static bool initialized = false;
    if (initialized)
        return;
    initialized = true;

    /* Step 1: define every setting (runtime/guc/). */
    pdb_register_gucs();

    /* Allocator policy: glibc returns the freed top of the heap to the
     * kernel past a small trim threshold, so a query that tears down a
     * large SPI context hands the memory back and the next query
     * page-faults it in again, a minor fault per page.  The parameters are
     * set once here, and every backend inherits them through fork.  A
     * setting of 0 leaves glibc's default. */
#ifdef __GLIBC__
    if (plexaridb_malloc_trim_threshold_mb > 0)
        mallopt(M_TRIM_THRESHOLD, plexaridb_malloc_trim_threshold_mb * 1024 * 1024);
    if (plexaridb_malloc_top_pad_mb > 0)
        mallopt(M_TOP_PAD, plexaridb_malloc_top_pad_mb * 1024 * 1024);
    if (plexaridb_malloc_mmap_threshold_mb > 0)
        mallopt(M_MMAP_THRESHOLD, plexaridb_malloc_mmap_threshold_mb * 1024 * 1024);
#endif

    /* Step 2: detect the processor's SIMD features. */
    pdb_simd_init();

    /* Step 3: shared memory.
     *
     * The graph store and the projection store define PGC_POSTMASTER
     * settings and install shmem_request and shmem_startup hooks.  Both
     * work only during postmaster startup, and PostgreSQL 17 and later
     * reject a PGC_POSTMASTER definition made outside it.  They run only
     * from shared_preload_libraries, so a plain `CREATE EXTENSION
     * plexaridb`, which loads the library on first use, does not try to
     * register them and fail. */
    if (process_shared_preload_libraries_in_progress)
    {
        pdb_lock_table_check();
        graph_store_register_shmem_hooks();
        projection_store_register_shmem_hooks();
        /* The shared table MERGE uses to coordinate concurrent creators
         * of the same node (cypher_merge_lock.c). */
        cypher_merge_lock_register_shmem_hooks();

        /* The custom WAL resource manager for the store's delta writes,
         * which carries them through recovery and replication.
         * RegisterCustomRmgr requires
         * process_shared_preload_libraries_in_progress and raises an error
         * otherwise; a resource manager missing from any backend, or from
         * recovery, cannot replay its own records, so it must be
         * registered at preload. */
        pdb_csr_register_rmgr();
    }

    /* Step 3b: the object-access hook that unlinks a database's store files
     * when the database is dropped.  It is installed at any load: unlike
     * the shared-memory hooks it is a plain function-pointer chain, and a
     * backend that loaded the library on first use and runs DROP DATABASE
     * should still clean up. */
    {
        extern void graph_store_register_object_access_hook(void);
        graph_store_register_object_access_hook();
    }

    /* Step 3c: planner hook that keeps bitmap heap scans off pdb_graph_am
     * tables (their block numbers address the store, not a file the
     * prefetcher can open).  A plain function-pointer chain, safe at any
     * load time. */
    pdb_graph_am_install_planner_hook();

    /* Step 3d: executor hooks that tell the node table's row builder which
     * columns the running plan reads.  Assembling the properties is most of
     * a node row's cost, and a label check or a key read does not need it.
     * A plain function-pointer chain, safe at any load time. */
    pdb_tam_columns_install_hooks();

    /* Step 3d2: executor hooks that list the snapshots this backend's
     * running queries read under, which a store build's fold must not get
     * ahead of.  A plain function-pointer chain, safe at any load time. */
    graph_store_install_snapshot_hooks();

    /* Step 3e: the planner hook that reads one key of a node's properties
     * from its column instead of the assembled container. */
    pdb_tam_keys_install_hooks();

    /* Step 4: the mapped-graph bulk-load settings, defined in
     * mapped_graph_register.c and registered at any load. */
    pdb_register_mapped_graph_gucs();

    /* Step 5: the WAL-apply background worker.
     *
     * Its settings include PGC_POSTMASTER ones (slot_name, database), which
     * PostgreSQL 17 and later reject outside postmaster startup, so they are
     * defined only from shared_preload_libraries, like the worker itself.
     * Without preloading, the WAL-apply path cannot work anyway. */
    if (process_shared_preload_libraries_in_progress)
    {
        pdb_wal_apply_register_gucs();
        pdb_wal_apply_register_worker();
    }

    /* Step 6: the janitor, the background worker that builds the store
     * after writes.  It is registered only from shared_preload_libraries,
     * like the WAL-apply worker, because its database setting is
     * PGC_POSTMASTER. */
    if (process_shared_preload_libraries_in_progress)
    {
        pdb_csr_janitor_register_gucs();
        pdb_csr_janitor_register_worker();
    }

    /* Step 6b: the store flusher.  A commit waits only for the WAL flush,
     * and the flusher makes the store's journal durable behind it, before
     * any checkpoint passes it.  It is registered only from
     * shared_preload_libraries, because it must hold back checkpoints from
     * postmaster start. */
    if (process_shared_preload_libraries_in_progress)
    {
        pdb_store_flusher_register_gucs();
        pdb_store_flusher_register_worker();
    }

    /* Step 7: reserve the plexaridb prefix, after every step above has
     * defined its settings.  The add-on extensions define no settings of
     * their own: this library defines the names they read
     * (pdb_register_gucs). */
    pdb_reserve_guc_prefix();

    elog(LOG, "PlexariDB v%s initialized with resource limit GUCs", PLEXARIDB_VERSION_STRING);
}

/* The unload hook; it only logs. */
void
_PG_fini(void)
{
    elog(LOG, "PlexariDB v%s shutting down", PLEXARIDB_VERSION_STRING);
}

/*
 * pdb_extension_namespace — the schema pg_extension records for this
 * extension, or InvalidOid when it is not installed in this database.
 *
 * Every relation the engine opens by name from C resolves here and in no
 * other schema (pdb_relid).  A same-named table elsewhere must never be
 * read as the graph: `public` is writable by the database owner and by any
 * role granted CREATE on it, and a build
 * that read an empty public.pdb_nodes would empty the node table, whose
 * rows live only in the store.  The answer is cached per backend for the
 * per-row callers (the edge id sequence on every insert); any change to a
 * namespace drops the cache, and the extension's schema is fixed by its
 * control file.
 */
static Oid  pdb_ext_nsp = InvalidOid;
static bool pdb_ext_nsp_watched = false;

static void
pdb_ext_nsp_inval(Datum arg, int cacheid, uint32 hashvalue)
{
    pdb_ext_nsp = InvalidOid;
}

Oid
pdb_extension_namespace(void)
{
    Relation    rel;
    ScanKeyData key;
    SysScanDesc scan;
    HeapTuple   tup;

    if (OidIsValid(pdb_ext_nsp))
        return pdb_ext_nsp;
    if (!pdb_ext_nsp_watched)
    {
        CacheRegisterSyscacheCallback(NAMESPACEOID, pdb_ext_nsp_inval, (Datum) 0);
        pdb_ext_nsp_watched = true;
    }
    rel = table_open(ExtensionRelationId, AccessShareLock);
    ScanKeyInit(&key, Anum_pg_extension_extname, BTEqualStrategyNumber,
                F_NAMEEQ, CStringGetDatum("plexaridb"));
    scan = systable_beginscan(rel, ExtensionNameIndexId, true, NULL, 1, &key);
    tup = systable_getnext(scan);
    if (HeapTupleIsValid(tup))
        pdb_ext_nsp = ((Form_pg_extension) GETSTRUCT(tup))->extnamespace;
    systable_endscan(scan);
    table_close(rel, AccessShareLock);
    return pdb_ext_nsp;
}

/* Return the OID of the extension's relation with this name, or InvalidOid
 * when it is missing. */
Oid
pdb_relid(const char *relname)
{
    Oid nsp = pdb_extension_namespace();

    return OidIsValid(nsp) ? get_relname_relid(relname, nsp) : InvalidOid;
}

/*
 * pdb_rel_owner — the owner of one of the extension's own tables, or
 * InvalidOid when the table is not there.  Internal reads that a tenant's
 * query needs but the tenant grant withholds (the count store's statistics
 * for the planner, the graph registry for the session's own graph) run as
 * this role.
 */
Oid
pdb_rel_owner(const char *relname)
{
    Oid         relid = pdb_relid(relname);
    Oid         owner = InvalidOid;
    HeapTuple   tup;

    if (!OidIsValid(relid))
        return InvalidOid;
    tup = SearchSysCache1(RELOID, ObjectIdGetDatum(relid));
    if (HeapTupleIsValid(tup))
    {
        owner = ((Form_pg_class) GETSTRUCT(tup))->relowner;
        ReleaseSysCache(tup);
    }
    return owner;
}

/* Ensure search_path includes the extension's schema so SPI queries
 * with unqualified table names (pdb_nodes, pdb_edges, etc.) resolve
 * correctly when the extension is installed in a non-public schema.
 *
 * pg_catalog stays ahead of public: an operator or function a role
 * created in public must never shadow the catalog's.  A function whose
 * SQL declaration pins search_path does not call this -- it would undo
 * the pin for the rest of the call (scripts/check-spi-search-path.sh).
 *
 * Call this after SPI_connect() in any function that runs SPI queries. */
void
pdb_ensure_schema_path(void)
{
    Oid         nsp = pdb_extension_namespace();
    const char *schema = OidIsValid(nsp) ? get_namespace_name(nsp) : NULL;

    if (schema != NULL && strcmp(schema, "public") != 0)
    {
        StringInfoData cmd;
        initStringInfo(&cmd);
        appendStringInfo(&cmd,
            "SET LOCAL search_path = %s, pg_catalog, public",
            quote_identifier(schema));
        SPI_execute(cmd.data, false, 0);
        pfree(cmd.data);
    }
}

/* Disable parallel workers for SPI queries that use nextval().
 *
 * PostgreSQL's parallel query executor cannot call nextval() — it raises
 * "ERROR: cannot execute nextval() during a parallel operation".  PlexariDB's
 * Cypher CREATE/MERGE and batch-import paths embed nextval('pdb_*_id_seq')
 * inside SPI-executed INSERT statements.  If the planner chooses a parallel
 * plan (e.g. for INSERT...SELECT on large temp tables), the nextval call
 * inside a parallel worker would fail.
 *
 * SET LOCAL scopes the change to the current transaction, so normal parallel
 * query behavior is restored after the Cypher/import call returns.
 *
 * Inspired by: agensgraph#628 */
void
pdb_disable_parallel_for_nextval(void)
{
    if (max_parallel_workers_per_gather == 0)
        return;
    (void) set_config_option("max_parallel_workers_per_gather", "0",
                             superuser() ? PGC_SUSET : PGC_USERSET, PGC_S_SESSION,
                             GUC_ACTION_LOCAL, true, 0, false);
}
