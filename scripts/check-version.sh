#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-version.sh -- every place that names the release agrees with
# plexaridb.control.
#
# THE CLASS
#
# A version typed by hand in several places (the control files, the
# binary's header, the Bolt server's build_info metric) drifts: a change
# made in one place leaves the others reporting the old release, and a
# comparison of the binary's version with the installed one has to parse
# its way around the mismatch.  So one file defines it and the rest derive
# it.
#
# THE RULE
#
# plexaridb.control's default_version is the one definition.
#   - The enterprise control file names the same version.
#   - The install scripts are plexaridb--<v>.sql (sql/extension/versions/)
#     and enterprise/plexaridb_enterprise--<v>.sql; an upgrade script's
#     name holds two versions (plexaridb--<a>--<b>.sql).  One in
#     sql/extension/versions/ either ends at a released version or waits
#     for one (plexaridb--<v>--unreleased.sql), and then starts at <v>,
#     which is no pre-release: changes after one go into its own script.
#   - The Makefiles' DATA lines and every tracked mention of an install
#     script name it with <v> (a dated benchmark record, the specs, the
#     CHANGELOG and HISTORY.md are history, and check-rule-teeth.sh's mutations plant stale
#     names on purpose; none of them is read).
#   - The Makefile builds the version into the extension from the control
#     file (PLEXARIDB_VERSION_STRING), and makes the objects that hold it
#     again when that file changes; the Bolt server's crate names the
#     same version and its metrics read the crate's (CARGO_PKG_VERSION);
#     no C or Rust source types a version into a build_info or version
#     string.
#   - plexaridb_basic's expected output shows <v> for the extension and
#     for pdb_version().
#   - The Helm chart's appVersion is <v>.
#   - The documentation pages show <v> where they show what an install
#     answers: extversion, pdb_version() and the health endpoint.  Prose
#     about one release ("0.1.0 only warns") names that release and is not
#     read.
set -euo pipefail
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$root"

fail=0
bad() { echo "check-version: $*"; fail=1; }

ver=$(sed -n "s/^default_version = '\(.*\)'/\1/p" plexaridb.control)
[ -n "$ver" ] || { echo "check-version: plexaridb.control has no default_version"; exit 1; }

if [ -f enterprise/plexaridb_enterprise.control ]; then
    ever=$(sed -n "s/^default_version = '\(.*\)'/\1/p" enterprise/plexaridb_enterprise.control)
    [ "$ever" = "$ver" ] || bad "enterprise control says '$ever', plexaridb.control '$ver'"
    [ -f "enterprise/plexaridb_enterprise--$ver.sql" ] \
        || bad "enterprise/plexaridb_enterprise--$ver.sql is missing"
    grep -qx "DATA = plexaridb_enterprise--$ver.sql" enterprise/Makefile \
        || bad "enterprise/Makefile's DATA does not name plexaridb_enterprise--$ver.sql"
fi

[ -f "sql/extension/versions/plexaridb--$ver.sql" ] \
    || bad "sql/extension/versions/plexaridb--$ver.sql is missing"
grep -qx "DATA = plexaridb--$ver.sql" Makefile \
    || bad "Makefile's DATA does not name plexaridb--$ver.sql"

# An upgrade script ends at a release the CHANGELOG shows, or waits for a
# version and starts at the current release.
case "$ver" in
    *-*) waits="put the change in the upgrade script that ends at $ver" ;;
    *) waits="name it plexaridb--$ver--unreleased.sql" ;;
esac
for f in sql/extension/versions/plexaridb--*--*.sql; do
    [ -e "$f" ] || continue
    to=${f##*--}
    to=${to%.sql}
    if [ "$to" != unreleased ]; then
        grep -qF "## [$to] - " CHANGELOG.md \
            || bad "$f ends at $to, which the CHANGELOG does not show as released; $waits"
        continue
    fi
    [ "$f" = "sql/extension/versions/plexaridb--$ver--unreleased.sql" ] \
        || bad "the upgrade script $f does not start at $ver, the last release"
    case "$ver" in
        *-*) bad "$f: $ver is a pre-release; put the change in the upgrade script that ends at $ver" ;;
    esac
done
grep -qxF 'DATA += $(filter-out %--unreleased.sql,$(wildcard sql/extension/versions/plexaridb--*--*.sql))' Makefile \
    || bad "Makefile's DATA does not install the upgrade scripts"

