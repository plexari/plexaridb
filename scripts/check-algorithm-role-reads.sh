#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-algorithm-role-reads.sh -- every algorithm and store read answers
# only what the calling role may read.
#
# THE CLASS
#
# A read that answers from something other than the caller's own read of
# the tables, under its own privileges, policies and snapshot:
#   - a backend cache of graph data kept across calls: an adjacency cached
#     for one role serves its edges to another after a SET ROLE, and an
#     edge set older than the next statement's snapshot;
#   - the graph store, whose readers check neither a privilege nor a
#     policy: a gate that asks only whether row security applies answers a
#     role with no SELECT at all from the store;
#   - a view that runs with its owner's rights over the graph tables.
#
# THE RULE
#
# 1. No cross-call graph cache: the names of caches the engine no longer
#    keeps stay out of the tree (FORBIDDEN).
# 2. Every backend-static holder -- a static pointer, HTAB, memory context,
#    struct or array, at file or function scope, under src/engine,
#    src/query, src/runtime and src/services -- is listed in
#    HOLDERS with its class and why it cannot serve one caller's graph
#    data to another, or a stale one.  A new holder is classified before it
#    lands; a listed one that is gone is removed from the list.
# 3. The store's gate: pdb_row_security_restricts (plexaridb.c) asks
#    pg_class_aclcheck(..., ACL_SELECT) of every table in
#    pdb_store_source_rels, keys its cached verdict on the local
#    transaction too, and both store gates (graphview_default,
#    gs_refuse_under_row_security) ask it.  Every table the store's SQL
#    reads (graph_store.c) is a source table or listed in STORE_AUX.
# 4. Every SQL-callable C function under src/engine and src/query that
#    reaches a graph_store_*, pdb_tam_* or graphview_* accessor -- directly
#    or through a function of its own file -- passes a gate on the way, or
#    is listed in UNGATED_READERS: a trigger (checked: RETURNS TRIGGER), a
#    planner support function (checked: RETURNS internal), a function
#    withheld from PUBLIC (checked: REVOKE ... FROM PUBLIC), or one with
#    its reason.  An accessor that reads nothing of the graph is listed in
#    NOT_STORE_READS; it and every function or macro of its file it reaches
#    (bare names too: a function pointer is a call) call no store accessor,
#    no SPI, open or read no relation, catalog or file, and call nothing
#    outside the file but what OUTSIDE_OK lists.
# 5. Every view the tree creates (sql/, enterprise/sql/, scripts/;
#    materialized and temporary ones included) is security_invoker = true,
#    or listed in OWNER_ONLY_VIEWS with why.
# 6. The behavioural sweep (test/sql/plexaridb_role_reads_sweep.sql) calls
#    every inventory function of the graph-data class, which this derives
#    (an entry in the engine's graph code, or a SQL body that reads a graph
#    table or Cypher), as a role that may read less: its list is held to
#    the derived one (--regenerate rewrites it).
#
# The behaviour is pinned by test/sql/plexaridb_algorithm_roles.sql, the
# sweep and the algorithm_adjacency_fresh isolation spec; this holds the
# code to them.
# Pass a repository root to check another tree (the teeth do).
set -u
regen=0
if [ "${1:-}" = "--regenerate" ]; then regen=1; shift; fi
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" "$regen" <<'PY'
import glob, os, re, subprocess, sys

root = sys.argv[1]
regen = sys.argv[2] == "1"
bad = []


def tracked(*paths):
    out = subprocess.run(["git", "-C", root, "ls-files", *paths],
                         capture_output=True, text=True).stdout.split()
    return [p for p in out if os.path.exists(os.path.join(root, p))]


def read(p):
    return open(os.path.join(root, p), encoding="utf-8", errors="replace").read()


def strip_c(t):
    t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), t, flags=re.S)
    t = re.sub(r"//[^\n]*", "", t)
    return re.sub(r'"(?:\\.|[^"\\\n])*"', '""', t)


def functions(t):
    funcs = {}
    for m in re.finditer(r"^(?=[A-Za-z_])(?:static\s+)?(?:inline\s+)?[\w\s\*]+?\b(\w+)\s*\([^;{]*\)\s*\{", t, re.M):
        if m.group(1) in ("if", "for", "while", "switch", "return", "sizeof"):
            continue
        i, d = m.end() - 1, 0
        for j in range(i, len(t)):
            if t[j] == "{":
                d += 1
            elif t[j] == "}":
                d -= 1
                if d == 0:
                    funcs.setdefault(m.group(1), t[i:j + 1])
                    break
    return funcs


SRC = [p for p in tracked("src/engine", "src/query", "src/runtime", "src/services")
       if p.endswith(".c")]

# ---- 1. the removed caches ----------------------------------------------
FORBIDDEN = ["global_graph_cache", "PersistentGraphCache", "is_cache_valid_for_pagerank",
             "adjacency_table", "adjacency_list_invalidate_node", "g_native_graph",
             "load_native_graph", "graph_analytics_cache_invalidate"]
for p in SRC + [h for h in tracked("src/include") if h.endswith(".h")]:
    t = strip_c(read(p))
    for name in FORBIDDEN:
        if re.search(r"\b%s\b" % name, t):
            bad.append(f"{p}: {name} is back: no algorithm keeps graph data across calls")

