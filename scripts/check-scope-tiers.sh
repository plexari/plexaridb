#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-scope-tiers.sh -- every Cypher read and write applies the
# statement's scope or declines (returns no result, so a path that applies
# the scope answers) while one is set.
#
# THE CLASS
#
# The engine's scoping settings (plexaridb.tenant_id, allowed_labels,
# allowed_edge_types, acl_node_predicate, acl_edge_predicate) apply to
# every read and write.  A tier (one of the strategies an operator tries,
# cheapest first) that checks a hand-written subset of them, or none, lets
# a count over a label answer every tenant's rows, EXISTS find another
# tenant's node, a depth-first search ignore the label list, and a write
# by a forged `_id` change another tenant's node.  So the scope, like
# graph membership, has one builder that every SQL read goes through.
#
# THE RULE
#
# 1. Under src/query, pdb_scope_clause, pdb_scope_join and
#    pdb_scope_clause_param are called only by the scope builder
#    (cypher_exec_helpers.c), so every SQL read or write that renders a
#    membership renders it with the scope or through a form that refuses
#    while a scope is set.
# 2. The context's scope fields are read only by the scope's own functions:
#    the initializer, the predicates, the builder.
#    A tier asks cypher_exec_scope_active() (decline) or
#    cypher_exec_scope_row_path_only() (an SQL tier that serves through the
#    builder, and declines when only the plan's own operators, which build
#    each row, may answer), never a field.
# 3. Every function under src/query/cypher whose SQL text names a graph
#    relation (the tables, the store's set-returning readers, the count
#    store) is listed below with its class:
#      builder   it calls a builder form (cypher_scope_clause and its
#                siblings), one that renders the graph membership as well
#                as the scope: cypher_scope_filter renders the scope alone
#                and its read reaches every graph's rows, so a builder or
#                tier that calls it at any site fails unless SCOPE_ONLY
#                gives the reason no row outside the graph reaches its
#                answer;
#      tier      an SQL tier beside the plan's own operators: it calls a
#                builder form and declines on
#                cypher_exec_scope_row_path_only();
#                one that composes the store's expansion
#                (pdb_csr_expand) does so only behind
#                !cypher_exec_scope_active(ctx), its rows lacking the
#                columns an edge predicate reads;
#      declines  it calls a decline primitive (cypher_exec_scope_active,
#                pdb_ctx_default_graph, the refusing membership forms, a
#                gate listed in DECLINE_GATES);
#      via:F,G   it is called only from F and G, which decline;
#      checked   it writes a new row and registers it for the clause's
#                flush (cypher_scope_written_node / _edge), which re-reads
#                it under the scope (check-scope-writes.sh);
#      exempt    with the reason it returns no row the scope must hide.
#    A new function naming a relation fails until it is classified; a
#    listed function whose class no longer holds fails.
# 4. Every SPI_keepplan site under src/query is listed with its class: the
#    kept plan is keyed by something that carries the scope, it declines
#    under a scope, or it reads nothing the scope hides.
# 5. A value's system ids (_id, _start, _end) are the tables' ids.  An id
#    renumbered per session (an offset the builders add) obliges every
#    reader of a value's id to take it off again or refuse, and a reader
#    that does neither fetches another node: startNode(), shortestPath(a,
#    b), the APOC bridge, an expand's property backfill, every write.  So
#    nothing under src/ or sql/ may renumber an id: the swizzle name, an
#    id translation (cypher_scope_to_physical/_to_virtual,
#    cypher_scope_swizzled) and a virtual_id/_start/_end fail, and the
#    node and relationship builders (cypher_expr.c) write each system id
#    from a bare id variable, never an expression.
#
# KNOWN LIMITS: a relation named only through a #define or a variable is not
# seen; "via" trusts the call sites the scan finds (a call through a function
# pointer is not seen).  The regress test plexaridb_tenant_isolation holds
# the behaviour.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob
import re
import sys

ROOTS = sorted(glob.glob("src/query/cypher/*.c"))

RELATIONS = re.compile(
    r"\b(pdb_nodes|pdb_edges|pdb_edges_topology|pdb_edge_payload|pdb_node_graphs|"
    r"pdb_edge_scope|pdb_csr_expand|pdb_csr_topk|pdb_friends_within|pdb_vector_search|"
    r"pdb_label_counts|pdb_label_counts_staged|pdb_triple_counts|pdb_edge_type_counts|"
    r"pdb_hot_id_probe|pdb_node_embeddings)\b")
BUILDER_FORMS = re.compile(
    r"\b(cypher_scope_clause|cypher_scope_clause_by_id|cypher_scope_clause_in_graph|cypher_scope_filter|"
    r"cypher_scope_predicates_fail|"
    r"cypher_scope_node_id_visible|subq_scope_node|subq_scope_edge|"
    r"append_anti_join_sql|append_scan_anti_joins|append_expand_anti_joins|"
    # MERGE's ON CREATE actions: the scope, or the membership alone for the
    # row the clause just created and registered for its flush.
    r"mutate_inline_target_scope)\s*\(")
