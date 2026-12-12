#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-node-id-allocation.sh -- SQL takes node and edge ids from their
# sequences, and the batch upserts merge as MERGE does.
#
# THE CLASS
#
# A function that gives a new node the id COALESCE(MAX(node_id), 0) + 1
# hands two concurrent calls the same id, and that id collides with the
# ones pdb_node_id_seq hands every other writer.  A function that numbers
# its nodes from MAX(node_id) and later finds them again as "the ids above
# it" also finds a concurrent writer's nodes in that range, and a cleanup
# that deletes them deletes the other writer's nodes too.  An upsert that
# matches the key by its text (properties ->> key) lets an upsert of 1
# overwrite the node whose key is the string "1"; one that writes graph 1
# ignores the current graph; and one that takes no lock lets two
# concurrent calls create two nodes.
#
# THE RULE
#
# 1. In the SQL the extension installs (sql/extension/0*.sql and
#    sql/modules/**/*.sql), MAX(node_id) and MAX(edge_id) appear only
#    inside a setval(...) call: re-syncing a sequence is their one use.
# 2. pdb_merge_upsert and pdb_merge_upsert_changed run through
#    _pdb_merge_upsert, whose body takes MERGE's lock
#    (pdb_merge_lock_node) before its match, matches among the statement
#    graph's members (apoc__graph_nodes) by jsonb equality of the key
#    (no ->> on it), takes the lock's creating check before it inserts,
#    and inserts through apoc__crm_insert_node (an id from the sequence,
#    in the statement's graph).
# 3. In Cypher's executor (src/query/cypher/*.c) a node id is never drawn
#    from its sequence in SQL: cypher_node_insert, one node's insert, and
#    a CREATE's or MERGE's batch of many rows draw it with
#    pdb_tam_next_node_ids() in C, which passes over every id a node holds
#    as the insert's own check finds it.  A nextval guarded by WHERE NOT
#    EXISTS over pdb_nodes, in a plan the backend keeps, would be planned
#    while the table is small as a scan of it, and then every node created
#    would read every node added since the store's last build.  A
#    relationship id is never drawn from the sequence there either: it
#    comes from pdb_tam_next_edge_id(), which passes over every id a live
#    relationship holds, including one committed after the statement's
#    snapshot.  A NOT EXISTS under that snapshot misses such an id, and the
#    insert that collides with it loses the relationship;
#    check-edge-id-draw.sh holds the rest of the tree to the same draw.  No
#    caller tests for SPI_OK_INSERT_RETURNING: the relationship inserts are
#    a SELECT over the insert's CTE (common table expression) and answer
#    SPI_OK_SELECT, so that test would turn the retry into an error.  The
#    one exception is the node batch's run
#    (create_node_batch_statement_run), whose statement is a plain INSERT
#    ... RETURNING with no CTE (no rule could apply to a CTE's insert): it
#    tests SPI_OK_INSERT_RETURNING, and only while
#    create_node_batch_statement builds no WITH.
#    This rule also covers every other C file under src/: none draws a node
#    id from the sequence but pdb_tam_next_node_ids in graph_tam.c.
# 4. The installed SQL draws a node id with pdb_next_node_id(), never
#    nextval on pdb_node_id_seq (in dynamic SQL too): an id given explicitly
#    (pdb_create_node(1, ...)) does not move the sequence, and a later draw
#    that does not pass over it collides with that node.
#
# The last definition of a function in install order is the one checked.
# A function that reads MAX(...) as a value and allocates nothing from it
# is listed in READS below with its reason; an entry the sources no longer
# produce fails the check.
#
# KNOWN LIMITS: an id computed from MAX under another name (a variable read
# from a view, max() over a subquery's column) is not followed; rule 2
# reads the order of the calls in the text.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - "$@" <<'PY'
import glob
import os
import re
import sys

root = sys.argv[1] if len(sys.argv) > 1 else "."

# Functions whose MAX(node_id) / MAX(edge_id) is a read, not an id.
READS = {
}
files = sorted(glob.glob(os.path.join(root, "sql/extension/0*.sql"))) + \
    sorted(glob.glob(os.path.join(root, "sql/modules/**/*.sql"), recursive=True))


def code_only(t):
    """Comments and single-quoted literals to spaces; offsets kept.
    Dollar-quoted bodies are code here: their own comments and literals
    are blanked the same way."""
    out, i, n = list(t), 0, len(t)
    while i < n:
        if t.startswith("--", i):
            j = t.find("\n", i)
            j = n if j < 0 else j
            for k in range(i, j):
                out[k] = " "
            i = j
        elif t.startswith("/*", i):
            j = t.find("*/", i + 2)
            j = n if j < 0 else j + 2
            for k in range(i, j):
                if out[k] != "\n":
                    out[k] = " "
            i = j
        elif t[i] == "'":
            j = i + 1
            while j < n:
                if t[j] == "'" and t[j + 1:j + 2] == "'":
                    j += 2
                    continue
                if t[j] == "'":
                    break
                j += 1
            for k in range(i + 1, min(j, n)):
                if out[k] != "\n":
                    out[k] = " "
            i = j + 1
        else:
            i += 1
    return "".join(out)


