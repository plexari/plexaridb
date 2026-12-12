#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-tap-crash-start.sh -- a TAP test starts a node it killed through
# start_after_crash.
#
# THE CLASS
#
# kill9 kills the postmaster alone; its children exit by themselves.  A
# backend whose client has just disconnected can still be attached to the
# shared memory block when the next start looks, and that start fails
# ("pre-existing shared memory block ... is still in use"); the bail-out
# stops every TAP file after it.  The race shows only under load, so a
# test that passes alone can still fail this way in the suite.
#
# THE RULE
#
# In every test/tap/t/*.pl, each kill9 is called on a plain variable
# ($node->kill9), and the next start of that node -- $node->start,
# $node->restart or start_after_crash($node) -- is start_after_crash
# (test/tap/perl/StartAfterCrash.pm), which retries the start as
# PostgreSQL's own tests do.  A kill9 in another form is refused, so the
# rule cannot lose track of a node.
# Pass a repository root to check another tree.
# Exit 0 when clean, 1 otherwise.
set -uo pipefail
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 -I - "$root" <<'PY'
import glob, os, re, sys

root = sys.argv[1]
KILL = re.compile(r"\bkill9\b")
RECEIVER = re.compile(r"(\$\w+)->\s*$")
COMMENT = re.compile(r"(?:^|(?<=\s))#[^\n]*", re.M)  # not $#array
bad = []
files = sorted(glob.glob(os.path.join(root, "test/tap/t/*.pl")))
if not files:
    print("check-tap-crash-start: no TAP tests found under test/tap/t", file=sys.stderr)
    sys.exit(1)
for path in files:
    rel = os.path.relpath(path, root)
    code = COMMENT.sub("", open(path, encoding="utf-8", errors="replace").read())
    for m in KILL.finditer(code):
        ln = code.count("\n", 0, m.start()) + 1
        r = RECEIVER.search(code, max(0, m.start() - 80), m.start())
        if r is None:
            bad.append(f"{rel}:{ln}: kill9 not called as $node->kill9")
            continue
        node = r.group(1)
        v = re.escape(node)
        s = re.compile(rf"{v}->(start|restart)\b|\bstart_after_crash\(\s*{v}\b").search(code, m.end())
        if s and s.group(1):
            sl = code.count("\n", 0, s.start()) + 1
            bad.append(f"{rel}:{sl}: {node}->{s.group(1)} after the kill9 at line {ln}: "
                       f"use start_after_crash({node})")
if bad:
    print("check-tap-crash-start: a start after a kill9 can find the old block in use:",
          file=sys.stderr)
    for b in bad:
        print("  " + b, file=sys.stderr)
    sys.exit(1)
print(f"check-tap-crash-start: OK ({len(files)} TAP tests; every start after a kill9 retries)")
PY
