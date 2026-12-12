#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-extension-bundle.sh -- the committed extension bundle is the one its
# sources build.
#
# THE CLASS
#
# sql/extension/versions/plexaridb--0.1.0.sql, the script CREATE EXTENSION
# runs, is generated from sql/extension/*.sql (tools/build_extension_sql.sh,
# a make rule on the sources' mtimes).  A commit that changes a source and
# not the bundle ships the old definition: a fresh checkout's mtimes leave
# make content with the committed bundle, so, for example, a REVOKE added
# to a source to withhold a function from PUBLIC is not installed, while
# every test that rebuilt the bundle locally passes.
#
# THE RULE
#
# 1. The committed bundle equals what tools/build_extension_sql.sh builds
#    from the committed sources (its --check).  Regenerate with
#    ./tools/build_extension_sql.sh and commit the bundle with the source.
# 2. The same holds for the enterprise extension's bundle,
#    enterprise/plexaridb_enterprise--0.1.0.sql, and
#    tools/build_enterprise_sql.sh over enterprise/sql/.
# 3. enterprise/Makefile makes that bundle a prerequisite of `all`.  PGXS
#    installs the bundle as it finds it, so without the prerequisite an
#    edited enterprise source is built and installed with the old
#    definition, and every test that creates the extension tests the old
#    code.
# A tree without enterprise/ (the public one) has only the first to hold.
set -euo pipefail
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
bad=0
if ! out=$("$root/tools/build_extension_sql.sh" --check 2>&1); then
    echo "check-extension-bundle: sql/extension/versions/plexaridb--0.1.0.sql is not what its sources build:"
    echo "$out" | sed 's/^/  /'
    echo "  Run ./tools/build_extension_sql.sh and commit the bundle with the source."
    bad=1
fi
if [ -d "$root/enterprise/sql" ]; then
    if ! ent=$("$root/tools/build_enterprise_sql.sh" --check 2>&1); then
        echo "check-extension-bundle: enterprise/plexaridb_enterprise--0.1.0.sql is not what enterprise/sql/ builds:"
        echo "$ent" | sed 's/^/  /'
        echo "  Run ./tools/build_enterprise_sql.sh and commit the bundle with the source."
        bad=1
    fi
    if ! grep -qE '^all:.*\bplexaridb_enterprise--0\.1\.0\.sql\b' "$root/enterprise/Makefile"; then
        echo "check-extension-bundle: enterprise/Makefile does not make the bundle a prerequisite of all;"
        echo "  a build would install the enterprise bundle as it found it"
        bad=1
    fi
fi
[ "$bad" = 0 ] || exit 1
echo "check-extension-bundle: OK (the bundles match sql/extension and enterprise/sql; the enterprise build regenerates its bundle)"
