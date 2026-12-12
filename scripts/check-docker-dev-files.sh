#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-docker-dev-files.sh -- every file docker-dev.sh runs exists.
#
# THE CLASS
#
# A docker-dev.sh subcommand whose file has been deleted prints "test file
# not found" when run while its help line still advertises it.  Nothing
# runs most subcommands routinely, so nothing notices without this check.
#
# THE RULE
#
# A repository path docker-dev.sh hands to a runner names a tracked file:
# the argument of execute_query_from_file, of an existence test
# ([ -f ... ] / [ ! -f ... ]), of psql -f, and of python3/bash/node when
# it is a path in the tree.  Any relative path counts, whatever its first
# directory, so a subcommand whose whole directory is gone fails as well as
# one whose file is.  Paths built from variables are not read.
set -euo pipefail
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$root"

python3 - docker-dev.sh <<'PY'
import os, re, subprocess, sys

path = sys.argv[1]
tracked = set(subprocess.run(["git", "ls-files"], capture_output=True, text=True,
                             check=True).stdout.split("\n"))
# Any relative path with a directory part, not only the directories that
# exist today: a subcommand whose whole directory was deleted (benchmark/)
# must fail too.  System paths inside the container are not the tree's.
TREE = r"(?!(?:usr|var|tmp|etc|home|opt|proc|dev|run)/)[A-Za-z0-9_][A-Za-z0-9_.-]*/[A-Za-z0-9_./-]+"
PATTERNS = [
    re.compile(r"execute_query_from_file\s+\"?(" + TREE + r")\"?"),
    re.compile(r"\[\s*!?\s*-f\s+\"?(" + TREE + r")\"?\s*\]"),
    re.compile(r"\bpsql\b[^\n]*\s-f\s+\"?/?(?:plexaridb/)?(" + TREE + r")\"?"),
    re.compile(r"\b(?:python3|bash|node)\s+(?:-m\s+pytest\s+)?\"?(" + TREE + r"\.(?:py|sh|mjs|js))\"?"),
]
bad = []
for n, line in enumerate(open(path, encoding="utf-8"), 1):
    if line.lstrip().startswith("#"):
        continue
    for pat in PATTERNS:
        for m in pat.finditer(line):
            p = m.group(1).rstrip(".")
            if "$" in p:
                continue
            if p not in tracked and not os.path.isdir(p):
                bad.append(f"{path}:{n}: {p} is not in the tree: {line.strip()[:120]}")
for b in sorted(set(bad)):
    print(b)
if bad:
    print("check-docker-dev-files: docker-dev.sh runs files the tree does not have; "
          "remove the subcommand or restore the file")
    sys.exit(1)
print("check-docker-dev-files: OK")
PY
