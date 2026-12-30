#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-store-truncate-order.sh -- a TRUNCATE empties the graph store in
# one section, holds the relationship tables first, and a reader holding a
# base from before it refuses.
#
# THE CLASS
#
# A reader assembles its graph from a mapped base and the changes since
# it.  A TRUNCATE of pdb_nodes empties the store: the base, its segments
# and the shared buffer go, the journal rolls, the build time moves.  Done
# apart, these steps let a backend meet states no TRUNCATE leaves: the
# time moved and the buffer emptied with the old base still on disk
# (mapped then, the old base reads as current with nothing over it), or
# the buffer's "replayed" mark cleared with the old base there (a backend
# binding the slot replays the old base's changes into the emptied
# buffer).  The relationship tables have no foreign key to the nodes, so
# unless the TRUNCATE locks them, a reader of them alone goes on while the
# store is emptied; locked late, after the tables that hang off the
# nodes, they let a reader of the topology that goes on to pdb_edge_scope
# deadlock with it.  And a reader that pins a base without a table lock
# (the label probes) must refuse, or it reads its old base plus every
# change after the TRUNCATE: truncated nodes back beside the new ones
# (the isolation spec store_truncate_readers.spec holds this).
#
# THE RULE (src/engine/csr/graph_store.c, src/engine/storage/membership_guard.c)
#
# 1. unlink(graph_store_path()) appears in gs_truncate_store_files only.
#    (The cache-mode empty build unlinks a copy of the path when the
#    topology is a heap table; it is not the store's TRUNCATE.)
# 2. gs_truncate_store_files, in this order: the slot lock taken
#    exclusive, the base unlinked, its segments unlinked, the buffer
#    emptied (with gs_delta_transition_inval), the "replayed" mark kept
#    true, the TRUNCATE count moved, the build time stamped, the lock
#    released.
# 3. graph_store_truncate_trigger calls gs_truncate_store_files and
#    neither graph_store_invalidate nor delta_clear.
# 4. The BEFORE TRUNCATE guard (pdb_scope_truncate_guard) calls
#    graph_store_truncate_hold_tables.
# 5. gs_delta_index_build refuses a mapping behind a TRUNCATE (an
#    `if (behind && slot->truncations != gs.loaded_truncations)` that
#    calls the refusal) before it reads the journal from the mapped base's
#    position (gs_mapped_journal_pos), and the refusal raises 40001.
# 6. A parallel leader refuses a base from before a TRUNCATE before it
#    names it for its workers (pdb_tam_note_parallel_leader calls
#    graph_store_refuse_behind_truncate before graph_store_mapped_build_id).
# 7. A build that read the graph before a TRUNCATE does not put its base in
#    place after it.  gs_build_place_base compares the TRUNCATE's steps
#    (truncate_steps), renames the new base and removes the floor in one
#    section under the slot lock; the floor's path is unlinked nowhere
#    else; the build records the steps in the section that records its
#    journal position; a TRUNCATE's redo moves them before it writes the
#    floor; and a TRUNCATE moves them both when it rolls the journal
#    and when it removes the base.
set -euo pipefail
cd "${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - <<'PY'
import glob, re, sys

GS = "src/engine/csr/graph_store.c"
MG = "src/engine/storage/membership_guard.c"
bad = []


def strip_comments(src):
    out, i, n = [], 0, len(src)
    while i < n:
        if src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append("".join("\n" if c == "\n" else " " for c in src[i:j]))
            i = j
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        else:
            out.append(src[i])
            i += 1
    return "".join(out)


def body(code, name):
    m = re.search(r"^%s\s*\(" % re.escape(name), code, re.M)
    if not m:
        return None, -1
    brace = code.find("{", m.end())
    i, depth = brace + 1, 1
    while i < len(code) and depth:
        depth += {"{": 1, "}": -1}.get(code[i], 0)
        i += 1
    return code[brace:i], brace


gs = strip_comments(open(GS).read())

# 1.
helper, start = body(gs, "gs_truncate_store_files")
if helper is None:
    bad.append(f"{GS}: gs_truncate_store_files is gone")
for path in sorted(glob.glob("src/**/*.c", recursive=True)):
    code = gs if path == GS else strip_comments(open(path).read())
    for m in re.finditer(r"\bunlink\s*\(\s*graph_store_path\s*\(\s*\)\s*\)", code):
        if path == GS and helper is not None and start <= m.start() < start + len(helper):
            continue
        bad.append(f"{path}:{code.count(chr(10), 0, m.start()) + 1}: the base is unlinked outside "
                   "gs_truncate_store_files")

# 2.
if helper is not None:
    steps = [("the slot lock taken exclusive", r"LWLockAcquire\s*\(\s*s->lock\s*,\s*LW_EXCLUSIVE\s*\)"),
             ("the base unlinked", r"\bunlink\s*\(\s*graph_store_path\s*\(\s*\)\s*\)"),
             ("its segments unlinked", r"\.seg%d\"[^;]*;\s*\(void\)\s*unlink\s*\(\s*seg_path\s*\)"),
             ("the buffer emptied", r"s->count\s*=\s*0\s*;"),
             ("the buffer's readers told", r"\bgs_delta_transition_inval\s*\("),
             ("the replayed mark kept", r"s->sidecar_loaded\s*=\s*true\s*;"),
             ("the TRUNCATE count moved", r"s->truncations\s*\+\+"),
             ("the build time stamped", r"s->last_build_time\s*="),
             ("the lock released", r"LWLockRelease\s*\(\s*s->lock\s*\)")]
    at = -1
    for what, pat in steps:
        m = re.search(pat, helper[at + 1:])
        if not m:
            bad.append(f"{GS}: gs_truncate_store_files: {what} is missing or out of order")
            break
        at = at + 1 + m.start()

