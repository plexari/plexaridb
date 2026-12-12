/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_merge_lock.h - The lock every MERGE takes before it looks for its
 * pattern, and the check that keeps it from creating a duplicate under a
 * transaction snapshot.
 *
 * Every MERGE path -- Cypher's node and relationship branches, and
 * apoc.merge.node / apoc.merge.relationship through the SQL wrappers --
 * describes its pattern in a CypherMergeLockDesc and calls
 * cypher_merge_lock() before matching, and cypher_merge_creating() before
 * it creates.  scripts/check-merge-lock.sh holds every path to them.
 */

#ifndef CYPHER_MERGE_LOCK_H
#define CYPHER_MERGE_LOCK_H

#include "postgres.h"

typedef enum CypherMergeLockKind
{
    CYPHER_MERGE_LOCK_NODE = 1,
    CYPHER_MERGE_LOCK_RELATIONSHIP = 2
} CypherMergeLockKind;

/*
 * A MERGE pattern, canonical whatever its spelling: the labels in any order
 * and repetition, the relationship's endpoints either way round (so ->, <-
 * and the undirected form are one pattern), the properties by jsonb
 * equality (key order free, 1 = 1.0, an empty map the same as none).
 */
typedef struct CypherMergeLockDesc
{
    CypherMergeLockKind kind;
    int32       graph_id;
    /* a node's labels */
    int         label_count;
    const char *const *labels;
    /* a relationship's type and endpoints */
    const char *rel_type;
    int64       start_id;
    int64       end_id;
    /* the pattern's properties (a jsonb Datum), or (Datum) 0 */
    Datum       properties;
    /* the session's plexaridb.tenant_id when the statement began, or NULL
     * when it has none: a tenant's MERGE matches and creates only rows
     * tagged for it, so tenants lock apart (cypher_merge_lock.c) */
    const char *tenant;
} CypherMergeLockDesc;

/* Take the pattern's lock for the rest of the transaction; true when it
 * had to wait for another transaction. */
extern bool cypher_merge_lock(const CypherMergeLockDesc *d);

/* Take every pattern's lock, in one sorted order, before the first row:
 * two statements over the same patterns in different orders do not
 * deadlock each other.  Each row still calls cypher_merge_lock().  The
 * patterns of one call are one session's: one tenant, or none. */
extern void cypher_merge_lock_all(const CypherMergeLockDesc *descs, int n);

/* The MERGE found nothing and is about to create the pattern: under a
 * transaction snapshot, raise a serialization failure if another
 * transaction created it after the snapshot was taken; then remember the
 * creation for the transaction's commit.  The lock must be held. */
extern void cypher_merge_creating(const CypherMergeLockDesc *d);

/* The pattern's key, the one its lock is taken on: two patterns the match
 * holds equal (the same labels in any order, property maps equal as jsonb
 * values, so 1 and 1.0 alike) have the same key.  Different patterns may
 * share one. */
extern uint64 cypher_merge_lock_pattern_key(const CypherMergeLockDesc *d);

/* Shared memory, from _PG_init under shared_preload_libraries. */
extern void cypher_merge_lock_register_shmem_hooks(void);

#endif                          /* CYPHER_MERGE_LOCK_H */