# Install-script names anywhere in the tracked tree.  An upgrade script's
# name in a line is dropped first; the file's own name, before the line
# number, stays, so that a hit says where it is.
vre=${ver//./\\.}
while IFS= read -r hit; do
    bad "stale install-script name: $hit"
done < <(git grep -nIE 'plexaridb(_enterprise)?--[0-9][0-9.]*(-[0-9A-Za-z.]+)?\.sql' -- . \
            ':!bench/comparisons/results' ':!specs' ':!CHANGELOG.md' ':!HISTORY.md' \
            ':!scripts/check-rule-teeth.sh' 2>/dev/null \
         | sed -E -e ':again' -e 's/^([^:]+:[0-9]+:.*)plexaridb(_enterprise)?--[0-9][0-9A-Za-z.-]*--[0-9][0-9A-Za-z.-]*\.sql/\1/' -e 't again' \
         | grep -E -o '^[^:]+:[0-9]+:|plexaridb(_enterprise)?--[0-9][0-9.]*(-[0-9A-Za-z.]+)?(--[0-9][0-9.]*(-[0-9A-Za-z.]+)?)?\.sql' \
         | awk -F: '/^[^:]+:[0-9]+:$/ {loc=$0; next} {print loc $0}' \
         | grep -vE ":plexaridb(_enterprise)?--$vre(--[0-9][0-9.]*(-[0-9A-Za-z.]+)?)?\.sql$" || true)

# The build passes the version from the control file to both binaries.
grep -q '^EXTVERSION := $(shell sed -n "s/^default_version' Makefile \
    || bad "Makefile does not read EXTVERSION from plexaridb.control"
grep -q 'PG_CPPFLAGS += -DPLEXARIDB_VERSION_STRING=\\"$(EXTVERSION)\\"' Makefile \
    || bad "Makefile does not pass PLEXARIDB_VERSION_STRING to the extension"
grep -qF "VERSION_SOURCES := \$(shell grep -rl --include='*.c' PLEXARIDB_VERSION_STRING src)" Makefile \
    && grep -qxF '$(VERSION_SOURCES:.c=.o) $(VERSION_SOURCES:.c=.bc): plexaridb.control' Makefile \
    || bad "Makefile does not make the objects that hold the version again when plexaridb.control changes"
grep -q "^VERSION=\$(sed -n \"s/^default_version" build-release.sh \
    || bad "build-release.sh does not read its version from plexaridb.control"
# The Helm chart labels what it deploys with the release (appVersion); its
# own version is the chart's and moves on its own.
grep -qx "appVersion: \"$ver\"" deploy/helm/plexaridb/Chart.yaml \
    || bad "deploy/helm/plexaridb/Chart.yaml's appVersion is not $ver"

# The Bolt server takes its version from its crate, which names the
# control file's, and its metrics read the crate's (CARGO_PKG_VERSION).
grep -qx "version = \"$ver\"" bolt/Cargo.toml \
    || bad "bolt/Cargo.toml's version is not $ver"
grep -q 'pub const VERSION: &str = env!("CARGO_PKG_VERSION");' bolt/src/metrics.rs \
    || bad "bolt/src/metrics.rs's VERSION is not the crate's (CARGO_PKG_VERSION)"

# No version typed into a C string where the build's version belongs.
while IFS= read -r hit; do
    bad "a version typed by hand: $hit"
done < <(git grep -nIE '(build_info\{[^}]*version=\\"[0-9]|VERSION_STRING[[:space:]]+"[0-9])' \
            -- src enterprise/src bolt/src 2>/dev/null || true)

exp=test/expected/plexaridb_basic.out
grep -qx " plexaridb | $ver" "$exp" || bad "$exp does not show extversion $ver"
awk '/^SELECT pdb_version\(\);/ {f=1; next} f && /^ [0-9]/ {print; exit}' "$exp" | grep -cx " $ver" >/dev/null \
    || bad "$exp does not show pdb_version() $ver"

# What the documentation's examples show an install answering.
pages=docs/src/content/docs
shown=$(find "$pages" -name '*.md' -o -name '*.mdx' | LC_ALL=C sort | while IFS= read -r page; do
    awk -v page="$page" '
        /^ plexaridb \| [0-9]/ {print page ":" FNR ": " $3}
        /^ pdb_version$/ {at = FNR + 2}
        FNR == at && /^ [0-9]/ {print page ":" FNR ": " $1}
        /^\{"status":.*"version":"[0-9]/ {
            v = $0; sub(/.*"version":"/, "", v); sub(/".*/, "", v)
            print page ":" FNR ": " v
        }' "$page"
done)
[ -n "$shown" ] || bad "no page under $pages shows an install's version; this rule reads nothing"
while IFS= read -r hit; do
    [ -z "$hit" ] || [ "${hit##*: }" = "$ver" ] || bad "an example shows another release: $hit"
done <<< "$shown"

if [ "$fail" -ne 0 ]; then
    echo "check-version: plexaridb.control's default_version ($ver) is the one definition; make the rest agree"
    exit 1
fi
echo "check-version: OK (every reference names $ver)"
