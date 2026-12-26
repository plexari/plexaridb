/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_plan.h - Execution plan node definitions for the Cypher query planner
 *
 * Plan nodes form a Volcano-model iterator tree. Each node has open/next/close
 * semantics (implemented in cypher_exec.c). This header defines the plan tree
 * structure that the planner (cypher_planner.c) produces from an analyzed AST.
 */

#ifndef CYPHER_PLAN_H
#define CYPHER_PLAN_H

#include "postgres.h"
#include "lib/stringinfo.h"
#include "cypher_ast.h"
#include "plexaridb.h"

/* ============================================================================
 * Plan Node Types
 * ============================================================================ */

typedef enum CypherPlanTag
{
    /* Scan operations */
    CYP_PLAN_SCAN_NODES,        /* Scan pdb_nodes, optionally by label */
    CYP_PLAN_SCAN_ALL_NODES,    /* Scan all nodes (no filter) */

    /* Traversal operations */
    CYP_PLAN_EXPAND,            /* Follow edges from bound node */
    CYP_PLAN_VAR_EXPAND,        /* Variable-length path traversal */

    /* Pattern matching */
    CYP_PLAN_NODE_BY_ID,        /* Lookup node by ID (optimization) */

    /* Filtering and projection */
    CYP_PLAN_FILTER,            /* Apply WHERE predicate */
    CYP_PLAN_PROJECT,           /* RETURN/WITH projection */
    CYP_PLAN_AGGREGATE,         /* GROUP BY + aggregation */

    /* Ordering and pagination */
    CYP_PLAN_SORT,              /* ORDER BY */
    CYP_PLAN_SKIP,              /* SKIP n rows */
    CYP_PLAN_LIMIT,             /* LIMIT n rows */
    CYP_PLAN_DISTINCT,          /* Remove duplicates */

    /* Joins and set ops */
    CYP_PLAN_OPTIONAL,          /* OPTIONAL MATCH (left outer join) */
    CYP_PLAN_UNION,             /* UNION [ALL] */
    CYP_PLAN_CARTESIAN,         /* Cross join for disjoint patterns */

    /* Write operations */
    CYP_PLAN_CREATE_NODE,       /* CREATE (n:Label {props}) */
    CYP_PLAN_CREATE_EDGE,       /* CREATE (a)-[:TYPE]->(b) */
    CYP_PLAN_MERGE_NODE,        /* MERGE (n:Label {props}) */
    CYP_PLAN_DELETE_NODE,       /* DELETE n */
    CYP_PLAN_DETACH_DELETE,     /* DETACH DELETE n */
    CYP_PLAN_SET_PROPERTY,      /* SET n.prop = val */
    CYP_PLAN_SET_LABELS,        /* SET n:Label */
    CYP_PLAN_REMOVE_PROPERTY,   /* REMOVE n.prop */
    CYP_PLAN_REMOVE_LABELS,     /* REMOVE n:Label */

    /* Utility */
    CYP_PLAN_UNWIND,            /* UNWIND list AS var */
    CYP_PLAN_LOAD_CSV,          /* LOAD CSV FROM 'url' AS var */
    CYP_PLAN_LOAD_JSONL,        /* LOAD JSONL FROM 'path' AS var */
    CYP_PLAN_PRODUCE_RESULTS,   /* Top-level result production */

    /* Procedure call */
    CYP_PLAN_CALL,              /* CALL procedure YIELD cols */

    /* FOREACH */
    CYP_PLAN_FOREACH,           /* FOREACH (x IN list | updates) */

    /* Subquery */
    CYP_PLAN_CALL_SUBQUERY,     /* CALL { inner query } */

    /* Conditional query composition (Cypher 25) */
    CYP_PLAN_WHEN_ELSE,         /* WHEN condition THEN query ELSE query END */

    /* Approximate nearest-neighbour (ANN) search (optimizer-injected) */
    CYP_PLAN_ANN_SEARCH,        /* Vector similarity search via index */

    /* FOREACH input anchor (provides foreach_feed_rs to MATCH inside FOREACH) */
    CYP_PLAN_FOREACH_INPUT,     /* Anchor: returns foreach feed row */

    /* Empty result (optimizer-injected for dead predicates) */
    CYP_PLAN_EMPTY,             /* Return 0 rows (WHERE false, WHERE 1=0) */

    /* Schema DDL */
    CYP_PLAN_CREATE_CONSTRAINT,
    CYP_PLAN_DROP_CONSTRAINT,
    CYP_PLAN_SHOW_CONSTRAINTS,
    CYP_PLAN_SHOW_TRANSACTIONS,
    CYP_PLAN_CREATE_INDEX,
    CYP_PLAN_DROP_INDEX,
    CYP_PLAN_SHOW_INDEXES,
    CYP_PLAN_SHOW_FUNCTIONS,
    CYP_PLAN_SHOW_PROCEDURES,
    CYP_PLAN_SHOW_SETTINGS,
    CYP_PLAN_CREATE_DATABASE,
    CYP_PLAN_DROP_DATABASE,
    CYP_PLAN_SHOW_DATABASES,
    CYP_PLAN_CREATE_PROCEDURE,
    CYP_PLAN_DROP_PROCEDURE,

    /* TERMINATE TRANSACTIONS */
    CYP_PLAN_TERMINATE_TRANSACTIONS,

    /* Utility commands */
    CYP_PLAN_ANALYZE_GRAPH,

    /* Graph namespace switching */
    CYP_PLAN_USE_GRAPH,

    /* A GQL path selector's choice among a pattern's paths, per pair of
     * end nodes, where no variable-length walk makes it */
    CYP_PLAN_PATH_SELECT
} CypherPlanTag;

/* ============================================================================
 * Variable Binding Entry
 *
 * Tracks which variables are available at each point in the plan. Variables
 * are bound by MATCH patterns, CREATE patterns, UNWIND, and WITH/RETURN AS.
 * ============================================================================ */

typedef enum CypherVarKind
{
    CYP_VAR_NODE,
    CYP_VAR_EDGE,
    CYP_VAR_PATH,
    CYP_VAR_SCALAR    /* WITH expr AS alias, UNWIND list AS x */
} CypherVarKind;

/* The key under which a late-materialized node's stand-in value (a node
 * holding only its id and the keys the plan reads, completed after a
 * top-K Sort; CypherPlanExpand.lm_dst_stub) carries its marker.  A plan
 * that reads a property of this name builds no stand-ins. */
#define PDB_KEY_LM_STUB PDB_KEY_SYS_STUB

typedef struct CypherVarEntry
{
    char           *name;
    int             name_len;   /* strlen(name); precomputed so the hot
                                 * cypher_var_table_lookup loop can do a
                                 * length compare before strcmp. */
    CypherVarKind   kind;
    int             slot;       /* position in row tuple */
    bool            edge_is_list; /* an EDGE variable a variable-length
                                   * relationship binds: a list of
                                   * relationships, typed LIST */
    bool            scalar_is_list_or_map; /* SCALAR backed by a
                                            * LITERAL_LIST/LITERAL_MAP
                                            * expression.  Used by the
                                            * analyzer to flag
                                            * VariableTypeConflict when
                                            * the alias is later
                                            * re-used as a NODE pattern
                                            * variable.  Edge re-use
                                            * (in -[rs*]->) remains
                                            * allowed. */
    bool            scalar_is_literal; /* SCALAR from a literal source —
                                        * used by analyzer to enforce the
                                        * strict SCALAR->NODE/EDGE/PATH
                                        * VariableTypeConflict rule only
                                        * when the value is a literal
                                        * (e.g. WITH 1 AS n).  Inherited
                                        * graph-kind aliases and SCALAR
                                        * derived from non-literal
                                        * expressions (coalesce(...),
                                        * [r1,r2], etc.) leave this false
                                        * so they can flow into a graph
                                        * pattern without conflict. */
} CypherVarEntry;

/*
 * stamp names one version of the table's contents: unique in the backend
 * and never 0 once the table is initialized, renewed by every change to
 * its names (init, add, truncate; a table built by hand restamps itself).
 * A cache that resolves a name against a table keys on the stamp, never
 * on the table's address -- the planner reuses one table for every
 * evaluation of a per-row subquery, with a layout that can differ from
 * the last, and a freed table's address comes back for the next one.
 * A struct copy keeps the stamp, which stays right while neither copy
 * changes.
 */