# cypher_scope_filter renders the scope settings alone: a read through it
# reaches every graph's rows, a departed node's among them.
SCOPE_ONLY_FORM = re.compile(r"\bcypher_scope_filter\s*\(")

# Builders and tiers that call cypher_scope_filter directly (each call is
# a read that renders the scope without the membership), each
# with the reason no row outside the graph can reach its answer.
SCOPE_ONLY = {
    "cypher_exec_mutate.c:mutate_require_visible_endpoints": "a write's check, while a scope is set, that the endpoints a row names are nodes the scope admits; which graph the new relationship joins is the write's own, settled by its membership triggers",
    "cypher_exec_mutate.c:exec_delete": "a delete's check, while a scope is set, that the row it names is one the scope admits; the id can be one a map was given, but a delete removes only the statement's own graph's membership (the default graph's bit, or the named graph's junction row), which a row outside that graph does not have",
}

WRITTEN_FORMS = re.compile(r"\b(cypher_scope_written_node|cypher_scope_written_edge)\s*\(")
# Gates that themselves decline on the scope (checked below).
DECLINE_GATES = ["native_ctx_static_ok", "native_chain_eligible", "ann_scope_set"]
DECLINE_PRIMS = re.compile(
    r"\b(cypher_exec_scope_active|pdb_ctx_default_graph|pdb_ctx_store_narrows|cypher_scope_clause_declined|"
    r"cypher_scope_clause_param|cypher_scope_assert_declined|"
    + "|".join(DECLINE_GATES) + r")\s*\(")
ROW_PATH_ONLY = re.compile(r"\bcypher_exec_scope_row_path_only\s*\(")

# The builder's own functions: the only callers of the membership renderer.
BUILDER_IMPL = {
    "cypher_exec_helpers.c": {
        "cypher_scope_clause", "cypher_scope_clause_by_id", "cypher_scope_membership",
        "cypher_scope_clause_declined_at", "cypher_scope_clause_param_at",
        "cypher_scope_clause_in_graph",
    },
}
# The functions that may read the context's scope fields.
FIELD_READERS = {
    "cypher_exec.c": {
        "cypher_exec_scope_read", "cypher_exec_scope_active",
        "cypher_exec_scope_row_path_only", "cypher_exec_scope_audited",
        "cypher_exec_scope_tenant_only",  # the tenant alone: a created node is stamped into it
        "cypher_session_scope_info",  # which filters are set, for pdb_acl_traversal_info; renders no SQL
        "cypher_exec_scope_labels_admit",  # a write's labels against the label list, in C, before the write
        "cypher_exec_scope_type_admits",  # a write's type against the type list, in C, before the write
        "cypher_exec_scope_custom_predicate",  # whether a created node must be re-read for the predicate
        "cypher_exec_scope_edge_predicate",  # whether a written relationship must be re-read for the predicate
    },
    "cypher_exec_mutate.c": {
        "cypher_remove_keeps_tenant",  # whether a tenant is set: the trigger keeps its tag
    },
    "cypher_visibility.c": {
        # the store's row judge: it applies the scope to a row in C, where
        # the builder would render it into SQL
        "cypher_visibility_build",  # declines on a custom predicate; keeps the tenant as JSON
        "cypher_visibility_types_open",  # whether a type list is set
        "cypher_visibility_node",  # the label list and the tenant, on the node's row
        "vis_judge_row",  # the label list and the tenant, on a node's row (an object of the policies alone skips them)
        "cypher_visibility_label",  # declines for a tenant, which reads the properties
        "vis_type_list",  # the type list the object applies to an edge's type
        "cypher_visibility_edge_type",  # the type list, on the edge's type
    },
    "cypher_exec_helpers.c": {
        "scope_has_node_filter", "scope_has_edge_filter", "scope_check_predicates",
        "scope_append_types", "scope_append_node_probe", "cypher_scope_filter",
        "cypher_scope_clause_by_id",
        "cypher_scope_labels_admit_sql",  # the label overlap as a boolean, for a write's RETURNING
        "cypher_scope_lists_admit",  # the audit: the lists admit a step (a row they hide is not audited)
        "cypher_scope_predicates_fail",  # the audit: a predicate hides the step
    },
}
SCOPE_FIELDS = re.compile(
    r"(->|\.)(allowed_labels|allowed_label_count|allowed_edge_types|"
    r"allowed_edge_type_count|acl_node_predicate|acl_edge_predicate|"
    r"scope_tenant|scope_custom_node_predicate)\b")

