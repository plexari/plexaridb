#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-node-insert-lock.sh -- node inserts of different ids never wait on
# each other, two inserts of one id still make one node, and every store
# table's insert keeps its key unique across transactions.
#
# THE CLASS
#
# Node row locks are striped: an id's lock is one of PDB_NODE_LOCK_STRIPES
# locks, chosen by node_id modulo the stripe count.  A node insert that held
# its stripe at ExclusiveLock to the end of its transaction would make
# different ids sharing a stripe queue behind each other; a transaction
# inserting more nodes than there are stripes would hold every stripe, and
# two bulk inserts would deadlock.  So the insert takes its stripe at
# AccessShareLock, and two inserts of one id are kept to one node by a lock
# on the exact id and by the store's identity check at commit.
#
# THE RULE
#
#  1. pdb_tam_tuple_insert (src/engine/tam/graph_tam.c) takes the node's
#     stripe at AccessShareLock only, then the id's mark
#     (pdb_tam_node_insert_mark), then the claimed check
#     graph_store_node_id_held(nid, true).
#  2. pdb_tam_node_insert_mark locks the exact id (both halves) under
#     PDB_NODE_INSERT_LOCK_FIELD through pdb_lock_mark
#     (src/engine/storage/plexaridb.c), which keeps at most
#     PDB_NODE_INSERT_MARKS and past them still waits on a holder: it skips
#     the lock only when GetLockConflicts finds none, and releases it.
#  3. The store's identity check covers node inserts
#     (src/engine/csr/graph_store.c): gs_claim_meets reads a NODE_ADD as a
#     node claim, and both publishes push the node claims into the ring.
#
#  4. A payload insert takes the relationship id's mark
#     (pdb_tam_payload_mark: the exact id under
#     PDB_PAYLOAD_INSERT_LOCK_FIELD, through pdb_lock_mark), then
#     graph_store_payload_held, which reads the latest committed state, not
#     the statement's snapshot, and claims the id.  A payload delete takes
#     the mark too.  The commit's identity check covers payload claims:
#     gs_claim_meets reads a journal payload version as one, and both
#     publishes push them into the ring above PDB_PAYLOAD_CLAIM_BIT; a
#     group's leader compares each member's payload claims with the
#     payload versions of the members it accepted before it; and only a
#     payload's insert claims, not its update or removal
#     (gs_claim_entry_meets and gs_group_check test GS_PROPS_IS_INSERT).
#  5. Every store kind (each PDB_TAM_KIND_* but NONE) has its insert's
#     claimed identity check in pdb_tam_tuple_insert, listed below; a new
#     kind fails until it is given one.  Two transactions inserting one key
#     unseen by each other would otherwise both commit, and the later
#     write would silently replace the earlier.
#  6. Every edge property version says what it did (graph_journal.h,
#     GS_PROPS_INSERT, GS_PROPS_UPDATE, GS_PROPS_UNKNOWN): every call of
#     graph_store_edge_props_stage and graph_store_edge_props_write names
#     its kind as its last argument, GS_PROPS_INSERT or GS_PROPS_UPDATE, or
#     the kind pdb_tam_payload_write_begin decided, and the table's insert
#     passes GS_PROPS_INSERT.  pdb_edge_props_write and pdb_edge_props_delete
#     call pdb_tam_payload_write_begin, which takes the relationship's write
#     lock and the payload's mark, then graph_store_payload_write_kind,
#     which claims unless a committed or own payload stands.  The kind
#     reaches the WAL (pdb_csr_log_props writes the caller's), and a journal
#     scan refuses a kind it does not know (gs_journal_entry_declared in
#     gs_journal_scan_file).  A version staged with no kind would be read as
#     an update and claim nothing, which is how a payload is silently
#     replaced.
#
# node_insert_concurrent, payload_insert_concurrent and payload_claim_paths
# (isolation) hold the behaviour.  Pass a
# repository root to check another tree.  Exit 0 when clean, 1 otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, sys


def load(f):
    raw = open(f, encoding="utf-8").read()
    return re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), raw, flags=re.S)


