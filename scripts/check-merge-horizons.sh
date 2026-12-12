#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# MERGE under REPEATABLE READ refuses when a creator of its pattern may be
# hidden from its snapshot.  The creators live in one shared-memory table
# for the whole server, and each set of it keeps horizons: the highest xid
# of a creator the set forgot.  A horizon belongs to a database -- a
# creator in one database is no reason to refuse a MERGE in another -- so
# a set's horizons are reached only through merge_horizon_of(), which
# picks the one for a database:
#   - only that function and the initialisation index the array, and the
#     latter walks every bucket;
#   - merge_horizon_of() uses the database it is given;
#   - the displacement folds into the displaced entry's database, and the
#     check reads the checking database's.
# The table is empty after a restart, and a transaction prepared before it
# may still commit a creation.  That is no horizon: the check asks whether
# the snapshot saw a transaction from before the restart in progress that
# has committed since (merge_restart_hides_creator), wherever it consults
# the horizon, so a lone MERGE after a restart is not refused and a
# prepared creator is not missed.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - src/query/cypher/cypher_merge_lock.c <<'PY'
import re, sys

path = sys.argv[1]
src = open(path).read()
bad = []

def body_of(name):
    m = re.search(r"^" + name + r"\([^)]*\)\n\{\n(.*?)^\}", src, re.S | re.M)
    return m.group(1) if m else None

allowed = {"merge_horizon_of": None, "merge_shmem_startup": "PDB_MERGE_HORIZON_BUCKETS"}
for m in re.finditer(r"horizon\s*\[", src):
    if src.count("\n", 0, m.start()) and re.match(r"\s*pg_atomic_uint64 horizon\[", src[src.rfind("\n", 0, m.start()) + 1:]):
        continue                # the declaration
    owner = None
    for name in allowed:
        b = body_of(name)
        if b is None:
            bad.append(f"{path}: {name} not found")
        elif b in src and src.index(b) <= m.start() < src.index(b) + len(b):
            owner = name
    if owner is None:
        line = src.count("\n", 0, m.start()) + 1
        bad.append(f"{path}:{line}: a set's horizon indexed outside merge_horizon_of")
for name, loop in allowed.items():
    b = body_of(name) or ""
    if loop and "b < " + loop not in b:
        bad.append(f"{path}: {name} does not walk every horizon of a set")
of = body_of("merge_horizon_of") or ""
if not re.search(r"horizon\[[^\]]*\bdbid\b", of, re.S):
    bad.append(f"{path}: merge_horizon_of picks a horizon without the database")
rec = body_of("merge_record_one") or ""
if "merge_horizon_of(set, slot->dbid)" not in rec:
    bad.append(f"{path}: a displaced creator is not folded into its own database's horizon")
chk = body_of("merge_check_unseen") or ""
if "merge_horizon_of(set, dbid)" not in chk:
    bad.append(f"{path}: the check does not read its own database's horizon")
if "if (need_horizon && xmin_full < bound && merge_restart_hides_creator(snap, bound))\n        merge_refuse(true);" not in chk:
    bad.append(f"{path}: the check does not ask about a creator prepared before the restart")
hid = body_of("merge_restart_hides_creator") or ""
if " ".join(hid.split()).count("if (!TransactionIdIsInProgress(xid)) { if (!TransactionIdDidCommit(xid)) continue; /* rolled back: never asked about again */ hidden = true; }") != 1:
    bad.append(f"{path}: a transaction from before the restart that committed is not reported")
bnd = body_of("merge_restart_bound") or ""
if "ReadNextFullTransactionId()" not in bnd:
    bad.append(f"{path}: the restart bound is not the next xid at first use")

if bad:
    print("check-merge-horizons: FAILED")
    print("\n".join(bad))
    sys.exit(1)
print("check-merge-horizons: a creator set's horizons are picked by database, "
      "in one function; the fold and the check both go through it")
PY
