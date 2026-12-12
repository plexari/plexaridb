#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-delete-membership.sh -- a delete takes out only a row that was a
# member of the graph it deletes from.
#
# THE CLASS
#
# A delete in a graph removes the row's membership of that graph, and the
# row itself is collected when no graph holds it any more.  The collection
# asks only "is the row in no graph now?", which is also true of a row that
# was in no graph before the delete.  So a delete handed an id that was not
# a member (Cypher's `WITH {_id: ...} AS m DELETE m`, or a SQL helper given
# any id) removed nothing and then collected the row anyway, or a direct
# DELETE of the row skipped the membership question altogether.
#
# THE RULE
#
#   1. The collection primitives pdb_scope_gc_node and pdb_scope_gc_edge
#      (sql/extension/015_multigraph_ops.sql) refuse, before any DELETE,
#      an id the transaction's delete did not prove departed
#      (_pdb_departure_collectable), and that function answers from the
#      proof alone (pdb_departure_collectable in plexaridb.c reads the
#      entry's proven mark).
#   2. Every C function in src/ whose SPI text calls a collection
#      primitive calls pdb_departure_prove for the same relation before it.  The proof is made
#      only after the row's own membership removal changed a row; the
#      regress differential below holds the "only after" part.
#   3. Every DELETE of node or relationship rows written in src/ (pdb_nodes,
#      pdb_edges_topology, the pdb_edges view) is listed in SITES below with
#      the membership guard its text must carry, or with why it is no
#      delete in a graph (a whole graph dropped, a sync's own rows).  A new
#      site, a site moved to another function, or a guard dropped from the
#      text fails until it is listed or put back.
#   4. Every SQL function in sql/extension/ that collects through
#      _pdb_membership_remove (its last argument true) is named in the
#      delete differential of test/sql/plexaridb_membership_bit.sql, which
#      compares every delete entry point with the scoped MATCH ... DELETE.
#
# Exit 0 when clean, 1 with the findings otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import os, re, subprocess, sys

findings = []

# ---- 3. the raw deletes in src/ -----------------------------------------
# (path, function) -> (how many such DELETEs it writes, the guard each one's
# text must match or None, why)
GUARD_MEMBER = r"\bAND\s+in_default\b"
SITES = {
    ("src/query/cypher/cypher_exec_mutate.c", "exec_delete"):
        (3, GUARD_MEMBER,
         "the single-graph shortcuts of Cypher DELETE: a relationship, DETACH's incident "
         "relationships, and a node, each only while in the default graph"),
    ("src/engine/storage/plexaridb.c", "pdb_drop_graph"):
        (2, None, "dropping the graph the caller named takes every row written in it"),
    ("src/engine/generators/graph_generators.c", "clear_graph"):
        (2, None, "a generator empties the current graph before it writes a synthetic one"),
    ("src/engine/storage/mapped_graph_register.c", "vgraph_create_internal"):
        (2, None, "a synced graph's refresh deletes the rows of source rows that are gone, "
                  "and the relationships that name them"),
    ("src/engine/storage/mapped_graph_register.c", "vgraph_add_relation_internal"):
        (1, None, "a synced graph's relation rebuild deletes that graph's edges of the type it "
                  "rebuilds"),
    ("src/engine/csr/graph_store.c", "graph_store_truncate_trigger"):
        (1, None, "the text of an error's hint, not a statement"),
}
# Anywhere in a joined run of literals, in any case: a statement's start, a
# CTE's body, a second statement after a semicolon, a quoted name.
DELETE_RE = re.compile(r'\bDELETE\s+FROM\s+(?:ONLY\s+)?(?:"?plexaridb"?\.)?"?'
                       r'(pdb_nodes|pdb_edges_topology|pdb_edges)\b', re.I)
HEAD = re.compile(r"^(?:[A-Za-z_][A-Za-z0-9_ \*]*\s+\**)?([A-Za-z_][A-Za-z0-9_]*)\s*\(")


def blank_comments(text):
    """Comments replaced by spaces, keeping offsets and string literals."""
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == '"' or c == "'":
            j = i + 1
            while j < n and text[j] != c:
                j += 2 if text[j] == "\\" else 1
            out.append(text[i:j + 1])
            i = j + 1
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", text[i:j]))
            i = j
        elif text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        else:
            out.append(c)
            i += 1
    return "".join(out)


