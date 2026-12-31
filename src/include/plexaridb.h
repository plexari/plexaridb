/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * plexaridb.h — the extension's shared header: its settings, the graph
 * store's interface, the scoping and row-security helpers, and the
 * declarations of the SQL-callable C functions.
 */

#ifndef PLEXARIDB_H
#define PLEXARIDB_H

#include "postgres.h"
#include "miscadmin.h"

/* PostgreSQL 15 or later: the edge view (pdb_edges) and the APOC graph
 * views are security_invoker, so row security applies as the querying
 * role; on 14 a view runs as its owner and would bypass every edge
 * policy. */
#if PG_VERSION_NUM < 150000
#error "PlexariDB requires PostgreSQL 15 or later: its graph views are security_invoker"
#endif

#include "fmgr.h"
#include "storage/itemptr.h"   /* ItemPointerData, included by name: on
                                * PostgreSQL 15 the other headers do not pull
                                * it in, as they happen to on 16 and later */
#include "utils/builtins.h"
#include "utils/array.h"
#include "utils/jsonb.h"
#include "access/tableam.h"
#include "executor/executor.h"
#include "executor/spi.h"
#include "optimizer/planner.h"
#include "parser/parse_node.h"
#include "storage/lwlock.h"
#include "storage/shmem.h"
#include "access/htup_details.h"
#include "funcapi.h"
#include "catalog/pg_type.h"
#include "utils/lsyscache.h"

/* Shims across PostgreSQL versions.
 *
 * PostgreSQL 17 has no `tuplestore_donestoring()`, a no-op since 9.0 that
 * earlier versions kept for source compatibility.  Use
 * PDB_TUPLESTORE_DONESTORING() at every call site, never a raw call or a
 * private copy of the macro in a .c file, so that a future version
 * removing another function takes one edit here.
 */
#if PG_VERSION_NUM >= 170000
    #define PDB_TUPLESTORE_DONESTORING(ts) ((void)0)
#else
    #define PDB_TUPLESTORE_DONESTORING(ts) tuplestore_donestoring(ts)
#endif

/* PostgreSQL 17 has no ERRCODE_SNAPSHOT_TOO_OLD, which went with
 * old_snapshot_threshold.  The graph store raises its SQLSTATE (72000)
 * when a pinned base is out of the journal's reach, with the same code on
 * every version so a client retries the same way. */
#define PDB_ERRCODE_SNAPSHOT_TOO_OLD MAKE_SQLSTATE('7','2','0','0','0')

/*
 * An empty result from a set-returning C function in materialize mode,
 * returned before it has built its tuplestore (no input, too few nodes, a
 * NULL argument): it says it materialized and leaves no tuplestore, which
 * PostgreSQL reads as no rows.  A bare PG_RETURN_VOID() there is read as
 * one row of the function's result type built from a null pointer: for a
 * composite result the backend crashes.  scripts/check-c-null-args.sh
 * holds every early return of such a function to this.
 */
#define PDB_SRF_RETURN_EMPTY() \
    do { \
        ReturnSetInfo *pdb_srf_rsinfo_ = (ReturnSetInfo *) fcinfo->resultinfo; \
        \
        if (pdb_srf_rsinfo_ == NULL || !IsA(pdb_srf_rsinfo_, ReturnSetInfo)) \
            ereport(ERROR, \
                    (errcode(ERRCODE_FEATURE_NOT_SUPPORTED), \
                     errmsg("set-valued function called in context that cannot accept a set"))); \
        pdb_srf_rsinfo_->returnMode = SFRM_Materialize; \
        pdb_srf_rsinfo_->setResult = NULL; \
        return (Datum) 0; \
    } while (0)

/*
 * The version: the Makefile passes PLEXARIDB_VERSION_STRING from
 * plexaridb.control's default_version, its one definition, to the
 * extension and the Bolt server (scripts/check-version.sh holds both).
 * Builds outside the Makefile, such as the fuzz harnesses, get a marker.
 */
#ifndef PLEXARIDB_VERSION_STRING
#define PLEXARIDB_VERSION_STRING "unversioned"
#endif

/* Whether the build has SIMD instructions to use. */
#ifdef USE_AVX2
#include <immintrin.h>
#define PDB_HAS_SIMD 1
#elif defined(USE_NEON)
#include <arm_neon.h>
#define PDB_HAS_SIMD 1
#else
#define PDB_HAS_SIMD 0
#endif

/* The extension's settings. */
extern int plexaridb_edge_type_quota;   /* new relationship types per registrant */
extern int plexaridb_identity_worker_wait; /* ms the identity step waits for a worker slot */
extern int plexaridb_debug_row_hash_bits;

/* The Cypher engine's settings. */
extern int plexaridb_cypher_max_expansion_depth;
extern int plexaridb_cypher_max_frontier_size;
extern int plexaridb_cypher_plan_cache_size;
extern int plexaridb_expand_plan_cache_size;
extern char *plexaridb_expand_force_path;
extern bool  plexaridb_expand_csr_topology;
extern bool  plexaridb_log_expand_sql;

/* The executor's memory budget (graph_analytics.c): plexaridb.max_memory_mb
 * when set, or the documented automatic figure when it is 0. */
extern int32 pdb_effective_memory_budget_mb(void);
extern char *plexaridb_expand_use_graph_reader;
extern bool  plexaridb_expand_top_down_sort_limit;
extern bool  plexaridb_varexpand_csr_friends;
extern bool  plexaridb_sort_distinct_cut;
extern bool  plexaridb_snapshot_graph;
extern int   plexaridb_leiden_parallel_workers;
extern bool  plexaridb_cypher_lit_normalize;
extern bool  plexaridb_in_list_memo;      /* IN over 16 or more scalars from sorted canonical keys */
extern int plexaridb_cypher_plan_cache_max_mem_kb;
extern int plexaridb_cypher_max_result_rows;
extern int plexaridb_cypher_max_list_size;
extern int plexaridb_cypher_max_visited_nodes;
extern int plexaridb_cypher_dfs_spi_max_calls;
extern int plexaridb_cypher_max_datum_size_mb;
extern int plexaridb_auto_analyze_threshold;

/* Switches for the Cypher optimizer's rules. */
extern bool plexaridb_opt_predicate_pushdown;
extern bool plexaridb_opt_limit_pushdown;
extern bool plexaridb_opt_sort_pushdown;
extern bool plexaridb_opt_vector_search;
extern bool plexaridb_opt_sort_predicate_preservation;
extern bool plexaridb_opt_distinct_pushdown;
extern bool plexaridb_opt_skip_dst_props;
extern bool plexaridb_opt_late_materialization;
extern bool plexaridb_opt_filter_through_project;
extern bool plexaridb_opt_column_pruning;
extern bool plexaridb_opt_index_aware;
extern bool plexaridb_opt_selectivity_aware;
extern bool plexaridb_opt_dead_variable_elim;
extern bool plexaridb_opt_cartesian_reorder;
extern bool plexaridb_opt_path_inversion;      /* plan a var-length path from its anchored end */
extern bool plexaridb_opt_index_filter_pushdown;
extern bool plexaridb_opt_cross_project_pruning;
extern bool plexaridb_opt_predicate_simplification;
extern bool plexaridb_opt_lazy_or_filter;
extern bool plexaridb_opt_multihop_cost_hints;
extern bool plexaridb_opt_closure_split;
extern bool plexaridb_opt_partial_collapse;
extern bool plexaridb_opt_multihop_collapse;
extern bool plexaridb_opt_reverse_collapse;
extern bool plexaridb_exec_native_chain;
extern bool plexaridb_native_chain_key_prune;
extern bool plexaridb_native_chain_latest_prune;
extern bool plexaridb_opt_limit_early_stop;
extern bool plexaridb_opt_sortlimit_distinct;
extern bool plexaridb_opt_literal_structural_lookups;
extern bool plexaridb_opt_or_index_utilization;
extern bool plexaridb_opt_count_store_estimates;

/* Tracing a session's queries. */
extern bool plexaridb_enable_session_tracing;

/* The list of Cypher operations a session may run. */
extern char *plexaridb_allowed_operations;

extern void pdb_ensure_schema_path(void);
extern Oid  pdb_extension_namespace(void);
extern Oid  pdb_relid(const char *relname);

/*
 * A SQL function's direction argument (graphview.c).  'outgoing' or 'out',
 * 'incoming' or 'in', and 'both' are accepted in any letter case; the
 * answer is the canonical word in the form the caller compares against.
 * Any other value raises invalid_parameter_value naming the accepted
 * values.  Every C function that takes a direction reads it through these
 * (scripts/check-direction-args.sh).
 */
typedef enum PdbDirectionWords
{
    PDB_DIRECTION_WORDS_LONG,   /* 'outgoing', 'incoming', 'both' */
    PDB_DIRECTION_WORDS_SHORT   /* 'out', 'in', 'both' */
} PdbDirectionWords;

extern char *pdb_direction_cstring(const char *arg, PdbDirectionWords words);
extern char *pdb_direction_text(text *arg, PdbDirectionWords words);
extern Oid  pdb_rel_owner(const char *relname);

/* graph_rule_guard.c keeps rules off the tables the extension writes
 * through a data-modifying statement in WITH.  The object-access hook
 * (graph_store.c) calls the post_create and post_alter functions; the
 * write paths call the other two, which raise an error naming any rule
 * they find anyway. */
struct RelationData;
extern const char *const pdb_rule_refused_tables[];
extern void pdb_rule_guard_post_create(Oid ruleoid);
extern void pdb_rule_guard_post_alter(Oid relid);
extern void pdb_rule_guard_refuse_rel(struct RelationData *rel);
extern void pdb_graph_write_rules_check(void);
extern void pdb_disable_parallel_for_nextval(void);

/* The current graph, for a database that holds several graphs. */
extern char *plexaridb_current_graph;
extern int get_current_graph_id_nospi(void);
extern int get_current_graph_id(void);

/*
 * A function declared RETURNS [SETOF] record without OUT parameters takes
 * its row type from the caller's column definition list.  One that forms
 * its rows from values of its own types refuses any other list (ERROR):
 * read as another type, an int4 is a pointer, or a value of a type SQL
 * could not otherwise make.  check-record-result.sh holds every such
 * function to it.
 */
extern void pdb_require_record_result(struct TupleDescData *desc, const Oid *types,
                                      int ntypes, const char *fname);
/* Drop the per-statement read-scope cache (graph_store.c); called
 * whenever plexaridb.current_graph or the graph catalog changes. */
extern void graph_store_scope_invalidate(void);
/* Whether pdb_edges_topology is a heap table or the graph access method's
 * table: the overlay reader picks where it reads recent rows from by it. */
extern bool graph_store_topology_is_heap(void);

/*
 * Returns true when an algorithm can skip the join onto pdb_node_graphs and
 * pdb_edge_scope: the current graph is the default one and the catalog
 * holds only one graph.  The caller must be inside an SPI connection.  The
 * answer is cached, and creating or dropping a graph or changing
 * plexaridb.current_graph clears it.
 */
extern bool pdb_use_junction_fastpath(void);
extern bool pdb_single_default_graph(void);

/*
 * The writers' question, asked for a write in the default graph: does the
 * catalog, as the newest snapshot sees it, hold only the default graph, with no row ever written outside it?
 * Then a row of the default graph has no other membership, and deleting
 * it is deleting the row.  Read for every write, never from the readers'
 * cache: that one answers no after any invalidation, which is safe for a
 * read (it filters) but not for a write that would take the membership
 * route and record a departure (pdb_default_graph_departed).
 * The caller must be inside an SPI connection.
 */
extern bool pdb_default_graph_alone_for_write(void);

/*
 * Whether the database's departure marker (pdb_default_graph_partial) is
 * set, as the active snapshot sees it: 1 when some row was once written
 * outside the default graph, so the single-graph path is off for every
 * session until pdb_default_graph_rederive() finds none left; 0 when not;
 * -1 when it cannot be read.
 */
extern int pdb_default_graph_partial_recorded(void);
/* A delete that removes a row's membership of a graph registers the row
 * first (relation, id, and whether it leaves the default graph, which the
 * marker records).  The departure trigger and the membership-removal
 * guard skip a registered row.  After the collection the delete settles
 * each registered row.  A restricted session's row left outside the
 * default graph with no named graph holding it is refused.  Otherwise a
 * row that left the default graph and still exists outside it, or whose
 * state cannot be told, gets the marker (plexaridb.c). */
/* Each delete operation takes a token and passes it to its register,
 * settle and forget calls: a row registered by an enclosing operation is
 * left to that operation's settle. */
extern uint64 pdb_departure_owner(void);
extern void pdb_departure_register(Oid relid, int64 id, bool leaves_default,
                                   uint64 owner);
extern void pdb_departure_settle(Oid relid, int64 id, uint64 owner);
/* A registered row whose membership removal changed a row is marked
 * proven; the collection primitives collect only a proven row. */
extern void pdb_departure_prove(Oid relid, int64 id, int32 graph_id);
/* Whether a registered row is proven: a removal, the caller's own or one
 * nested inside its operation, changed a row. */