# ---- 2. the backend-static holders --------------------------------------
SCRATCH = "scratch: reset at the end of its call, statement or transaction"
STORE = "store: the mapped store or a view of it, keyed on the store's identity or re-checked against it (check-store-cache-stamps.sh)"
PLAN = "plan: plans, plan shapes or cost figures, which choose a path, not an answer"
CONFIG = "config: settings, hooks, connections or the backend's own counters; no graph data"
CONST = "constant: filled once from code, never from the graph"
HOLDERS = {
    "src/engine/storage/plexaridb.c:scope_flip_frame": "scratch: relationship ids the scope trigger registered in the running statement, settled by the frame that opened it and restored when it returns or fails; no graph row",
    "src/engine/storage/plexaridb.c:graph_ids_checked": "config: graph ids this subtransaction found in pdb_graphs under a key-share lock it still holds; ids only, no graph row, and dropped at every new transaction or subtransaction",
    "src/query/cypher/cypher_exec_helpers.c:checked_key": "config: the session scope's text (cypher_exec_scope_key) whose access-control predicates were last validated, compared whole; no graph row",
    "src/engine/storage/edge_type_lock.c:edge_type_new_name": "scratch: the caller's own name for a new relationship type, set by _pdb_edge_type_latest for the _pdb_edge_type_reserve right after it; no graph row",
    "src/engine/csr/csr_janitor.c:janitor_children": "config: the janitor launcher's workers",
    "src/engine/wal/pdb_wal_apply_worker.c:keyless_warned": "config: the WAL apply worker's own list of table names it has warned about; no row, and no caller reads it",
    "src/engine/storage/edge_view_buffer.c:eb_levels": SCRATCH,
    "src/engine/tam/graph_tam.c:replaced_cxt": SCRATCH,
    "src/engine/storage/edge_view_buffer.c:eb_desc": CONST,
    "src/engine/tam/tam_external.c:ext_cxt": "config: the topology mappings, which name tables and hold no row; a source read runs as its caller",
    "src/engine/tam/tam_external.c:ext_maps": "config: the topology mappings, which name tables and hold no row; a source read runs as its caller",
    "src/engine/tam/tam_external.c:ext_joins": "config: a topology graph's join tables, by name and relationship type, with the row-security verdict for one (user, outer user, statement, command, transaction); no row",
    "src/engine/csr/graph_backup_hold.c:gs_backup_hold": "config: the shared count of sessions taking a base backup; no graph data",
    "src/engine/csr/graph_journal.c:gs_journal_shared": "config: the shared count of gaps left in the journals' segment numbers; no graph data",
    "src/engine/csr/graph_journal.c:gs_blob_cache": STORE,
    "src/engine/csr/graph_journal.c:gs_blob_cache_cxt": STORE,
    "src/engine/csr/graph_journal.c:gs_redo": "store: the startup process's redo state",
    "src/engine/csr/graph_journal.c:gs_redo_covers": "store: the startup process's copy of each journal's durable point",
    "src/engine/csr/graph_journal.c:gs_redo_ids": "store: the startup process's store identity per database, from the identity records it replayed",
    "src/engine/csr/graph_store.c:gs_identity": "config: this database's store identity, a random value naming the store's files; no graph data, and it only narrows which files are read",
    "src/engine/csr/graph_store.c:gs": STORE,
    "src/engine/csr/graph_store.c:gs_assemble_cxt": SCRATCH,
    "src/engine/csr/graph_store.c:gs_live": "config: the snapshots of this backend's running queries, which a build's fold asks; transaction ids only, no graph row, and emptied at every transaction's end",
    "src/engine/csr/graph_store.c:gs_group_areas": "store: the shared request areas of committing backends; a commit's own staged entries, read by the commit that publishes them",
    "src/engine/csr/graph_store.c:gs_group_members": "scratch: a commit's publish for the commits queued behind it; filled and read under the slot's lock, nothing kept past it",
    "src/engine/csr/graph_store.c:gs_group_dec": "scratch: a commit's publish for the commits queued behind it; filled and read under the slot's lock, nothing kept past it",
    "src/engine/csr/graph_store.c:gs_group_acc": "scratch: a commit's publish for the commits queued behind it; filled and read under the slot's lock, nothing kept past it",
    "src/engine/csr/graph_store.c:gs_group_ents": "scratch: a commit's publish for the commits queued behind it; filled and read under the slot's lock, nothing kept past it",
    "src/engine/csr/graph_store.c:gs_split_cxt": SCRATCH,
    "src/engine/csr/graph_store.c:gs_dict_cache": STORE,
    "src/engine/csr/graph_store.c:gs_build_phases": "config: the last build's phase timings",
    "src/engine/csr/graph_store.c:edge_type_hash": STORE,
    "src/engine/csr/graph_store.c:shared_pool": "store: the shared delta slots; every read applies the reader's snapshot",
    "src/engine/csr/graph_store.c:shared_delta": "store: the shared delta slots; every read applies the reader's snapshot",
    "src/engine/csr/graph_store.c:gs_staged": SCRATCH,
    "src/engine/csr/graph_store.c:gs_staged_by_owner": SCRATCH,
    "src/engine/csr/graph_store.c:gs_staged_by_edge": SCRATCH,
    "src/engine/csr/graph_store.c:gs_staged_parity": SCRATCH,
    "src/engine/csr/graph_store.c:gs_staged_next_owner": SCRATCH,
    "src/engine/csr/graph_store.c:gs_staged_next_edge": SCRATCH,
    "src/engine/csr/graph_store.c:gs_staged_dir": SCRATCH,
    "src/engine/csr/graph_store.c:gs_version_slot": "scratch: the slot this transaction's store-version pin is registered in, checked against the slot's generation and released at transaction end; holds no graph data",
    "src/engine/csr/graph_store.c:gs_ship_seg": "scratch: this transaction's own staged writes, shipped to its own parallel workers; keyed on the staging's xid, count and generation, released at transaction end",
    "src/engine/csr/graph_store.c:gs_staged_prev": SCRATCH,
    "src/engine/csr/graph_store.c:gs_staged_props_last": SCRATCH,
    "src/engine/csr/graph_store.c:gs_staged_node_props_last": SCRATCH,
    "src/engine/csr/graph_store.c:gs_staged_node_last": SCRATCH,
    "src/engine/csr/graph_store.c:gs_staged_npos": SCRATCH,
    "src/engine/csr/graph_store.c:gs_stn_ids": "scratch: the ids of this transaction's own staged nodes, reset with the staging",
    "src/engine/csr/graph_store.c:gs_snv": "scratch: value maps over this transaction's own staged node versions, keyed on the staging's xid and generation and dropped with it",
    "src/engine/csr/graph_store.c:gs_staged_marks": SCRATCH,
    "src/engine/csr/graph_store.c:gs_claim": "scratch: the delta positions a transaction's first edge insert read from, cleared at its end; positions, no graph data",
    "src/engine/csr/graph_store.c:gs_node_claims": "scratch: the node ids this transaction inserted, in its own memory, dropped at its end; its own writes, never another caller's",
    "src/engine/csr/graph_store.c:gs_payload_claims": "scratch: the relationship ids this transaction gave a payload, in its own memory, dropped at its end; its own writes, never another caller's",
    "src/engine/csr/graph_store.c:gs_whole_memo_bytes": "store: the last base node's assembled container, stamped with the mapping it came from; it answers only gs_base_node_whole, which has no caller check of its own (its callers gate the read), with the bytes that same mapped base gives every caller, so it serves no row the base would not",
    "src/engine/csr/graph_store.c:gs_key_claim": "scratch: the journal position a transaction's first uniqueness key claim read from, cleared at its end; a position, no graph data",
    "src/engine/csr/graph_store.c:gs_scope_cache": "keyed: the read scope, keyed on the user and the command id, dropped at transaction end",
    "src/engine/csr/graph_store.c:gs_scope_cxt": "keyed: the read scope's memory",
    "src/engine/csr/graph_store.c:gs_view_cache": "store: keyed on the slot generation, the build and the snapshot",
    "src/engine/csr/graph_store.c:gs_view_replaced": "store: indexes no longer served, read only by the views that already held them, freed by transaction end",
    "src/engine/csr/graph_store.c:gs_pub_jhdr": "config: the header size of the journal segment a commit's publish keeps open; no graph data",
    "src/engine/csr/graph_store.c:gs_et": STORE,
    "src/engine/csr/graph_store.c:gs_sg": "keyed: the snapshot graph, keyed on the user, the snapshot, the staging, the base and the read scope, never built under row security, dropped at transaction end",
    "src/engine/csr/graph_store.c:gs_sg_cxt": "keyed: the snapshot graphs' context, a child of the transaction's",
    "src/engine/csr/graph_store.c:gs_capture_cxt": SCRATCH,
    "src/engine/csr/graph_store.c:gs_nt": STORE,
    "src/engine/csr/graph_store.c:gs_nt_lent": "scratch: gs_nt's own array while one call borrows it, given back before that call returns and cleared at transaction end; the set it names is gs_nt's",
    "src/engine/csr/graph_store.c:gs_nti": STORE,
    "src/engine/csr/graph_store.c:last_meta": STORE,
    "src/engine/csr/graph_store.c:gs_nv": STORE,
    "src/engine/csr/graph_store.c:base": STORE,
    "src/engine/csr/graph_store.c:known_meta": STORE,
    "src/engine/csr/projection_store.c:projection_registry": "shared: named projections, each its creator's: every accessor resolves a name to one the caller may use (check-projection-owner.sh)",
    "src/engine/csr/projection_store.c:plexaridb_projection_dir": CONFIG,
    "src/engine/csr/projection_store.c:projection_claim_refusal": "scratch: why the last slot claim failed, read at once by its caller",
    "src/engine/csr/projection_store.c:projection_cache": "shared: this backend's mappings of the named projections, keyed by the role it resolved for and re-checked on use",
    "src/engine/csr/projection_store.c:projection_drops": "config: the databases and roles this transaction drops, released at its COMMIT; never read for data",
    "src/engine/csr/projection_store.c:projection_dead_prev": "config: the janitor launcher's (database, role) pairs found missing at its last pass; never read for data",
    "src/engine/csr/projection_store.c:projection_retired": "scratch: addresses of replaced mappings, unmapped at the transaction's end; never read for data",
    "src/engine/storage/mapped_graph_owner.c:owner_switch": "config: the mapped graph owner switch in force (graph id, owner and caller role ids), set and restored around one action in one backend; no row",
    "src/engine/storage/mapped_graph_register.c:sync_nodes_plan_cache": PLAN,
    "src/engine/storage/mapped_graph_register.c:tombstone_plan_cache": PLAN,
    "src/engine/storage/mapped_graph_register.c:sync_edges_plan_cache": PLAN,
    "src/engine/storage/graph_analytics.c:performance_profiles": CONST,
    "src/engine/storage/graph_constraints.c:gc_cxt": "catalog: declared constraints, invalidated through the relcache",
    "src/engine/storage/graph_constraints.c:gc_list": "catalog: declared constraints, invalidated through the relcache",
    "src/engine/storage/graph_constraints.c:gc_claims": "scratch: the uniqueness keys this transaction claimed (digests and its own node ids), in its own memory, dropped at its end; its own writes, never another caller's",
    "src/engine/storage/graph_constraints.c:gc_permits": SCRATCH + " (whether a constraint's keys serve one snapshot, cleared at every transaction end and subtransaction abort; the snapshot's bounds, no graph data, and no answer a role could not have: row security is decided per call before it)",
    "src/engine/storage/graphview.c:default_view": "store: the default view over the mapped store, handed out only past the gate (graphview_default)",
    "src/engine/storage/label_counts.c:lc_log": SCRATCH,
    "src/engine/storage/label_counts.c:put_by": "scratch: the id of the transaction whose writer row this backend put, compared only with its own current id; ids never repeat, and it holds no graph data",
    "src/engine/storage/label_counts.c:lc_marks": SCRATCH,
    "src/engine/storage/label_counts.c:lc_reg_cxt": "catalog: which property keys are registered per node type, invalidated through the relcache; registry rows, no graph data, and it decides only whether the epoch moves",
    "src/engine/storage/label_counts.c:lc_reg": "catalog: which property keys are registered per node type, invalidated through the relcache; registry rows, no graph data, and it decides only whether the epoch moves",
    "src/engine/storage/membership_guard.c:deleted_set": SCRATCH,
    "src/engine/storage/membership_guard.c:deleted_owners": SCRATCH,
    "src/engine/storage/plexaridb.c:departure_registry": "scratch: the ids of rows this transaction's own Cypher delete is departing, read only to decide whether to write the departure marker; dropped when the transaction ends, and never returned to a caller",
    "src/engine/tam/graph_tam.c:memo_labels": "scratch: the label names parsed from the last label array a node insert was given, kept with that array's bytes and served only for an array of the same bytes: the caller's own row, never a read",
    "src/engine/tam/graph_tam.c:pdb_node_reg": SCRATCH,
    "src/engine/tam/graph_tam.c:pdb_node_reg_ids": SCRATCH,
    "src/engine/tam/graph_tam.c:pdb_node_traversed": SCRATCH,
    "src/engine/tam/graph_tam.c:pdb_tam_rowcxt": SCRATCH,
    "src/engine/tam/graph_tam.c:empty": CONST,
    "src/engine/tam/graph_tam.c:pdb_tam_parallel_leader_base": "store: the base a parallel leader names for its workers",
    "src/engine/tam/tam_columns.c:col_frames": SCRATCH,
    "src/query/cypher/cypher_exec_agg.c:deg_ord_agg": SCRATCH,
    "src/query/cypher/cypher_exec_agg.c:agg_touched_idx": "store: reloaded from the view at every use",
    "src/query/cypher/cypher_exec_agg.c:agg_etouched_idx": "store: reloaded from the view at every use",
    "src/query/cypher/cypher_exec_agg.c:w103_sort_agg": SCRATCH,
    "src/query/cypher/cypher_exec_agg.c:tally_ntypes": STORE,
    "src/query/cypher/cypher_exec_agg.c:tally_counts": STORE,
    "src/query/cypher/cypher_exec.c:cypher_running_ctx": SCRATCH,
    "src/query/cypher/cypher_exec.c:cypher_running_plan": SCRATCH,
    "src/query/cypher/cypher_exec.c:scan_anchor_plans": PLAN,
    "src/query/cypher/cypher_exec_mutate.c:kept_text_plans": PLAN,
    "src/query/cypher/cypher_exec_helpers.c:scope_cols": "catalog: the scope relations' column numbers, dropped with their relcache entry",
    "src/query/cypher/cypher_exec_helpers.c:pushed_where_row": SCRATCH,
    "src/query/cypher/cypher_exec_helpers.c:pushed_where_ctx": SCRATCH,
    "src/query/cypher/cypher_exec_traverse.c:spi_plan_expand_typed_cache": PLAN,
    "src/query/cypher/cypher_exec_traverse.c:multihop_plan_cache": PLAN,
    "src/query/cypher/cypher_exec_traverse.c:native_bound_rs": SCRATCH,
    "src/query/cypher/cypher_exec_traverse.c:native_bound_ctx": SCRATCH,
    "src/query/cypher/cypher_exec_traverse.c:expand_bound_top": SCRATCH,
    "src/query/cypher/cypher_exec_traverse.c:lw_touched_idx": "store: reloaded from the view at every use",
    "src/query/cypher/cypher_exec_traverse.c:lw_filter": "scratch: the level search's visibility filter, a pointer to its caller's frame, set around one collection and cleared in its PG_FINALLY",
    "src/engine/csr/graph_store.c:gs_masks_none_value": "config: the constant standing for an unrestricted caller's masks; it holds no node or verdict, and a kernel handed it for a restricted caller refuses",
    "src/query/cypher/cypher_visibility.c:vis_plans": "catalog: planned statements of row-policy sub-selects, keyed on the sub-select, the user and row_security, dropped by any relcache, function, type or schema invalidation, and by a role or membership change that alters the digest of the user or of a view owner the plan reads as (vis_gen), and checked again after their relations are locked; a plan holds no row, and every statement runs it again as its own user under its own snapshot",
    "src/query/cypher/cypher_visibility.c:vis_edges": "catalog: which of the generator's policies the edge tables carry, keyed on the user and dropped by any relcache, function, type or schema invalidation and by a role or membership change that alters the user's digest (vis_gen); no graph data",
    "src/query/cypher/cypher_visibility.c:vis_role_users": "catalog: the roles the two caches above were made for, each with a digest of its attributes and memberships, so a role change elsewhere drops them only when one of these differs; role ids and hashes, no graph data",
    "src/query/cypher/cypher_exec_traverse.c:lw_etouched_idx": "store: reloaded from the view at every use",
    "src/query/cypher/cypher_exec_traverse.c:expand_plan_cache": PLAN,
    "src/query/cypher/cypher_exec_traverse.c:csr_topo_plans": PLAN,
    "src/query/cypher/cypher_exec_traverse.c:anchored_decline_memo": PLAN,
    "src/query/cypher/cypher_exec_traverse.c:var_expand_fetch_plans": PLAN,
    "src/query/cypher/cypher_expr.c:min_n": CONST,
    "src/query/cypher/cypher_expr.c:num_memo": "constant: a numeric's bytes and the double they read as; no graph data",
    "src/query/cypher/cypher_expr.c:pattern_comp_memo": "scratch: one statement's lists, keyed on the command id, dropped before and after every statement",
    "src/query/cypher/cypher_expr.c:pattern_comp_memo_cx": "scratch: the pattern comprehension memo's memory",
    "src/query/cypher/cypher_expr.c:in_list_memo": "scratch: one statement's IN list, dropped before and after every statement",
    "src/query/cypher/cypher_expr.c:cached_keys": PLAN,
    "src/query/cypher/cypher_func.c:window_ctx": SCRATCH,
    "src/query/cypher/cypher_func.c:current_func_ctx": SCRATCH,
    "src/query/cypher/cypher_func.c:epoch_memo_val": "constant: a temporal value's rendering; no graph data",
    "src/query/cypher/cypher_func.c:epoch_memo_tz": "constant: a temporal value's rendering; no graph data",
    "src/query/cypher/cypher_merge_lock.c:merge_creators": "shared: MERGE's lock stripes, keys only",
    "src/query/cypher/cypher_merge_lock.c:merge_pending": SCRATCH,
    "src/query/cypher/cypher_merge_lock.c:merge_restart_watch": SCRATCH,
    "src/query/cypher/cypher_planner.c:g_plan_vars": SCRATCH,
    "src/query/cypher/cypher_planner.c:g_edge_type_stats": PLAN,
    "src/query/cypher/cypher_planner.c:g_import_context": SCRATCH,
    "src/query/cypher/cypher_planner.c:plan_push_floor": "scratch: the node of the plan being built where a search for a predicate's target stops, set and restored around placing an OPTIONAL MATCH's WHERE and cleared at the start of each plan; a pointer into this plan only, no graph row",
    "src/query/cypher/cypher_analyze.c:g_analyze_outer_hidden": "scratch: one-shot, set just before a subquery body is analyzed and cleared by that analysis; it names a query's variables, no graph data",
    "src/query/cypher/cypher_query.c:cypher_plan_cache": "plan: keyed on the text, the user, the graph and the settings; plans, not answers",
    "src/runtime/guc/plexaridb_guc.c:plexaridb_license_pubkey_pem": CONFIG,
}
CLASSES = ("scratch:", "store:", "plan:", "config:", "constant:", "keyed:", "catalog:", "shared:")
SCALAR = {"bool", "int", "int8", "int16", "int32", "int64", "uint8", "uint16", "uint32",
          "uint64", "double", "float", "float4", "float8", "char", "long", "unsigned", "size_t",
          "Size", "Oid", "TimestampTz", "CommandId", "LocalTransactionId", "TransactionId",
          "XLogRecPtr", "BlockNumber", "SubTransactionId", "pid_t", "time_t", "sig_atomic_t",
          "Datum", "ino_t", "uint", "clock_t", "instr_time", "pg_atomic_uint64", "uint32_t"}
