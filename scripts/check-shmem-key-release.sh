#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-shmem-key-release.sh -- a shared-memory slot keyed by a database or
# a role is given back when the database or role is dropped, and cleared
# when a new one gets its OID.
#
# THE CLASS
#
# Shared memory outlives every database and role in the server.  A slot
# keyed by a database's or a role's OID that nothing gives back at the
# drop stays taken until a restart: databases that come and go (one per
# test, one per tenant) fill the pool, and from then on every use of it is
# refused in every database.  And an OID is given out again once its
# database or role is gone, so whatever a slot or a file still holds under
# a dropped one's OID is found by the new one that gets it: another
# database's or role's data.
#
# THE RULE
#
# scripts/ci/shmem-key-release.txt lists every Oid field of the structures
# the extension puts in shared memory (under src/engine, src/services and
# src/runtime), one line each:
#
#   struct | field | key | release | release caller | purge | purge caller
#
# key is "database" or "role", or "not a key: <reason>" for an Oid field
# that names no database or role.  For a key, release is the function that
# gives the slot (and its files) back when the drop commits, called from
# the function named after it; purge is the function that clears what
# names an OID when a database or role is created with it, called from the
# function named after it.  Several purges are separated by ";", each
# with its caller in the same place of the caller column.  A purge may be
# "none: <reason>" when the pool keeps nothing a new owner of the OID could
# find.  The check fails on an
# Oid field the list does not name, a line naming a field that is not
# there, or a function that is not defined or not called from its caller.
#
# KNOWN LIMITS: the structures are found from the variables assigned from
# ShmemInitStruct (their pointer type) and the structures those hold as
# fields, by typedef name; a structure reached through a pointer, an
# untyped area, or a key held in a field of another type is not seen.
#
# Exit 0 when clean, 1 with the findings otherwise.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PY'
import glob, re, sys

MANIFEST = "scripts/ci/shmem-key-release.txt"
SRC = sorted(glob.glob("src/engine/**/*.[ch]", recursive=True) +
             glob.glob("src/services/**/*.[ch]", recursive=True) +
             glob.glob("src/runtime/**/*.[ch]", recursive=True))

text = {p: open(p, encoding="utf-8", errors="replace").read() for p in SRC}
all_src = "\n".join(text.values())


def strip_comments(s):
    return re.sub(r"/\*.*?\*/", " ", re.sub(r"//[^\n]*", " ", s), flags=re.S)


# Every typedef'd structure, with its body and file.
defs = {}
for p, s in text.items():
    for m in re.finditer(r"typedef\s+struct\s*\w*\s*\{(.*?)\}\s*(\w+)\s*;", strip_comments(s), re.S):
        defs[m.group(2)] = (p, m.group(1))

# The structures in shared memory: the type of each variable assigned from
# ShmemInitStruct, and every structure one of those holds as a field.
shm = set()
for p, s in text.items():
    c = strip_comments(s)
    for var in re.findall(r"(\w+)\s*=\s*(?:\([^)]*\)\s*)?ShmemInitStruct\s*\(", c):
        m = re.search(r"\b(\w+)\s*\*\s*" + re.escape(var) + r"\b", c)
        if m and m.group(1) in defs:
            shm.add(m.group(1))
todo = list(shm)
while todo:
    st = todo.pop()
    for ftype in re.findall(r"^\s*(\w+)\s+\**\s*\w+\s*(?:\[[^\]]*\])?\s*;", defs[st][1], re.M):
        if ftype in defs and ftype not in shm:
            shm.add(ftype)
            todo.append(ftype)

# Their Oid fields.
structs = {}
for st in shm:
    p, body = defs[st]
    fields = re.findall(r"\bOid\s+(\w+)\s*(?:\[[^\]]*\])?\s*;", body)
    if fields:
        structs[st] = (p, fields)


def body_of(fn):
    """The body of a function definition, by brace counting, or None."""
    m = re.search(r"^" + re.escape(fn) + r"\s*\([^;{]*\)\s*\{", all_src, re.M)
    if not m:
        return None
    i, depth = m.end() - 1, 0
    while i < len(all_src):
        c = all_src[i]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return strip_comments(all_src[m.end():i])
        i += 1
    return None


def called_from(fn, caller):
    b = body_of(caller)
    return b is not None and re.search(r"\b" + re.escape(fn) + r"\s*\(", b) is not None


bad = []
listed = set()
with open(MANIFEST, encoding="utf-8") as fh:
    for no, raw in enumerate(fh, 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        cols = [c.strip() for c in line.split("|")]
        where = f"{MANIFEST}:{no}"
        if len(cols) < 3:
            bad.append(f"  {where}: expected struct | field | key ...")
            continue
        st, field, key = cols[0], cols[1], cols[2]
        listed.add((st, field))
        if st not in structs or field not in structs[st][1]:
            bad.append(f"  {where}: {st}.{field} is not an Oid field of a shared-memory structure")
            continue
        if key.startswith("not a key:") and len(key) > len("not a key:") + 1:
            continue
        if key not in ("database", "role") or len(cols) != 7:
            bad.append(f"  {where}: key must be database, role or 'not a key: <reason>', "
                       "followed by release | release caller | purge | purge caller")
            continue
        release, rcaller, purge, pcaller = cols[3:7]
        if body_of(release) is None:
            bad.append(f"  {where}: the release {release} is not defined")
        elif not called_from(release, rcaller):
            bad.append(f"  {where}: the release {release} is not called from {rcaller}")
        if purge.startswith("none:") and len(purge) > len("none:") + 1:
            continue
        purges = [x.strip() for x in purge.split(";")]
        pcallers = [x.strip() for x in pcaller.split(";")]
        if len(purges) != len(pcallers):
            bad.append(f"  {where}: {len(purges)} purge(s) and {len(pcallers)} caller(s)")
            continue
        for pf, pc in zip(purges, pcallers):
            if body_of(pf) is None:
                bad.append(f"  {where}: the purge {pf} is not defined")
            elif not called_from(pf, pc):
                bad.append(f"  {where}: the purge {pf} is not called from {pc}")

for st, (p, fields) in sorted(structs.items()):
    for f in fields:
        if (st, f) not in listed:
            bad.append(f"  {p}: {st}.{f} is an Oid in shared memory that {MANIFEST} does not list")

if bad:
    print("check-shmem-key-release: a shared-memory slot keyed by a database or role "
          "is not given back at its drop or cleared at a new owner of its OID:")
    print("\n".join(bad))
    sys.exit(1)
print(f"check-shmem-key-release: OK ({len(listed)} Oid fields in shared memory listed)")
PY