# file:function -> (class, reason)
FUNCS = {
    "cypher_exec_mutate.c:key_holders": ("exempt", "reads, before a SET writes a null, which of the ids the statement is about to write hold the key, only to count properties_set; the count takes an id only once the scoped write has returned it (the batched paths that write unchecked decline under a scope), and nothing read reaches a row or an answer"),
    # -- the row path --------------------------------------------------------
    "cypher_exec.c:exec_scan_nodes": ("builder", "the node scan; its point-get plan declines"),
    "cypher_exec.c:exec_ann_search": ("declines", "the vector search ranks every stored embedding: under a scope or a named graph it declines to the scan it stands in for, which applies both (ann_scope_set)"),
    "cypher_exec_helpers.c:append_anti_join_sql": ("builder", "the row path's anti-join"),
    "cypher_expr.c:append_bound_node_restated": ("builder", "a bound node's labels and map written again in a pattern, tested by id under cypher_scope_clause"),
    "cypher_exec_traverse.c:build_expand_sql": ("builder", "the expand's SQL; the prepared form is cached per scope, the store form declines"),
    "cypher_exec_traverse.c:expand_backfill_slot_props": ("builder", "properties of rows the scoped read produced"),
    "cypher_exec_traverse.c:exec_var_expand_input": ("builder", "the variable-length BFS, and the DFS with its neighbours by SQL; its store paths decline"),
    "cypher_exec.c:exec_show_databases": ("builder", "SHOW DATABASES: in a restricted session a named graph is listed only when a node of it passes cypher_scope_clause_in_graph; an unrestricted session lists the registry whole"),
    "cypher_exec.c:written_reread": ("builder", "written nodes or relationships read again by id after a procedure's write or a rolled-back batch, under the statement's scope by cypher_scope_clause"),
    "cypher_exec_traverse.c:var_expand_acl_audit": ("builder", "the traversal audit: the region by cypher_scope_clause, the hidden steps by the membership, cypher_scope_lists_admit and cypher_scope_predicates_fail"),
    "cypher_exec_traverse.c:var_expand_audit_steps": ("exempt", "the FROM of the audits' queries; its callers, var_expand_acl_audit and cypher_acl_audit_pattern, scope every alias it opens"),
    "cypher_exec_traverse.c:cypher_acl_audit_pattern": ("builder", "the traversal audit of fixed steps: the starts and each level by cypher_scope_clause, the hidden steps by the membership, cypher_scope_lists_admit and cypher_scope_predicates_fail"),
    "cypher_expr.c:subq_process_pattern_path": ("builder", "the pattern subquery's FROM"),
    "cypher_expr.c:subq_evaluate": ("builder", "the pattern subquery; its store and pair probes decline"),
    "cypher_expr.c:cypher_eval_expr": ("builder", "pattern comprehensions"),
    # -- SQL tiers through the builder ---------------------------------------
    "cypher_exec_agg.c:try_count_scan_pushdown": ("tier", ""),
    "cypher_visibility.c:cypher_visibility_build": ("exempt", "names the tables to open them and read their policies and privileges; runs no SQL"),
    "cypher_visibility.c:vis_edge_verdict": ("exempt", "names the edge tables to open them and compare their policies with the generator's; runs no SQL"),
    "cypher_visibility.c:vis_scope_fn_oid": ("exempt", "looks up a scope function by name in the extension's schema; runs no SQL"),
    "cypher_exec_agg.c:try_count_match_pushdown": ("tier", ""),
    "cypher_exec_agg.c:try_aggregate_pushdown": ("tier", ""),
    "cypher_exec_agg.c:try_dst_grouped_pushdown": ("tier", ""),
    "cypher_exec_agg.c:try_topn_degree_pushdown": ("tier", ""),
    # -- writes --------------------------------------------------------------
    "cypher_exec_mutate.c:mutate_require_visible_endpoints": ("builder", "a relationship's endpoints"),
    "cypher_exec_mutate.c:exec_delete": ("builder", "the entity a DELETE names is visible, checked under its row lock"),
    "cypher_exec_mutate.c:exec_set_property_rows": ("builder", "write target"),
    "cypher_exec_mutate.c:topology_props_write": ("builder", "a topology node's write target: its labels read through cypher_scope_clause, and a node outside the scope is left unwritten"),
    "cypher_exec_mutate.c:detach_refuse_hidden_member": ("exempt", "runs no SQL and returns no row: it names pdb_nodes only to ask the caller's DELETE privilege, then asks the store whether a relationship of the node its caller already removed from the graph is still a member there, and refuses with the documented DETACH refusal"),
    "cypher_exec_mutate.c:topology_node_delete": ("exempt", "returns no row: it counts the relationships of a node the delete removes, by the graph's membership, as the native plain DELETE probes them; its caller checked the node's scope under its row lock and refused a DETACH DELETE over a relationship the scope hides"),
    "cypher_exec_mutate.c:exec_set_labels": ("builder", "write target"),
    "cypher_exec_mutate.c:set_map_count_returning": ("exempt", "a RETURNING column counting the old keys of the row the scoped UPDATE is writing, by its id; read only when that UPDATE returned the row"),
    "cypher_exec_mutate.c:append_labels_held": ("exempt", "a RETURNING column counting which of the named labels the row the scoped UPDATE is writing already had, by its id; read only when that UPDATE returned the row, and only into the label counters"),
    "cypher_exec_mutate.c:exec_remove_property": ("builder", "write target"),
    "cypher_exec_mutate.c:exec_remove_labels": ("builder", "write target"),
    "cypher_exec_mutate.c:apply_remove_property_inline": ("builder", "write target"),
    "cypher_exec_mutate.c:apply_set_labels_inline": ("builder", "write target"),
    "cypher_exec_mutate.c:apply_set_property_inline": ("builder", "write target"),
    "cypher_exec_mutate.c:exec_merge_node": ("builder", "MERGE's match probes"),
    "cypher_exec_mutate.c:merge_match_text": ("builder", "a node MERGE's match: its scope by cypher_scope_clause"),
    "cypher_exec_mutate.c:merge_match_kept": ("via:exec_merge_node", "the match narrowed to the store's pairs, its text by merge_match_text"),
    "cypher_exec_mutate.c:merge_relationship_row": ("builder", "a relationship MERGE's lock and match probes; its endpoints' visibility first"),
    # -- tiers that decline under any scope ----------------------------------
    "cypher_exec.c:try_sort_limit_pushdown": ("declines", ""),
    "cypher_exec_agg.c:append_csr_level_select": ("declines", ""),
    "cypher_exec_agg.c:build_tree_pushdown_sql_csr": ("declines", ""),
    "cypher_exec_agg.c:try_aggregate_tree_pushdown": ("declines", ""),
    "cypher_exec_agg.c:degree_prop_group_serve": ("declines", ""),
    "cypher_exec_agg.c:try_count_degree_two_hop": ("declines", ""),
    "cypher_exec_agg.c:try_count_degree_pushdown": ("declines", ""),
    "cypher_exec_agg.c:w102_qualify": ("declines", ""),
    "cypher_exec_agg.c:try_frontier_cotag": ("declines", ""),
    "cypher_exec_agg.c:try_pair_case_sums": ("declines", ""),
    "cypher_exec_agg.c:try_fof_meet_pushdown": ("declines", ""),
    "cypher_exec_agg.c:try_fof_anti_count": ("declines", ""),
    "cypher_exec_agg.c:try_count_chained_pushdown": ("declines", ""),
    "cypher_exec_agg.c:try_scan_grouped_pushdown": ("declines", ""),
    "cypher_exec_agg.c:try_gai_hub_aggregate_pushdown": ("declines", ""),
    "cypher_exec_traverse.c:append_fused_hop_edge_join": ("declines", ""),
    "cypher_exec_traverse.c:append_anchored_final_hop_join": ("declines", ""),
    "cypher_exec_traverse.c:build_split_closure_sql": ("declines", ""),
    "cypher_exec_traverse.c:build_reverse_collapse_sql": ("declines", ""),
    "cypher_exec_traverse.c:try_multihop_collapse": ("declines", ""),
    "cypher_exec_traverse.c:try_scan_expand_fusion": ("tier", ""),
    "cypher_exec_traverse.c:anchored_expand_build_sql": ("declines", ""),
    "cypher_exec_traverse.c:exec_expand_exists": ("declines", ""),
    "cypher_exec_traverse.c:exec_expand_inner": ("declines", "its prepared plans and store paths; its SQL is build_expand_sql's"),
    "cypher_exec_traverse.c:dfs_fetch_neighbors_spi": ("builder", "the DFS's neighbours by SQL, the walk that serves under a scope"),
    "cypher_exec_traverse.c:try_varexpand_level_bfs": ("declines", ""),
    "cypher_exec_traverse.c:shortest_resolve_targets": ("builder", "a shortest search's targets, resolved in SQL"),
    "cypher_exec_traverse.c:shortest_csr_emit_row": ("builder", "a shortest path's nodes and relationships"),
    "cypher_exec_traverse.c:spi_allsp_append_arm": ("builder", "all shortest paths' level query, which serves under a scope"),
    "cypher_exec_traverse.c:try_native_chain": ("declines", ""),
    "cypher_exec_traverse.c:var_expand_fetch_nodes": ("builder", "the nodes a walk reached; its kept plan declines under a scope"),
    "cypher_exec_traverse.c:varexpand_fetch_node_jsonb": ("builder", "a bound relationship list's endpoints"),
    "cypher_exec_traverse.c:bound_list_edges_admit": ("builder", "a bound relationship list's relationship map and WHERE, over the list's own ids"),
    "cypher_exec_traverse.c:reverse_collapse_probe_terminals": ("declines", ""),
    "cypher_exec_traverse.c:collapse_csr_edge_relation": ("exempt", "renders the store's edge relation into a collapse's SQL; every collapse scopes through the refusing membership form"),
    "cypher_exec_traverse.c:native_fetch_direct_ok": ("exempt", "whether the native chain's property fetch may read the tables directly; no rows"),
    "cypher_exec_mutate.c:merge_match_native_ok": ("exempt", "whether MERGE's match may read and lock its nodes itself: names pdb_nodes to check the caller's privileges and row security, and declines under any scope; no rows (check-merge-native-gate.sh holds its arms)"),
    "cypher_merge_lock.c:pdb_merge_lock_node": ("exempt", "names pdb_nodes only to ask whether the caller may write it before taking the MERGE lock; no SQL, no rows"),
    "cypher_merge_lock.c:pdb_merge_lock_relationship": ("exempt", "names pdb_edges_topology only to ask whether the caller may write it before taking the MERGE lock; no SQL, no rows"),
    "cypher_exec_traverse.c:native_fetch_direct": ("exempt", "properties of ids the native chain or its late-materialized stubs produced; the native chain declines under a scope"),
    "cypher_exec_traverse.c:native_fetch_props": ("exempt", "properties of ids the native chain or its late-materialized stubs produced; the native chain declines under a scope"),
    "cypher_exec_traverse.c:native_keyed_reader_open": ("exempt", "opens the property reader for ids a store tier produced; those tiers decline under a scope"),
    "cypher_exec_helpers.c:pdb_hot_id_probe_resolve_ex": ("exempt", "candidate ids from the store's value pairs: the scan keeps its predicate and the scope in its SQL as the check, the store tiers decline"),
    "cypher_exec_helpers.c:topk_key_servable": ("exempt", "the store top-k's eligibility from the count store's statistics; no rows"),
    # -- reads no row the scope hides ----------------------------------------
    "cypher_exec.c:pdb_scan_probe_prefers_label_filter": ("exempt", "a plan choice: it counts rows of the scan's own WHERE, the builder's scope in it, and returns none"),
    "cypher_exec.c:count_store_readable": ("exempt", "a privilege check on the count-store tables"),
    "cypher_exec.c:exec_create_constraint": ("exempt", "schema DDL over the whole table, a write allowed_operations governs"),
    "cypher_exec_helpers.c:scope_rel_columns": ("exempt", "the builder: the relation's column names"),
    "cypher_exec_helpers.c:scope_check_predicates": ("exempt", "the builder: prepares each predicate against its relation"),
    "cypher_exec_helpers.c:scope_append_node_probe": ("exempt", "the builder: the node probe"),
    "cypher_exec_helpers.c:cypher_scope_clause_by_id": ("exempt", "the builder: the by-id form"),
    "cypher_exec_mutate.c:cypher_node_insert": ("exempt", "inserts a new node"),
    "cypher_exec_mutate.c:create_node_insert_row": ("exempt", "one new node's insert; apply_create_node_to_rs and apply_create_node_batch check its labels first and register it for the flush"),
    "cypher_exec_mutate.c:create_node_batch_statement": ("exempt", "the batch's insert of new nodes; it reads no row, and runs only behind create_node_batch_applies, which declines under any scope; apply_create_node_batch checks the labels and registers each row for the flush"),
    "cypher_exec_mutate.c:cypher_edge_insert_sql": ("exempt", "the relationship insert's SQL; its callers check the endpoints and the type and register the new row for the flush"),
    "cypher_exec_mutate.c:create_edge_batch_statement": ("exempt", "the batch's insert of new relationships; it reads no row, and runs only behind create_edge_batch_applies, which declines under any scope; apply_create_edge_batch registers each row for the flush"),
    "cypher_exec_mutate.c:create_hook_enabled": ("exempt", "reads the hook registry or a graph table's trigger names, not graph rows"),
    "cypher_exec_mutate.c:set_rows_versions": ("exempt", "a SET over many rows written as store versions: names pdb_nodes to resolve it, check the caller's privileges and row security, and take the update's lock; reached only from set_rows_batch, which declines on cypher_exec_scope_active(), and declines itself under a restricted session, a tenant or a user; no rows read (check-node-props-primitive.sh holds its order)"),
    "cypher_exec_mutate.c:merge_batch_operator": ("exempt", "an UNWIND MERGE ... SET run as passes: names pdb_nodes only to ask whether a user trigger runs on it; declines on cypher_exec_scope_active(), a restricted session, a tenant, a user and row security before it reads anything, and writes only through set_rows_versions (check-node-props-primitive.sh rule 7)"),
    "cypher_exec_mutate.c:set_rows_batch": ("builder", "a SET over many rows: its update renders the scope (cypher_scope_clause), and it declines on cypher_exec_scope_active()"),
    "cypher_exec_mutate.c:merge_defer_applies": ("exempt", "names the table whose triggers it reads from the relcache (create_table_runs_user_trigger), not graph rows"),
    "cypher_exec_mutate.c:create_node_batch_direct_relid": ("exempt", "names the table whose shape and triggers it reads from the relcache to choose the batch's direct write, not graph rows; the batch runs only behind create_node_batch_applies, which declines under any scope"),
    "cypher_exec_mutate.c:create_node_batch_applies": ("exempt", "names the table whose triggers it reads from the relcache (create_table_runs_user_trigger), not graph rows"),
    "cypher_exec_mutate.c:create_edge_batch_applies": ("exempt", "names the tables whose triggers it reads from the relcache (create_table_runs_user_trigger), not graph rows"),
    "cypher_exec_mutate.c:merge_path_batch_applies": ("exempt", "names the tables whose triggers it reads from the relcache (create_table_runs_user_trigger), not graph rows; it declines on cypher_exec_scope_active() (check-merge-lock.sh)"),
    "cypher_exec_mutate.c:merge_fold_permitted": ("declines", "names the node table to read its grant, row security and triggers, not graph rows; a MERGE folds its SET only outside a scope (pdb_ctx_default_graph)"),
    "cypher_exec_mutate.c:cypher_scope_check_written": ("exempt", "the flush: names the tables it re-reads through cypher_scope_filter (scope_written_hidden); it answers no row"),
    "cypher_expr.c:pdb_node_jsonb_check": ("exempt", "an SQL-callable fixture check outside Cypher; the caller's row security applies"),
    "cypher_expr.c:pdb_edge_jsonb_check": ("exempt", "an SQL-callable fixture check outside Cypher; the caller's row security applies"),
    "cypher_planner.c:load_edge_type_stats": ("exempt", "planner statistics: estimates, never rows"),
    "cypher_planner.c:load_count_store_stats": ("exempt", "planner statistics: estimates, never rows"),
    "cypher_planner.c:load_cardinality_stats": ("exempt", "planner statistics: estimates, never rows"),
    "cypher_query.c:pdb_cypher_guts": ("exempt", "ANALYZE of the graph tables after a bulk write: statistics, no rows"),
    "cypher_exec.c:exec_call": ("builder", "db.labels, db.relationshipTypes, db.propertyKeys, db.schema.visualization"),
    "cypher_exec.c:exec_analyze_graph": ("builder", "ANALYZE GRAPH's counts"),
    "cypher_exec.c:append_catalog_edge_ends": ("exempt", "joins a relationship's two ends for a catalog procedure; append_catalog_edge_end_scope, called with it, renders their membership and scope"),
    "cypher_func.c:fetch_node_by_id": ("builder", "startNode and endNode"),
    "cypher_func.c:func_shortest_path": ("builder", "the shortestPath function's walk"),
    "cypher_func.c:func_apoc_scoped": ("builder", "apoc.node.degree and its kin, answered inline"),
}

