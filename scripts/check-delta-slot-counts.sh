#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-delta-slot-counts.sh -- the shared delta's counts are read with the
# build time they belong to.
#
# THE CLASS
#
# The shared buffer holds the changes since the newest base.  A build moves
# changes from the buffer into a new base, so "the buffer is empty" means
# "nothing is pending" only for a backend that has mapped that base, and only
# when no build is part way through.  A reader that takes the count by itself
# can find it empty while its own, older base lacks what the build took in,
# and answers without those rows, with no error.
#
# WHAT IT FLAGS (src/engine/csr/graph_store.c)
#
#   - a function that reads a slot's count or edge_count and neither takes
#     the slot's lock nor is listed below with its reason.  A reader without
#     the lock asks gs_slot_state(), graph_store_delta_count() or
#     graph_store_delta_edge_count()
#   - a function that empties the buffer (count = 0, or = what a build
#     keeps) without marking the slot for the readers that hold no lock:
#     gs_slot_change_begin() before, gs_slot_change_end() after
#   - a view of the pending changes used again by its snapshot's bounds
#     without asking that the transaction is the same one: a snapshot does
#     not list its own transaction, so a session's own commit changes none
#     of them
#
# KNOWN LIMITS: a function counts as holding the lock when it takes it
# anywhere; that the read is inside is the reviewer's to see.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import sys

SRC = "src/engine/csr/graph_store.c"
STATE, BEGIN, END, OPEN = ("gs_slot_state", "gs_slot_change_begin", "gs_slot_change_end",
                           "graph_store_delta_view_open")
READS = {
    STATE: "the reader the others use",
    "gs_group_write": "its caller, gs_group_lead, holds the lock",
    "graph_store_delta_needs_compaction": "decides when to build, not what a read answers",
    "gs_slot_outgrown": "decides when to build, not what a read answers",
    "graph_store_bound_databases": "lists the databases with a store for the janitor",
    "graph_store_janitor_candidates": "lists the databases due a build",
    "graph_store_info_pg": "reports the buffer's size",
    "graph_store_health_pg": "reports the buffer's size",
}
EMPTIES = {
    "gs_slot_clear": "the slot has no reader: it is changing hands",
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


missing = [f for f in (STATE, BEGIN, END, OPEN, *READS, *EMPTIES) if f not in fns]
if missing:
    print(f"check-delta-slot-counts: {SRC} lacks {', '.join(missing)} -- the "
          f"rule has nothing to read; update this check")
    sys.exit(1)

SLOT = r"\b(?:\w*slot|s|sl)\s*->\s*(?:count|edge_count)\b"
for name, (body, start) in fns.items():
    reads = [m for m in re.finditer(SLOT, body)
             if not re.match(r"\s*=(?!=)", body[m.end():])]
    locked = (name.endswith("_locked") or
              re.search(r"LWLockAcquire\s*\(\s*\w+\s*->\s*lock\b", body) or
              "gs_slot_lock_publish" in body)
    if reads and not locked and name not in READS:
        bad.append(f"{SRC}:{line_of(start + reads[0].start())}: {name}() reads a "
                   f"slot's count without its lock -- ask {STATE}() or "
                   f"graph_store_delta_count()")
    empties = re.search(r"\b(?:\w*slot|s|sl)\s*->\s*count\s*=\s*(?:0|keep)\s*;", body)
    if empties and name not in EMPTIES:
        b, e = body.find(BEGIN + "("), body.rfind(END + "(")
        if b < 0 or b > empties.start() or e < empties.end():
            bad.append(f"{SRC}:{line_of(start + empties.start())}: {name}() empties "
                       f"the buffer outside {BEGIN}() and {END}()")

view = fns[OPEN][0]
for m in re.finditer(r"snap_xcnt\s*==", view):
    cond = view[view.rfind("else if", 0, m.start()):view.find("{", m.start())]
    if "snap_lxid" not in cond:
        bad.append(f"{SRC}:{line_of(fns[OPEN][1] + m.start())}: {OPEN}() uses a view "
                   f"again by its snapshot's bounds and not its transaction (snap_lxid)")

if bad:
    print("check-delta-slot-counts: a reader could take a build's changes for none:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-delta-slot-counts: OK -- the slot's counts are read under its lock or "
      f"through {STATE}(), and emptied under its mark")
PY
