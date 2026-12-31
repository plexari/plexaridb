#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-fold-horizon.sh -- every stream a store build or a minor fold takes
# into a base or a segment passes the fold's admission.
#
# THE CLASS
#
# A base's rows (and a fold segment's) carry no transaction id: every
# snapshot sees them.  A writer publishes its delta entries at PRE_COMMIT
# or PRE_PREPARE, before it commits.  A build that folded the delta's
# whole leading run would therefore show a transaction whose snapshot
# predates a write that write once the new base was published (inserted
# rows appearing, deleted ones vanishing, updates showing); it would put
# a prepared transaction's write in the base before it committed, and
# keep a rolled-back one there for good.  A journal read that skipped a
# writer still in progress and recorded a position past it would lose
# that write when it committed.  A minor fold has the same hazards for
# its segments, and a build after a fold must take what the fold moved.
#
# THE RULE (src/engine/csr/graph_store.c)
#
# 1. Admission: gs_fold_admits(xid, others) requires the xid to precede
#    the other backends' bound and every snapshot of this backend to see
#    it.  gs_own_snapshots_see asks the active snapshot and the snapshot of
#    every query still running in this backend (an open cursor, a
#    statement calling the build) exactly; check-fold-snapshot-judge.sh
#    holds how that list is kept.  gs_fold_horizon_others() reads the
#    bound from this database's backends only (GetCurrentVirtualXIDs,
#    excludeXmin0); gs_fold_trim() reads the bound and cuts the candidates
#    at the first change gs_fold_admits refuses.
# 2. gs_build_delta_prefix: its journal read is GS_COLLECT_SETTLED (stops
#    at a writer in progress) from the base's own position, its buffer
#    branch stops at a writer in progress (TransactionIdIsInProgress), and
#    both branches end in gs_fold_trim.
# 3. graph_store_minor_fold_locked: reads GS_COLLECT_SETTLED, cuts with
#    gs_fold_trim, records fold_cut as the segment's journal position, and
#    copies nothing from the shared buffer (slot->entries).
# 4. graph_store_build_pg: takes the prefix from gs_build_delta_prefix and
#    reads no buffer entry itself; consumes fold_consume_n; the staging
#    enters only past gs_fold_admits; a hot edge property the build
#    captures through SQL is left marked changed when the fold held
#    changes back.
# 5. GS_COLLECT_SETTLED is used by those two fold functions only, and
#    replay (gs_sidecar_replay_locked) collects GS_COLLECT_LIVE, so a held
#    writer's entries are in the buffer when it commits.
# 6. The floor: a store with no base reads the journal from the floor a
#    TRUNCATE recorded, not from its start.  graph_store_truncate_trigger
#    writes the floor (gs_floor_write) before it unlinks the base (itself,
#    or through gs_truncate_store_files); gs_base_journal_pos_ex reads it
#    (gs_floor_read) when there is no base file; a build's publish
#    removes it.
# 7. A TRUNCATE reaches whatever replays the WAL: nothing but its journal
#    roll's record says the store was emptied, so
#    graph_store_truncate_trigger rolls with the truncate flag set, and
#    graph_store_redo_truncate, which redo runs for such a record, writes
#    the floor (gs_floor_write_at) before it unlinks the base.
#    test/tap/t/083_journal_roll_replay.pl compares a standby's answer.
# Pass a repository root to check another tree (scripts/check-rule-teeth.sh
# does, on a mutated copy).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import os, re, sys

root = sys.argv[1]
GS = "src/engine/csr/graph_store.c"
bad = []

with open(os.path.join(root, GS), encoding="utf-8", errors="replace") as f:
    src = f.read()


def strip(s):
    s = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), s, flags=re.S)
    return re.sub(r"//[^\n]*", "", s)


def body(t, name):
    m = re.search(r"^" + name + r"\s*\([^;{]*\)\s*\{", t, re.M)
    if not m:
        return None
    i, depth = m.end(), 1
    while i < len(t) and depth:
        depth += {"{": 1, "}": -1}.get(t[i], 0)
        i += 1
    return t[m.end():i]


t = strip(src)
flat = lambda b: " ".join(b.split())


def need(fn):
    b = body(t, fn)
    if b is None:
        bad.append(f"{GS}: {fn}() not found")
        return ""
    return flat(b)


