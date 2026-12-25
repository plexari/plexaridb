#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-rule-teeth-clock.sh -- check-rule-teeth.sh never passes with a
# mutation left unapplied that it should have applied.
#
# THE CLASS
#
# Among the reasons check-rule-teeth.sh has to leave a mutation out are that
# its time is up and that this host lacks what the mutation's test needs.
# Were the first to pass, or the second to happen on a host that lacks
# nothing, rules would go untested with nothing said.
#
# THE RULE
#
# check-rule-teeth.sh is run on the mutations of one quick rule,
# check-host-lock.sh (RULE_TEETH_ONLY), and has to:
#   1. pass with time enough, and leave none out where the host has the
#      flock program and Linux's /proc;
#   2. fail and say it is out of time when it is given none;
#   3. do the same when the gate's rules step began longer ago than the
#      share of the step's limit it may use (GATE_RULES_STARTED);
#   4. with flock hidden from PATH, pass, and leave out more than the first run
#      did, the applied and the left out adding up to the same number.
# And docker-dev.sh's run_every_other_check, run on a stand-in rule, has to
# hand its rules the time it began (GATE_RULES_STARTED) and no
# RULE_TEETH_ONLY, whatever its caller has set.
#
# KNOWN LIMITS: time running out between two mutations is not tried, since
# when that happens depends on the host.  Without flock part 4 is skipped.
#
# Exit 0 when clean, 1 with the finding otherwise.

set -u
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT
# The gate that runs this check has set some of these for its own run.
unset GATE_RULES_STARTED GATE_DOCS_RUN GATE_VERDICTS RULE_TEETH_BUDGET
export RULE_TEETH_ONLY=scripts/check-host-lock.sh RULE_TEETH_JOBS=2 TMPDIR="$work"

fail() {
    echo "check-rule-teeth-clock: FAIL -- check-rule-teeth.sh $1"
    sed 's/^/    /' "$work/out" | cut -c1-200
    exit 1
}
teeth() { "$@" bash "$root/scripts/check-rule-teeth.sh" "$root" > "$work/out" 2>&1; }
applied() { sed -n 's/^check-rule-teeth: OK (\([0-9]*\) mutations.*/\1/p' "$work/out"; }
# How many the last line says were left out; it says nothing when none were.
left_out() {
    local n
    n="$(sed -n 's/^check-rule-teeth: OK (.*; \([0-9]*\) left out.*/\1/p' "$work/out")"
    echo "${n:-0}"
}

# The gate's side: its own function, on a tree whose one rule says what it
# was handed.
mkdir -p "$work/gate/scripts"
echo 'echo "handed ${GATE_RULES_STARTED:-nothing} ${RULE_TEETH_ONLY:-all}"' > "$work/gate/scripts/check-stand-in.sh"
sed -n '/^run_every_other_check() {$/,/^}$/p' "$root/docker-dev.sh" > "$work/function"
began="$(date +%s)"
(
    cd "$work/gate" || exit 1
    gate_named_checks() { :; }
    print_status() { :; }
    print_error() { echo "$*"; }
    run_check() { bash "scripts/check-$1.sh"; }
    GATE_EXEMPT_CHECKS=()
    # shellcheck source=/dev/null
    . "$work/function"
    run_every_other_check
) > "$work/out" 2>&1
read -r _ started only < <(grep '^handed ' "$work/out") || true
case "${started:-nothing}" in
    *[!0-9]*) started=0 ;;
esac
if [ "$started" -lt "$began" ] || [ "$started" -gt "$(date +%s)" ]; then
    fail "is not told by docker-dev.sh when the gate's rules step began"
fi
[ "$only" = all ] || fail "is handed its caller's RULE_TEETH_ONLY by docker-dev.sh"

teeth env RULE_TEETH_BUDGET=600 || fail "fails on the mutations of $RULE_TEETH_ONLY"
tried="$(applied)"
[ "${tried:-0}" -gt 0 ] || fail "does not say how many mutations it applied"
left="$(left_out)"
if command -v flock > /dev/null && [ -d /proc/self/fdinfo ] && [ "$left" -gt 0 ]; then
    fail "leaves mutations out on a host that can run their tests"
fi

teeth env RULE_TEETH_BUDGET=0 && fail "passes with no time to apply a mutation"
grep -q 'out of time' "$work/out" || fail "does not say that it is out of time"

teeth env GATE_RULES_STARTED=$(($(date +%s) - 100000)) &&
    fail "passes when the gate's rules step has used its time"
grep -q "out of time (.* of the rules step's" "$work/out" ||
    fail "does not count its time from the start of the gate's rules step"

if command -v flock > /dev/null; then
    # Every program of this PATH but flock.
    python3 - "$work/bin" <<'PY'
import os, sys
os.mkdir(sys.argv[1])
for d in os.environ["PATH"].split(os.pathsep):
    for name in os.listdir(d) if os.path.isdir(d) else ():
        link = os.path.join(sys.argv[1], name)
        if name != "flock" and not os.path.lexists(link):
            os.symlink(os.path.join(os.path.abspath(d), name), link)
PY
    teeth env PATH="$work/bin" RULE_TEETH_BUDGET=600 || fail "fails on a host without flock"
    [ "$(left_out)" -gt "$left" ] && [ $(($(applied) + $(left_out))) -eq $((tried + left)) ] ||
        fail "does not count what it leaves out on a host without flock"
fi

echo "check-rule-teeth-clock: OK (a mutation is left unapplied only with a failure, or with a count where the host cannot try it)"