def body(t, name):
    m = re.search(r"^" + name + r"\(([^;{]*?)\)\s*\{", t, re.M)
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
T = "src/engine/tam/graph_tam.c"
t = load(T)
ins = body(t, "pdb_tam_tuple_insert")
if ins is None:
    bad.append(f"{T}: pdb_tam_tuple_insert is gone")
else:
    m = re.search(r"pdb_tam_node_lock\(rel, nid, (\w+), LockWaitBlock\);\s*"
                  r"pdb_tam_node_insert_mark\(nid\);\s*"
                  r"exists = graph_store_node_id_held\(nid, true\);", ins)
    if not m or m.group(1) != "AccessShareLock":
        bad.append(f"{T}: the node insert must take its stripe at AccessShareLock, then the id's "
                   "mark, then graph_store_node_id_held(nid, true)")
mk = body(t, "pdb_tam_node_insert_mark")
if mk is None or not re.search(r"SET_LOCKTAG_ADVISORY\(tag, MyDatabaseId,\s*\(uint32\) \(\(\(uint64\) node_id\) >> 32\),"
                               r"\s*\(uint32\) \(\(uint64\) node_id & 0xFFFFFFFF\),\s*PDB_NODE_INSERT_LOCK_FIELD\);"
                               r"[\s\S]*pdb_lock_mark\(&tag, &pdb_node_marks, PDB_NODE_INSERT_MARKS\);", mk):
    bad.append(f"{T}: pdb_tam_node_insert_mark must lock the exact id and keep at most "
               "PDB_NODE_INSERT_MARKS (pdb_lock_mark)")
L = "src/engine/storage/plexaridb.c"
lm = body(load(L), "pdb_lock_mark")
if lm is None or not re.search(
        r"if \(\*marks >= cap\)\s*\{[\s\S]*?GetLockConflicts\(tag, ExclusiveLock, &count\);"
        r"[\s\S]*?if \(count == 0\)\s*return;\s*\}\s*"
        r"r = LockAcquire\(tag, ExclusiveLock, false, false\);[\s\S]*?"
        r"if \(\*marks < cap\)\s*\(\*marks\)\+\+;\s*else\s*\(void\) LockRelease\(tag, ExclusiveLock, false\);", lm):
    bad.append(f"{L}: pdb_lock_mark must keep at most cap marks, and past them skip the lock "
               "only when GetLockConflicts finds no holder, releasing it otherwise")
S = "src/engine/csr/graph_store.c"
g = load(S)
meets = body(g, "gs_claim_meets")
if meets is None or not re.search(r"if \(op == DELTA_OP_NODE_ADD && edge_id > 0\)\s*\{\s*op = DELTA_OP_ADD;\s*"
                                  r"edge_id = -edge_id;", meets):
    bad.append(f"{S}: gs_claim_meets must read a journal NODE_ADD as a node claim")
solo = body(g, "gs_publish_solo")
if solo is None or "e->edge_id = -*id;" not in solo:
    bad.append(f"{S}: gs_publish_solo must push the transaction's node claims into the ring")
if "e->edge_id = r->ids[i];" not in g:
    bad.append(f"{S}: the group publish must push its members' node claims into the ring")

# 4
pm = body(t, "pdb_tam_payload_mark")
if pm is None or not re.search(r"SET_LOCKTAG_ADVISORY\(tag, MyDatabaseId,\s*\(uint32\) \(\(\(uint64\) edge_id\) >> 32\),"
                               r"\s*\(uint32\) \(\(uint64\) edge_id & 0xFFFFFFFF\),\s*PDB_PAYLOAD_INSERT_LOCK_FIELD\);"
                               r"[\s\S]*pdb_lock_mark\(&tag, &pdb_payload_marks, PDB_NODE_INSERT_MARKS\);", pm):
    bad.append(f"{T}: pdb_tam_payload_mark must lock the exact relationship id and keep at most "
               "PDB_NODE_INSERT_MARKS (pdb_lock_mark)")