# A plan handle, a hook slot or a function pointer holds no graph data.
SKIP_TYPE = re.compile(r"^(SPIPlanPtr|TimeoutId|SSL_CTX|PGFunction|\w+_hook_type|fn_\w+)$")
DECL = re.compile(r"^[ \t]*static\s+(?:volatile\s+)?(const\s+)?((?:struct\s+)?[A-Za-z_]\w*)\s*"
                  r"(\*+\s*(?:const\s+)?)?([A-Za-z_]\w*)\s*((?:\[[^\]]*\])*)\s*(?:=|;)", re.M)
seen = set()
for p in SRC:
    t = strip_c(read(p))
    for m in DECL.finditer(t):
        const, typ, ptr, name, arr = m.group(1), m.group(2), m.group(3) or "", m.group(4), m.group(5)
        if typ in ("inline",) or SKIP_TYPE.match(typ):
            continue
        if typ in SCALAR and not ptr:
            continue
        if const and (not ptr or "const" in ptr):
            continue        # an immutable table or constant
        if typ == "char" and ptr and const:
            continue
        key = f"{p}:{name}"
        seen.add(key)
        if key not in HOLDERS:
            line = t.count("\n", 0, m.start()) + 1
            bad.append(f"{p}:{line}: the backend-static {name} is not classified in HOLDERS: "
                       "say why it cannot serve one caller's graph data to another, or a stale one")
