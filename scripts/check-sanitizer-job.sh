#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-sanitizer-job.sh -- the sanitizer build runs the main regress
# schedule on every change, and a report from it fails the change.
#
# THE CLASS
#
# Undefined behaviour that works on the machines at hand: a value read
# through a pointer that is not aligned for its type, a null pointer
# handed to memcpy with a length of zero.  No test fails on it, since
# the answer is right where the tests run; only the build instrumented
# with AddressSanitizer and UndefinedBehaviorSanitizer reports it, and
# only on code a test reaches.  A sanitizer job that runs a handful of
# statements, or whose failure does not fail the run, lets such code in.
#
# THE RULE
#
#  1. The `sanitizer` job of .github/workflows/ci.yml runs
#     `bash scripts/ci/sanitizer.sh main`: the smoke statements and then
#     the main schedule.
#  2. That job does not carry `continue-on-error`, so its failure fails
#     the run.
#  3. tools/sanitizer_smoke.sh, which gives the verdict inside the image,
#     counts a report written to the server log as it counts a report
#     file.  The runtimes write to the log when they cannot write a file,
#     and a verdict that reads only the files then passes with reports in
#     plain sight.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, sys

bad = []
try:
    lines = open(".github/workflows/ci.yml", encoding="utf-8").read().split("\n")
except OSError:
    lines = []
    bad.append(".github/workflows/ci.yml: not found")

# The job's lines: from `  sanitizer:` to the next key at the same depth.
job, inside = [], False
for line in lines:
    if re.match(r"  sanitizer:\s*$", line):
        inside = True
        continue
    if inside and re.match(r"  [A-Za-z0-9_-]+:\s*$", line):
        break
    if inside:
        job.append(line)
code = [l for l in job if not l.lstrip().startswith("#")]
if lines and not job:
    bad.append(".github/workflows/ci.yml: no `sanitizer` job")
elif job:
    runs = [l.split("run:", 1)[1].strip() for l in code if re.match(r"\s*(-\s*)?run:", l)]
    if "bash scripts/ci/sanitizer.sh main" not in runs:
        bad.append(".github/workflows/ci.yml: the sanitizer job does not run "
                   "`bash scripts/ci/sanitizer.sh main` (it runs: " + ("; ".join(runs) or "nothing") + ")")
    if any(re.match(r"\s*continue-on-error:", l) for l in code):
        bad.append(".github/workflows/ci.yml: the sanitizer job carries continue-on-error, "
                   "so a report does not fail the run")

try:
    smoke = open("tools/sanitizer_smoke.sh", encoding="utf-8").read()
except OSError:
    smoke = ""
    bad.append("tools/sanitizer_smoke.sh: not found")
if smoke:
    verdict = [l for l in smoke.split("\n")
               if l.startswith("if ") and '"$SAN_FOUND" -ne 0' in l]
    if len(verdict) != 1:
        bad.append("tools/sanitizer_smoke.sh: the verdict line (the `if` that tests $SAN_FOUND) "
                   f"was read {len(verdict)} times, not once")
    elif '"$LOG_FOUND" -ne 0' not in verdict[0]:
        bad.append("tools/sanitizer_smoke.sh: the verdict does not count a report in the server log "
                   "($LOG_FOUND)")
    if "\n    LOG_FOUND=1\n" not in smoke:
        bad.append("tools/sanitizer_smoke.sh: nothing sets LOG_FOUND when the server log holds a report")

if bad:
    print("check-sanitizer-job: undefined behaviour can come in without a failed check:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-sanitizer-job: ok (the job runs the main schedule, its failure fails the run, "
      "and the server log counts)")
PY
