#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-store-identity.sh -- every read of a graph store file's header
# checks the store's identity, and every file the store creates carries it.
#
# THE CLASS
#
# The store's files are named by the database's OID, and a dropped
# database's OID is given out again.  Its files can outlive it (a crash
# before their removal, a standby, a restore), and a reader that takes a
# file by its name alone serves the dropped database's graph to the new
# one.  The store's identity (graph_store.c, the store identity section)
# is what tells the two apart, and it protects only where it is checked:
# one header reader that skips it is the whole hole again.
#
# THE RULE
#
# In src/engine/csr/graph_store.c:
#   - a function that reads a base header (it declares or casts a
#     GraphStoreHeader and opens, reads or maps a file) calls
#     gs_base_identity_ok(), unless it is a writer listed below, which
#     calls gs_store_identity_stamp() to stamp the header with the
#     identity and the LSN of its WAL record, or the directory check,
#     which compares identities itself;
#   - gs_base_identity_ok() calls gs_store_identity_matches().
# In src/engine/csr/graph_journal.c:
#   - gs_journal_read_header() calls gs_journal_header_ours(), which calls
#     gs_store_identity_matches();
#   - gs_journal_read_header_format(), which skips the identity, is called
#     only from gs_journal_read_header() and the functions listed below;
#   - a function that writes a journal header (GS_JOURNAL_MAGIC) calls
#     gs_journal_stamp(), which calls gs_store_identity_stamp();
#   - every SQL call of pdb_store_identity_stamp under sql/ (the install
#     script, an update script that brings the identity file in, the
#     generated bundle) states legacy_ok as true or false: whether a
#     database's files from before identities are its own is a decision,
#     never inferred, and a false one over a live store's older files
#     removes them;
#   - gs_journal_redo_identity() bounds every removal by its record's LSN
#     (each gs_store_files_reconcile() call there passes lsn): redo sees
#     the files the end of the WAL left, and a file made under a later
#     identity record is not the record's to remove.
# And for the identity row itself, in src/engine/csr/graph_store.c:
#   - gs_identity_read_row() scans the row under a registered MVCC snapshot
#     (RegisterSnapshot), never SnapshotSelf, SnapshotAny or SnapshotDirty:
#     those judge each row version when the scan reaches it, so a scan
#     racing the identity worker's update of a template copy's row can find
#     the replaced row version dead and never reach its successor, and read no row;
#   - gs_identity_relcache_cb() keeps the identity while this transaction
#     holds the table's lock (it tests gs_identity_locked and marks
#     gs_identity.recheck): a build cannot read the row under its build
#     lock, and an invalidation that dropped the identity mid-build, from
#     autovacuum on the table or a reset under load, fails the build.
# In src/engine/tam/graph_tam.c:
#   - pdb_tam_relation_size() calls graph_store_identity_learn() before it
#     reads a base header (graph_store_header_counts or _payload): ANALYZE
#     asks it in sessions that have not used the store, whose identity is
#     unknown, and an unknown identity reads every header as another
#     store's, so ANALYZE would sample nothing and record no rows.
#
# KNOWN LIMITS: functions are found by text (a name at column 0, its body to
# the next closing brace at column 0); a header read through a struct of
# another name, or a helper that reads a file for another function, is
# not seen.
#
# Exit 0 when clean, 1 with the findings otherwise.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PY'
import re, sys

STORE = "src/engine/csr/graph_store.c"
JOURNAL = "src/engine/csr/graph_journal.c"

# Base header writers: they stamp the identity.
BASE_WRITERS = {
    "gs_write_empty_base_tmp": "writes the empty first base",
    "graph_store_build_pg": "writes the built base",
}
# Functions that read a base header and compare identities themselves.
BASE_OWN_COMPARE = {
    "gs_store_file_class": "the directory check: classifies a file against a given identity",
}
# Callers of the journal header reader that skips the identity.
FORMAT_ONLY = {
    "gs_journal_file_unfinished": "asks only whether a file has a header at all; the start may remove a journal's newest file for want of one",
    "gs_journal_read_header": "the checked reader itself",
    "gs_journal_stamp": "redo copies the identity of the file a new one continues",
    "gs_journal_scan_file": "tells a header that does not read from another store's, which it checks next (gs_journal_header_ours)",
    "gs_journal_file_identity": "the directory check: returns the identity for comparison",
}


def functions(path):
    src = open(path, encoding="utf-8").read()
    out = {}
    for m in re.finditer(r"^([A-Za-z_][A-Za-z0-9_]*)\(([^;{]*)\)\s*\n?\{", src, re.M):
        end = src.find("\n}", m.end())
        out[m.group(1)] = (src.count("\n", 0, m.start()) + 1, m.group(2), src[m.end():end])
    return out


def calls(body, fn):
    return re.search(r"\b" + re.escape(fn) + r"\s*\(", body) is not None


bad = []
store = functions(STORE)
journal = functions(JOURNAL)

for name, (line, params, body) in sorted(store.items()):
    if not re.search(r"\bGraphStoreHeader\b", body):
        continue
    if not re.search(r"\b(open|read|pread|mmap)\s*\(", body):
        continue
    if name in BASE_WRITERS:
        if not calls(body, "gs_store_identity_stamp"):
            bad.append(f"  {STORE}:{line}: {name} writes a base header without the store identity "
                       "(gs_store_identity_stamp)")
        continue
    if name in BASE_OWN_COMPARE:
        continue
    if not calls(body, "gs_base_identity_ok"):
        bad.append(f"  {STORE}:{line}: {name} reads a base header without checking the store "
                   "identity (gs_base_identity_ok)")