extern bool pdb_departure_proven(Oid relid, int64 id, uint64 owner, int32 graph_id);
/* A registered row whose removal changed nothing leaves the registry
 * unjudged. */
extern void pdb_departure_forget(Oid relid, int64 id, uint64 owner);

/*
 * The graph store's source tables (plexaridb.c), and whether the store may
 * not answer the caller: row security restricts it on one of them, or it
 * lacks SELECT on one.  Every store reader passes this gate.
 */
#define PDB_STORE_SOURCE_REL_COUNT 3
extern const char *const pdb_store_source_rels[PDB_STORE_SOURCE_REL_COUNT];
extern bool pdb_row_security_restricts(void);
/* After pdb_row_security_restricts answered true, returns whether a missing
 * privilege was the reason rather than row security. */
extern bool pdb_store_refused_for_privilege(void);
extern bool pdb_store_restricted_by_source(void);

/*
 * Does row security confine the caller on a graph table, other than
 * through FORCE on the table's owner?  Read from the catalog, so neither
 * FORCE on an owner nor the row_security setting moves it (plexaridb.c).
 */
extern bool pdb_row_security_confines(void);

/*
 * The row-security record's lock (plexaridb.c): while pdb_rls_record names
 * a policy, a row-security switch or a trigger the catalog lacks, as after
 * a logical restore, every role but a superuser is refused the graph.
 * pdb_rls_lock_refuse raises for an access-method entry point on rel.
 */
extern bool pdb_rls_lock_holds(void);
/* Whether the record names anything the catalog lacks, for any caller:
 * ANALYZE, which a superuser runs, gathers no value statistics then. */
extern bool pdb_rls_record_unmet_any(void);
extern void pdb_rls_lock_refuse(Relation rel, const char *what);

/*
 * Does the session run under an identity it switched to: a SET ROLE in
 * effect, or a session user other than the authenticated one?
 */
extern bool pdb_identity_switched(void);

/*
 * Run a query as the owner of `relname` (plexaridb.c), for the engine's own
 * reads of a catalog the tenant grant withholds, such as a graph's id by
 * its name or a user-defined function's body by its exact name.  What the
 * caller may see of the graph is never decided inside it.  It runs with
 * search_path pinned to pg_catalog, pg_temp, so the SQL names the
 * extension's relations through pdb_ext_qualified.
 */
extern char *pdb_ext_qualified(const char *relname);
/* Every switch to another role that runs SQL takes the pin before it and
 * restores it after: the SQL resolves names in pg_catalog, pg_temp only. */
extern int  pdb_owner_search_path_pin(void);
extern void pdb_owner_search_path_restore(int nest);
extern int pdb_read_as_owner(const char *relname, const char *sql, int nargs,
                             Oid *types, Datum *values, long count);
/* The source column a topology source's anchor reads under name
 * (mapped_graph_owner.c); *found is false when anchor is no anchor. */
extern AttrNumber pdb_mapped_anchor_attnum(Oid anchor, const char *name, bool *found);

/*
 * True while any input to the engine's scope is in force: the running Cypher
 * statement's scope (pdb_cypher_scope_in_force) or any of the session's
 * scope settings away from its default (tenant, user, allowed labels,
 * edge types and operations, the traversal mode, the ACL predicates).
 */
extern bool pdb_engine_scope_set(void);

/*
 * The confined session: an engine scope input in force
 * (pdb_engine_scope_set), or row security confining the role
 * (pdb_row_security_confines).  The session's data is a tenant's, so a
 * server file, which belongs to no tenant, is refused there (LOAD).
 */
extern bool pdb_session_confined(void);

/* The detail a refusal in a confined session carries. */
#define PDB_CONFINED_DETAIL \
    "The session is confined: a scoping setting is in force, or row " \
    "security confines the role."

/*
 * The restricted session: a confined session (pdb_session_confined), or a
 * switched identity (pdb_identity_switched).  It reaches no session state,
 * no SQL text and no shared catalog: a procedure CALL and the bridge run
 * only the functions the scope admits, pdb_sql and the SQL-text functions
 * refuse, a user procedure is refused without being read, and an
 * administrative command is refused or confined to the session
 * (cypher_plan_first_restricted).  Every such route asks this one test
 * (scripts/check-restricted-session.sh).
 */
extern bool pdb_session_restricted(void);

/* The detail every refusal in a restricted session carries. */
#define PDB_RESTRICTED_DETAIL \
    "The session is restricted: a scoping setting is in force, row " \
    "security confines the role, or the session runs under a switched " \
    "identity (SET ROLE, SET SESSION AUTHORIZATION)."

/*
 * Refuse a function that runs caller-supplied SQL text in a restricted
 * session: the text reads what it names, no scope reaches it, and it can
 * reach the session's state.  `fn` is the function's Cypher name.
 */
extern void pdb_refuse_sql_text_under_scope(const char *fn);

/*
 * Graph membership carried through a derived table that the SQL builder
 * scopes later:
 * an emitter that wraps pdb_edges (or pdb_csr_expand output) in a
 * subquery projects the row's default-graph membership under the name
 * pdb_scope_clause() expects, spelled here and nowhere else.
 * PDB_SCOPE_MEMBER_COL when the subquery joins pdb_edges under `alias`;
 * PDB_SCOPE_MEMBER_LOOKUP when it does not, keyed on the edge id
 * expression (a PK probe the planner drops when the column is unused).
 */
#define PDB_SCOPE_MEMBER_COL(alias) alias ".in_default"
#define PDB_SCOPE_MEMBER_LOOKUP(edge_id_expr) \
    "(SELECT _pdb_m.in_default FROM pdb_edges_topology _pdb_m " \
    "WHERE _pdb_m.edge_id = " edge_id_expr ") AS in_default"

/*
 * The edge payload join for a pdb_csr_expand derived table: the
 * properties live on pdb_edge_payload, joined under the alias `ep`;
 * PDB_EDGE_PROPS_COL is the properties column as the pdb_edges view
 * presents it ('{}' where there is no payload).  The membership bit is
 * PDB_SCOPE_MEMBER_LOOKUP's, as in the form without properties, rather than
 * a join to the topology, which would probe it for every edge whether a
 * scope clause read it or not.  Such a join would filter nothing:
 * pdb_csr_expand serves the statement's view of the topology, and refuses
 * where row security restricts the caller, so every edge it yields has its
 * topology row.
 */
#define PDB_EDGE_PAYLOAD_JOIN(edge_id_expr) \
    "LEFT JOIN pdb_edge_payload ep ON ep.edge_id = " edge_id_expr
#define PDB_EDGE_PROPS_COL "COALESCE(ep.properties, '{}'::jsonb) AS properties"
extern void pdb_invalidate_graph_fastpath(void);
/* Drop both the cached graph id and the cached answer of
 * pdb_use_junction_fastpath.  The plexaridb.current_graph assign hook (in
 * runtime/guc/) calls it when the user switches graphs; the state itself
 * stays in src/engine/storage/plexaridb.c. */
extern void pdb_invalidate_current_graph_cache(void);
/* Drop the transaction-scoped graph-catalog caches (plexaridb.c): at every
 * transaction end and on a relcache invalidation of pdb_graphs. */
extern void pdb_graph_catalog_caches_reset(void);
/* Resolve both caches at a Cypher statement's start, with SPI connected,
 * so nothing reads the catalog in the middle of the statement. */
extern void pdb_graph_catalog_refresh(void);
/* Register the store's transaction callback, which clears them. */
extern void graph_store_register_xact_callbacks(void);

/* Testing only: plexaridb.debug_store_pause = delete_row stops a Cypher
 * DELETE here before each node after its first (graph_store.c). */
extern void graph_store_debug_pause_delete_row(void);
/* Testing only: plexaridb.debug_store_pause = catalog_refreshed stops a
 * Cypher statement here, after pdb_graph_catalog_refresh (graph_store.c). */
extern void graph_store_debug_pause_catalog_refreshed(void);

/*
 * The graph-membership predicate builder.
 *
 * Which graphs a row belongs to is recorded in the junction tables
 * (pdb_node_graphs, pdb_edge_scope).  The pdb_nodes.graph_id and
 * pdb_edges.graph_id columns are write-only provenance (the row's creating
 * graph) and must never appear in a read predicate.  pdb_scope_clause is the
 * only code allowed to render "is this row in graph G?" as SQL; every
 * SQL-composing read path appends its scope predicate through it so all
 * paths answer membership identically.
 *
 * It appends either nothing, when the unfiltered scan is provably
 * equivalent (see pdb_use_junction_fastpath), or an AND-prefixed EXISTS
 * against the junction for the given alias.  Callers place the call
 * where an " AND <predicate>" is valid: after a JOIN ... ON condition
 * or after the first WHERE term.  The caller must be inside an SPI
 * connection.
 */
typedef enum PdbScopeKind
{
    PDB_SCOPE_NODE,    /* alias refers to pdb_nodes rows */
    PDB_SCOPE_EDGE     /* alias refers to pdb_edges rows */
} PdbScopeKind;

extern void pdb_scope_clause(StringInfo buf, const char *alias,
                             PdbScopeKind kind, int graph_id);

/*
 * The parameterized form for prepared-plan SQL: it always emits the
 * junction EXISTS with gid_expr (e.g. "$1") in place of the graph id, and
 * never leaves it out.  The caller chooses the variant: a plan whose text has
 * no membership predicate may only be executed while
 * pdb_use_junction_fastpath() holds, so prepared-plan sites cache the
 * elided and parameterized texts separately.
 */
extern void pdb_scope_clause_param(StringInfo buf, const char *alias,
                                   PdbScopeKind kind, const char *gid_expr);

/*
 * The JOIN form of pdb_scope_clause, for SQL builders that scope inside the
 * FROM clause.  It is equivalent under the junction's primary key, is left
 * out under the same pdb_use_junction_fastpath proof, and is emitted with a
 * leading space.
 */
extern void pdb_scope_join(StringInfo buf, const char *alias,
                           PdbScopeKind kind, int graph_id);

/*
 * The graph membership alone, without a graph projection's restriction
 * (below).  The Cypher engine's builders scope through these, so a Cypher
 * statement run while a restriction is set never inherits it.
 */
extern void pdb_scope_clause_membership(StringInfo buf, const char *alias,
                                        PdbScopeKind kind, int graph_id);

/*
 * A graph projection's restriction.  pdb_gds_run sets it around one
 * algorithm on a projection that is not the whole graph
 * (_pdb_gds_projection_enter / _pdb_gds_projection_leave).  While it is
 * set, pdb_scope_clause and pdb_scope_join also admit only the rows whose
 * node_id or edge_id the projection's node or edge table lists, and
 * pdb_gds_projection_in_force makes every store-answer gate decline,
 * because the store holds the whole graph and knows no projection.  The
 * gates only OR the flag into their own conditions; only the enter and
 * leave functions and the transaction callbacks assign it.
 */
extern bool pdb_gds_projection_in_force;

/*
 * True when a graph reader may leave its scope out entirely: the junction
 * fast path holds and no projection's restriction is set.  Graph readers
 * outside the Cypher engine ask this, never pdb_use_junction_fastpath().
 */
extern bool pdb_scope_elidable(void);

/*
 * The session's scope for a SQL-callable function that reads graph rows
 * outside a Cypher statement (the ACL helpers).  The scope is read from
 * the settings as a statement reads it (cypher_exec_context_init) and
 * rendered by the statement's builder (cypher_scope_clause), so a row is
 * visible here exactly when a Cypher statement run now would see it:
 *   - a node: in the current graph, its labels in plexaridb.allowed_labels,
 *     the tenant's and the custom node predicate holding;
 *   - an edge: in the current graph, its type in allowed_edge_types, the
 *     edge predicate holding, both endpoints visible nodes.
 * An unknown current graph, a malformed list, an unknown traversal mode or
 * a predicate that would escape its parentheses raises.  The caller holds
 * an SPI connection.
 *
 * cypher_session_scope_clause returns the AND-prefixed terms for `alias`,
 * a whole pdb_nodes or pdb_edges row, as pdb_scope_clause does.
 */
extern char *cypher_session_scope_clause(const char *alias, PdbScopeKind kind);

typedef struct PdbSessionScopeInfo
{
    bool        active;         /* any of the below: a row can be hidden */
    bool        tenant;         /* plexaridb.tenant_id */
    bool        node_predicate; /* the tenant's or acl_node_predicate */
    bool        edge_predicate; /* acl_edge_predicate */
    bool        labels;         /* allowed_labels */
    bool        edge_types;     /* allowed_edge_types */
    const char *mode;           /* acl_traversal_mode, parsed: filter, block, error */
} PdbSessionScopeInfo;

extern void cypher_session_scope_info(PdbSessionScopeInfo *info);

/*
 * The system field keys in an entity's jsonb at run time.  This is their
 * one definition: scripts/check-entity-identity.sh
 * fails the build when the quoted literals appear anywhere else, so no
 * code path can read or write system identity through an ad-hoc
 * user-namespace string.  The entity builders drop user properties
 * with these keys (system values win), and the write paths reject
 * them (see pdb_is_reserved_prop_key).
 */