typedef struct CypherVarTable
{
    CypherVarEntry *entries;
    int             count;
    int             capacity;
    uint64          stamp;
} CypherVarTable;

/* ============================================================================
 * Expression Plan (compiled expression for evaluation)
 *
 * These mirror the AST expression nodes but with resolved variable references
 * (slot numbers instead of names) and validated types.
 * ============================================================================ */

typedef struct CypherExprPlan
{
    CypherAstNode  *ast_expr;   /* the original AST expression */
    bool            is_aggregate;
} CypherExprPlan;

/* ============================================================================
 * Projection Item (for PROJECT and AGGREGATE)
 * ============================================================================ */

typedef struct CypherProjectItem
{
    CypherExprPlan *expr;
    char           *alias;      /* output column name */
    bool            is_aggregate;
} CypherProjectItem;

/* ============================================================================
 * Sort Specification
 * ============================================================================ */

typedef struct CypherSortSpec
{
    CypherExprPlan *expr;
    bool            ascending;
    int             slot_index;     /* >= 0: read directly from row slot (for post-aggregate sort) */
} CypherSortSpec;

/*
 * A coordinate range a geospatial predicate implies on one variable's
 * point: the planner records it on the variable's ScanNodes or on the
 * Expand binding it as destination, and the executor renders it into its
 * SQL with cypher_append_spatial_box_sql under the alias it gives that
 * node's pdb_nodes row.  It is a pre-filter: the predicate stays in the
 * Filter above, so the range keeps every row the predicate would keep.
 */
typedef struct CypherSpatialBox
{
    char   *lat_prop;       /* property read as latitude (WGS-84) or y */
    char   *lon_prop;       /* property read as longitude (WGS-84) or x */
    double  min_lat;
    double  max_lat;
    double  min_lon;
    double  max_lon;
    bool    lon_any;        /* no longitude bound (the range holds a pole) */
    bool    lon_wraps;      /* min_lon > max_lon: the longitude range crosses
                             * the antimeridian, so it is lon >= min_lon OR
                             * lon <= max_lon */
    bool wgs84_offglobe;    /* also keep a point stored off the globe
                             * (|latitude| > 90 or |longitude| > 180): point()
                             * refuses the one and moves the other, which the
                             * bounds above do not describe */
} CypherSpatialBox;

/* ============================================================================
 * Plan Node (base)
 * ============================================================================ */

typedef struct CypherPlanNode CypherPlanNode;

struct CypherPlanNode
{
    CypherPlanTag   tag;
    CypherPlanNode *child;          /* primary child (most nodes have one) */
    CypherPlanNode *right_child;    /* second child (joins, union) */
    int             estimated_rows; /* cost hint */
    int             limit_hint;     /* LIMIT pushdown for early
                                     * termination (Cartesian products, etc).
                                     * -1 = none, >0 = stop after N rows. */
    uint64          walk_mark;      /* the last planner walk that read this
                                     * node (plan_walk_gen): a node reached
                                     * by two paths is read once */
    uint64          pass_mark;      /* the last planner pass that visited
                                     * this node (plan_pass_gen): a pass
                                     * reaching it by a second path skips
                                     * it */

    /* The scope a WITH ends, sealed on the WITH's topmost node.  After the
     * node runs, every variable slot below scope_var_count that is not in
     * scope_keep -- the names the WITH hands on -- is nulled in its rows
     * (cypher_exec_scope_seal), so a later clause that binds a name the
     * WITH dropped never reads what the WITH, or the clauses below it,
     * left in that slot. */
    bool            scope_sealed;
    int            *scope_keep;     /* slots of the names handed on */
    int             scope_keep_count;
    int             scope_var_count; /* variable slots when the WITH was
                                      * planned; later ones are newer names */
    char          **scope_drop;     /* plan time: the names the seal nulls
                                     * (a dead-variable pass may bypass the
                                     * node only when none of them is bound
                                     * below and named above) */
    int            *scope_drop_slots;
    int             scope_drop_count;
    int             scope_import_count; /* slots imported from an outer
                                         * query: bound below by the feed */
    bool            scope_import_base;  /* those imports are a subquery
                                         * expression's base layer: the
                                         * seal keeps them and fills them
                                         * from the feed */
    bool            scope_seal_released; /* a pass proved the seal unneeded
                                          * and bypassed the WITH's Project:
                                          * the executor skips it */
    CypherPlanNode *scope_seal_top; /* plan time: on each node of a
                                     * WITH's own stack, from its top down
                                     * to its Project or Aggregate, the top
                                     * that seals the WITH's scope */
};

/* ============================================================================
 * Specific Plan Nodes
 * ============================================================================ */

/* Scan all nodes, optionally filtered by label(s) */
typedef struct CypherPlanScanNodes
{
    CypherPlanNode  base;
    char           *label;          /* first label (NULL = all nodes), read
                                     * by code that handles one label */
    char          **labels;         /* all labels (NULL = all nodes) */
    int             label_count;    /* number of labels */
    /* Label OR groups (DNF): when label_or_group_count > 0, match ANY group.
     * Each group is an AND-set: match ALL labels in group.
     * Example: :A&B|C → groups={{A,B},{C}} */
    int             label_or_group_count;
    char         ***label_or_groups;    /* [group][label] */
    int            *label_or_group_sizes; /* labels per group */
    char           *variable;       /* variable to bind */
    int             var_slot;
    CypherAstNode  *inline_props;   /* Inline property filter from pattern
                                     * e.g. (n:Person {name: 'Alice'}) */
    CypherAstNode  *scan_where_expr; /* Pushed WHERE predicate on this scan
                                      * e.g. WHERE n.name = 'Alice'
                                      * Pushed into SQL for early filtering */
    int             limit_hint;     /* LIMIT pushdown hint (-1 = none) */
    int64           label_rows;     /* the single label's count-store size
                                     * at plan time (-1 = unknown); gates
                                     * the scan's mapped probe */
    int             skip_hint;      /* SKIP → OFFSET pushdown.
                                     * -1 = none; > 0 = push OFFSET into SQL
                                     * so skipped rows aren't materialized. */
    int64           node_id_filter; /* Direct node_id = X pushdown (-1 = none).
                                     * Uses the primary key index. */
    char           *node_id_param_name; /* When the RHS of id(n)=$p was a
                                     * PARAM (the literal normalizer's
                                     * rewrite of a literal), the
                                     * planner stores the param name here and
                                     * leaves node_id_filter at -1.  Executor
                                     * resolves to int64 via ctx->params at
                                     * scan time and uses the same SQL path
                                     * as the literal id_filter case. */
    int64          *id_list_filter; /* Direct node_id IN (X,Y,Z) pushdown (NULL = none).
                                     * Uses primary key index for
                                     * multi-ID lookup instead of full table scan.
                                     * Populated from WHERE id(n) IN [list] or
                                     * WHERE n._id IN [list] patterns. */
    int             id_list_count;  /* Number of IDs in id_list_filter. */
    char           *id_subquery_sql; /* Cross-engine planning:
                                     * when WHERE has `id(n) IN pdb_sql(<lit>)`,
                                     * the planner stores the literal SQL text
                                     * here.  Executor emits
                                     * `AND node_id IN (<sql>)` so Postgres
                                     * treats the whole thing as one query —
                                     * semi-join inlined into the ScanNodes SQL.
                                     * Independent of node_id_filter /
                                     * node_id_param_name; ANDs with them
                                     * if multiple are set. */
    bool            id_subquery_sql_negated; /* When true, executor emits
                                     * `AND node_id NOT IN (<sql>)` instead.
                                     * Set when the planner recognized
                                     * `NOT (id(n) IN pdb_sql(...))`. */
    char           *id_subquery_sql_param_name; /* When the pdb_sql arg
                                     * was a $param (Cypher-side bound
                                     * parameter), the planner stores the
                                     * param name here and id_subquery_sql
                                     * stays NULL.  Executor resolves to
                                     * a text from ctx->params at emit
                                     * time.  Either field may be set,
                                     * not both. */
    /* Sort hint: when parent is Sort, propagate ORDER BY for SQL pushdown.
     * Lets PostgreSQL use covering B-tree indexes for WHERE + ORDER BY
     * and top-N heapsort instead of materializing + qsort in C. */
    CypherSortSpec *sort_hints;
    int             sort_hint_count;
    bool            skip_node_props; /* Node property skip hint.
                                      * When true, fetch NULL::jsonb instead of
                                      * properties — the node is only used as
                                      * src for an Expand and its properties are
                                      * never referenced downstream. */
    CypherSpatialBox *spatial_box;  /* Geospatial pre-filter on this
                                     * scan's node (NULL = none), from
                                     * distance(), point.withinDistance()
                                     * or point.withinBBox(). */
    /* Anti-join pushdown.
     * NOT EXISTS pattern pushed into scan SQL as
     * AND NOT EXISTS (SELECT 1 FROM pdb_edges ...) to enable anti-join
     * instead of per-row SPI SubPlan evaluation. */
    /* USING INDEX/SCAN hints from MATCH clause.
     * index_hint_property: force @> containment for this property (GIN-indexable).
     * scan_hint: suppress index optimizations, force sequential scan. */
    char           *index_hint_property;  /* property name for USING INDEX, or NULL */
    char           *index_hint_label;     /* label for USING INDEX, or NULL */
    bool            scan_hint;            /* USING SCAN — force label scan, no index */
    int             anti_join_count;
    char         ***anti_join_edge_types;    /* [i][j] = edge type j of hint i */
    int            *anti_join_edge_type_counts;
    CypherRelDir   *anti_join_directions;
    char         ***anti_join_dst_labels;    /* [i][j] = dst label j of hint i */
    int            *anti_join_dst_label_counts;
    /* Single-node named path: when MATCH p = (n) binds p to a bare
     * node pattern, the scan writes a length-1 path JSONB to this
     * slot.  -1 when no path variable is bound to this scan. */
    int             path_slot;
} CypherPlanScanNodes;

