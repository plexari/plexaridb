#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-write-labels-types.sh -- a Cypher write never leaves a node or
# relationship outside the statement's label or type list, and DETACH
# DELETE never removes a relationship the statement cannot see.
#
# THE CLASS
#
# A scoping setting that filters what a statement reads, and not what it
# writes, lets a CREATE under plexaridb.allowed_labels write a node with a
# hidden label, or with none, and a REMOVE take a node's last allowed
# label away; under allowed_edge_types it lets a CREATE write a
# relationship of a hidden type, and a MERGE of one, unable to match what
# it wrote, write another on every run.  A DETACH DELETE must not remove
# the relationships of a node the statement cannot see.  And a
# relationship type's id registered inside the insert that uses it is
# invisible to row security's type policy, which checks the insert's
# RETURNING, so it is registered in a statement of its own.
#
# THE RULE (src/query/cypher/cypher_exec_mutate.c, src/engine/storage/plexaridb.c)
#
# 1. apply_create_node_to_rs calls mutate_require_labels before its insert
#    (create_node_insert_row), and apply_create_node_batch before its
#    statement's (create_node_batch_insert); the chain of CREATE clauses is
#    unrolled into calls of the first, so the check is in it, not at a
#    dispatch.
# 2. apply_create_edge_to_rs calls mutate_require_type, then resolves the
#    type with mutate_edge_type_id, before its insert.
# 3. exec_merge_node calls mutate_require_type before merge_lock_rows, and
#    mutate_require_labels before cypher_merge_creating on its node create
#    branch -- after the match, so a pattern naming a hidden label still
#    matches a node that also carries an allowed one.
# 4. merge_relationship_row resolves the type with mutate_edge_type_id
#    before its insert.
# 5. exec_remove_labels returns the label overlap computed in SQL
#    (cypher_scope_labels_admit_sql), never a parse of the labels as text.
# 6. exec_delete refuses a DETACH DELETE beside a hidden relationship
#    between the incident-edge lock and the DETACH arm.
# 7. No insert in either file registers a type inline: pdb_edge_type_id(
#    appears only in its own statement ("SELECT pdb_edge_type_id($1)").
#
# KNOWN LIMITS: the order of calls is read from the text.  The predicates
# and the graph membership of what a write produces are not checked here.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - "$@" <<'PY'
import os
import re
import sys

root = sys.argv[1] if len(sys.argv) > 1 else "."
MUT = os.path.join(root, "src/query/cypher/cypher_exec_mutate.c")
PDB = os.path.join(root, "src/engine/storage/plexaridb.c")


def strip(src):
    """Comments to spaces; string literals kept (rule 7 reads them)."""
    out, i, n = list(src), 0, len(src)
    while i < n:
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
        elif src[i] == '"':
            j = i + 1
            while j < n and src[j] != '"':
                j += 2 if src[j] == "\\" else 1
            i = j + 1
        else:
            i += 1
    return "".join(out)


def body(t, name):
    m = re.search(r"^" + re.escape(name) + r"\s*\([^;{]*\)\s*\{", t, re.M)
    if m is None:
        return None
    i, depth = m.end() - 1, 0
    for j in range(i, len(t)):
        if t[j] == "{":
            depth += 1
        elif t[j] == "}":
            depth -= 1
            if depth == 0:
                return t[i:j + 1]
    return None


bad = []
mut = strip(open(MUT).read())
pdb = strip(open(PDB).read())


def at(b, pat):
    m = re.search(pat, b)
    return m.start() if m else -1


def order(fn, b, first, then, what):
    if b is None:
        bad.append(f"  {fn}: not found")
        return
    a, c = at(b, first), at(b, then)
    if a < 0 or c < 0 or a > c:
        bad.append(f"  {fn}: {what}")


b = body(mut, "apply_create_node_to_rs")
order("apply_create_node_to_rs", b, r"\bmutate_require_labels\s*\(",
      r"\bcreate_node_insert_row\s*\(", "does not check the labels before its insert")
b = body(mut, "apply_create_node_batch")
order("apply_create_node_batch", b, r"\bmutate_require_labels\s*\(",
      r"\bcreate_node_batch_insert\s*\(", "does not check the labels before its insert")
b = body(mut, "apply_create_edge_to_rs")
order("apply_create_edge_to_rs", b, r"\bmutate_require_type\s*\(",
      r"\bmutate_edge_type_id\s*\(", "does not check the type before resolving it")
order("apply_create_edge_to_rs", b, r"\bmutate_edge_type_id\s*\(",
      r"\bcypher_edge_insert\s*\(", "does not resolve the type before its insert")
b = body(mut, "apply_create_edge_batch")
order("apply_create_edge_batch", b, r"\bmutate_require_type\s*\(",
      r"\bmutate_edge_type_id\s*\(", "does not check the type before resolving it")
order("apply_create_edge_batch", b, r"\bmutate_edge_type_id\s*\(",
      r"\bcreate_edge_batch_insert\s*\(", "does not resolve the type before its insert")
b = body(mut, "exec_merge_node")
order("exec_merge_node", b, r"\bmutate_require_type\s*\(",
      r"\bmerge_lock_rows\s*\(", "does not check the relationship type before its locks")
order("exec_merge_node", b, r"\bmutate_require_labels\s*\(",
      r"\bcypher_merge_creating\s*\(", "does not check the labels on its create branch")
if b is not None:
    # The label check follows the match: on the create branch, not ahead
    # of the lookup.
    order("exec_merge_node", b, r"\bmatch_jbs\s*\[", r"\bmutate_require_labels\s*\(",
          "checks the labels before the match (a hidden-label pattern must still match)")
b = body(mut, "merge_relationship_row")
order("merge_relationship_row", b, r"\bmutate_edge_type_id\s*\(",
      r"\bcypher_edge_insert\s*\(", "does not resolve the type before its insert")
b = body(mut, "exec_remove_labels")
if b is None or not re.search(r"\bcypher_scope_labels_admit_sql\s*\(", b):
    bad.append("  exec_remove_labels: does not return the label overlap computed in SQL")
b = body(mut, "exec_delete")
if b is None:
    bad.append("  exec_delete: not found")
else:
    lock = at(b, r"ORDER BY t\.edge_id FOR UPDATE")
    probe = at(b, r"DETACH DELETE would delete a relationship the statement cannot see")
    arm = -1
    if probe >= 0:
        m = re.compile(r"if\s*\(\s*del->detach\s*\)").search(b, probe)
        arm = m.start() if m else -1
    if lock < 0 or probe < 0 or arm < 0 or not (lock < probe < arm):
        bad.append("  exec_delete: no hidden-relationship refusal between the incident-edge "
                   "lock and the DETACH arm")
for path, t in ((MUT, mut), (PDB, pdb)):
    for m in re.finditer(r"pdb_edge_type_id\(", t):
        line = t[t.rfind("\n", 0, m.start()) + 1:t.find("\n", m.start())]
        if "SELECT pdb_edge_type_id($1)" in line:
            continue
        bad.append(f"  {os.path.relpath(path, root)}:{t.count(chr(10), 0, m.start()) + 1}: "
                   "a relationship type registered inside an insert")

if bad:
    print("check-write-labels-types:")
    print("\n".join(bad))
    sys.exit(1)
print("check-write-labels-types: writes check labels and types before writing, "
      "type ids are resolved first, REMOVE tests the overlap in SQL, DETACH refuses "
      "beside a hidden relationship")
PY