#define PDB_KEY_SYS_ID     "_id"
#define PDB_KEY_SYS_LABELS "_labels"
#define PDB_KEY_SYS_TYPE   "_type"
#define PDB_KEY_SYS_START  "_start"
#define PDB_KEY_SYS_END    "_end"

extern bool pdb_is_reserved_prop_key(const char *key, int keylen);

/*
 * The engine's own keys: the reserved entity fields above, the executor's
 * markers (the marker on a node whose properties are read later, and a
 * path's wrapper), and
 * the names the SQL modules manage in a node's properties (the Neo4j
 * import's ids, the revision trigger's, uuids, TTLs, and every
 * _meta_<prop>).  Every lister of keys -- keys(), values(), properties(),
 * map projection {.*}, the Bolt property maps, the APOC map functions,
 * the SQL export and analysis listers -- hides exactly these, and no user
 * write may store one.  Every other key, `_`-prefixed or not, is a user
 * key.  This is the one definition of the set; SQL reads it through
 * pdb_engine_key() (scripts/check-engine-keys.sh).
 */
#define PDB_KEY_SYS_STUB   "_stub"
#define PDB_KEY_SYS_PATH   "_path"
#define PDB_KEY_META_PREFIX "_meta_"

static inline bool
pdb_is_engine_key(const char *key, int keylen)
{
    static const char *const names[] = {
        PDB_KEY_SYS_ID, PDB_KEY_SYS_LABELS, PDB_KEY_SYS_TYPE,
        PDB_KEY_SYS_START, PDB_KEY_SYS_END,
        PDB_KEY_SYS_STUB, PDB_KEY_SYS_PATH,
        "_neo4j_id", "_neo4j_labels", "_rev", "_updated_at", "_uuid",
        "_ttl_expires"
    };
    int         i;

    if (keylen <= 0 || key[0] != '_')
        return false;
    if (keylen >= (int) (sizeof(PDB_KEY_META_PREFIX) - 1) &&
        memcmp(key, PDB_KEY_META_PREFIX, sizeof(PDB_KEY_META_PREFIX) - 1) == 0)
        return true;
    for (i = 0; i < (int) lengthof(names); i++)
        if ((int) strlen(names[i]) == keylen && memcmp(key, names[i], keylen) == 0)
            return true;
    return false;
}

/* Raises an error when key (keylen bytes) is one of the engine's own keys,
 * for the user write that would store it; context names the clause. */
extern void pdb_reject_engine_key(const char *key, int keylen,
                                  const char *context);

/* Raises an error when a top-level key of props is one of the engine's own
 * keys (pdb_reject_engine_key).  Every user write of a property map calls
 * it; a read pattern refuses only the reserved fields
 * (pdb_reject_reserved_keys).  NULL and non-object datums pass. */
extern void pdb_reject_engine_keys(Datum props, const char *context);

/* Raises an error unless props (a jsonb datum, not NULL) is a JSON object:
 * a node's (is_node) or a relationship's properties are a map.  Reads only
 * the value's root header.  Every write of a properties value calls it
 * before the value is staged (scripts/check-props-object.sh). */
extern void pdb_props_require_object(Datum props, bool is_node);

/* Whether props (a jsonb datum, not NULL) is a JSON object, reading only
 * its root header. */
extern bool pdb_props_is_object(Datum props);

/* Raises an error when a top-level key of props is reserved.  context
 * names the operation for the message (e.g. "CREATE", "SET",
 * "MATCH pattern").  NULL and non-object datums pass. */
extern void pdb_reject_reserved_keys(Datum props, const char *context);

/* Report whether a jsonb object container's top-level values include a
 * null, and whether they include a list or a map, reading its entries
 * directly without an iterator.  Either output may be NULL; jc must be an
 * object. */
struct JsonbContainer;
extern void pdb_jsonb_object_values(const struct JsonbContainer *jc, bool *any_null,
                                    bool *any_container);

/* Return props without its top-level null values, since a property set to
 * null is not set.  NULL, non-objects and maps without a null come back
 * unchanged. */
extern Datum pdb_props_drop_nulls(Datum props);

/*
 * Cancelling an OpenMP parallel loop.  Its threads may not process interrupts
 * (PostgreSQL's handlers run on the main thread), but each can see that a
 * cancel or termination is pending and take no more work, and nothing in
 * the loop clears the flags.  After the loop, with its own malloc'd
 * buffers freed, the main thread calls pdb_omp_cancel_end, which raises
 * it: a loop that stopped early never returns its partial answer, even
 * where the cancel itself is held off.  check-omp-cancel.sh holds every
 * parallel loop to it.
 */
static inline bool
pdb_omp_cancel_seen(void)
{
    return QueryCancelPending || ProcDiePending;
}
extern void pdb_omp_cancel_end(void);

/* The load and unload hooks (plexaridb_init.c). */
extern void _PG_init(void);
extern void _PG_fini(void);

/* SQL-callable functions; their PG_FUNCTION_INFO_V1 lines are in the .c
 * files. */

/* Run an INSERT into pdb_nodes that absorbs a concurrent insert of the
 * same node id, with the effect of ON CONFLICT (node_id) DO NOTHING
 * (plexaridb.c). */
extern uint64 pdb_spi_insert_node_absorbing_duplicate(const char *sql, int nargs,
                                                      Oid *argtypes, Datum *values,
                                                      const char *nulls);
extern uint64 pdb_spi_insert_node_plan_absorbing_duplicate(SPIPlanPtr plan,
                                                           Datum *values,
                                                           const char *nulls);

/* Graph functions defined in plexaridb.c. */
extern Datum pdb_version(PG_FUNCTION_ARGS);
extern Datum pdb_create_node(PG_FUNCTION_ARGS);
extern Datum pdb_create_edge(PG_FUNCTION_ARGS);
extern Datum pdb_neighbors(PG_FUNCTION_ARGS);

/* The graph store: the memory-mapped adjacency files that let a traversal
 * run without SQL. */
extern void graph_store_register_shmem_hooks(void);
/* Whether this database has any file of its graph store; false in a copy
 * made with CREATE DATABASE ... TEMPLATE (graph_store.c). */
extern bool graph_store_files_present(void);
/* Raise "the graph store ... is missing" when there is no store file and
 * the counts say the database holds a graph. */
extern void graph_store_refuse_lost(void);
extern bool graph_store_is_loaded(void);
extern bool graph_store_is_stale(void);
extern bool graph_store_outgrown(void);
extern bool graph_store_is_fresh(void);
/* A committed transaction noted that a database's mapped graphs need a
 * refresh; the first reads and clears the note, the second sets it again
 * (graph_store.c). */
extern bool graph_store_mapped_graph_take_pending(void);
extern void graph_store_mapped_graph_note_again(void);
extern bool plexaridb_mapped_auto_refresh;
/* The background workers' refresh, each graph run as its owner
 * (mapped_graph_owner.c). */
extern bool pdb_mapped_refresh_isolated(int ngids, const int32 *gids);
extern int64 pdb_mapped_follow_as_owner(int32 graph_id, Oid source, const char *schema,
                                        const char *table, Datum pk);
/* A committed transaction declared a node index (graph_store.c); the janitor
 * builds it when plexaridb.csr_janitor_build_indexes is on. */
extern bool graph_store_index_take_pending(void);
extern void graph_store_index_note_again(void);
extern bool plexaridb_csr_janitor_build_indexes;
/* Whether the mapped base alone answers for the caller's snapshot
 * (graph_store.c). */
extern bool graph_store_answers_snapshot(void);
/*
 * The base plus the changes the caller's snapshot sees, for a whole-graph
 * reader that the base alone does not answer; NULL when the reader's SQL
 * path must answer instead (graph_store.c).  A reader that takes one reads
 * everything through it.
 */
typedef struct GsSnapshotGraph GsSnapshotGraph;
extern const GsSnapshotGraph *graph_store_snapshot_graph(void);
extern int32  graph_store_sg_node_count(const GsSnapshotGraph *g);
extern int64  graph_store_sg_total_neighbors(const GsSnapshotGraph *g);
extern int64 *graph_store_sg_all_nodes(const GsSnapshotGraph *g, int32 *count);
extern int64 *graph_store_sg_neighbors(const GsSnapshotGraph *g, int64 node_id,
                                       int8 want_dir, int32 *count);
extern int64 *graph_store_sg_typed_neighbors(const GsSnapshotGraph *g, int64 node_id,
                                             const int16 *type_ids, int type_count,
                                             int32 *count);
extern void **graph_store_sg_view_slot(GsSnapshotGraph *g);
/* The index space of a computation over raw arrays, and the ids at those
 * indices with dead nodes left out; with g NULL, the base's. */
extern int32  graph_store_sg_index_count(const GsSnapshotGraph *g);
extern int64 *graph_store_sg_index_ids(const GsSnapshotGraph *g, double *scores, int32 *count);
extern bool graph_store_reload(void);
extern int64 graph_store_dropped_count(void);
extern void graph_store_refuse_waiting_nodes(Snapshot snapshot, bool hold, const char *refusal);
extern int64 graph_store_max_node_id(void);
extern bool graph_store_ensure_loaded(void);
extern void graph_store_invalidate(void);
/* Drop this backend's mapping and keep the delta, which holds every
 * committed write since the base (graph_store.c). */
extern void graph_store_release(void);
/* The BEFORE TRUNCATE trigger on the store's tables: a TRUNCATE of the
 * nodes empties the relationships' tables too, which it holds first, as
 * a CASCADE would (graph_store.c). */
struct RelationData;
extern void graph_store_truncate_hold_tables(struct RelationData *rel);
/* A parallel leader whose base is older than a TRUNCATE raises a
 * serialization failure (40001) before it names that base for its workers
 * (graph_store.c). */
extern void graph_store_refuse_behind_truncate(void);

/* The subtransaction that gave a relation a new relation file in this
 * transaction (a TRUNCATE, a rewrite), else InvalidSubTransactionId. */
#if PG_VERSION_NUM >= 160000
#define PDB_REL_NEW_FILE_SUBID(r) ((r)->rd_newRelfilelocatorSubid)
#else
#define PDB_REL_NEW_FILE_SUBID(r) ((r)->rd_newRelfilenodeSubid)
#endif
extern int64 *graph_store_get_neighbors(int64 node_id, int32 *count);
extern int64 *graph_store_get_directed_neighbors(int64 node_id, int8 want_dir, int32 *count);
extern int64 *graph_store_get_typed_neighbors(int64 node_id, const int16 *type_ids, int type_count, int32 *count);
extern bool   graph_store_get_raw_neighbors(int64 node_id, int64 **out_neighbors, int16 **out_types, int32 *out_count);
extern bool   graph_store_get_raw_neighbors_full(int64 node_id, int64 **out_neighbors, int16 **out_types, int64 **out_edge_ids, int8 **out_dirs, int32 *out_count, int64 *out_base_index);
extern int32  graph_store_run_containing(int64 global_index, int64 *out_run_base, int32 *out_run_count);
extern int64  graph_store_node_id_at(int32 idx);
extern bool   graph_store_entry_at(int64 global_index, int64 *out_from, int64 *out_to, int16 *out_type, int64 *out_edge_id, int8 *out_dir);
extern bool   graph_store_get_neighbor_run(int64 node_id, int64 **out_neighbors, int16 **out_types, int64 **out_edge_ids, int8 **out_dirs, int32 *out_count, int64 *out_base_index);
extern bool   graph_store_get_neighbor_run_viewed(int64 node_id, int64 **out_neighbors, int16 **out_types, int64 **out_edge_ids, int8 **out_dirs, int32 *out_count, int64 *out_base_index);
extern int16  graph_store_get_edge_type_id(const char *type_name);
extern bool   graph_store_node_label_elidable(const char *label, int16 *type_id);
/* Hot-property columns: a property the store keeps as a typed column.  The
 * sentinel stands for a value that was null, missing or not a number at
 * build time; it never matches a range or an equality, just as the SQL
 * builders' jsonb_typeof guard rejects such a value. */
#define PDB_HOT_PROP_SENTINEL ((int64) INT64_MIN)
/* A hot column is one node type's int64 column.  It covers [first,
 * first + count) of the sorted node index, the type's own range, so a
 * reader must go through pdb_hotcol_at rather than index it by node index.
 * An index out of range and a null both read as the sentinel. */
typedef struct PdbHotCol
{
    const int64 *vals;          /* dense over the type's range */
    const uint8 *nulls;         /* packed null bitmap; NULL = none null */
    int32        first;         /* the node index vals[0] belongs to */
    int32        count;         /* indices covered */
} PdbHotCol;

static inline int64
pdb_hotcol_at(const PdbHotCol *c, int32 idx)
{
    int32 off;

    if (c == NULL || c->vals == NULL)
        return PDB_HOT_PROP_SENTINEL;
    off = idx - c->first;
    if (off < 0 || off >= c->count)
        return PDB_HOT_PROP_SENTINEL;
    if (c->nulls != NULL && (c->nulls[off >> 3] & (1 << (off & 7))))
        return PDB_HOT_PROP_SENTINEL;
    return c->vals[off];
}