/* A selection that a chain of Expands run as one store walk may make,
 * for a chain under the shape
 * "ORDER BY keys, WITH grouping keys and head(collect(...)) only, ORDER
 * BY with a top-K" (optimize_latest_topk): the paths that can reach the
 * answer are each group's first under the first ORDER BY, of the K
 * groups first under the second.  A key is a property of a chain hop's
 * edge or of a chain position's node; position 0 is the first hop's
 * source, position h hop h's destination. */
#define CYPHER_LATEST_MAX 8

typedef struct CypherLatestKey
{
    bool        edge;           /* hop pos's edge, else position pos's node */
    int8        pos;
    bool        desc;
    char       *key;
} CypherLatestKey;

typedef struct CypherLatestTopK
{
    int         hops;           /* the chain it was planned for, hop 1 */
    struct CypherPlanExpand *hop[CYPHER_LATEST_MAX];   /* first */
    int         k;
    int         ngroup;         /* the positions a group is keyed by */
    int8        group_pos[CYPHER_LATEST_MAX];
    int         nhead;          /* the positions the heads' values hold */
    int8        head_pos[CYPHER_LATEST_MAX];
    int         n1;             /* the first ORDER BY: a group's first */
    CypherLatestKey s1[CYPHER_LATEST_MAX];
    int         n2;             /* the second: the K groups */
    CypherLatestKey s2[CYPHER_LATEST_MAX];
} CypherLatestTopK;

/* Expand edges from a bound node */
typedef struct CypherPlanExpand
{
    CypherPlanNode  base;
    char          **edge_types;     /* NULL = all types */
    int             edge_type_count;
    CypherRelDir    direction;
    bool            same_src_dst;   /* self-loop: (e)-[r]->(e) — placed here for alignment */
    bool            dst_already_bound; /* the destination variable was bound
                                        * before this pattern was planned (a
                                        * closure such as (a)->(b)->(a), or a
                                        * node carried through WITH).  False
                                        * means the planner proved the name
                                        * fresh: whatever the row's slot holds
                                        * is a previous binding of the same
                                        * name that a projection has since
                                        * scoped away, never a constraint.
                                        * The executor's data-driven "bound
                                        * destination" tests run only when
                                        * this is set. */
    bool            exists_only;    /* planner-proven existence witness --
                                     * dst/edge invisible above a multiplicity-
                                     * collapsing boundary; emit each input row
                                     * at most once via one batched semi probe */
    char           *src_var;        /* source node variable */
    int             src_slot;
    char           *edge_var;       /* edge variable (NULL if anonymous) */
    int             edge_slot;
    int             pattern_seq;    /* the MATCH clause this hop belongs to:
                                     * relationship uniqueness holds within
                                     * one clause, not across clauses */
    char           *dst_var;        /* destination node variable */
    int             dst_slot;
    char           *path_var;       /* named path variable (NULL if anonymous) */
    int             path_slot;      /* slot for path JSONB array (-1 if none) */
    char           *src_label;      /* first src label (NULL = any) — used by the
                                     * cardinality estimator for (src,rel,dst)
                                     * triple lookups in pdb_triple_counts.
                                     * Not consulted by execution. */
    char           *dst_label;      /* first dst label (NULL = any), read by
                                     * code that handles one label */
    char          **dst_labels;     /* all dst labels (NULL = any) */
    int             dst_label_count;
    CypherAstNode  *dst_inline_props; /* Inline property filter on dst node
                                       * e.g. (n)-[:R]->(m:Label {key: 'val'}) */
    CypherAstNode  *dst_where_expr;   /* Pushed WHERE predicate on dst node
                                        * e.g. WHERE country.name = 'Germany'
                                        * Pushed into SQL for early filtering */
    char           *dst_id_subquery_sql; /* Cross-engine planning:
                                          * when WHERE has
                                          *   `id(b) IN pdb_sql(<lit>)`
                                          * for the dst variable b of this
                                          * Expand, the planner stores the
                                          * literal SQL text here.  Executor
                                          * emits
                                          *   AND n_dst.node_id IN (<sql>)
                                          * into the JOIN ... WHERE so
                                          * Postgres pre-filters neighbors
                                          * inside the same indexed query.
                                          * Mirror of CypherPlanScanNodes's
                                          * id_subquery_sql for Expand dst. */
    bool            dst_id_subquery_sql_negated; /* When true, executor emits
                                          * NOT IN instead of IN.  Set when
                                          * the planner recognized
                                          * NOT (id(b) IN pdb_sql(...)). */
    char           *dst_id_subquery_sql_param_name; /* PARAM-form mirror of
                                          * id_subquery_sql_param_name on
                                          * the source ScanNodes side. */
    CypherAstNode  *edge_inline_props; /* Inline property filter on edge
                                        * e.g. (n)-[:R {weight: 1}]->(m) */
    CypherAstNode  *edge_where_expr;  /* Pushed WHERE predicate on edge
                                        * e.g. WHERE w.workFrom < 2010 */
    int             limit_hint;        /* LIMIT pushdown hint (-1 = none).
                                        * Expand stops after emitting this
                                        * many rows. */
    /* Sort hint: when parent is Sort and keys reference dst_var,
     * push ORDER BY into the Expand SQL, so an index on the sort key
     * can serve a graph hop's ORDER BY. */
    CypherSortSpec *sort_hints;
    int             sort_hint_count;
    /* Key prune: the Sort above orders first by
     * key_prune_var.key_prune_prop -- any variable of a chain of hops run
     * as one store walk, not only this hop's dst -- and a LIMIT keeps
     * key_prune_k rows.  The walk's emission fetches only the survivors
     * whose key is among the k smallest (largest when desc) DISTINCT
     * values; the Sort, Distinct and Limit above finish.  0 = none. */
    const char     *key_prune_var;
    const char     *key_prune_prop;
    bool            key_prune_desc;
    int             key_prune_k;
    bool            dedup_hint;     /* DISTINCT pushdown hint.
                                     * When true, use DISTINCT ON (n.node_id)
                                     * in the Expand SQL to eliminate duplicates
                                     * early before fetching properties. */
    bool            skip_dst_props; /* Dst property skip hint.
                                     * When true, fetch NULL::jsonb instead of
                                     * n.properties — the dst node is only used
                                     * as src for the next Expand and its
                                     * properties are never referenced downstream. */
    char          **dst_prop_keys;  /* When not NULL: the only keys anything
                                     * above reads of the destination (as
                                     * dst.k), so a store-served hop may build
                                     * the node with those keys alone. */
    int             dst_prop_key_count;
    bool            lm_dst_stub;    /* Late materialization: the destination
                                     * is built as a stand-in value carrying
                                     * only lm_dst_keys (and its identity) up
                                     * to a top-K Sort that replaces it with
                                     * the whole node
                                     * (CypherPlanSort.lm_rehydrate). */
    char          **lm_dst_keys;
    int             lm_dst_key_count;
    int             lm_k;           /* the rows the rehydrating Sort keeps */
    CypherLatestTopK *latest;       /* On a chain's last hop: the selection
                                     * its emission may make (NULL: none) */
    bool            skip_edge_props; /* Edge property skip hint.
                                      * When true, fetch NULL::jsonb instead of
                                      * e.properties — the edge variable is
                                      * anonymous or never referenced downstream. */
    bool            index_only_hint; /* Index-only scan hint.
                                      * When true, edge_var is anonymous with no
                                      * path variable and skip_edge_props is set,
                                      * so e.edge_id can be replaced with 0::bigint
                                      * to enable index-only scans on the covering
                                      * index (from_node, edge_type) INCLUDE (to_node). */
    bool            backfill_src_props; /* the child VarExpand
                                         * emits stubs, values holding only
                                         * _id, for this
                                         * Expand's src var (its props are
                                         * referenced only ABOVE this node).
                                         * After the distribution loop —
                                         * whatever path served — the
                                         * executor batch-fetches properties
                                         * for the DISTINCT src ids present
                                         * in the OUTPUT rows (survivors
                                         * only) and replaces the stubs.
                                         * Set together with the child's
                                         * skip_dst_props; the pairing is
                                         * the correctness proof.  Also set
                                         * with a child Expand's
                                         * stub_dst_props. */
    bool            stub_dst_props; /* The parent Expand reads this
                                     * Expand's dst only as its src id and
                                     * backfills it (backfill_src_props):
                                     * the dst is referenced above that
                                     * parent alone.  The expand SQL then
                                     * fetches no properties -- but only
                                     * while the parent's own exec_expand
                                     * runs this node (ctx->expand_stub_*),
                                     * whose backfill every route reaches;
                                     * any other executor gets whole nodes. */
    bool            edge_already_bound; /* Edge variable bound by an earlier
                                         * clause (e.g. WITH r1 AS r2; MATCH
                                         * (a)-[r2]->(b)).  The executor pins
                                         * the SQL e.edge_id to the input row's
                                         * edge slot's _id so this Expand only
                                         * matches the previously-bound edge.
                                         * Without this, the second MATCH
                                         * scans all edges. */
    int             sample_limit;    /* Per-source-node neighbor sampling limit.
                                      * 0 = no limit (default).
                                      * When >0, each source node emits at most
                                      * this many expanded rows. */
    CypherSpatialBox *spatial_box;  /* Geospatial pre-filter on the
                                     * destination node (NULL = none). */
    /* Triadic closure semi-join hint.
     * When triadic_src_var is set, try_multihop_collapse generates
     * AND EXISTS (SELECT 1 FROM pdb_edges WHERE from_node = <src>
     *   AND to_node = <dst> AND edge_type = <type>)
     * to push pattern predicates like WHERE (a)-[:KNOWS]->(c) into SQL.
     * This avoids per-row EXISTS evaluation via SPI.  The planner took
     * the predicate out of the WHERE: every other path that serves this
     * hop leaves it to exec_expand, which tests triadic_pred on each row
     * the collapse did not test. */
    char           *triadic_src_var;     /* Source var of closure edge */
    char           *triadic_dst_var;     /* Destination var of closure edge */
    char          **triadic_edge_types;  /* Edge types for closure */
    int             triadic_edge_type_count;
    CypherRelDir    triadic_direction;   /* Direction of closure edge */
    CypherExprPlan *triadic_pred;        /* the WHERE's EXISTS itself */
    /* Anti-join pushdown.
     * NOT EXISTS pattern on dst_var pushed into expand SQL as
     * AND NOT EXISTS (SELECT 1 FROM pdb_edges ...) for anti-join. */
    int             anti_join_count;
    char         ***anti_join_edge_types;
    int            *anti_join_edge_type_counts;
    CypherRelDir   *anti_join_directions;
    char         ***anti_join_dst_labels;
    int            *anti_join_dst_label_counts;
} CypherPlanExpand;