def paren_end(t, i):
    """t[i] == '('; the index just past its partner."""
    depth = 0
    for j in range(i, len(t)):
        if t[j] == "(":
            depth += 1
        elif t[j] == ")":
            depth -= 1
            if depth == 0:
                return j + 1
    return len(t)


bad = []
bodies = {}
reads_seen = set()
for f in files:
    raw = open(f).read()
    t = code_only(raw)
    rel = os.path.relpath(f, root)

    # Rule 1.
    spans = []
    for m in re.finditer(r"\bsetval\s*\(", t, re.I):
        spans.append((m.start(), paren_end(t, m.end() - 1)))
    heads = [(m.start(), m.group(1).lower()) for m in
             re.finditer(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:plexaridb\.)?(\w+)\s*\(",
                         t, re.I)]
    for m in re.finditer(r"\bmax\s*\(\s*(?:\w+\s*\.\s*)?(node_id|edge_id)\s*\)", t, re.I):
        if any(a <= m.start() < b for a, b in spans):
            continue
        owner = [h for h in heads if h[0] < m.start()]
        fn = owner[-1][1] if owner else None
        if fn in READS:
            reads_seen.add(fn)
            continue
        line = t.count("\n", 0, m.start()) + 1
        bad.append(f"  {rel}:{line}: MAX({m.group(1)}) outside setval()"
                   f"{' in ' + fn if fn else ''}: take ids from pdb_node_id_seq / "
                   f"pdb_edge_id_seq")

    # Rule 4: a node id is drawn through pdb_next_node_id(), in dynamic SQL
    # too (so the literals are read, the comments are not).
    nocomment = re.sub(r"--[^\n]*", lambda c: " " * len(c.group(0)), raw)
    for m in re.finditer(r"nextval\s*\(\s*'{1,2}(?:plexaridb\.)?pdb_node_id_seq'{1,2}", nocomment, re.I):
        line = nocomment.count("\n", 0, m.start()) + 1
        bad.append(f"  {rel}:{line}: nextval on pdb_node_id_seq: draw a node id with "
                   "pdb_next_node_id(), which passes over an id an explicit-id insert holds")

    # The bodies rule 2 reads (last definition wins).
    for m in re.finditer(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:plexaridb\.)?"
                         r"(_?pdb_merge_upsert\w*)\s*\(", t, re.I):
        start = raw.find("$$", m.end())
        end = raw.find("$$", start + 2)
        if start < 0 or end < 0:
            bad.append(f"  {rel}: {m.group(1)}: no $$ body this check can read")
            continue
        bodies[m.group(1).lower()] = (rel, code_only(raw[start + 2:end]))

for fn in sorted(set(READS) - reads_seen):
    bad.append(f"  READS lists {fn}, which no longer reads MAX(node_id) / MAX(edge_id)")

# Rule 2.
for name in ("pdb_merge_upsert", "pdb_merge_upsert_changed"):
    if name not in bodies:
        bad.append(f"  {name}: not defined under sql/")
    elif not re.search(r"\b_pdb_merge_upsert\s*\(", bodies[name][1]):
        bad.append(f"  {bodies[name][0]}: {name} does not run through _pdb_merge_upsert")
if "_pdb_merge_upsert" not in bodies:
    bad.append("  _pdb_merge_upsert: not defined under sql/")
else:
    rel, b = bodies["_pdb_merge_upsert"]

    def at(pat):
        m = re.search(pat, b)
        return m.start() if m else -1

    lock = at(r"\bpdb_merge_lock_node\s*\(")
    match = at(r"\bapoc__graph_nodes\b")
    creating = at(r"\bpdb_merge_lock_node\s*\([^;]*,\s*true\s*\)")
    insert = at(r"\bapoc__crm_insert_node\s*\(")
    if lock < 0 or match < 0 or lock > match:
        bad.append(f"  {rel}: _pdb_merge_upsert does not take MERGE's lock before its match "
                   "among apoc__graph_nodes")
    if insert < 0:
        bad.append(f"  {rel}: _pdb_merge_upsert does not insert through apoc__crm_insert_node")
    elif creating < 0 or creating > insert:
        bad.append(f"  {rel}: _pdb_merge_upsert does not take the lock's creating check "
                   "before its insert")
    if re.search(r"->>\s*p_key_prop\b", b):
        bad.append(f"  {rel}: _pdb_merge_upsert compares the key by its text (->>)")
    if re.search(r"\bINSERT\s+INTO\s+(?:plexaridb\.)?pdb_nodes\b", b, re.I):
        bad.append(f"  {rel}: _pdb_merge_upsert inserts into pdb_nodes itself")

