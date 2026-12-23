#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-sql-edge-scope.sh -- SQL and PL/pgSQL bodies read the graph's
# relationships through the SQL scope helpers.
#
# THE CLASS
#
# A relationship row belongs to a graph through its membership (the
# in_default bit for the default graph, pdb_edge_scope for a named one),
# not through the table it is stored in, and under row security on
# pdb_nodes it is admitted only when both its ends are visible.  The C
# readers apply both through the scope emitters in
# src/engine/storage/plexaridb.c (check-scope-edge-ends.sh holds them to
# it).  A SQL or PL/pgSQL body that reads pdb_edges, pdb_edges_topology
# or pdb_edges_undirected directly answers over every graph at once and
# counts relationships whose end the caller cannot see: a graph density
# computed over two graphs' rows, a neighbour list naming a hidden node.
#
# THE RULE
#
#   1. A function body under sql/extension, sql/modules or enterprise/sql
#      that names a relationship relation -- pdb_edges,
#      pdb_edges_topology, pdb_edges_undirected, pdb_edge_payload,
#      pdb_edge_scope, pdb_edge_type_counts -- or an apoc__graph_* view
#      not defined over a helper, in its text, a dynamic statement or a
#      string held for one, reads it through the helpers
#      plexaridb._pdb_scope_topology, _pdb_scope_edges,
#      _pdb_scope_edges_undirected or _pdb_scope_nodes (the current or a
#      given graph), or _pdb_visible_topology / _pdb_visible_edges (every
#      graph, ends rule kept), or is listed in EXEMPT with its class and
#      reason.  Comments do not count.
#   2. The helpers stay inlinable, so a caller's qualifiers reach the
#      relation's indexes: LANGUAGE sql, STABLE, not STRICT, not SECURITY
#      DEFINER, no SET clause, and therefore every relation, function and
#      operator in the body schema-qualified.
#   3. A helper's ends condition is the C rendering in
#      scope_edge_ends_condition, word for word, so the two readers
#      cannot disagree on which relationships a caller sees -- except the
#      guard: a SQL body is planned inside its caller's statement and
#      cannot name the role the plan is for, so it asks
#      _pdb_scope_nodes_hidden() and always probes, and never calls
#      _pdb_scope_ends_unenforced, which may skip the probe for that role.
#   4. No SECURITY DEFINER function calls a helper, or a function that
#      does: the helpers apply the caller's row security, and a definer's
#      caller is its owner.
#   5. A body without a SET search_path calls the helpers schema-qualified
#      (plexaridb._pdb_scope_*), so a caller's schema cannot supply them.
#   6. The apoc__graph_* views are defined over the helpers.
#   7. A check that must see every relationship and names ids, or acts on
#      them, calls plexaridb._pdb_scope_refuse_restricted first: for a
#      caller row security restricts, a hidden end looks dangling.
#
#   An exemption that matches no reader fails, so the list cannot outlive
#   its cases.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import subprocess
import sys

# Classes of a function allowed to read the relationship relations raw.
#   W  writes relationships or membership (a write sees every row it may change)
#   A  administers the store, policy, schema or expiry, database-wide
#   I  an integrity check over every relationship; refuses for a caller
#      row security restricts when it would name rows
#   S  storage statistics or sizes; counts only, names no node
#   P  a projection's own tables, built from an already-scoped read
#   H  a scope helper itself
#   N  names a relation without reading its rows raw: a table name compared
#      or held for a caller's choice, a message, DDL text, a lock
CLASSES = {"W", "A", "I", "S", "P", "H", "N"}

_WRITE = "writes relationships or nodes; reads only the rows it changes or the change it made"
_TRIGGER = "trigger or row helper of the relationship tables' own triggers"
_ROW_HELPER = ("a row helper of a trigger or a write: reads the one relationship, or the "
               "type dictionary entry, it is handed")
_TOPOLOGY = "topology-graph registration and synchronisation"
_ADMIN = "store, policy or schema administration"
_POLICY_TEXT = "writes a policy's text naming the relation; reads no row"
_MEMBERSHIP = "membership maintenance: must see every graph's rows to repair or migrate them"
_EXPIRY = ("expiry is database-wide: the cleanup deletes in every graph, and its previews "
           "count what it will delete")
_INTEGRITY = "integrity check: a filtered graph would let a check that should fail pass"
_CATALOG = "catalog report, one row per graph, each counted by that graph's own rows"
_STORAGE = ("describes storage or the whole database for an operator (row counts, sizes, "
            "estimates, advice)")
_PRIMITIVE = "defines membership; the helpers are built on the same encoding"
_NAME_ONLY = ("names the relation (a table name compared or chosen, a message, DDL, a lock "
              "or a grant) and reads none of its rows")