/* Variable-length path */
typedef struct CypherPlanVarExpand
{
    CypherPlanNode  base;
    char          **edge_types;
    int             edge_type_count;
    CypherRelDir    direction;
    int             min_hops;
    int             max_hops;       /* -1 = unbounded */
    char           *src_var;
    int             src_slot;
    char           *edge_var;       /* edge variable name (NULL if anonymous) */
    int             edge_slot;      /* slot for edge list (-1 if no edge var) */
    int             pattern_seq;    /* the MATCH clause this hop belongs to */
    char           *dst_var;
    int             dst_slot;
    char           *dst_label;      /* first dst label (NULL = any), read by
                                     * code that handles one label */
    char          **dst_labels;     /* all dst labels (NULL = any) */
    int             dst_label_count;
    int64           target_node_id; /* Known target node ID for early termination (-1 = unknown) */
    CypherAstNode  *dst_inline_props; /* Inline property filter on dst node
                                        * e.g. (a)-[*1..3]->(b:Label {key: 'val'}) */
    CypherAstNode  *dst_where_expr; /* Pushed WHERE predicate on dst node */
    CypherAstNode  *edge_inline_props; /* Inline property filter on edges
                                        * e.g. [r:TYPE*1..3 {weight: 1}] */
    CypherAstNode  *edge_where_expr;   /* Pushed WHERE predicate on edge
                                        * e.g. WHERE r.weight > 5
                                        * Pushed into SQL for each BFS hop */
    int            *sibling_rel_slots; /* TRAIL across pattern elements: slots
                                        * of OTHER named relationship variables
                                        * in the same path pattern.  Per input
                                        * row, the executor excludes their
                                        * bound edge ids from this segment's
                                        * expansion — a var-length segment must
                                        * not re-traverse a relationship bound
                                        * by a sibling element (openCypher
                                        * TCK scenario Match4 [7]).
                                        * NULL when none. */
    int             sibling_rel_slot_count;
    int             limit_hint;     /* LIMIT pushdown hint (-1 = none).
                                     * BFS stops after emitting this many rows. */
    char           *path_var;       /* named path variable (NULL if anonymous) */
    int             path_slot;      /* slot for path JSONB array (-1 if none) */
    bool            use_dfs;        /* true = DFS traversal (*dfs), false = BFS (default) */
    bool            same_src_dst;   /* true when src_var == dst_var (cycle-only match) */
    bool            dst_already_bound; /* as CypherPlanExpand.dst_already_bound */
    bool            edge_already_bound; /* the relationship variable holds a
                                         * list an earlier clause bound: the
                                         * walk is that list, on every row
                                         * (exec_var_expand_bound_list) */
    bool            skip_dst_props; /* Skip destination JSONB when
                                     * dst_var is anonymous or unreferenced */
    bool            skip_edge_props; /* Skip edge JSONB when
                                      * edge_var is anonymous or unreferenced */
    bool            dedup_dst_global; /* Cross-source dedup hint.
                                       * When true, VarExpand emits each
                                       * (dst_id) at most once across all
                                       * sources — safe only when src_var,
                                       * edge_var, and path_var are all
                                       * unreferenced downstream.  Cuts
                                       * emission for many-source -> few-dst
                                       * patterns (e.g. a walk grouped by a
                                       * property of the source's city that
                                       * returns count(DISTINCT b)). */
    bool            list_read_above; /* a hop of the walk's MATCH clause
                                      * above it could bind one of its
                                      * relationships and reads the walk's
                                      * list to keep off them: every trail
                                      * to an end matters, so the walk
                                      * never emits one end once
                                      * (attach_clause_siblings) */
    CypherAstNode  *node_filter_expr; /* Intermediate node property
                                       * filter pushed from ALL(x IN nodes(p)
                                       * WHERE x.prop = val). Applied at ALL BFS
                                       * depths to prune frontier early. */
    int             edge_quant;       /* Q(x IN r WHERE pred) from the Filter
                                       * directly above, decided once per
                                       * distinct edge by the walk's path
                                      * emitter:
                                       * 0 none, 1 any, 2 all, 3 none, 4 single.
                                       * The Filter keeps its predicate and
                                       * passes through only when the emitter
                                       * reports every row decided. */
    char           *edge_quant_var;   /* the iteration variable (x) */
    CypherAstNode  *edge_quant_pred;  /* pred, referencing only x */
    CypherAstNode  *edge_quant_expr;  /* the quantifier node itself, as it
                                       * sits in the Filter's conjunction */
    bool            edge_quant_sole_reader; /* proven in column pruning: above
                                       * this node nothing but the pushed
                                       * quantifier references the edge var
                                       * and there is no path variable -- the
                                       * emitter may decide the quantifier
                                       * without materialising the edges */
    int             path_semantics;   /* GQL path semantics (CypherPathSemantics).
                                       * 0=TRAIL (default, no repeated edges),
                                       * 1=WALK (allow all repeats),
                                       * 2=ACYCLIC (no repeated nodes),
                                       * 3=SIMPLE (alias for ACYCLIC). */
    int             shortest_mode;    /* GQL SHORTEST quantifier (CypherShortestMode).
                                       * 0=NONE, 1=ANY, 2=ALL, 3=K.
                                       * When != 0, BFS stops at shortest path(s). */
    int             shortest_k;       /* k value for SHORTEST K mode. */
    int             shortest_end_slot; /* A selection's hidden slot no input
                                       * row binds, where each length of the
                                       * search by length writes its path's
                                       * end; the driver matches the end
                                       * against a bound end, a target id or
                                       * the source of a cycle itself.  -1
                                       * without a selector. */
    bool            shortest_legacy;  /* the selection is shortestPath()'s or
                                       * allShortestPaths()'s: a lower bound
                                       * above 1 is refused, as Neo4j refuses
                                       * it there and only there */
    CypherExprPlan *select_filter;    /* the conjuncts of the MATCH's WHERE
                                       * that read the walk, apply before
                                       * the selection (a relationship's
                                       * inline WHERE; under shortestPath()
                                       * the whole WHERE) and that the walk
                                       * does not render: each path passes
                                       * them before the selection counts
                                       * it.  The Filter above keeps the
                                       * whole WHERE.  NULL otherwise. */
    CypherExprPlan *select_row_filter; /* under shortestPath() and
                                       * allShortestPaths(): the conjuncts
                                       * of the MATCH's WHERE that read
                                       * neither the walk's relationships
                                       * nor its path.  Each holds for all
                                       * of a row's paths or for none, a
                                       * filter on the row before its
                                       * search; read with the end written
                                       * as the start, they decide whether
                                       * the start is one of the row's
                                       * ends.  The Filter above keeps the
                                       * whole WHERE.  NULL otherwise. */
} CypherPlanVarExpand;