# SPI_keepplan sites: file:function -> (class, reason)
KEPT = {
    "cypher_exec.c:exec_scan_nodes": ("declines", "the point-get plan"),
    "cypher_exec.c:scan_anchor_execute": ("keyed", "keyed by its full SQL text, which carries the scope the builder rendered"),
    "cypher_exec.c:exec_call": ("exempt", "the user procedure lookup, no graph rows"),
    "cypher_exec.c:user_proc_require_yield": ("exempt", "the user procedure's declared outputs, no graph rows"),
    "cypher_exec_helpers.c:topk_key_servable": ("exempt", "the count store's statistics, no rows"),
    "cypher_exec_traverse.c:exec_expand_inner": ("declines", "the single-source prepared plans"),
    "cypher_exec_traverse.c:var_expand_fetch_nodes": ("declines", ""),
    "cypher_exec_traverse.c:multihop_plan_cache_get": ("keyed", "keyed by its full SQL text, compared on a hit, which only try_multihop_collapse, a declining tier, writes"),
    "cypher_exec_traverse.c:expand_plan_cache_lookup_or_build": ("keyed", "the entry compares the session scope's text on a hit (expand_shape_names_key)"),
    "cypher_exec_traverse.c:csr_topo_plan": ("keyed", "keyed by its SQL text, which only a declining tier writes"),
    "cypher_expr.c:subq_evaluate": ("declines", "the pair probe's plan"),
    "cypher_exec_mutate.c:create_edge_batch_statement": ("exempt", "an insert of new relationships: it reads no row the scope hides, and the batch runs only outside every scope (create_edge_batch_applies)"),
    "cypher_exec_mutate.c:create_node_batch_statement": ("exempt", "an insert of new nodes: it reads no row the scope hides, and the batch runs only outside every scope (create_node_batch_applies)"),
    "cypher_exec_mutate.c:kept_text_plan": ("keyed", "keyed by its full SQL text, which carries the scope the builder rendered; its callers run it only outside a scope (merge_match_kept by pdb_ctx_store_narrows, which is false under a scope, the batched SET by cypher_exec_scope_active)"),
    "cypher_exec_mutate.c:cypher_node_insert": ("exempt", "one new node's insert, the same text under every scope: it reads only whether its new id is taken; its callers check the labels first and register the node for the flush"),
    "cypher_exec_mutate.c:cypher_edge_insert": ("exempt", "one new relationship's insert, the same text under every scope: it reads no graph row; its callers check the endpoints and the type and register the new row for the flush"),
    "cypher_exec_mutate.c:mutate_edge_type_id": ("exempt", "the relationship type's id from pdb_edge_type_id, the same text under every scope; it reads no graph row"),
}

