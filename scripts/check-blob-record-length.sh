#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-blob-record-length.sh -- a version record that reads as zeros is
# refused, not served as a version with no properties.
#
# THE CLASS
#
# A record in the store's version log is a length, a CRC-32C over the bytes,
# and the bytes.  The checksum does not cover the length, and the checksum
# of no bytes is zero, so a header that reads as zeros -- a block damaged at
# rest -- would pass as a valid record of length zero, and the node would
# read back with no properties and no error.
#
# THE RULE (src/engine/csr/graph_journal.c)
#
#  1. Every function that reads a record header (a GsBlobHeader filled by
#     memcpy or pread) takes its length through gs_blob_len_ok, which
#     refuses zero; gs_blob_batch_keep_written reads the batch it wrote, in
#     memory, and is exempt.
#  2. gs_blob_len_ok refuses a length of zero.
#  3. Every function that writes a header (h.len = len) refuses len == 0
#     before it, in every build (not an Assert).
#
# test/tap/t/045_store_zero_record.pl zeroes a record on disk and reads it
# on both paths.  Pass a repository root to check another tree.  Exit 0
# when clean, 1 otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, sys

F = "src/engine/csr/graph_journal.c"
raw = open(F, encoding="utf-8").read()
t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), raw, flags=re.S)
t = re.sub(r"//[^\n]*", lambda m: " " * len(m.group(0)), t)
EXEMPT = {"gs_blob_batch_keep_written": "reads the batch it wrote, in memory"}

fns = []
# definitions: the name at column 0, its return type on the line above
for m in re.finditer(r"^([a-z_]\w*)\(([^;{]*?)\)\s*\{", t, re.M):
    depth, j = 0, m.end() - 1
    while j < len(t):
        depth += {"{": 1, "}": -1}.get(t[j], 0)
        if depth == 0:
            break
        j += 1
    fns.append((m.group(1), t[m.end():j]))

bad = []
readers = writers = 0
for name, body in fns:
    if name == "gs_blob_len_ok":
        if not re.search(r"return\s+len\s*>\s*0\s*&&", body):
            bad.append(f"{F}: gs_blob_len_ok must refuse a length of zero")
        continue
    if "GsBlobHeader" not in body or name == "pdb_graph_store_record_selftest":
        continue
    reads = re.search(r"memcpy\(\s*&h\b|pread\([^;]*&h\s*,", body)
    writes = re.search(r"\bh\.len\s*=\s*len\s*;", body)
    if reads and name not in EXEMPT:
        readers += 1
        if "gs_blob_len_ok(h.len" not in body:
            bad.append(f"{F}: {name} reads a record header without gs_blob_len_ok: a zeroed "
                       "header would pass as an empty record")
    if writes:
        writers += 1
        w = writes.start()
        guard = re.search(r"if\s*\(\s*len\s*==\s*0\s*\)", body)
        if not guard or guard.start() > w:
            bad.append(f"{F}: {name} writes a record header without refusing len == 0 first")
if readers < 3 or writers < 3:
    bad.append(f"{F}: the record readers ({readers}) and writers ({writers}) are not where "
               "this rule looks")

if bad:
    print("check-blob-record-length: a zeroed version record can pass as an empty one:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-blob-record-length: ok ({readers} readers, {writers} writers)")
PY
