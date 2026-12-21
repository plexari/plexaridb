#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-backup-hold.sh -- a store file a running base backup listed is
# still there, whole, when the backup copies it.
#
# THE CLASS
#
# A file-level backup lists the data directory and copies the files later;
# most tools list once and never copy a file that appears afterwards.
# PostgreSQL's files survive that because the WAL replayed over the copy
# rebuilds them.  A store file survives it only if (a) nothing the backup
# listed is deleted before it is copied, and (b) whatever the copy can lack
# is something redo writes again.  A failure of either is silent at backup
# time: the tool reports success and the restored store refuses, or a node
# reads as lost.
#
# THE RULE
#
#  1. gs_journal_prune (src/engine/csr/graph_journal.c), the one place
#     that deletes journal and blob segments for retention, asks
#     gs_backup_hold_active before its first unlink.
#  2. The object access hook (src/engine/csr/graph_store.c) takes the hold
#     on pg_backup_start and gives it back on pg_backup_stop.
#  3. Redo of a property record whose journal entry is already there
#     (src/engine/wal/pdb_csr_rmgr.c) still restores the bytes it carries
#     (gs_blob_redo_restore): a backup can hold the entry without them.
#     A tombstone's record carries none.
#
# test/tap/t/082_backup_hold.pl takes a backup by hand around two builds
# and restores it.  Pass a repository root to check another tree.  Exit 0
# when clean, 1 otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, sys

def code(path):
    raw = open(path, encoding="utf-8").read()
    t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), raw, flags=re.S)
    return re.sub(r"//[^\n]*", lambda m: " " * len(m.group(0)), t)

def body(t, name):
    m = re.search(r"^%s\(([^;{]*?)\)\s*\{" % re.escape(name), t, re.M)
    if not m:
        return None
    depth, j = 0, m.end() - 1
    while j < len(t):
        depth += {"{": 1, "}": -1}.get(t[j], 0)
        if depth == 0:
            break
        j += 1
    return t[m.end():j]

bad = []

J = "src/engine/csr/graph_journal.c"
prune = body(code(J), "gs_journal_prune")
if prune is None:
    bad.append(f"{J}: gs_journal_prune is not where this rule looks")
else:
    hold = prune.find("gs_backup_hold_active(")
    first_unlink = prune.find("unlink(")
    if first_unlink < 0:
        bad.append(f"{J}: gs_journal_prune deletes nothing; this rule looks for its unlink")
    elif hold < 0 or hold > first_unlink:
        bad.append(f"{J}: gs_journal_prune deletes a segment without asking "
                   "gs_backup_hold_active first: a running base backup may have listed it")

S = "src/engine/csr/graph_store.c"
hook = body(code(S), "pdb_graph_store_object_access")
if hook is None:
    bad.append(f"{S}: pdb_graph_store_object_access is not where this rule looks")
else:
    if not re.search(r"F_PG_BACKUP_START\s*\)\s*gs_backup_hold_note_start\(\)", hook):
        bad.append(f"{S}: the object access hook does not take the backup hold on pg_backup_start")
    if not re.search(r"F_PG_BACKUP_STOP\s*\)\s*gs_backup_hold_note_stop\(\)", hook):
        bad.append(f"{S}: the object access hook does not give the backup hold back on pg_backup_stop")

R = "src/engine/wal/pdb_csr_rmgr.c"
r = code(R)
m = re.search(r"if\s*\(\s*!gs_journal_redo_wants\(", r)
if not m:
    bad.append(f"{R}: the already-journaled branch is not where this rule looks")
else:
    ret = r.find("return;", m.end())
    if "gs_blob_redo_restore(" not in r[m.end():ret]:
        bad.append(f"{R}: redo skips a journaled property record without gs_blob_redo_restore: "
                   "a base backup can hold the entry without its bytes")

try:
    open("test/tap/t/082_backup_hold.pl").close()
except OSError:
    bad.append("test/tap/t/082_backup_hold.pl is missing")

if bad:
    print("check-backup-hold: a base backup can lose a store file it listed:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-backup-hold: ok")
PY
