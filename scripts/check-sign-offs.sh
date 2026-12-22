#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-sign-offs.sh -- a pull request from a fork passes the sign-off
# check only when its commits are signed off by their authors.
#
# THE CLASS
#
# An outside contribution is accepted on its author's sign-off.  If the
# script that looks for it, scripts/ci/sign-offs.sh, passed a commit without
# one, or the workflow stopped running it, the commit would be merged with
# nothing certifying where it came from, and nobody would notice.
#
# THE RULE
#
#  1. In a repository made for this check, the script passes commits signed
#     off by their author and refuses a commit with no sign-off, with
#     somebody else's, or with an address that only resembles the author's.
#     It reads every commit of the range and none outside it, and refuses a
#     range it cannot read.
#  2. .github/workflows/sign-off.yml runs on pull requests, fetches the whole
#     history, and runs the script over the pull request's commits when they
#     come from another repository.
#
# Usage: scripts/check-sign-offs.sh [root]   (the root defaults to the
# repository; scripts/check-rule-teeth.sh runs it on a mutated copy)
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
cd "${1:-.}" || exit 1
SCRIPT="$PWD/scripts/ci/sign-offs.sh"
WORKFLOW=.github/workflows/sign-off.yml
fail=0

while IFS= read -r want; do
    if ! grep -qxF -- "$want" "$WORKFLOW"; then
        echo "FAIL: $WORKFLOW has no line '$want'."
        fail=1
    fi
done <<'LINES'
  pull_request:
          fetch-depth: 0
        if: ${{ github.event.pull_request.head.repo.full_name != github.repository }}
        run: bash scripts/ci/sign-offs.sh HEAD^1 HEAD^2
LINES

# The test repository takes nothing from the caller's Git settings: a
# signing key or a hook there would change what is committed.
repo=$(mktemp -d) || exit 1
trap 'rm -rf "$repo"' EXIT
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=Ada GIT_AUTHOR_EMAIL=ada@example.com
export GIT_COMMITTER_NAME=Ada GIT_COMMITTER_EMAIL=ada@example.com
cd "$repo" || exit 1
git init -q . || exit 1

commit() { git commit -q --allow-empty -m "$1" || exit 1; }

# The arguments: what the range holds, the exit status the script must
# give, and the range.
range_case() {
    local got
    bash "$SCRIPT" "$3" "$4" > out.txt 2>&1
    got=$?
    if [ "$got" != "$2" ]; then
        echo "FAIL: scripts/ci/sign-offs.sh exits $got for $1, not $2:"
        sed 's/^/    /' out.txt
        fail=1
    fi
}

# The arguments: what the message is, the exit status, and the message.
message_case() {
    git checkout -q --detach start || exit 1
    commit "$3"
    range_case "$1" "$2" start HEAD
}

commit "the base, which nobody signed off"
git tag start
signed=$'a change\n\nSigned-off-by: Ada <ada@example.com>'

message_case "a signed-off commit" 0 "$signed"
message_case "a sign-off above another trailer" 0 "$signed"$'\nRefs: #1'
message_case "an address in another letter case" 0 $'a change\n\nSigned-off-by: Ada <Ada@Example.com>'
message_case "a commit with no sign-off" 1 "a change"
message_case "a sign-off by somebody else" 1 $'a change\n\nSigned-off-by: Bob <bob@example.com>'
message_case "an address that ends like the author's" 1 $'a change\n\nSigned-off-by: Ada <not-ada@example.com>'
message_case "a sentence that mentions a sign-off" 1 "no Signed-off-by: Ada <ada@example.com>"

git checkout -q --detach start || exit 1
commit "unsigned"
commit "$signed"
range_case "an unsigned commit below a signed one" 1 start HEAD

# What the workflow checks out: the pull request merged into main, where
# main has moved on by a commit that nobody signed off.
git checkout -q --detach start || exit 1
commit "$signed"
git tag proposed
git checkout -q --detach start || exit 1
commit "a maintainer's commit"
git merge -q --no-ff -m "the merge" proposed || exit 1
range_case "a signed-off pull request merged into a newer main" 0 HEAD^1 HEAD^2
range_case "a merge commit within the range" 0 HEAD^1 HEAD

range_case "a base that does not exist" 2 no-such-commit HEAD

if [ "$fail" -ne 0 ]; then
    echo "check-sign-offs: an unsigned contribution could pass, or a signed one could be refused."
    exit 1
fi
echo "check-sign-offs: ok"