extern int    graph_store_hot_prop_lookup(const char *key, int16 ntype_id);
extern bool   graph_store_hot_prop_col(int slot, PdbHotCol *out);
extern bool   graph_store_hot_prop_unique(int slot);
extern int64  graph_store_hot_prop_built_epoch(void);
extern int    graph_store_hot_eprop_lookup(const char *key, int16 etype_id);
extern bool   graph_store_hot_eprop_pairs(int slot, const int64 **eids, const int64 **vals, int64 *n);
extern void   graph_store_record_csr_topo_hit(void);
extern void   graph_store_record_csr_topk_hit(void);
extern void   graph_store_record_label_elision(void);
extern void   graph_store_record_anchored_hop(void);
extern void   graph_store_record_closure_split(void);
extern void   graph_store_record_partial_collapse(void);
extern void   graph_store_record_reverse_collapse(void);
extern void   graph_store_record_native_chain(void);
extern void   graph_store_record_native_topk(void);
extern void   graph_store_record_degree_two_hop(void);
extern int16  graph_store_node_type_id_by_name(const char *name);
/* Typed runs: the (type, direction) sub-range of a node's run, when the
 * loaded store's runs are sorted that way and plexaridb.csr_typed_runs
 * allows it; and the counter of entries scanned. */
extern bool   graph_store_typed_run_range(int64 base, int32 count, int16 type,
                                          int8 dir, int32 *lo, int32 *hi);
extern bool   graph_store_typed_runs_flag(void);
extern void   graph_store_record_csr_scans(int64 n);
extern bool   plexaridb_csr_typed_runs;
extern bool   plexaridb_scan_topk_index;   /* ORDER BY ... LIMIT k from the store's sorted pairs */
extern bool   plexaridb_count_store_paths; /* counts from the store, no rows built */
extern bool   plexaridb_count_frontier_record_filter; /* frontier count tests each destination's node */
extern bool   plexaridb_count_match_pushdown; /* a count over one hop from one SQL join */
extern bool   plexaridb_sort_limit_pushdown;  /* ORDER BY ... LIMIT k over an expand by a top-k fetch */
extern bool   plexaridb_count_scan_sql;  /* a count over a scan as one SQL COUNT(*), no rows */
extern bool   plexaridb_dst_grouped_pushdown;  /* a count grouped by a hop's end from one SQL join, no rows */
extern bool   plexaridb_topn_degree_pushdown;  /* the top-k degree count as one SQL GROUP BY LIMIT */
extern bool   plexaridb_gai_hub_aggregate;  /* a hub-rooted multi-hop count(DISTINCT) by a store walk */
extern bool   plexaridb_aggregate_tree_pushdown;  /* an aggregate over sibling hops from one node as one SQL join */
extern bool   plexaridb_scan_expand_fusion;  /* a scan and its hop in one SQL join */
extern bool   plexaridb_anchored_expand_sql;  /* a hop walked back from a small anchor set in SQL */
extern bool   plexaridb_expand_gai;  /* one hop from the store's runs, no SQL */
extern bool   plexaridb_shortest_csr;  /* shortest paths from the store's runs */
extern bool   plexaridb_varexpand_store_neighbors;  /* a variable-length walk's neighbors from the store, no SQL per node */
extern bool   plexaridb_subq_pair_probe;  /* EXISTS over a bound pair from the store or a cached probe */
extern bool   plexaridb_aggregate_pushdown;   /* a grouped count over one hop from SQL */
extern bool   plexaridb_push_edge_quantifier; /* edge quantifier pushdown */
extern int    plexaridb_malloc_trim_threshold_mb; /* glibc allocator policy */
extern int    plexaridb_malloc_top_pad_mb;
extern int    plexaridb_malloc_mmap_threshold_mb;
extern void   graph_store_record_edge_quant_decided(int64 rows);
extern void   graph_store_record_trail_tid_fetch(int64 edges);
extern bool   graph_store_heap_tids_fresh_now(void);
extern bool   plexaridb_trail_fetch_by_tid; /* trail emitter fetches edges by heap TID */
extern bool   plexaridb_edge_jsonb_direct;  /* edge JSONB written in its binary layout */
extern bool   plexaridb_node_jsonb_direct;  /* node JSONB written in its binary layout */
extern bool   plexaridb_row_jsonb_direct;   /* result rows written in their binary layout */
extern bool   plexaridb_node_changed_keys;  /* a node version records which property keys it changed */
extern bool   plexaridb_delta_index_tail;   /* the delta index's newest entries kept apart until enough to merge */
extern bool   plexaridb_jsonb_direct_verify; /* every direct build compared with the general arm */
extern bool   plexaridb_verify_slot_merge;   /* a Cartesian merge refuses two bindings in one slot */
extern bool   plexaridb_scan_probe;         /* labeled scan: bounded label probe picks the plan */
extern int    plexaridb_scan_probe_max_label_rows;
extern int    plexaridb_scan_probe_min_hit_pct;
extern bool   plexaridb_native_edge_verdicts; /* sole-reader quantifier decided from the hot pairs */
extern bool   plexaridb_count_distinct_dst_in_emitter; /* count(DISTINCT dst) from the emitter's ordinals */
extern void   graph_store_record_count_dst_in_emitter(int64 dsts);
extern void   graph_store_record_dst_bitmap_paths(int64 paths);
extern const int16 *graph_store_neighbor_types_base(void);
extern const int64 *graph_store_node_ids_base(void);
extern void   graph_store_record_native_verdict_edges(int64 edges);
extern bool   plexaridb_plan_correlated_anchor; /* bound-variable scan as a per-row lookup */
extern bool   plexaridb_plan_correlated_expressions; /* an expression-keyed scan as a per-row lookup */
extern int64  graph_store_edge_type_edge_count(int16 type_id);  /* -1 = no tally */
extern void   graph_store_record_count_store(void);
/* A node's index in the base, or -1 when the base does not hold it. */
extern int32  graph_store_node_index(int64 node_id);
extern const char *graph_store_node_type_name_at(int32 idx);  /* a node's label with no heap probe */
/* The run at a node index; an empty run returns true with a count of 0.
 * The _viewed form is for a caller holding a delta view. */
extern bool   graph_store_neighbor_run_at(int32 idx, int64 **out_neighbors,
                                          int16 **out_types, int64 **out_edge_ids,
                                          int8 **out_dirs, int32 *out_count,
                                          int64 *out_base_index);
extern bool   graph_store_neighbor_run_at_viewed(int32 idx, int64 **out_neighbors,
                                                 int16 **out_types, int64 **out_edge_ids,
                                                 int8 **out_dirs, int32 *out_count,
                                                 int64 *out_base_index);
extern void   graph_store_record_native_frontier(void);
extern void   graph_store_record_native_fetch_nodes(int64 n);
extern void   graph_store_record_native_fetch_query(void);
extern void   graph_store_record_varexpand_level(void);
extern void   graph_store_record_chain_fusion(void);
extern void   graph_store_record_subq_csr_probe(void);
extern void   graph_store_record_pattern_comp_native(void);
extern void   graph_store_record_gai_hub_hit(void);
extern void   graph_store_record_bound_dst_anchor(void);
extern void   graph_store_record_shortest_csr_hit(void);
extern void   graph_store_record_allsp_spi_dag_hit(void);
extern void   graph_store_record_chained_native(void);
extern void   graph_store_record_chain_frontier_fused(void);    /* distinct chained count, fused walk */
extern void   graph_store_record_functional_count(void);        /* chained count from ntype sub-bands */
/* Runs whose (type, direction) bands are sorted again by the neighbor's
 * node type, and the functional tally: whether no node carries two edges
 * of a type on one side. */
extern bool   graph_store_ntype_runs_flag(void);        /* file flag only */
extern bool   graph_store_ntype_runs_ready(void);
extern bool   graph_store_typed_ntype_range(int64 base, int32 tlo, int32 thi,
                                            int16 ntype, int32 *lo, int32 *hi);
extern bool   graph_store_edge_type_functional(int16 type_id, bool src_side);
extern bool   plexaridb_csr_ntype_runs;                         /* read the node-type sub-bands */
extern void   graph_store_record_fof_meet(void);
extern void   graph_store_record_fof_anti_count(void);      /* fof anti-join count over sets */
extern void   graph_store_record_native_eclass(void);       /* edges classified from hot pairs */
extern void   graph_store_record_hot_id_probe(void);    /* {id: N} from a hot id column */
extern bool   plexaridb_scan_hot_id_probe;              /* {id: N} from a hot id column */
extern bool   plexaridb_scan_topology_key;              /* a topology key's filter from the map */
extern bool   plexaridb_merge_key_pairs;                /* a MERGE's node from the store's pairs */
extern bool   plexaridb_scan_key_pairs;                 /* a scan's nodes from the store's pairs */
extern bool   plexaridb_store_key_section;              /* a constraint's key read from the store's node-keys section */
extern bool   plexaridb_constraint_keys_in_store;       /* a new uniqueness constraint's keys kept in the store */
extern bool   plexaridb_pairs_unbuilt_label;            /* an equality on a label no base node carries, from the delta */
extern bool   plexaridb_merge_match_native;             /* a MERGE's match read and locked without a statement */
extern bool   plexaridb_store_row_filter;                /* restricted hops judged on store rows */
extern int64  cypher_merge_match_native_count(void);
extern int64  cypher_set_row_versions_count(void);
extern int64  cypher_merge_batch_operator_count(void);
extern int64  cypher_create_node_batch_direct_count(void);
extern int64  cypher_merge_path_batch_row_count(void);
extern bool   plexaridb_merge_set_on_create;            /* a MERGE that creates writes the SET above it */
extern bool   plexaridb_constraint_key_lookup;          /* a key read from a constraint's keys */
extern bool   plexaridb_create_edge_batch;              /* a relationship CREATE's rows in one statement */
extern bool   plexaridb_create_node_batch;              /* a node CREATE's rows in one statement */
extern bool   plexaridb_merge_path_batch;               /* a path MERGE's created rows in statements of many */
extern bool   plexaridb_base_node_memo;              /* the last base node assembled, kept */
extern bool   plexaridb_tam_relation_cache;          /* a relation's kind on its relcache entry */
extern bool   plexaridb_merge_lock_read_row;         /* a MERGE's lock takes the row its match read */
extern bool   plexaridb_set_row_version;             /* a SET's base nodes written as store versions */
extern bool   plexaridb_merge_batch_operator;        /* an UNWIND MERGE ... SET load run in passes */
extern bool   plexaridb_create_node_batch_direct;     /* a node batch written without its statement */
extern bool   plexaridb_set_row_batch;                  /* a SET n.k over many rows in one statement */
extern bool   plexaridb_merge_node_batch;               /* a node MERGE's creates in one statement */
extern int    plexaridb_create_batch_max_kb;            /* property bytes a CREATE batch statement carries */
extern bool   plexaridb_batch_key_probes;               /* a correlated MATCH's key lookups in one query */
extern bool   plexaridb_scan_bound_where;               /* bound WHERE values into scan SQL */
extern bool   plexaridb_plan_semi_expand;               /* existence expands as semi-joins */
extern bool   plexaridb_gai_dst_label;                  /* the store-served Expand checks one destination label */
extern bool   plexaridb_subq_meet_probe;                /* two-hop pattern predicates, both ends bound, from typed runs */
extern bool   plexaridb_subq_degree_probe;              /* COUNT{}/EXISTS{} hops from typed runs */
/* The degree of a run as the degree counts compute it (cypher_exec_agg.c),
 * shared with the fast path for COUNT{} and EXISTS{} hops from one bound
 * endpoint so both compute degrees the same way. */
extern bool   degree_of_run(int64 *nbrs, int16 *types, int8 *dirs,
                            int64 base, int32 cnt, int16 type_id,
                            int8 want_dir, int32 self_idx,
                            bool need_distinct, bool dst_check,
                            int16 dst_tid, const int32 *nbr_idx_base,
                            const int16 *ntypes,
                            int64 *deg_out, int64 *ddeg_out);
extern void   graph_store_record_anchored_skip(void);
extern const int32 *graph_store_neighbor_indices_base(void);
/* A base run may carry no block of neighbor ids, and the run pointer the
 * run functions hand out is then NULL; the id at run position base + k is
 * node_ids[neighbor_indices[base + k]].  Read a run's id through the
 * GS_RUN_ID macro.  The paths that copy a run (fold segments pending, a
 * scoped read, the raw readers) always fill in ids, so their pointer is
 * never NULL. */
