#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-reapply-cost.sh -- the statements the extension SQL and the runtime
# modules execute when applied do no work proportional to the graph.
#
# THE CLASS
#
# The extension bundle and the modules are applied at CREATE EXTENSION and
# re-applied over a live, loaded database: each scripts/migrate-*-tam.sh
# swap re-applies both, and the LDBC loader runs three swaps.  A top-level
# statement that reads the graph runs again each time: a store build in
# the bundle rebuilds the whole store after every swap, and a sequence
# reset that takes MAX() over the graph tables reads every node and edge.
#
# THE RULE
#
# In sql/extension/[0-9]*.sql and sql/modules/**/*.sql, a statement that
# runs at apply time (outside a CREATE FUNCTION/PROCEDURE body; a DO block
# runs) does not
#   - take MAX(node_id|edge_id) over pdb_nodes, pdb_edges_topology or
#     pdb_edges except in a CASE on _pdb_rel_is_store_backed(...), whose
#     store branch asks the store (pdb_store_max_node_id/edge_id);
#   - call pdb_graph_store_build() or pdb_count_store_rebuild() unless the
#     same statement tests pdb_graph_store_health() (build only with no base).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

git ls-files 'sql/extension/[0-9]*.sql' 'sql/modules/*.sql' 'sql/modules/**/*.sql' | python3 -c '
import re, sys

MAXSCAN = re.compile(r"MAX\s*\(\s*(node_id|edge_id)\s*\)\s+FROM\s+(plexaridb\.)?(pdb_nodes|pdb_edges_topology|pdb_edges)\b", re.I)
BUILD = re.compile(r"\b(SELECT|PERFORM)\b[^;]{0,200}?\b(pdb_graph_store_build|pdb_count_store_rebuild)\s*\(", re.I)
DOLLAR = re.compile(r"\$([A-Za-z_]*)\$")

def statements(text):
    """Top-level statements as (start line, text, is_function_definition);
    a dollar-quoted body is part of its statement."""
    out, buf, start, i, n, line = [], [], 1, 0, len(text), 1
    while i < n:
        c = text[i]
        if c == "-" and text.startswith("--", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            i = j
            continue
        if c == "\x27":
            j = i + 1
            while j < n:
                if text[j] == "\x27":
                    if j + 1 < n and text[j + 1] == "\x27":
                        j += 2
                        continue
                    break
                j += 1
            buf.append("\x27\x27"); line += text[i:j + 1].count("\n"); i = j + 1  # a literal is text, not a call
            continue
        m = DOLLAR.match(text, i)
        if m:
            tag = m.group(0)
            j = text.find(tag, m.end())
            j = n if j < 0 else j + len(tag)
            buf.append(text[i:j]); line += text[i:j].count("\n"); i = j
            continue
        if c == ";":
            s = "".join(buf).strip()
            if s:
                out.append((start, s))
            buf = []; i += 1
            start = line
            continue
        if c == "\n":
            line += 1
            if not "".join(buf).strip():
                start = line
        buf.append(c); i += 1
    return out

bad = []
for path in sys.stdin.read().split():
    text = open(path).read()
    for ln, s in statements(text):
        head = re.sub(r"\s+", " ", s[:200]).upper()
        if re.match(r"CREATE (OR REPLACE )?(FUNCTION|PROCEDURE)\b", head):
            continue
        for m in MAXSCAN.finditer(s):
            before = s[max(0, m.start() - 400):m.start()]
            if "_pdb_rel_is_store_backed" not in before:
                bad.append(f"{path}:{ln}: MAX() over {m.group(3)} at apply time; ask the store when it is store-backed (CASE WHEN _pdb_rel_is_store_backed(...) THEN pdb_store_max_*_id())")
        if BUILD.search(s) and "pdb_graph_store_health" not in s:
            bad.append(f"{path}:{ln}: a store build or count rebuild at apply time; build only when pdb_graph_store_health() reports no base")
if bad:
    print("check-reapply-cost: FAIL -- applying the extension or a module re-reads the graph (see the header):")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-reapply-cost: PASS")
'
