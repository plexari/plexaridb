#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-edge-type-quota.sh -- every new relationship type is charged to its
# registrant, and no one can charge another.
#
# THE CLASS
#
# Relationship-type ids come from one registry shared by every tenant and
# graph, a fixed number of them, never released.  The registration runs as
# the catalog's owner (SECURITY DEFINER) and is granted to every edge
# writer, so without a quota one tenant can register types until no one can
# create a relationship of a new type.  The quota (plexaridb.edge_type_quota) holds
# only while every id is assigned in one place that charges the caller, and
# the caller is named by the engine, never by an argument.
#
# THE RULE
#
# 1. _pdb_edge_type_register (sql/extension/001_schema.sql) takes the type
#    name alone; it checks the quota (v_latest[3] >= v_latest[4]) before its
#    INSERT, the INSERT records registered_tenant and registered_role from
#    _pdb_edge_type_registrant_tenant() and _pdb_edge_type_registrant_role(),
#    and its ON CONFLICT branch records them too for a row charged to no one.
# 2. Nothing else under sql/, enterprise/sql/ or src/ inserts into
#    pdb_edge_types.
# 3. No SECURITY DEFINER function under sql/ or enterprise/sql/ calls
#    pdb_edge_type_id or _pdb_edge_type_register, but the registration
#    itself: a definer frame would be charged to its owner, who may be
#    exempt.
# 4. The key is computed in C (edge_type_lock.c) from the tenant setting or
#    GetOuterUserId, which a definer frame does not change -- never
#    GetUserId -- and _pdb_edge_type_latest charges the key it computes.
# 5. No lock every registrant shares: the registration refuses a name
#    outside plexaridb.allowed_edge_types before it locks anything, locks
#    its registrant (pdb_edge_type_lock keys on edge_type_registrant, never
#    on a constant), and reserves its id with _pdb_edge_type_reserve before
#    its INSERT -- which takes each id lock without waiting.
#
# Pass a repository root to check another tree (check-rule-teeth.sh does,
# on a mutated copy).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import os, re, subprocess, sys

root = sys.argv[1]
bad = []


def read(p):
    return open(os.path.join(root, p), encoding="utf-8", errors="replace").read()


def tracked(*paths):
    out = subprocess.run(["git", "-C", root, "ls-files", *paths],
                         capture_output=True, text=True).stdout.split()
    return [p for p in out if os.path.exists(os.path.join(root, p))]


SCHEMA = "sql/extension/001_schema.sql"
schema = read(SCHEMA)

# 1. The registration.
m = re.search(r"CREATE OR REPLACE FUNCTION _pdb_edge_type_register\(([^)]*)\)(.*?)\$\$;",
              schema, re.S)
if not m:
    bad.append(f"{SCHEMA}: _pdb_edge_type_register not found")
else:
    params, body = m.group(1), m.group(2)
    if params.strip() != "p_edge_type TEXT":
        bad.append(f"{SCHEMA}: _pdb_edge_type_register takes ({params.strip()}); "
                   "it takes the type name alone -- the registrant is the engine's to name")
    q = body.find("v_latest[3] >= v_latest[4]")
    ins = body.find("INSERT INTO pdb_edge_types")
    if q < 0 or ins < 0 or q > ins:
        bad.append(f"{SCHEMA}: _pdb_edge_type_register does not check the quota "
                   "(v_latest[3] >= v_latest[4]) before its INSERT")
    ins_m = re.search(r"INSERT INTO pdb_edge_types\s*\(([^)]*)\)\s*VALUES\s*\((.*?)\)\s*ON CONFLICT",
                      body, re.S)
    if not ins_m or not re.search(r"\bregistered_tenant\s*,\s*registered_role\b", ins_m.group(1)) or \
            not re.search(r"_pdb_edge_type_registrant_tenant\(\)\s*,\s*_pdb_edge_type_registrant_role\(\)\s*$",
                          ins_m.group(2).strip()):
        bad.append(f"{SCHEMA}: _pdb_edge_type_register's INSERT does not record registered_tenant and "
                   "registered_role from _pdb_edge_type_registrant_tenant() and "
                   "_pdb_edge_type_registrant_role()")
    for c in ("registered_tenant", "registered_role"):
        if not re.search(rf"{c} = CASE WHEN num_nonnulls\(pdb_edge_types\.registered_tenant,\s*"
                         rf"pdb_edge_types\.registered_role\) = 0\s*THEN EXCLUDED\.{c}\s*"
                         rf"ELSE pdb_edge_types\.{c} END", body):
            bad.append(f"{SCHEMA}: _pdb_edge_type_register's ON CONFLICT branch assigns an id "
                       f"without recording {c} for a row charged to no one")

# 2. One writer of the catalog.
INSERT = re.compile(r"INSERT\s+INTO\s+(plexaridb\.)?pdb_edge_types\b", re.I)
for p in tracked("sql", "enterprise/sql", "src"):
    if "/versions/" in p or "/generated/" in p or not p.endswith((".sql", ".c", ".h")):
        continue
    text = read(p)
    for r in INSERT.finditer(text):
        if p == SCHEMA and m and m.start(2) <= r.start() < m.end(2):
            continue
        line = text.count("\n", 0, r.start()) + 1
        bad.append(f"{p}:{line}: inserts into pdb_edge_types outside _pdb_edge_type_register "
                   "(an id no registrant is charged for)")