extern int64 graph_store_run_id_at(int64 pos);
/* An edge's property container under a view. */
struct GsDeltaView;
extern bool graph_store_edge_props(const struct GsDeltaView *v, int64 edge_id, char **bytes, uint32 *len);
extern bool graph_store_edge_props_staged(int64 edge_id);
extern bool graph_store_node_exists(const struct GsDeltaView *v, int64 node_id);
extern int64 *graph_store_view_added_nodes(const struct GsDeltaView *v, int32 *n);
extern bool graph_store_node_record(const struct GsDeltaView *v, int64 node_id, char **bytes, uint32 *len);
/* A node write returns a handle to the version it staged, which names that
 * version for the rest of the transaction (the access method's address for
 * it); graph_store_node_staged reads it back. */
extern int64 graph_store_node_write(int64 node_id, const char *type, int32 graph_id,
                                    bool in_default, int64 created_at, int64 updated_at,
                                    uint8 time_nulls, const char **labels, int nlabels,
                                    void *props, int16 changed);
/* changed: graph_store_props_changed's answer for a version that differs from
 * the one it replaces in properties alone; 0 for any other version. */
extern int16 graph_store_props_changed(void *old_props, void *new_props);
extern bool graph_store_node_staged(int64 handle, int64 *node_id, char **bytes, uint32 *len);
extern bool graph_store_node_staged_last(const struct GsDeltaView *v, int64 node_id, int64 *handle);
/* A node row's address (TID) for its committed version, shared by the
 * access method and the node index (graph_tam.c): made from its base index,
 * else from its id, else, for an id too large for an id address, from its
 * index in the transaction's registry. */
extern void pdb_tam_node_tid(ItemPointer tid, int64 node_id, int32 base_index);

/*
 * The extension's private advisory-lock spaces: the fourth field of an
 * advisory lock tag.  PostgreSQL's pg_advisory_* functions use 1 and 2, so
 * no user lock waits on one of the engine's, or is waited on by one.
 * check-merge-lock.sh holds them distinct.
 */
#define PDB_EDGE_LOCK_FIELD    3    /* the access method's edge stripes */
#define PDB_NODE_LOCK_FIELD    4    /* the access method's node stripes */
#define PDB_MERGE_LOCK_FIELD   5    /* MERGE's pattern stripes */
#define PDB_EDGE_TYPE_LOCK_FIELD 6  /* a registrant's new edge types (edge_type_lock.c) */
#define PDB_COUNT_FOLD_LOCK_FIELD 7 /* the count store's fold (label_counts.c) */
#define PDB_MERGE_TENANT_LOCK_FIELD 8 /* MERGE's per-tenant stripes */
#define PDB_EDGE_TYPE_ID_LOCK_FIELD 9 /* a new edge type's reserved id (edge_type_lock.c) */
#define PDB_NODE_INSERT_LOCK_FIELD 10 /* a node insert's mark on its exact id (graph_tam.c) */
#define PDB_KEY_CLAIM_LOCK_FIELD 11 /* a uniqueness key's mark in the store (graph_constraints.c) */
#define PDB_PAYLOAD_INSERT_LOCK_FIELD 12 /* a payload insert's mark on its exact edge id (graph_tam.c) */
#define PDB_MERGE_GATE_LOCK_FIELD 13 /* a graph's gate for MERGE statements of many patterns */
#define PDB_MERGE_TENANT_GATE_LOCK_FIELD 14 /* the same gate, one tenant's */
#define PDB_EDGE_TYPE_NAME_LOCK_FIELD 15    /* a new edge type's name (edge_type_lock.c) */

/*
 * The striped lock families' sizes.  A stripe a transaction locks is one
 * shared lock-table entry, kept to its end, and transactions that never
 * wait on each other -- in different databases, or in compatible modes --
 * keep theirs side by side; so a family's stripe count is the most one
 * transaction holds of it, whatever it writes.  Fewer stripes bound that
 * lower and make unrelated writers share a stripe more often (once in the
 * count).  check-stripe-bounds.sh holds each at most PDB_STRIPE_BOUND, and
 * the preloaded library warns at start when the lock table cannot hold
 * PDB_BULK_WRITERS transactions writing nodes and edges in bulk at once.
 */
#define PDB_STRIPE_BOUND        256
#define PDB_NODE_LOCK_STRIPES   256     /* node row locks (graph_tam.c) */
#define PDB_EDGE_LOCK_STRIPES   256     /* edge row locks (graph_tam.c) */
#define PDB_MERGE_LOCK_STRIPES  256     /* MERGE's pattern locks (cypher_merge_lock.c) */
/* A MERGE statement that takes this many stripes takes its graph's gate
 * first.  Two sets of that many stripes of PDB_MERGE_LOCK_STRIPES share
 * none with a chance near exp(-32 * 32 / 256), under two in a hundred, so
 * two such statements were waiting on each other already. */
#define PDB_MERGE_GATE_STRIPES  32
#define PDB_BULK_WRITERS        8
#define PDB_BULK_WRITER_LOCKS   (PDB_NODE_LOCK_STRIPES + PDB_EDGE_LOCK_STRIPES + 64)

/* Take an ExclusiveLock mark on tag and keep it while *marks, which counts
 * them, is below cap; past cap, wait for any transaction holding it and do
 * not keep the mark. */
struct LOCKTAG;
extern void pdb_lock_mark(const struct LOCKTAG *tag, int *marks, int cap);

/*
 * graph_tam.c: which of the extension's own store-backed relations a
 * relation is, decided by identity, never by name or columns.  The
 * extension's relation is the one its schema holds under that name
 * (pdb_relid).  A process-wide cached answer would miss a table renamed
 * aside and re-created; pdb_store_relation_kind keeps its answer on the
 * relation's own cache entry instead, which the rename invalidates
 * (plexaridb.tam_relation_cache).  The answer is NONE for anything else: a
 * table of the same name elsewhere, a table of the same columns, a heap.
 *
 * pdb_store_relid_identity: the OID alone, without asking the access
 *   method; the drop hook asks this, since the extension's table goes
 *   whatever it is on.
 * pdb_store_relation_kind / pdb_store_relid_kind: the identity, and the
 *   relation on the graph access method (relam read on every call); every
 *   store gate asks this.
 * pdb_store_relation_require: the kind, or an error naming the relation.
 */
#define PDB_TAM_KIND_NONE     (-1)
#define PDB_TAM_KIND_TOPOLOGY 0
#define PDB_TAM_KIND_NODE     1
#define PDB_TAM_KIND_PAYLOAD  2
extern int pdb_store_relid_identity(Oid relid);
extern int pdb_store_relation_kind(struct RelationData *rel);
extern int pdb_store_relid_kind(Oid relid);
extern int pdb_store_relation_require(struct RelationData *rel, const char *what);
/* graph_tam.c, called from graph_store.c's object-access hook: a relation
 * created on the access method that is not one of the extension's own is
 * refused, and one of its own must keep its name and schema. */
extern void pdb_tam_admit_created_relation(Oid relid);
extern void pdb_tam_check_altered_relation(Oid relid);
extern int pdb_tam_relation_kind(struct RelationData *rel);
extern void graph_store_node_remove(int64 node_id);
/* A view of the committed state with this transaction's own writes hidden,
 * and whether a node changed outside a snapshot: the two questions the node
 * row lock asks. */
extern struct GsDeltaView *graph_store_delta_view_open_committed(Snapshot snapshot);
extern bool graph_store_view_node_changed_since(const struct GsDeltaView *v, int64 node_id,
                                                Snapshot snapshot);
extern bool graph_store_node_has_edges(Snapshot snapshot, int64 node_id);
extern bool graph_store_node_has_edges_in_graph(int64 node_id, int32 graph_id);
/* A confined Cypher DETACH DELETE's window over its node's removal
 * (graph_tam.c): the store refuses a hidden relationship with the DETACH
 * refusal while it is open. */
typedef struct PdbDetachHiddenSave
{
    int64       node_id;
    int         level;
} PdbDetachHiddenSave;
extern PdbDetachHiddenSave pdb_detach_hidden_push(int64 node_id);
extern void pdb_detach_hidden_pop(PdbDetachHiddenSave save);
/* PostgreSQL 18 replaced the pg_attribute_noreturn() suffix with the
 * pg_noreturn prefix. */
#if PG_VERSION_NUM >= 180000
pg_noreturn extern void pdb_detach_hidden_refuse(void);
#else
extern void pdb_detach_hidden_refuse(void) pg_attribute_noreturn();
#endif
#define PDB_STORE_MAX_NODE_LABELS 16
/* A node type's name, NUL included: the store's type table holds it whole. */
#define PDB_STORE_NODE_TYPE_NAME_LEN 64
extern bool graph_store_node_attrs(int32 idx, int32 *graph_id, bool *in_default,
                                   int64 *created_at, int64 *updated_at, uint8 *time_nulls);
extern int  graph_store_node_labels_at(int32 idx, const char **labels, int *lens, int max);
/* A node record's fields.  The type and the labels point into rec.  The
 * properties (*props, a Jsonb, or NULL when the record has none) do not:
 * they are a copy in allocated memory, aligned as the record's own bytes
 * are not, which the caller owns and whose length its own header gives. */
extern bool graph_store_node_record_read(const char *rec, uint32 len, const char **type,
                                         int *type_len, int32 *graph_id, bool *in_default,
                                         int64 *created_at, int64 *updated_at,
                                         const char **labels, int *label_lens, int *nlabels,
                                         int max_labels, void **props, uint8 *time_nulls);
extern bool graph_store_node_props(const struct GsDeltaView *v, int64 node_id, char **bytes, uint32 *len);
extern bool graph_store_node_held_as_record(int64 node_id);
/* A node's properties under the view as a palloc'd jsonb (the bytes of
 * graph_store_node_props, decoded); NULL when it has none.  idx is its base
 * index, or -1. */
extern Jsonb *graph_store_node_props_jsonb(const struct GsDeltaView *v, int64 node_id,
                                           int32 idx);
/* graph_store.c: stage a version for a node that
 * pdb_tam_node_versions_prepare has checked. */
extern void graph_store_node_version_stage(int64 node_id, Jsonb *props);
/* A node's properties restricted to keys, built from those keys alone for
 * a base node; and any object restricted to keys. */
extern Jsonb *graph_store_node_props_keys(const struct GsDeltaView *v, int64 node_id,
                                          const char *const *keys, int nkeys);
extern Jsonb *graph_store_jsonb_restrict(Jsonb *obj, const char *const *keys, int nkeys);
extern int64 graph_store_payload_base_count(void);
extern int64 graph_store_payload_base_id_at(int64 i);
extern int64 graph_store_payload_covered_count(void);
extern int64 graph_store_payload_covered_id_at(int64 pos);
extern bool  graph_store_header_payload(int64 *count, int64 *bytes, int64 *covered);
extern bool  graph_store_edge_owner_by_id(const struct GsDeltaView *v, int64 edge_id, int64 *owner);
extern bool  graph_store_edge_committed(int64 edge_id);
extern void  graph_store_props_decode(const char *data, uint32 len, void **props, bool *weight_null, float4 *weight);
/* Staging a property version returns its handle, which names that version
 * for the rest of the transaction; the two readers below resolve it and
 * find the latest one (a view that hides the transaction's writes finds
 * none). */
extern int64 graph_store_edge_props_stage(int64 edge_id, const void *props, bool weight_null, float4 weight, bool tombstone, int16 kind);
extern bool  graph_store_edge_props_staged_at(int64 handle, int64 *edge_id, char **bytes, uint32 *len);
extern bool  graph_store_edge_props_staged_last(const struct GsDeltaView *v, int64 edge_id, int64 *handle);
extern int64 *graph_store_view_props_ids(const struct GsDeltaView *v, int32 *n);
#define GS_RUN_ID(nbrs, base, k) \
    ((nbrs) != NULL ? (nbrs)[k] : graph_store_run_id_at((int64) (base) + (k)))
extern const int16 *graph_store_node_type_ids_base(void);
extern int    graph_store_edge_endpoint_type_names(const char *edge_type_name,
                                                   bool dst_side,
                                                   const char **names_out,
                                                   int max_names);
extern const char *graph_store_get_edge_type_name(int16 id);
/* The bytes of a relationship type's name that the store's base keeps. */
#define GS_BASE_TYPE_NAME_BYTES 63
extern char *graph_store_base_type_names(int *count);
extern bool graph_store_base_type_is(const char *names, int id, const char *type_name);
extern bool graph_store_base_type_named(const char *names, int id);
extern bool graph_store_loaded_raw(void);
extern bool graph_store_refresh_and_loaded_raw(void);
extern const ItemPointerData *graph_store_neighbor_tids_base(void);
extern uint32 graph_store_heap_tid_relfilenumber(void);
extern int    graph_store_edge_type_count(void);
extern TransactionId graph_store_get_build_xid_horizon(void);

extern int64 *graph_store_get_all_nodes(int32 *count);
#include "access/xlogdefs.h"    /* XLogRecPtr */

/* The custom WAL resource manager for the store's delta writes. */
extern void       pdb_csr_register_rmgr(void);
extern XLogRecPtr pdb_csr_log_props(int8 op, int64 owner, int64 edge_id, uint32 seq, int64 blob_off,
                                    const char *bytes, uint32 len, TransactionId writer,
                                    int16 edge_type);
