/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * projection_store.h — named graph projections kept in files
 *
 * A projection is a CSR (compressed sparse row) file that any backend can
 * mmap, one per (database,
 * creator, name): a projection belongs to the role that built it.  Each is
 * a single file, mode 0600,
 *   <projection_dir>/plexaridb_projection_<dboid>_<creator oid>_<name>.bin
 * written atomically via tmp-file, fsync and rename(2).  projection_dir defaults to
 * plexaridb_projections under the data directory.
 *
 * Only its creator may use a projection.  A name resolves to the caller's own
 * projection only; to any other role, a member or a superuser included, it
 * does not exist: every accessor below answers as for a missing name, so
 * probing a name reveals nothing about another role's projections.  Another
 * role reads it as its creator (SET ROLE).  A superuser's list shows every
 * role's, for maintenance.
 *
 * A backend detects a rebuild through a shared-memory registry slot per
 * projection, whose generation counter a rebuild or a drop increments.
 */
#ifndef PLEXARIDB_PROJECTION_STORE_H
#define PLEXARIDB_PROJECTION_STORE_H

#include "postgres.h"

#define PROJECTION_NAME_MAX     64
#define PROJECTION_FILE_MAGIC   0x004A5250   /* "PRJ\0" */
#define PROJECTION_FILE_VERSION                                                                    \
    7 /* the file ends in a trailer                                                                \
       * (pdb_file_trailer.h) that                                                                 \
       * repeats the header's build                                                                \
       * id, node ids are int64, the                                                               \
       * header names the creator and                                                              \
       * the database and role                                                                     \
       * lifetimes it was built in, and                                                            \
       * int64 and float8 sections are                                                             \
       * naturally aligned */

/* Header flags. */
#define PROJECTION_FLAG_HAS_WEIGHTS  0x1
#define PROJECTION_FLAG_SORTED_RUNS  0x2   /* every node's forward and reverse
                                            * run ascends by neighbor index
                                            * (the build sorts them; a file
                                            * without the flag promises
                                            * nothing about their order) */

/*
 * The file header, 64 bytes with explicit padding.  A reader refuses a file
 * of any other version, and the projection must then be rebuilt: there is
 * no on-disk migration, because projections are a rebuildable cache, never
 * durable state.
 *
 * The file name holds the database's and the creator's OIDs, and an OID is
 * used again once its database or role is dropped.  So the header also
 * names the lifetime it was built in: the database's OID, and the raw xmin
 * of the database's pg_database row and of the creator's pg_authid row
 * when the file was built.  A reader whose database or creator has another
 * row -- a new database or role that got a dropped one's OID -- refuses the
 * file.  A command that rewrites either row (ALTER DATABASE ... RENAME,
 * OWNER or a connection setting; ALTER ROLE) gives it a new xmin too, and
 * retires the projections built before it: they must be built again.
 */
typedef struct ProjectionHeader
{
    uint32  magic;          /* PROJECTION_FILE_MAGIC */
    uint32  version;        /* PROJECTION_FILE_VERSION */
    int32   node_count;     /* number of nodes */
    int32   reserved1;      /* alignment padding */
    int64   edge_count;     /* directed edges (forward only) */
    uint32  flags;          /* see PROJECTION_FLAG_* */
    uint32  reserved2;      /* alignment padding */
    int64   created_at;     /* TimestampTz */
    Oid     creator;        /* the role that built it; 0 = no role's */
    uint32  reserved3;      /* zero */
    Oid     database;       /* the database it was built in */
    uint32  database_xmin;  /* raw xmin of that database's pg_database row */
    uint32  creator_xmin;   /* raw xmin of the creator's pg_authid row; 0
                             * when the creator is 0 */
    uint32 build_id;        /* this build's id; the trailer holds it too */
} ProjectionHeader;

/* The functions other files call ---------------------------------------- */

/*
 * Build a projection from pdb_nodes and pdb_edges.  config is a jsonb or
 * NULL, and may name {node_types: 'X', edge_types: 'Y'}.
 *
 * The build writes a temporary file and renames it over the live path, so
 * a reader sees the old file or the new one.  Concurrent builds of the same
 * name race, and the last rename wins.
 *
 * Returns true on success and false when no nodes matched.  Raises an
 * error on an SPI or file failure.
 */
extern bool projection_store_build(const char *name, void *config_jsonb);

/* Drop the caller's projection by that name (as it resolves).  Returns true
 * if a file was deleted, false if there was nothing the caller may drop. */
extern bool projection_store_drop(const char *name);

/* Return whether the name resolves to the caller's own projection. */
extern bool projection_store_exists(const char *name);

/* Accessors over a mapping cached per backend.  The first call maps the
 * file; later calls reuse the mapping while the registry slot's generation
 * is unchanged (or, for a projection read without a slot, while the file is
 * the same unchanged file).  They return 0 or NULL when the projection does
 * not exist. */
extern int32   projection_store_node_count(const char *name);
extern int64   projection_store_edge_count(const char *name);
extern int64  *projection_store_get_all_nodes(const char *name, int32 *count);
extern int64  *projection_store_get_neighbors(const char *name, int64 node_id, int32 *count);