# Rule 5: ids are never renumbered.
RENUMBER = re.compile(r"(?i)swizzle|\bvirtual_(id|start|end)\b|"
                      r"\bcypher_scope_to_(physical|virtual)\b|\bcypher_scope_swizzled\b")
RENUMBER_ROOTS = sorted(glob.glob("src/**/*.[ch]", recursive=True) +
                        glob.glob("sql/**/*.sql", recursive=True))
BUILDERS = "src/query/cypher/cypher_expr.c"
SYS_PAIR = re.compile(r"direct_pair_numeric\(\s*&sys\[\d+\]\s*,\s*PDB_KEY_SYS_(ID|START|END)\s*,"
                      r"\s*\d+\s*,\s*([^;]*?)\)\s*;")
SYS_KEY = re.compile(r"kv\.val\.string\.val\s*=\s*PDB_KEY_SYS_(ID|START|END)\s*;")
TO_NUMERIC = re.compile(r"int64_to_numeric\(([^;]*?)\)\s*;")


def strip(src):
    """Blank comments and the contents of string and char literals, keeping
    offsets; return (code, literals) where literals is a list of
    (offset, text)."""
    out = list(src)
    lits = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            for k in range(i, j):
                if out[k] != "\n":
                    out[k] = " "
            i = j
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            for k in range(i, j):
                out[k] = " "
            i = j
        elif c == '"' or c == "'":
            j = i + 1
            while j < n and src[j] != c:
                j += 2 if src[j] == "\\" else 1
            if c == '"':
                lits.append((i, src[i + 1:j]))
            for k in range(i + 1, j):
                if out[k] != "\n":
                    out[k] = " "
            i = j + 1
        else:
            i += 1
    return "".join(out), lits


