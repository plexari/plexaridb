#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-gate-step-times.sh — every step of the gate reports its wall time.
#
# THE CLASS
#
# The gate (docker-dev.sh check) bounds how fast every change lands.  A
# step that grows slower goes unnoticed unless the gate says where its
# time went, so it prints what each step took.
#
# run_full_check starts each step with gate_step "<label>", which closes
# the step before with its wall time; gate_times prints the table before
# the verdict.
#
# WHAT IT FLAGS
#
#   - gate_step, gate_step_close or gate_times missing from docker-dev.sh
#   - a step label ("[n] ...") run_full_check prints with anything but
#     gate_step: that step's time would fold into the one before
#   - a step label with a count of steps ("[n/m] ..."): the steps after
#     the build carry none, sub-steps (4b, 12b) are not counted, and a
#     count typed into each label drifts as steps come and go
#   - run_full_check without a gate_step, or not calling gate_times
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

GATE=docker-dev.sh
fails=0
fail() { echo "  $1"; fails=$((fails + 1)); }

for fn in gate_step gate_step_close gate_times; do
    grep -qE "^$fn\(\) \{" "$GATE" || fail "$GATE defines no $fn()"
done

body=$(awk '/^run_full_check\(\) \{/,/^}/' "$GATE")
[ -n "$body" ] || fail "$GATE defines no run_full_check()"
untimed=$(printf '%s\n' "$body" | grep -nE '"\[[0-9][0-9a-z]*(/[0-9]+)?\] ' | grep -v 'gate_step "\[')
[ -z "$untimed" ] || fail "run_full_check prints a step label without gate_step:
$(printf '%s\n' "$untimed" | sed 's/^/      /')"
counted=$(grep -nE '"\[[0-9][0-9a-z]*/[0-9]+\]' "$GATE")
[ -z "$counted" ] || fail "a step label carries a count of steps; number the step alone:
$(printf '%s\n' "$counted" | sed 's/^/      /')"
printf '%s\n' "$body" | grep -c 'gate_step "\[' >/dev/null || fail "run_full_check starts no step with gate_step"
printf '%s\n' "$body" | grep -cE '^\s*gate_times\s*$' >/dev/null || fail "run_full_check does not call gate_times"

if [ "$fails" -gt 0 ]; then
    echo "check-gate-step-times: FAIL"
    exit 1
fi
echo "check-gate-step-times: ok ($(printf '%s\n' "$body" | grep -c 'gate_step "\[') steps timed)"
