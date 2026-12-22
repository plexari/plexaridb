#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# sign-offs.sh -- does every commit in a range carry its author's sign-off?
#
# A contributor certifies the Developer Certificate of Origin by ending the
# commit message with "Signed-off-by: Name <address>", which `git commit -s`
# writes.  The sign-off workflow runs this on a pull request from a fork.
#
# A commit passes when one line of its message is a sign-off whose address
# is the commit author's, in any letter case: somebody else's sign-off does
# not certify the author's work.  Merge commits are not read, since `git
# merge` writes them; a reviewer sees any change made in one.
#
# usage: sign-offs.sh <base> <head>   the commits in head and not in base
#
# Exit 0 when every commit passes, 1 when one does not, 2 when the range
# cannot be read.
set -uo pipefail

if [ $# -ne 2 ]; then
    echo "usage: sign-offs.sh <base> <head>" >&2
    exit 2
fi
if ! commits=$(git rev-list --reverse --no-merges "$1..$2" --); then
    echo "sign-offs: cannot read the commits in $1..$2" >&2
    exit 2
fi

read_count=0
missing=0
for commit in $commits; do
    read_count=$((read_count + 1))
    author=$(git show -s --format=%ae "$commit") || exit 2
    message=$(git show -s --format=%B "$commit") || exit 2
    signed=no
    while IFS= read -r line; do
        line="${line%$'\r'}"
        case "${line,,}" in
            "signed-off-by: "*" <${author,,}>") signed=yes ;;
        esac
    done <<< "$message"
    if [ "$signed" = no ]; then
        # The message is the contributor's text, so it is not printed: a
        # line of it could be read as a command by the Actions runner.
        echo "  $commit has no sign-off by its author's address"
        missing=$((missing + 1))
    fi
done

if [ "$missing" -gt 0 ]; then
    echo "sign-offs: $missing of $read_count commit(s) not signed off."
    echo "Read \"Sign Your Commits Off\" in CONTRIBUTING.md: it says what a sign-off"
    echo "certifies and how to add one to commits already made."
    exit 1
fi
echo "sign-offs: ok ($read_count commit(s) read)"