def functions(path):
    """(name, start line, code, literal text) of each function definition."""
    src = open(path).read()
    code, lits = strip(src)
    for m in re.finditer(r"^([a-z_][a-z0-9_]*)\s*\(", code, re.M):
        brace = code.find("{", m.end())
        semi = code.find(";", m.end())
        if brace < 0 or (0 <= semi < brace):
            continue                    # a prototype or a macro use
        i, depth = brace + 1, 1
        while i < len(code) and depth:
            depth += {"{": 1, "}": -1}.get(code[i], 0)
            i += 1
        text = " ".join(t for off, t in lits if brace <= off < i)
        yield m.group(1), src.count("\n", 0, m.start()) + 1, code[m.start():i], text


bad = []
found = {}
kept = {}
names_relation = set()
files_text = {p.split("/")[-1]: open(p).read() for p in ROOTS}
calls = {}          # function name -> set of callers
literals = {}       # file:function -> the text of its string literals
bodies = {}
for path in ROOTS:
    base = path.split("/")[-1]
    for name, line, code, text in functions(path):
        key = f"{base}:{name}"
        bodies[name] = code
        literals[key] = text
        for c in re.findall(r"\b([a-z_][a-z0-9_]*)\s*\(", code[code.find("{"):]):
            calls.setdefault(c, set()).add(name)
        # rule 1
        if re.search(r"\b(pdb_scope_clause|pdb_scope_join|pdb_scope_clause_param)\s*\(", code[code.find("{"):]) \
                and name not in BUILDER_IMPL.get(base, set()):
            bad.append(f"{path}:{line}: {name} calls the membership renderer directly; use the scope builder")
        # rule 2
        if SCOPE_FIELDS.search(code) and name not in FIELD_READERS.get(base, set()):
            bad.append(f"{path}:{line}: {name} reads a scope field; ask cypher_exec_scope_active()")
        # rule 3 and 4 candidates
        if RELATIONS.search(text):
            found[key] = (path, line, code)
        if "SPI_keepplan" in code:
            kept[key] = (path, line, code)
        if RELATIONS.search(text):
            names_relation.add(name)

