#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-ci-public-guard.sh -- the GitHub Actions workflows ci.yml and
# license-boundary.yml run only where Actions minutes are free.
#
# THE CLASS
#
# Actions minutes are billed to a private repository, and a private copy
# without working billing fails every run at "Set up job".  These workflows
# therefore run on the public repository only, by a guard on each job.  A
# job added without the guard runs, and dies, on every private push.
#
# THE RULE
#
# In .github/workflows/ci.yml and license-boundary.yml every job carries
# `if: ${{ !github.event.repository.private }}` (alone or as a conjunct), or
# needs a job that does.  The check does not read cross-version.yml or
# release-artifacts.yml (the latter runs on version tags only).
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, sys

GUARD = re.compile(r"!\s*github\.event\.repository\.private")
bad = []
for wf in (".github/workflows/ci.yml", ".github/workflows/license-boundary.yml"):
    text = open(wf, encoding="utf-8").read()
    jm = re.search(r"^jobs:\s*$", text, re.M)
    if not jm:
        bad.append(f"{wf}: no jobs")
        continue
    body = text[jm.end():]
    jobs = {}
    for m in re.finditer(r"^  ([A-Za-z0-9_-]+):\s*$((?:\n(?:    .*|\s*))*)", body, re.M):
        jobs[m.group(1)] = m.group(2)
    if not jobs:
        bad.append(f"{wf}: no jobs read")
    guarded = {}
    def is_guarded(name, seen=()):
        if name in guarded:
            return guarded[name]
        b = jobs.get(name, "")
        own = re.search(r"^    if:\s*(.+)$", b, re.M)
        ok = bool(own and GUARD.search(own.group(1)))
        if not ok:
            nm = re.search(r"^    needs:\s*(.+)$", b, re.M)
            needs = re.findall(r"[A-Za-z0-9_-]+", nm.group(1)) if nm else []
            ok = any(n in jobs and n not in seen and is_guarded(n, seen + (name,)) for n in needs)
        guarded[name] = ok
        return ok
    for name in jobs:
        if not is_guarded(name):
            bad.append(f"{wf}: job {name} has no public-repository guard and needs no guarded job")

if bad:
    print("check-ci-public-guard: a job runs on the private repository, where its runs die:")
    for b in bad:
        print("  " + b)
    print("Add `if: ${{ !github.event.repository.private }}` to the job.")
    sys.exit(1)
print("check-ci-public-guard: ok")
PY
