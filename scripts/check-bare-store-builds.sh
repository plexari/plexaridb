#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-bare-store-builds.sh -- a test builds the store through a helper
# that waits out the janitor's build.
#
# THE CLASS
#
# pdb_graph_store_build() is skipped when another build of the same
# database's store is in progress: it returns false and reports the skip
# in a notice.  The janitor builds the store in every database on its own
# schedule, the test databases included, so under load a test's own build
# call can be skipped.  The test then prints the notice, reads false
# where it printed true, and misses whatever it meant its build to do.
#
# THE RULE
#
# Over test/sql/*.sql and test/isolation/specs/*.spec, outside comment
# lines, a line that calls pdb_graph_store_build() says why it may: the
# marker "-- bare-build: <reason>" on the same line (the helper's own call,
# or a call named in text rather than made).  Every other build goes
# through a helper that waits until no janitor is connected to the
# database and then builds: public.test_store_build(), which a regress
# file includes from test/include/test_store_build.sql.
#
# The calls that predate the rule are listed in
# scripts/ci/bare-store-builds-baseline.txt, a count per file.  The list
# only shrinks: a file's count may not rise, and an entry no longer needed
# must be lowered or removed in the same change.
#
# KNOWN LIMITS: a call spelled through a variable or dynamic SQL is not
# seen.
#
# Exit 0 when clean, 1 with the findings otherwise.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PY'
import glob, re, sys

BASELINE = "scripts/ci/bare-store-builds-baseline.txt"
CALL = re.compile(r"\bpdb_graph_store_build\s*\(")
MARK = re.compile(r"--\s*bare-build:\s*\S")


def scan(path):
    hits = []
    with open(path, encoding="utf-8") as fh:
        for no, line in enumerate(fh, 1):
            bare = line.strip()
            if bare.startswith("--") or bare.startswith("#"):
                continue
            code = line.split("--", 1)[0]
            if CALL.search(code) and not MARK.search(line):
                hits.append(f"    {path}:{no}: {bare[:100]}")
    return hits


def load_baseline():
    counts = {}
    with open(BASELINE, encoding="utf-8") as fh:
        for raw in fh:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            path, n = line.split()
            counts[path] = int(n)
    return counts


counts = load_baseline()
bad = []
seen = set()
for path in sorted(glob.glob("test/sql/*.sql") + glob.glob("test/isolation/specs/*.spec")):
    hits = scan(path)
    allowed = counts.get(path, 0)
    seen.add(path)
    if len(hits) > allowed:
        bad.append(f"  {path}: {len(hits)} bare store builds, the baseline allows {allowed}:")
        bad.extend(hits)
    elif len(hits) < allowed:
        bad.append(f"  {path}: {len(hits)} bare store builds, fewer than the baseline's "
                   f"{allowed}: lower its entry")
for path in sorted(set(counts) - seen):
    bad.append(f"  {BASELINE}: {path}: no such file: remove the entry")

if bad:
    print("check-bare-store-builds: a test calls pdb_graph_store_build() without waiting out the janitor:")
    print("\n".join(bad))
    print("Build through the helper (public.test_store_build), or mark the line "
          "('-- bare-build: <reason>').")
    sys.exit(1)
print(f"check-bare-store-builds: OK ({sum(counts.values())} bare builds in the baseline, "
      "which only shrinks)")
PY
