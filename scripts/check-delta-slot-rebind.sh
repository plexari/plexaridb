#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-delta-slot-rebind.sh — a delta slot changes hands clean, and a
# database's store goes only when its DROP is certain.
#
# THE CLASS
#
# Every database that reads or writes the store binds one of the shared
# delta slots; a database not yet built into a base keeps its rows only in
# its journal, which the slot replays when it binds.  A database can lose
# its rows two ways:
#
#   - A slot another database gave back keeps any field not reset, such as
#     its "journal replayed" mark.  The next database bound to it then skips
#     its replay and reads none of the rows it committed before a restart
#     (count(*) is 0 while its journal holds them).  Test runs that create
#     and drop databases by the hundred reuse slots constantly.  So
#     gs_slot_clear() resets every per-database field, and a slot changes
#     hands only in gs_slot_rebind_locked(), which calls it.
#   - PostgreSQL announces DROP DATABASE before it checks that the database
#     is not in use.  Deleting the database's store files at that point
#     leaves a refused DROP with its journal gone for good, so the files go
#     only at COMMIT.
#
# WHAT IT FLAGS (src/engine/csr/graph_store.c)
#
#   - a field of DeltaSlot that gs_slot_clear() does not reset, unless
#     listed below with the reason it is not the database's
#   - a write to a slot's db_oid, or a bump of its generation, outside
#     gs_slot_rebind_locked() and the shared-memory start
#   - a call that deletes a database's store files or releases its slot
#     from anywhere but the COMMIT path (gs_xact_callback and what it calls)
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import sys

SRC = "src/engine/csr/graph_store.c"
CLEAR, REBIND, INIT = "gs_slot_clear", "gs_slot_rebind_locked", "graph_store_shmem_startup_hook"
NOT_THE_DATABASES = {
    "db_oid": "the owner: gs_slot_rebind_locked sets it",
    "generation": "bumped by gs_slot_rebind_locked on every change of hands",
    "lock": "the slot's own lock, set once at the shared-memory start",
    "build_lock": "the slot's own build lock, set once at the shared-memory start",
    "pin_lock": "the slot's own pin-table lock, set once at the shared-memory start",
    "sync_lock": "the slot's own journal flush lock, set once at the shared-memory start",
    "capacity": "the slot's size, fixed at the shared-memory start",
    "entries": "count says how many are live",
    "truncate_steps": "gs_slot_clear moves it and never sets it back: a build begun "
                      "under the last binding must see it changed",
}
# function -> the functions that may call it (the COMMIT path).  Each caller
# is itself listed, so the path stays the COMMIT path all the way down:
# gs_release_dropped_db_slot removes the files under the slot's sync lock.
COMMIT_ONLY = {
    "graph_store_drop_database_stores": {"gs_xact_callback", "gs_drop_own_store",
                                         "gs_release_dropped_db_slot"},
    "gs_release_dropped_db_slot": {"gs_xact_callback"},
    "gs_drop_own_store": {"gs_xact_callback"},
}


def skip_literal(text, i):
    j = i + 1
    while j < len(text) and text[j] != text[i] and text[j] != "\n":
        j += 2 if text[j] == "\\" else 1
    return j + 1


def balanced(text, i, open_ch, close_ch):
    depth = 0
    while i < len(text):
        if text[i] in "\"'":
            i = skip_literal(text, i)
            continue
        if text[i] == open_ch:
            depth += 1
        elif text[i] == close_ch:
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return len(text)


def strip_comments(src):
    out, i = [], 0
    while i < len(src):
        if src[i] in "\"'":
            j = skip_literal(src, i)
            out.append(src[i:j])
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = len(src) if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", src[i:j]))
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = len(src) if j < 0 else j
            out.append(" " * (j - i))
        else:
            j = i + 1
            out.append(src[i])
        i = j
    return "".join(out)


def functions(src):
    """name -> (body, offset) of each function defined at file level."""
    out, i, head = {}, 0, 0
    while i < len(src):
        if src[i] in "\"'":
            i = skip_literal(src, i)
            continue
        if src[i] == "{":
            end = balanced(src, i, "{", "}")
            m = re.search(r"(\w+)\s*\(([^()]*(?:\([^()]*\)[^()]*)*)\)\s*$",
                          src[head:i])
            if m and not src[head:m.start()].rstrip().endswith("="):
                out[m.group(1)] = (src[i:end], i)
            i = head = end
            continue
        if src[i] in ";}" or (src[i] == "\n" and src[head:i].lstrip().startswith("#")):
            head = i + 1
        i += 1
    return out


src = strip_comments(open(SRC, encoding="utf-8").read())
fns = functions(src)
bad = []


def line_of(pos):
    return src.count("\n", 0, pos) + 1


# DeltaSlot's fields: the typedef struct { ... } whose name is DeltaSlot
slot_body = None
for t_ in re.finditer(r"typedef struct\s*\{", src):
    end = balanced(src, t_.end() - 1, "{", "}")
    if re.match(r"\s*DeltaSlot\s*;", src[end:]):
        slot_body = src[t_.end():end - 1]
        break
missing = [f for f in (CLEAR, REBIND, INIT) if f not in fns]
if slot_body is None or missing:
    print(f"check-delta-slot-rebind: {SRC} lacks "
          f"{'DeltaSlot' if slot_body is None else ', '.join(missing)} -- the "
          f"rule has nothing to read; update this check")
    sys.exit(1)
fields = []
for decl in slot_body.split(";"):
    f = re.findall(r"([A-Za-z_]\w*)\s*(?:\[[^\]]*\])?\s*$", decl.strip())
    if f:
        fields.append(f[-1])

clear_body = fns[CLEAR][0]
for f in fields:
    if f in NOT_THE_DATABASES:
        continue
    if not re.search(r"\b(?:s|slot)\s*->\s*%s\b[^;]*=|&\s*(?:s|slot)\s*->\s*%s\b" % (f, f),
                     clear_body):
        bad.append(f"{SRC}: {CLEAR}() does not reset DeltaSlot.{f} -- a slot "
                   f"would hand it to the next database")

# who changes a slot's owner or generation
for name, (body, start) in fns.items():
    if name in (REBIND, INIT):
        continue
    for w in re.finditer(r"->\s*db_oid\s*=(?!=)", body):
        bad.append(f"{SRC}:{line_of(start + w.start())}: {name}() sets a "
                   f"slot's db_oid -- a change of hands goes through {REBIND}()")
    for w in re.finditer(r"pg_atomic_(?:fetch_add|write|init)_u64\s*\(\s*&\s*\w+\s*->\s*generation",
                         body):
        bad.append(f"{SRC}:{line_of(start + w.start())}: {name}() moves a "
                   f"slot's generation -- only {REBIND}() does")

# what deletes a database's store, and who calls it
for callee, allowed in COMMIT_ONLY.items():
    if callee not in fns:
        bad.append(f"{SRC}: no {callee}() -- update this check")
        continue
    for name, (body, start) in fns.items():
        if name == callee:
            continue
        for c in re.finditer(r"\b%s\s*\(" % callee, body):
            if name not in allowed:
                bad.append(f"{SRC}:{line_of(start + c.start())}: {name}() calls "
                           f"{callee}() -- a database's store goes only at "
                           f"COMMIT ({', '.join(sorted(allowed))})")

if bad:
    print("check-delta-slot-rebind: a delta slot or a store could outlive "
          "the change it belongs to:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-delta-slot-rebind: OK -- {CLEAR}() resets every per-database "
      f"field of DeltaSlot, only {REBIND}() changes a slot's hands, and a "
      f"database's store goes only at COMMIT")
PY