_INSTALL = ("an installer block run once at CREATE EXTENSION: probes or migrates the "
            "schema's own state, answers no caller")
_BASE_VIEW = "the relation's own definition, the base the scope helpers read"
_TYPE_DICT = "reads the relationship type dictionary (type names and ids), not relationships"
_SAMPLE = ("draws candidate ids from the table, which a function cannot sample; returns "
           "only those the scope helper admits")
# A check over every relationship that names ids, or acts on them, refuses
# for a restricted caller (a hidden end looks dangling): each of these
# calls plexaridb._pdb_scope_refuse_restricted, and the rule checks it.
_DANGLING = ("integrity check for dangling relationships over every graph; refuses for a "
             "caller row security restricts, where a hidden end looks dangling")
_REFUSES_IDS = ("lists ids from every graph for an operator; refuses for a caller row "
                "security restricts")
_INTEGRITY_REFUSES = (_INTEGRITY + "; refuses for a caller row security restricts, where a "
                      "hidden end would read as a violation")
REFUSING = {_DANGLING, _REFUSES_IDS, _INTEGRITY_REFUSES}
# The same refusal where the relation is only a write's target, which
# rule 1 does not count as a read: the cleanup deletes what it judges
# dangling.
MUST_REFUSE = {
    "sql/modules/advanced/experimental.sql:pdb_ranking_cleanup_dangling",
}

