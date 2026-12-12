#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-pkill-self-match.sh -- a process pattern cannot match the shell
# that runs it.
#
# THE CLASS
#
# `pkill -f PATTERN` and `pgrep -f PATTERN` match the whole command line of
# every process, and the shell that runs them -- `docker exec ... sh -c
# "pkill -f 'metrics-port 8093'; ..."`, a subprocess with shell=True, a
# watch loop -- carries PATTERN in its own command line.  pkill kills that
# shell along with its target, so whatever the shell had left to do never
# runs: a teardown that stops two servers this way stops one and leaves the
# other running, and a cleanup that drops a database after the pkill never
# drops it.  pgrep lists the shell too, and a loop waiting for no match
# never ends.
#
# WHAT IT CHECKS
#
# Every pkill or pgrep with -f (alone or in a cluster such as -af) in the
# tracked scripts and tests (Markdown, specs/ and docs/ aside) must give a
# pattern that cannot match its own text: one that opens with a bracket
# class, '[m]etrics-port 8093' (it matches "metrics-port 8093" but not the
# text "[m]etrics-port 8093"), or that is anchored at the start of the
# command line, '^./plexaridb-bolt ...'.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import re, subprocess, sys

SELF = {"scripts/check-pkill-self-match.sh", "scripts/check-rule-teeth.sh"}
files = [f for f in subprocess.check_output(["git", "ls-files"], text=True).split()
         if f not in SELF and not f.endswith(".md")
         and not f.startswith(("specs/", "docs/", ".internal/"))]

CALL = re.compile(r"\bp(?:kill|grep)\b((?:\s+-[-\w]+)*)\s+"
                  r"(?:'([^']*)'|\"([^\"]*)\"|([^\s;|&)'\"]+))")
FULL = re.compile(r"^-[A-Za-z0-9]*f[A-Za-z0-9]*$|^--full$")

bad = []
for f in files:
    try:
        text = open(f, encoding="utf-8", errors="strict").read()
    except (UnicodeDecodeError, IsADirectoryError, FileNotFoundError):
        continue
    for m in CALL.finditer(text):
        if not any(FULL.match(o) for o in m.group(1).split()):
            continue
        pat = next(g for g in m.group(2, 3, 4) if g is not None)
        if pat.startswith(("[", "^")):
            continue
        line = text.count("\n", 0, m.start()) + 1
        bad.append(f"{f}:{line}: {m.group(0).strip()}")
if bad:
    print("check-pkill-self-match: a -f pattern that matches the shell running it:")
    for b in bad:
        print("  " + b)
    print("The shell's command line carries the pattern: pkill kills that shell before its "
          "next command, pgrep lists it. Open the pattern with a bracket class "
          "('[g]raphql-port 8093') or anchor it ('^./plexaridb-bolt').")
    sys.exit(1)
print("check-pkill-self-match: ok")
PY
