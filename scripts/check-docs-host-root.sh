#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-docs-host-root.sh -- the root of the documentation's host leads to
# the documentation.
#
# THE CLASS
#
# The site is built for a path below its host (docs/scripts/site.mjs), and
# .github/workflows/docs-site.yml lays it out for the host after the build,
# on main only.  What that step gets wrong shows first on the published
# site: https://docs.plexari.com/ answered 404 while every page below it,
# and every check of the build, was right.
#
# THE RULE
#
# The step is run as the workflow has it, on a stand-in for the built site.
# Where this repository's site holds the host, the site is below the base
# path and a page at the root sends the reader to it, by a refresh and by a
# link.  Where it does not, the built site is published as it is.
#
# Usage: scripts/check-docs-host-root.sh [root]   (the root defaults to the
# repository; scripts/check-rule-teeth.sh runs it on a mutated copy)

set -uo pipefail
ROOT="$(cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}" && pwd)"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
fail=0
bad() { echo "check-docs-host-root: $1"; fail=1; }

# The lines of the step's `run: |` block, without their indentation.
awk '/- name: Lay the site out for the host/ { step = 1 }
     step && /^        run: \|$/ { body = 1; next }
     body && /^ {0,9}[^ ]/ { exit }
     body { print substr($0, 11) }' \
    "$ROOT/.github/workflows/docs-site.yml" > "$WORK/step.sh"
[ -s "$WORK/step.sh" ] || { bad "docs-site.yml has no step that lays the site out for the host"; exit 1; }
BASE=$(sed -n 's/^export const BASE = "\(.*\)";$/\1/p' "$ROOT/docs/scripts/site.mjs")

mkdir -p "$WORK/tree/docs/dist" "$WORK/tree/docs/scripts"
cp "$ROOT/docs/scripts/site.mjs" "$WORK/tree/docs/scripts/"
echo "the home page" > "$WORK/tree/docs/dist/index.html"

# lay HOLDS_HOST: runs the step; the result is in $WORK/$1/site.
lay() {
    mkdir -p "$WORK/$1"
    (cd "$WORK/tree" && RUNNER_TEMP="$WORK/$1" HOLDS_HOST="$1" bash -e "$WORK/step.sh") ||
        bad "the step fails with DOCS_SITE_HOLDS_HOST '$1'"
}
is_home() { [ "$(cat "$1" 2>/dev/null)" = "the home page" ]; }

lay true
is_home "$WORK/true/site$BASE/index.html" || bad "the site is not below $BASE when it holds the host"
page=$(cat "$WORK/true/site/index.html" 2>/dev/null)
[[ "$page" == *"<meta http-equiv=\"refresh\" content=\"0; url=$BASE/\">"* ]] ||
    bad "the host's root does not send the reader to $BASE/"
[[ "$page" == *"<a href=\"$BASE/\">"* ]] || bad "the host's root has no link to $BASE/"

lay false
is_home "$WORK/false/site/index.html" || bad "the site is not published as built when another site holds the host"

[ "$fail" -eq 0 ] || exit 1
echo "check-docs-host-root: OK (the host's root leads to $BASE/)"