for gate in DECLINE_GATES:
    if gate not in bodies or "cypher_exec_scope_active" not in bodies[gate]:
        bad.append(f"{gate}: listed as a decline gate but does not call cypher_exec_scope_active()")


def declines(name, seen=()):
    if name in seen:
        return False
    body = bodies.get(name)
    if body is None:
        return False
    return bool(DECLINE_PRIMS.search(body))


# A tier that serves under a scope reads its relationships from pdb_edges:
# the store's expansion (pdb_csr_expand) yields rows without the columns the
# scope's edge predicate reads, so the tier composes it only while no scope
# is set.
CSR_EXPAND = re.compile(r"\bpdb_csr_expand\s*\(")
CSR_SCOPE_GATE = re.compile(r"!\s*cypher_exec_scope_active\s*\(\s*ctx\s*\)\s*&&\s*fused_csr_edges_overlayable\s*\(\s*\)")


def check_class(key, cls, path, line, code, what):
    name = key.split(":", 1)[1]
    if cls == "tier" and CSR_EXPAND.search(literals.get(key, "")) and not CSR_SCOPE_GATE.search(code):
        bad.append(f"{path}:{line}: {name} serves under a scope and composes pdb_csr_expand "
                   "without !cypher_exec_scope_active(ctx) && fused_csr_edges_overlayable() before it")
    if cls in ("builder", "tier") and SCOPE_ONLY_FORM.search(code) and key not in SCOPE_ONLY:
        bad.append(f"{path}:{line}: {name} renders the scope but not the graph membership "
                   "(cypher_scope_filter): that read reaches rows outside the statement's graph; "
                   "call cypher_scope_clause, or list it in SCOPE_ONLY with the reason")
    if cls == "builder":
        if not BUILDER_FORMS.search(code):
            bad.append(f"{path}:{line}: {name} is listed as {what} builder but calls no builder form")
    elif cls == "tier":
        if not BUILDER_FORMS.search(code) or not ROW_PATH_ONLY.search(code):
            bad.append(f"{path}:{line}: {name} is listed as {what} tier but does not both render "
                       "the scope and decline on cypher_exec_scope_row_path_only()")
    elif cls == "declines":
        if not DECLINE_PRIMS.search(code):
            bad.append(f"{path}:{line}: {name} is listed as {what} declining but calls no decline primitive")
    elif cls == "checked":
        if not WRITTEN_FORMS.search(code):
            bad.append(f"{path}:{line}: {name} is listed as {what} checked write but registers "
                       "nothing for the flush")
    elif cls == "keyed" or cls == "exempt":
        pass
    elif cls.startswith("via:"):
        allowed = set(cls[4:].split(","))
        for caller in sorted(calls.get(name, set()) - {name}):
            if caller not in allowed:
                bad.append(f"{path}:{line}: {name} is listed as reached only via {sorted(allowed)}, "
                           f"but {caller} calls it")
        for caller in allowed:
            if caller not in bodies:
                bad.append(f"{name}: listed caller {caller} is not defined")
            elif not declines(caller) and not FUNCS.get(next((k for k in FUNCS if k.endswith(':' + caller)), ''), ('',))[0].startswith("via:"):
                bad.append(f"{name}: listed caller {caller} does not decline")
    else:
        bad.append(f"{key}: unknown class {cls}")


