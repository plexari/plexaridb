#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-store-cache-stamps.sh -- a backend's cache over the store's memory
# is keyed on the store's identity.
#
# THE CLASS
#
# A per-backend cache over the mapped store keyed on what it read -- the
# array's address and the node count -- answers from a store that is no
# longer there: a rebuilt store maps at the same address with the same
# node count and other contents.  A per-type tally cached that way
# (pdb_node_type_tally) serves the previous store's counts even with the
# node epoch current.  The blob record cache is held to the same rule by
# check-blob-read-stamped.sh.
#
# THE RULE
#
# A function under src/ that keeps a `static` pointer it filled from one of
# the store's base-array accessors (graph_store_*_base()), or compares one
# against such a pointer, also reads the store's build id
# (graph_store_mapped_build_id) in the same function -- inside the store's
# reader, the mapped base's build time (gs.loaded_build_time) -- since that
# is the store's identity, which a rebuild always changes.  File-scope statics
# assigned from an accessor are held to the same rule in the function that
# assigns them.  Inside the store's own reader the same holds for a static
# pointer compared with one of the mapped store's fields (gs.<field>): it
# reads the build id, or it is listed in REVALIDATED below because it
# checks the cached entry against the current table before answering.
# Pass a repository root to check another tree (the teeth do).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import glob, os, re, sys

root = sys.argv[1]
bad = []
# function -> why its memo is safe without the build id
REVALIDATED = {
    "gs_node_col_find": "re-checks the remembered column's type id and key "
                        "against the mapped table before answering",
    "gs_node_index_cached": "re-checks the remembered index's node id against "
                            "the mapped node table before answering",
}
# the store's identity: its build id, or (inside the reader) the build time
# of the mapped base, which a rebuild always changes
IDENTITY = re.compile(r"\bgraph_store_mapped_build_id\b|\bbuild_id\b|\bgs\.loaded_build_time\b")
ACCESSOR = re.compile(r"\bgraph_store_\w*_base\s*\(\s*\)")


def strip(t):
    t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), t, flags=re.S)
    return re.sub(r"//[^\n]*", "", t)


def functions(t):
    for m in re.finditer(r"^(?:static\s+)?[\w\s\*]+?\b(\w+)\s*\([^;{]*\)\s*\{", t, re.M):
        i, d = m.end() - 1, 0
        for j in range(i, len(t)):
            if t[j] == "{":
                d += 1
            elif t[j] == "}":
                d -= 1
                if d == 0:
                    yield m.group(1), m.start(), t[i:j + 1]
                    break


files = sorted(glob.glob(os.path.join(root, "src/**/*.c"), recursive=True))
files = [f for f in files if re.search(r"/src/(engine|query|protocol|runtime|services)/", f)]
checked = 0
for path in files:
    rel = os.path.relpath(path, root)
    t = strip(open(path, encoding="utf-8", errors="replace").read())
    file_statics = set(re.findall(r"^static\s+(?:const\s+)?\w+\s*\*\s*(\w+)\s*(?:=|;)", t, re.M))
    for name, pos, body in functions(t):
        local_statics = set(re.findall(r"\bstatic\s+(?:const\s+)?\w+\s*\*\s*(\w+)\s*(?:=|;)", body))
        statics = local_statics | file_statics
        if not statics:
            continue
        uses = False
        for s in statics:
            # the static assigned from an accessor, or compared with a
            # variable that holds one
            if re.search(r"\b%s\s*=\s*[^;=]*%s" % (re.escape(s), ACCESSOR.pattern), body):
                uses = True
            for v in re.findall(r"\b(\w+)\s*=\s*" + ACCESSOR.pattern, body):
                if re.search(r"\b%s\s*(?:!=|==)\s*%s\b|\b%s\s*(?:!=|==)\s*%s\b|\b%s\s*=\s*%s\b"
                             % (re.escape(v), re.escape(s), re.escape(s), re.escape(v),
                                re.escape(s), re.escape(v)), body):
                    uses = True
        mapped_field = any(
            re.search(r"\b%s\s*(?:!=|==)\s*gs\.\w+|\bgs\.\w+\s*(?:!=|==)\s*%s\b"
                      % (re.escape(s), re.escape(s)), body) for s in statics)
        if not uses and not mapped_field:
            continue
        checked += 1
        if name in REVALIDATED:
            continue
        if not IDENTITY.search(body):
            line = t.count("\n", 0, pos) + 1
            bad.append(f"{rel}:{line}: {name} caches over the store's memory by address; key it on "
                       f"the store's build id (graph_store_mapped_build_id)")

if checked == 0:
    bad.append("no cache over the store's memory found (pdb_node_type_tally expected): update this check")

if bad:
    print("check-store-cache-stamps: a backend cache over the store's memory outlives the store:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-store-cache-stamps: OK ({checked} cache(s) over the store's memory, each keyed on the store's identity or re-checked against it)")
PY