for name, fn, want in ((STORE, "gs_base_identity_ok", "gs_store_identity_matches"),
                       (JOURNAL, "gs_journal_read_header", "gs_journal_header_ours"),
                       (JOURNAL, "gs_journal_header_ours", "gs_store_identity_matches"),
                       (JOURNAL, "gs_journal_stamp", "gs_store_identity_stamp")):
    funcs = store if name == STORE else journal
    if fn not in funcs:
        bad.append(f"  {name}: {fn} is not defined")
    elif not calls(funcs[fn][2], want):
        bad.append(f"  {name}:{funcs[fn][0]}: {fn} does not call {want}")

if "gs_journal_redo_identity" in journal:
    line, params, body = journal["gs_journal_redo_identity"]
    for m in re.finditer(r"gs_store_files_reconcile\s*\(([^;]*)\)\s*;", body):
        args = [a.strip() for a in m.group(1).split(",")]
        if len(args) < 5 or args[4] != "lsn":
            bad.append(f"  {JOURNAL}:{line}: gs_journal_redo_identity removes files without bounding them "
                       "by its record's LSN (gs_store_files_reconcile's older_than is not lsn)")
else:
    bad.append(f"  {JOURNAL}: gs_journal_redo_identity is not defined")

for name, (line, params, body) in sorted(journal.items()):
    if name == "gs_journal_read_header_format":
        continue
    if calls(body, "gs_journal_read_header_format") and name not in FORMAT_ONLY:
        bad.append(f"  {JOURNAL}:{line}: {name} reads a journal header without the store identity "
                   "(gs_journal_read_header_format outside its listed callers)")
    if re.search(r"\.magic\s*=\s*GS_JOURNAL_MAGIC", body) and not calls(body, "gs_journal_stamp"):
        bad.append(f"  {JOURNAL}:{line}: {name} writes a journal header without the store identity "
                   "(gs_journal_stamp)")

if "gs_identity_read_row" in store:
    line, params, body = store["gs_identity_read_row"]
    if re.search(r"\bSnapshot(Self|Any|Dirty)\b|SnapshotSelf|InitDirtySnapshot", body):
        bad.append(f"  {STORE}:{line}: gs_identity_read_row reads the identity row under a snapshot that "
                   "judges each row version as the scan reaches it (SnapshotSelf, SnapshotAny, "
                   "SnapshotDirty): a scan racing the identity worker's update can read no row")
    elif not calls(body, "RegisterSnapshot"):
        bad.append(f"  {STORE}:{line}: gs_identity_read_row does not read the identity row under a "
                   "registered snapshot (RegisterSnapshot)")
else:
    bad.append(f"  {STORE}: gs_identity_read_row is not defined")

if "gs_identity_relcache_cb" in store:
    line, params, body = store["gs_identity_relcache_cb"]
    if not (re.search(r"\bgs_identity_locked\b", body) and re.search(r"\.recheck\s*=\s*true", body)):
        bad.append(f"  {STORE}:{line}: gs_identity_relcache_cb drops the identity while this transaction "
                   "holds the identity table's lock (it must mark gs_identity.recheck under "
                   "gs_identity_locked): a build under its build lock is left no identity to stamp")
else:
    bad.append(f"  {STORE}: gs_identity_relcache_cb is not defined")

TAM = "src/engine/tam/graph_tam.c"
tam = functions(TAM)
if "pdb_tam_relation_size" in tam:
    line, params, body = tam["pdb_tam_relation_size"]
    learn = re.search(r"\bgraph_store_identity_learn\s*\(", body)
    first = re.search(r"\bgraph_store_header_(counts|payload)\s*\(", body)
    if first and (not learn or learn.start() > first.start()):
        bad.append(f"  {TAM}:{line}: pdb_tam_relation_size reads a base header before learning the "
                   "store identity (graph_store_identity_learn): ANALYZE in a fresh session "
                   "samples nothing")
else:
    bad.append(f"  {TAM}: pdb_tam_relation_size is not defined")

for listed, funcs, path in ((BASE_WRITERS, store, STORE), (BASE_OWN_COMPARE, store, STORE),
                            (FORMAT_ONLY, journal, JOURNAL)):
    for fn in listed:
        if fn not in funcs:
            bad.append(f"  {path}: the listed function {fn} is not defined")

import glob
for path in sorted(glob.glob("sql/**/*.sql", recursive=True)):
    text = open(path, encoding="utf-8").read()
    code = re.sub(r"--[^\n]*", "", text)
    for m in re.finditer(r"\bpdb_store_identity_stamp\s*\(([^()]*)\)", code):
        arg = m.group(1).strip()
        line = code.count("\n", 0, m.start()) + 1
        if re.search(r"(FUNCTION|ON FUNCTION)\s+(plexaridb\.)?$", code[max(0, m.start() - 40):m.start()]):
            continue                    # its definition, grant or comment
        if not re.fullmatch(r"(legacy_ok\s*=>\s*)?(true|false)", arg, re.I):
            bad.append(f"  {path}:{line}: pdb_store_identity_stamp({arg}) does not state legacy_ok "
                       "as true or false")

if bad:
    print("check-store-identity: a graph store file is read or written without the store identity:")
    print("\n".join(bad))
    sys.exit(1)
print("check-store-identity: OK (every store header read checks the identity; every new file carries it)")
PY
