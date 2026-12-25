#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Build pre-compiled release tarballs for each PG version.
# The release workflow runs it on a version tag and publishes the tarballs in
# the GitHub release, where install-remote.sh downloads them from.
#
# Each tarball contains everything a binary install needs:
#   plexaridb.so / .control / --<version>.sql         core extension (Apache 2.0);
#       the install script holds the default SQL modules, so CREATE
#       EXTENSION plexaridb is the whole install
#   plexaridb-bolt                                 standalone Bolt/HTTP sidecar
#   modules/optional/ + load_runtime_modules.sh    the optional SQL modules
#       (change capture), which are not part of the extension, and the
#       loader that applies the ones PDB_OPTIONAL_MODULES names
#   built-for-postgresql                           the PostgreSQL release the
#       library was compiled against, such as 16.16; install-remote.sh
#       refuses an older server (see there)
#
# plexaridb_enterprise (commercially licensed) is deliberately not packaged here; it ships
# through its own licensed channel.
#
# Build on the oldest system still served by its vendor and by the
# PostgreSQL package repository (Ubuntu 22.04 today), so that the binaries
# do not ask for a newer C library than users have.  The build checks it:
# a binary that needs a C library newer than GLIBC_FLOOR stops the release.
#
# Usage: ./build-release.sh [version]
# Output: dist/plexaridb-<ver>-pg<pgver>-<os>-<arch>.tar.gz + dist/SHA256SUMS-<os>-<arch>
#
# The version is plexaridb.control's default_version, the one definition the
# extension and the Bolt server report (scripts/check-version.sh).  A version
# given as the argument (a release tag's) must be that one: a tarball named
# for another version would hold an extension that reports a different one.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

VERSION=$(sed -n "s/^default_version = '\(.*\)'/\1/p" plexaridb.control)
if [ -z "$VERSION" ]; then
    echo "Error: plexaridb.control has no default_version" >&2
    exit 1
fi
if [ -n "${1:-}" ] && [ "$1" != "$VERSION" ]; then
    echo "Error: asked to build version $1, but plexaridb.control's default_version is $VERSION" >&2
    exit 1
fi

# The build generates the extension's install script with tools that read
# TOML through Python's own library, which Python has had since 3.11.  Said
# here, at the start, where the other way to learn it is a traceback from
# the middle of make.
if ! python3 -c 'import sys; sys.exit(sys.version_info < (3, 11))' 2>/dev/null; then
    echo "Error: the build needs python3 to be Python 3.11 or newer; it is $(python3 --version 2>&1 || echo missing)" >&2
    exit 1
fi

# The PostgreSQL major versions a release is built for: the supported ones,
# the same list as the CI matrix (scripts/check-version-matrix.sh).
PG_VERSIONS="15 16 17 18"
ARCH=$(uname -m)
# MARCH: never ship -march=native — it encodes the build machine's CPU and
# SIGILLs elsewhere. x86-64-v3 matches the AVX2 floor the Makefile already
# imposes via -mavx2 (Haswell 2013+ / Zen+).
case "$ARCH" in
    x86_64)  ARCH_LABEL="amd64"; MARCH="x86-64-v3" ;;
    aarch64) ARCH_LABEL="arm64"; MARCH="armv8-a" ;;
    *)       ARCH_LABEL="$ARCH"; MARCH="native" ;;
esac
OS=$(uname -s | tr '[:upper:]' '[:lower:]')

# NO_BITCODE=1 skips LLVM bitcode emission (with_llvm=no) — for build
# containers without a clang/llvm matching the PG packages. Costs only
# JIT inlining of extension functions.
EXTRA_MAKEFLAGS="${NO_BITCODE:+with_llvm=no}"

# The newest C library version a released binary may ask for: the one RHEL 9
# ships, the oldest among the systems the tarballs are meant for.
GLIBC_FLOOR="${GLIBC_FLOOR:-2.34}"

mkdir -p dist
BUILT=0

for PG_VER in $PG_VERSIONS; do
    PG_CONFIG="/usr/lib/postgresql/${PG_VER}/bin/pg_config"

    if [ ! -x "$PG_CONFIG" ]; then
        echo "--- Skipping PG $PG_VER (not installed)"
        continue
    fi

    echo "==> Building for PostgreSQL $PG_VER ..."
    make clean >/dev/null 2>&1 || true
    make -j"$(nproc)" PG_CONFIG="$PG_CONFIG" MARCH="$MARCH" $EXTRA_MAKEFLAGS
    make bolt PG_CONFIG="$PG_CONFIG" MARCH="$MARCH" $EXTRA_MAKEFLAGS

    if [ "$OS" = linux ]; then
        bash scripts/glibc-floor.sh "$GLIBC_FLOOR" plexaridb.so plexaridb-bolt
    fi

    STAGING=$(mktemp -d)

    # Core extension — the freshly built repo-root .so, never the copy in
    # pkglibdir (that one may be a stale earlier install).
    cp plexaridb.so      "$STAGING/"
    cp plexaridb.control "$STAGING/"
    cp plexaridb--0.1.0.sql "$STAGING/"
    # The upgrade scripts from earlier releases, once there are any; not
    # the one that waits for its release's version.
    for f in sql/extension/versions/plexaridb--*--*.sql; do
        case "$f" in *--unreleased.sql) continue ;; esac
        if [ -f "$f" ]; then cp "$f" "$STAGING/"; fi
    done

    # Bolt/HTTP sidecar daemon
    cp plexaridb-bolt "$STAGING/"

    # The optional SQL modules + the loader that substitutes MODULE_PATHNAME
    mkdir -p "$STAGING/modules"
    cp -r sql/modules/optional "$STAGING/modules/optional"
    cp scripts/load_runtime_modules.sh "$STAGING/"

    # "PostgreSQL 16.16 (Ubuntu ...)" -> 16.16
    "$PG_CONFIG" --version | awk '{ print $2 }' > "$STAGING/built-for-postgresql"

    TARBALL="plexaridb-${VERSION}-pg${PG_VER}-${OS}-${ARCH_LABEL}.tar.gz"
    tar czf "dist/$TARBALL" -C "$STAGING" .
    rm -rf "$STAGING"
    BUILT=$((BUILT + 1))

    echo "    dist/$TARBALL ($(du -h "dist/$TARBALL" | cut -f1))"
done

if [ "$BUILT" -eq 0 ]; then
    echo "Error: no PostgreSQL dev installation found under /usr/lib/postgresql/ for any of $PG_VERSIONS"
    exit 1
fi

# Arch-suffixed so checksum files from parallel CI arch builds don't collide
# when attached to the same release.
(cd dist && sha256sum plexaridb-*.tar.gz > "SHA256SUMS-${OS}-${ARCH_LABEL}")

echo ""
echo "==> Release artifacts:"
ls -lh dist/
echo ""
echo "install-remote.sh downloads these from the GitHub release v${VERSION}"
