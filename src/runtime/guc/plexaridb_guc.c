/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * plexaridb_guc.c — the extension's configuration settings (GUCs, Grand
 * Unified Configuration variables) and their check and assign hooks.
 *
 * The Cypher engine's and most general `plexaridb.*` settings are defined
 * here; the store's, the background workers' and other subsystems'
 * settings are defined by the files that own them, called from _PG_init.
 *
 * Declared for other files in src/include/plexaridb.h:
 *   - the `plexaridb_*` global variables, one per setting.
 *
 * Declared in plexaridb_guc.h, for src/runtime/init/plexaridb_init.c only:
 *   - pdb_register_gucs(void), called from _PG_init, which makes every
 *     DefineCustomXVariable call in this file;
 *   - pdb_reserve_guc_prefix(void), called last in _PG_init.
 *
 * A hook that must clear the engine's caches (the current graph's in
 * particular) calls the small set of functions plexaridb.h declares for it
 * (pdb_invalidate_current_graph_cache, pdb_invalidate_graph_fastpath), so
 * this file needs no knowledge of the engine's internals.
 */

#include "plexaridb.h"
#include "runtime/guc/plexaridb_guc.h"

#include "utils/guc.h"
#include "utils/acl.h"
#include "utils/lsyscache.h"
#include "catalog/pg_authid.h"
#include "miscadmin.h"

#include <string.h>

/* =============================================================================
 * The settings' variables
 * =============================================================================
 */

/* Core feature switches. */
/* Read by pdb_cdc_notify_trigger's WHEN clause, through current_setting. */
static bool plexaridb_cdc_notify = false;
int plexaridb_edge_type_quota = 1024;
int plexaridb_identity_worker_wait = 30000;

/* Resource limits. */
int plexaridb_max_memory_mb = 0;              /* 0 detects the limit */
double plexaridb_memory_safety_factor = 0.75; /* 0.75 uses 75% of what is available */
bool plexaridb_respect_container_limits = true;

/* Expert tuning; 0 lets the extension choose. */
int plexaridb_debug_threshold = 0;
int plexaridb_debug_row_hash_bits = 32;

/* The Cypher engine. */
int plexaridb_cypher_max_expansion_depth = 50;
int plexaridb_cypher_max_frontier_size = 100000;
int plexaridb_cypher_plan_cache_size = 32;
int plexaridb_expand_plan_cache_size = 256;
char *plexaridb_expand_force_path = NULL;
bool  plexaridb_expand_csr_topology = false;
bool  plexaridb_log_expand_sql = false;
char *plexaridb_expand_use_graph_reader = NULL;
bool plexaridb_expand_top_down_sort_limit = false;
bool plexaridb_varexpand_csr_friends = true;
bool plexaridb_sort_distinct_cut = true;
bool plexaridb_snapshot_graph = true;
int  plexaridb_leiden_parallel_workers = 0;
bool plexaridb_cypher_lit_normalize = true;
bool plexaridb_in_list_memo = true;
int plexaridb_cypher_plan_cache_max_mem_kb = 8192;
int plexaridb_cypher_query_timeout_ms = 0;
double plexaridb_slow_query_threshold_ms = 0.0;
int plexaridb_cypher_max_result_rows = 100000000;
int plexaridb_cypher_max_list_size = 10000000;
int plexaridb_cypher_max_visited_nodes = 500000;
int plexaridb_cypher_supernode_degree_cap = 10000;
int plexaridb_cypher_dfs_spi_max_calls = 50000;
int plexaridb_cypher_max_datum_size_mb = 256;
int plexaridb_auto_analyze_threshold = 0;

/* Optimizer rule toggles */
bool plexaridb_opt_predicate_pushdown = true;
bool plexaridb_opt_limit_pushdown = true;
bool plexaridb_opt_sort_pushdown = true;
bool plexaridb_opt_vector_search = false;
bool plexaridb_opt_sort_predicate_preservation = true;
bool plexaridb_opt_distinct_pushdown = true;
bool plexaridb_opt_skip_dst_props = true;
bool plexaridb_opt_late_materialization = true;
bool plexaridb_opt_filter_through_project = true;
bool plexaridb_opt_column_pruning = true;
bool plexaridb_opt_index_aware = true;
bool plexaridb_opt_selectivity_aware = true;
bool plexaridb_opt_dead_variable_elim = true;
bool plexaridb_opt_cartesian_reorder = true;
bool plexaridb_opt_path_inversion = true;
bool plexaridb_opt_index_filter_pushdown = true;
bool plexaridb_opt_cross_project_pruning = true;
bool plexaridb_opt_predicate_simplification = true;
bool plexaridb_opt_lazy_or_filter = true;
bool plexaridb_opt_multihop_cost_hints = true;
bool plexaridb_opt_closure_split = true;
bool plexaridb_opt_partial_collapse = true;
bool plexaridb_opt_multihop_collapse = true;
bool plexaridb_opt_reverse_collapse = true;
bool plexaridb_exec_native_chain = true;
bool plexaridb_native_chain_key_prune = true;
bool plexaridb_native_chain_latest_prune = true;
bool plexaridb_opt_limit_early_stop = true;
bool plexaridb_csr_typed_runs = true;
bool plexaridb_csr_ntype_runs = true;   /* read the node-type sub-bands */
bool plexaridb_scan_topk_index = true;
bool plexaridb_count_store_paths = true;
bool plexaridb_count_frontier_record_filter = true;
bool plexaridb_count_match_pushdown = true;
bool plexaridb_sort_limit_pushdown = true;
bool plexaridb_count_scan_sql = true;
bool plexaridb_dst_grouped_pushdown = true;
bool plexaridb_topn_degree_pushdown = true;
bool plexaridb_gai_hub_aggregate = true;
bool plexaridb_aggregate_tree_pushdown = true;
bool plexaridb_scan_expand_fusion = true;
bool plexaridb_anchored_expand_sql = true;
bool plexaridb_expand_gai = true;
bool plexaridb_shortest_csr = true;
bool plexaridb_varexpand_store_neighbors = true;
bool plexaridb_subq_pair_probe = true;
bool plexaridb_aggregate_pushdown = true;
bool plexaridb_push_edge_quantifier = true;
bool plexaridb_trail_fetch_by_tid = true;
bool plexaridb_edge_jsonb_direct = true;
bool plexaridb_node_jsonb_direct = true;
bool plexaridb_row_jsonb_direct = true;
bool plexaridb_jsonb_direct_verify = false;
bool plexaridb_delta_index_tail = true;
bool plexaridb_node_changed_keys = true;
bool plexaridb_verify_slot_merge = true;
bool plexaridb_scan_probe = true;
int  plexaridb_scan_probe_max_label_rows = 500000;
int  plexaridb_scan_probe_min_hit_pct = 1;
bool plexaridb_native_edge_verdicts = true;
bool plexaridb_count_distinct_dst_in_emitter = true;
int  plexaridb_malloc_trim_threshold_mb = 256;
int  plexaridb_malloc_top_pad_mb = 64;
int  plexaridb_malloc_mmap_threshold_mb = 256;
bool plexaridb_plan_correlated_anchor = true;
bool plexaridb_plan_correlated_expressions = true;
bool plexaridb_scan_hot_id_probe = true;
bool plexaridb_scan_topology_key = true;
bool plexaridb_merge_key_pairs = true;
bool plexaridb_scan_key_pairs = true;
bool plexaridb_pairs_unbuilt_label = true;
bool plexaridb_store_key_section = true;
bool plexaridb_constraint_keys_in_store = true;
bool plexaridb_merge_set_on_create = true;
bool plexaridb_merge_match_native = true;
bool plexaridb_store_row_filter = true;
bool plexaridb_constraint_key_lookup = true;
bool plexaridb_create_edge_batch = true;
bool plexaridb_create_node_batch = true;
bool plexaridb_merge_path_batch = true;
bool plexaridb_set_row_batch = true;
bool plexaridb_base_node_memo = true;
bool plexaridb_tam_relation_cache = true;
bool plexaridb_merge_lock_read_row = true;
bool plexaridb_set_row_version = true;
bool plexaridb_merge_batch_operator = true;
bool plexaridb_create_node_batch_direct = true;
bool plexaridb_merge_node_batch = true;
int  plexaridb_create_batch_max_kb = 65536;
bool plexaridb_batch_key_probes = true;
bool plexaridb_scan_bound_where = true;
bool plexaridb_plan_semi_expand = true;
bool plexaridb_subq_degree_probe = true;
bool plexaridb_subq_meet_probe = true;
bool plexaridb_gai_dst_label = true;
bool plexaridb_opt_sortlimit_distinct = true;
bool plexaridb_opt_literal_structural_lookups = true;
bool plexaridb_opt_or_index_utilization = true;
bool plexaridb_opt_count_store_estimates = true;

/* Schema and graph. */
char *plexaridb_current_graph = NULL;
char *plexaridb_allowed_labels = NULL;
char *plexaridb_allowed_edge_types = NULL;

/* Query log redaction and tracing. */
bool plexaridb_log_redact_parameters = true;
bool plexaridb_enable_session_tracing = false;

/* The operation allow-list and tenant isolation. */
char *plexaridb_allowed_operations = NULL;
char *plexaridb_current_user_id = NULL;
char *plexaridb_tenant_id = NULL;
char *plexaridb_acl_node_predicate = NULL;
char *plexaridb_acl_edge_predicate = NULL;
char *plexaridb_acl_traversal_mode = NULL;

/* Read by name from SQL and by the add-on extensions (see
 * pdb_register_gucs). */
static char *plexaridb_license_pubkey_pem = NULL;
static bool plexaridb_skip_count_store = false;
bool plexaridb_mapped_sync_in_progress = false;
static bool plexaridb_bulk_edge_insert = false;

/* =============================================================================
 * Check and assign hooks
 * =============================================================================
 */

/* The assign hook of plexaridb.current_graph: when the setting changes, it
 * clears the engine's cached graph id and its cached
 * pdb_use_junction_fastpath answer, through the functions plexaridb.h
 * declares for it. */
static void
assign_current_graph(const char *newval, void *extra)
{
    (void) newval;
    (void) extra;
    pdb_invalidate_current_graph_cache();
}

/* =============================================================================
 * pdb_register_gucs — define this file's settings; called from _PG_init
 * =============================================================================
 */
