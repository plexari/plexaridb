#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-host-lock.sh -- the gate and the two matrices do not run beside each
# other on one host.
#
# THE CLASS
#
# Each of these runs loads the whole host.  Two at once, from two checkouts
# or two containers, slow each other until tests that wait for a lock, a
# worker or a time limit fail with nothing wrong in the change under test.
#
# THE RULE
#
#   1. run_full_check in docker-dev.sh, scripts/ci/build-matrix.sh and
#      scripts/ci/upgrade-matrix.sh start themselves again through
#      scripts/with-host-lock.sh, before the first use of docker this check
#      looks for: is_running in the gate, a line that starts with docker in
#      the matrices.
#   2. scripts/with-host-lock.sh, run here on a lock file of this check's
#      own: a second command waits for the first and for what the first left
#      running, a command under the lock does not wait for itself, and the
#      command's arguments and exit status pass through.  The waiting command
#      names the process it waits for, the lock file is readable by every
#      user under any umask, and a file the lock's name links to is not
#      written to.  Without the flock program, a script that starts itself
#      again as those three do still starts, once.
#
# KNOWN LIMITS: a new script that loads the host is not found; it is added
# to the list here.  Without the flock program only the last case of part 2
# is tried, since there is no lock to try the others with; without Linux's
# /proc the name of the process waited for is not.
#
# Exit 0 when clean, 1 with the findings otherwise.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

bad = []


def code(text):
    """The text without its comment lines."""
    return "\n".join(l for l in text.split("\n") if not l.lstrip().startswith("#"))


gate = re.search(r"(?m)^run_full_check\(\) \{\n(.*?)^\}", open("docker-dev.sh", encoding="utf-8").read(), re.S)
runs = [("docker-dev.sh: run_full_check", code(gate.group(1)) if gate else "",
         'exec bash "$(dirname "$GATE_SELF")/scripts/with-host-lock.sh" bash "$GATE_SELF" check "$@"',
         r"is_running")]
for path in ("scripts/ci/build-matrix.sh", "scripts/ci/upgrade-matrix.sh"):
    runs.append((path, code(open(path, encoding="utf-8").read()),
                 'exec bash "$(dirname "$0")/../with-host-lock.sh" bash "$0" "$@"', r"(?m)^\s*(if ! )?docker "))
for name, text, again, work in runs:
    at = text.find('if [ -z "${PDB_HOST_LOCK_HELD:-}" ]; then\n')
    start = text.find(again)
    if at < 0 or start < at:
        bad.append(f"{name} does not start itself again under scripts/with-host-lock.sh")
        continue
    first = re.search(work, text)
    if first is None:
        bad.append(f"{name}: its first use of docker was not found; update this check")
    elif first.start() < start:
        bad.append(f"{name} uses docker before it takes the host lock")
if bad:
    print("check-host-lock: FAIL")
    for b in bad:
        print("  " + b)
    sys.exit(1)
PY

work="$(mktemp -d)"
trap 'rm -r -- "$work"' EXIT
export PDB_HOST_LOCK="$work/lock"
# The gate that runs this check holds the host's lock itself.
unset PDB_HOST_LOCK_HELD
with=(bash scripts/with-host-lock.sh)

fail() {
    echo "check-host-lock: FAIL"
    echo "  scripts/with-host-lock.sh: $1"
    exit 1
}

# Runs a command for at most ten seconds, then ends it and what it started,
# so that a lock script that waits or starts itself forever is reported.  In
# Python, which this check needs anyway: not every host has timeout(1).
limited() {
    python3 -c '
import os, signal, subprocess, sys
p = subprocess.Popen(sys.argv[1:], start_new_session=True)
signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
try:
    rc = p.wait(timeout=10)
except BaseException as e:
    os.killpg(p.pid, signal.SIGKILL)
    if isinstance(e, subprocess.TimeoutExpired):
        sys.exit(124)
    raise
sys.exit(rc)' "$@"
}

# A PATH with nothing but bash and cat on it, so no flock program.
mkdir "$work/bin"
ln -s "$(command -v bash)" "$(command -v cat)" "$work/bin/"
cat > "$work/again.sh" <<'SH'
if [ -z "${PDB_HOST_LOCK_HELD:-}" ]; then
    exec bash scripts/with-host-lock.sh bash "$0" "$@"
fi
echo "started $1"
SH
got="$(limited env PATH="$work/bin" bash "$work/again.sh" once 2> /dev/null)" || true
[ "$got" = "started once" ] || fail "without flock, a run that starts itself again never starts"

if ! command -v flock > /dev/null; then
    echo "check-host-lock: OK (the runs go through scripts/with-host-lock.sh; no flock program here to try the lock with)"
    exit 0
fi

# The first command's own process ends at once and leaves one behind, which
# holds the lock until the file "go" appears, or until this check has failed
# and removed the directory.
"${with[@]}" sh -c '(until [ -e "$1/go" ] || [ ! -d "$1" ]; do sleep 0.1; done; [ ! -d "$1" ] || echo first >> "$1/order") &' _ "$work"
"${with[@]}" sh -c 'echo second >> "$1/order"' _ "$work" 2> "$work/waiter" &
waiter=$!
for _ in $(seq 100); do
    if grep -q 'waiting for another run' "$work/waiter" || ! kill -0 "$waiter" 2> /dev/null; then break; fi
    sleep 0.1
done
: > "$work/go"
wait "$waiter" || fail "the second command failed: $(cat "$work/waiter")"
for _ in $(seq 100); do [ "$(wc -l < "$work/order")" -lt 2 ] || break; sleep 0.1; done
[ "$(tr '\n' ' ' < "$work/order")" = "first second " ] ||
    fail "a second command did not wait for the first, or for what it left running"

grep -q 'waiting for another run on this host: process [0-9].*echo first' "$work/waiter" || [ ! -d /proc/self/fdinfo ] ||
    fail "the waiting command did not name the process it waited for: $(cat "$work/waiter")"

(umask 077; PDB_HOST_LOCK="$work/private" "${with[@]}" true)
[ -n "$(find "$work/private" -perm -444)" ] || fail "another user cannot read a lock file made under umask 077"

echo kept > "$work/victim"
ln -s victim "$work/link"
PDB_HOST_LOCK="$work/link" "${with[@]}" true || fail "a lock file behind a link was refused"
[ "$(cat "$work/victim")" = kept ] || fail "the file the lock's name links to was written to"

# As the gate runs a script: the outer command stays, and holds the lock,
# while the inner one runs.
limited "${with[@]}" sh -c '"$@"; exit $?' _ "${with[@]}" true ||
    fail "a command under the lock waited for itself"

rc=0
got="$("${with[@]}" sh -c 'printf "%s|" "$@"; exit 7' _ 'a b' '' c)" || rc=$?
[ "$rc" -eq 7 ] || fail "the command's exit status 7 came back as $rc"
[ "$got" = "a b||c|" ] || fail "the command's arguments came back as $got"

echo "check-host-lock: OK (the gate and the matrices run one at a time on a host)"