# "file:function" -> (class, reason)
EXEMPT = {
    "enterprise/sql/100_rbac.sql:pdb_graph_rbac_report": ("N", _NAME_ONLY),
    "enterprise/sql/100_rbac.sql:pdb_graph_rbac_setup": ("N", _NAME_ONLY),
    "enterprise/sql/100_rbac.sql:pdb_masking_view_check": ("N", _NAME_ONLY),
    "enterprise/sql/150_rls.sql:pdb_my_relationship_grants": ("A", _TYPE_DICT),
    "sql/extension/001_schema.sql:DO#2": ("A", _INSTALL),
    "sql/extension/001_schema.sql:DO#4": ("A", _INSTALL),
    "sql/extension/001_schema.sql:DO#8": ("A", _INSTALL),
    "sql/extension/001_schema.sql:pdb_edges": ("P", _BASE_VIEW),
    "sql/extension/001_schema.sql:pdb_edges_undirected": ("P", _BASE_VIEW),
    "sql/modules/core/schema.sql:pdb_edges_undirected": ("P", _BASE_VIEW),
    "sql/extension/015_multigraph_ops.sql:pdb_reserved_key_rename": ("W", _WRITE),
    "sql/extension/010_sql_functions.sql:_pdb_rls_record_entries_valid": ("N", _NAME_ONLY),
    "enterprise/sql/150_rls.sql:_pdb_edge_payload_rls_check": ("A", _TRIGGER),
    "enterprise/sql/150_rls.sql:_pdb_graph_acl_create": ("A", _POLICY_TEXT),
    "enterprise/sql/150_rls.sql:pdb_disable_graph_rls": ("N", _NAME_ONLY),
    "enterprise/sql/150_rls.sql:pdb_enable_graph_rls": ("N", _NAME_ONLY),
    "enterprise/sql/150_rls.sql:pdb_refresh_rls_policies": ("N", _NAME_ONLY),
    "sql/extension/001_schema.sql:_pdb_edge_props": ("A", _ROW_HELPER),
    "sql/extension/001_schema.sql:_pdb_edge_type_name": ("A", _ROW_HELPER),
    "sql/extension/001_schema.sql:_pdb_edge_type_name_of": ("A", _TRIGGER),
    "sql/extension/001_schema.sql:_pdb_edges_view_flush": ("A", _TRIGGER),
    "sql/extension/001_schema.sql:_pdb_edges_view_insert": ("N", _NAME_ONLY),
    "sql/extension/001_schema.sql:_pdb_edges_view_update": ("N", _NAME_ONLY),
    "sql/extension/001_schema.sql:_pdb_nodes_delete_guard": ("A", _TRIGGER),
    "sql/extension/001_schema.sql:pdb_count_store_rebuild": ("A", _ADMIN),
    "sql/extension/001_schema.sql:pdb_edge_type_id": ("A", _ROW_HELPER),
    "sql/extension/001_schema.sql:pdb_graph_constraints_validate": ("I", _INTEGRITY),
    "sql/extension/002_core_crud.sql:_pdb_store_eprop_epoch_rows": ("A", _TRIGGER),
    "sql/extension/008_extended_functions.sql:pdb_create_property_index": ("N", _NAME_ONLY),
    "sql/extension/008_extended_functions.sql:pdb_create_property_index_async": ("N", _NAME_ONLY),
    "sql/extension/008_extended_functions.sql:pdb_graph_bulk_load": ("A", _TOPOLOGY),
    "sql/extension/010_sql_functions.sql:_pdb_edge_creator_stamp": ("A", _ROW_HELPER),
    "sql/extension/010_sql_functions.sql:_pdb_rls_settle": ("N", _NAME_ONLY),
    "sql/extension/010_sql_functions.sql:pdb_disable_rls": ("N", _NAME_ONLY),
    "sql/extension/010_sql_functions.sql:pdb_disable_user_isolation": ("N", _NAME_ONLY),
    "sql/extension/010_sql_functions.sql:pdb_enable_rls": ("A", _ADMIN),
    "sql/extension/010_sql_functions.sql:pdb_enable_user_isolation": ("N", _NAME_ONLY),
    "sql/extension/010_sql_functions.sql:pdb_enforce_schema": ("A", _ADMIN),
    "sql/extension/010_sql_functions.sql:pdb_grant_tenant_access": ("N", _NAME_ONLY),
    "sql/extension/010_sql_functions.sql:pdb_neo4j_compat_report": ("S", _STORAGE),
    "sql/extension/010_sql_functions.sql:pdb_skip_scan_optimize": ("N", _NAME_ONLY),
    "sql/extension/010_sql_functions.sql:pdb_validate_graph_schema": ("I", _INTEGRITY_REFUSES),
    "sql/extension/010_sql_functions.sql:pdb_view_track_edges_changes": ("N", _NAME_ONLY),
    "sql/extension/011_memory_projection.sql:pdb_list_temp_graphs": ("S", _CATALOG),
    "sql/extension/012_mapped_graph.sql:_pdb_mapped_mappings_forget": ("A", _TOPOLOGY),
    "sql/extension/012_mapped_graph.sql:_pdb_mapped_reserve_edge_type": ("A", _TOPOLOGY),
    "sql/extension/012_mapped_graph.sql:_pdb_mapped_sync_edges_body": ("A", _TOPOLOGY),
    "sql/extension/012_mapped_graph.sql:pdb_mapped_graph_list": ("S", _CATALOG),
    "sql/extension/015_multigraph_ops.sql:pdb_add_node_to_graph_id": ("W", _WRITE),
    "sql/extension/015_multigraph_ops.sql:pdb_edge_graphs_of": ("P", _PRIMITIVE),
    "sql/extension/015_multigraph_ops.sql:pdb_edge_in_graph_id": ("P", _PRIMITIVE),
    "sql/extension/015_multigraph_ops.sql:pdb_membership_migrate": ("A", _MEMBERSHIP),
    "sql/extension/015_multigraph_ops.sql:pdb_purge_edge": ("W", _WRITE),
    "sql/extension/015_multigraph_ops.sql:pdb_purge_node": ("W", _WRITE),
    "sql/extension/015_multigraph_ops.sql:pdb_reserved_key_check": ("A", _REFUSES_IDS),
    "sql/extension/015_multigraph_ops.sql:pdb_scope_backfill": ("A", _MEMBERSHIP),
    "sql/extension/015_multigraph_ops.sql:pdb_scope_check": ("A", _REFUSES_IDS),
    "sql/extension/015_multigraph_ops.sql:pdb_scope_gc": ("A", _MEMBERSHIP),
    "sql/extension/015_multigraph_ops.sql:pdb_scope_gc_edge": ("A", _MEMBERSHIP),
    "sql/extension/015_multigraph_ops.sql:pdb_scope_gc_node": ("A", _MEMBERSHIP),
    "sql/extension/016_mapped_graph_incremental.sql:_pdb_mapped_sync_join": ("A", _TOPOLOGY),
    "sql/extension/023_apoc_create_merge_procs.sql:apoc__crm_rel_yield": ("W", _WRITE),
    "sql/extension/024_apoc_refactor_procs.sql:apoc_refactor_normalizeasboolean": ("W", _WRITE),
    "sql/extension/024_apoc_refactor_procs.sql:pdb_apoc_rf_rel": ("W", _WRITE),
    "sql/extension/026_apoc_cypher_atomic_procs.sql:_apoc_atomic_exec": ("W", _WRITE),
    "sql/extension/027_mapped_write_guard.sql:_pdb_mapped_edge_payload_rows": ("A", _TRIGGER),
    "sql/extension/027_mapped_write_guard.sql:_pdb_mapped_edge_write_guard": ("A", _ROW_HELPER),
    "sql/modules/advanced/experimental.sql:pdb_ranking_audit": ("I", _INTEGRITY_REFUSES),
    "sql/modules/advanced/experimental.sql:pdb_ranking_dangling_edges": ("I", _DANGLING),
    "sql/modules/advanced/hooks.sql:_pdb_hooks_attach": ("N", _NAME_ONLY),
    "sql/modules/advanced/large_graph.sql:pdb_large_graph_demo": ("W", _WRITE),
    "sql/modules/advanced/standards.sql:pdb_gql_validate_graph": ("I", _INTEGRITY_REFUSES),
    "sql/modules/extensions/import.sql:pdb_copy_edges_from": ("W", _WRITE),
    "sql/modules/extensions/import.sql:pdb_import_status": ("S", _STORAGE),
    "sql/modules/optional/cdc.sql:pdb_cdc_channels": ("N", _NAME_ONLY),
    "sql/modules/optional/cdc.sql:pdb_cdc_edge_trigger_rows": ("A", _ROW_HELPER),
    "sql/modules/utilities/audit.sql:pdb_enable_audit": ("N", _NAME_ONLY),
    "sql/modules/utilities/core.sql:pdb_algorithm_capacity_report": ("S", _STORAGE),
    "sql/modules/utilities/core.sql:pdb_drop_fuzzy_index": ("N", _NAME_ONLY),
    "sql/modules/utilities/core.sql:pdb_estimate_edge_count": ("S", _STORAGE),
    "sql/modules/utilities/export.sql:pdb_create_snapshot": ("A", _ADMIN),
    "sql/modules/utilities/export.sql:pdb_restore_snapshot": ("W", _WRITE),
    "sql/modules/utilities/index_schema.sql:pdb_list_property_indexes": ("N", _NAME_ONLY),
    "sql/modules/utilities/index_schema.sql:pdb_missing_indexes": ("S", _STORAGE),
    "sql/modules/utilities/index_schema.sql:pdb_suggest_index": ("N", _NAME_ONLY),
    "sql/modules/utilities/query_monitoring.sql:pdb_check_edge_unique": ("I", _INTEGRITY),
    "sql/modules/utilities/query_monitoring.sql:pdb_constraint_violations": ("I", _DANGLING),
    "sql/modules/utilities/query_monitoring.sql:pdb_create_edge_constraint": ("N", _NAME_ONLY),
    "sql/modules/utilities/query_monitoring.sql:pdb_cypher_with_stats": ("W", _WRITE),
    "sql/modules/utilities/query_monitoring.sql:pdb_index_suggestions": ("S", _STORAGE),
    "sql/modules/utilities/query_monitoring.sql:pdb_write_with_stats": ("W", _WRITE),
    "sql/modules/utilities/runtime.sql:pdb_enable_change_notifications": ("N", _NAME_ONLY),
    "sql/modules/utilities/schema_info.sql:pdb_schema_changes_preview": ("A", _ADMIN),
    "sql/modules/utilities/search_security.sql:pdb_create_fulltext_index": ("N", _NAME_ONLY),
    "sql/modules/utilities/search_security.sql:pdb_estimate_query_memory": ("S", _STORAGE),
    "sql/modules/utilities/search_security.sql:pdb_ttl_status": ("A", _EXPIRY),
    "sql/modules/utilities/stats.sql:pdb_median": ("N", _NAME_ONLY),
    "sql/modules/utilities/stats.sql:pdb_percentile": ("N", _NAME_ONLY),
    "sql/modules/utilities/traversal.sql:pdb_label_propagation_seeded": ("N", _NAME_ONLY),
    "sql/modules/utilities/traversal.sql:pdb_sample_edges_fast": ("N", _SAMPLE),
    "sql/modules/utilities/ttl.sql:pdb_get_edge_ttl": ("A", _EXPIRY),
    "sql/modules/utilities/ttl.sql:pdb_list_ttl": ("A", _REFUSES_IDS),
    "sql/modules/utilities/ttl.sql:pdb_run_ttl_cleanup": ("A", _EXPIRY),
    "sql/modules/utilities/ttl.sql:pdb_ttl_preview": ("A", _EXPIRY),
    "sql/modules/utilities/writes.sql:pdb_delete_incoming_edges": ("W", _WRITE),
    "sql/modules/utilities/writes.sql:pdb_delete_nodes_by_type": ("W", _WRITE),
    "sql/modules/utilities/writes.sql:pdb_delete_outgoing_edges": ("W", _WRITE),
    "sql/modules/utilities/writes.sql:pdb_merge_nodes": ("W", _WRITE),
}

