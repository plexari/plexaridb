#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-singleton-updates.sh -- no write path updates a row every writer
# shares.
#
# THE CLASS
#
# A row that every writer updates serializes the writers.  If each
# transaction that commits a node write bumped one shared epoch row at
# PRE_COMMIT, or upserted each label's count row, then under REPEATABLE
# READ or SERIALIZABLE a second writer's UPDATE would meet a row version
# newer than its snapshot and fail with 40001 (serialization failure) at
# COMMIT: two node writers would conflict whatever their labels.  So each
# writer inserts a row of its own instead: the epoch is a row per writer
# (pdb_store_node_writers), the counts are inserted deltas
# (pdb_label_count_deltas), and views read them.
#
# THE RULE
#
#  1. No trigger function on a graph table (pdb_nodes, pdb_edges,
#     pdb_edges_topology, pdb_edge_payload), and no transaction callback in
#     src/engine (and what it calls in its own file), UPDATEs a singleton
#     table (a PRIMARY KEY column with a CHECK fixing its one value) or a
#     shared count table, or upserts one with ON CONFLICT ... DO UPDATE.
#     The tables the write path does update this way are listed in KNOWN
#     with the reason they remain.
#  2. The node writer records itself in the graph store's commit callback
#     only, after the delta entries are published (the safety argument at
#     the call): gs_xact_callback calls gs_publish_staged() before
#     pdb_node_epoch_record_writer(), and lc_xact_callback never calls it.
#  3. A count delta table (*_count_deltas) is only appended to: no SQL
#     under sql/ or C under src/ UPDATEs one or upserts it with ON CONFLICT
#     ... DO UPDATE, and the edge counts' two are created with no primary
#     key or unique constraint (the label deltas are written once, at
#     commit, and keep theirs).  An upsert of a writer's own row once a
#     statement leaves dead versions that the running transaction deleted
#     and that nothing prunes, so the N-th statement's upsert walks the
#     N-1 before it.
# Pass a repository root to check another tree (the teeth do).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import glob, os, re, sys

root = sys.argv[1]
bad = []

GRAPH_TABLES = {"pdb_nodes", "pdb_edges", "pdb_edges_topology", "pdb_edge_payload"}
SHARED_COUNTS = {"pdb_label_count_base", "pdb_label_counts"}
KNOWN = {
    "pdb_edge_types": "edge-type counts: writers insert deltas (_pdb_edge_type_counts_apply); "
                      "only the fold updates the row, one at a time (isolation spec "
                      "edge_writers_rr_sr)",
    "pdb_triple_count_base": "triple counts: as pdb_edge_types (_pdb_triple_counts_apply)",
    "pdb_store_prop_epoch": "the hot-property epoch, bumped only by a captured property's change: "
                            "its own order",
}


def read(rel):
    with open(os.path.join(root, rel), encoding="utf-8", errors="replace") as f:
        return f.read()


sql_files = sorted(os.path.relpath(p, root) for p in
                   glob.glob(os.path.join(root, "sql/extension/*.sql")) +
                   glob.glob(os.path.join(root, "sql/modules/**/*.sql"), recursive=True))
sql = {rel: read(rel) for rel in sql_files}

# Singleton tables: a column with CHECK (col = constant).
singletons = set()
for rel, t in sql.items():
    for m in re.finditer(r"CREATE TABLE IF NOT EXISTS (\w+)\s*\((.*?)\n\);", t, re.S):
        if re.search(r"PRIMARY KEY[^,\n]*CHECK\s*\(\s*\w+\s*=\s*'[^']*'\s*\)", m.group(2)):
            singletons.add(m.group(1))
if not singletons:
    bad.append("no singleton table found (a renamed CHECK? update this check)")
watched = singletons | SHARED_COUNTS | set(KNOWN)

# Write-path trigger functions.
trig_fns = set()
for rel, t in sql.items():
    for m in re.finditer(r"CREATE TRIGGER\s+\w+\s+(.*?)EXECUTE\s+(?:FUNCTION|PROCEDURE)\s+(?:plexaridb\.)?(\w+)\s*\(",
                         t, re.S):
        on = re.search(r"\bON\s+(?:plexaridb\.)?(\w+)", m.group(1))
        if on and on.group(1) in GRAPH_TABLES:
            trig_fns.add(m.group(2))