# 1. admission
b = need("gs_fold_admits")
if b and not re.search(r"TransactionIdPrecedes\(xid, others\) && gs_own_snapshots_see\(xid\)", b):
    bad.append(f"{GS}: gs_fold_admits must require TransactionIdPrecedes(xid, others) "
               "&& gs_own_snapshots_see(xid)")
b = need("gs_own_snapshots_see")
if b and not ("XidInMVCCSnapshot(xid, GetActiveSnapshot())" in b
              and "XidInMVCCSnapshot(xid, gs_live[i].snapshot)" in b):
    bad.append(f"{GS}: gs_own_snapshots_see must ask the active snapshot and every running "
               "query's snapshot exactly (XidInMVCCSnapshot)")
b = need("gs_others_with_xmin_upto")
if b and not re.search(r"GetCurrentVirtualXIDs\(limit, true, false,", b):
    bad.append(f"{GS}: gs_others_with_xmin_upto must ask GetCurrentVirtualXIDs(limit, "
               "true (excludeXmin0), false (this database), ...)")
b = need("gs_fold_horizon_others")
if b and "gs_others_with_xmin_upto(" not in b:
    bad.append(f"{GS}: gs_fold_horizon_others must read the other backends' xmins")
b = need("gs_fold_trim")
if b and not ("gs_fold_horizon_others()" in b and "gs_fold_admits(" in b):
    bad.append(f"{GS}: gs_fold_trim must read gs_fold_horizon_others() and cut at the first "
               "change gs_fold_admits refuses")

# 2. the build's prefix
b = need("gs_build_delta_prefix")
if b:
    calls = re.findall(r"gs_journal_collect\(([^;]*?)\);", b)
    if not calls or any("GS_COLLECT_SETTLED" not in c for c in calls):
        bad.append(f"{GS}: gs_build_delta_prefix must read the journal GS_COLLECT_SETTLED only")
    if "gs_base_journal_pos_ex(&header_pos, false)" not in b:
        bad.append(f"{GS}: gs_build_delta_prefix must read from the base's own position "
                   "(gs_base_journal_pos_ex(..., false)): a build does not read segments")
    if b.count("gs_fold_trim(") < 2:
        bad.append(f"{GS}: both branches of gs_build_delta_prefix must cut with gs_fold_trim")
    if len(re.findall(r"admitted = gs_fold_trim_waiting\(\w+, gs_fold_trim\(\w+, \w+, others\), waiting_nodes\);", b)) != 2:
        bad.append(f"{GS}: both branches of gs_build_delta_prefix must cut at a relationship of a "
                   "waiting node, or the build loses it")
    if "TransactionIdIsInProgress(" not in b:
        bad.append(f"{GS}: gs_build_delta_prefix's buffer branch must stop at a writer in progress")
    if "gs_journal_collect_committed(" in b:
        bad.append(f"{GS}: gs_build_delta_prefix must not collect COMMITTED: it passes over a "
                   "writer in progress and records a position past it")

# 3. the minor fold
b = need("graph_store_minor_fold_locked")
if b:
    if not re.search(r"gs_journal_collect\([^;]*GS_COLLECT_SETTLED", b):
        bad.append(f"{GS}: graph_store_minor_fold_locked must read the journal GS_COLLECT_SETTLED")
    if "gs_fold_trim(" not in b:
        bad.append(f"{GS}: graph_store_minor_fold_locked must cut with gs_fold_trim")
    if not re.search(r"fp\.journal_seq = fold_cut\.seq;", b) or \
            not re.search(r"fp\.journal_offset = fold_cut\.offset;", b):
        bad.append(f"{GS}: the segment must record fold_cut as its journal position")
    if re.search(r"slot->entries", b) or "gs_journal_collect_committed(" in b:
        bad.append(f"{GS}: graph_store_minor_fold_locked must take nothing from the buffer or "
                   "a COMMITTED collect")
b = need("graph_store_minor_fold_internal")
if b and "LWLockConditionalAcquire(slot->build_lock" not in b:
    bad.append(f"{GS}: the minor fold must hold the build's lock")