# 3.
trig, _ = body(gs, "graph_store_truncate_trigger")
if trig is None:
    bad.append(f"{GS}: graph_store_truncate_trigger is gone")
else:
    if not re.search(r"\bgs_truncate_store_files\s*\(", trig):
        bad.append(f"{GS}: graph_store_truncate_trigger does not call gs_truncate_store_files")
    for f in ("graph_store_invalidate", "delta_clear"):
        if re.search(r"\b%s\s*\(" % f, trig):
            bad.append(f"{GS}: graph_store_truncate_trigger calls {f} (the time and the buffer "
                       "move apart from the base)")

# 4.
guard, _ = body(strip_comments(open(MG).read()), "pdb_scope_truncate_guard")
if guard is None or not re.search(r"\bgraph_store_truncate_hold_tables\s*\(", guard):
    bad.append(f"{MG}: pdb_scope_truncate_guard does not call graph_store_truncate_hold_tables")

# 5.
build, _ = body(gs, "gs_delta_index_build")
if build is None:
    bad.append(f"{GS}: gs_delta_index_build is gone")
else:
    r = re.search(r"if\s*\(\s*behind\s*&&\s*slot->truncations\s*!=\s*gs\.loaded_truncations\s*\)"
                  r"\s*gs_refuse_truncated_since_mapped\s*\(\s*\)\s*;", build)
    j = re.search(r"\bgs_mapped_journal_pos\s*\(", build)
    if not r or not j or r.start() > j.start():
        bad.append(f"{GS}: gs_delta_index_build does not refuse a mapping behind a TRUNCATE "
                   "before it reads the journal from the mapped base")
refuse, _ = body(gs, "gs_refuse_truncated_since_mapped")
if refuse is None or not re.search(r"ereport\s*\(\s*ERROR\s*,\s*\(\s*errcode\s*\(\s*"
                                   r"ERRCODE_T_R_SERIALIZATION_FAILURE", refuse):
    bad.append(f"{GS}: gs_refuse_truncated_since_mapped does not raise a serialization failure")

# 6.
TAM = "src/engine/tam/graph_tam.c"
note, _ = body(strip_comments(open(TAM).read()), "pdb_tam_note_parallel_leader")
if note is None:
    bad.append(f"{TAM}: pdb_tam_note_parallel_leader is gone")
else:
    a = re.search(r"\bgraph_store_refuse_behind_truncate\s*\(", note)
    m = re.search(r"\bgraph_store_mapped_build_id\s*\(", note)
    if not a or not m or a.start() > m.start():
        bad.append(f"{TAM}: pdb_tam_note_parallel_leader names its base without refusing one "
                   "from before a TRUNCATE (graph_store_refuse_behind_truncate)")

# 7.
place, pstart = body(gs, "gs_build_place_base")
if place is None:
    bad.append(f"{GS}: gs_build_place_base is gone")
else:
    steps = [("the slot lock taken exclusive", r"LWLockAcquire\s*\(\s*s->lock\s*,\s*LW_EXCLUSIVE\s*\)"),
             ("the TRUNCATE's steps compared", r"s->truncate_steps\s*!=\s*steps_at_start"),
             ("the new base renamed", r"\brename\s*\(\s*graph_store_tmp_path\s*\(\s*\)"),
             ("the floor removed", r"\bunlink\s*\(\s*graph_store_floor_path\s*\(\s*\)\s*\)"),
             ("the lock released", r"LWLockRelease\s*\(\s*s->lock\s*\)")]
    at = -1
    for what, pat in steps:
        m = re.search(pat, place[at + 1:])
        if not m:
            bad.append(f"{GS}: gs_build_place_base: {what} is missing or out of order")
            break
        at = at + 1 + m.start()
    for m in re.finditer(r"\b(?:unlink\s*\(\s*graph_store_floor_path|rename\s*\(\s*graph_store_tmp_path)\s*\(", gs):
        if not pstart <= m.start() < pstart + len(place):
            bad.append(f"{GS}:{gs.count(chr(10), 0, m.start()) + 1}: a base put in place, or the floor "
                       "removed, outside gs_build_place_base")
redo, _ = body(gs, "graph_store_redo_truncate")
if redo is None or not re.search(r"truncate_steps\s*\+\+.*?gs_floor_write_at\s*\(.*?truncate_steps\s*\+\+",
                                 redo, re.S):
    bad.append(f"{GS}: graph_store_redo_truncate does not move truncate_steps before it writes the "
               "floor and again when it removes the base")
if not re.search(r"pre_build_truncate_steps\s*=\s*build_slot->truncate_steps\s*;"
                 r"(?:(?!LWLockRelease).)*?gs_journal_tail_pos\s*\([^;]*&pre_build_journal_pos", gs, re.S):
    bad.append(f"{GS}: the build does not record truncate_steps with its journal position")
if helper is not None and not re.search(r"s->truncate_steps\s*\+\+", helper):
    bad.append(f"{GS}: gs_truncate_store_files does not move truncate_steps")
if trig is not None and not re.search(r"gs_journal_roll\s*\([^;]*;.*?slot->truncate_steps\s*\+\+\s*;\s*"
                                      r"LWLockRelease\s*\(\s*slot->lock", trig, re.S):
    bad.append(f"{GS}: graph_store_truncate_trigger does not move truncate_steps with the journal's roll")

if bad:
    print("check-store-truncate-order: a TRUNCATE empties the store apart, or a reader crosses one:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-store-truncate-order: OK (one section under the slot lock, the relationship tables "
      "held first, a reader behind a TRUNCATE refuses, a build behind one discards its base)")
PY