# 3. No definer frame registers a type.
CALL = re.compile(r"\b(pdb_edge_type_id|_pdb_edge_type_register)\s*\(")
FN = re.compile(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+([\w.]+)\s*\(", re.I)
for p in tracked("sql", "enterprise/sql"):
    if "/versions/" in p or not p.endswith(".sql"):
        continue
    text = read(p)
    starts = [(f.start(), f.group(1).split(".")[-1]) for f in FN.finditer(text)]
    for i, (s, name) in enumerate(starts):
        e = starts[i + 1][0] if i + 1 < len(starts) else len(text)
        chunk = text[s:e]
        # the function itself: through the close of its body's dollar quote
        q = re.search(r"\$(\w*)\$", chunk)
        if q:
            close = chunk.find(q.group(0), q.end())
            if close >= 0:
                tail = chunk[close:].split(";", 1)[0]
                chunk = chunk[:close] + tail
        if name in ("_pdb_edge_type_register", "pdb_edge_type_id"):
            continue
        if not re.search(r"\bSECURITY\s+DEFINER\b", chunk, re.I):
            continue
        hit = None
        for c in CALL.finditer(chunk):
            before = chunk[:c.start()]
            if re.search(r"FUNCTION\s+[\w.]*$", before):
                continue
            hit = c
            break
        if hit:
            line = text.count("\n", 0, s + hit.start()) + 1
            bad.append(f"{p}:{line}: SECURITY DEFINER function {name} registers relationship "
                       "types: it would be charged to its owner, who may be exempt")

# 4. The key.
LOCK = "src/engine/storage/edge_type_lock.c"
lock = re.sub(r"/\*.*?\*/", " ", read(LOCK), flags=re.S)
reg = re.search(r"\nedge_type_registrant\([^)]*\)\s*\{(.*?)\n\}", lock, re.S)
if not reg:
    bad.append(f"{LOCK}: edge_type_registrant not found")
else:
    if "GetOuterUserId()" not in reg.group(1) or re.search(r"\bGetUserId\(\)", reg.group(1)):
        bad.append(f"{LOCK}: edge_type_registrant must name the outer role (GetOuterUserId), "
                   "which a SECURITY DEFINER frame does not change -- not GetUserId")
latest = re.search(r"\npdb_edge_type_latest\([^)]*\)\s*\{(.*?)\n\}", lock, re.S)
if not latest or not re.search(r"edge_type_registrant\(&quota_applies\b", latest.group(1)) or \
        "PG_GETARG_DATUM(1)" in latest.group(1):
    bad.append(f"{LOCK}: _pdb_edge_type_latest must count the key edge_type_registrant "
               "computes, never one passed in")

# 5. No shared lock.
if m:
    body = m.group(2)
    al = body.find("IF v_allowed IS NOT NULL AND NOT (p_edge_type = ANY (v_allowed)) THEN")
    lk = body.find("PERFORM _pdb_edge_type_lock();")
    rs = body.find("_pdb_edge_type_reserve(")
    ins = body.find("INSERT INTO pdb_edge_types")
    if al < 0 or lk < 0 or al > lk:
        bad.append(f"{SCHEMA}: _pdb_edge_type_register does not refuse a name outside "
                   "plexaridb.allowed_edge_types before it locks")
    if rs < 0 or ins < 0 or rs > ins:
        bad.append(f"{SCHEMA}: _pdb_edge_type_register does not reserve its id "
                   "(_pdb_edge_type_reserve) before its INSERT")
lockfn = re.search(r"\npdb_edge_type_lock\([^)]*\)\s*\{(.*?)\n\}", lock, re.S)
if not lockfn or "edge_type_registrant(" not in lockfn.group(1) or \
        re.search(r"SET_LOCKTAG_ADVISORY\([^)]*,\s*0\s*,\s*0\s*,", lockfn.group(1)):
    bad.append(f"{LOCK}: pdb_edge_type_lock must lock the registrant (edge_type_registrant), "
               "not one key every registrant shares")
for fn, ret in (("pdb_edge_type_reserve", "_pdb_edge_type_reserve"),
                ("edge_type_lock_own_id", "edge_type_lock_own_id")):
    m = re.search(r"\n" + fn + r"\([^)]*\)\s*\{(.*?)\n\}", lock, re.S)
    if not m or re.search(r"LockAcquire\([^;]*false\s*,\s*false\s*\)", m.group(1)) or \
            not re.search(r"LockAcquire\([^;]*false\s*,\s*true\s*\)", m.group(1)):
        bad.append(f"{LOCK}: {ret} must take each id lock without waiting "
                   "(LockAcquire(..., dontWait = true))")

if bad:
    print("check-edge-type-quota: a relationship type could be registered uncharged, "
          "or charged to another:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-edge-type-quota: OK (one registration, charged to the engine's registrant key; "
      "no definer frame registers a type)")
PY
