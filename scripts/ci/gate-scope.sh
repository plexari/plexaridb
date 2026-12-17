#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Which gate does a change need: the whole one, or the documentation one
# (./docker-dev.sh check --docs)?
#
# Prints "docs" or "full".  The answer is "docs" only when at least one
# path changed and every changed path is prose that the documentation
# gate's steps cover.  The prose is listed, not inferred from a file's
# name alone, because some suites read every file in a directory whatever
# it is called (the fuzzing corpus, for one):
#   - a Markdown file in the repository's top directory;
#   - under docs/, a Markdown file, and any file of the documentation
#     site's content, assets or static files;
#   - a Markdown file under agents/ or .github/;
#   - the README.md directly in a top-level directory other than test/,
#     tck/ and bench/;
#   - drivers/python/README.md.
# Any other path answers "full", and so does a change whose paths cannot
# be read: a base this clone does not have, or a command that fails.
#
# usage: gate-scope.sh [<base>]   the paths that differ between the base
#                                 (origin/main by default) and the working
#                                 tree, uncommitted and untracked files
#                                 included
#        gate-scope.sh --paths    paths on standard input, one per line
set -u

prose() {
    case "$1" in
        */*) ;;
        *.md) return 0 ;;
        *) return 1 ;;
    esac
    case "$1" in
        docs/src/content/*|docs/src/assets/*|docs/public/*) return 0 ;;
        docs/*.md|docs/*.mdx|agents/*.md|.github/*.md) return 0 ;;
        drivers/python/README.md) return 0 ;;
        test/*|tck/*|bench/*) return 1 ;;
        */*/*) return 1 ;;
        */README.md) return 0 ;;
        *) return 1 ;;
    esac
}

decide() {
    local path seen=0
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        seen=1
        if ! prose "$path"; then
            echo full
            return
        fi
    done
    if [ "$seen" = 1 ]; then echo docs; else echo full; fi
}

if [ "${1:-}" = "--paths" ]; then
    decide
    exit 0
fi

base="${1:-origin/main}"
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || { echo full; exit 0; }
# Three lists: what the commits changed since the base, what the working
# tree changes on top of them, and the files git does not track yet.
# A rename counts as the path removed and the path added, so a source file
# renamed to a Markdown name is not taken for prose.  Paths print as they
# are (core.quotePath off), so one with letters outside ASCII is not
# refused for its quoting; git still quotes a path that holds a control
# character, and a quoted path answers "full".
if ! committed="$(git -c core.quotePath=false diff --name-only --no-renames "$base" HEAD -- 2>/dev/null)" ||
   ! uncommitted="$(git -c core.quotePath=false diff --name-only --no-renames HEAD -- 2>/dev/null)" ||
   ! untracked="$(git -c core.quotePath=false ls-files --others --exclude-standard 2>/dev/null)"; then
    echo full
    exit 0
fi
printf '%s\n%s\n%s\n' "$committed" "$uncommitted" "$untracked" | decide