extern XLogRecPtr pdb_csr_log_delta(int8 op, int64 from_node, int64 to_node,
                                    int16 edge_type, int64 edge_id,
                                    int32 graph_id, bool in_default,
                                    TransactionId writer);

extern void   graph_store_pin(void);
extern void   graph_store_pin_serial(void);
extern void   graph_store_unpin(void);
extern bool   graph_store_mapped_build_id(uint32 *id);
extern int gs_msync_pieces(void *base, size_t len);
extern int    graph_store_mapped_seg_count(void);
extern int64  graph_store_mapped_build_time(void);
extern int32  graph_store_node_count(void);
extern int64  graph_store_total_neighbors(void);
extern const char *graph_store_dir_public(void);
extern int64  graph_store_segments_pending(void);
extern int64  graph_store_segments_edge_pending(void);  /* not node ops */
/* The minor fold's outcomes as the janitor sees them, which mirror
 * graph_store.c's internal enum.  A fold merges the delta's entries into
 * a segment file without a full build. */
typedef enum GsFoldStatus_pub
{
    GS_FOLD_PUB_OK,
    GS_FOLD_PUB_NOTHING,
    GS_FOLD_PUB_INELIGIBLE,
    GS_FOLD_PUB_CAP
} GsFoldStatus_pub;
extern GsFoldStatus_pub graph_store_minor_fold_for_janitor(int64 *folded,
                                                           const char **why);
extern bool   plexaridb_segmented_store;
extern bool   plexaridb_store_first_base;   /* an empty base on a database's first read */
extern int    plexaridb_csr_fold_threshold;
extern int    plexaridb_csr_rebuild_min_entries;

/* Whole-graph algorithms over the store (graph_store.c).  Each returns false
 * when the store cannot answer, and the caller's SQL path answers instead.
 *
 * The weakly connected components, each named by its smallest node id. */
/* What a restricted caller's statement admits of the base, by node and by
 * relationship type, for the algorithms that read the base's runs
 * (graph_store.c, gs_visibility_masks).  GS_MASKS_NONE stands for an
 * unrestricted caller; a kernel handed it for a restricted caller
 * refuses. */
typedef struct GsMasks GsMasks;
extern GsMasks *const GS_MASKS_NONE;
extern bool graph_store_components_compute(const GsSnapshotGraph *g, GsMasks *m,
                                           int64 **node_ids,
                                           int64 **component_ids, int32 *node_count,
                                           int32 *component_count);
/* PageRank on the Neo4j Graph Data Science scale that pdb_pagerank's SQL
 * path uses: directed and unnormalised, with scores in the store's node
 * order. */
extern bool graph_store_pagerank_compute_gds(const GsSnapshotGraph *g, double damping,
                                             int max_iter, double tolerance,
                                             double *out_scores);
extern bool graph_store_closeness_compute(const GsSnapshotGraph *g, GsMasks *m, bool directed,
                                          double *out_scores);
extern bool graph_store_betweenness_compute(bool directed, double *out_scores);
/* Brandes' betweenness algorithm with sampled sources.  When sampling_size
 * is at most 0 or at least the node count, every node is a source.
 * Otherwise it picks sampling_size random sources, seeded by `seed` so a
 * run can be repeated, and scales the partial betweenness up by
 * node_count / sampling_size, as Neo4j's
 * gds.betweenness.stream(graph, {samplingSize: N}) does. */
extern bool graph_store_betweenness_compute_sampled(const GsSnapshotGraph *g, GsMasks *m,
                                                    bool directed,
                                                    int32 sampling_size,
                                                    uint32 seed,
                                                    double *out_scores);
extern int64 *graph_store_bfs(int64 start_node, int32 max_depth, int32 *result_count);
extern int64 *graph_store_bfs_typed(int64 start_node, int32 max_depth,
                                    const char *edge_type, int32 *result_count);
extern int64 *graph_store_bfs_typed64(int64 start_node, int32 max_depth,
                                      const char *edge_type, int32 *result_count);
extern int64 *graph_store_shortest_path_typed64(int64 start_node, int64 target_node,
                                                int32 max_depth, const char *edge_type,
                                                int32 *path_length);
extern int64 *graph_store_all_shortest_paths_typed64(int64 start_node,
                                                     int64 target_node,
                                                     int32 max_depth,
                                                     const char *edge_type,
                                                     int8 want_dir,
                                                     int32 *path_length,
                                                     int32 *path_count);
extern int64 *graph_store_all_shortest_all_targets_typed64(int64 start_node,
                                                           int32 max_depth,
                                                           const char *edge_type,
                                                           int8 want_dir,
                                                           int16 ntype_filter,
                                                           int32 cap,
                                                           int32 **lens_out,
                                                           int32 *npaths_out);
extern Datum  pdb_friends_within(PG_FUNCTION_ARGS);
extern Datum  pdb_find_shortest_path64(PG_FUNCTION_ARGS);
/* Returns -1 when the store is not loaded, fold segments are pending or
 * edge_type is unknown; 0 for an empty graph. */
extern int64  graph_store_triangle_count_typed(const GsSnapshotGraph *g, GsMasks *m, const char *edge_type);
extern void  graph_store_delta_add_edge(int64 from_node, int64 to_node, int16 edge_type, int64 edge_id);
extern void  graph_store_delta_remove_edge(int64 from_node, int64 to_node, int16 edge_type, int64 edge_id);
/* The same with the edge's creating graph and its default-graph bit.  The
 * add returns the staged version's handle (graph_store_edge_staged). */
extern int64 graph_store_delta_add_edge_ext(int64 from_node, int64 to_node, int16 edge_type, int64 edge_id, int32 graph_id, bool in_default);
extern void  graph_store_delta_remove_edge_ext(int64 from_node, int64 to_node, int16 edge_type, int64 edge_id, int32 graph_id, bool in_default);
extern bool  graph_store_base_run_membership(int64 node_id, int32 **out_graph_ids, uint8 **out_in_default, int32 *out_count);
extern bool  graph_store_entry_membership_at(int64 global_index, int32 *out_graph_id, bool *out_in_default);

/*
 * The row view of the store.  A scan through the table access method sees
 * the base, the fold segments and the delta as one set of edge rows under
 * its MVCC snapshot.  A GsDeltaView is the delta as of a snapshot: every
 * entry is copied out under the store slot's lock, its direction is
 * resolved (the writer appends the forward entry before its mirror, so an
 * edge id's odd occurrences are forward), and its visibility is decided
 * once from the writer's transaction id.  Rows are built per owner node
 * from the base run, with the segments and the visible delta applied in
 * journal order.  A row that still sits in the base is addressed by its
 * base entry index; a row that lives in a segment or the delta is
 * addressed by its edge id.
 */
typedef struct GsRow
{
    int64   nbr;
    int64   edge_id;
    int64   base_index;     /* the base entry's global index, or -1 when the
                             * row lives in a segment or the delta */
    int32   graph_id;
    int16   edge_type;
    int8    dir;            /* 0 = owner->nbr (the row), 1 = the mirror */
    int8    in_default;
} GsRow;

/* The table and index access methods encode the same TIDs, with this many
 * entries per block.  PostgreSQL's TID bitmap (tbm_add_tuples) refuses an
 * offset above the heap's per-page tuple limit, so that is the modulus. */
#include "access/htup_details.h"
#define PDB_TID_PER_BLOCK  MaxHeapTuplesPerPage

/* SPI_palloc for an array the graph sizes, past palloc's 1 GB limit. */
extern void  *pdb_spi_palloc_huge(Size size);

/* The edge-id section: the base position of an edge's forward entry. */
extern int64  graph_store_edge_index_count(void);
extern int64  graph_store_prewarm(void);
extern bool   graph_store_edge_index_lookup(int64 edge_id, int64 *out_pos);

typedef struct GsDeltaView GsDeltaView;
struct SnapshotData;
extern GsDeltaView *graph_store_delta_view_open(struct SnapshotData *snapshot);
extern struct SnapshotData *graph_store_view_snapshot(const GsDeltaView *v);
extern void   graph_store_delta_view_close(GsDeltaView *v);
/* True when the base alone is the answer: the delta holds no entry, no
 * fold segment exists and this transaction has staged nothing, so the
 * readers that use the mapped base in place stay exact. */
extern bool   graph_store_delta_view_is_empty(const GsDeltaView *v);
/* A node's rows in both directions with the view applied; palloc'd. */
extern int32  graph_store_rows_for_node(int64 node_id, const GsDeltaView *v, GsRow **out_rows);
/* Owners of visible rows that are not base nodes, sorted; palloc'd. */
extern int64 *graph_store_view_extra_owners(const GsDeltaView *v, int32 *out_count);
/* The forward row of an edge that is not (or no longer) in the base: false
 * when the view has no live row for it. */
extern bool   graph_store_view_row_by_edge_id(const GsDeltaView *v, int64 edge_id, int64 *out_owner, GsRow *out_row);
/* True when the view carries any entry for the edge: its base entry, if
 * any, is no longer the row (deleted, or moved to the delta). */
extern bool   graph_store_view_touches_edge(const GsDeltaView *v, int64 edge_id);
/* Whether a relationship holds an edge id: committed, staged by this
 * transaction, or published by a writer still committing.  claim marks an
 * insert's check, which the commit repeats against concurrent writers. */
extern bool   graph_store_edge_id_held(int64 edge_id, bool claim);
extern bool   graph_store_payload_held(int64 edge_id);
extern int16  pdb_tam_payload_write_begin(int64 edge_id, bool removal);
extern int16  graph_store_payload_write_kind(int64 edge_id);
/* A payload insert's claim, as the store's ring of recent inserts and a
 * group publish's ids carry it: the relationship id plus this bit.  A
 * relationship id never reaches it (graph_tam.c asserts its maximum is
 * below), so a payload claim never meets an edge's id, nor a node's,
 * which is negated. */
#define PDB_PAYLOAD_CLAIM_BIT (INT64CONST(1) << 62)
extern bool   graph_store_node_id_held(int64 node_id, bool claim);
extern bool   graph_store_view_edge_changed_since(const GsDeltaView *v, int64 edge_id, Snapshot snapshot);
extern void   graph_store_require_delta_slot(void);
extern bool   graph_store_view_last_row_by_edge_id(const GsDeltaView *v, int64 edge_id, int64 *out_owner, GsRow *out_row);
/* An edge version this transaction wrote, by its handle; and the handle of
 * the one it last wrote for an id (none when the view hides its writes). */
extern bool   graph_store_edge_staged(int64 handle, int64 *owner, GsRow *row);
extern bool   graph_store_edge_staged_last(const GsDeltaView *v, int64 edge_id, int64 *handle);

/* graph_tam.c: the planner hook that keeps bitmap heap scans off
 * pdb_graph_am tables before PostgreSQL 18, and marks the key column's
 * own index unique. */
extern void   pdb_graph_am_install_planner_hook(void);
/* tam_columns.c: the columns the running execution reads from a node-kind
 * relation, decided from the plan at ExecutorStart. */
#define PDB_TAM_NODE_TYPE_ATTNO  2
#define PDB_TAM_NODE_PROPS_ATTNO 3
#define PDB_TAM_NODE_LABELS_ATTNO 8
#define PDB_TAM_NODE_INDEFAULT_ATTNO 9
#define PDB_TAM_NODE_ID_ATTNO    1
extern bool   pdb_tam_rel_is_node(Relation rel);
extern bool   pdb_tam_columns_want_props(Oid relid, Snapshot snapshot);
extern bool   pdb_tam_columns_execution_wants(Oid relid, Snapshot snapshot);
extern bool   pdb_tam_columns_label_wanted(Snapshot snapshot, const char *label);
extern int32  pdb_tam_columns_scope_graph(Snapshot snapshot);

/* A topology graph's values, read from its source tables (tam_external.c). */
#define PDB_EXTERNAL_MAX_KEYS 8
extern bool   plexaridb_mapped_sync_in_progress;
extern bool   pdb_external_values_withheld;
extern bool   pdb_external_any(void);
extern bool   pdb_external_graph(int32 gid);
extern void   pdb_external_read(int32 gid, const char *label, const int64 *ids, int n,
                                Snapshot snap, Jsonb **props, bool values);
extern bool   pdb_topology_restricts(void);
extern bool   pdb_external_restricted(int32 gid, const char *label);
extern void   pdb_external_join_check(int32 gid, const char *edge_type);
extern void   pdb_external_judge(const int64 *ids, int n, Snapshot snap, bool in_topology,
                                 bool *visible);
extern bool   pdb_external_key_ids(int32 gid, const char *label, const char *key, bool is_str,
                                   const char *sval, int64 ival, int64 **ids_out, int *n_out);
extern bool   pdb_tam_external_node(int64 node_id, Jsonb **props);
extern bool   pdb_external_write_node(int32 gid, int64 node_id, Jsonb *patch, bool replace,
                                      Jsonb **props);
extern bool   pdb_external_delete_node(int32 gid, int64 node_id, bool detach);
extern bool   pdb_external_create_node(int32 gid, const char *label, Jsonb *props_in,
                                       int64 *node_id, Jsonb **props);