# Rule 3.
def strip_c(src):
    """C comments to spaces; offsets and string literals kept."""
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


def c_body(t, name):
    m = re.search(r"^" + re.escape(name) + r"\s*\([^;{]*\)\s*\{", t, re.M)
    if m is None:
        return None, -1
    i, depth = m.end() - 1, 0
    for j in range(i, len(t)):
        if t[j] == "{":
            depth += 1
        elif t[j] == "}":
            depth -= 1
            if depth == 0:
                return t[i:j + 1], i
    return None, -1


GUARDS = {
    "cypher_node_insert": (None, "pdb_tam_next_node_ids(&id, 1)"),
}
# A function that runs a plain INSERT ... RETURNING and may test for its
# SPI answer, with the function that builds that statement.
INSERT_RETURNING = {
    "create_node_batch_statement_run": "create_node_batch_statement",
}
found = {}
for f in sorted(glob.glob(os.path.join(root, "src/query/cypher/*.c"))):
    t = strip_c(open(f).read())
    rel = os.path.relpath(f, root)
    spans = {}
    for name in GUARDS:
        b, at = c_body(t, name)
        if b is not None:
            spans[name] = (at, at + len(b))
            found[name] = (rel, re.sub(r'"\s*"', "", b))
    for m in re.finditer(r"nextval\('(pdb_node_id_seq|pdb_edge_id_seq)'\)", t):
        line = t.count("\n", 0, m.start()) + 1
        if m.group(1) == "pdb_edge_id_seq":
            bad.append(f"  {rel}:{line}: a relationship id drawn from pdb_edge_id_seq; "
                       "draw it with pdb_tam_next_edge_id()")
            continue
        bad.append(f"  {rel}:{line}: an id drawn from {m.group(1)} in SQL; "
                   "draw it with pdb_tam_next_node_ids()")
    allowed = []
    for runner, stmt in INSERT_RETURNING.items():
        rb, rat = c_body(t, runner)
        sb, _ = c_body(t, stmt)
        if rb is None:
            continue
        if sb is None or re.search(r'"\s*WITH\b', sb) or \
                not re.search(r'"\s*INSERT\s+INTO\b', sb):
            line = t.count("\n", 0, rat) + 1
            bad.append(f"  {rel}:{line}: {runner} may test SPI_OK_INSERT_RETURNING only "
                       f"while {stmt} builds a plain INSERT ... RETURNING, no WITH")
            continue
        allowed.append((rat, rat + len(rb)))
    for m in re.finditer(r"\bSPI_OK_INSERT_RETURNING\b", t):
        if any(a <= m.start() < b for a, b in allowed):
            continue
        line = t.count("\n", 0, m.start()) + 1
        bad.append(f"  {rel}:{line}: SPI_OK_INSERT_RETURNING tested: the insert helpers "
                   "answer SPI_OK_SELECT, or no row on a collision")
# Rule 3, beyond the executor: no C file under src/ draws a node id from the
# sequence but pdb_tam_next_node_ids (graph_tam.c, which opens the sequence by
# pdb_relid): not nextval in its SQL, not the sequence's name handed to a
# helper that calls nextval.  The sequence hands each session a block, so a
# draw that does not pass over held ids can take one a re-sync left ahead.
for f in sorted(glob.glob(os.path.join(root, "src/**/*.c"), recursive=True)):
    rel = os.path.relpath(f, root)
    t = strip_c(open(f).read())
    for m in re.finditer(r"nextval\s*\(\s*'{1,2}(?:plexaridb\.)?pdb_node_id_seq'{1,2}", t):
        if rel.startswith("src/query/cypher/"):
            continue            # reported above
        line = t.count("\n", 0, m.start()) + 1
        bad.append(f"  {rel}:{line}: a node id drawn from pdb_node_id_seq in SQL; "
                   "draw it with pdb_tam_next_node_ids() or pdb_next_node_id()")
    for m in re.finditer(r'(\w+)\s*\(\s*"pdb_node_id_seq"', t):
        if m.group(1) == "pdb_relid" and rel == "src/engine/tam/graph_tam.c":
            continue
        line = t.count("\n", 0, m.start()) + 1
        bad.append(f"  {rel}:{line}: the node id sequence handed to {m.group(1)}(); "
                   "draw node ids with pdb_tam_next_node_ids()")
for name, (seq, guard) in GUARDS.items():
    if name not in found:
        bad.append(f"  {name}: not found under src/query/cypher/")
    elif guard not in re.sub(r"\s+", " ", found[name][1]):
        bad.append(f"  {found[name][0]}: {name} does not draw its id with "
                   f"\"{guard}\"")

if bad:
    print("check-node-id-allocation:")
    print("\n".join(bad))
    sys.exit(1)
print("check-node-id-allocation: ids come from the sequences; the upserts merge under "
      "MERGE's lock, by equality, in the statement's graph; Cypher's inserts draw "
      "their ids past every held one")
PY