for key, why in HOLDERS.items():
    if not why.startswith(CLASSES):
        bad.append(f"HOLDERS[{key}]: unknown class ({why.split(':')[0]})")
    if key not in seen and os.path.exists(os.path.join(root, key.split(":")[0])):
        bad.append(f"HOLDERS lists {key}, which is gone: remove the entry")

# ---- 3. the store's gate --------------------------------------------------
P = "src/engine/storage/plexaridb.c"
pt = strip_c(read(P))
pf = functions(pt)
body = pf.get("pdb_row_security_restricts", "")
if not body:
    bad.append(f"{P}: pdb_row_security_restricts not found")
else:
    if not re.search(r"pg_class_aclcheck\s*\([^;]*ACL_SELECT\s*\)\s*!=\s*ACLCHECK_OK\s*\)\s*\n?\s*restricts\s*=", body):
        bad.append(f"{P}: pdb_row_security_restricts does not refuse a caller lacking SELECT "
                   "(pg_class_aclcheck(..., ACL_SELECT) != ACLCHECK_OK -> restricts)")
    if "pdb_store_source_rels" not in body or "PDB_STORE_SOURCE_REL_COUNT" not in body:
        bad.append(f"{P}: pdb_row_security_restricts does not walk pdb_store_source_rels")
    if not re.search(r"cached_lxid\s*==\s*lxid", body):
        bad.append(f"{P}: pdb_row_security_restricts' cached verdict is not keyed on the local "
                   "transaction (a procedure's COMMIT repeats statement and command id)")
