#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-apoc-graph.sh -- APOC acts in the statement's graph.
#
# THE CLASS
#
# The engine reads, writes and deletes in the running statement's graph:
# its USE, or plexaridb.current_graph.  An APOC procedure that names graph 1
# instead acts outside it: a node apoc.create.node writes into graph 1 is
# invisible to MATCH under USE g; a label rename renames every graph's
# nodes; a delete hard-deletes a node another graph also holds; and a
# reader (apoc.meta.*, apoc.search.*, apoc.neighbors.*, ...) counts every
# graph.
#
# THE RULE
#
# Over every apoc_* / apoc__* / _apoc_* function the extension's SQL defines
# (sql/extension/0*.sql, sql/modules/**/*.sql):
# 1. no literal graph id: no pdb_node_in_graph_id / pdb_edge_in_graph_id
#    with a number for the graph, and a function that inserts into
#    pdb_nodes or pdb_edges takes the graph from pdb_statement_graph_id();
# 2. no DELETE FROM pdb_nodes / pdb_edges: a delete removes the statement
#    graph's membership through apoc__graph_delete_node / _edge;
# 3. a read of pdb_nodes / pdb_edges (FROM / JOIN) is a read by ids the
#    caller passed, listed below with its reason; any other read goes
#    through apoc__graph_nodes / apoc__graph_edges, the statement graph's
#    member rows;
# 4. an UPDATE of pdb_nodes / pdb_edges is by ids the caller passed
#    (listed), or restricted to the members (the renames, which must name
#    apoc__graph_nodes / apoc__graph_edges);
# 5. a relationship's ends change in place only where the caller passed
#    the relationship (refactor.to / from / invert);
# 6. the two views exist in the membership layer (015_multigraph_ops.sql),
#    security_invoker, over the SQL scope helpers given no graph
#    (plexaridb._pdb_scope_nodes(NULL), plexaridb._pdb_scope_edges(NULL)),
#    which read the statement's graph as pdb_statement_graph_id() does.
# A listed entry that no longer does what it is listed for fails as stale.
#
# KNOWN LIMITS: a table named in dynamic SQL text is not seen.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob
import re
import sys

# Reads by ids the caller passed: the rows the statement already holds.
BY_ID_READ = {
    "_apoc_atomic_exec": "locks and updates the entity it was given",
    "apoc__crm_node_yield": "renders a node by id",
    "apoc__crm_rel_yield": "renders a relationship by id",
    "apoc__crm_relabel_nodes": "relabels the nodes it was given",
    "apoc__mg_node_json": "renders a node by id",
    "apoc_collapse_nodes": "a virtual node from the ids it was given",
    "apoc_convert_totree": "renders the paths it was given",
    "apoc_create_vnode_from": "a virtual node from the node it was given",
    "apoc_virtual_subgraph": "the nodes it was given; their relationships through the member view",
    "apoc_refactor_normalizeasboolean": "the entities it was given",
}
# Updates by ids the caller passed.
BY_ID_UPDATE = {
    "_apoc_atomic_exec", "apoc__crm_relabel_nodes", "apoc__crm_update_nodes",
    "apoc__crm_update_rels", "apoc__graph_copy_edge", "apoc_refactor_categorize",
    "apoc_refactor_mergenodes", "apoc_refactor_mergerelationships",
    "apoc_refactor_normalizeasboolean", "apoc_refactor_settype",
    "apoc_refactor_to", "apoc_refactor_from", "apoc_refactor_invert",
}
# Updates over the graph's rows, restricted to its members.
MEMBER_UPDATE = {
    "apoc_refactor_rename_label", "apoc_refactor_rename_type",
    "apoc_refactor_rename_nodeproperty", "apoc_refactor_rename_typeproperty",
}
# A relationship's ends changed in place, on the relationship passed.
ENDPOINT_UPDATE = {"apoc_refactor_to", "apoc_refactor_from", "apoc_refactor_invert"}
# Pending: a function still matching in a literal graph, with the reason
# (none now).
PENDING = {}

files = sorted(glob.glob("sql/extension/0*.sql")) + \
    sorted(glob.glob("sql/modules/**/*.sql", recursive=True))
HEAD = re.compile(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:plexaridb\.)?"
                  r"(\"?[A-Za-z_][A-Za-z0-9_]*\"?)\s*\(", re.I)