extern bool   pdb_tam_node_row_layout_ok(TupleDesc desc);
extern bool   pdb_tam_fetch_node_row(const struct GsDeltaView *view, int64 node_id,
                                     struct TupleTableSlot *slot);
extern bool   pdb_tam_fetch_payload_row(const struct GsDeltaView *view, int64 edge_id,
                                        struct TupleTableSlot *slot);
/* graph_tam.c: the node row lock for a caller holding the row it just read
 * (pdb_tam_fetch_node_row) under the same snapshot, without reading it again. */
extern TM_Result pdb_tam_node_lock_read(Relation rel, struct TupleTableSlot *read,
                                        Snapshot snapshot, struct TupleTableSlot *slot,
                                        LockTupleMode mode, LockWaitPolicy wait_policy,
                                        uint8 flags, TM_FailureData *tmfd);
/* graph_tam.c: a SET's nodes written as store versions, not through the
 * table's UPDATE.  _gate: the table's own conditions, under the caller's
 * RowExclusiveLock; _prepare: each node locked, rechecked and read, false
 * (nothing staged) when any cannot take a version; _write: the versions. */
extern bool   pdb_tam_node_versions_gate(Relation rel);
extern bool   pdb_tam_node_versions_prepare(Relation rel, const char *key,
                                            const int64 *ids, int n,
                                            Jsonb **props, char **labels);
extern void   pdb_tam_node_versions_write(Relation rel, const char *key,
                                          const int64 *ids, Jsonb **props, int n);
/* label_counts.c: no full-text index, and (node_type, key) in no property
 * registry. */
extern bool   pdb_node_prop_write_untracked(const char *key, const char *node_type);
/* graph_tam.c: the relationship guard's probes (edge_tenant_guard.c), read
 * from the store directly under the latest committed state and this
 * transaction's own writes. */
extern bool   pdb_tam_node_of_tenant(Relation nrel, TupleTableSlot *slot, int64 node_id);
extern bool   pdb_tam_edge_endpoints(int64 edge_id, int64 *from_node, int64 *to_node);
extern int64  pdb_tam_next_edge_id(void);
extern void   pdb_tam_next_node_ids(int64 *ids, int n);
/* graph_tam.c: the membership guard's node probe (membership_guard.c): one
 * read under the node's SHARE lock -- missing, own(properties), or
 * another's. */
#define PDB_NODE_MISSING 0
#define PDB_NODE_OWN     1
#define PDB_NODE_OTHER   2
extern int    pdb_tam_node_owner_state(Relation nrel, TupleTableSlot *slot, int64 node_id,
                                       bool (*own) (Jsonb *props));
/* graph_tam.c: a relationship's properties under the active snapshot, read
 * from the store directly, for the user isolation helpers (tenant_guard.c). */
extern Jsonb *pdb_tam_edge_props_by_id(int64 edge_id);
extern bool   pdb_tam_fetch_walked_payload_row(const struct GsDeltaView *view, int64 edge_id,
                                               struct TupleTableSlot *slot);
extern void   pdb_tam_columns_install_hooks(void);
extern void   graph_store_install_snapshot_hooks(void);
struct QueryDesc;
extern void   pdb_tam_pin_parallel_leader(struct QueryDesc *qd, int eflags);
extern char  *pdb_tam_note_parallel_leader(struct QueryDesc *qd, int eflags);
extern void   pdb_tam_restore_parallel_leader(const char *before);
extern void   pdb_tam_define_parallel_leader_setting(void);
/* plexaridb.parallel_ship_max_kb (graph_tam.c). */
extern int    pdb_parallel_ship_max_kb;
/* plexaridb.debug_parallel_handoff, for testing only. */
#define PDB_HANDOFF_OFF              0
#define PDB_HANDOFF_MALFORMED_NAME   1
#define PDB_HANDOFF_TRUNCATED_WRITES 2
extern int    pdb_debug_parallel_handoff;
/* Check a PARALLEL SAFE function's store read in a worker, which must read
 * its leader's base. */
extern void   pdb_tam_worker_store_read_check(const char *fn);
/* graph_store.c: copy the leader's staged store writes into a dynamic
 * shared memory segment for its parallel workers; false when nothing is
 * staged. */
extern bool   graph_store_ship_staging(uint32 *handle);
/* Release the leader's shipped segment (transaction end). */
extern void   graph_store_ship_release(void);
/* Whether this transaction has uncommitted store writes staged. */
extern bool   graph_store_has_staged_writes(void);
/* tam_keys.c: one key of a node's properties read from its column (here and
 * in graph_store_node_key_text below), and the planner's rewrite of
 * properties -> 'k' / ->> 'k' into that read. */
extern Jsonb *graph_store_node_key_jsonb(int64 node_id, const char *key);
/* The refusal every SQL-callable store reader raises at entry while row
 * security restricts the caller, or a Cypher scope is in force. */
extern void gs_refuse_under_row_security(void);
extern text  *graph_store_node_key_text(int64 node_id, const char *key);
extern void   pdb_tam_keys_install_hooks(void);
extern int64  pdb_planner_runs(void);
/* graph_tam.c: reads by id of a node's labels and properties and of an
 * edge's properties, through the access method's own row builders under a
 * view of the caller's snapshot, giving the values the SQL path's join
 * reads. */
typedef struct PdbTamPropsReader PdbTamPropsReader;
extern PdbTamPropsReader *pdb_tam_props_reader_open(Snapshot snapshot);
extern void   pdb_tam_props_reader_close(PdbTamPropsReader *r);
extern bool   pdb_tam_props_reader_node(PdbTamPropsReader *r, int64 node_id,
                                        char **labels_csv, Jsonb **props);
extern bool   pdb_tam_props_reader_node_state(PdbTamPropsReader *r, int64 node_id,
                                              ArrayType **labels, int32 *graph_id,
                                              bool *in_default, Jsonb **props);
extern bool   pdb_tam_props_reader_node_keys(PdbTamPropsReader *r, int64 node_id,
                                             const char *const *keys, int nkeys,
                                             char **labels_csv, Jsonb **props);
extern int64  pdb_tam_keyed_node_reads(void);
extern bool   pdb_tam_props_reader_edge(PdbTamPropsReader *r, int64 edge_id,
                                        Jsonb **props);
extern bool  graph_store_delta_needs_compaction(void);
extern int32 graph_store_delta_count(void);
extern int32 graph_store_delta_count_for_plan(void);
extern void  graph_store_remove_build_tmp(void);   /* remove this process's unfinished base */
extern int32 graph_store_delta_edge_count(void);   /* not node ops */
/* Statement-trigger helpers (label_counts.c): a plan kept for the backend,
 * prepared from fmt with the extension's schema as its one argument; the
 * checked trigger data of an AFTER INSERT statement trigger on
 * pdb_edges_topology; the named, non-null, by-value columns of a statement's
 * only row; and the hand-off to a set-based trigger function. */
struct TriggerData;
extern SPIPlanPtr pdb_keep_plan(SPIPlanPtr *slot, const char *fmt, int nargs, Oid *types);
extern struct TriggerData *pdb_edge_insert_trigger(FunctionCallInfo fcinfo, const char *fn);
extern bool pdb_table_has_no_page(const char *table);
/* A node as an insert trigger's statement would see it. */
typedef struct PdbNodeSeen
{
    bool        found;
    bool        flag;           /* the boolean column asked for */
    bool        flag_null;
    ArrayType  *labels;         /* NULL for a null array */
} PdbNodeSeen;
extern bool pdb_endpoints_seen(int n, const Datum *ids, const char *flag_col,
                               bool want_labels, PdbNodeSeen *out,
                               Datum type_id, char **type_name);
extern bool pdb_trigger_one_row(struct TriggerData *trig, int ncols,
                                const char *const *cols, Datum *vals);
extern void pdb_trigger_call_rows(struct TriggerData *trig, const char *fn,
                                  const char *rows_fn);
/* The nodes the view's entries change (touched nodes), sorted and palloc'd;
 * and the same as base indices. */
extern int64 *graph_store_view_touched_nodes(const struct GsDeltaView *v, int32 *n);
extern const int32 *graph_store_view_touched_node_indices(const struct GsDeltaView *v, int32 *n,
                                                         bool *owned, const uint64 **filter);
/* The per-node edge overlay, which lets the store-served fast paths answer
 * while edge writes are pending rather than wait for the next build: the
 * nodes
 * whose adjacency the view's edge writes change (both ends of every
 * visible add or delete), sorted; a node's adjacency under the view as the
 * raw accessors' arrays; and whether a base-run reader may overlay the
 * delta's edge writes per node (no fold segment, no dropped buffer). */
extern int64 *graph_store_view_edge_touched_nodes(const struct GsDeltaView *v, int32 *n);
extern int32  graph_store_view_run_copy(int64 node_id,
                                        int64 **out_nbrs, int16 **out_types,
                                        int64 **out_eids, int8 **out_dirs);
extern bool   graph_store_delta_edges_overlayable(void);
extern bool   graph_store_view_has_edge_props(const struct GsDeltaView *v);
/* The cached edge-touched set and the accessors under the view.
 * A reader of base runs gates on graph_store_edge_overlay_ready() (true
 * with nothing pending, or with an overlayable delta whose touched set
 * is within the cap) and reads through the _view twins: a touched node's
 * run comes back as a merged copy (ids, base -1), any other node's as
 * the base run.  A reader of edge columns gives up and leaves the query to
 * a slower path while a base edge's property version is pending, since
 * those have no per-edge overlay; graph_store_edge_touched_indices()
 * reports that by returning false. */
extern bool   graph_store_edge_touched(int64 node_id, int32 idx);
/* A sorted, palloc'd copy of the edge-touched set's base indices; false
 * past the cap or with a base edge's property version pending. */
extern bool   graph_store_edge_touched_indices(int32 **idx_out, int32 *n_out);
/* One (type, direction) band of a node's adjacency under the view:
 * an untouched node's base run whole (base >= 0), a touched node's copy of
 * the band alone (base -1) with *copy_nidx its rows' neighbour base
 * indices (-1 for a node the base does not hold).  A negative type, or an
 * entry in the older format, gives the whole-run copy with *copy_nidx
 * NULL. */
extern bool   graph_store_neighbor_band_at_view(int32 idx, int16 type, int8 dir,
                                                int64 **out_neighbors, int16 **out_types,
                                                int64 **out_edge_ids, int8 **out_dirs,
                                                int32 *out_count, int64 *out_base_index,
                                                int32 **copy_nidx);
extern bool   graph_store_get_neighbor_band_view(int64 node_id, int16 type, int8 dir,
                                                 int64 **out_neighbors, int16 **out_types,
                                                 int64 **out_edge_ids, int8 **out_dirs,
                                                 int32 *out_count, int64 *out_base_index,
                                                 int32 **copy_nidx);
extern int32  graph_store_bound_databases(Oid *out, int32 max);
extern int32  graph_store_janitor_candidates(Oid *out, int32 max, int64 fold_at);
extern int32  graph_store_delta_capacity(void);
extern bool   graph_store_edge_overlay_ready(void);
struct GsVisibility;
/* How a filtered reader reads a node's run: the base run; the base run
 * merged with the fold segments, whose entries pass every snapshot; or,
 * for a node a pending edge entry may touch, the snapshot's merge of the
 * base and the delta, as the table access method's row view builds it. */
#define GS_FILTERED_BASE        0
#define GS_FILTERED_SEGMENTS    1
#define GS_FILTERED_OVERLAY     2
extern bool   graph_store_ready_filtered(const struct GsVisibility *vis, int8 *mode);
extern bool   graph_store_run_at_filtered(const struct GsVisibility *vis, int32 idx,
                                          int64 **out_neighbors, int16 **out_types,
                                          int64 **out_edge_ids, int8 **out_dirs,
                                          int32 *out_count, int64 *out_base_index);
extern bool   graph_store_raw_neighbors_filtered(const struct GsVisibility *vis, int64 node_id,
                                                 int64 **out_neighbors, int16 **out_types,
                                                 int64 **out_edge_ids, int8 **out_dirs,
                                                 int32 *out_count, int64 *out_base_index);
/* Whether a label's tally in the store may answer a count under a
 * visibility object: no node write since the build (the node epoch), and a
 * base published before the caller's snapshot was taken. */
extern bool   graph_store_node_tally_ready_filtered(const struct GsVisibility *vis);
/* Whether the node-groups section may answer under a visibility object:
 * the tally's conditions, and no node entry or fold segment since the
 * build. */
extern bool   graph_store_node_groups_ready(const struct GsVisibility *vis);
extern int32  graph_store_node_group_count(void);
extern bool   graph_store_node_group(int32 g, const char **labels, int *lens, int max,
                                     int *nlabels, const char **tenant, int32 *tenant_len,
                                     int64 *count);
extern int32  graph_store_node_group_of(int32 idx);
/* A label's count over the node groups the object admits; false when it
 * cannot say, and the SQL form answers. */