/* Filter (WHERE) */
typedef struct CypherPlanFilter
{
    CypherPlanNode  base;
    CypherExprPlan *predicate;
    int             limit_hint;     /* Lazy OR filter.
                                     * When > 0, stop evaluating after
                                     * this many matching rows.  Set by
                                     * LIMIT pushdown when Limit is above
                                     * Filter.  -1 = none (evaluate all). */
} CypherPlanFilter;

/* Projection (RETURN/WITH items) */
typedef struct CypherPlanProject
{
    CypherPlanNode      base;
    CypherProjectItem  *items;
    int                 item_count;
    bool                return_star;
    bool                is_final_return;  /* true for RETURN, false for WITH */
    bool               *item_dead;        /* Dead variable pruning.
                                           * When non-NULL, item_dead[i] == true
                                           * means the projection item is never
                                           * referenced downstream and the executor
                                           * can skip evaluating it. */
    int                *clear_slots;      /* Slots to NULL out on each output
                                           * row (WITH scope reset for vars
                                           * not projected — openCypher TCK
                                          * scenario With7 [1]).  */
    int                 clear_slot_count;
    char              **clear_names;      /* The names of clear_slots, one
                                           * for one: the planner reads them
                                           * to stop a search where a name's
                                           * scope ends (plan_ends_scope);
                                           * the executor reads the slots. */
    int                *star_hidden_slots; /* RETURN *: slots of variables
                                            * out of scope there, which it
                                            * does not list */
    int                 star_hidden_count;
} CypherPlanProject;

/* Aggregation (GROUP BY + aggregate functions) */
typedef struct CypherPlanAggregate
{
    CypherPlanNode      base;
    CypherProjectItem  *group_keys;     /* non-aggregate items */
    int                 group_count;
    CypherProjectItem  *agg_items;      /* aggregate items */
    int                 agg_count;
    /* Sort hint: when parent is Sort, propagate ORDER BY for SQL pushdown.
     * Allows try_aggregate_pushdown / try_dst_grouped_pushdown to append
     * ORDER BY to the generated SQL, letting PostgreSQL use index-ordered
     * scans and top-N heapsort instead of materializing + qsort in C. */
    CypherSortSpec     *sort_hints;
    int                 sort_hint_count;
    int                 limit_hint;     /* LIMIT pushdown hint (-1 = none) */
    bool               *item_identity_only; /* per agg item, or NULL: a
                                     * collect(v) whose list everything above
                                     * only counts, or probes by identity
                                     * (optimize_collect_identity), so it is no
                                     * use of v's properties */
} CypherPlanAggregate;

/* Sort (ORDER BY) */
typedef struct CypherPlanSort
{
    CypherPlanNode  base;
    CypherSortSpec *specs;
    int             spec_count;
    bool            lm_rehydrate;   /* Late materialization: replace the
                                     * stand-in values below with whole
                                     * objects in the rows this (top-K) sort
                                     * keeps. */
    int             top_k;          /* Top-K optimization: if > 0, truncate output
                                     * to this many rows after sorting. Set by
                                     * optimizer when Limit is above Sort with
                                     * only Projects and a literal Skip between:
                                     * operators that keep every row. */
    int             bound_k;        /* The K of a Limit above, reached through
                                     * those and a DISTINCT, or 0.  No cut: a
                                     * bound for passes that keep a superset
                                     * of the rows the Limit can keep (the key
                                     * prune, CypherPlanExpand.key_prune_k).
                                    * >= top_k whenever top_k is set. */
    int             distinct_cut_k; /* The K of a Limit above a DISTINCT over
                                     * a projection holding every sort key, or
                                     * 0.  The Sort keeps the rows through the
                                     * last tying the K-th distinct key: the
                                     * first K distinct rows are among them. */
    bool            sort_pushed_down;  /* True when sort hints were
                                        * pushed into child ScanNodes/Expand SQL.
                                        * Executor skips in-memory qsort (child
                                        * result set is pre_sorted). */
    bool            sort_with_predicates;  /* True when sort hints
                                            * coexist with pushed WHERE predicates
                                            * on the same target node. */
} CypherPlanSort;

/* Skip */
typedef struct CypherPlanSkip
{
    CypherPlanNode  base;
    CypherExprPlan *count_expr;
    bool            pushed_down;    /* OFFSET pushed into SQL,
                                     * skip executor should be a no-op. */
} CypherPlanSkip;

/* Limit */
typedef struct CypherPlanLimit
{
    CypherPlanNode  base;
    CypherExprPlan *count_expr;
} CypherPlanLimit;

/*
 * PathSelect -- a GQL path selector over a path pattern that is not a
 * single variable-length relationship (VarExpand selects those itself,
 * by length where a node-visited search cannot: exec_var_expand_select).
 * The child's rows are the pattern's paths; per partition -- the values
 * the rows carried in from before the MATCH (key_vars) and the path's
 * start and end nodes -- it keeps:
 *   ANY (1) / K: the k shortest, ties in arrival order;
 *   ALL (2):     every path of the least length.
 * A path's length is fixed_hops plus the length of each variable-length
 * relationship's list (varlen_vars).
 */