src_rels = re.search(r"pdb_store_source_rels\[PDB_STORE_SOURCE_REL_COUNT\]\s*=\s*\{([^}]*)\}",
                     read(P))
SOURCES = set(re.findall(r'"(\w+)"', src_rels.group(1))) if src_rels else set()
if not SOURCES:
    bad.append(f"{P}: pdb_store_source_rels not found")
for p, fn in (("src/engine/storage/graphview.c", "graphview_default"),
              ("src/engine/csr/graph_store.c", "gs_refuse_under_row_security")):
    b = functions(strip_c(read(p))).get(fn, "")
    if "pdb_row_security_restricts" not in b:
        bad.append(f"{p}: {fn} does not ask pdb_row_security_restricts")
# what the store's SQL reads: a source table, or an auxiliary one with its reason
STORE_AUX = {
    "pdb_edges": "the view over the two edge source tables",
    "pdb_edge_scope": "the membership junction, whose policy follows its edge",
    "pdb_edge_type_counts": "the edge type catalog: names and ids",
    "pdb_store_node_epoch": "the store's own epoch",
    "pdb_store_node_writers": "the store's own epoch: the xids of committed node writers, no graph data",
    "pdb_store_node_stamp": "the store's own epoch: the last build's sequence number and snapshot, no graph data",
    "pdb_store_prop_epoch": "the store's own epoch",
    "pdb_store_hot_properties": "the store's settings: which keys it keeps",
    "pdb_store_hot_edge_properties": "the store's settings: which keys it keeps",
    "pdb_store_node_columns": "the store's settings: which keys it keeps",
    "pdb_store_node_indexes": "the store's settings: which keys it indexes",
    "pdb_pagerank": "a call to the SQL PageRank, which reads as its caller",
}
gst = read("src/engine/csr/graph_store.c")
lits = " ".join(re.findall(r'"((?:\\.|[^"\\\n])*)"', gst))
for name in sorted(set(re.findall(r"\b(?:FROM|JOIN)\s+(?:%s\.|plexaridb\.)?(_?pdb_\w+)", lits, re.I))):
    if name not in SOURCES and name not in STORE_AUX:
        bad.append(f"src/engine/csr/graph_store.c: the store's SQL reads {name}, which is neither in "
                   "pdb_store_source_rels nor listed in STORE_AUX: a caller lacking SELECT on it "
                   "would be answered from the store")

# ---- 4. SQL-callable readers pass a gate ---------------------------------
# a gate asks about the role: a snapshot or catalog question is not one.
# The projection accessors are gates: each resolves a name to a projection
# the caller may use, or to none (check-projection-owner.sh), and the
# graph view's projection path reads through them.
GATE = re.compile(r"\b(pdb_row_security_restricts|gs_refuse_under_row_security|graphview_default|"
                  r"pg_class_aclcheck|graphview_projection|projection_store_(?:build|drop|exists|stats|"
                  r"list|node_count|edge_count|get_all_nodes|get_neighbors|get_csr|idx_of))\s*\(")
