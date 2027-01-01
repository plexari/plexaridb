#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-file-trailers.sh -- a file published by a rename ends in a trailer,
# and every reader of it checks that trailer.
#
# THE CLASS
#
# A file renamed over a live one is whole to a reader that opens it once.
# pg_rewind --source-server opens it again for every megabyte, so a rename
# between two of its reads leaves a copy with one file's beginning and
# another's end, which was then read with wrong rows and no error
# (src/include/pdb_file_trailer.h).
#
# WHAT IT CHECKS
#
# 1. Each function under src/ that calls rename() or durable_rename()
#    is listed in PUBLISHERS below, with either the function that writes the
#    file's trailer or the reason the file needs none: a file read in one
#    piece cannot be put together from two.
# 2. The writer named builds its trailer with pdb_file_trailer() and writes
#    it.
# 3. Each reader in READERS checks the trailer, and a projection's header is
#    accepted by projection_header_read alone, which checks it.
# 4. A fold segment is used only beside the base it names: its two readers
#    ask gs_segment_is_of_base, which compares the build id its writers
#    record.
# 5. A segment that is not read loses nothing: each journal roll prunes from
#    gs_retention_journal_pos, the base's own position, so the journal the
#    segments were written from stays until a build.
# 6. Each publisher, or the caller PLACED names for it, calls pg_fsync before
#    its rename (durable_rename does so itself).  A crash of the operating
#    system could otherwise keep the new name and lose pages behind it, which
#    a trailer does not show.  The
#    store's base skips the sync where plexaridb.csr_wal_enabled is off: it
#    is then a cache the heap can rebuild.
# 7. A journal file is made by gs_journal_place_file alone, which gives it its
#    name once its header is written and flushed.  Opening the name with
#    O_CREAT leaves a moment, and after a crash a file, without a header, over
#    which every read of the store is refused.
#
# Usage: check-file-trailers.sh [tree]

set -euo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import glob
import re
import sys

CSR = "src/engine/csr/"
# (file, function that renames): the writer of its trailer, or why it has none
PUBLISHERS = {
    (CSR + "graph_store.c", "gs_build_place_base"): "graph_store_build_pg, its caller, writes and syncs the file",
    (CSR + "graph_store_segment.c", "gs_segment_write"): "writer",
    (CSR + "projection_store.c", "projection_store_build"): "writer",
    (CSR + "graph_store.c", "gs_floor_write_at"): "one small record, copied in one read",
    (CSR + "graph_journal.c", "gs_journal_place_file"): "a header alone; every entry after it has its own CRC",
    (CSR + "graph_journal.c", "gs_journal_durable_write"): "two small records, copied in one read",
    (CSR + "graph_journal.c", "gs_journal_mark_broken"): "a mark whose existence is the fact; its text is only shown",
    (CSR + "graph_journal.c", "gs_journal_durable_after_recovery"): "the durable point put back under its name; each of its records has its own checksum",
    (CSR + "graph_journal.c", "gs_redo_read_covers"): "the durable point set aside under another name; each of its records has its own checksum",
}
# published by a link, not a rename: the empty first base
WRITERS = [k for k, v in PUBLISHERS.items() if v == "writer"]
WRITERS.append((CSR + "graph_store.c", "gs_write_empty_base_tmp"))
# renames a file its caller has written: the caller writes the trailer and
# syncs the file before the call
PLACED = {(CSR + "graph_store.c", "gs_build_place_base"): "graph_store_build_pg"}
WRITERS += [(path, caller) for (path, _), caller in PLACED.items()]
READERS = [
    (CSR + "graph_store.c", "gs_trailer_invalid", "pdb_mapped_trailer_invalid("),
    (CSR + "graph_store.c", "graph_store_load", "gs_trailer_invalid("),
    (CSR + "graph_store_segment.c", "gs_segment_open", "pdb_mapped_trailer_invalid("),
    (CSR + "projection_store.c", "projection_header_read", "pdb_file_trailer_invalid("),
]
WRITES = r"\{\s*&trailer,\s*sizeof\(trailer\)|memcpy\([^;]*&trailer,\s*sizeof\(trailer\)|pwrite\([^;]*&trailer,\s*sizeof\(trailer\)"


def strip(text):
    """The text with comments and string literals blanked, lines kept."""
    pat = re.compile(r'/\*.*?\*/|//[^\n]*|"(?:\\.|[^"\\\n])*"', re.S)
    return pat.sub(lambda m: re.sub(r"[^\n]", " ", m.group(0)), text)


def functions(text):
    """name -> body, for each function definition whose braces are in column 0."""
    out = {}
    at = 0
    while (start := text.find("\n{\n", at)) >= 0:
        end = text.find("\n}", start)
        if end < 0:
            break
        # the definition's head: from the last blank line, brace or semicolon
        head = text[max(text.rfind("\n\n", 0, start), text.rfind("}\n", 0, start),
                        text.rfind(";\n", 0, start), 0):start]
        m = re.search(r"^(?:[\w *]*\b)?(\w+)\s*\(", head, re.M)
        if m:
            out[m.group(1)] = text[start + 3:end + 1]
        at = end + 2
    return out