typedef struct CypherPlanPathSelect
{
    CypherPlanNode  base;
    int             select_mode;    /* CypherShortestMode: 1 ANY, 2 ALL, 3 K */
    int             select_k;       /* paths kept per partition (ANY: 1) */
    char           *start_var;      /* the path's first node */
    char           *end_var;        /* the path's last node */
    int             fixed_hops;     /* fixed-length relationships */
    char          **varlen_vars;    /* each variable-length relationship */
    int             n_varlen;
    char          **key_vars;       /* bound before the MATCH */
    int             n_key;
} CypherPlanPathSelect;

/* Union / Except / Intersect */
typedef struct CypherPlanUnion
{
    CypherPlanNode  base;
    bool            union_all;      /* true for UNION ALL; set_op_kind says
                                     * which operation this is */
    CypherSetOpKind set_op_kind;    /* full set operation type */
} CypherPlanUnion;

/* Cartesian product (cross join for disjoint patterns).
 *
 * Default shape: materialize left × right and emit every pair.  When
 * the planner sets correlated_nl=true, the right subtree references a
 * variable bound by the left, so the executor loops over left rows and
 * re-executes right per row with ctx->foreach_feed_rs set — turning an
 * O(N²) cross product into N indexed point lookups. */
typedef struct CypherPlanCartesian
{
    CypherPlanNode  base;
    bool            correlated_nl;  /* if true, executor uses a correlated
                                     * nested loop */
} CypherPlanCartesian;

/* Create node */
typedef struct CypherPlanCreateNode
{
    CypherPlanNode  base;
    char           *variable;
    char          **labels;
    int             label_count;
    CypherAstNode  *properties;     /* AST map literal */
    bool            var_bound_before; /* the element names a binding in
                                       * scope (CypherAstNodePattern.
                                       * bound_before): it creates nothing,
                                       * and bound to null its relationship
                                       * raises */
    /* The last create of a named path (CREATE p = ...): the path's
     * variable and its elements' variables in order, the path bound from
     * them on each row.  NULL / 0 otherwise. */
    char           *path_var;
    char          **path_elems;
    int             path_elem_count;
    /* No row this node returns is read: it sits directly under the
     * statement's ProduceResults (no RETURN, no path), so its variable's
     * node value is not built (optimize_create_unread). */
    bool            var_unread;
} CypherPlanCreateNode;

/* Merge node (extends CreateNode with ON CREATE/ON MATCH SET plans) */
typedef struct CypherPlanMergeNode
{
    CypherPlanNode  base;
    char           *variable;
    char          **labels;
    int             label_count;
    CypherAstNode  *properties;     /* AST map literal */
    /* Optional relationship merge fields (3-element pattern: node-rel-node) */
    char           *rel_variable;   /* NULL for node-only MERGE */
    char           *rel_type;
    int             rel_direction;  /* CYP_REL_RIGHT/LEFT/BOTH */
    CypherAstNode  *rel_properties;
    char           *end_variable;
    char          **end_labels;
    int             end_label_count;
    CypherAstNode  *end_properties;
    /* ON CREATE SET plans */
    CypherPlanNode **on_create_plans;
    int              on_create_count;
    /* ON MATCH SET plans */
    CypherPlanNode **on_match_plans;
    int              on_match_count;
    /* Named path: MERGE p = (...) — writes {"_path":[...]} to slot. */
    char            *path_var;
    int              path_slot;
    /* A path MERGE (any shape but a node, or one relationship between two
     * nodes bound before): the whole pattern matched over the input row
     * (path_match), or, when nothing matches, created (path_create); each
     * starts from a CYP_PLAN_FOREACH_INPUT anchor fed the row.  The locks
     * name every node pattern not bound before and every relationship
     * between two nodes bound before (a relationship with a new endpoint is
     * held by that endpoint's lock).  NULL / 0 for the other shapes. */
    CypherPlanNode  *path_match;
    CypherPlanNode  *path_create;
    struct CypherMergePathLock *path_locks;
    int              path_lock_count;
    /* The pattern's shape lets the rows that create be written together:
     * no element bound before the MERGE, no variable named twice, every
     * relationship directed, no path variable.  path_props: each element's
     * property map (NULL where it has none), for the executor's test that
     * they are built from values alone. */
    bool             path_batch_shape;
    CypherAstNode  **path_props;
    int              path_prop_count;
} CypherPlanMergeNode;

/* One lock of a path MERGE: a node pattern (labels and properties) or a
 * relationship between two bound nodes (type, endpoint variables,
 * properties). */
typedef struct CypherMergePathLock
{
    bool            is_rel;
    char          **labels;
    int             label_count;
    char           *rel_type;
    char           *start_var;
    char           *end_var;
    CypherAstNode  *properties;     /* AST map, or NULL */
} CypherMergePathLock;

/* Create edge */
typedef struct CypherPlanCreateEdge
{
    CypherPlanNode  base;
    char           *variable;
    char           *edge_type;
    char           *src_var;
    char           *dst_var;
    CypherRelDir    direction;
    CypherAstNode  *properties;
    /* As CypherPlanCreateNode's: a named path's binding, on its last
     * create. */
    char           *path_var;
    char          **path_elems;
    int             path_elem_count;
} CypherPlanCreateEdge;

/* Delete */
typedef struct CypherPlanDelete
{
    CypherPlanNode  base;
    CypherExprPlan **exprs;
    int              expr_count;
    bool             detach;
} CypherPlanDelete;

/* Set property */
typedef struct CypherPlanSetProp
{
    CypherPlanNode  base;
    CypherExprPlan *target;
    CypherExprPlan *value;
    bool            is_merge;     /* true for += (property merge) */
} CypherPlanSetProp;

/* Set label */
typedef struct CypherPlanSetLabels
{
    CypherPlanNode  base;
    char           *variable;
    char           *label;        /* new label to set (single-label design) */
    int             var_slot;     /* variable table slot */
} CypherPlanSetLabels;

/* Remove property */
typedef struct CypherPlanRemoveProp
{
    CypherPlanNode  base;
    CypherExprPlan *target;
} CypherPlanRemoveProp;

/* Remove label */
typedef struct CypherPlanRemoveLabels
{
    CypherPlanNode  base;
    char           *variable;
    char           *label;            /* primary label (first) */
    char          **extra_labels;     /* additional labels for n:A:B (NULL if 1) */
    int             extra_label_count;
    int             var_slot;
} CypherPlanRemoveLabels;

/* Unwind */
typedef struct CypherPlanUnwind
{
    CypherPlanNode  base;
    CypherExprPlan *list_expr;
    char           *alias;
    int             var_slot;
} CypherPlanUnwind;

/* Load CSV */
typedef struct CypherPlanLoadCsv
{
    CypherPlanNode  base;
    CypherExprPlan *url_expr;       /* file path expression */
    char           *alias;          /* row variable name */
    int             var_slot;       /* variable table slot */
    bool            with_headers;   /* true if WITH HEADERS */
    char           *null_string;    /* if set, fields matching this become null */
} CypherPlanLoadCsv;

/* Load JSONL */
typedef struct CypherPlanLoadJsonl
{
    CypherPlanNode  base;
    CypherExprPlan *path_expr;      /* file path expression */
    char           *alias;          /* row variable name */
    int             var_slot;       /* variable table slot */
} CypherPlanLoadJsonl;

/* Produce results (top-level wrapper) */
typedef struct CypherPlanProduceResults
{
    CypherPlanNode      base;
    CypherProjectItem  *columns;
    int                 column_count;
    bool                finish;     /* the statement ends in FINISH: it
                                     * returns no row, whatever it projects */
} CypherPlanProduceResults;