HELPERS = ("_pdb_scope_topology", "_pdb_scope_edges", "_pdb_scope_edges_undirected",
           "_pdb_scope_nodes", "_pdb_visible_topology", "_pdb_visible_edges")
HELPER_FILE = "sql/extension/015_multigraph_ops.sql"
RENDERER = "src/engine/storage/plexaridb.c"

# A relation named with any schema, or a formatted one (%I.), or none.
QUAL = r"(?:(?:[A-Za-z_]\w*|%I)\.)?"
RELS = r"(?:pdb_edges_topology|pdb_edges_undirected|pdb_edges|pdb_edge_payload|pdb_edge_scope|pdb_edge_type_counts)"
APOC_VIEWS = ("apoc__graph_nodes", "apoc__graph_edges")
RAW = re.compile(r"(?<![\w$])" + QUAL + r"(" + RELS[3:-1] + r"|" + "|".join(APOC_VIEWS) + r")(?!\w)")
# References that name a relation without reading its rows: the catalog
# (sizes, statistics, a relname compared), DDL on it (an index, a policy, a
# trigger, ALTER TABLE) and a write's target (a writer is W by its class,
# and a read inside a write still shows as FROM or JOIN).
RELNAMES = QUAL + RELS
NOT_READ = [
    re.compile(r"'" + RELNAMES + r"'\s*::\s*regclass", re.I),
    re.compile(r"\b(?:pg_total_relation_size|pg_relation_size|pg_table_size|pg_indexes_size"
               r"|to_regclass|has_table_privilege)\s*\(\s*'" + RELNAMES + r"'", re.I),
    re.compile(r"\b(?:relname|tablename|table_name|indexrelname|event_object_table)\s*"
               r"(?:=\s*'" + RELNAMES + r"'|(?:NOT\s+)?IN\s*\([^)]*\))", re.I),
    re.compile(r"\b(?:CREATE\s+(?:UNIQUE\s+)?INDEX\b[^;]*?\bON|CREATE\s+POLICY\b[^;]*?\bON"
               r"|DROP\s+POLICY\b[^;]*?\bON|CREATE\s+(?:CONSTRAINT\s+)?TRIGGER\b[^;]*?\bON"
               r"|DROP\s+TRIGGER\b[^;]*?\bON|ALTER\s+TABLE(?:\s+ONLY)?|ANALYZE|VACUUM"
               r"|INSERT\s+INTO|UPDATE|DELETE\s+FROM|TRUNCATE(?:\s+TABLE)?|LOCK\s+TABLE"
               r"|COPY)\s+" + RELNAMES + r"(?!\w)", re.I),
]