ACC = re.compile(r"\b(graph_store_\w+|pdb_tam_\w+|graphview_\w+|projection_store_\w+)\s*\(")
# store entry points that read nothing of the graph, with why; each body is
# held to that below
NOT_STORE_READS = {
    "graph_store_register_xact_callbacks": "arms this backend's transaction callbacks; reads nothing",
}
# Each entry and everything it reaches reads nothing: no store accessor, no
# SPI, no relation, catalog or file opened or read.  Every identifier that
# names a function or macro of the file is followed, a bare one too (a
# function pointer is a call) -- but the transaction callbacks a
# Register(Sub)XactCallback names: they run at the transaction's end,
# publishing its own staged writes, and answer no caller.  A call to
# anything outside the file must be on OUTSIDE_OK.
NO_READ = re.compile(r"\b(SPI_\w+|table_open|relation_open|heap_\w+|systable_\w+|index_\w+|"
                     r"table_beginscan\w*|SearchSysCache\w*|GetCatalogSnapshot|"
                     r"open|openat|pread|read|readv|mmap|fopen|fread|fgets|fstat|stat|lstat|"
                     r"opendir|readdir|ReadDir|AllocateDir|AllocateFile|OpenTransientFile|"
                     r"PathNameOpenFile\w*|BasicOpenFile|FileRead)\s*\(")
OUTSIDE_OK = {
    "GetCurrentTransactionNestLevel", "GetTopTransactionIdIfAny", "TransactionIdEquals",
    "TransactionIdIsValid", "RegisterXactCallback", "RegisterSubXactCallback",
    "MemoryContextAlloc", "MemoryContextAllocZero", "MemoryContextAllocExtended",
    "palloc", "palloc0", "palloc_extended", "repalloc",
    "repalloc_huge", "pfree", "elog", "ereport", "errmsg", "errcode", "errdetail", "errhint",
    "Max", "Min", "memset", "memcpy", "Assert", "lengthof",
    "if", "for", "while", "switch", "return", "sizeof",
}
REGISTER = re.compile(r"\bRegister(?:Sub)?XactCallback\s*\(\s*\w+\s*,")
gs_src = strip_c(read("src/engine/csr/graph_store.c"))
gsf = functions(gs_src)
gs_macros = {m.group(1): m.group(2) for m in re.finditer(
    r"^#\s*define\s+(\w+)(?:\([^)]*\))?[ \t]*((?:.*\\\n)*.*)$", gs_src, re.M)}


def file_scope_inits(src):
    """name -> initializer text of each file-scope variable with one: a
    table of function pointers is followed as the functions it holds."""
    out, d, start, eq = {}, 0, 0, -1
    for i, ch in enumerate(src):
        if ch == "{":
            d += 1
        elif ch == "}":
            d -= 1
            if d == 0 and eq < 0:
                start = i + 1
        elif ch == "=" and d == 0 and eq < 0 and src[i + 1:i + 2] != "=" and \
                src[i - 1:i] not in ("!", "<", ">", "="):
            eq = i
        elif ch == ";" and d == 0:
            if eq >= 0:
                lhs = src[start:eq]
                if not lhs.lstrip().startswith("#"):
                    m = re.search(r"\b([A-Za-z_]\w*)\s*(?=\[|$|\)\s*\()", lhs.rstrip())
                    if m and m.group(1) not in ("void", "const", "static", "int", "char"):
                        out[m.group(1)] = src[eq + 1:i]
            start, eq = i + 1, -1
        elif ch == "\n" and d == 0 and src[start:i].lstrip().startswith("#"):
            start, eq = i + 1, -1
    return out


gs_inits = file_scope_inits(gs_src)
for n in NOT_STORE_READS:
    if n not in gsf:
        bad.append(f"NOT_STORE_READS lists {n}, which is gone from graph_store.c: remove it")
        continue
    closure, todo = set(), [n]
    while todo:
        fn = todo.pop()
        if fn in closure:
            continue
        closure.add(fn)
        body = REGISTER.sub("Register(", gsf.get(fn) or gs_macros.get(fn) or gs_inits.get(fn, ""))
        todo += [c for c in re.findall(r"\b([A-Za-z_]\w*)\b", body)
                 if (c in gsf or c in gs_macros or c in gs_inits) and c != fn]
    for fn in sorted(closure):
        body = gsf.get(fn) or gs_macros.get(fn) or gs_inits.get(fn, "")
        m = NO_READ.search(body) or (fn != n and ACC.search(body))
        if m:
            bad.append(f"src/engine/csr/graph_store.c: {n} is listed in NOT_STORE_READS and "
                       f"{fn}, which it reaches, calls {m.group(1)}: classify what it reads")
        for c in re.findall(r"\b([A-Za-z_]\w*)\s*\(", REGISTER.sub("Register(", body)):
            if c not in gsf and c not in gs_macros and c not in OUTSIDE_OK and c != "Register":
                bad.append(f"src/engine/csr/graph_store.c: {n} is listed in NOT_STORE_READS and "
                           f"{fn}, which it reaches, calls {c}, outside the file and not known to "
                           "read nothing (OUTSIDE_OK)")


def store_access(b):
    return any(m.group(1) not in NOT_STORE_READS for m in ACC.finditer(b))
UNGATED_READERS = {
    # (C symbol): kind or reason; kinds 'trigger', 'support' and 'withheld' are checked
    "pdb_graph_store_stage_capacity_selftest": "withheld",
    "graph_store_build_pg": "withheld",
    "graph_store_truncate_trigger": "trigger",
    "graph_store_segment_plant_pg": "withheld",
    "graph_store_note_edge_update_pg": "withheld",
    "graph_store_delta_add_pg": "withheld",
    "graph_store_delta_remove_pg": "withheld",
    "pdb_edge_type_reserve": "withheld",
    "graph_store_typed_runs_pg": "answers whether the store has typed runs; no graph data",
    "pdb_node_props_write": "withheld",
    "pdb_graph_constraints_nodes": "trigger",
    "pdb_graph_constraints_keys_unkept": "trigger",
    "pdb_graph_constraints_create_keys": "withheld",
    "pdb_graph_constraints_keys_home": "withheld",
    "pdb_node_props_delete": "withheld",
    "pdb_edge_props_write": "withheld",
    "pdb_edge_props_delete": "withheld",
    "pdb_store_fresh_for_tallies": "answers whether the store is current; no graph data",
    "pdb_graph_store_tids_fresh": "answers whether the store's row addresses are current; no graph data",
    "pdb_friends_within_support": "support",
    "pdb_csr_expand_support": "support",
    "pdb_graph_store_segment_selftest": "withheld",
    "pdb_edge_tenant_guard": "trigger",
    "pdb_scope_truncate_guard": "trigger",
    "pdb_membership_tenant_guard": "trigger",
    "pdb_membership_user_guard": "trigger",
    "pdb_memory_cleanup": "releases this backend's caches; no graph data",
    "pdb_payload_creator_guard": "trigger",
    "pdb_edge_creator_guard": "trigger",
    "pdb_node_ref_check": "trigger",
    "pdb_edge_endpoint_check": "trigger",
    "pdb_expand_cache_stats": "this backend's expand cache counters; no graph data",
    "pdb_store_publish_stats": "publish and fsync counters, no graph data; the store-wide ones only to pg_read_all_stats",
    "pdb_projection_reclaim_orphaned_slots_pg": "withheld",
    "graph_store_minor_fold_pg": "withheld",
    "pdb_node_key_scan": "the planner's rewrite target: STRICT on a pdb_scan_token, which only the planner makes, so SQL reaches it with NULL and gets NULL",
    "pdb_node_key_scan_text": "the planner's rewrite target: STRICT on a pdb_scan_token, which only the planner makes, so SQL reaches it with NULL and gets NULL",
    "pdb_node_key_scan_eq": "the planner's rewrite target in policy quals: STRICT on a pdb_scan_token, which only the planner makes, so SQL reaches it with NULL and gets NULL",
    "pdb_node_key_scan_eq_setting": "the planner's rewrite target in policy quals, the value a setting read by name: STRICT on a pdb_scan_token, which only the planner makes, so SQL reaches it with NULL and gets NULL",
}
sql_text = ""
for f in tracked("sql/extension", "sql/modules"):
    if f.endswith(".sql") and "/versions/" not in f:
        sql_text += read(f) + "\n"
