#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-pipe-early-exit.sh -- a script's result cannot depend on how the
# scheduler orders a pipeline.
#
# THE CLASS
#
# `head`, `grep -q` and `grep -m` stop reading once they have their answer and
# exit.  Whatever still writes into the pipe then gets SIGPIPE and exits 141,
# and under `set -o pipefail` that 141 is the pipeline's status.  Whether the
# writer is still writing when the reader leaves depends on the scheduler: a
# writer with more than one buffer of output (sed over five kilobytes of
# matches, printf of a whole function body) finishes first on a quiet host
# and second on a loaded one.  So the same tree passes alone and fails under
# load: under `set -e` the script stops mid-report with status 141, and in an
# `if` the test reads false.
#
# WHAT IT CHECKS
#
# No tracked shell script (a .sh file, or an extensionless one with a shell
# shebang) that sets pipefail, and no file such a script sources, pipes into
# `head`, or into `grep` with -q, -m, --quiet, --silent or --max-count.  Read
# to the end instead: `sed -n '1,10p'` for the first lines,
# `grep -c PATTERN >/dev/null` for a yes or no.  A sourced file is found by
# the literal path after its last expansion ("$ROOT/scripts/pdb-env.sh",
# "$(dirname ...)/lib.sh"): beside the sourcing script first, else the one
# tracked file whose path ends in it.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import posixpath, re, subprocess, sys

# check-rule-teeth.sh holds the mutations that put these pipes back.
SELF = {"scripts/check-pipe-early-exit.sh", "scripts/check-rule-teeth.sh"}
SHEBANG = re.compile(rb"^#!\s*\S*(/|\s)(ba|k|z)?sh\b")


def shell_script(path):
    """A .sh file, or an extensionless file whose shebang names a shell."""
    if path.endswith(".sh"):
        return True
    if "." in path.rsplit("/", 1)[-1]:
        return False
    try:
        with open(path, "rb") as fh:
            return bool(SHEBANG.match(fh.readline(200)))
    except (IsADirectoryError, FileNotFoundError, PermissionError):
        return False


texts = {}
for f in subprocess.check_output(["git", "ls-files", "-z"], text=True).split("\0"):
    if f and shell_script(f):
        try:
            texts[f] = open(f, encoding="utf-8").read()
        except (UnicodeDecodeError, FileNotFoundError, IsADirectoryError):
            pass

PIPEFAIL = re.compile(r"^\s*set\s+(-\S+\s+)*-[A-Za-z]*o\s+pipefail\b|^\s*set\s+-o\s+pipefail\b",
                      re.M)
SOURCE = re.compile(r"^\s*(?:source|\.)\s+(.+)$", re.M)
SH_PATH = re.compile(r"[A-Za-z0-9_./-]+\.sh\b")


def sourced(f):
    """The tracked files f sources: the literal path after the last expansion,
    beside f first, else the one tracked file whose path ends in it."""
    out = set()
    for m in SOURCE.finditer(texts[f]):
        paths = SH_PATH.findall(m.group(1))
        if not paths:
            continue
        tail = paths[-1].lstrip("/")
        local = posixpath.normpath(posixpath.join(posixpath.dirname(f), tail))
        hits = [local] if local in texts else \
            [g for g in texts if g == tail or g.endswith("/" + tail)]
        if len(hits) == 1:
            out.add(hits[0])
    return out


# A file sourced by a script under pipefail runs under pipefail too.
under = {f for f, t in texts.items() if PIPEFAIL.search(t)}
todo = list(under)
while todo:
    for g in sourced(todo.pop()) - under:
        under.add(g)
        todo.append(g)

# A stage: the text after a lone `|` up to the next separator.
STAGE = re.compile(r"(?<!\|)\|(?!\|)\s*([^|;&)]*)")
EARLY = re.compile(r"^-[A-Za-z0-9]*[qm]|^--(quiet|silent|max-count)\b")

bad = []
for f in sorted(under - SELF):
    for n, line in enumerate(texts[f].splitlines(), 1):
        if line.lstrip().startswith("#"):
            continue
        for m in STAGE.finditer(line):
            words = m.group(1).split()
            if not words:
                continue
            if words[0] == "head" or (
                    words[0] == "grep"
                    and any(EARLY.match(w) for w in words[1:] if w.startswith("-"))):
                bad.append(f"{f}: | {m.group(1).strip()} (line {n})")
if bad:
    print("check-pipe-early-exit: a pipe into a reader that leaves early, under pipefail:")
    for b in bad:
        print("  " + b)
    print("The writer gets SIGPIPE when the reader has gone first, and pipefail makes its 141 "
          "the pipeline's status: the result then depends on the load. Read to the end: "
          "sed -n '1,10p' for the first lines, grep -c PATTERN >/dev/null for a yes or no.")
    sys.exit(1)
print("check-pipe-early-exit: ok")
PY