extern bool   graph_store_node_groups_count_filtered(struct GsVisibility *vis,
                                                     const char *label, int64 *count);
/* A restricted caller's masks (GsMasks, above), built from its visibility
 * object; NULL where the SQL form must answer. */
extern GsMasks *gs_visibility_masks(struct GsVisibility *vis);
/* The masks where no node is judged on its own row, else NULL; and the
 * relationships of one type they admit, each once (false: the SQL form). */
extern GsMasks *gs_visibility_masks_by_verdict(struct GsVisibility *vis);
extern bool   graph_store_masked_type_count(GsMasks *m, int16 type_id, int64 *count);
extern void   gs_visibility_masks_free(GsMasks *m);
extern int32  gs_masks_admitted(const GsMasks *m);
/* The masked view's reads of the base (graphview_for_caller). */
extern void   graph_store_masks_prepare(GsMasks *m);
extern int64 *graph_store_masked_neighbors(GsMasks *m, int64 node_id, int8 want_dir,
                                           const int16 *type_ids, int type_count,
                                           int32 *count);
extern int64 *graph_store_masked_all_nodes(GsMasks *m, int32 *count);
extern int64  graph_store_masked_total_neighbors(GsMasks *m);
extern bool   gs_masks_admits_node(const GsMasks *m, int32 index);
extern int32  gs_masks_node_count(const GsMasks *m);
/* PageRank over the nodes and relationships the masks admit; the ids and
 * scores of the admitted nodes, in ascending id. */
extern bool   graph_store_pagerank_filtered(GsMasks *m, double damping,
                                            int32 max_iter, double tolerance,
                                            int64 **out_ids, double **out_scores,
                                            int32 *out_count);
/* One algorithm call for a restricted caller from the store, over the
 * caller's masks; false where its SQL form must answer
 * (graph_analytics.c). */
extern bool   algo_under_row_security(const char *name, const char *const *reads,
                                      int nreads,
                                      bool (*run) (GsMasks *m, void *arg),
                                      void (*emit) (void *arg), void *arg);
extern int64  algo_store_served_count(const char *name);
extern int64  algo_store_served_total(void);
/* The masked view one restricted call reads, through the same gate; NULL
 * where its SQL form must answer (graph_analytics.c). */
struct GraphView;
extern struct GraphView *algo_view_under_row_security(const char *name,
                                                      const char *const *reads,
                                                      int nreads);
/* The visibility object of one SQL-callable algorithm call, and what the
 * engine's algorithms ask of it (cypher_visibility.c). */
extern bool   cypher_visibility_with_call(MemoryContext mcxt,
                                          bool (*fn) (struct GsVisibility *vis, void *arg),
                                          void *arg);
extern bool   cypher_visibility_store_ready(struct GsVisibility *vis);
extern int8   cypher_visibility_store_mode(const struct GsVisibility *vis);
extern bool   cypher_visibility_store_base_alone(struct GsVisibility *vis);
extern bool   cypher_visibility_node(struct GsVisibility *vis,
                                     const struct GsDeltaView *view, int64 node_id);
extern bool   cypher_visibility_edge_type(struct GsVisibility *vis, int16 type_id);
extern bool   cypher_visibility_types_open(const struct GsVisibility *vis);
extern void   cypher_visibility_algorithm_served(void);
extern bool   cypher_visibility_label(struct GsVisibility *vis, const char *label,
                                      bool *visible);
extern bool   cypher_visibility_groups(struct GsVisibility *vis, const int32 *groups,
                                       int n, bool *visible);
/* For a node the base does not hold, read from its record under the view:
 * its type id as the base numbered types (-1 for no record, a node outside
 * the default graph, or a type the base never saw), and a registered
 * column's value by the rule the build uses (false for no record, or a
 * number that is not an exact int64). */
extern int16  graph_store_view_node_type_id(int64 node_id);
extern bool   graph_store_view_node_col_int64(int64 node_id, const char *key, int64 *out);
extern bool   graph_store_get_neighbor_run_view(int64 node_id, int64 **out_neighbors,
                                                int16 **out_types, int64 **out_edge_ids,
                                                int8 **out_dirs, int32 *out_count,
                                                int64 *out_base_index);
extern bool   graph_store_neighbor_run_at_view(int32 idx, int64 **out_neighbors,
                                               int16 **out_types, int64 **out_edge_ids,
                                               int8 **out_dirs, int32 *out_count,
                                               int64 *out_base_index);
extern bool   graph_store_get_raw_neighbors_view(int64 node_id, int64 **out_neighbors,
                                                 int16 **out_types, int64 **out_edge_ids,
                                                 int8 **out_dirs, int32 *out_count,
                                                 int64 *out_base_index);
/* The label-keyed section, for the index access method's label scan: a
 * label's list (n, and either a (lo, hi) range or n indexes, data pointing
 * into the mapping), and whether the loaded base carries the section at
 * all. */
extern bool   graph_store_label_section(const char *label, int64 *n, bool *is_range,
                                        const int32 **data);
extern bool   graph_store_has_label_section(void);
/* The value-sorted pairs, for the Cypher scan: the ids of a label's nodes
 * whose registered key equals a value, and the first k by an int64 key's
 * value.  Both are supersets under the snapshot, which the caller's kept
 * predicate or ORDER BY ... LIMIT narrows.  False means the store cannot
 * answer and the caller takes its SQL path.  The nodes are the default
 * graph's; with any_graph the equality's are the nodes of every graph, for
 * a caller whose SQL tests a named graph's membership itself. */
extern bool   graph_store_pairs_resolve(const char *label, const char *key, bool is_str,
                                        const char *sval, int64 ival, bool any_graph,
                                        int64 **ids_out, int *n_out);
/* The nodes holding one key of a keyed constraint, exact under the
 * snapshot: the base's nodes from the node-keys section, the touched ones
 * from the delta.  False means the store cannot answer, and the keys'
 * table does. */
extern bool   graph_store_key_resolve(const char *name, int graph_id, uint64 def,
                                      const char *label, const uint8 *digest,
                                      const char *key, bool is_str, const char *sval,
                                      int64 ival, int64 **ids_out, int *n_out);
/* The same for n values under one view: one_out[i] is the one node holding
 * value i, or 0 when none or several do.  False means the store cannot
 * answer. */
extern bool   graph_store_key_resolve_each(const char *name, int graph_id, uint64 def,
                                           const char *label, const char *key, int n,
                                           const uint8 *digests, const bool *is_str,
                                           const char *const *sval, const int64 *ival,
                                           int64 *one_out);
/* A key claim, for a constraint whose keys live in the store: the claim's
 * start, then the nodes other than self_id that may hold the key in the
 * latest committed state or this transaction's staging (false when the
 * store cannot answer). */
extern void   graph_store_key_claim_begin(void);
extern void   graph_store_key_claim_widen(void);
extern bool   graph_store_key_section_serves(const char *name, int graph_id, uint64 def,
                                             const char *label);
extern bool   graph_store_key_claim_holders(const char *name, int graph_id, uint64 def,
                                            const char *label, const uint8 *digest,
                                            const char *key, bool is_str,
                                            const char *sval, int64 ival, int64 self_id,
                                            int64 **ids_out, int *n_out);
/* One key of a batch of claims (graph_store_key_claim_holders_each). */
typedef struct PdbKeyProbe
{
    const uint8 *digest;
    bool        is_str;
    const char *sval;
    int64       ival;
    int64       self_id;
} PdbKeyProbe;
extern bool   graph_store_key_claim_holders_each(const char *name, int graph_id, uint64 def,
                                                 const char *label, const char *key, int n,
                                                 const PdbKeyProbe *probes, bool *ok_out,
                                                 int *off_out, int64 **ids_out);
extern bool   graph_store_pairs_topk(const char *label, const char *key, int k, bool desc,
                                     int64 **ids_out, int *n_out);
/* The node epoch as a gate: no committed node write since the build and
 * none pending in this transaction (label_counts.c owns the pending
 * flag). */
extern bool  graph_store_node_epoch_fresh(void);
extern void  graph_store_node_epoch_bumped(void);
extern bool  pdb_node_epoch_pending(void);
extern void  pdb_node_epoch_record_writer(void);
extern int64 pdb_count_rows_direct(void);
extern int64 graph_store_count_deltas_added(int64 n);
extern void  graph_store_count_deltas_compacted(void);
extern bool  pdb_count_fold_lock(bool wait);
extern int32 graph_store_staged_count(void);
extern bool  graph_store_header_counts(int64 *out_nodes, int64 *out_neighbors);
extern void  graph_store_identity_learn(void);
extern void  graph_store_note_heap_update(void);
extern int64 graph_store_heap_update_count(void);
extern int32 graph_store_reclaim_orphaned_slots(void);
/* A delta slot's database and generation, as graph_store_slot_snapshot
 * read them. */
typedef struct GsSlotSeen
{
    Oid         db_oid;
    uint64      generation;
} GsSlotSeen;
extern int32 graph_store_slot_snapshot(GsSlotSeen *seen, int32 max);
extern int32 graph_store_reclaim_orphaned_slots_among(const GsSlotSeen *seen, int32 n_seen,
                                                      const Oid *live, int32 n_live);
/* One LOG line per store-directory OID that no database has, once per
 * process; the files are not removed (graph_store.c). */
extern void graph_store_log_orphan_stores(void);

/* Projection accessors (src/engine/storage/graph_projection.c), used by
 * GraphView's projection view.  They are thin wrappers over the file-backed
 * projection store (projection_store.h). */
extern bool  pdb_projection_exists(const char *name);
extern int32 pdb_projection_node_count(const char *name);
extern int32 pdb_projection_edge_count(const char *name);
extern int64 *pdb_projection_get_all_nodes(const char *name, int32 *count);
extern int64 *pdb_projection_get_neighbors(const char *name, int64 node_id, int32 *count);
extern Datum graph_store_build_pg(PG_FUNCTION_ARGS);
extern Datum graph_store_bfs_pg(PG_FUNCTION_ARGS);
extern Datum graph_store_pagerank_pg(PG_FUNCTION_ARGS);
extern Datum graph_store_info_pg(PG_FUNCTION_ARGS);
extern Datum graph_store_delta_add_pg(PG_FUNCTION_ARGS);
extern Datum graph_store_delta_remove_pg(PG_FUNCTION_ARGS);

/* The counters of the Graph Adjacency Index (GAI) Expand fast path, kept
 * per backend. */
extern void  graph_store_record_gai_hit(void);
extern void  graph_store_record_gai_miss(void);
extern void  graph_store_record_reader_csr_hit(void);
extern void  graph_store_record_reader_overlay_hit(void);
extern Datum graph_store_gai_hits_pg(PG_FUNCTION_ARGS);
extern Datum graph_store_gai_misses_pg(PG_FUNCTION_ARGS);
extern Datum graph_store_gai_stats_reset_pg(PG_FUNCTION_ARGS);

/* Clearing the session's caches. */
extern void cypher_plan_cache_reset(void);

/* Graph traversal functions. */
extern int64 *dfs_traversal(int64 start_node, int32 max_depth, int32 *path_count);
extern int64 *bfs_traversal_batched(int64 start_node, int32 max_depth, const char *direction, int32 *path_count);
extern int64 *find_shortest_path(int64 start_node, int64 target_node, int32 *path_length);

/* SQL-callable traversal functions. */
extern Datum dfs_traversal_pg(PG_FUNCTION_ARGS);
extern Datum bfs_traversal_pg(PG_FUNCTION_ARGS);
extern Datum bfs_traversal_batched_pg(PG_FUNCTION_ARGS);
extern Datum find_shortest_path_pg(PG_FUNCTION_ARGS);

/* SQL-callable Cypher functions. */
extern Datum pdb_cypher_query(PG_FUNCTION_ARGS);
extern Datum pdb_cypher(PG_FUNCTION_ARGS);
extern Datum pdb_cypher_info(PG_FUNCTION_ARGS);
extern Datum pdb_cypher_lex(PG_FUNCTION_ARGS);
extern Datum pdb_cypher_explain(PG_FUNCTION_ARGS);
extern Datum pdb_cypher_parse(PG_FUNCTION_ARGS);
extern Datum pdb_cypher_parse_check(PG_FUNCTION_ARGS);
extern Datum pdb_cypher_labels(PG_FUNCTION_ARGS);

/* Graph analytics functions. */
extern Datum pdb_pagerank(PG_FUNCTION_ARGS);
extern Datum pdb_betweenness_centrality(PG_FUNCTION_ARGS);
extern Datum pdb_closeness_centrality(PG_FUNCTION_ARGS);

/* SIMD vector operations. */
extern void pdb_simd_init(void);
extern float4 pdb_simd_cosine_similarity(const float4 *vec1, const float4 *vec2, int len);
extern float4 pdb_simd_euclidean_distance(const float4 *vec1, const float4 *vec2, int len);

/* Graph Adjacency Index (GAI) functions. */
extern Datum gai_handler(PG_FUNCTION_ARGS);
extern Datum gai_index_stats(PG_FUNCTION_ARGS);

#endif /* PLEXARIDB_H */ 