/*
 * A handle on a projection's CSR arrays, for the algorithm wrappers.  The
 * pointers point into the backend's mapping of the file: the caller must
 * not free them, and must not use them after the projection is dropped or
 * rebuilt.
 *
 * Every neighbors array holds dense indices, 0 to node_count - 1; node_ids
 * maps an index back to its node id.
 *
 * fwd_weights and rev_weights are NULL when the projection was built
 * without weights (PROJECTION_FLAG_HAS_WEIGHTS unset).  An algorithm that
 * needs weights must raise an error then.
 */
typedef struct ProjectionCSR
{
    int32         node_count;
    int64         edge_count;
    uint32        flags;
    const int64  *node_ids;       /* node_count entries */
    const int64  *fwd_offsets;    /* node_count + 1 */
    const int32  *fwd_neighbors;  /* edge_count, dense indices */
    const float8 *fwd_weights;    /* edge_count or NULL */
    const int64  *rev_offsets;    /* node_count + 1 */
    const int32  *rev_neighbors;  /* edge_count, dense indices */
    const float8 *rev_weights;    /* edge_count or NULL */
    int64         file_size;      /* bytes of the file these point into */
} ProjectionCSR;

/* Fill a handle.  Returns true when the projection exists.  The
 * handle's pointers stay valid until the transaction ends.  Everything a
 * caller needs of the projection after this comes from the handle: a
 * second lookup by name may find a rebuilt file. */
extern bool projection_store_get_csr(const char *name, ProjectionCSR *out);

/* Return a node id's dense index in a handle projection_store_get_csr
 * filled, or -1 when the node is not in the projection. */
extern int32 projection_csr_idx_of(const ProjectionCSR *csr, int64 node_id);

/* One projection's statistics, for the pdb_projection_list set-returning
 * function. */
typedef struct ProjectionStoreStats
{
    char    name[PROJECTION_NAME_MAX];
    int32   node_count;
    int64   edge_count;
    int64   file_size;
    int64   created_at;
} ProjectionStoreStats;

/* Fill *out.  Returns false when the projection does not exist. */
extern bool projection_store_stats(const char *name, ProjectionStoreStats *out);

/* List the projections of the current database the caller may list, as a
 * palloc'd array with *count set; NULL when there are none. */
extern ProjectionStoreStats *projection_store_list(int *count);


/* ============================================================================
 * The shared-memory projection registry
 *
 * Each (database, creator, name) gets one registry slot in shared memory.
 * A backend reads the slot's atomic `generation` on every lookup to
 * detect a rebuild, which costs less than a stat() call.  The registry
 * also answers "exists" and "list" without a directory scan.
 *
 * The slot count is fixed at server start by plexaridb.projection_slots
 * (default 32), and those slots form one pool shared by every database,
 * searched linearly, which suits the small counts expected.
 *
 * ============================================================================ */

/* Register the projection store's settings and its shared-memory hooks.
 * Called from _PG_init. */
extern void projection_store_register_shmem_hooks(void);

/* Reclaim slots whose files no longer exist, after a database is dropped
 * or a file was deleted by hand.  Returns the number of slots reclaimed. */
extern int32 projection_store_reclaim_orphaned_slots(void);

/*
 * A database or role (classId DatabaseRelationId or AuthIdRelationId) is
 * dropped by the current transaction: its projection slots and files go
 * when the transaction commits, never when it, or the subtransaction that
 * dropped it, aborts.  Called from the object-access hook.
 */
extern void projection_store_note_drop(Oid classId, Oid objectId);

/*
 * A database or role was created with this OID: any slot or file that
 * already names the OID is a dropped one's leftover (a crash between a
 * drop's COMMIT and its release leaves them), and goes now.  Never raises
 * an error.  Called from the object-access hook.
 */
extern void projection_store_purge_new_oid(Oid classId, Oid objectId);

/*
 * The janitor launcher's backstop: free the slots of databases and roles
 * that no longer exist, and remove their files once they have been absent
 * at two calls in a row.  Must run inside a transaction; reads the shared
 * catalogs only, so it needs no database.  Returns the slots freed.
 */
extern int32 projection_store_reclaim_dead(void);

/* Forget what the last backstop pass found missing: a pass that was
 * skipped makes the next one a first pass again, not a second. */
extern void projection_store_reclaim_forget(void);

/*
 * pdb_write_property_to_nodes -- write one value per node (node_ids[i] gets
 * values[i]) into pdb_nodes.properties under property_name, as the .write
 * algorithm variants do; returns the number of nodes updated.  The name is
 * bound as a parameter, never spliced into the SQL text.
 */
typedef enum PdbWriteValueType
{
    PDB_WRITE_VAL_FLOAT8 = 0,
    PDB_WRITE_VAL_INT32 = 1,
    PDB_WRITE_VAL_INT64 = 2
} PdbWriteValueType;

extern int64 pdb_write_property_to_nodes(const int64 *node_ids, const void *values,
                                         PdbWriteValueType vtype, int count,
                                         const char *property_name);

#endif /* PLEXARIDB_PROJECTION_STORE_H */