def sql_bodies(name):
    out = []
    for rel, t in sql.items():
        for m in re.finditer(r"CREATE OR REPLACE FUNCTION (?:plexaridb\.)?" + re.escape(name) +
                             r"\s*\([^;]*?\bAS\s+(\$\w*\$)(.*?)\1", t, re.S):
            out.append((rel, m.group(2)))
    return out


def c_symbol(name):
    for rel, t in sql.items():
        m = re.search(r"CREATE OR REPLACE FUNCTION (?:plexaridb\.)?" + re.escape(name) +
                      r"\s*\([^;]*?AS\s+'(?:MODULE_PATHNAME|\$libdir/plexaridb)'\s*,\s*'(\w+)'", t, re.S)
        if m:
            return m.group(1)
    return None


def write_hits(text):
    hits = []
    code = re.sub(r"--[^\n]*", " ", text)
    for tbl in sorted(watched):
        qual = r"(?:%s\.|\w+\.)?"    # a C format's %s. or a schema name
        if re.search(r"\bUPDATE\s+" + qual + re.escape(tbl) + r"\b", code, re.I) or \
           re.search(r"INSERT\s+INTO\s+" + qual + re.escape(tbl) + r"\b[^;]*ON\s+CONFLICT[^;]*DO\s+UPDATE",
                     code, re.I | re.S):
            hits.append(tbl)
    return hits


c_files = sorted(os.path.relpath(p, root) for p in
                 glob.glob(os.path.join(root, "src/engine/**/*.c"), recursive=True))
c_text = {rel: re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), read(rel), flags=re.S)
          for rel in c_files}


def c_body(t, name):
    m = re.search(r"^" + re.escape(name) + r"\s*\([^;{]*\)\s*\{", t, re.M)
    if m is None:
        return None
    i, d = m.end() - 1, 0
    for j in range(i, len(t)):
        if t[j] == "{":
            d += 1
        elif t[j] == "}":
            d -= 1
            if d == 0:
                return t[i:j + 1]
    return None


def c_reach(rel, start, depth=4):
    """The bodies reachable from start through calls to functions of the same file."""
    t = c_text[rel]
    defined = set(re.findall(r"^(\w+)\s*\([^;{]*\)\s*\{", t, re.M))
    seen, todo, out = set(), [(start, 0)], []
    while todo:
        fn, d = todo.pop()
        if fn in seen:
            continue
        seen.add(fn)
        b = c_body(t, fn)
        if b is None:
            continue
        out.append((fn, b))
        if d < depth:
            for callee in set(re.findall(r"\b(\w+)\s*\(", b)) & defined:
                todo.append((callee, d + 1))
    return out


def report(where, hits):
    for tbl in hits:
        if tbl in KNOWN:
            continue
        bad.append(f"{where} updates {tbl}, a row every writer shares (40001 under "
                   f"REPEATABLE READ): insert a row per writer instead")


# A trigger function that is pdb_definer_trigger hands its call to the SQL
# function of its name with _rows added: that body is the trigger's.
trig_fns |= {fn + "_rows" for fn in trig_fns if c_symbol(fn) == "pdb_definer_trigger"}
for fn in sorted(trig_fns):
    for rel, body in sql_bodies(fn):
        report(f"{rel}: trigger function {fn}", write_hits(body))
    sym = c_symbol(fn)
    if sym:
        for rel in c_files:
            if c_body(c_text[rel], sym) is not None:
                for name, b in c_reach(rel, sym):
                    report(f"{rel}: {name} (from trigger {fn})", write_hits(b))

callbacks = []
for rel, t in c_text.items():
    for m in re.finditer(r"RegisterXactCallback\s*\(\s*(\w+)", t):
        callbacks.append((rel, m.group(1)))
if not any(cb == "gs_xact_callback" for _, cb in callbacks) or \
        not any(cb == "lc_xact_callback" for _, cb in callbacks):
    bad.append("the graph store's and the label counts' transaction callbacks were not found")