# 4. the build
b = need("graph_store_build_pg")
if b:
    if re.search(r"->entries\s*[\[,+)]", b):
        bad.append(f"{GS}: graph_store_build_pg reads the shared buffer itself; the prefix "
                   "comes from gs_build_delta_prefix only")
    if b.count("gs_build_delta_prefix(") < 1:
        bad.append(f"{GS}: graph_store_build_pg must take its prefix from gs_build_delta_prefix")
    if "delta_consume_prefix(fold_consume_n" not in b:
        bad.append(f"{GS}: graph_store_build_pg must consume fold_consume_n entries")
    if b.count("waiting_nodes = gs_staged_node_ids(staging_oid);") != 2 or \
            b.find("waiting_nodes = gs_staged_node_ids(") > b.find("gs_build_delta_prefix("):
        bad.append(f"{GS}: a build that leaves the staging must read its node ids before it takes "
                   "the prefix")
    st = b.find("pdb_nodes_staging")
    tr = b.find("TRUNCATE %s")
    if st < 0 or tr < 0 or "gs_fold_admits(" not in b[st:tr]:
        bad.append(f"{GS}: the staging must pass gs_fold_admits before the build reads and "
                   "empties it")
    if st < 0 or tr < 0 or not re.search(
            r"if \(hz_rows > 0 && IsInTransactionBlock\(true\)\) ereport\( ?ERROR",
            re.sub(r"\s+", " ", b[st:tr])):
        bad.append(f"{GS}: a build in a transaction block must be refused while nodes are staged: "
                   "a rollback does not take them out of the published base")
    if not re.search(r"if \(fold_held_n > 0\) hot_emeta_loc\[hpf\]\.clean = 0;", b):
        bad.append(f"{GS}: a hot edge property captured through SQL must be left dirty when "
                   "the fold held changes back")

# 5. who reads SETTLED, and replay
spans = []
for m in re.finditer(r"^(\w+)\s*\([^;{]*\)\s*\{", t, re.M):
    i, depth = m.end(), 1
    while i < len(t) and depth:
        depth += {"{": 1, "}": -1}.get(t[i], 0)
        i += 1
    spans.append((m.end(), i, m.group(1)))
for m in re.finditer(r"GS_COLLECT_SETTLED", t):
    owner = next((n for a, z, n in spans if a <= m.start() < z), None)
    if owner not in (None, "gs_build_delta_prefix", "graph_store_minor_fold_locked",
                     "gs_collect_cb", "gs_journal_collect"):
        bad.append(f"{GS}: {owner} uses GS_COLLECT_SETTLED; only the two folds may")
b = need("gs_sidecar_replay_locked")
if b and "GS_COLLECT_LIVE" not in b:
    bad.append(f"{GS}: replay must collect GS_COLLECT_LIVE: a held writer's entries belong in "
               "the buffer when it commits")

# 6. the floor
b = need("graph_store_truncate_trigger")
if b:
    w = b.find("gs_floor_write(")
    u = b.find("unlink(graph_store_path())")
    if u < 0:
        u = b.find("gs_truncate_store_files(")
    if w < 0 or u < 0 or w > u:
        bad.append(f"{GS}: graph_store_truncate_trigger must write the floor (gs_floor_write) "
                   "before it unlinks the base: a build with no base would read the journal "
                   "from its start and bring the truncated changes back")
b = need("gs_base_journal_pos_ex")
if b and not re.search(r"if \(fd < 0\) \{ \(void\) gs_floor_read\(pos\); return; \}", b):
    bad.append(f"{GS}: gs_base_journal_pos_ex must read the floor when there is no base file")
b, p = need("graph_store_build_pg"), need("gs_build_place_base")
if b and p and ("gs_build_place_base(" not in b or "unlink(graph_store_floor_path())" not in p):
    bad.append(f"{GS}: a build's publish must remove the floor its base supersedes")

# 7. a TRUNCATE in the WAL
b = need("graph_store_truncate_trigger")
if b and not re.search(r"gs_journal_roll\([^;]*, true\);", b):
    bad.append(f"{GS}: graph_store_truncate_trigger must roll the journal with the truncate "
               "flag set: a standby or a restored backup learns of the TRUNCATE from the "
               "roll's record alone")
b = need("graph_store_redo_truncate")
if b:
    w = b.find("gs_floor_write_at(")
    u = b.find("unlink(base)")
    if w < 0 or u < 0 or w > u:
        bad.append(f"{GS}: graph_store_redo_truncate must write the floor (gs_floor_write_at) "
                   "before it unlinks the base: a load with no base would read the journal "
                   "from its start and bring the truncated changes back")

if bad:
    print("check-fold-horizon: a fold can take in a change some snapshot does not see, or lose one:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print("check-fold-horizon: OK (the build's prefix, the staging, the minor fold, replay and the "
      "TRUNCATE floor pass the fold's admission)")
PY