def reads(body, apoc_views_scoped):
    for pat in NOT_READ:
        body = pat.sub(" ", body)
    found = set(RAW.findall(body))
    if apoc_views_scoped:
        found -= set(APOC_VIEWS)
    return sorted(found)


HELPER_CALL = re.compile(r"(?<![\w])((?:plexaridb\.)?)(" + "|".join(HELPERS) + r")\s*\(")
DOLLAR = re.compile(r"\$([A-Za-z_]\w*)?\$")


def strip_comments(text):
    """Drop -- and /* */ comments outside quoted text; keep strings and
    dollar-quoted text, which may hold a dynamic statement."""
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == "'":
            j = i + 1
            while j < n:
                if text[j] == "'" and j + 1 < n and text[j + 1] == "'":
                    j += 2
                    continue
                if text[j] == "'":
                    break
                j += 1
            out.append(text[i:j + 1])
            i = j + 1
        elif text.startswith("--", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            i = n if j < 0 else j + 2
        else:
            out.append(c)
            i += 1
    return "".join(out)


def statements(text):
    """(start, statement text) for each top-level statement: split at a
    semicolon outside quotes, dollar quotes and comments, and at a psql
    meta-command line.  Comments are dropped; quoted text is kept."""
    out, cur, start = [], [], 0
    i, n = 0, len(text)
    at_line_start = True
    while i < n:
        c = text[i]
        if at_line_start and c == "\\":
            j = text.find("\n", i)
            j = n if j < 0 else j
            if "".join(cur).strip():
                out.append((start, "".join(cur)))
            cur, i, start = [], j, j
            continue
        at_line_start = c == "\n" or (at_line_start and c in " \t")
        if c == "'":
            j = i + 1
            while j < n:
                if text[j] == "'" and j + 1 < n and text[j + 1] == "'":
                    j += 2
                    continue
                if text[j] == "'":
                    break
                j += 1
            cur.append(text[i:j + 1])
            i = j + 1
        elif c == '"':
            j = text.find('"', i + 1)
            j = n - 1 if j < 0 else j
            cur.append(text[i:j + 1])
            i = j + 1
        elif c == "$" and DOLLAR.match(text, i) and not (i and (text[i - 1].isalnum() or text[i - 1] == "_")):
            tag = DOLLAR.match(text, i).group(0)
            j = text.find(tag, i + len(tag))
            j = n if j < 0 else j + len(tag)
            cur.append(text[i:j])
            i = j
        elif text.startswith("--", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            i = n if j < 0 else j + 2
        elif c == ";":
            if "".join(cur).strip():
                out.append((start, "".join(cur)))
            cur, i, start = [], i + 1, i + 1
        else:
            if not cur and c in " \t\r\n":
                start = i + 1
            cur.append(c)
            i += 1
    if "".join(cur).strip():
        out.append((start, "".join(cur)))
    return out


ROUTINE = re.compile(r"\s*CREATE\s+(?:OR\s+REPLACE\s+)?(FUNCTION|PROCEDURE)\s+"
                     r"(?:[A-Za-z_]\w*\.)?(\w+)\s*\(", re.I)
VIEW = re.compile(r"\s*CREATE\s+(?:OR\s+REPLACE\s+)?(?:MATERIALIZED\s+)?VIEW\s+"
                  r"(?:IF\s+NOT\s+EXISTS\s+)?(?:[A-Za-z_]\w*\.)?(\w+)\b", re.I)
DO = re.compile(r"\s*DO\b", re.I)


def units(path, text):
    """(kind, name, line, header, body) for every function, procedure, DO
    block and view the file creates.  The header is a routine's declaration
    around its body (LANGUAGE, SET, SECURITY).  A routine whose body cannot
    be found is reported, not skipped."""
    do_n = 0
    for start, st in statements(text):
        line = text.count("\n", 0, start) + st[:len(st) - len(st.lstrip())].count("\n") + 1
        m = ROUTINE.match(st)
        if m:
            body = re.search(r"\bAS\s+(\$([A-Za-z_]\w*)?\$)(.*?)\1", st, re.S | re.I)
            decl = st[:body.start()] + st[body.end():] if body else st
            lang = re.search(r"\bLANGUAGE\s+'?(\w+)", re.sub(r"'(?:[^']|'')*'", "''", decl)
                             if not body else decl, re.I)
            if lang and lang.group(1).lower() in ("c", "internal"):
                continue
            if body:
                header = st[:body.start()] + " " + st[body.end():]
                yield m.group(1).lower(), m.group(2), line, header, body.group(3)
                continue
            body = re.search(r"\bAS\s+'((?:[^']|'')*)'", st, re.S | re.I)
            if body:
                header = st[:body.start()] + " " + st[body.end():]
                yield m.group(1).lower(), m.group(2), line, header, body.group(1).replace("''", "'")
                continue
            if re.search(r"\bBEGIN\s+ATOMIC\b|\bRETURN\b", st, re.I):
                yield m.group(1).lower(), m.group(2), line, st[:m.end()], st[m.end():]
                continue
            yield "unparsed", m.group(2), line, st, ""
            continue
        m = VIEW.match(st)
        if m:
            yield "view", m.group(1), line, "", st[m.end():]
            continue
        if DO.match(st):
            do_n += 1
            body = re.search(r"(\$([A-Za-z_]\w*)?\$)(.*?)\1", st, re.S)
            yield "do", f"DO#{do_n}", line, "", body.group(3) if body else st


files = subprocess.run(["git", "ls-files", "sql/extension/*.sql", "sql/modules", "enterprise/sql"],
                       capture_output=True, text=True, check=True).stdout.split()
files = [f for f in files if f.endswith(".sql") and "/versions/" not in f]

bad = []
used = set()
defs = []          # (path, name, line, header, body)
kinds = {}         # (path, name) -> function, procedure, view or do
for path in files:
    with open(path, encoding="utf-8", errors="replace") as f:
        text = f.read()
    for kind, name, line, header, body in units(path, text):
        if kind == "unparsed":
            bad.append(f"{path}:{line}: {name}'s body could not be found; the rule cannot "
                       "read it (write it as AS $$ ... $$)")
            continue
        defs.append((path, name, line, header, strip_comments(body)))
        kinds[(path, name)] = kind

    # 6. the apoc views over the helpers
    for view, helper in (("apoc__graph_nodes", "_pdb_scope_nodes"),
                         ("apoc__graph_edges", "_pdb_scope_edges")):
        for vm in re.finditer(r"CREATE\s+(?:OR\s+REPLACE\s+)?VIEW\s+(?:plexaridb\.)?" + view
                              + r"\b(.*?);", text, re.S | re.I):
            if not re.search(r"plexaridb\." + helper + r"\s*\(", vm.group(1)):
                bad.append(f"{path}: the view {view} is not defined over "
                           f"plexaridb.{helper}()")

# a reader of an apoc__graph_* view reads through the helpers when the
# views are defined over them (rule 6)
apoc_views_scoped = not any("apoc__graph_" in b for b in bad)

helper_defs = {}
for path, name, line, header, body in defs:
    key = f"{path}:{name}"
    is_helper = path == HELPER_FILE and name in HELPERS
    if is_helper:
        helper_defs[name] = (line, header, body)

    # 1. a raw relationship read goes through a helper or is exempt
    rels = reads(body, apoc_views_scoped)
    if rels:
        if key in EXEMPT:
            used.add(key)
            if EXEMPT[key][1] in REFUSING and not re.search(
                    r"plexaridb\._pdb_scope_refuse_restricted\s*\(", body):
                bad.append(f"{path}:{line}: {name} is exempt as refusing a restricted "
                           "caller and does not call plexaridb._pdb_scope_refuse_restricted")
        elif not is_helper:
            bad.append(f"{path}:{line}: {name} reads {', '.join(rels)} through no scope helper")

    # 5. helper calls schema-qualified unless the body pins its search_path
    if not re.search(r"\bSET\s+search_path\b", header, re.I):
        for c in HELPER_CALL.finditer(body):
            if not c.group(1):
                bad.append(f"{path}:{line}: {name} calls {c.group(2)} unqualified with no "
                           "SET search_path")
                break

for k in sorted(MUST_REFUSE):
    found = [d for d in defs if f"{d[0]}:{d[1]}" == k]
    if not found:
        bad.append(f"MUST_REFUSE lists {k}, which is not defined there")
    for path, name, line, header, body in found:
        if not re.search(r"plexaridb\._pdb_scope_refuse_restricted\s*\(", body):
            bad.append(f"{path}:{line}: {name} must refuse a restricted caller and does not "
                       "call plexaridb._pdb_scope_refuse_restricted")

# 4. no definer reaches a helper; callers are closed over by name
calls_helper = {name for _, name, _, _, body in defs
                if HELPER_CALL.search(body)
                or any(re.search(r"(?<![\w])(?:plexaridb\.)?" + v + r"(?!\w)", body)
                       for v in APOC_VIEWS)} - set(HELPERS) - set(APOC_VIEWS)
# The names each body calls, read once: a whole word followed by an open
# parenthesis, as the per-name search below would find it.
called = {id(body): set(re.findall(r"(?<![\w])(\w+)\s*\(", body))
          for _, _, _, _, body in defs}
grew = True
while grew:
    grew = False
    for _, name, _, _, body in defs:
        if name in calls_helper or name in HELPERS:
            continue
        if called[id(body)] & calls_helper:
            calls_helper.add(name)
            grew = True
for path, name, line, header, body in defs:
    if not re.search(r"\bSECURITY\s+DEFINER\b", header, re.I):
        continue
    reach = [g for g in sorted(calls_helper | set(HELPERS))
             if g != name and re.search(r"(?<![\w])(?:plexaridb\.)?" + g + r"\s*\(", body)]
    # the APOC views are defined over the helpers (rule 6): reading one
    # reaches them as a call does
    reach += [v for v in APOC_VIEWS if re.search(r"(?<![\w])(?:plexaridb\.)?" + v + r"(?!\w)", body)]
    if name in calls_helper or reach:
        bad.append(f"{path}:{line}: {name} is SECURITY DEFINER and reaches the scope helpers"
                   f"{' through ' + ', '.join(reach) if reach else ''}")

# 2. the helpers stay inlinable
for h in HELPERS:
    if h not in helper_defs:
        bad.append(f"{HELPER_FILE}: the helper {h} is missing -- has it moved?")
        continue
    line, header, body = helper_defs[h]
    where = f"{HELPER_FILE}:{line}: {h}"
    if not re.search(r"\bLANGUAGE\s+sql\b", header, re.I):
        bad.append(f"{where} is not LANGUAGE sql")
    if not re.search(r"\bSTABLE\b", header, re.I):
        bad.append(f"{where} is not STABLE")
    for word in ("STRICT", "RETURNS NULL ON NULL INPUT", "SECURITY DEFINER", "VOLATILE"):
        if re.search(r"\b" + word.replace(" ", r"\s+") + r"\b", header, re.I):
            bad.append(f"{where} is {word}, which stops it inlining")
    if re.search(r"\bSET\s+\w+", header, re.I):
        bad.append(f"{where} carries a SET clause, which stops it inlining")
    # a call PostgreSQL does not inline must run in the leader, which holds
    # the statement's graph; a worker has no Cypher USE state
    if not re.search(r"\bPARALLEL\s+RESTRICTED\b", header, re.I):
        bad.append(f"{where} is not PARALLEL RESTRICTED")
    for r in re.findall(r"\b(?:FROM|JOIN)\s+(?!LATERAL\b|\()([A-Za-z_][\w.]*)", body, re.I):
        if not r.startswith(("plexaridb.", "pg_catalog.")):
            bad.append(f"{where} names {r} without its schema")
    KEYWORDS = {"SELECT", "VALUES", "EXISTS", "NOT", "AND", "OR", "IN", "ON", "LATERAL",
                "OPERATOR", "CASE", "WHEN", "THEN", "AS", "WHERE", "FROM", "JOIN", "ELSE",
                "END", "IS", "NULL", "ANY", "ALL"}
    for q, fn in re.findall(r"(?<![\w.])(?<!\)\s)(?<!\bAS\s)((?:[A-Za-z_]\w*\.)?)([A-Za-z_]\w*)\s*\(",
                            body):
        if q:
            if q not in ("plexaridb.", "pg_catalog."):
                bad.append(f"{where} calls {q}{fn} outside plexaridb and pg_catalog")
        elif fn.upper() not in KEYWORDS:
            bad.append(f"{where} calls {fn} without its schema")
    bare = re.sub(r"OPERATOR\(pg_catalog\.[^)]+\)", "", body)
    bare = re.sub(r"'(?:[^']|'')*'", "", bare)
    bare = re.sub(r"::\s*[\w.]+", "", bare)          # a cast is not an operator
    bare = re.sub(r"\b\w+\.\*", "", bare)            # a whole-row reference
    ops = sorted(set(re.findall(r"[-+*/<>=~!@#%^&|`?]+", bare)))
    if ops:
        bad.append(f"{where} uses operators {' '.join(ops)} not written OPERATOR(pg_catalog.x)")

# 3. the ends condition is the C rendering
with open(RENDERER, encoding="utf-8", errors="replace") as f:
    csrc = f.read()
cm = re.search(r"\nscope_edge_ends_condition\s*\([^)]*\)\s*\{(.*?)\n\}", csrc, re.S)
template = "".join(re.findall(r'"((?:[^"\\]|\\.)*)"', cm.group(1))) if cm else ""
if "%s" not in template:
    bad.append(f"{RENDERER}: scope_edge_ends_condition is missing or no longer formats an alias")
else:
    for h in ("_pdb_visible_topology", "_pdb_visible_edges"):
        if h not in helper_defs:
            continue
        line, _, body = helper_defs[h]
        flat = re.sub(r"\s+", " ", body)
        alias = re.search(r"_pdb_scope_end_visible\((\w+)\.from_node\)", flat)
        sql_form = template.replace("plexaridb._pdb_scope_ends_unenforced(%s::pg_catalog.regrole, '%c')",
                                    "plexaridb._pdb_scope_nodes_hidden()")
        want = sql_form.replace("%s", alias.group(1)) if alias and sql_form != template else None
        if want is None or want not in flat:
            bad.append(f"{HELPER_FILE}:{line}: {h}'s ends condition is not the C rendering "
                       f"in scope_edge_ends_condition ({template})")

for path, name, line, _, body in defs:
    if "_pdb_scope_ends_unenforced" in body:
        bad.append(f"{path}:{line}: {name} asks _pdb_scope_ends_unenforced; a SQL body "
                   "cannot name the role its plan is for, so it asks _pdb_scope_nodes_hidden()")

# An exemption for a file under enterprise/ can go stale only where that
# tree is.
have_enterprise = any(f.startswith("enterprise/") for f in files)
for k in sorted(set(EXEMPT) - used):
    if k.startswith("enterprise/") and not have_enterprise:
        continue
    bad.append(f"EXEMPT lists {k}, which no longer reads a relationship relation raw: remove it")
for k, (cls, why) in EXEMPT.items():
    if cls not in CLASSES or not why:
        bad.append(f"EXEMPT lists {k} with class {cls!r}; give one of {sorted(CLASSES)} and a reason")

if bad:
    print("check-sql-edge-scope: FAIL -- a SQL body reads the graph's relationships "
          "outside the scope helpers")
    for b in bad:
        print("  " + b)
    print("Read through plexaridb._pdb_scope_* (or _pdb_visible_* for every graph), or "
          "list the function in EXEMPT with its class and reason.")
    sys.exit(1)
print(f"check-sql-edge-scope: OK -- {len(defs)} bodies, {len(HELPERS)} inlinable helpers, "
      f"{len(calls_helper)} callers, {len(EXEMPT)} exempt by class")
PY