def literal_runs(text):
    """(start offset, joined text) of every run of adjacent C string
    literals, skipping character constants such as '"'."""
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == "'":
            j = i + 1
            while j < n and text[j] != "'":
                j += 2 if text[j] == "\\" else 1
            i = j + 1
        elif c == '"':
            run = literal_run(text, i)
            j = i
            while j < n and text[j] == '"':
                k = j + 1
                while k < n and text[k] != '"':
                    k += 2 if text[k] == "\\" else 1
                j = k + 1
                while j < n and text[j] in " \t\r\n":
                    j += 1
            yield i, run
            i = j
        else:
            i += 1


def literal_run(text, start):
    """The C string literals from the one opening at start, joined as the
    compiler joins adjacent literals."""
    parts = []
    i, n = start, len(text)
    while i < n and text[i] == '"':
        j = i + 1
        while j < n and text[j] != '"':
            j += 2 if text[j] == "\\" else 1
        parts.append(text[i + 1:j])
        i = j + 1
        while i < n and text[i] in " \t\r\n":
            i += 1
    return "".join(parts)


def function_spans(text):
    """(name, start offset, end offset) of each top-level function: a line
    opening with its declarator, a body from a column-0 '{' to the next
    column-0 '}'."""
    spans = []
    lines = text.split("\n")
    offs = [0]
    for ln in lines:
        offs.append(offs[-1] + len(ln) + 1)
    i = 0
    while i < len(lines):
        m = HEAD.match(lines[i])
        if m and not lines[i].startswith((" ", "\t", "#")):
            j = i
            while j < len(lines) and not lines[j].startswith("{") and not lines[j].rstrip().endswith(";"):
                j += 1
            if j < len(lines) and lines[j].startswith("{"):
                k = j + 1
                while k < len(lines) and not lines[k].startswith("}"):
                    k += 1
                spans.append((m.group(1), offs[i], offs[min(k + 1, len(lines))]))
                i = k + 1
                continue
        i += 1
    return spans


def enclosing(spans, off):
    for name, a, b in spans:
        if a <= off < b:
            return name
    return "(file scope)"


tracked = subprocess.run(["git", "ls-files", "src"], capture_output=True, text=True).stdout.split()
seen = {}
for path in tracked:
    if not path.endswith((".c", ".h")):
        continue
    text = blank_comments(open(path, encoding="utf-8", errors="replace").read())
    spans = None
    for start, run in literal_runs(text):
        for m in DELETE_RE.finditer(run):
            if spans is None:
                spans = function_spans(text)
            fn = enclosing(spans, start)
            line = text.count("\n", 0, start) + 1
            stmt = run[m.start():]
            key = (path, fn)
            seen[key] = seen.get(key, 0) + 1
            if key not in SITES:
                findings.append("%s:%d: %s deletes %s rows directly and is not listed in SITES "
                                "with its membership guard" % (path, line, fn, m.group(1)))
                continue
            guard = SITES[key][1]
            if guard is not None and not re.search(guard, stmt):
                findings.append("%s:%d: %s's DELETE FROM %s has no membership guard (%s): %s"
                                % (path, line, fn, m.group(1), guard, stmt.strip()))
for key, (count, _, _) in SITES.items():
    got = seen.get(key, 0)
    if got != count:
        findings.append("SITES lists %d DELETE(s) of node or relationship rows in %s %s; "
                        "the text has %d" % (count, key[0], key[1], got))

# ---- 1. the collection primitives refuse an unproven id ------------------
OPS = "sql/extension/015_multigraph_ops.sql"
ops = open(OPS, encoding="utf-8").read()
for fn, table, arg in (("pdb_scope_gc_node", "pdb_nodes", "p_node_id"),
                       ("pdb_scope_gc_edge", "pdb_edges_topology", "p_edge_id")):
    defs = list(re.finditer(r"CREATE\s+OR\s+REPLACE\s+FUNCTION\s+%s\s*\(.*?\$\$(.*?)\$\$" % fn,
                            ops, re.S))
    if len(defs) != 1:
        findings.append("%s: %s is defined %d times, not once" % (OPS, fn, len(defs)))
        continue
    body = re.sub(r"--[^\n]*", "", defs[0].group(1))
    refusal = re.search(r"\bIF\s+NOT\s+_pdb_departure_collectable\s*\(\s*'%s'::regclass\s*,\s*%s\s*\)"
                        r"\s+THEN\s+RAISE\s+EXCEPTION\b" % (table, arg), body)
    first_delete = re.search(r"\bDELETE\b", body)
    if refusal is None or (first_delete is not None and first_delete.start() < refusal.start()):
        findings.append("%s: %s collects without first refusing an id the delete did not "
                        "prove departed (_pdb_departure_collectable('%s'::regclass, %s))"
                        % (OPS, fn, table, arg))

