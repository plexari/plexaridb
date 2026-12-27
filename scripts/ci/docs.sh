#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# docs.sh -- the docs site builds, and its generated pages are current.
#
# Runs in a container with a pinned Node (no Node on the host needed), from
# docs/package-lock.json:
#   1. regenerates the API reference, the site's stats and the Performance
#      pages' tables, and fails when any differs from what is committed;
#   2. tests what the site reads out of CHANGELOG.md
#      (docs/scripts/changelog.test.mjs);
#   3. builds the site (astro build), which writes llms.txt and a Markdown
#      copy of every page (docs/scripts/llms.mjs);
#   4. reads the build (docs/scripts/check-site.mjs): every internal link
#      resolves, llms.txt lists every page, and every page names the
#      latest release, and the What's New page holds the changelog;
#   5. audits the lockfile (npm audit): any published advisory against a
#      package the site installs fails, at every severity.  The audit asks
#      the npm registry, so this step needs the network; a registry it
#      cannot reach fails too, never passes unchecked.
#
# The packages install into docs/node_modules (ignored by git) once, and
# again when the lockfile changes.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# node:22-slim, Node 22.23.5, pinned by digest.
NODE_IMAGE="node:22-slim@sha256:e9f565d32859f0cbfb52125eafe8be39390f24dac302dc3cdf566e8ba3ab21ee"

if ! command -v docker >/dev/null 2>&1; then
    echo "docs: docker is not available"
    exit 1
fi

run_node() {
    docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -e npm_config_cache=/tmp/.npm \
        -e ASTRO_TELEMETRY_DISABLED=1 -v "$REPO_ROOT:/w" -w /w/docs "$NODE_IMAGE" "$@"
}

stamp="$REPO_ROOT/docs/node_modules/.lock-sha256"
want="$(sha256sum "$REPO_ROOT/docs/package-lock.json" | cut -d' ' -f1)"
if [ "$(cat "$stamp" 2>/dev/null)" != "$want" ]; then
    echo "--- npm ci (docs/package-lock.json) ---"
    run_node npm ci --no-audit --no-fund
    echo "$want" > "$stamp"
fi

echo "--- regenerate the API reference and the stats ---"
before="$(mktemp -d)"
trap 'rm -rf "$before"' EXIT
cp -r "$REPO_ROOT/docs/src/content/docs/reference" "$before/reference"
cp "$REPO_ROOT/docs/src/data/stats.json" "$before/stats.json"
perf="$REPO_ROOT/docs/src/content/docs/performance"
cp -r "$perf" "$before/performance"
run_node node scripts/generate-reference.mjs >/dev/null
run_node node scripts/generate-stats.mjs >/dev/null
run_node node scripts/generate-bench-tables.mjs >/dev/null
if ! diff -r "$before/reference" "$REPO_ROOT/docs/src/content/docs/reference" >/dev/null \
   || ! diff "$before/stats.json" "$REPO_ROOT/docs/src/data/stats.json" >/dev/null \
   || ! diff -r "$before/performance" "$perf" >/dev/null; then
    echo "docs: FAIL -- the generated pages were out of date; regenerating changed:"
    diff -rq "$before/reference" "$REPO_ROOT/docs/src/content/docs/reference" || true
    diff -q "$before/stats.json" "$REPO_ROOT/docs/src/data/stats.json" || true
    diff -rq "$before/performance" "$perf" || true
    echo "The regenerated files are in the tree now: read the diff and commit it."
    exit 1
fi

echo "--- what the site reads out of the changelog ---"
run_node node --test --test-reporter=dot scripts/changelog.test.mjs

echo "--- astro build ---"
run_node npm run build --silent

echo "--- the built site ---"
run_node node scripts/check-site.mjs

echo "--- npm audit (docs/package-lock.json) ---"
if ! run_node npm audit --update-notifier=false; then
    echo "docs: FAIL -- npm audit reported advisories, or could not reach the"
    echo "registry (the report above says which).  Upgrade what it names in"
    echo "docs/package.json, re-resolve the lockfile, and rebuild."
    exit 1
fi

echo "docs: PASS"