creates = [m.start() for m in re.finditer(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s", sql_text, re.I)]
revoked = set()
for r in re.findall(r"REVOKE\s+(?:ALL|EXECUTE)[^;]*?FUNCTION\s+([^;]*?)\s+FROM\s+PUBLIC", sql_text, re.I):
    revoked.update(re.findall(r"(?:plexaridb\.)?(\w+)\s*\(", r))


def bindings(sym):
    import bisect
    out = []
    for m in re.finditer(r"'MODULE_PATHNAME'\s*,\s*'%s'" % re.escape(sym), sql_text):
        i = bisect.bisect_right(creates, m.start()) - 1
        if i < 0:
            continue
        head = sql_text[creates[i]:m.start()]
        nm = re.match(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+([\w.]+)", head, re.I).group(1).split(".")[-1]
        ret = re.search(r"RETURNS\s+(?:SETOF\s+)?(\w+)", head, re.I)
        out.append((nm, ret.group(1).lower() if ret else "?"))
    return out


readers_seen = set()
for p in [f for f in SRC if f.startswith(("src/engine/", "src/query/"))]:
    t = strip_c(read(p))
    funcs = functions(t)

    def gated(n, seen):
        b = funcs.get(n)
        if b is None or n in seen:
            return False
        seen.add(n)
        if GATE.search(b):
            return True
        return any(gated(c, seen) for c in re.findall(r"\b(\w+)\s*\(", b) if c in funcs and c != n)

    def reaches(n, seen):
        b = funcs.get(n)
        if b is None or n in seen:
            return False
        seen.add(n)
        if store_access(b):
            return True
        return any(reaches(c, seen) for c in re.findall(r"\b(\w+)\s*\(", b) if c in funcs and c != n)

    for sym in re.findall(r"PG_FUNCTION_INFO_V1\s*\(\s*(\w+)\s*\)", t):
        if sym not in funcs or not reaches(sym, set()) or gated(sym, set()):
            continue
        readers_seen.add(sym)
        why = UNGATED_READERS.get(sym)
        if why is None:
            bad.append(f"{p}: {sym} is SQL-callable and reaches the store with no gate on the way: "
                       "call gs_refuse_under_row_security() (or read through graphview_default), "
                       "or list it in UNGATED_READERS with why it may answer any caller")
            continue
        binds = bindings(sym)
        if why == "trigger" and not all(r == "trigger" for _, r in binds):
            bad.append(f"{p}: {sym} is listed as a trigger, and {binds} is not one")
        if why == "support" and not all(r == "internal" for _, r in binds):
            bad.append(f"{p}: {sym} is listed as a support function, and {binds} does not return internal")
        if why == "withheld" and not all(n in revoked for n, _ in binds):
            bad.append(f"{p}: {sym} is listed as withheld, and {[n for n, _ in binds if n not in revoked]} "
                       "is not revoked from PUBLIC")
for sym in UNGATED_READERS:
    if sym not in readers_seen:
        bad.append(f"UNGATED_READERS lists {sym}, which no longer reaches the store ungated: remove it")

# ---- 5. views -------------------------------------------------------------
OWNER_ONLY_VIEWS = {
    "pdb_my_label_grants": "shows the caller its own grants only (pg_has_role on CURRENT_USER, security_barrier), from tables withheld from it",
    "pdb_my_relationship_grants": "shows the caller its own grants only (pg_has_role on CURRENT_USER, security_barrier), from tables withheld from it",
    "pdb_my_property_masks": "shows the caller its own property masks only (its current and login roles and their memberships, security_barrier), from a table withheld from it",
    "masked_nodes": "the RBAC masking view: its definer rights are the mask, granted in place of pdb_nodes",
    "masked_edges": "the RBAC relationship masking view: its owner rights are the mask, granted in place of the relationship tables",
    "parity_rows": "a temporary view of the check script's own session",
    "_pdb_introspect": "a temporary view of the caller's own query, in the caller's session",
    "%I": "pdb_create_graph_view's materialized view: the caller's own, populated and refreshed as its owner",
    "pdb_label_counts": "the count store's view over its base and deltas: granted to no one",
    "pdb_label_count_estimates": "the count store's estimate view: granted to no one",
    "pdb_store_node_epoch": "the store's epoch view: granted to no one",
    "pdb_edge_type_counts": "the type catalog's view over its table and deltas: names and ids granted by column, as the table's were; counts granted to no one",
    "pdb_triple_counts": "the count store's view over its base and deltas: granted to no one",
}
VIEW = re.compile(r"CREATE\s+(?:OR\s+REPLACE\s+)?(?:TEMP(?:ORARY)?\s+)?(?:MATERIALIZED\s+)?VIEW\s+"
                  r"(?:IF\s+NOT\s+EXISTS\s+)?((?:\w+\.)?(?:\w+|%I))\s*(WITH\s*\(([^)]*)\))?", re.I)
views_seen = set()
for f in tracked("sql", "enterprise/sql", "scripts"):
    if "/versions/" in f or not f.endswith((".sql", ".sh", ".py")) or f.endswith("check-algorithm-role-reads.sh"):
        continue
    text = read(f)
    if f.endswith(".sql"):
        text = re.sub(r"--[^\n]*", "", text)
    for m in VIEW.finditer(text):
        name = m.group(1).split(".")[-1]
        opts = (m.group(3) or "").replace(" ", "").lower()
        views_seen.add(name)
        if "security_invoker=true" in opts or "security_invoker=on" in opts:
            continue
        if name not in OWNER_ONLY_VIEWS:
            bad.append(f"{f}: view {name} runs with its owner's rights: make it "
                       "WITH (security_invoker = true), or list it in OWNER_ONLY_VIEWS with why")

# ---- 6. the behavioural sweep covers the graph-data class --------------
# The class, derived (no list to keep): an inventory function whose C entry
# lives in the engine's graph code, whose SQL body reads a graph table or
# Cypher, or whose body calls a function of the class.  A body is the
# function's own statement, up to its terminating semicolon outside strings,
# quoted names, dollar quotes and comments, with its comments removed: the
# text after it (a comment, a trigger on pdb_nodes, the next table) is not
# the function's.  test/sql/plexaridb_role_reads_sweep.sql calls every one
# as a role that may read less; its list is this one.
GRAPH_C = re.compile(r"^src/engine/(algorithms|csr|tam|transforms)/|^src/engine/storage/"
                     r"(graph_analytics|graph_projection|"
                     r"graphview\w*|label_counts|tenant_guard|membership_guard|plexaridb)\.c$|^src/query/")
GRAPH_SQL = re.compile(r"\b(pdb_nodes|pdb_edges|pdb_edges_topology|pdb_edge_payload|pdb_edges_undirected|"
                       r"pdb_node_graphs|pdb_edge_scope|apoc__graph_\w+|pdb_label_counts|"
                       r"pdb_edge_type_counts)\b|\bpdb_cypher\s*\(")
csyms = {}
for p in SRC:
    for s in re.findall(r"PG_FUNCTION_INFO_V1\s*\(\s*(\w+)\s*\)", read(p)):
        csyms[s] = p
DOLLAR = re.compile(r"\$([A-Za-z_]\w*)?\$")


def sql_code(t, i=0, stop=False):
    """t from i with its comments removed, strings (E'' escapes honoured) and
    quoted names kept.
    stop: end at the first semicolon outside them (one statement).  The
    text inside a statement's dollar quotes is code, and is decommented the
    same way; a dollar quote inside that is a string, and is kept."""
    out, n = [], len(t)
    while i < n:
        c = t[i]
        if stop and c == ";":
            break
        if t.startswith("--", i):
            j = t.find("\n", i)
            i = n if j < 0 else j
            continue
        if t.startswith("/*", i):
            j = t.find("*/", i + 2)
            i = n if j < 0 else j + 2
            out.append(" ")
            continue
        if c in "'\"":
            # an E'' string takes a backslash escape; any string a doubled quote
            esc = c == "'" and i and t[i - 1] in "eE" and not (i > 1 and (t[i - 2].isalnum() or t[i - 2] == "_"))
            j = i + 1
            while j < n and not (t[j] == c and t[j + 1:j + 2] != c):
                j += 2 if t[j] == c or (esc and t[j] == "\\") else 1
            out.append(t[i:j + 1])
            i = j + 1
            continue
        m = DOLLAR.match(t, i) if c == "$" else None
        if m and not (i and (t[i - 1].isalnum() or t[i - 1] == "_")):
            tag = m.group(0)
            j = t.find(tag, m.end())
            j = n if j < 0 else j
            inner = t[m.end():j]
            out.append(tag + (sql_code(inner) if stop else inner) + tag)
            i = j + len(tag)
            continue
        out.append(c)
        i += 1
    return "".join(out)


fn_starts = [m for m in re.finditer(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:plexaridb\.)?(\w+)\s*\(",
                                    sql_text, re.I)]
graph_class, fn_bodies = set(), []
for m in fn_starts:
    name, body = m.group(1).lower(), sql_code(sql_text, m.start(), stop=True)
    fn_bodies.append((name, body))
    sym = re.search(r"'MODULE_PATHNAME'\s*,\s*'(\w+)'", body)
    if (GRAPH_C.search(csyms.get(sym.group(1), "")) if sym else GRAPH_SQL.search(body)):
        graph_class.add(name)
# A body that calls a function of the class reads what that function reads.
grown = True
while grown:
    grown = False
    for name, body in fn_bodies:
        if name not in graph_class and \
                ({c.lower() for c in re.findall(r"\b(\w+)\s*\(", body)} - {name}) & graph_class:
            graph_class.add(name)
            grown = True
inventory = {l.split("(")[0].strip().lower()
             for l in read("sql/generated/extension_functions.txt").splitlines() if l.strip()}
graph_names = sorted(graph_class & inventory)
SWEEP = "test/sql/plexaridb_role_reads_sweep.sql"
BEGIN = "-- BEGIN GRAPH FUNCTIONS (generated: scripts/check-algorithm-role-reads.sh --regenerate)\n"
END = "-- END GRAPH FUNCTIONS\n"
sweep = read(SWEEP)
block = ("INSERT INTO public.rr_graph_functions VALUES\n" +
         ",\n".join("    ('%s')" % n for n in graph_names) + ";\n") if graph_names else ""
if BEGIN not in sweep or END not in sweep:
    bad.append(f"{SWEEP}: the generated graph-function block is missing")
else:
    cur = sweep[sweep.index(BEGIN) + len(BEGIN):sweep.index(END)]
    if cur != block:
        if regen:
            open(os.path.join(root, SWEEP), "w").write(
                sweep[:sweep.index(BEGIN) + len(BEGIN)] + block + sweep[sweep.index(END):])
            print(f"check-algorithm-role-reads: regenerated {SWEEP} ({len(graph_names)} functions)")
        else:
            bad.append(f"{SWEEP}: its graph-function list is not the derived class "
                       f"({len(graph_names)} functions): run scripts/check-algorithm-role-reads.sh "
                       "--regenerate and review the new names' answers")

if bad:
    print("check-algorithm-role-reads: a read may answer what the calling role may not read:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-algorithm-role-reads: OK ({len(seen)} backend holders classified, "
      f"{len(readers_seen)} ungated readers accounted for, {len(views_seen)} views)")
PY
