#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-isolation-interleave.sh -- every isolation spec holds something
# open across another session's step, or says why it need not.
#
# THE CLASS
#
# An isolation spec whose steps each run in their own autocommit
# transaction runs them one after another: no session holds a lock or a
# snapshot while another acts, so the spec cannot show blocking, a
# deadlock, a serialization failure or a snapshot that misses another
# session's commit, whatever its comments claim.  It passes on code that
# gets every one of those wrong.
#
# WHAT IT CHECKS
#
# For each test/isolation/specs/*.spec, at least one permutation (every
# interleaving, when the spec lists none) runs a step of one session while
# another session holds one of these open:
#
#   - a transaction: a step or the session's setup ran BEGIN or START
#     TRANSACTION and no COMMIT, ROLLBACK, END or ABORT since.  PREPARE
#     TRANSACTION leaves it open, as the prepared transaction is;
#   - a session-level advisory lock: pg_advisory_lock without its unlock.
#
# A permutation that marks a step as blocked (`step(other)` or `step(*)`)
# counts too.  Dollar-quoted bodies, string literals and comments are
# ignored, so a DO block's BEGIN ... END is not a transaction.
#
# A spec that tests something sequential on purpose (what a later session
# sees after another's rollback, say) carries a comment line
#
#     # isolation-interleave: none -- <why holding nothing open is the test>
#
# Usage: check-isolation-interleave.sh [repository root].  Exit 0 when
# clean, 1 otherwise.
set -uo pipefail
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 -I - "$root" <<'PY'
import os, re, sys

root = sys.argv[1]
d = os.path.join(root, "test/isolation/specs")

OPEN = re.compile(r"\b(?:BEGIN|START\s+TRANSACTION)\b|\bPG_ADVISORY_LOCK(?:_SHARED)?\s*\(")
CLOSE = re.compile(r"\b(?:COMMIT|ROLLBACK|END|ABORT)\b|\bPG_ADVISORY_UNLOCK(?:_ALL|_SHARED)?\s*\(")
NOT_CLOSE = re.compile(r"(?:ROLLBACK\s+TO|COMMIT\s+PREPARED|ROLLBACK\s+PREPARED)\b")
MARK = re.compile(r"^#\s*isolation-interleave:\s*none\s+--\s*\S", re.M)


def strip(body):
    body = re.sub(r"\$([A-Za-z_]*)\$.*?\$\1\$", " ", body, flags=re.S)
    body = re.sub(r"'(?:[^']|'')*'", " ", body)
    body = re.sub(r"--[^\n]*", " ", body)
    return body.upper()


def effect(body):
    """1 when the body leaves something open, -1 when it closes, else None."""
    b = strip(body)
    state = None
    for m in re.finditer(OPEN.pattern + "|" + CLOSE.pattern, b):
        if OPEN.match(b, m.start()):
            state = 1
        elif not NOT_CLOSE.match(b, m.start()):
            state = -1
    return state


def passes(text):
    nc = re.sub(r"#[^\n]*", "", text)
    session_of, eff, held = {}, {}, {}
    cur = None
    for m in re.finditer(r"\bsession\s+(\S+)|\bstep\s+(\S+)\s*\{([^}]*)\}"
                         r"|\bsetup\s*\{([^}]*)\}|\bteardown\s*\{[^}]*\}", nc):
        if m.group(1):
            cur = m.group(1)
            held[cur] = False
        elif m.group(2):
            session_of[m.group(2)] = cur
            eff[m.group(2)] = effect(m.group(3))
        elif m.group(4) is not None and cur is not None and effect(m.group(4)) == 1:
            held[cur] = True
    perms = [line.split()[1:] for line in
             re.findall(r"^\s*permutation\b[^\n]*", nc, re.M)]
    if not perms:
        return len(held) > 1 and (any(held.values()) or 1 in eff.values())
    for steps in perms:
        now = dict(held)
        for st in steps:
            if "(" in st:
                return True
            s = session_of.get(st)
            if s is None:
                continue
            if any(h and other != s for other, h in now.items()):
                return True
            if eff.get(st) == 1:
                now[s] = True
            elif eff.get(st) == -1:
                now[s] = False
    return False


bad = []
seen = 0
for f in sorted(os.listdir(d)):
    if not f.endswith(".spec"):
        continue
    seen += 1
    text = open(os.path.join(d, f), encoding="utf-8").read()
    if not passes(text) and not MARK.search(text):
        bad.append(f"test/isolation/specs/{f}: no permutation runs a step while another "
                   "session holds a transaction or a session lock open; interleave one, or "
                   "add '# isolation-interleave: none -- <reason>'")
if bad:
    print("check-isolation-interleave: FAIL")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-isolation-interleave: OK ({seen} specs)")
PY