if ins is not None and not re.search(r"pdb_tam_payload_mark\(pl_id\);\s*if \(graph_store_payload_held\(pl_id\)\)", ins):
    bad.append(f"{T}: the payload insert must take the id's mark, then graph_store_payload_held(pl_id)")
dl = body(t, "pdb_tam_tuple_delete")
if dl is None or not re.search(r"pdb_tam_payload_mark\(pl_id\);\s*graph_store_edge_props_stage\(pl_id, NULL", dl):
    bad.append(f"{T}: the payload delete must take the id's mark before it stages the removal")
held = body(g, "graph_store_payload_held")
if held is None or "graph_store_delta_view_open_committed(SnapshotAny)" not in held \
        or "gs_payload_claim_add(edge_id)" not in held or "gs_claim_begin()" not in held:
    bad.append(f"{S}: graph_store_payload_held must read the latest committed state "
               "(a committed view on SnapshotAny) and claim the id")
if meets is None or not re.search(r"if \(op == DELTA_OP_PROPS && edge_id > 0 && edge_id < PDB_PAYLOAD_CLAIM_BIT\)\s*\{\s*"
                                  r"op = DELTA_OP_ADD;\s*edge_id \+= PDB_PAYLOAD_CLAIM_BIT;", meets) \
        or "gs_payload_claim_holds(edge_id - PDB_PAYLOAD_CLAIM_BIT)" not in meets:
    bad.append(f"{S}: gs_claim_meets must read a journal payload version as a payload claim")
if solo is None or "e->edge_id = *id + PDB_PAYLOAD_CLAIM_BIT;" not in solo:
    bad.append(f"{S}: gs_publish_solo must push the transaction's payload claims into the ring")
gc = body(g, "gs_group_check")
if gc is None or not re.search(r"ge->op == DELTA_OP_PROPS[^{]*GS_PROPS_IS_INSERT\(ge->edge_type\)[^{]*"
                              r"gs_group_holds\(r, ge->edge_id \+ PDB_PAYLOAD_CLAIM_BIT\)", gc):
    bad.append(f"{S}: gs_group_check must compare the accepted members' payload inserts "
               "(GS_PROPS_IS_INSERT) with the member's payload claims")
em = body(g, "gs_claim_entry_meets")
if em is None or not re.search(r"if \(e->op == DELTA_OP_PROPS &&\s*\(GS_PROPS_IS_TOMBSTONE\(e\) \|\| "
                              r"!GS_PROPS_IS_INSERT\(e->edge_type\)\)\)\s*return 0;", em):
    bad.append(f"{S}: gs_claim_entry_meets must read only a payload's insert as a claim, "
               "not its removal or update (GS_PROPS_IS_INSERT)")
if "if (r->ids[i] >= 0 && r->ids[i] < PDB_PAYLOAD_CLAIM_BIT)" not in g:
    bad.append(f"{S}: the group publish must push its members' payload claims into the ring")
# 5
KIND_CHECK = {
    "TOPOLOGY": r"graph_store_edge_id_held\(edge_id, true\)",
    "NODE": r"graph_store_node_id_held\(nid, true\)",
    "PAYLOAD": r"graph_store_payload_held\(pl_id\)",
}
H = "src/include/plexaridb.h"
kinds = [k for k in re.findall(r"#define\s+PDB_TAM_KIND_(\w+)\s", open(H, encoding="utf-8").read()) if k != "NONE"]
if len(kinds) < 3:
    bad.append(f"{H}: found {len(kinds)} store kinds -- update this check")
for k in kinds:
    if k not in KIND_CHECK:
        bad.append(f"{H}: store kind {k} has no insert identity check listed here: give its insert "
                   "a claimed check (a mark and the latest committed state) and list it")
    elif ins is not None and not re.search(KIND_CHECK[k], ins):
        bad.append(f"{T}: the {k} insert does not make its identity check ({KIND_CHECK[k]})")

# 6
KINDS = {"GS_PROPS_INSERT", "GS_PROPS_UPDATE", "kind", "pdb_tam_payload_write_begin(edge_id, false)"}