def statement_end(text, start):
    i, n = start, len(text)
    body = ""
    while i < n:
        c = text[i]
        if text.startswith("--", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
            continue
        if c == "'":
            j = i + 1
            while j < n:
                if text[j] == "'" and text[j + 1:j + 2] == "'":
                    j += 2
                    continue
                if text[j] == "'":
                    break
                j += 1
            i = j + 1
            continue
        m = re.match(r"\$([A-Za-z_]*)\$", text[i:])
        if m:
            tag = m.group(0)
            j = text.find(tag, i + len(tag))
            if j < 0:
                return n, body
            body += text[i + len(tag):j]
            i = j + len(tag)
            continue
        if c == ";":
            return i, body
        i += 1
    return n, body


bad = []
seen = {k: set() for k in ("read", "update", "member", "endpoint", "pending")}
TABLE = r"(pdb_nodes|pdb_edges)\b(?!_)"
for f in files:
    text = open(f).read()
    for m in HEAD.finditer(text):
        name = m.group(1).strip('"').lower()
        if not re.match(r"_?apoc_", name):
            continue
        end, body = statement_end(text, m.end())
        code = re.sub(r"--[^\n]*", " ", body)
        code = re.sub(r"'(?:[^']|'')*'", "''", code)
        where = f"{f}:{text.count(chr(10), 0, m.start()) + 1}: {name}"
        literal = re.search(r"\bpdb_(?:node|edge)_in_graph_id\s*\([^()]*,\s*\d+\s*\)", code)
        if literal:
            if name in PENDING:
                seen["pending"].add(name)
            else:
                bad.append(f"{where}: names a literal graph ({literal.group(0)}); use "
                           "pdb_statement_graph_id()")
        if re.search(r"\bINSERT\s+INTO\s+" + TABLE, code) and \
                "pdb_statement_graph_id(" not in code:
            bad.append(f"{where}: inserts into a graph table without pdb_statement_graph_id()")
        if re.search(r"\bDELETE\s+FROM\s+" + TABLE, code):
            bad.append(f"{where}: deletes a graph row outright; remove the statement graph's "
                       "membership (apoc__graph_delete_node / apoc__graph_delete_edge)")
        reads = re.findall(r"(?<!DELETE )\b(?:FROM|JOIN)\s+" + TABLE, code)
        if reads and name not in PENDING:
            if name in BY_ID_READ:
                seen["read"].add(name)
            else:
                bad.append(f"{where}: reads {sorted(set(reads))} directly; read the statement "
                           "graph's members (apoc__graph_nodes / apoc__graph_edges), or list it "
                           "as a read by the caller's ids")
        if re.search(r"\bUPDATE\s+" + TABLE, code):
            if name in MEMBER_UPDATE:
                seen["member"].add(name)
                if not re.search(r"\bapoc__graph_(nodes|edges)\b", code):
                    bad.append(f"{where}: a rename over the graph's rows must restrict to its "
                               "members (apoc__graph_nodes / apoc__graph_edges)")
            elif name in BY_ID_UPDATE:
                seen["update"].add(name)
            else:
                bad.append(f"{where}: updates a graph table; by the caller's ids (list it), or "
                           "restricted to the statement graph's members")
        if re.search(r"\bUPDATE\s+pdb_edges\b(?!_)[^;]*\bSET\b[^;]*\b(from_node|to_node)\s*=", code, re.S):
            if name in ENDPOINT_UPDATE:
                seen["endpoint"].add(name)
            else:
                bad.append(f"{where}: changes a relationship's ends in place; re-create it in the "
                           "statement's graph (apoc__graph_copy_edge) and remove the old one there")

for label, listed in (("read", BY_ID_READ), ("update", BY_ID_UPDATE), ("member", MEMBER_UPDATE),
                      ("endpoint", ENDPOINT_UPDATE), ("pending", PENDING)):
    for k in sorted(set(listed) - seen[label]):
        bad.append(f"scripts/check-apoc-graph.sh: {k} is listed ({label}) but no longer does that "
                   "(stale entry)")

for f in ("sql/extension/015_multigraph_ops.sql",):
    t = open(f).read()
    for view, helper in (("apoc__graph_nodes", "plexaridb._pdb_scope_nodes(NULL)"),
                         ("apoc__graph_edges", "plexaridb._pdb_scope_edges(NULL)")):
        m = re.search(r"CREATE\s+OR\s+REPLACE\s+VIEW\s+" + view + r"\b(.*?);", t, re.S)
        if not m or helper not in m.group(1) or "security_invoker" not in m.group(1):
            bad.append(f"{f}: {view} must be a security_invoker view over {helper}, "
                       "the statement graph's rows")

if bad:
    print("check-apoc-graph: an APOC procedure acts outside the statement's graph:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-apoc-graph: OK")
PY
