#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Does a change need the version matrix (scripts/ci/build-matrix.sh)?
#
# The cross-version workflow runs on every pull request, so that its summary
# job always reports and can be a required check; this script lets it leave
# the builds out for a change that cannot move their result.
#
# Prints "true" or "false".  The answer is "false" only when every changed
# path is one the matrix neither builds nor tests: the documentation site,
# the benchmarks, the examples, the deployment files, the client drivers,
# the fuzzing harnesses, the openCypher TCK, the Bolt server (which has a
# job of its own), a Markdown file, the license texts, or a workflow other
# than the matrix's own.  Any other path answers "true", and so does a
# change whose paths cannot be read: an unknown base, a base this clone
# does not have.
#
# usage: cross-version-needed.sh <base> [<head>]   the paths that differ
#                                                  between two commits
#                                                  (head defaults to HEAD)
#        cross-version-needed.sh --paths           paths on standard input,
#                                                  one per line
set -u

skippable() {
    case "$1" in
        .github/workflows/cross-version.yml) return 1 ;;
        docs/*|bench/*|examples/*|deploy/*|drivers/*|fuzz/*|tck/*|bolt/*|.github/*) return 0 ;;
        *.md|LICENSE|NOTICE) return 0 ;;
        *) return 1 ;;
    esac
}

decide() {
    local path
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        if ! skippable "$path"; then
            echo true
            return
        fi
    done
    echo false
}

if [ "${1:-}" = "--paths" ]; then
    decide
    exit 0
fi

base="${1:-}"
head="${2:-HEAD}"
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
# A branch's first push names a base of all zeros.
if [ -z "$base" ] || [ -z "${base//0/}" ]; then
    echo true
    exit 0
fi
# A rename counts as the path removed and the path added, so a source file
# renamed to a skippable name still asks for the matrix.
if ! paths="$(git diff --name-only --no-renames "$base" "$head" 2>/dev/null)"; then
    echo true
    exit 0
fi
printf '%s\n' "$paths" | decide