core = open("src/engine/storage/plexaridb.c", encoding="utf-8").read()
m = re.search(r"\npdb_departure_collectable\(PG_FUNCTION_ARGS\)\n\{(.*?)\n\}", core, re.S)
if m is None or not re.search(r"PG_RETURN_BOOL\(\s*e\s*!=\s*NULL\s*&&\s*e->proven\s*\)", m.group(1)):
    findings.append("src/engine/storage/plexaridb.c: pdb_departure_collectable does not answer "
                    "from the entry's proven mark")

# ---- 2. a C collection call comes after the proof ------------------------
GC_CALL = re.compile(r'pdb_scope_gc_(node|edge)\s*\(')
for path in tracked:
    if not path.endswith(".c"):
        continue
    text = blank_comments(open(path, encoding="utf-8", errors="replace").read())
    if not GC_CALL.search(text):
        continue
    spans = function_spans(text)
    for name, a, b in spans:
        body = text[a:b]
        for g in GC_CALL.finditer(body):
            # only the calls inside a string literal: SQL the function runs
            if body.count('"', 0, g.start()) % 2 == 0:
                continue
            # the proof of the same relation: the node table for a node, the
            # topology for a relationship (by its name or the variable
            # _pdb_membership_remove keeps it in)
            rel = (r'"pdb_nodes"|\bnodes_rel\b' if g.group(1) == "node"
                   else r'"pdb_edges_topology"|\bedges_rel\b')
            proven = [p for p in re.finditer(r"pdb_departure_prove\s*\(([^;]*)\)\s*;", body[:g.start()])
                      if re.search(rel, p.group(1))]
            if not proven:
                line = text.count("\n", 0, a + g.start()) + 1
                findings.append("%s:%d: %s collects (pdb_scope_gc_%s) without proving the "
                                "departure first (pdb_departure_prove)"
                                % (path, line, name, g.group(1)))

# ---- 4. every collecting SQL helper is in the delete differential --------
TEST = "test/sql/plexaridb_membership_bit.sql"
test = open(TEST, encoding="utf-8").read()
sec = re.search(r"-- BEGIN DELETE DIFFERENTIAL\n(.*?)-- END DELETE DIFFERENTIAL", test, re.S)
if sec is None:
    findings.append("%s: the delete differential (-- BEGIN/END DELETE DIFFERENTIAL) is missing"
                    % TEST)
    sec_text = ""
else:
    sec_text = sec.group(1)
helpers = set()
for p in sorted(os.listdir("sql/extension")):
    if not p.endswith(".sql"):
        continue
    sql = open(os.path.join("sql/extension", p), encoding="utf-8").read()
    for f in re.finditer(r"CREATE\s+OR\s+REPLACE\s+FUNCTION\s+(?:plexaridb\.)?([A-Za-z_0-9]+)\s*\("
                         r"(.*?)\$\$(.*?)\$\$", sql, re.S):
        body = re.sub(r"--[^\n]*", "", f.group(3))
        if re.search(r"_pdb_membership_remove\s*\([^;]*,\s*true\s*\)", body, re.S):
            helpers.add(f.group(1))
if not helpers:
    findings.append("sql/extension: no function collects through _pdb_membership_remove; "
                    "the helper search no longer finds them")
for h in sorted(helpers):
    if not re.search(r"\b%s\s*\(" % re.escape(h), sec_text):
        findings.append("%s: the delete differential does not run %s, which collects through "
                        "_pdb_membership_remove" % (TEST, h))
for word in ("DETACH DELETE", "USE ", "_id"):
    if word not in sec_text:
        findings.append("%s: the delete differential has no case with %r" % (TEST, word))

if findings:
    for f in findings:
        print("check-delete-membership: " + f, file=sys.stderr)
    sys.exit(1)
print("check-delete-membership: OK")
PY