for rel, cb in callbacks:
    for name, b in c_reach(rel, cb):
        report(f"{rel}: {name} (from {cb})", write_hits(b))

GS = "src/engine/csr/graph_store.c"
gb = c_body(c_text.get(GS, ""), "gs_xact_callback") or ""
pub = gb.find("gs_publish_staged()")
rec = gb.find("pdb_node_epoch_record_writer()")
if pub < 0 or rec < 0 or rec < pub:
    bad.append(f"{GS}: gs_xact_callback must publish (gs_publish_staged) before the node writer "
               f"records itself (pdb_node_epoch_record_writer)")
LC = "src/engine/storage/label_counts.c"
lb = c_body(c_text.get(LC, ""), "lc_xact_callback") or ""
if re.search(r"\bpdb_node_epoch_record_writer\s*\(|\blc_bump_epoch\s*\(", lb):
    bad.append(f"{LC}: lc_xact_callback records the node writer before the store publishes; "
               f"only gs_xact_callback may")

# 3. The count delta tables are appended to.
APPEND_ONLY = ("pdb_edge_type_count_deltas", "pdb_triple_count_deltas")
deltas = set()
for rel, t in sql.items():
    deltas |= set(re.findall(r"CREATE TABLE IF NOT EXISTS (\w+_count_deltas)\b", t))
missing = [d for d in APPEND_ONLY if d not in deltas]
if missing:
    bad.append(f"the count delta tables {', '.join(missing)} were not found (renamed? update this check)")
src_text = dict(sql)
for p in glob.glob(os.path.join(root, "src/**/*.c"), recursive=True):
    rel = os.path.relpath(p, root)
    src_text[rel] = re.sub(r"/\*.*?\*/", " ", read(rel), flags=re.S)
for rel, t in sorted(src_text.items()):
    code = re.sub(r"--[^\n]*", " ", t) if rel.endswith(".sql") else t
    for d in sorted(deltas):
        qual = r"(?:%s\.|\w+\.)?"
        for m in re.finditer(r"\bUPDATE\s+" + qual + re.escape(d) + r"\b", code, re.I):
            bad.append(f"{rel}:{code.count(chr(10), 0, m.start()) + 1}: UPDATE of {d}: "
                       f"a count delta row is appended, never updated")
        for m in re.finditer(r"INSERT\s+INTO\s+" + qual + re.escape(d) + r"\b[^;]*?ON\s+CONFLICT[^;]*?DO\s+UPDATE",
                             code, re.I | re.S):
            bad.append(f"{rel}:{code.count(chr(10), 0, m.start()) + 1}: an upsert of {d}: "
                       f"a statement that updates its transaction's own row walks every version before it")
for rel, t in sql.items():
    for m in re.finditer(r"CREATE TABLE IF NOT EXISTS (\w+)\s*\((.*?)\n\);", t, re.S):
        if m.group(1) in APPEND_ONLY and re.search(r"\b(PRIMARY\s+KEY|UNIQUE)\b", m.group(2), re.I):
            bad.append(f"{rel}: {m.group(1)} is created with a key; its rows are appended once a statement")
    for d in APPEND_ONLY:
        for m in re.finditer(r"ALTER\s+TABLE\s+(?:\w+\.)?" + re.escape(d) +
                             r"\b[^;]*\bADD\b[^;]*\b(PRIMARY\s+KEY|UNIQUE)\b", t, re.I | re.S):
            bad.append(f"{rel}: {d} is given a key; its rows are appended once a statement")
        for m in re.finditer(r"CREATE\s+UNIQUE\s+INDEX[^;]*\bON\s+(?:\w+\.)?" + re.escape(d) + r"\b", t, re.I):
            bad.append(f"{rel}: a unique index on {d}; its rows are appended once a statement")

if bad:
    print("check-singleton-updates: a write path updates a row every writer shares:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-singleton-updates: OK ({len(trig_fns)} write-path trigger functions, "
      f"{len(callbacks)} transaction callbacks, {len(singletons)} singleton tables, "
      f"{len(deltas)} count delta tables appended to)")
PY