/* Procedure call */
typedef struct CypherPlanCall
{
    CypherPlanNode  base;
    char           *procedure_name;     /* e.g. "pdb_pagerank" */
    char           *display_name;       /* as the query wrote it; NULL for
                                         * one the parser built */
    CypherExprPlan **arg_exprs;         /* planned argument expressions */
    int             arg_count;
    char          **yield_items;        /* column names to yield */
    int            *yield_slots;        /* variable table slots */
    int             yield_count;
    bool            yield_star;         /* YIELD * — emit all proc cols */
    /* Not a query's only clause (or a subquery body): a procedure with
     * outputs called here must name them with YIELD.  The planner refuses
     * a built-in without YIELD; a user procedure's outputs are in
     * pdb_user_procedures, which exec_call reads before the input. */
    bool            in_query;
    /* User-defined procedure support: when is_user_procedure=true,
     * exec_call looks the procedure's declaration and stored rows up in
     * pdb_user_procedures at runtime.  Catalog-declared yield names are
     * copied into
     * declared_yield_names so the executor can match YIELDed columns
     * against the procedure's actual output columns. */
    bool            is_user_procedure;
    char          **declared_yield_names;  /* from pdb_user_procedures */
    int             declared_yield_count;
} CypherPlanCall;

/* CREATE PROCEDURE — stores declaration; executor INSERTs into catalog. */
typedef struct CypherPlanCreateProcedure
{
    CypherPlanNode  base;
    char           *procedure_name;
    char          **arg_names;
    char          **arg_types;
    bool           *arg_nullable;
    int             arg_count;
    char          **yield_names;
    char          **yield_types;
    bool           *yield_nullable;
    int             yield_count;
} CypherPlanCreateProcedure;

/* DROP PROCEDURE */
typedef struct CypherPlanDropProcedure
{
    CypherPlanNode  base;
    char           *procedure_name;
    bool            if_exists;
} CypherPlanDropProcedure;

/* FOREACH */
typedef struct CypherPlanForeach
{
    CypherPlanNode    base;
    CypherExprPlan   *list_expr;
    char             *variable;
    int               var_slot;
    CypherPlanNode  **update_plans;   /* array of inner plan trees */
    int               update_count;
} CypherPlanForeach;

/* CALL { inner_query } — subquery block */
typedef struct CypherPlanCallSubquery
{
    CypherPlanNode    base;
    CypherPlanNode   *inner_plan;      /* planned inner query */
    CypherVarTable    inner_vars;      /* variables from inner plan */
    char            **import_vars;     /* variable names imported from outer */
    int              *import_outer_slots; /* outer var table slots for imports */
    int              *import_inner_slots; /* inner var table slots for imports */
    int               import_count;
    char            **return_aliases;  /* RETURN aliases from inner query */
    int              *return_slots;    /* slots in outer row for results */
    int              *return_inner_slots; /* slots in inner var table for results */
    int               return_count;
    bool              optional;           /* true for OPTIONAL CALL {} */
    bool              unit;              /* the body ends without RETURN (or with
                                          * FINISH): it runs for its effects, and
                                          * each outer row passes through once */
    bool              in_transactions;   /* batch execution with subtransactions */
    int               batch_size;        /* rows per batch (0 = default 1000) */
    CypherOnErrorMode on_error;          /* error handling mode */
    bool              report_status;     /* REPORT STATUS AS <var> */
    int               status_slot;       /* the status map's outer slot, or -1 */
} CypherPlanCallSubquery;

/* WHEN condition THEN query ELSE query END — Cypher 25 conditional composition */
typedef struct CypherPlanWhenElse
{
    CypherPlanNode    base;            /* base.child = preceding clause plan */
    CypherExprPlan   *condition;       /* compiled boolean condition */
    CypherPlanNode   *then_plan;       /* plan for THEN branch */
    CypherPlanNode   *else_plan;       /* plan for ELSE branch (may be NULL) */
    char            **return_aliases;  /* RETURN column names */
    int              *return_slots;    /* outer var table slots for results */
    int              *return_inner_slots; /* inner var table slots for results */
    int               return_count;
} CypherPlanWhenElse;

/* ANN (Approximate Nearest Neighbor) search - injected by the optimizer, when
 * plexaridb.optimizer_vector_search is on (off by default), for
 * cosineSimilarity/euclideanDistance in Sort+Limit patterns.  Replaces
 * ScanNodes and routes to pdb_vector_search() for HNSW acceleration; it ranks
 * the STORED embeddings, not the property the query names. */
typedef struct CypherPlanAnnSearch
{
    CypherPlanNode  base;
    char           *variable;       /* node variable name */
    int             var_slot;       /* slot in row tuple */
    CypherAstNode  *query_vec_expr; /* AST expression for query vector */
    int             k;              /* number of results (from LIMIT) */
    char           *metric;         /* "cosine" or "euclidean" */
    char           *label;          /* optional label filter */
    int             graph_id;       /* multi-graph filter (set at exec time) */
    CypherPlanScanNodes *scan;      /* the scan the search stands in for:
                                     * run over the nearest candidates, it
                                     * applies the label and every
                                     * condition the scan carries */
} CypherPlanAnnSearch;

/* CREATE CONSTRAINT — schema DDL */
typedef struct CypherPlanCreateConstraint
{
    CypherPlanNode          base;
    char                   *constraint_name;
    char                   *label;
    bool                    is_edge;
    CypherConstraintKind    kind;
    char                  **properties;
    int                     property_count;
    char                   *type_name;        /* for IS :: TYPE constraints */
    bool                    if_not_exists;
} CypherPlanCreateConstraint;

/* DROP CONSTRAINT — schema DDL */
typedef struct CypherPlanDropConstraint
{
    CypherPlanNode  base;
    char           *constraint_name;
    bool            if_exists;
} CypherPlanDropConstraint;

/* SHOW CONSTRAINTS — schema DDL */
typedef struct CypherPlanShowConstraints
{
    CypherPlanNode  base;
} CypherPlanShowConstraints;

/* SHOW TRANSACTIONS — transaction info from pg_stat_activity */
typedef struct CypherPlanShowTransactions
{
    CypherPlanNode  base;
} CypherPlanShowTransactions;

/* TERMINATE TRANSACTIONS — kill backends by PID */
typedef struct CypherPlanTerminateTransactions
{
    CypherPlanNode  base;
    int             n_ids;
    char          **id_text;    /* an id as written, or NULL for a parameter */
    char          **id_param;   /* the parameter's name, or NULL */
} CypherPlanTerminateTransactions;

/* CREATE INDEX — property index via Cypher DDL */
typedef struct CypherPlanCreateIndex
{
    CypherPlanNode  base;
    char           *index_name;
    char           *label;
    char           *property_name;
    bool            if_not_exists;
    CypherIndexType index_type;     /* RANGE, TEXT, or POINT */
} CypherPlanCreateIndex;

/* DROP INDEX — remove property index via Cypher DDL */
typedef struct CypherPlanDropIndex
{
    CypherPlanNode  base;
    char           *index_name;
    bool            if_exists;
} CypherPlanDropIndex;

/* SHOW INDEXES — list graph indexes */
typedef struct CypherPlanShowIndexes
{
    CypherPlanNode  base;
} CypherPlanShowIndexes;

/* SHOW FUNCTIONS — list available Cypher functions */
typedef struct CypherPlanShowFunctions
{
    CypherPlanNode  base;
} CypherPlanShowFunctions;

/* SHOW PROCEDURES — list callable procedures */
typedef struct CypherPlanShowProcedures
{
    CypherPlanNode  base;
} CypherPlanShowProcedures;

/* SHOW SETTINGS — list PlexariDB GUC configuration */
typedef struct CypherPlanShowSettings
{
    CypherPlanNode  base;
} CypherPlanShowSettings;

/* CREATE DATABASE name [IF NOT EXISTS] — maps to pdb_create_graph */
typedef struct CypherPlanCreateDatabase
{
    CypherPlanNode  base;
    char           *db_name;
    bool            if_not_exists;
} CypherPlanCreateDatabase;

/* DROP DATABASE name — maps to pdb_drop_graph */
typedef struct CypherPlanDropDatabase
{
    CypherPlanNode  base;
    char           *db_name;
    bool            if_exists;
} CypherPlanDropDatabase;

/* SHOW DATABASES — lists all graph namespaces */
typedef struct CypherPlanShowDatabases
{
    CypherPlanNode  base;
} CypherPlanShowDatabases;

