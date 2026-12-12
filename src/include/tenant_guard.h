/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * tenant_guard.h -- the checks that keep writes under plexaridb.tenant_id
 * inside the tenant
 *
 * The node trigger (tenant_guard.c) stamps and checks every node row; the
 * relationship guard (edge_tenant_guard.c) checks every relationship write's
 * endpoints; the store's access method calls pdb_tenant_store_backstop for
 * every node row and pdb_tenant_payload_backstop for every payload row it
 * writes; the owner's bulk tools call pdb_tenant_refuse_owner_tool, since
 * they write outside the triggers.  Under plexaridb.current_user_id with user
 * isolation on, the node creator trigger (tenant_guard.c) does the same for
 * creator_id.
 */
#ifndef PDB_TENANT_GUARD_H
#define PDB_TENANT_GUARD_H

#include "postgres.h"
#include "utils/jsonb.h"

extern char *plexaridb_tenant_id;
extern char *plexaridb_current_user_id;

/* A tenant is set for this session: plexaridb.tenant_id is not empty. */
static inline bool
pdb_tenant_active(void)
{
    return plexaridb_tenant_id != NULL && plexaridb_tenant_id[0] != '\0';
}

/* A user is set for this session: plexaridb.current_user_id is not empty. */
static inline bool
pdb_user_active(void)
{
    return plexaridb_current_user_id != NULL && plexaridb_current_user_id[0] != '\0';
}

/* Return whether props is an object whose tenant_id is the session's
 * tenant, as a JSON string. */
extern bool pdb_tenant_props_carry(Jsonb *props);

/* Return whether props is an object whose creator_id is the session's user,
 * as a JSON string; this is user isolation's rule for nodes.  Returns false
 * with no user set. */
extern bool pdb_user_props_own(Jsonb *props);

/* Return whether relationship edge_id belongs to the session's user: its
 * properties' creator_id, read from the store as the ->> operator renders
 * it (pdb_edge_creator_owns), equals the user.  Returns false with no user
 * set, or for a relationship with no creator_id.  fn names the caller in the
 * error raised when pdb_edge_payload is not the store's table. */
extern bool pdb_edge_creator_is_user(int64 edge_id, const char *fn);

/* Under a tenant, raise an error unless a node row about to reach the store
 * carries the tenant's tag.  `what` names the row in the message ("node").
 * It never adds the tag itself. */
extern void pdb_tenant_store_backstop(Datum props, bool isnull, const char *what);

/* Under a tenant, raise an error when a relationship's payload row about to
 * reach the store names a tenant_id other than the session's; a row with no
 * tenant_id passes.  A relationship belongs to the tenant through its
 * endpoints, which edge_tenant_guard.c checks. */
extern void pdb_tenant_payload_backstop(Datum props, bool isnull);

/* Under a tenant or a user, raise an error naming `tool`: an owner's tool
 * that writes outside the node triggers must not run under either. */
extern void pdb_tenant_refuse_owner_tool(const char *tool);

/*
 * Membership of a named graph under a tenant or a user (membership_guard.c).
 * When the node and relationship guards let a delete through, they record it
 * with pdb_membership_note_deleted: a membership row naming a node or
 * relationship that is gone may be removed only when this transaction
 * deleted it under the same setting's guard.  `user` picks the setting:
 * plexaridb.current_user_id when true, plexaridb.tenant_id when false.  When
 * that setting is unset, nothing is recorded.  A rolled-back subtransaction
 * takes its records with it.
 */
#define PDB_MEMBER_NODE 0
#define PDB_MEMBER_EDGE 1
extern void pdb_membership_note_deleted(int kind, int64 id, bool user);

/* Raise an error naming `tool` (pdb_create_graph, pdb_drop_graph) when a
 * tenant or a user is set: the graph catalog is written only without
 * either. */
extern void pdb_graph_catalog_refuse(const char *tool);

#endif                          /* PDB_TENANT_GUARD_H */
