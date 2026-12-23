/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * graph_constraints.h -- the checks the store's property primitives make.
 *
 * Every write to pdb_nodes, pdb_edges_topology and pdb_edge_payload is
 * checked by the statement triggers in graph_constraints.c.  The store's
 * primitives that stage a property version without writing a table
 * (pdb_node_props_write and _delete, pdb_edge_props_write and _delete)
 * call these first, with the properties the version will carry, and
 * CREATE CONSTRAINT checks the data that exists through
 * pdb_graph_constraints_check_existing.  A key read the store cannot answer
 * finds its node through a uniqueness constraint's keys
 * (pdb_graph_constraints_key_nodes).
 */
#ifndef PDB_GRAPH_CONSTRAINTS_H
#define PDB_GRAPH_CONSTRAINTS_H

#include "postgres.h"
#include "utils/jsonb.h"

extern void pdb_graph_constraints_check_node_id(int64 node_id, Jsonb *props);
extern void pdb_graph_constraints_check_edge_id(int64 edge_id, Jsonb *props);
extern void pdb_graph_constraints_check_existing(bool is_edge, const char *label);

/* Set by CREATE CONSTRAINT while it writes the catalog row, so that the
 * catalog's trigger leaves the keys to it.  A row written any other way comes
 * from a restore, and the trigger gives the nodes already there their keys. */
extern bool pdb_graph_constraint_creating;

/* Return whether any node uniqueness constraint exists.  A writer that
 * bypasses the triggers must not run while one does, because the triggers
 * maintain its keys. */
extern bool pdb_graph_constraints_any_keyed(void);

/* Return whether any node constraint, of any kind, label or graph, names
 * the property key. */
extern bool pdb_graph_constraints_node_prop_constrained(const char *key);

/* Return whether a node with the label must hold some property: an
 * existence constraint (IS NOT NULL) or a node key on it, in any graph. */
extern bool pdb_graph_constraints_label_requires(const char *label);

/*
 * The keyed node constraints, for the store's key section: the build keeps,
 * per constraint, the SHA-256 of each base node's key (the digest
 * pdb_node_unique_keys holds) by the constraint's name and a fingerprint of
 * its definition, so a constraint re-created under the same name finds no
 * section of its old definition.
 */
#define PDB_KEY_DIGEST_LEN 32         /* a key's SHA-256 */

typedef struct PdbKeyedNodeConstraint
{
    int         ci;             /* the handle pdb_graph_constraints_node_key_digest takes */
    const char *name;
    const char *label;
    int         graph_id;
    uint64      def;            /* the definition's fingerprint */
} PdbKeyedNodeConstraint;

extern int  pdb_graph_constraints_keyed_nodes(PdbKeyedNodeConstraint **out);
extern bool pdb_graph_constraints_keyed_applies(int ci, int graph_id, bool in_default);
extern bool pdb_graph_constraints_node_key_digest(int ci, Jsonb *props, uint8 *digest);

/* Find the default graph's nodes whose property `key` equals the value (a
 * string or an integer) from the keys of a uniqueness constraint or node key
 * of `label` on that one property, under the active snapshot.  Returns false
 * when the keys cannot answer (no such constraint, keys not known whole in
 * this snapshot, another graph, row security, a replica session,
 * plexaridb.constraint_key_lookup off), and the caller reads the label
 * instead. */
extern bool pdb_graph_constraints_key_nodes(int graph_id, const char *label,
                                            const char *key, bool is_str,
                                            const char *sval, int64 ival,
                                            int64 **ids_out, int *n_out);
/* The same for n values, each answered as one node: one_out[i] is the node
 * holding value i, 0 when none does, -1 when several do.  Returns false when
 * the keys cannot answer. */
extern bool pdb_graph_constraints_key_nodes_each(int graph_id, const char *label,
                                                 const char *key, int n,
                                                 const bool *is_str,
                                                 const char *const *sval,
                                                 const int64 *ival, int64 *one_out);

/*
 * A constraint whose keys live in the store (keys_in_store) claims each key
 * a write gives a node.  At commit the store hands over the node entries
 * other writers published since the first claim, with their transaction
 * ids (pdb_graph_constraints_key_claims_meet): a node among them that holds
 * a key this transaction claimed, and still holds it, refuses the commit.
 * pdb_graph_constraints_key_claims_recheck gives the same answer from the
 * store's current state, for when those entries are gone from the journal.
 */
extern void pdb_graph_constraints_key_claims_meet(const int64 *node_ids,
                                                  const TransactionId *xids, int n);
extern void pdb_graph_constraints_key_claims_recheck(void);

#endif /* PDB_GRAPH_CONSTRAINTS_H */
