#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-janitor-launcher-locks.sh -- the janitor launcher takes no lock on a
# database object.
#
# THE CLASS
#
# The launcher starts a one-shot janitor in a database and polls for its
# exit.  If the launcher held the database's object lock (a session
# RowExclusive lock) for the whole pass, the three could deadlock:
# InitPostgres takes that lock to connect, and a lock request queues
# behind a conflicting waiter, so a DROP DATABASE queued behind the
# launcher's lock makes the starting janitor queue behind the DROP, while
# the launcher waits for the janitor.  The deadlock detector sees lock
# waits only, and the launcher's wait is a poll, so nothing breaks the
# cycle except the DROP's lock_timeout, if it has one.  The lock belongs
# to the janitor, which takes it after it connects and without waiting
# (src/engine/csr/csr_janitor.c, janitor_take_database).
#
# THE RULE
#
# No function pdb_csr_janitor_launcher_main reaches -- through calls by name
# into any tracked C file under src/ -- locks a database object: no
# LockSharedObject, LockSharedObjectForSession, ConditionalLockSharedObject
# or LockDatabaseObject naming DatabaseRelationId (or its OID, 1262), and no
# lock tag built for one (SET_LOCKTAG_OBJECT naming it), which is how a
# LockAcquire of it starts.  Opening pg_database as a relation is not that
# lock and is allowed.  The walk must reach janitor_launcher_start, or it
# has lost the launcher and fails.
#
# Pass a repository root to check another tree.
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$root" || exit 1

python3 -I - <<'PY'
import re, subprocess, sys

ENTRY = "pdb_csr_janitor_launcher_main"
MUST_REACH = "janitor_launcher_start"
LOCKERS = ("LockSharedObject", "LockSharedObjectForSession",
           "ConditionalLockSharedObject", "LockDatabaseObject")
DB = r"(?:DatabaseRelationId|1262)"


def strip(text):
    """The text with comments and literals blanked, lines kept."""
    out, i, n = [], 0, len(text)
    while i < n:
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", text[i:j]))
            i = j
        elif text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif text[i] in "\"'":
            q, j = text[i], i + 1
            while j < n and text[j] != q:
                j += 2 if text[j] == "\\" else 1
            out.append(q + " " * max(0, j - i - 1) + q)
            i = j + 1
        else:
            out.append(text[i])
            i += 1
    return "".join(out)


files = subprocess.run(["git", "ls-files", "src/*.c"], capture_output=True,
                       text=True).stdout.split()
bodies = {}
defn = re.compile(r"^([A-Za-z_]\w*)\s*\([^;{]*?\)\s*\n?\{", re.M | re.S)
for path in files:
    try:
        text = strip(open(path, encoding="utf-8", errors="replace").read())
    except OSError:
        continue
    for m in defn.finditer(text):
        name = m.group(1)
        if name in ("if", "for", "while", "switch", "return", "sizeof"):
            continue
        end = re.compile(r"^\}", re.M).search(text, m.end())
        if end is None:
            continue
        bodies.setdefault(name, []).append((path, text[m.end():end.start()]))

if ENTRY not in bodies:
    print(f"check-janitor-launcher-locks: {ENTRY} not found; the rule has lost the launcher")
    sys.exit(1)

call = re.compile(r"\b([A-Za-z_]\w*)\s*\(")
seen, todo, bad = {ENTRY}, [ENTRY], []
lock_call = re.compile(r"\b(" + "|".join(LOCKERS) + r")\s*\(\s*" + DB + r"\b")
tag_call = re.compile(r"\bSET_LOCKTAG_OBJECT\s*\([^;]*?\b" + DB + r"\b", re.S)
while todo:
    fn = todo.pop()
    for path, body in bodies.get(fn, []):
        for m in lock_call.finditer(body):
            bad.append(f"{fn} ({path}) takes a lock on the database object: {m.group(1)}")
        if tag_call.search(body):
            bad.append(f"{fn} ({path}) takes a lock on the database object: "
                       "SET_LOCKTAG_OBJECT naming pg_database")
        for c in call.findall(body):
            if c in bodies and c not in seen:
                seen.add(c)
                todo.append(c)

if MUST_REACH not in seen:
    print(f"check-janitor-launcher-locks: the walk from {ENTRY} does not reach "
          f"{MUST_REACH}; the rule has lost the launcher")
    sys.exit(1)
if bad:
    print("check-janitor-launcher-locks: the janitor launcher locks a database object "
          "(a janitor connecting behind a DROP that waits on it is a ring the deadlock "
          "detector cannot see; the janitor takes its own lock after it connects):")
    for b in sorted(set(bad)):
        print("  " + b)
    sys.exit(1)
print(f"check-janitor-launcher-locks: OK (the launcher reaches {len(seen)} functions, "
      "none locks a database object)")
PY
