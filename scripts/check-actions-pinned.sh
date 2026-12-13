#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-actions-pinned.sh -- every GitHub Action a workflow uses is named
# by a commit, and new releases of it are proposed only after a wait.
#
# THE CLASS
#
# `uses: owner/action@v4` names a tag, and the action's publisher (or
# whoever holds the publisher's account) can move a tag to other code.
# The next workflow run executes that code with the repository checked
# out and the run's token, and no change in this repository shows it.
#
# THE RULE
#
#  1. In every workflow under .github/workflows/, each `uses:` names its
#     action by a full commit id (forty hexadecimal digits), followed by
#     a comment giving the release that commit is (`# v4.4.0`), which is
#     what a reviewer and Dependabot read.  An action of this repository
#     (`uses: ./path`) is exempt: it changes only with the repository.
#  2. .github/dependabot.yml proposes updates for the github-actions
#     ecosystem, so that the pinned commits do not go stale, and gives
#     them a cooldown of at least seven days, so that a release published
#     from a compromised account is not proposed on the day it appears.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import glob, re, sys

bad = []
workflows = sorted(glob.glob(".github/workflows/*.yml") + glob.glob(".github/workflows/*.yaml"))
if not workflows:
    bad.append(".github/workflows: no workflow read")
uses = 0
for wf in workflows:
    for no, line in enumerate(open(wf, encoding="utf-8"), 1):
        m = re.match(r"\s*(?:-\s*)?uses:\s*(\S+)\s*(#.*)?$", line)
        if not m:
            continue
        uses += 1
        ref, comment = m.group(1).strip("'\""), m.group(2) or ""
        if ref.startswith("./"):
            continue
        if not re.fullmatch(r"[^@\s]+@[0-9a-f]{40}", ref):
            bad.append(f"{wf}:{no}: {ref} is not pinned to a commit")
        elif not re.match(r"#\s*v?\d+(\.\d+)*\s*$", comment):
            bad.append(f"{wf}:{no}: {ref} has no comment naming the release (# v1.2.3)")
if workflows and not uses:
    bad.append(".github/workflows: no `uses:` line read")

try:
    config = open(".github/dependabot.yml", encoding="utf-8").read()
except FileNotFoundError:
    config = None
    bad.append(".github/dependabot.yml: not found, so nothing proposes updates to the pinned actions")
if config is not None:
    # The entry for the github-actions ecosystem: from its line to the
    # next entry of the list, or the end of the file.
    m = re.search(r"^  - package-ecosystem:\s*[\"']?github-actions[\"']?\s*$(.*?)(?=^  - |\Z)",
                  config, re.M | re.S)
    if not m:
        bad.append(".github/dependabot.yml: no entry for the github-actions ecosystem")
    else:
        days = re.search(r"^    cooldown:\s*\n(?:      .*\n)*?      default-days:\s*(\d+)\s*$",
                         m.group(1), re.M)
        if not days:
            bad.append(".github/dependabot.yml: the github-actions entry has no cooldown")
        elif int(days.group(1)) < 7:
            bad.append(f".github/dependabot.yml: the cooldown is {days.group(1)} days, under seven")

if bad:
    print("check-actions-pinned: an action can change without a change in this repository:")
    for b in bad:
        print("  " + b)
    print("Name the action by its commit: `uses: owner/action@<forty hex digits> # v1.2.3`.")
    sys.exit(1)
print(f"check-actions-pinned: ok ({uses} uses in {len(workflows)} workflows)")
PY
