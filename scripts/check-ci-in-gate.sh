#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-ci-in-gate.sh -- every script in scripts/ci/ is run by the gate or
# exempted with a reason.
#
# THE CLASS
#
# The gate (./docker-dev.sh check) runs every scripts/check-*.sh rule, but a
# script in scripts/ci/ runs only where something calls it.  scripts/ci/lint.sh
# was called by no gate step, so its license-header check failed on main
# while the gate passed.  A new script of checks added to scripts/ci/ would
# be left out the same way, and nothing would say so.
#
# THE RULE
#
# Each scripts/ci/*.sh is either run by the gate or named in docker-dev.sh's
# GATE_EXEMPT_CI_SCRIPTS with a reason.  A script is run by the gate when a
# line that is not a comment invokes it (bash, sh, source, ".", or a ./
# path) in docker-dev.sh, in a scripts/check-*.sh rule (the gate runs them
# all), or in a scripts/ci/ script that is itself run by the gate and not
# exempted (an exempted script may be called by a rule for one of its modes,
# as check-public-tree.sh lists build-public-mirror.sh's excludes, without
# what it calls being run).  An exemption with no reason, one naming no
# script, and one naming a script a gate step in docker-dev.sh runs (a stale
# exemption) each fail.
#
# Usage: scripts/check-ci-in-gate.sh [root]   (the root defaults to the
# repository; scripts/check-rule-teeth.sh runs it on a mutated copy)

set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT="${1:-.}"

python3 - "$ROOT" <<'PY'
import glob
import os
import re
import sys

root = sys.argv[1]
dd_path = os.path.join(root, "docker-dev.sh")
dd = open(dd_path, encoding="utf-8").read()
bad = []

m = re.search(r"^GATE_EXEMPT_CI_SCRIPTS=\((.*?)^\)", dd, re.M | re.S)
exempt = {}
if not m:
    bad.append("docker-dev.sh: GATE_EXEMPT_CI_SCRIPTS not found")
else:
    for entry in re.findall(r'"([^"]*)"', m.group(1)):
        name, _, reason = entry.partition(":")
        exempt[name] = reason.strip()

scripts = {os.path.basename(f)[:-len(".sh")]
           for f in glob.glob(os.path.join(root, "scripts", "ci", "*.sh"))}
if not scripts:
    sys.exit("check-ci-in-gate: FAIL -- no scripts/ci/*.sh found under " + root)


def invoked(path):
    """The scripts/ci/ scripts a file invokes on a line that is not a comment.
    A command inside a quoted string (a rule's own test text) is no call."""
    names = set()
    for line in open(path, encoding="utf-8", errors="replace"):
        code = line.split("#", 1)[0] if line.lstrip().startswith("#") else line
        if not code.strip():
            continue
        for n in re.findall(r'(?:(?<!["\'\w])(?:bash|sh|source|exec)|(?:^|[;&|(]\s*)\.)\s+"?(?:\$\{?\w+\}?/)?\.?/?scripts/ci/([\w-]+)\.sh'
                            r'|(?:^|[\s;&|(])\./scripts/ci/([\w-]+)\.sh'
                            r'|^\s*"?\$\{?\w+\}?/scripts/ci/([\w-]+)\.sh', code):
            names.update(x for x in n if x)
    return names


by_steps = invoked(dd_path)
run = set(by_steps)
for f in glob.glob(os.path.join(root, "scripts", "check-*.sh")):
    run |= invoked(f)
frontier = set(run)
while frontier:
    nxt = set()
    for n in frontier:
        p = os.path.join(root, "scripts", "ci", n + ".sh")
        if os.path.exists(p) and n not in exempt:
            nxt |= invoked(p) - run
    run |= nxt
    frontier = nxt

for name in sorted(scripts):
    if name in exempt:
        if name in by_steps:
            bad.append(f"GATE_EXEMPT_CI_SCRIPTS exempts {name}.sh, which a gate step "
                       "runs; drop the stale exemption")
    elif name not in run:
        bad.append(f"scripts/ci/{name}.sh is not run by the gate and not in "
                   "GATE_EXEMPT_CI_SCRIPTS; run it from a gate step or a check-*.sh "
                   "rule, or exempt it with the reason")
for name, reason in sorted(exempt.items()):
    if name not in scripts:
        bad.append(f"GATE_EXEMPT_CI_SCRIPTS names {name}, which is no scripts/ci/*.sh")
    if not reason:
        bad.append(f"GATE_EXEMPT_CI_SCRIPTS exempts {name}.sh without a reason")

if bad:
    print("check-ci-in-gate: FAIL -- a CI script is left out of the gate without a reason")
    for b in bad:
        print("  " + b)
    sys.exit(1)
gated = len((scripts & run) - set(exempt))
print(f"check-ci-in-gate: OK ({gated} CI scripts run by the gate, "
      f"{len(scripts) - gated} exempt with a reason)")
PY