for key, (path, line, code) in sorted(found.items()):
    if key not in FUNCS:
        bad.append(f"{path}:{line}: {key.split(':', 1)[1]} names a graph relation in its SQL "
                   "and is not classified in scripts/check-scope-tiers.sh")
        continue
    cls, why = FUNCS[key]
    if cls in ("exempt", "checked") and not why:
        bad.append(f"{key}: {cls} without a reason")
    check_class(key, cls, path, line, code, "a")
for key in sorted(FUNCS):
    if key not in found:
        bad.append(f"{key}: classified but names no graph relation (stale entry)")
for key in sorted(SCOPE_ONLY):
    if key not in found:
        bad.append(f"{key}: listed in SCOPE_ONLY but names no graph relation (stale entry)")
    elif not SCOPE_ONLY_FORM.search(found[key][2]):
        bad.append(f"{key}: listed in SCOPE_ONLY but no longer renders the scope alone (stale entry)")
for key, (path, line, code) in sorted(kept.items()):
    if key not in KEPT:
        bad.append(f"{path}:{line}: {key.split(':', 1)[1]} keeps a plan and is not classified in KEPT")
        continue
    check_class(key, KEPT[key][0], path, line, code, "a kept-plan")
for key in sorted(KEPT):
    if key not in kept:
        bad.append(f"{key}: listed in KEPT but keeps no plan (stale entry)")

# rule 5
for path in RENUMBER_ROOTS:
    for n, text in enumerate(open(path, errors="replace").read().splitlines(), 1):
        if RENUMBER.search(text):
            bad.append(f"{path}:{n}: renumbers a node id (an offset, a translation or a "
                       "virtual id); a value's system ids are the tables' ids")
btext, _ = strip(open(BUILDERS).read())
pairs = list(SYS_PAIR.finditer(btext))
if len(pairs) < 4:
    bad.append(f"{BUILDERS}: the direct builders' system-id pairs were not found "
               f"({len(pairs)}); the rule cannot see them")
for m in pairs:
    if not re.fullmatch(r"\s*[a-z_][a-z0-9_]*\s*", m.group(2)):
        bad.append(f"{BUILDERS}:{btext.count(chr(10), 0, m.start()) + 1}: the _{m.group(1).lower()} "
                   f"pair is built from an expression ({m.group(2).strip()}), not the id")
keys = list(SYS_KEY.finditer(btext))
if len(keys) < 4:
    bad.append(f"{BUILDERS}: the general builders' system-id keys were not found "
               f"({len(keys)}); the rule cannot see them")
for k in keys:
    v = TO_NUMERIC.search(btext, k.end())
    if v is None or not re.fullmatch(r"\s*[a-z_][a-z0-9_]*\s*", v.group(1)):
        bad.append(f"{BUILDERS}:{btext.count(chr(10), 0, k.start()) + 1}: the _{k.group(1).lower()} "
                   "value is built from an expression, not the id")

if bad:
    print("check-scope-tiers: a Cypher read or write may answer outside the statement's scope:")
    print("\n".join("  " + b for b in bad))
    print("Render the scope through the builder (cypher_scope_clause and its siblings),")
    print("decline on cypher_exec_scope_active(), or classify the function with its reason")
    print("in scripts/check-scope-tiers.sh.")
    sys.exit(1)
print(f"check-scope-tiers: {len(found)} functions name a graph relation, {len(kept)} keep a "
      f"plan; each applies the scope, declines, or is classified; {len(pairs) + len(keys)} "
      f"system ids are built from the id, and nothing renumbers one")
PY
