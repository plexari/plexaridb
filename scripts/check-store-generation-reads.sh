#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-store-generation-reads.sh -- a test that reads what a store build
# did, or how far the store is behind, also reads which build it was.
#
# THE CLASS
#
# The janitor builds the store in every database on its own schedule, the
# test databases included, so a build can land between any two statements
# of a test.  Three kinds of figure change with it:
#
#   - the build_* figures of pdb_graph_store_info() describe this backend's
#     last build, over the changes since the build before it.  A janitor
#     build in progress makes the test's build a skip (the figures stay the
#     test's earlier build's), and one before the test's build takes the
#     changes in first;
#   - the position_merges counter of pdb_delta_read_stats() counts how much
#     of the delta a read merged, and a build takes the delta in;
#   - pdb_store_node_epoch's live and built: a build stamps a new count, and
#     live moves with it, so neither is comparable across a build.
#
# Such a figure read without the build count passes when no janitor build
# came between and fails when one did, more often under load.
#
# THE RULE
#
# Over test/sql/*.sql and test/isolation/specs/*.spec, outside comment
# lines, a statement that reads one of these figures also reads the build
# count, by one of:
#   store_build_figure( or store_builds()    (pdb_store_node_stamp.built
#                                            through a test's helper)
#   built = :name, built <> :name            (the count read earlier)
#   pdb_store_node_stamp, last_build_time    (the count or the build time)
# so that it reports the figure only within one build generation.  A
# statement that must read one without it says why on one of its lines:
# "-- build-generation: <reason>".  A statement is the lines from the one
# after the previous line ending in ';' (or opening a step, '{') to the
# next line ending in ';' (or closing one, '}', or keeping a value with
# psql's \gset); in an isolation spec a
# line starting a step, session, setup, teardown or permutation starts
# one too.  A statement that only keeps a value for a later one (psql's
# \gset) is not checked: the statement that compares the value is.
#
# The findings that predate the rule are listed in
# scripts/ci/store-generation-baseline.txt, a count per file.  The list
# only shrinks: a file's count may not rise, and an entry no longer needed
# must be lowered or removed in the same change.
#
# KNOWN LIMITS: the statement split is by line ends, so a ';' inside a
# string at a line's end ends a statement early.  A figure read through a
# function or view of the test's own that names none of the three is not
# seen.
#
# Exit 0 when clean, 1 with the findings otherwise.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PY'
import glob, re, sys

BASELINE = "scripts/ci/store-generation-baseline.txt"

FIGURE = re.compile(r"position_merges|pdb_store_node_epoch\b(?!_)|'build_[a-z_]+=")
PAIRED = re.compile(r"store_build_figure\(|store_builds\(\)|\bbuilt\s*(?:=|<>)\s*:|"
                    r"pdb_store_node_stamp|last_build_time")
MARK = re.compile(r"--\s*build-generation:\s*\S")
# A statement that names the view without reading it.
NOT_A_READ = re.compile(r"^\s*(?:LOCK|COMMENT|GRANT|REVOKE|DROP|ALTER)\b", re.I)
# A line of an isolation spec that starts a block of its own.
SPEC_BLOCK = re.compile(r"^\s*(?:step|session|setup|teardown|permutation)\b")


def statements(lines):
    """Yield (first line number, lines) for each statement."""
    start, cur = None, []
    for no, line in enumerate(lines, 1):
        bare = line.strip()
        if cur and SPEC_BLOCK.match(line):
            yield start, cur
            start, cur = None, []
        if not cur and (not bare or bare.startswith("--") or bare.startswith("#")):
            continue
        if start is None:
            start = no
        cur.append(line)
        code = re.sub(r"--.*$", "", line).rstrip()
        if code.endswith((";", "{", "}", "\\gset")):
            yield start, cur
            start, cur = None, []
    if cur:
        yield start, cur


def scan(path):
    hits = []
    with open(path, encoding="utf-8") as fh:
        lines = fh.read().split("\n")
    for start, stmt in statements(lines):
        code = "\n".join(re.sub(r"--.*$", "", l) for l in stmt)
        if not FIGURE.search(code):
            continue
        body = re.sub(r"^\s*(?:step\s+\w+\s*)?\{?\s*(?:BEGIN\s*;\s*)?", "", code)
        if NOT_A_READ.match(body):
            continue
        # A value kept for a later statement (psql's \gset): the statement
        # that compares it is the one checked.
        if code.rstrip().endswith("\\gset"):
            continue
        if PAIRED.search(code) or any(MARK.search(l) for l in stmt):
            continue
        hits.append(f"    {path}:{start}: {stmt[0].strip()[:100]}")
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
        bad.append(f"  {path}: {len(hits)} store figures read without the build count, "
                   f"the baseline allows {allowed}:")
        bad.extend(hits)
    elif len(hits) < allowed:
        bad.append(f"  {path}: {len(hits)} store figures read without the build count, "
                   f"fewer than the baseline's {allowed}: lower its entry")
for path in sorted(set(counts) - seen):
    bad.append(f"  {BASELINE}: {path}: no such file: remove the entry")

if bad:
    print("check-store-generation-reads: a store build figure, delta merge count or node epoch "
          "read without the build count:")
    print("\n".join(bad))
    print("Read it with the build count (store_build_figure, built = :name, last_build_time), "
          "or mark the statement ('-- build-generation: <reason>').")
    sys.exit(1)
print(f"check-store-generation-reads: OK ({sum(counts.values())} findings in the baseline, "
      "which only shrinks)")
PY