/* ANALYZE GRAPH — flush plan cache + run PostgreSQL ANALYZE */
typedef struct CypherPlanAnalyzeGraph
{
    CypherPlanNode  base;
} CypherPlanAnalyzeGraph;

/* USE graph_name — switch active graph for subsequent clauses */
typedef struct CypherPlanUseGraph
{
    CypherPlanNode  base;
    char           *graph_name;     /* target graph name */
    bool            restore_after;  /* true for per-MATCH IN, false for standalone USE */
} CypherPlanUseGraph;

/* ============================================================================
 * Variable Table Functions
 * ============================================================================ */

/* The next stamp: backend-global and increasing, so it never repeats and
 * is never 0. */
extern uint64 cypher_var_table_next_stamp(void);

/* The schema generation (cypher_query.c): bumped by DDL and by writes that
 * change the graph's structure; a cached plan or planner statistic stamped
 * with an older value is stale.  Starts at 1. */
extern uint64 cypher_schema_generation;

static inline void
cypher_var_table_restamp(CypherVarTable *vt)
{
    vt->stamp = cypher_var_table_next_stamp();
}

static inline void
cypher_var_table_init(CypherVarTable *vt)
{
    vt->entries = NULL;
    vt->count = 0;
    vt->capacity = 0;
    cypher_var_table_restamp(vt);
}

/* Drop the entries from count on (a scope that ends). */
static inline void
cypher_var_table_truncate(CypherVarTable *vt, int count)
{
    if (count < vt->count)
    {
        vt->count = count;
        cypher_var_table_restamp(vt);
    }
}

/* A table of its own holding src's entries.  Never copy a table by struct
 * assignment: both copies would share one entries buffer, which
 * cypher_var_table_add frees when either grows, and a name either adds
 * lands in the other's (check-var-table-copies.sh). */
static inline void
cypher_var_table_copy(CypherVarTable *dst, const CypherVarTable *src)
{
    CypherVarEntry *entries = NULL;

    if (src->count > 0)
    {
        entries = palloc(src->count * sizeof(CypherVarEntry));
        memcpy(entries, src->entries, src->count * sizeof(CypherVarEntry));
    }
    dst->entries = entries;
    dst->count = src->count;
    dst->capacity = src->count;
    cypher_var_table_restamp(dst);
}

/* Hand src's entries to dst and leave src empty: a table has one owner
 * at a time (a save around a nested planning, a restore after it). */
static inline void
cypher_var_table_move(CypherVarTable *dst, CypherVarTable *src)
{
    dst->entries = src->entries;
    dst->count = src->count;
    dst->capacity = src->capacity;
    dst->stamp = src->stamp;
    cypher_var_table_init(src);
}

static inline int
cypher_var_table_add(CypherVarTable *vt, const char *name, CypherVarKind kind)
{
    int slot = vt->count;

    if (vt->count >= vt->capacity)
    {
        int new_cap = vt->capacity == 0 ? 8 : vt->capacity * 2;
        CypherVarEntry *new_entries = palloc(new_cap * sizeof(CypherVarEntry));

        if (vt->entries)
        {
            memcpy(new_entries, vt->entries,
                   vt->count * sizeof(CypherVarEntry));
            pfree(vt->entries);
        }
        vt->entries = new_entries;
        vt->capacity = new_cap;
    }

    vt->entries[slot].name = pstrdup(name);
    vt->entries[slot].name_len = (int) strlen(name);
    vt->entries[slot].kind = kind;
    vt->entries[slot].slot = slot;
    vt->entries[slot].scalar_is_literal = false;
    vt->entries[slot].scalar_is_list_or_map = false;
    vt->entries[slot].edge_is_list = false;
    vt->count++;
    cypher_var_table_restamp(vt);

    return slot;
}

static inline int
cypher_var_table_lookup(CypherVarTable *vt, const char *name)
{
    int i;
    int name_len = (int) strlen(name);
    char first = name[0];

    for (i = 0; i < vt->count; i++)
    {
        CypherVarEntry *e = &vt->entries[i];
        /* Cheap rejection: length and first-char compares short-circuit
         * the great majority of mismatches without touching the rest of
         * the string. */
        if (e->name_len == name_len &&
            e->name[0] == first &&
            memcmp(e->name + 1, name + 1, name_len) == 0)
            return i;
    }
    return -1;
}

/* ============================================================================
 * Planner API
 * ============================================================================ */

/* Analyze and plan a parsed Cypher query. Returns NULL on error. */
CypherPlanNode *cypher_plan_query(CypherAstNode *ast, MemoryContext ctx,
                                  char **error_msg);

/* Get the variable table from the last planning operation.  The planner
 * resets it on the next cypher_plan_query call. */
CypherVarTable *cypher_plan_get_vars(void);

/* A copy of the last planning operation's variable table, palloc'd in
 * CurrentMemoryContext, for a caller that executes the plan while other
 * queries may be planned (a per-row subquery whose body holds another). */
CypherVarTable *cypher_plan_take_vars(void);

/* Set import context for next cypher_plan_query() call (one-shot) */
void cypher_plan_set_import_context(CypherVarTable *ctx, bool base_layer);
extern char *cypher_return_item_column(CypherAstReturnItem *ri,
                                       bool aggregate_layout);
extern char **cypher_statement_columns(CypherAstNode *ast,
                                       bool aggregate_layout, int *count);

/* Get a human-readable name for a plan node type */
const char *cypher_plan_tag_name(CypherPlanTag tag);

/* Whether a procedure name (dots already turned into underscores) is one
 * of the executor's built-in introspection procedures: db.labels(),
 * db.ping(), dbms.components() and the rest.  Each takes no argument and
 * yields named columns. */
bool cypher_builtin_procedure(const char *name);

/* Whether a variable name is one the planner generated ("_anon_", an
 * optional kind, then digits), never a name a query wrote. */
bool cypher_planner_name_is_generated(const char *name);

/* Print a plan tree into a StringInfo for debugging */
void cypher_plan_print(CypherPlanNode *node, StringInfo buf, int depth);

/* The operations a plan node needs under plexaridb.allowed_operations, as
 * a mask: none to read, one data operation, every write operation, or
 * CYP_PLAN_OP_UNCLASSIFIED (a tag not classified; only 'all' allows it). */
#define CYP_PLAN_OP_CREATE          0x01
#define CYP_PLAN_OP_DELETE          0x02
#define CYP_PLAN_OP_MERGE           0x04
#define CYP_PLAN_OP_SET             0x08
#define CYP_PLAN_OP_REMOVE          0x10
#define CYP_PLAN_OP_EVERY_WRITE     0x1f
#define CYP_PLAN_OP_UNCLASSIFIED    0x20
uint32 cypher_plan_operation(const CypherPlanNode *node);

/* The first node of a plan, every sub-plan included, whose operations the
 * mask `allowed` does not cover; NULL when it covers them all. */
const CypherPlanNode *cypher_plan_first_denied(const CypherPlanNode *node,
                                               uint32 allowed);

/* Does the plan, every sub-plan included, only read (no operation beyond
 * reading, none unclassified)?  The test a zero-row short-circuit makes
 * before it skips a plan: one that writes runs, its rows discarded. */
bool cypher_plan_reads_only(const CypherPlanNode *node);

/* Does the plan, every sub-plan included, hold a data write: a CREATE,
 * MERGE, DELETE, SET or REMOVE clause?  Schema, catalog and administrative
 * commands and procedure calls do not count; they return their own rows.
 * A data write without RETURN reports its counters even when they are
 * all zero. */
bool cypher_plan_writes_data(const CypherPlanNode *node);

/* What a restricted session (pdb_session_restricted) does with a node:
 * runs it, runs it confined to the session, or refuses it
 * (cypher_planner.c). */
typedef enum CypherRestrictedUse
{
    CYP_RESTRICTED_ALLOW,
    CYP_RESTRICTED_CONFINE,
    CYP_RESTRICTED_REFUSE
} CypherRestrictedUse;

CypherRestrictedUse cypher_plan_restricted_use(CypherPlanTag tag);
/* The first node of the plan a restricted session refuses, or NULL. */
const CypherPlanNode *cypher_plan_first_restricted(const CypherPlanNode *node);

#endif /* CYPHER_PLAN_H */