def calls(text, name):
    """The argument lists of every call of name (not its definition)."""
    out = []
    for m in re.finditer(r"(?<![\w])" + name + r"\(", text):
        line_start = text.rfind("\n", 0, m.start()) + 1
        if m.start() == line_start:
            continue            # the definition, at the start of its line
        depth, j, args, cur = 0, m.end() - 1, [], ""
        while j < len(text):
            c = text[j]
            if c == "(":
                depth += 1
                if depth > 1:
                    cur += c
            elif c == ")":
                depth -= 1
                if depth == 0:
                    args.append(cur.strip())
                    break
                cur += c
            elif c == "," and depth == 1:
                args.append(cur.strip())
                cur = ""
            else:
                cur += c
            j += 1
        out.append(args)
    return out


import glob
srcs = {f: load(f) for f in glob.glob("src/**/*.c", recursive=True)}
seen = 0
for f, text in srcs.items():
    for fn in ("graph_store_edge_props_stage", "graph_store_edge_props_write"):
        for args in calls(text, fn):
            seen += 1
            last = re.sub(r"\s+", " ", args[-1]) if args else ""
            if last not in KINDS:
                bad.append(f"{f}: a call of {fn} must name the version's kind last "
                           f"(GS_PROPS_INSERT or GS_PROPS_UPDATE), not {last!r}")
if seen < 6:
    bad.append(f"found {seen} calls of the property-version writers -- update this check")
if ins is not None and not re.search(r"graph_store_edge_props_stage\(pl_id,[^;]*false, GS_PROPS_INSERT\);", ins):
    bad.append(f"{T}: the payload insert must stage its version as GS_PROPS_INSERT")
wb = body(t, "pdb_tam_payload_write_begin")
if wb is None or not re.search(r"pdb_tam_lock_edge_for_write\(edge_id, true\);\s*pdb_tam_payload_mark\(edge_id\);"
                               r"[\s\S]*return graph_store_payload_write_kind\(edge_id\);", wb):
    bad.append(f"{T}: pdb_tam_payload_write_begin must take the relationship's write lock, then the "
               "payload's mark, then decide the kind through graph_store_payload_write_kind")
wk = body(g, "graph_store_payload_write_kind")
if wk is None or "gs_claim_begin()" not in wk or "gs_payload_claim_add(edge_id)" not in wk \
        or "!gs_view_payload_in_progress(v, edge_id)" not in wk \
        or "graph_store_delta_view_open_committed(SnapshotAny)" not in wk:
    bad.append(f"{S}: graph_store_payload_write_kind must read the latest committed state, take a "
               "writer still committing for no payload, and claim the id it stages as an insert")
for fn, arg in (("pdb_edge_props_write", "edge_id, false"), ("pdb_edge_props_delete", "PG_GETARG_INT64(0), true")):
    fb = body(g, fn)
    if fb is None or f"pdb_tam_payload_write_begin({arg})" not in fb:
        bad.append(f"{S}: {fn} must call pdb_tam_payload_write_begin({arg}) before it stages")
W = "src/engine/wal/pdb_csr_rmgr.c"
lp = body(load(W), "pdb_csr_log_props")
if lp is None or "rec.edge_type = edge_type;" not in lp:
    bad.append(f"{W}: pdb_csr_log_props must write the caller's kind into the record's edge_type")
J = "src/engine/csr/graph_journal.c"
sf = body(load(J), "gs_journal_scan_file")
if sf is None or not re.search(r"if \(!gs_journal_entry_declared\(&buf\[i\]\)\)\s*\{\s*st = GS_JOURNAL_BAD_FORMAT;", sf):
    bad.append(f"{J}: gs_journal_scan_file must refuse an entry of a kind it does not know "
               "(gs_journal_entry_declared, GS_JOURNAL_BAD_FORMAT)")

if bad:
    print("check-node-insert-lock: store inserts can queue, deadlock or duplicate:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print("check-node-insert-lock: ok")
PY