void
pdb_register_gucs(void)
{
    /* Core feature switches. */

    DefineCustomBoolVariable("plexaridb.cdc_notify",
                           "Send a NOTIFY on the pdb_cdc channels for every graph write",
                           "A transaction that notifies takes a server-wide lock from "
                           "before its commit record until after it, so with this on "
                           "every writer's commit, its WAL flush included, runs one at "
                           "a time.  pdb_cdc_poll reads the same changes without it.",
                           &plexaridb_cdc_notify,
                           false,
                           PGC_SUSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.identity_worker_wait",
                          "How long the first use of a copied database's graph store waits for a worker slot",
                          "A database copied from a template gives its graph store an "
                          "identity of its own on first use, through a background worker.  "
                          "When every worker slot (max_worker_processes) is taken, the "
                          "statement waits this long for one to free, then fails.  0 fails "
                          "at once.  A cancel or statement_timeout ends the wait sooner.",
                          &plexaridb_identity_worker_wait,
                          30000,
                          0,
                          INT_MAX,
                          PGC_SUSET,
                          GUC_UNIT_MS,
                          NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.edge_type_quota",
                          "New relationship types one tenant or role may register",
                          "The type registry is shared by every tenant and graph and "
                          "holds a fixed number of types; this caps what one registrant "
                          "(the tenant under plexaridb.tenant_id, else the role) may "
                          "take of it. 0 means no per-registrant limit. A superuser or "
                          "the type catalog's owner with no tenant set is not limited.",
                          &plexaridb_edge_type_quota,
                          1024,
                          0,
                          INT_MAX,
                          PGC_SUSET,
                          0,
                          NULL, NULL, NULL);

    /* Resource limits. */
    DefineCustomIntVariable("plexaridb.max_memory_mb",
                           "Maximum memory PlexariDB can use in megabytes (0 = auto-detect)",
                           "Limits memory usage for multi-tenant environments. "
                           "Set to 0 for automatic detection with safety factor.",
                           &plexaridb_max_memory_mb,
                           0,               /* default: auto-detect */
                           0,               /* min: 0 (auto) */
                           1048576,         /* max: 1TB in MB */
                           PGC_USERSET,     /* user can change at runtime */
                           0,               /* flags */
                           NULL, NULL, NULL);

    DefineCustomRealVariable("plexaridb.memory_safety_factor",
                            "Memory safety factor (0.75 = use 75% of available memory)",
                            "Controls how much of detected memory to actually use. "
                            "Lower values are safer for shared systems.",
                            &plexaridb_memory_safety_factor,
                            0.75,            /* default: 75% */
                            0.1,             /* min: 10% */
                            1.0,             /* max: 100% */
                            PGC_USERSET,     /* user can change at runtime */
                            0,               /* flags */
                            NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.respect_container_limits",
                            "Whether to respect Docker/container resource limits",
                            "When enabled, automatically detects and respects container memory limits.",
                            &plexaridb_respect_container_limits,
                            true,            /* default: enabled */
                            PGC_USERSET,     /* user can change at runtime */
                            0,               /* flags */
                            NULL, NULL, NULL);

    /* Expert tuning overrides. */

    DefineCustomIntVariable("plexaridb.debug_threshold",
                           "Debug logging threshold (0 = adaptive)",
                           "Node count threshold for enabling debug logging. "
                           "Set to 0 for intelligent adaptive selection.",
                           &plexaridb_debug_threshold,
                           0,               /* default: adaptive */
                           0,               /* min: 0 (adaptive) */
                           1000000,         /* max: 1M nodes */
                           PGC_USERSET,     /* user can change at runtime */
                           0,               /* flags */
                           NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.debug_row_hash_bits",
                           "Width of the executor's row hash, for tests",
                           "The bits of the hash a set operation or DISTINCT "
                           "keys its rows by.  Below 32 distinct rows collide, "
                           "so a test can show that a deduplication confirms "
                           "a matching hash by comparing the rows.  Every "
                           "deduplication slows toward a scan; superuser only.",
                           &plexaridb_debug_row_hash_bits,
                           32,
                           1,
                           32,
                           PGC_SUSET,
                           0,
                           NULL, NULL, NULL);

    /* The Cypher engine. */
    DefineCustomIntVariable("plexaridb.cypher_max_expansion_depth",
                           "Maximum depth for variable-length path traversal",
                           "Limits the maximum number of hops in *min..max patterns "
                           "and shortestPath BFS to prevent runaway queries. "
                           "Defense-in-depth; cypher_max_frontier_size is the "
                           "real safety guard against blowup in dense graphs.",
                           &plexaridb_cypher_max_expansion_depth,
                           50,              /* default: 50 hops */
                           1,               /* min: 1 hop */
                           1000,            /* max: 1000 hops */
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.cypher_max_frontier_size",
                           "Maximum BFS frontier size for variable-length paths",
                           "Limits the number of nodes explored at each BFS depth "
                           "to prevent exponential blowup in dense graphs. "
                           "Set to 0 to disable (no limit).",
                           &plexaridb_cypher_max_frontier_size,
                           100000,          /* default: 100K nodes per depth */
                           0,               /* min: 0 (disabled) */
                           10000000,        /* max: 10M nodes */
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.cypher_plan_cache_size",
                           "Number of Cypher query plans to cache (0 = disabled)",
                           "Caches parsed and planned Cypher queries keyed by query text hash. "
                           "Set to 0 to disable caching.",
                           &plexaridb_cypher_plan_cache_size,
                           32,              /* default: 32 cached plans */
                           0,               /* min: 0 (disabled) */
                           1024,            /* max: 1024 cached plans */
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.expand_plan_cache_size",
                           "Per-shape Expand prepared-plan cache size (0 = disabled)",
                           "Backend-local LRU cache for SPI prepared plans keyed by Expand "
                           "query shape (edge types, direction, filter shape, projection "
                           "shape, etc.). Eliminates parser/planner overhead on the "
                           "fall-through SPI path in exec_expand. Set to 0 to disable "
                           "caching and force the dynamic-SQL path.",
                           &plexaridb_expand_plan_cache_size,
                           256,             /* default: 256 distinct shapes */
                           0,               /* min: 0 (disabled) */
                           4096,            /* max: 4096 cached shapes */
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.expand_csr_topology",
                             "Serve eligible Expand topology from the CSR store under the SQL surface.",
                             "When on and the store is loaded with no fold segments pending, "
                             "no dropped buffer, and pending edge ops the overlay can carry "
                             "(within its cap, of edge types the base can name: a node with "
                             "pending edge ops is read through the statement's view), "
                             "single-direction typed expands read topology via pdb_csr_expand() "
                             "instead of the pdb_edges topology indexes; attribute filters, "
                             "labels, ACL, and scope stay in SQL unchanged, and under a read "
                             "scope every serving path takes the SQL row path.  This also gates "
                             "the count-store family through fused_csr_topology_overlayable(). "
                             "Off is the diagnostic and differential setting; per-session.",
                             &plexaridb_expand_csr_topology,
                             true,
                             PGC_USERSET,
                             0,
                             NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.log_expand_sql",
                             "Log the SQL each Expand/VarExpand emits, with row counts (debug).",
                             "The engine issues its per-operator SQL through SPI, which neither "
                             "log_statement nor pg_stat_statements captures -- so without this "
                             "there is no way to see what a slow traversal actually asked the "
                             "database for. Emits one LOG line per emitted statement at "
                             "execution time. Off by default; per-session; debug only.",
                             &plexaridb_log_expand_sql,
                             false,
                             PGC_USERSET,
                             0,
                             NULL, NULL, NULL);

    DefineCustomStringVariable("plexaridb.expand_force_path",
                               "Force a specific Expand SQL execution path (test/debug)",
                               "'auto' (default): use cache when shape is eligible, fall "
                               "back to dynamic SQL otherwise. 'dynamic': always emit "
                               "literal-interpolated SQL via SPI_execute (used by "
                               "differential tests to verify cache + non-cache paths "
                               "produce byte-identical results). Any other value is "
                               "treated as 'auto'. Setting is per-session.",
                               &plexaridb_expand_force_path,
                               "auto",
                               PGC_USERSET,
                               0,
                               NULL, NULL, NULL);

    DefineCustomStringVariable("plexaridb.expand_use_graph_reader",
                               "Route Cypher Expand through the GraphReader interface (opt-in).",
                               "'off' (default): use the existing inline GAI fast path. "
                               "'csr' or 'auto': route through graph_reader_csr before falling "
                               "through to the inline GAI path; if the reader declines or yields "
                               "no rows, the inline path takes over. Used by differential tests "
                               "to verify reader and inline paths produce identical results. "
                               "Setting is per-session.",
                               &plexaridb_expand_use_graph_reader,
                               "off",
                               PGC_USERSET,
                               0,
                               NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.cypher_lit_normalize",
                             "Normalize literal property values to parameters in the plan cache.",
                             "When on (default), the planner replaces eligible literal values "
                             "(`{key: literal}` and `WHERE x.key OP literal`) with synthetic "
                             "parameters before fingerprinting. Two queries that differ only in "
                             "those literal values share a single cache entry. Per-call literal "
                             "values are bound at execution time via the existing parameter path. "
                             "Safe under predicate pushdown: the SQL emitters resolve PARAM nodes "
                             "through the lit_params snapshot at build time. Off restores per-text "
                             "cache semantics (one entry per distinct query text) — useful for "
                             "debugging cache-shape regressions or for workloads where the "
                             "parse+plan slice is already small.",
                             &plexaridb_cypher_lit_normalize,
                             true,
                             PGC_USERSET,
                             0,
                             NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.in_list_memo",
                             "Answer IN over a long list of scalars from sorted keys",
                             "x IN list, with 16 or more elements, all of them numbers, "
                             "strings, booleans or null, and x a scalar, is answered by a "
                             "binary search over the elements' canonical keys, sorted once "
                             "per list value (a number by its normalized value).  Off "
                             "compares x with each element in turn; results are identical "
                             "either way.",
                             &plexaridb_in_list_memo,
                             true,
                             PGC_USERSET,
                             0,
                             NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.expand_top_down_sort_limit",
                             "Emit top-down EXISTS-fenced SQL for Expand + ORDER BY dst.prop + LIMIT N.",
                             "When the Cypher Expand operator carries both a sort hint on the "
                             "destination variable and a small LIMIT, the default SQL emission "
                             "materializes all (source x edge x destination) tuples, sorts, then "
                             "limits — bottom-up. With this on, the executor emits a top-down "
                             "shape instead: scan the destination's sorted index, EXISTS-probe "
                             "connectivity per row, stop at N matches; a LATERAL LIMIT 1 binds "
                             "the canonical (src, edge) pair per dst row so existing src-side "
                             "variable bindings keep working. Uses the OFFSET 0 subquery fence "
                             "to prevent PG from flattening the EXISTS+ORDER+LIMIT back into the "
                             "bottom-up plan. Eligibility is strict: dst sort keys are property "
                             "accesses on the Expand's destination, no path variable, no DISTINCT "
                             "pushdown, no BOTH direction, no inline-property / WHERE / "
                             "anti-join / similarity / spatial pushdowns on the "
                             "Expand, no edge_already_bound, default graph only, source-side "
                             "input row count >= 32. Falls through to the existing emitter on "
                             "any ineligibility. Default off pending production validation; "
                             "Set on to opt in; "
                             "set off to force the bottom-up emitter (debugging or fallback if "
                             "a workload hits a bad plan shape).",
                             &plexaridb_expand_top_down_sort_limit,
                             false,
                             PGC_USERSET,
                             0,
                             NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.varexpand_csr_friends",
                             "Serve an undirected single-type variable-length walk whose ends are "
                             "deduplicated by one store BFS (pdb_friends_within).",
                             "Default on: when the store is loaded with no pending edge write, "
                             "and the walk is undirected over one type, from one source, with "
                             "min_hops = 1, max_hops in 1..100, no relationship variable, map or "
                             "predicate, and a predicate or map on its end, its distinct ends "
                             "come from one BFS instead of a walk per trail. Set off to walk "
                             "every trail (debugging / comparison).",
                             &plexaridb_varexpand_csr_friends,
                             true,
                             PGC_USERSET,
                             0,
                             NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.sort_distinct_cut",
                             "Under RETURN DISTINCT ... ORDER BY ... LIMIT k, sort keeps only the "
                             "rows through the k-th distinct key.",
                             "Default on: when every ORDER BY key is a projected variable or "
                             "property, rows the DISTINCT folds together tie on each key, so the "
                             "first k distinct rows lie within the first k distinct keys; the sort "
                             "keeps those rows (ties included) and the projection and DISTINCT "
                             "read no others. A list, map or temporal key keeps every row. Set "
                             "off to sort and project every row (debugging / comparison).",
                             &plexaridb_sort_distinct_cut,
                             true,
                             PGC_USERSET,
                             0,
                             NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.snapshot_graph",
                             "Whole-graph algorithms read the store's base plus the "
                             "caller's snapshot's changes.",
                             "Default on: after a write since the build, a whole-graph "
                             "algorithm reads the base with the changes its snapshot sees "
                             "laid over it, the same rows the table scan reads. Set off to "
                             "send those algorithms to their SQL path until the next store "
                             "build (debugging / comparison).",
                             &plexaridb_snapshot_graph,
                             true,
                             PGC_USERSET,
                             0,
                             NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.leiden_parallel_workers",
                            "Worker threads for the Leiden local-move phase (0 = serial).",
                            "Parallelizes the per-pass decide+apply loop across OpenMP threads "
                            "with atomic updates on community_weights/sizes and atomic "
                            "test-and-set claims on node_in_queue[]. Threads observe each other's "
                            "partial moves (Leiden is robust to ordering); the per-thread next_queue "
                            "is merged into the global queue at pass boundary. Output is "
                            "non-deterministic across runs but community count stays within ~5% of "
                            "serial. Default 0 (serial = deterministic, matches Neo4j ordering). "
                            "Only kicks in when the per-pass queue is large enough to amortize "
                            "thread-startup cost (>= 1000 nodes). Recommended: 4-8 on multi-core hosts.",
                            &plexaridb_leiden_parallel_workers,
                            0,               /* default: 0 (serial = deterministic) */
                            0,               /* min: 0 (serial) */
                            32,              /* max: 32 */
                            PGC_USERSET,
                            0,
                            NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.cypher_plan_cache_max_mem_kb",
                           "Maximum memory for the Cypher plan cache in KB (0 = unlimited)",
                           "When total cached plan memory exceeds this limit, LRU entries "
                           "are evicted regardless of count. Prevents unbounded memory growth.",
                           &plexaridb_cypher_plan_cache_max_mem_kb,
                           8192,            /* default: 8 MB */
                           0,               /* min: 0 (unlimited) */
                           1048576,          /* max: 1 GB */
                           PGC_USERSET,
                           GUC_UNIT_KB,
                           NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.cypher_query_timeout_ms",
                           "Cypher query timeout in milliseconds (0 = server default)",
                           "Sets a per-query statement_timeout for Cypher queries. "
                           "Set to 0 to use the server's default statement_timeout.",
                           &plexaridb_cypher_query_timeout_ms,
                           0,               /* default: 0 (use server default) */
                           0,               /* min: 0 */
                           3600000,         /* max: 1 hour */
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomRealVariable("plexaridb.slow_query_threshold_ms",
                            "Log Cypher queries slower than this (0 = disabled)",
                            "When set to a positive value, Cypher queries that take longer "
                            "than this threshold (in ms) are logged to pdb_query_log. "
                            "Accepts fractional values (e.g. 0.1 for 100 microseconds). "
                            "Set to 0 to disable slow query logging.",
                            &plexaridb_slow_query_threshold_ms,
                            0.0,             /* default: 0 (disabled) */
                            0.0,             /* min: 0 */
                            3600000.0,       /* max: 1 hour */
                            PGC_USERSET,
                            0,
                            NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.log_redact_parameters",
                             "Redact string and numeric literals in query logs",
                             "When on, the string and number literals of a Cypher query "
                             "are replaced with *** before the query is written to "
                             "pdb_query_log (by the slow-query threshold or session "
                             "tracing). pdb_redact_query masks the same way whatever "
                             "this is set to. Default: on.",
                             &plexaridb_log_redact_parameters,
                             true,            /* default: enabled */
                             PGC_USERSET,
                             0,
                             NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.enable_session_tracing",
                             "Log all Cypher queries with timing to pdb_query_log",
                             "When enabled, every Cypher query is logged to the "
                             "pdb_query_log table with execution time and row count. "
                             "Useful for production observability and debugging. "
                             "Default: off.",
                             &plexaridb_enable_session_tracing,
                             false,           /* default: disabled */
                             PGC_USERSET,
                             0,
                             NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.cypher_max_result_rows",
                           "Maximum rows per intermediate Cypher result set",
                           "Limits row explosion from UNWIND/Cartesian products. "
                           "Prevents DoS via queries like UNWIND range(0,999) x3 CREATE. "
                           "Set to 0 to disable the limit.",
                           &plexaridb_cypher_max_result_rows,
                           100000000,       /* default: 100M rows (generous; keeps drop-in parity with Neo4j-style cartesian queries) */
                           0,               /* min: 0 (disabled) */
                           1000000000,      /* max: 1B rows */
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.cypher_max_list_size",
                           "Maximum elements in range() or list comprehension results",
                           "Prevents memory explosion from range(0, 100000000) or "
                           "nested list comprehensions. Set to 0 to disable.",
                           &plexaridb_cypher_max_list_size,
                           10000000,        /* default: 10M elements */
                           0,               /* min: 0 (disabled) */
                           100000000,       /* max: 100M elements */
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.cypher_max_visited_nodes",
                           "Maximum nodes in BFS/DFS visited set",
                           "Prevents OOM from unbounded graph traversal on dense graphs. "
                           "Applies to variable-length paths and shortestPath(). "
                           "Set to 0 to disable.",
                           &plexaridb_cypher_max_visited_nodes,
                           500000,          /* default: 500K nodes */
                           0,               /* min: 0 (disabled) */
                           100000000,       /* max: 100M nodes */
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.cypher_supernode_degree_cap",
                           "Maximum edges sampled per frontier node in BFS traversal",
                           "Limits the number of edges expanded per node at each BFS "
                           "depth level, preventing highly-connected 'supernode' vertices "
                           "from dominating traversal resources. "
                           "Set to 0 to disable (no per-node limit).",
                           &plexaridb_cypher_supernode_degree_cap,
                           10000,           /* default: 10K edges per node */
                           0,               /* min: 0 (disabled) */
                           10000000,        /* max: 10M edges */
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.cypher_dfs_spi_max_calls",
                           "Max per-node SPI neighbor fetches in a variable-length DFS "
                           "when the CSR graph store is not built",
                           "A variable-length match without a shortest selector "
                           "returns every path (TRAIL/WALK/ACYCLIC) from the per-path "
                           "DFS, which sources each node's neighbors from pdb_edges via "
                           "SPI when the in-memory CSR cannot serve the walk. On dense "
                           "graphs this can issue many round-trips; once the cumulative "
                           "count exceeds this cap, the match is refused with an error. "
                           "Run pdb_graph_store_build() to walk without the per-node "
                           "SPI cost. 0 sets no cap.",
                           &plexaridb_cypher_dfs_spi_max_calls,
                           50000,           /* default: 50K per-node fetches */
                           0,               /* min: 0 (no cap) */
                           100000000,       /* max: 100M */
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.cypher_max_datum_size_mb",
                           "Maximum size of a single JSONB property value in megabytes",
                           "Prevents OOM when queries process nodes/edges with very "
                           "large string or JSONB property values. Applies to row "
                           "copying, aggregation, and string extraction. "
                           "Set to 0 to disable (no per-datum limit).",
                           &plexaridb_cypher_max_datum_size_mb,
                           256,             /* default: 256 MB */
                           0,               /* min: 0 (disabled) */
                           4096,            /* max: 4 GB */
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    /* The automatic ANALYZE threshold. */
    DefineCustomIntVariable("plexaridb.auto_analyze_threshold",
                           "ANALYZE the graph tables inside a Cypher statement after this many of the session's changes (0 = never)",
                           "Autovacuum analyzes the graph tables as their changes "
                           "accumulate, in its own worker.  Above 0, a Cypher "
                           "statement also runs ANALYZE of pdb_nodes and the edge "
                           "tables once this session has made this many changes "
                           "since its last, inside the user's statement; one "
                           "another session is running is skipped, not waited for.",
                           &plexaridb_auto_analyze_threshold,
                           0,               /* default: autovacuum's */
                           0,               /* min: 0 (disabled) */
                           100000000,       /* max: 100M */
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    /* Optimizer rule toggles */
    DefineCustomBoolVariable("plexaridb.optimizer_predicate_pushdown",
                           "Push WHERE predicates into ScanNodes/Expand SQL",
                           "When enabled, pushes WHERE predicates into the SQL "
                           "queries for node scans and edge expansions for early "
                           "filtering at the PostgreSQL level.",
                           &plexaridb_opt_predicate_pushdown,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.optimizer_limit_pushdown",
                           "Push LIMIT hints into scan/expand/BFS operators",
                           "When enabled, pushes LIMIT N from the plan into "
                           "ScanNodes, Expand, and VarExpand for early termination.",
                           &plexaridb_opt_limit_pushdown,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.optimizer_vector_search",
                           "Serve ORDER BY similarity ... LIMIT k from the search over the stored embeddings",
                           "Off (default): a scan sorted by cosineSimilarity or "
                           "euclideanDistance of a node property under a LIMIT runs "
                           "the scan and the Sort as written, over the property. On: "
                           "it is served by the vector search over the STORED "
                           "embeddings (pdb_node_embeddings), refilled until k rows "
                           "pass the scan's conditions, whatever property the query "
                           "names. The two answer alike only when every scanned "
                           "node's property equals its stored embedding; a node with "
                           "only one of the two, or a different value, is ranked by "
                           "the stored embedding. To search the stored embeddings "
                           "explicitly, CALL pdb.vector_search_cypher.",
                           &plexaridb_opt_vector_search,
                           false,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.optimizer_sort_pushdown",
                           "Push ORDER BY into ScanNodes/Expand SQL",
                           "When enabled, pushes ORDER BY specs into SQL queries "
                           "for index-assisted sorting at the PostgreSQL level.",
                           &plexaridb_opt_sort_pushdown,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.opt_sort_predicate_preservation",
                           "Verify ORDER BY preserved through predicate combination",
                           "When enabled, verifies that ORDER BY hints survive predicate "
                           "pushdown and annotates EXPLAIN with sort+predicate status. "
                           "Inspired by janusgraph#1788.",
                           &plexaridb_opt_sort_predicate_preservation,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.optimizer_distinct_pushdown",
                           "Push DISTINCT ON into Expand SQL",
                           "When enabled, pushes DISTINCT deduplication into "
                           "the Expand SQL to eliminate duplicates early.",
                           &plexaridb_opt_distinct_pushdown,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.optimizer_skip_dst_props",
                           "Skip unused destination properties in Expand chains",
                           "When enabled, avoids fetching JSONB properties for "
                           "intermediate nodes in multi-hop traversals when "
                           "those properties are never referenced downstream.",
                           &plexaridb_opt_skip_dst_props,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.optimizer_late_materialization",
                           "Carry key-only node stubs below a bounded sort and rebuild its survivors",
                           "When a grouping sits between a native Expand chain "
                           "and a Sort that keeps at most K rows under a LIMIT, "
                           "and nothing in between reads a destination but its "
                           "identity and literal keys, the chain builds that "
                           "destination from those keys alone and the Sort "
                           "replaces each stub with the whole node in the rows it "
                           "keeps, under the statement's snapshot.",
                           &plexaridb_opt_late_materialization,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.optimizer_filter_through_project",
                           "Push Filter predicates through Project into Expand/ScanNodes",
                           "When enabled, pushes WHERE predicates that appear "
                           "after WITH clauses through the Project node into "
                           "the underlying Expand or ScanNodes for early SQL filtering.",
                           &plexaridb_opt_filter_through_project,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.optimizer_column_pruning",
                           "Prune unused edge/node properties from SPI queries",
                           "When enabled, skips fetching edge properties for "
                           "anonymous or unreferenced edge variables and node "
                           "properties for scan nodes whose variable is only "
                           "used as a traversal anchor.",
                           &plexaridb_opt_column_pruning,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.optimizer_index_aware",
                           "Enable index-aware query generation for Expand",
                           "When enabled, generates index-only-scannable SQL "
                           "for Expand nodes with anonymous/unreferenced edges "
                           "by omitting e.edge_id from SELECT (replaced with "
                           "0::bigint constant), allowing PostgreSQL to use the "
                           "covering index (from_node, edge_type) INCLUDE (to_node).",
                           &plexaridb_opt_index_aware,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.optimizer_selectivity_aware",
                           "Enable compound selectivity estimation",
                           "When enabled, the cardinality estimator applies "
                           "0.33^N for N ANDed WHERE predicates instead of "
                           "flat 0.33, giving more accurate row estimates for "
                           "multi-condition compound filters.",
                           &plexaridb_opt_selectivity_aware,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.opt_count_store_estimates",
                           "Use the count store for exact cardinality estimates",
                           "When enabled, the cardinality estimator reads "
                           "pdb_label_counts / pdb_edge_type_counts / "
                           "pdb_triple_counts to get exact counts for label "
                           "scans and typed expansions, instead of dividing "
                           "by distinct_labels / distinct_edge_types (which "
                           "assumes uniform distribution). Falls back to "
                           "the legacy uniform estimates when the count "
                           "store is empty.",
                           &plexaridb_opt_count_store_estimates,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    /* Dead variable elimination in WITH */
    DefineCustomBoolVariable("plexaridb.opt_dead_variable_elim",
                           "Enable dead variable elimination in WITH projections",
                           "When enabled, WITH projection items that are never "
                           "referenced downstream are pruned, identity "
                           "WITH projections (no sort/limit/distinct) are "
                           "eliminated entirely, and a statement ending in "
                           "CREATE does not build the node values no clause reads.",
                           &plexaridb_opt_dead_variable_elim,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    /* A variable-length path anchored at its far end is planned from
     * that end, and an OR over the two endpoints becomes two anchored
     * halves. */
    DefineCustomBoolVariable("plexaridb.opt_path_inversion",
                           "Plan a path from its anchored end",
                           "When enabled, a pattern path whose first node is a "
                           "bare label scan and whose last node carries inline "
                           "properties or an equality in the WHERE (for a path "
                           "with no variable-length hop, an equality on its id) "
                           "is planned "
                           "as its mirror image, and a WHERE that is an OR over "
                           "the path's two endpoints is planned as two anchored "
                           "halves under UNION ALL.",
                           &plexaridb_opt_path_inversion,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    /* Cartesian product join reordering */
    DefineCustomBoolVariable("plexaridb.opt_cartesian_reorder",
                           "Enable Cartesian product join reordering",
                           "When enabled, Cartesian product children are "
                           "reordered after cardinality estimation so the "
                           "smaller result set drives the outer loop. Also "
                           "reorders independent MATCH pattern paths by "
                           "selectivity heuristics.",
                           &plexaridb_opt_cartesian_reorder,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.optimizer_index_filter_pushdown",
                           "Strip pushed predicates from residual Filter node",
                           "When enabled, removes scalar predicates that were "
                           "already pushed into ScanNodes/Expand SQL from the "
                           "residual Filter, eliminating redundant per-row "
                           "evaluation and enabling PostgreSQL to use wide "
                           "index scans without post-filter overhead.",
                           &plexaridb_opt_index_filter_pushdown,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    /* Cross-Project column pruning */
    DefineCustomBoolVariable("plexaridb.opt_cross_project_pruning",
                           "Enable cross-Project column pruning",
                           "When enabled, column pruning propagates through "
                           "Project (WITH) node boundaries so Expand and "
                           "ScanNodes operators below Projects can skip "
                           "fetching JSONB properties for variables that "
                           "are only used as join keys above.",
                           &plexaridb_opt_cross_project_pruning,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    /* Predicate simplification */
    DefineCustomBoolVariable("plexaridb.opt_predicate_simplification",
                           "Enable IN-list + equality predicate simplification",
                           "When enabled, redundant predicates on the same "
                           "property are simplified before pushdown: "
                           "e.prop IN [a,b] AND e.prop = a becomes e.prop = a, "
                           "and contradictions become false.",
                           &plexaridb_opt_predicate_simplification,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    /* Lazy OR filter with LIMIT */
    DefineCustomBoolVariable("plexaridb.opt_lazy_or_filter",
                           "Enable lazy OR filter evaluation with LIMIT",
                           "When enabled, Filter nodes with a LIMIT hint "
                           "stop evaluating after enough matching rows are "
                           "found, avoiding unnecessary predicate evaluation "
                           "on remaining child rows.",
                           &plexaridb_opt_lazy_or_filter,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    /* Multi-hop join cost hints */
    DefineCustomBoolVariable("plexaridb.opt_multihop_cost_hints",
                           "Enable PostgreSQL join-order hints for multi-hop collapse",
                           "When enabled, a multi-hop collapsed SQL query runs "
                           "under a raised join_collapse_limit / from_collapse_limit, "
                           "for that statement only, "
                           "to let PostgreSQL explore all join orderings. This "
                           "prevents slow queries where indexes exist but join "
                           "order is suboptimal.",
                           &plexaridb_opt_multihop_cost_hints,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    /* Splitting a chain of variable-length hops so the walks from both
     * ends meet in the middle. */
    DefineCustomBoolVariable("plexaridb.opt_closure_split",
                           "Compile closure patterns as an intersection instead of a filter",
                           "A cycle like (a)-[]->(b)-[]->(c)-[]->(a) is otherwise "
                           "enumerated in full and filtered by a trailing "
                           "n<last>.node_id = <a> predicate, which the planner cannot "
                           "use to prune, so the rows built can outnumber the rows "
                           "returned by orders of magnitude. "
                           "When enabled, the chain is split at a probed midpoint and "
                           "expanded from BOTH ends of the anchor, turning the closure "
                           "from a predicate into a join key. Off restores the "
                           "single-direction enumeration.",
                           &plexaridb_opt_closure_split,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    /* Partial collapse across a clause boundary */
    DefineCustomBoolVariable("plexaridb.opt_multihop_collapse",
                           "Compile a chain of directed hops into one SQL join",
                           "A chain of two or more directed, typed Expands -- "
                           "with the closing pattern of a WHERE such as "
                           "(a)-->(c) on (a)-->(b)-->(c) rendered as a "
                           "semi-join -- runs as one query, or through the "
                           "native chain it tries first. Off serves every hop "
                           "on its own, the closing pattern tested on each "
                           "row: the fallback the fast-path differential "
                           "compares the collapse with.",
                           &plexaridb_opt_multihop_collapse,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.opt_partial_collapse",
                           "Collapse a hop chain that ends at a clause boundary",
                           "Chain collection for the multi-hop collapse stops when "
                           "the next Expand belongs to a different MATCH clause. "
                           "The chain collected up to that point is still "
                           "collapsible, and collapsing it puts later hops' "
                           "selective filters inside the join instead of "
                           "materialising every intermediate row first. Off "
                           "abandons the whole collapse at such a boundary.",
                           &plexaridb_opt_partial_collapse,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    /* Sort+Limit pushdown through DISTINCT */
    DefineCustomBoolVariable("plexaridb.opt_sortlimit_distinct",
                           "Serve RETURN DISTINCT ... ORDER BY ... LIMIT via the sort pushdown",
                           "Without this, the sort+limit pushdown declines any plan "
                           "with a Distinct above the Sort, and the query falls to "
                           "an Expand that enumerates every candidate row. When "
                           "enabled, the pushdown "
                           "over-fetches sorted candidates, dedups them in order, "
                           "and keeps the first LIMIT distinct rows -- declining "
                           "(exact-or-absent) whenever dedup leaves fewer than "
                           "LIMIT rows without proof the candidate set was "
                           "exhaustive. Off declines every such plan.",
                           &plexaridb_opt_sortlimit_distinct,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    /* Reverse-driven multi-hop collapse */
    DefineCustomBoolVariable("plexaridb.opt_reverse_collapse",
                           "Drive a collapsed hop chain from a selective terminal node",
                           "The multi-hop collapse otherwise always expands from the "
                           "anchor array, even when the far end of the chain carries "
                           "an inline property filter that matches almost nothing, "
                           "so it enumerates every row the near end reaches before "
                           "the filter that prunes them. When "
                           "enabled and a fan-out probe prices the terminal side "
                           "cheaper, the chain is emitted backwards from the nodes "
                           "matching that filter, with anchor membership enforced by "
                           "a semi-join over the same $1 array. Off restores the "
                           "anchor-driven emission.",
                           &plexaridb_opt_reverse_collapse,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    /* Running a chain of hops in C over the store, without SQL per hop. */
    DefineCustomBoolVariable("plexaridb.exec_native_chain",
                           "Execute eligible collapse chains natively over the CSR",
                           "When a hop chain's mid-chain predicates are fully "
                           "expressible against the graph store (interned edge "
                           "types, label-clean node types, trail, self-closure), "
                           "traverse it in C instead of compiling to SQL -- the "
                           "SQL form pushes every candidate edge through the "
                           "executor as a tuple, however few rows survive. Heap "
                           "access drops to a terminal-seed lookup "
                           "and one batched property fetch for survivors. Named "
                           "graphs and any inexpressible predicate fall back to "
                           "the SQL emitters. Off restores SQL emission for all "
                           "chains.",
                           &plexaridb_exec_native_chain,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.opt_limit_early_stop",
                           "Stop a chain of hops once a LIMIT above it has its rows",
                           "A LIMIT with no ORDER BY and no DISTINCT between it "
                           "and a chain of hops bounds the chain's last hop "
                           "only. On, a chain walked in the graph store stops "
                           "at that many paths, and a chain run hop by hop "
                           "runs the hop below the last under a bound first, "
                           "then a wider one, then none, until the last hop "
                           "has its rows; a statement that writes always "
                           "reads the hop below whole. Off reads every hop "
                           "below the last whole.",
                           &plexaridb_opt_limit_early_stop,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.native_chain_key_prune",
                           "Fetch only the survivors a Sort/Limit above the native chain can keep",
                           "When the plan orders first by a chain variable's "
                           "store-resident property and a literal LIMIT keeps k "
                           "rows, the native chain's emission keeps the paths "
                           "whose key is among the k smallest (largest, DESC) "
                           "distinct values and fetches heap properties for "
                           "those only; the Sort, Distinct and Limit above "
                           "finish the answer from that superset. A predicate "
                           "the row must still decide, a missing column or an "
                           "unorderable value leaves the emission unpruned.",
                           &plexaridb_native_chain_key_prune,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.native_chain_latest_prune",
                           "Keep only the paths a latest-per-group top-K can return",
                           "When the plan groups a native chain's rows with "
                           "head(collect(...)) after an ORDER BY and keeps the "
                           "top K groups of a second ORDER BY, the chain's "
                           "emission keeps each group's first path of the K "
                           "first groups, its keys read from the store's "
                           "columns, and the operators above finish on those. "
                           "A key that is not a clean integer, or a tie the "
                           "operators above could break either way, keeps "
                           "every path.",
                           &plexaridb_native_chain_latest_prune,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.csr_typed_runs",
                           "Read only a run's (type, direction) sub-range on a typed-run store",
                           "The graph store keeps every node's run sorted by "
                           "(edge type, direction, neighbor).  When on, the native "
                           "chain executor and pdb_csr_expand binary-search the "
                           "sub-range they need instead of scanning the whole run "
                           "(a person's 1-2 WORKS_AT among ~1,000 entries).  Off "
                           "scans whole runs on any store; results are identical "
                           "either way -- this is the differential's switch.",
                           &plexaridb_csr_typed_runs,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.csr_ntype_runs",
                           "Read neighbor-type sub-bands and the functional tally from the store",
                           "The graph store keeps each (type, direction) run "
                           "section further sorted by the neighbor's node type, "
                           "and records per edge type whether any node carries "
                           "two edges of the type on a side.  When on, labeled "
                           "counts bisect the sub-band they need and provably "
                           "duplicate-free walks skip dedup.  Off iterates whole "
                           "runs and deduplicates; results are identical either "
                           "way -- this is the differential's switch.",
                           &plexaridb_csr_ntype_runs,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.scan_topk_index",
                           "Serve a labeled node scan's ORDER BY <key> LIMIT k from the store's value-sorted pairs",
                           "When a scan carries one sort key with a limit and the store "
                           "holds the key as a numeric column for the label, the scan "
                           "reads the first values in order in NULL-safe arms (the "
                           "non-NULL values, then the JSON-null and missing-key rows in "
                           "the engine's own NULLS order) instead of sorting the whole "
                           "label.  Off restores the single-statement jsonb ORDER BY; "
                           "results are identical either way -- this is the "
                           "differential's switch.",
                           &plexaridb_scan_topk_index,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.malloc_trim_threshold_mb",
                            "Freed heap a backend keeps before returning it to the kernel (MB); 0 = glibc default",
                            "Applied once at library load (M_TRIM_THRESHOLD) and inherited by every "
                            "backend.  A query that tears down a large SPI context otherwise hands "
                            "its heap back through brk and the next query page-faults it in again "
                            "(~20k minor faults per query measured).  Footprint: a backend may keep "
                            "up to this much freed heap between queries.  Postmaster context.",
                            &plexaridb_malloc_trim_threshold_mb,
                            256, 0, 65536,
                            /* postmaster context only while preloading: a load into a running
                             * server (LOAD / CREATE EXTENSION) may not create PGC_POSTMASTER
                             * variables, and there the policy applies to that backend alone */
                            process_shared_preload_libraries_in_progress ? PGC_POSTMASTER : PGC_BACKEND,
                            GUC_UNIT_MB,
                            NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.malloc_mmap_threshold_mb",
                            "Allocations below this size come from the retained heap rather than a private mapping (MB); 0 = glibc default",
                            "Applied once at library load (M_MMAP_THRESHOLD) and inherited by every "
                            "backend.  glibc maps blocks above its (dynamic, at most 32 MB) threshold "
                            "individually and unmaps them on free, so they are page-faulted in again "
                            "on every query regardless of the trim threshold.  Postmaster context.",
                            &plexaridb_malloc_mmap_threshold_mb,
                            256, 0, 4096,
                            /* postmaster context only while preloading: a load into a running
                             * server (LOAD / CREATE EXTENSION) may not create PGC_POSTMASTER
                             * variables, and there the policy applies to that backend alone */
                            process_shared_preload_libraries_in_progress ? PGC_POSTMASTER : PGC_BACKEND,
                            GUC_UNIT_MB,
                            NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.malloc_top_pad_mb",
                            "Extra heap requested on each growth so small growths need no syscall (MB); 0 = glibc default",
                            "Applied once at library load (M_TOP_PAD) and inherited by every backend.  "
                            "Postmaster context.",
                            &plexaridb_malloc_top_pad_mb,
                            64, 0, 4096,
                            /* postmaster context only while preloading: a load into a running
                             * server (LOAD / CREATE EXTENSION) may not create PGC_POSTMASTER
                             * variables, and there the policy applies to that backend alone */
                            process_shared_preload_libraries_in_progress ? PGC_POSTMASTER : PGC_BACKEND,
                            GUC_UNIT_MB,
                            NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.trail_fetch_by_tid",
                           "Fetch a var-length expansion's distinct edges by the graph store's heap TIDs",
                           "Under the store's freshness gate (TID surface present, pdb_edges "
                           "relfilenumber as built, delta and segments zero) the trail emitter "
                           "fetches edge rows with ctid = ANY instead of edge_id = ANY: a heap "
                           "read per edge instead of a B-tree descent (0.57 s vs 1.9 s for 2.28M "
                           "edges).  Off, or when the gate fails, the id fetch runs; rows are "
                           "identical either way -- this is the differential's switch.",
                           &plexaridb_trail_fetch_by_tid,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.count_distinct_dst_in_emitter",
                           "Count distinct destinations of a var-length expansion in its emitter, without rows",
                           "When an ungrouped count(DISTINCT dst) sits directly over a VarExpand "
                           "(or over the Filter carrying its pushed quantifier), the trail "
                           "emitter marks destination ordinals and feeds a shared set instead "
                           "of building a row per path, and skips the node fetch when no "
                           "destination filter needs it.  Rows any other path still emits are "
                           "folded into the same set.  Off runs the row-by-row aggregate; the "
                           "answer is identical either way -- this is the differential's switch.",
                           &plexaridb_count_distinct_dst_in_emitter,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.native_edge_verdicts",
                           "Decide a sole-reader edge quantifier from the graph store's hot pairs without fetching the edges",
                           "When the pushed any/all/none/single over a var-length relationship "
                           "variable is that variable's only reader and its predicate compiles "
                           "against hot-registered edge properties, the trail emitter sorts its "
                           "distinct edges once, merges them against the pairs for the verdicts, "
                           "takes destinations from the walk's recorded positions, and never "
                           "reads or builds an edge row.  Off, or when the proof or the compile "
                           "fails, the fetch-and-evaluate path runs; rows are identical either "
                           "way -- this is the differential's switch.",
                           &plexaridb_native_edge_verdicts,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.edge_jsonb_direct",
                           "Write an edge's JSONB in its binary layout from the row's bytes",
                           "The edge builder merges the four system pairs into the stored "
                           "property object's pairs and writes the container directly, "
                           "instead of pushing every token through a parse state and "
                           "serialising.  Off takes the general builder; the bytes are "
                           "identical either way (pdb_edge_jsonb_check proves it per edge) "
                           "-- this is the differential's switch.",
                           &plexaridb_edge_jsonb_direct,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.node_jsonb_direct",
                           "Write a node's JSONB in its binary layout from the row's bytes",
                           "The node builder merges _id and the label array into the stored "
                           "property object's pairs and writes the container directly, "
                           "instead of pushing every token through a parse state and "
                           "serialising.  Off takes the general builder; the bytes are "
                           "identical either way (pdb_node_jsonb_check proves it per node) "
                           "-- this is the differential's switch.",
                           &plexaridb_node_jsonb_direct,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.row_jsonb_direct",
                           "Write each result row's JSONB object in its binary layout",
                           "The projection wraps a row's column values into one object by "
                           "copying each value's container bytes into place, instead of "
                           "re-tokenising every node, relationship, list and map through a "
                           "parse state per row.  Off takes the general builder; the bytes "
                           "are identical either way -- this is the differential's switch.",
                           &plexaridb_row_jsonb_direct,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.scan_probe",
                           "Choose a labeled scan's property-equality plan by a bounded probe of the label",
                           "For a single-label scan whose count-store size is at most "
                           "plexaridb.scan_probe_max_label_rows and whose pushed predicates "
                           "carry a scalar equality, the executor first filters the label's "
                           "first K rows by the ->> forms: a full page answers a pushed LIMIT "
                           "outright, and a hit rate of at least plexaridb.scan_probe_min_hit_pct "
                           "takes the label-filter form of an unlimited scan; otherwise the GIN "
                           "containment SQL runs.  Rows are identical either way; "
                           "pdb_scan_probes()/pdb_scan_probe_hits() prove which arm ran.",
                           &plexaridb_scan_probe,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.scan_probe_max_label_rows",
                            "Largest label (count-store rows) the scan probe applies to",
                            "Above this size the containment SQL runs unprobed: a label-filter "
                            "scan of a large label costs seconds where the GIN answers a rare "
                            "value in a millisecond.",
                            &plexaridb_scan_probe_max_label_rows,
                            500000, 0, INT_MAX,
                            PGC_USERSET,
                            0,
                            NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.scan_probe_min_hit_pct",
                            "Probe hit rate (percent of probed rows) at which an unlimited scan takes the label-filter form",
                            NULL,
                            &plexaridb_scan_probe_min_hit_pct,
                            1, 0, 100,
                            PGC_USERSET,
                            0,
                            NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.delta_index_tail",
                           "Keep the newest entries of the delta apart instead of sorting each into the index",
                           "A backend's index over the delta keeps node entries sorted by node "
                           "and relationship entries sorted by owner and by id.  On, an open "
                           "under writes appends the entries committed since the last one: node "
                           "entries are read in place and relationship entries are kept in a "
                           "second sorted run, each merged in once it is long enough.  Off, "
                           "every open merges, work in the size of the delta.  The answers are "
                           "the same.",
                           &plexaridb_delta_index_tail,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.node_changed_keys",
                           "Record on a node's new version which property keys it changed",
                           "On, an update of a node compares the new row with the one it "
                           "replaces and records which top-level property keys differ; a "
                           "backend looking for nodes whose key took a value beside other "
                           "writers then reads only the versions that changed that key.  Off, "
                           "no version records it and every version is read.  The answers are "
                           "the same.",
                           &plexaridb_node_changed_keys,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.jsonb_direct_verify",
                           "Build every directly assembled JSONB object both ways and compare the bytes",
                           "A proof mode for the direct node, relationship and result-row "
                           "writers: each object is also built by the general parse-state "
                           "builder and any byte difference is an error naming the entity; "
                           "pdb_jsonb_direct_verified() counts the comparisons.  Costs the "
                           "general build on top of the direct one.",
                           &plexaridb_jsonb_direct_verify,
                           false,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.verify_slot_merge",
                           "Refuse a Cartesian product whose two sides bind one variable slot differently",
                           "Each side of a Cartesian product binds its own variables, so a "
                           "slot both sides fill holds one binding: a correlated right side "
                           "carries the left row's own values.  Two different values in one "
                           "slot are a scope the planner did not close (a WITH's dropped "
                           "name read back as a binding), raised as an internal error "
                           "rather than merged into a wrong row.  Off skips the comparison.",
                           &plexaridb_verify_slot_merge,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.push_edge_quantifier",
                           "Decide any/all/none/single(x IN r WHERE ...) over a var-length relationship list once per distinct edge",
                           "The planner attaches the quantifier to the VarExpand that binds r; "
                           "the trail emitter evaluates the predicate once per distinct edge "
                           "and drops failing paths before they become rows, and the Filter "
                           "above passes its input through when every row was decided.  Off "
                           "leaves the Filter to evaluate per row; results are identical "
                           "either way -- this is the differential's switch.",
                           &plexaridb_push_edge_quantifier,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.count_store_paths",
                           "Answer provable counts from the graph store without building rows",
                           "A count over a typed hop whose sources come from an executed "
                           "input counts through the CSR topology; count(DISTINCT dst) "
                           "over a level-served var-expand is the frontier size; a directed "
                           "edge-type count is the build-time tally.  The typed-hop and "
                           "frontier counts read a source with pending edge ops through the "
                           "statement's view; the "
                           "build-time tally still needs a store with nothing pending; every "
                           "count is exact or refused.  Off restores the row-materializing "
                           "paths; results are identical either way -- this is the "
                           "differential's switch.",
                           &plexaridb_count_store_paths,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.count_frontier_record_filter",
                           "Count a var-length expansion's distinct destinations under a predicate the store's columns cannot decide",
                           "count(DISTINCT dst) over a level-served var-expand with a destination "
                           "predicate that reads only the destination's properties, constants and "
                           "parameters: the store walks the frontier, then each distinct destination's "
                           "node is read once and the predicate evaluated on it, and a Filter that "
                           "repeats a pushed parameter predicate is decided with it.  Off restores "
                           "the row path; results are identical either way -- this is the "
                           "differential's switch.",
                           &plexaridb_count_frontier_record_filter,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.sort_limit_pushdown",
                           "Answer ORDER BY ... LIMIT k over an expand by a top-k fetch",
                           "A Limit (a literal k up to 1000) over a Sort over an expand, "
                           "with its projection, is answered by fetching the best k "
                           "destinations per source in SQL or from the store and "
                           "projecting only those, instead of sorting every row.  Off "
                           "sorts every row; results are identical either way.",
                           &plexaridb_sort_limit_pushdown,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.count_scan_sql",
                           "Count a bare label scan with one SQL COUNT(*)",
                           "count(*) over a scan (the count-store tally aside) is one SQL COUNT(*) over pdb_nodes instead of building a row per node.  Off builds the rows; results are identical either way.",
                           &plexaridb_count_scan_sql,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.dst_grouped_pushdown",
                           "Count grouped by a hop's end in one SQL join",
                           "A count grouped on the end of one or more hops is one SQL join of the hops' edges, summing each source's multiplicity, instead of building a row per match.  Off builds the rows; results are identical either way.",
                           &plexaridb_dst_grouped_pushdown,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.topn_degree_pushdown",
                           "ORDER BY count DESC LIMIT k of a degree in SQL",
                           "A count grouped by a hop's source under ORDER BY count DESC LIMIT k is one SQL GROUP BY with LIMIT instead of counting every source.  Off counts every source; results are identical either way.",
                           &plexaridb_topn_degree_pushdown,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.gai_hub_aggregate",
                           "Count a hub's multi-hop distinct reach from the store",
                           "A count(DISTINCT x) over a multi-hop walk from one hub is answered by a per-hop deduplicated walk of the store's runs instead of building every path.  Off builds the rows; results are identical either way.",
                           &plexaridb_gai_hub_aggregate,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.aggregate_tree_pushdown",
                           "Count sibling hops from one node in one SQL join",
                           "An aggregate over sibling hops rooted at one node is one SQL join of their edges (or a store read) instead of the rows' cross product.  Off builds the rows; results are identical either way.",
                           &plexaridb_aggregate_tree_pushdown,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.scan_expand_fusion",
                           "Scan and expand in one SQL join",
                           "A node scan under one hop is fetched with the hop's edges in one SQL join instead of a scan and then an expand.  Off scans, then expands; results are identical either way.",
                           &plexaridb_scan_expand_fusion,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.anchored_expand_sql",
                           "Expand many sources from a filtered anchor in one SQL walk",
                           "A hop from many sources whose end set is small is walked backward from the end set in SQL instead of forward per source.  Off expands per source; results are identical either way.",
                           &plexaridb_anchored_expand_sql,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.expand_gai",
                           "Expand one hop from the store with no SQL",
                           "A hop is served from the store's adjacency runs in C (no SQL) when the store is loaded.  Off fetches the hop's edges with SQL; results are identical either way.",
                           &plexaridb_expand_gai,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.shortest_csr",
                           "Shortest paths from the store",
                           "shortestPath, allShortestPaths and the GQL selectors are answered by a breadth-first walk of the store's runs (a predecessor DAG for ALL) instead of SQL per level.  Off searches with SQL; results are identical either way.",
                           &plexaridb_shortest_csr,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.varexpand_store_neighbors",
                           "A variable-length walk reads the store's neighbors",
                           "A depth-first variable-length walk reads each node's neighbors from the store's runs instead of one SQL fetch per node.  Off fetches with SQL; results are identical either way.",
                           &plexaridb_varexpand_store_neighbors,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.subq_pair_probe",
                           "EXISTS over a bound pair from the store or a cached probe",
                           "EXISTS { (a)-[:T]-(b) } with both ends bound is answered from the store's runs, or a cached prepared SQL probe, instead of planning and running the subquery.  Off runs the subquery; results are identical either way.",
                           &plexaridb_subq_pair_probe,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.count_match_pushdown",
                           "Answer a count over one hop from one SQL join",
                           "count(*) or count(x) over a hop from a scanned or an executed "
                           "source is answered by one SQL join over the hop's edges (or "
                           "the chained count, or the edge-type tally) instead of building "
                           "a row per match.  A Filter between the count and the hop is "
                           "rendered into the join or the tier declines.  Off builds the "
                           "rows; results are identical either way.",
                           &plexaridb_count_match_pushdown,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.aggregate_pushdown",
                           "Answer a grouped count over one hop from one SQL GROUP BY",
                           "A count grouped by the hop's source or destination is answered "
                           "by one SQL GROUP BY over the hop's edges (the destination-grouped "
                           "and top-n degree forms included) instead of building a row per "
                           "match.  A Filter between the count and the hop is rendered into "
                           "the SQL or the tier declines.  Off builds the rows; results are "
                           "identical either way.",
                           &plexaridb_aggregate_pushdown,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.plan_correlated_anchor",
                           "Plan a scan that references an input-bound variable as a per-row lookup",
                           "MATCH (p:L {k: var}) or MATCH (p:L) WHERE p.k = var, with var bound "
                           "by UNWIND / WITH / an earlier clause, becomes a correlated nested "
                           "loop: the scan re-runs per input row with the row's value in its "
                           "SQL (an indexed probe) instead of an independent label scan "
                           "filtered afterwards.  Off restores the independent plan; results "
                           "are identical either way -- this is the differential's switch.",
                           &plexaridb_plan_correlated_anchor,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.plan_correlated_expressions",
                           "Plan a scan keyed by an expression of earlier rows as a per-row lookup",
                           "MATCH (p:L {k: toInteger(row.k)}) and MATCH (p:L) WHERE p.k = row.k, "
                           "the key an expression of values bound before the MATCH (variables, "
                           "properties, operators, functions of their arguments alone), plan "
                           "as the correlated lookup a bare variable gets: the WHERE equality "
                           "moves into the map, and the map keeps the expression.  Off peels "
                           "them into a filter over the label, as before; results are "
                           "identical either way -- the differential's switch.",
                           &plexaridb_plan_correlated_expressions,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.gai_dst_label",
                           "Let the zero-SQL expand check one clean destination label",
                           "A hop whose destination carries one label that stands for a "
                           "node type in the store is served without SQL, each neighbour's "
                           "type read from the store; a neighbour written since the build "
                           "sends the hop to SQL.  Off restores the SQL tiers for labelled "
                           "destinations; results are identical either way.",
                           &plexaridb_gai_dst_label,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.subq_meet_probe",
                           "Serve two-hop pattern predicates with both ends bound from typed runs",
                           "A pattern (a)-[:T1]-()-[:T2]-(b), a and b bound, the middle "
                           "anonymous and plain, both hops directed with different types, is "
                           "answered from a's T1 band and b's T2 band: EXISTS is a common "
                           "middle node, COUNT the paths through the common ones.  Off "
                           "restores the per-row SQL; results are identical either way.",
                           &plexaridb_subq_meet_probe,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.subq_degree_probe",
                           "Serve bare COUNT{}/EXISTS{} one-endpoint hops from typed runs",
                           "A bare single-hop pattern subquery with exactly one bound "
                           "endpoint is a degree read: COUNT returns the typed-run degree, "
                           "EXISTS returns degree > 0, from the default graph under a fresh "
                           "node epoch, a pending edge op read through the statement's view: "
                           "the run's length for a "
                           "directed hop, and an undirected self-loop counted once.  Off "
                           "restores the per-row SQL probe; results are "
                           "identical either way -- the differential's switch.",
                           &plexaridb_subq_degree_probe,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.plan_semi_expand",
                           "Execute existence-witness expands as semi-joins",
                           "An Expand whose destination and edge are referenced nowhere "
                           "above it and whose rows feed only a multiplicity-collapsing "
                           "boundary (DISTINCT, or an all-DISTINCT aggregate) emits each "
                           "input row at most once through one batched existence probe. "
                           "Planner-affecting: part of the plan-cache GUC mask. "
                           "Off restores full enumeration; results are identical either "
                           "way -- the differential's switch.",
                           &plexaridb_plan_semi_expand,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.scan_bound_where",
                           "Resolve UNWIND/WITH-bound WHERE values into the scan SQL",
                           "On a correlated scan, WHERE p.k = <bound var>, p.k IN <bound "
                           "list>, and id(p) = <bound var> evaluate their right-hand sides "
                           "against the current feed row at SQL-build time and render "
                           "through the same arms the literal spellings use.  Off "
                           "leaves them to the residual Filter over an unfiltered scan; "
                           "results are identical either way -- the differential's switch.",
                           &plexaridb_scan_bound_where,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.scan_hot_id_probe",
                           "Resolve the {id: N} property arm from a registered hot id column",
                           "The dual-arm id probe's property side runs through the jsonb_ops "
                           "GIN, whose value entries collide across keys.  Where the scan's "
                           "type-clean label has a registered CLEAN id column under a "
                           "fresh epoch, the candidates are resolved from the column instead "
                           "(a per-backend sorted probe cache).  Off restores the GIN arm; "
                           "results are identical either way -- the differential's switch.",
                           &plexaridb_scan_hot_id_probe,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.scan_topology_key",
                           "Narrow a filter on a topology graph's key through the key map",
                           "An equality on the source's key of a topology label narrows the "
                           "scan to the nodes the map names, and the filter stays to read "
                           "them.  Off reads every row of the label from the source; results "
                           "are identical either way -- the differential's switch.",
                           &plexaridb_scan_topology_key,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.scan_key_pairs",
                           "Find a scan's nodes through the store's pairs of an indexed key",
                           "A node scan or an expansion's source scan in the default graph, "
                           "with an equality on an indexed key, reads only the nodes the "
                           "store's value-sorted pairs name and keeps its own conditions as "
                           "the check.  Off reads every node of the label; results are "
                           "identical either way -- the differential's switch.",
                           &plexaridb_scan_key_pairs,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.merge_key_pairs",
                           "Find a MERGE's node through the store's pairs of an indexed key",
                           "A MERGE in the default graph of a single-graph catalog whose map "
                           "holds an indexed key reads the nodes the store's value-sorted pairs "
                           "name, as a MATCH's scan does, and keeps its own conditions as the "
                           "check.  Off reads every node of the label; results are identical "
                           "either way -- the differential's switch.",
                           &plexaridb_merge_key_pairs,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.pairs_unbuilt_label",
                           "Answer an equality on a label no base node carries from the delta",
                           "A property equality the store's pairs answer -- a MATCH's or a MERGE's "
                           "inline {k: v}, a pushed WHERE n.k = v -- on a label that no node of "
                           "the last build carries is answered from the value maps over the "
                           "nodes written since, this transaction's included, where it read "
                           "every node of the label or a uniqueness constraint's keys.  Off "
                           "restores that; results are identical either way -- the "
                           "differential's switch.",
                           &plexaridb_pairs_unbuilt_label,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.store_key_section",
                           "Answer a uniqueness constraint's key lookup from the graph store",
                           "A lookup of one key of a uniqueness constraint or node key -- a "
                           "MERGE's or a MATCH's {k: v} on the constraint's label and property "
                           "-- is answered from the node-keys section the last build wrote, "
                           "less the nodes written since, plus the nodes written since that "
                           "hold the value, where it read pdb_node_unique_keys.  Off restores "
                           "that; results are identical either way -- the differential's "
                           "switch.",
                           &plexaridb_store_key_section,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.constraint_keys_in_store",
                           "Keep a new uniqueness constraint's keys in the graph store",
                           "Read when CREATE CONSTRAINT makes a uniqueness constraint or node key "
                           "of one property: on, its keys are the node values the store holds, "
                           "and a write claims each key it gives a node there, where off keeps "
                           "them in pdb_node_unique_keys.  A label the store's last build holds "
                           "nodes of keeps the table until a build holds the constraint's keys; "
                           "pdb_graph_constraint_keys_home() moves a constraint either way.  It "
                           "decides where the keys live, not what any query answers.",
                           &plexaridb_constraint_keys_in_store,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.store_row_filter",
                           "Answer a restricted caller's hops from the graph store",
                           "Under row security or an engine scope the named hop tiers read the "
                           "store and judge each node by the caller's own policies and scope "
                           "before using it, where the edge policies are the ones "
                           "pdb_enable_rls() writes.  Off sends such a caller to the SQL form; "
                           "results are identical either way -- the differential's switch.",
                           &plexaridb_store_row_filter,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.merge_match_native",
                           "Read and lock a MERGE's matched node without a statement",
                           "A node MERGE whose key the store's pairs resolve reads each node, "
                           "checks the pattern on it and takes the row lock FOR UPDATE takes, "
                           "where the caller could run that locking read itself with no row "
                           "security, scope or tenant in force.  Off runs the locking statement; "
                           "results are identical either way -- the differential's switch.",
                           &plexaridb_merge_match_native,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.merge_set_on_create",
                           "Write the SET after a MERGE into the node the MERGE creates",
                           "A node MERGE that creates its node, followed directly by SET items "
                           "that write a value to it (a literal or parameter over one row; a "
                           "row's own value over many), inserts the node with those properties "
                           "instead of inserting it and then updating it; over many rows, a "
                           "matched and locked node that already holds the value is not "
                           "written again.  Off inserts and then updates; results are "
                           "identical either way -- the differential's switch.",
                           &plexaridb_merge_set_on_create,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.constraint_key_lookup",
                           "Find a node by a uniqueness constraint's key when the store cannot",
                           "A scan or MERGE in the default graph whose map or WHERE names the "
                           "one property of a uniqueness constraint or node key of its label "
                           "finds the node through the constraint's keys when the store's pairs "
                           "decline (no build yet, or too many nodes written since).  Off reads "
                           "every node of the label; results are identical either way -- the "
                           "differential's switch.",
                           &plexaridb_constraint_key_lookup,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.create_edge_batch",
                           "Write a relationship CREATE's rows in one statement",
                           "A CREATE of a relationship over many rows, outside every scope, "
                           "row-security restriction and edge-create hook, with properties "
                           "that read no graph, inserts its rows in statements of up to "
                           "10,000 instead of one a row.  Off writes one a row; results are "
                           "identical either way -- the differential's switch.",
                           &plexaridb_create_edge_batch,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.create_node_batch",
                           "Write a node CREATE's rows in one statement",
                           "A CREATE of a node over many rows, outside every scope, "
                           "row-security restriction and node-create hook, with properties "
                           "that read no graph, inserts its rows in statements of up to "
                           "10,000 instead of one a row.  Off writes one a row; results are "
                           "identical either way -- the differential's switch.",
                           &plexaridb_create_node_batch,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.merge_path_batch",
                           "Write the paths a MERGE over many rows creates in statements of many rows",
                           "A MERGE of a path whose every node and relationship is new to "
                           "the statement, with directed relationships, no ON CREATE or ON "
                           "MATCH action and properties built from values alone, still "
                           "matches each input row in turn, but writes the paths of the "
                           "rows that matched nothing together, as a CREATE over many rows "
                           "does and under its conditions.  A row whose pattern repeats an "
                           "unwritten one waits for that write.  Off creates each row's "
                           "path before the next row is matched; the nodes and "
                           "relationships are the same either way, their ids drawn in "
                           "another order -- the differential's switch.",
                           &plexaridb_merge_path_batch,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.set_row_batch",
                           "Write a SET of one node property over many rows in one statement",
                           "SET n.k = <value> over many rows, the value a row's own (a "
                           "parameter's field, an UNWIND's item) that reads no node, "
                           "relationship or pattern, outside every scope, row-security "
                           "restriction and user trigger on the nodes, updates every row's "
                           "node in one statement instead of one a row.  Off writes one a "
                           "row; results are identical either way -- the differential's "
                           "switch.",
                           &plexaridb_set_row_batch,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.base_node_memo",
                           "Keep the last node assembled from the store's base for the next read of it",
                           "A write reads one node several times a row (its lock, its match, "
                           "a trigger's old row, its update); on, the second and later reads "
                           "of a node in the base copy the first one's properties instead of "
                           "assembling them again.  The base does not change while it is "
                           "mapped, so the answers are identical either way.",
                           &plexaridb_base_node_memo,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.set_row_version",
                           "Write a SET over many rows of base nodes as store versions",
                           "A SET n.k over many rows writes its nodes through one UPDATE of "
                           "the node table.  On, where every node is in the store's base and "
                           "no trigger the UPDATE would fire guarantees anything for the "
                           "write (no tenant, no user, no constrained or indexed key, no "
                           "optional trigger, CHECK or rule on the table), each node's new "
                           "properties are staged as a store version under its lock instead.  "
                           "Off, the UPDATE.",
                           &plexaridb_set_row_version,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.merge_batch_operator",
                           "Run an UNWIND MERGE ... SET load as passes over its rows",
                           "UNWIND $rows AS r MERGE (n:L {k: r.k}) SET n.p = r.p, the "
                           "statement's last clause, under a uniqueness constraint on L.k, "
                           "runs a row at a time.  On, where every row's key names exactly one "
                           "node, the keys are looked up in one pass and the nodes written as "
                           "store versions in another, under the MERGE's locks and the SET's "
                           "conditions; any other batch runs as before.  Off, a row at a time.",
                           &plexaridb_merge_batch_operator,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.create_node_batch_direct",
                           "Write a batch of new nodes as COPY writes rows",
                           "A CREATE or MERGE that creates many nodes writes them as one "
                           "INSERT statement.  On, where the node table has no rule, no row "
                           "security, no CHECK constraint, no generated column and no "
                           "trigger outside the extension, the rows are written through the "
                           "executor's trigger and index machinery without the statement's "
                           "plan: the same privileges asked, every trigger run as the "
                           "statement runs it.  Off, the statement.",
                           &plexaridb_create_node_batch_direct,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.merge_lock_read_row",
                           "Lock a MERGE's matched node with the row its match read",
                           "A MERGE that reads its matched nodes itself locks each one through "
                           "the access method's row lock, which reads the row again under the "
                           "same snapshot; on, the lock is handed the row the match read and "
                           "asks only whether a newer committed version exists.  Off, the row "
                           "lock reads it again.",
                           &plexaridb_merge_lock_read_row,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.tam_relation_cache",
                           "Keep which of the extension's tables a relation is on its relation cache entry",
                           "On, the access method answers whether a relation is one of the "
                           "extension's own tables from its relation cache entry, which any "
                           "change to the relation invalidates; off, it asks the catalog on "
                           "every fetch, lock and insert.  The answers are identical either way.  "
                           "Superuser-only: it chooses how the access method's gate on "
                           "the extension's tables is answered.",
                           &plexaridb_tam_relation_cache,
                           true,
                           PGC_SUSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.merge_node_batch",
                           "Write the nodes a MERGE creates over many rows in one statement",
                           "A node MERGE over many rows with labels and properties, no ON "
                           "CREATE or ON MATCH, outside every scope, row-security restriction, "
                           "node-create hook and user trigger on the nodes, holds the nodes it "
                           "creates and inserts them in statements of up to 10,000; a later "
                           "row of the same pattern binds the node an earlier row created.  "
                           "Off writes one a row; results are identical either way -- the "
                           "differential's switch.",
                           &plexaridb_merge_node_batch,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomIntVariable("plexaridb.create_batch_max_kb",
                            "The property maps one statement of a CREATE's batch carries",
                            "A node or relationship CREATE over many rows closes a statement "
                            "at 10,000 rows or at this many kilobytes of property maps, "
                            "whichever comes first, so its arrays stay well under the 1 GB a "
                            "value may hold.  A single row over it is a statement of its own.",
                            &plexaridb_create_batch_max_kb,
                            65536, 1, 262144,
                            PGC_USERSET,
                            GUC_UNIT_KB,
                            NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.batch_key_probes",
                           "Run a correlated MATCH's key lookups as one query a chunk of rows",
                           "A MATCH whose node is found by an {id: <int>} map that the store's "
                           "hot column resolves, run once for each row before it (an UNWIND "
                           "feeding a MATCH), looks up a chunk of 4,096 rows' nodes in one "
                           "query instead of one query a row.  Off runs one a row; results are "
                           "identical either way -- the differential's switch.  "
                           "pdb_key_probe_batch_rows() counts the rows answered in a batch.",
                           &plexaridb_batch_key_probes,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    /* Literal structural lookups */
    DefineCustomBoolVariable("plexaridb.opt_literal_structural_lookups",
                           "Use literal values for graph-structural lookups in prepared plans",
                           "When enabled, edge types and node labels are inlined as SQL "
                           "literals in prepared plans instead of bind parameters. This "
                           "prevents PostgreSQL's generic-plan regression where the "
                           "optimizer loses selectivity information after 5 executions. "
                           "Inspired by arangodb#14496.",
                           &plexaridb_opt_literal_structural_lookups,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.opt_or_index_utilization",
                           "Rewrite OR equality branches to GIN-indexable containment",
                           "When enabled, OR predicates with equality branches are "
                           "rewritten from properties->>'key' = 'value' to "
                           "properties @> '{\"key\":\"value\"}'::jsonb, enabling "
                           "PostgreSQL BitmapOr scans via GIN indexes. "
                           "Inspired by hugegraph#1488.",
                           &plexaridb_opt_or_index_utilization,
                           true,
                           PGC_USERSET,
                           0,
                           NULL, NULL, NULL);

    /* The current graph. */
    DefineCustomStringVariable("plexaridb.current_graph",
                               "Current graph name for Cypher queries",
                               "Sets the active graph. All Cypher queries and "
                               "node/edge operations use this graph.",
                               &plexaridb_current_graph,
                               "default",
                               PGC_USERSET,
                               0,
                               NULL, assign_current_graph, NULL);

    /*
     * The scope settings -- allowed_labels, allowed_edge_types, tenant_id,
     * acl_node_predicate, acl_edge_predicate, acl_traversal_mode,
     * allowed_operations and current_user_id -- confine a session: the
     * engine renders them into every read, and the row-security policies
     * read them.  A session that may not set one may neither change nor
     * clear it:
     * - PGC_SUSET: PostgreSQL checks the privilege to set a parameter
     *   before it handles any value, so SET, SET LOCAL, RESET, SET ... TO
     *   DEFAULT, set_config with a value or NULL, an UPDATE of pg_settings,
     *   a function's SET clause and ALTER ROLE / DATABASE ... SET all
     *   refuse a role that is neither a superuser nor granted SET ON
     *   PARAMETER.  (A check hook would not do: PostgreSQL calls none when
     *   it restores a reset value.)
     * - GUC_NO_RESET_ALL: RESET ALL and DISCARD ALL check no privilege, so
     *   they leave these settings as they are.
     * An ALTER ROLE / DATABASE ... SET that a superuser or a granted role
     * made applies at login.  The pooled middleware holds the grant and
     * sets a scope with SET LOCAL in the request's transaction
     * (docs/security/multi-tenant.md).
     */
    DefineCustomStringVariable("plexaridb.allowed_labels",
                               "Comma-separated list of allowed node labels for traversal",
                               "When set, only nodes with at least one allowed label are "
                               "visible during MATCH traversal. Empty = all labels accessible.",
                               &plexaridb_allowed_labels,
                               "",
                               PGC_SUSET,
                               GUC_NO_RESET_ALL,
                               NULL, NULL, NULL);

    DefineCustomStringVariable("plexaridb.allowed_edge_types",
                               "Comma-separated list of allowed edge types for traversal",
                               "When set, only edges with an allowed type are traversable "
                               "during MATCH. Empty = all edge types accessible.",
                               &plexaridb_allowed_edge_types,
                               "",
                               PGC_SUSET,
                               GUC_NO_RESET_ALL,
                               NULL, NULL, NULL);

    /* Dynamic access control. */
    DefineCustomStringVariable("plexaridb.tenant_id",
                               "Tenant ID for automatic tenant isolation",
                               "When set, only nodes/edges whose properties->'tenant_id' "
                               "is this value as a JSON string are visible during Cypher "
                               "traversal (a numeric tenant_id belongs to no tenant). "
                               "A scope setting: only a superuser or a role granted SET "
                               "on it changes or clears it, and RESET ALL and DISCARD ALL "
                               "leave it.",
                               &plexaridb_tenant_id,
                               "",
                               PGC_SUSET,
                               GUC_NO_RESET_ALL,
                               NULL, NULL, NULL);

    /* SECURITY: the acl_*_predicate settings hold raw SQL fragments that
     * the Cypher SQL builder appends to its WHERE clauses as the session's
     * scope (cypher_exec_helpers.c).  Their whole purpose is to restrict
     * what a user can see, so a user who could set them for the session
     * (PGC_USERSET) could remove the filter from their own queries.
     *
     * Worse, the predicate is SQL text placed into the query, so a
     * malicious value could add a UNION SELECT branch that reads the data
     * the predicate was meant to hide.  Like every scope setting (above),
     * only a superuser or a role granted SET on it sets one. */
    DefineCustomStringVariable("plexaridb.acl_node_predicate",
                               "SQL WHERE predicate injected into node scans for ACL",
                               "Raw SQL expression appended to node scan WHERE clauses. "
                               "Example: properties->>'role' = 'public'. "
                               "A scope setting: only a superuser or a role granted SET "
                               "on it changes or clears it.",
                               &plexaridb_acl_node_predicate,
                               "",
                               PGC_SUSET,
                               GUC_NO_RESET_ALL,
                               NULL, NULL, NULL);

    DefineCustomStringVariable("plexaridb.acl_edge_predicate",
                               "SQL WHERE predicate injected into edge scans for ACL",
                               "Raw SQL expression appended to edge scan WHERE clauses. "
                               "Example: properties->>'access_level' = 'read'. "
                               "A scope setting: only a superuser or a role granted SET "
                               "on it changes or clears it.",
                               &plexaridb_acl_edge_predicate,
                               "",
                               PGC_SUSET,
                               GUC_NO_RESET_ALL,
                               NULL, NULL, NULL);

    /* ACL traversal mode: a tenant that could set it to 'filter' would
     * silence the audit an operator configured, so it is a scope setting
     * (above). */
    DefineCustomStringVariable("plexaridb.acl_traversal_mode",
                               "ACL behavior during graph traversal expansion",
                               "With an ACL predicate set, every step a pattern takes is audited from "
                               "the nodes it starts at: the relationships a step would take from what the "
                               "statement can see, that a predicate hides.  'filter' (default) excludes "
                               "them silently; 'block' excludes them and reports their count in a NOTICE "
                               "(SQL clients only); 'error' refuses the statement at the shallowest such "
                               "step.  Not steps: a node scan or id lookup, a bound relationship or list, "
                               "a procedure, MERGE's match.  Advisory: the filtering is the isolation.",
                               &plexaridb_acl_traversal_mode,
                               "filter",
                               PGC_SUSET,
                               GUC_NO_RESET_ALL,
                               NULL, NULL, NULL);

    /* The operation allow-list. */
    DefineCustomStringVariable("plexaridb.allowed_operations",
                               "Comma-separated list of allowed Cypher operations",
                               "Controls which Cypher operations are permitted. "
                               "Values: all, read, write, create, delete, merge, set, remove. "
                               "Default empty = all operations allowed. "
                               "Example: 'read' restricts to MATCH/RETURN only. "
                               "A scope setting: only a superuser or a role granted SET "
                               "on it changes or clears it, so a session restricted to "
                               "'read' cannot widen itself.",
                               &plexaridb_allowed_operations,
                               "",
                               PGC_SUSET,
                               GUC_NO_RESET_ALL,
                               NULL, NULL, NULL);

    /* Isolating each user's own subgraph. */
    DefineCustomStringVariable("plexaridb.current_user_id",
                               "Current user ID for subgraph-level isolation",
                               "When set (along with pdb_enable_user_isolation()), only "
                               "nodes/edges whose properties->>'creator_id' matches this "
                               "value are visible. Enables multi-user shared knowledge graphs. "
                               "A scope setting: only a superuser or a role granted SET "
                               "on it changes or clears it, and RESET ALL and DISCARD ALL "
                               "leave it.",
                               &plexaridb_current_user_id,
                               "",
                               PGC_SUSET,
                               GUC_NO_RESET_ALL,
                               NULL, NULL, NULL);

    /*
     * Settings read by name from SQL, by the count-store triggers, and by
     * the enterprise extension.  The core defines them because it reserves
     * the plexaridb prefix (pdb_reserve_guc_prefix): an add-on loads on its
     * first call, after the reservation has removed any placeholder, so a
     * name it defined itself would lose its configured value and refuse a
     * SET made before it loaded.
     */
    /* Read by plexaridb_enterprise's license install and verify.  The key
     * decides whose signatures count, so only a superuser or the server
     * configuration sets it.  Not hidden: it is a public key. */
    DefineCustomStringVariable("plexaridb.license_pubkey_pem",
                               "PEM public key that license tokens are verified against",
                               "Empty (the default) means the Plexari signing key embedded "
                               "in plexaridb_enterprise.  Set it, with ALTER SYSTEM or in "
                               "postgresql.conf, only for a self-signed test deployment.",
                               &plexaridb_license_pubkey_pem,
                               "",
                               PGC_SUSET,
                               0,
                               NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.skip_count_store",
                             "Skip the label and edge-type count triggers",
                             "For a bulk load that recounts afterwards.  While on, the "
                             "counts every session reads drift from the data, so only a "
                             "superuser sets it.",
                             &plexaridb_skip_count_store,
                             false,
                             PGC_SUSET,
                             0,
                             NULL, NULL, NULL);

    /* Set with SET LOCAL by the mapped-graph sync functions.  Not a
     * security boundary (027_mapped_write_guard.sql): it guards against
     * accident, like the Cypher write guard. */
    DefineCustomBoolVariable("plexaridb.mapped_sync_in_progress",
                             "True while a mapped-graph sync is writing",
                             "Set by the sync functions for their own transaction; the "
                             "mapped write guard lets their writes through.",
                             &plexaridb_mapped_sync_in_progress,
                             false,
                             PGC_USERSET,
                             GUC_NOT_IN_SAMPLE,
                             NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.bulk_edge_insert",
                             "Skip the per-row CSR delta on edge writes (cache mode only)",
                             "A loader's fast path: the next store build reads the rows "
                             "from the table.  In store mode the delta is the journal and "
                             "is always written.",
                             &plexaridb_bulk_edge_insert,
                             false,
                             PGC_USERSET,
                             0,
                             NULL, NULL, NULL);
}

/*
 * pdb_reserve_guc_prefix — refuse any plexaridb.* name the engine does not
 * define.  Called last in _PG_init, after every definition: a placeholder
 * already under the prefix (a misspelt postgresql.conf line) is removed with
 * a warning, and a later SET of an unknown name is an error, so a typo
 * cannot silently change nothing.
 */
void
pdb_reserve_guc_prefix(void)
{
    MarkGUCPrefixReserved("plexaridb");
}