CHECKED = {k[0] for k in WRITERS} | {k[0] for k in READERS}
bad = []
funcs = {}
seen = set()
for path in sorted(glob.glob("src/**/*.c", recursive=True)):
    text = open(path, encoding="utf-8").read()
    if "rename" not in text and path not in CHECKED:
        continue
    text = strip(text)
    if not re.search(r"\b(?:durable_)?rename(?:_excl)?\s*\(", text) and path not in CHECKED:
        continue
    funcs[path] = functions(text)
    calls = len(re.findall(r"\b(?:durable_)?rename(?:_excl)?\s*\(", text))
    placed = 0
    for name, body in funcs[path].items():
        n = len(re.findall(r"\b(?:durable_)?rename(?:_excl)?\s*\(", body))
        placed += n
        if n and (path, name) not in PUBLISHERS:
            bad.append(f"{path}: {name} publishes a file by a rename and is not listed: end the "
                       "file in a trailer its readers check, or say here why it needs none")
        if n:
            seen.add((path, name))
    if placed != calls:
        bad.append(f"{path}: {calls - placed} rename call(s) outside any function this check can read")
for key in PUBLISHERS:
    if key not in seen:
        bad.append(f"{key[0]}: {key[1]} is listed and renames nothing: remove it from the list")

for path, name in PUBLISHERS:
    body = funcs.get(path, {}).get(name, "")
    first = re.search(r"(?<!durable_)\brename\s*\(", body)
    if (path, name) in PLACED:
        body = funcs.get(path, {}).get(PLACED[(path, name)], "")
        first = re.search(r"\b%s\s*\(" % name, body)
        if not first:
            bad.append(f"{path}: {PLACED[(path, name)]} does not call {name}")
    if first and "pg_fsync(" not in body[:first.start()]:
        bad.append(f"{path}: {name} renames a file it has not synced")

# A journal file appears with its header: only gs_journal_place_file makes one.
MAKES = {
    "gs_journal_place_file": "the journal file, under a temporary name",
    "gs_blob_append": "a blob log, which has no header",
    "gs_blob_open_append": "a blob log, which has no header",
    "gs_redo_blob_fd": "a blob log, which has no header",
    "gs_journal_mark_broken": "the mark of a broken journal",
    "gs_journal_durable_write": "the durable point, under a temporary name",
    "gs_redo_mark_write": "redo's side file",
}
for name, body in funcs.get(CSR + "graph_journal.c", {}).items():
    if "O_CREAT" in body and name not in MAKES:
        bad.append(f"{CSR}graph_journal.c: {name} makes a file and is not listed: a journal file "
                   "made under its own name can be met without its header by a crash or a "
                   "reader (gs_journal_place_file writes the header first)")

for path, name in WRITERS:
    body = funcs.get(path, {}).get(name, "")
    if "pdb_file_trailer(" not in body or not re.search(WRITES, body):
        bad.append(f"{path}: {name} does not write the trailer")
for path, name, call in READERS:
    if call not in funcs.get(path, {}).get(name, ""):
        bad.append(f"{path}: {name} does not check the trailer")
for name, body in funcs.get(CSR + "projection_store.c", {}).items():
    if "projection_header_valid(" in body and name != "projection_header_read":
        bad.append(f"{CSR}projection_store.c: {name} calls projection_header_valid, which does not "
                   "check the trailer: use projection_header_read")

store = funcs.get(CSR + "graph_store.c", {})
opens = {n for n, b in store.items() if "gs_segment_open(" in b}
for name in sorted(opens | {"gs_segments_load", "gs_base_journal_pos_ex"}):
    if "gs_segment_is_of_base(" not in store.get(name, ""):
        bad.append(f"{CSR}graph_store.c: {name} does not ask gs_segment_is_of_base about a segment")
if not re.search(r"base_build_id\s*==", store.get("gs_segment_is_of_base", "")):
    bad.append(f"{CSR}graph_store.c: gs_segment_is_of_base does not compare the build id")
if not re.search(r"fp->base_build_id\s*=[^;]*hdr->build_id", store.get("gs_segment_name_base", "")):
    bad.append(f"{CSR}graph_store.c: gs_segment_name_base does not record the base's build id")
if not re.search(r"gs_base_journal_pos_ex\(pos,\s*false\)", store.get("gs_retention_journal_pos", "")):
    bad.append(f"{CSR}graph_store.c: gs_retention_journal_pos is not the base's own position")
for name, body in store.items():
    for m in re.finditer(r"\bgs_journal_roll(?:_if_needed)?\s*\([^;]*?&(\w+)", body):
        if f"gs_retention_journal_pos(&{m.group(1)})" not in body[:m.start()]:
            bad.append(f"{CSR}graph_store.c: {name} rolls the journal and prunes from a position that "
                       "is not gs_retention_journal_pos: a build still reads what lies before it")

if bad:
    print("check-file-trailers: a file put together from two writes could be read:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-file-trailers: {len(PUBLISHERS)} functions publish a file by a rename; "
      f"{len(WRITERS)} writers end theirs in a trailer, and each reader checks it")
PY
