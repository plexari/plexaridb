#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# PlexariDB Install Script (pre-built binaries, no build tools needed)
#
# Usage:
#   curl -fsSL https://plexari.com/plexaridb/install.sh | sudo bash
#   curl -fsSL https://plexari.com/plexaridb/install.sh | sudo bash -s -- --pg-version 17
#
# Options:
#   --pg-version         PostgreSQL major version (auto-detected if omitted)
#   --version            PlexariDB version to install (default: the latest
#                        release)
#   --package FILE       Install from a local tarball instead of downloading
#   --checksums FILE     The release's checksum file for --package; the
#                        tarball is installed only if its SHA-256 is in it
#   --update             After installing a new release and restarting
#                        PostgreSQL: run ALTER EXTENSION plexaridb UPDATE in
#                        every database that has the extension, and check
#                        each.  Installs no files and restarts nothing
#   --configure-preload  Add plexaridb to shared_preload_libraries via
#                        ALTER SYSTEM (requires a running server; a restart
#                        is still needed afterwards — never done for you)
#   --check              Verify install without changing anything; with
#                        --package and --checksums, verify the tarball
#
# A downloaded tarball is always verified against the release's checksum
# file, which is downloaded from the same GitHub release.

set -euo pipefail

RELEASES_URL="https://github.com/plexari/plexaridb/releases"
PDB_VERSION="latest"
PG_VERSION=""
LOCAL_PACKAGE=""
LOCAL_CHECKSUMS=""
UPDATE_ONLY=0
CONFIGURE_PRELOAD=0
CHECK_ONLY=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --pg-version)        PG_VERSION="$2"; shift 2 ;;
        --version)           PDB_VERSION="$2"; shift 2 ;;
        --package)           LOCAL_PACKAGE="$2"; shift 2 ;;
        --checksums)         LOCAL_CHECKSUMS="$2"; shift 2 ;;
        --update)            UPDATE_ONLY=1; shift ;;
        --configure-preload) CONFIGURE_PRELOAD=1; shift ;;
        --check)             CHECK_ONLY=1; shift ;;
        -h|--help)
            sed -n '9,33p' "$0" | sed 's/^# \?//'
            exit 0
            ;;
        *) echo "Unknown option: $1"; exit 1 ;;
    esac
done

# Both values become part of file names and addresses.
if [[ -n "$PG_VERSION" && ! "$PG_VERSION" =~ ^[0-9]+$ ]]; then
    echo "Error: --pg-version takes a major version, such as 17"
    exit 1
fi
if [[ ! "$PDB_VERSION" =~ ^[0-9A-Za-z][0-9A-Za-z.-]*$ ]]; then
    echo "Error: --version takes a PlexariDB version, such as 0.1.0"
    exit 1
fi

echo "==============================="
echo "  PlexariDB Installer"
echo "==============================="

# --- Detect PostgreSQL ---
if [ -z "$PG_VERSION" ]; then
    if command -v pg_config &>/dev/null; then
        PG_VERSION=$(pg_config --version | grep -oP '\d+' | sed -n '1p')
    else
        echo "Error: PostgreSQL not found. Install PostgreSQL first, or pass --pg-version"
        exit 1
    fi
fi

# --- Detect architecture ---
ARCH=$(uname -m)
case "$ARCH" in
    x86_64)
        # Release binaries target x86-64-v3 (AVX2, Haswell 2013+ / Zen+).
        if ! grep -q avx2 /proc/cpuinfo 2>/dev/null; then
            echo "Warning: this CPU lacks AVX2; pre-built binaries will not run here."
            echo "         Build from source instead: https://github.com/plexari/plexaridb#manual"
        fi
        ;;
esac
case "$ARCH" in
    x86_64)  ARCH="amd64" ;;
    aarch64) ARCH="arm64" ;;
    *)
        echo "Error: Unsupported architecture: $ARCH"
        exit 1
        ;;
esac

# --- Detect OS ---
OS=$(uname -s | tr '[:upper:]' '[:lower:]')

echo "==> System:   $OS/$ARCH"
echo "==> Target:   PostgreSQL $PG_VERSION"
echo "==> Version:  PlexariDB $PDB_VERSION"

# --- Resolve paths ---
LIBDIR=$(pg_config --pkglibdir)
EXTDIR=$(pg_config --sharedir)/extension
MODDIR=$(pg_config --sharedir)/plexaridb
BINDIR=/usr/local/bin

# Every statement this script runs is a superuser's, in databases whose
# owners choose the search_path their sessions start with.  The path is
# pinned for each psql below, which a connection option does over a
# database's or a role's setting, so a name resolves in pg_catalog or in the
# schema the statement writes.
PSQL_PATH_PIN='-c search_path=pg_catalog'

# Runs one SQL statement against the local server as the postgres superuser
# (falling back to the current user). Prints tuples-only output; returns
# non-zero if no server is reachable. SQL passed here must not contain
# double quotes — the su fallback re-quotes it.
psql_super() {
    local sql=$1
    if [ "$(id -u)" -eq 0 ] && id postgres &>/dev/null; then
        if command -v sudo &>/dev/null; then
            sudo -u postgres env PGOPTIONS="$PSQL_PATH_PIN" psql -X -tAc "$sql" 2>/dev/null
        else
            PGOPTIONS="$PSQL_PATH_PIN" su postgres -c "psql -X -tAc \"$sql\"" 2>/dev/null
        fi
    else
        PGOPTIONS="$PSQL_PATH_PIN" psql -X -tAc "$sql" 2>/dev/null
    fi
}

# Runs one SQL statement in the named database, as psql_super does, and
# lets the server's error through.  The database travels in PGDATABASE, so
# its name is never part of a command line a shell reads again.
psql_db() {
    local db=$1 sql=$2
    if [ "$(id -u)" -eq 0 ] && id postgres &>/dev/null; then
        if command -v sudo &>/dev/null; then
            sudo -u postgres env PGDATABASE="$db" PGOPTIONS="$PSQL_PATH_PIN" psql -X -tAc "$sql"
        else
            PGDATABASE="$db" PGOPTIONS="$PSQL_PATH_PIN" su postgres -c "psql -X -tAc \"$sql\""
        fi
    else
        PGDATABASE="$db" PGOPTIONS="$PSQL_PATH_PIN" psql -X -tAc "$sql"
    fi
}

# Prints the SHA-256 of a file, by whichever tool the system has.
sha256_of() {
    if command -v sha256sum &>/dev/null; then
        sha256sum "$1" | cut -d' ' -f1
    elif command -v shasum &>/dev/null; then
        shasum -a 256 "$1" | cut -d' ' -f1
    else
        return 1
    fi
}

# download URL FILE: fetches URL into FILE, following redirects.
download() {
    if command -v curl &>/dev/null; then
        curl -fsSL "$1" -o "$2"
    elif command -v wget &>/dev/null; then
        wget -q "$1" -O "$2"
    else
        echo "Error: curl or wget required"
        return 1
    fi
}

# verify_package FILE CHECKSUMS NAME: succeeds only when the checksum file
# has a line for NAME and the file's SHA-256 equals it.  A tarball that
# fails is never unpacked.
verify_package() {
    local file=$1 sums=$2 name=$3 expected actual
    expected=$(awk -v n="$name" '$2 == n || $2 == "*" n { print $1; exit }' "$sums")
    if [ -z "$expected" ]; then
        echo "Error: $(basename "$sums") has no checksum for $name; not installing it."
        return 1
    fi
    if ! actual=$(sha256_of "$file"); then
        echo "Error: sha256sum or shasum is required to verify the download."
        return 1
    fi
    if [ "$actual" != "$expected" ]; then
        echo "Error: checksum mismatch for $name; not installing it."
        echo "    expected $expected"
        echo "    got      $actual"
        return 1
    fi
    echo "==> Verified $name (SHA-256 $actual)"
}

# --- Update the extension in every database ---
#
# New files and a restart give the server the new library; each database's
# catalog records the version it was created at until ALTER EXTENSION runs there.
if [ "$UPDATE_ONLY" -eq 1 ]; then
    if ! AVAILABLE=$(psql_super "SELECT default_version FROM pg_catalog.pg_available_extensions WHERE name = 'plexaridb'") \
            || [ -z "$AVAILABLE" ]; then
        echo "Error: no running PostgreSQL server with PlexariDB's files installed was found."
        exit 1
    fi
    echo "==> Installed files are PlexariDB $AVAILABLE"
    DATABASES=$(psql_super "SELECT datname FROM pg_catalog.pg_database WHERE datallowconn ORDER BY datname")
    FAILED=0
    FOUND=0
    while IFS= read -r db; do
        [ -n "$db" ] || continue
        CATALOG=$(psql_db "$db" "SELECT extversion FROM pg_catalog.pg_extension WHERE extname = 'plexaridb'" 2>/dev/null || true)
        [ -n "$CATALOG" ] || continue
        FOUND=$((FOUND + 1))
        LOADED=$(psql_db "$db" "SELECT binary_version FROM plexaridb.pdb_check_version()" 2>/dev/null || true)
        if [ "$LOADED" != "$AVAILABLE" ]; then
            echo "Error: the server is running PlexariDB ${LOADED:-of an unknown version}, and the installed files are $AVAILABLE."
            echo "    Restart PostgreSQL, then run this again.  Nothing was changed."
            exit 1
        fi
        if [ "$CATALOG" = "$AVAILABLE" ]; then
            echo "    $db: already at $AVAILABLE"
        elif psql_db "$db" "ALTER EXTENSION plexaridb UPDATE" >/dev/null; then
            echo "    $db: updated $CATALOG -> $AVAILABLE"
        else
            echo "    $db: ALTER EXTENSION plexaridb UPDATE failed; the database is still at $CATALOG"
            FAILED=$((FAILED + 1))
            continue
        fi
        if [ "$(psql_db "$db" "SELECT match FROM plexaridb.pdb_check_version()" 2>/dev/null || true)" != "t" ]; then
            echo "    $db: pdb_check_version() reports a mismatch after the update"
            FAILED=$((FAILED + 1))
        fi
    done <<< "$DATABASES"
    if [ "$FOUND" -eq 0 ]; then
        echo "    No database has the plexaridb extension; nothing to update."
    fi
    if [ "$FAILED" -gt 0 ]; then
        echo "Error: $FAILED database(s) were not updated."
        exit 1
    fi
    echo "==> Every database with PlexariDB is at $AVAILABLE."
    exit 0
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
    if [ -n "$LOCAL_PACKAGE" ] && [ -n "$LOCAL_CHECKSUMS" ]; then
        verify_package "$LOCAL_PACKAGE" "$LOCAL_CHECKSUMS" "$(basename "$LOCAL_PACKAGE")"
    fi
    echo ""
    echo "Files would be installed to:"
    echo "    $LIBDIR/plexaridb.so"
    echo "    $EXTDIR/plexaridb.control, plexaridb--*.sql"
    echo "    $BINDIR/plexaridb-bolt"
    echo "    $MODDIR/sql/modules/optional/, $MODDIR/scripts/load_runtime_modules.sh"
    if [ -f "$LIBDIR/plexaridb.so" ]; then
        echo ""
        echo "PlexariDB is already installed."
    fi
    PRELOAD=$(psql_super "SHOW shared_preload_libraries" || true)
    if [[ ",${PRELOAD}," == *plexaridb* ]]; then
        echo "shared_preload_libraries already includes plexaridb."
    else
        echo "shared_preload_libraries does NOT include plexaridb yet."
    fi
    exit 0
fi

# --- Obtain package ---
TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

if [ -n "$LOCAL_PACKAGE" ]; then
    echo "==> Using local package $LOCAL_PACKAGE"
    if [ -n "$LOCAL_CHECKSUMS" ]; then
        verify_package "$LOCAL_PACKAGE" "$LOCAL_CHECKSUMS" "$(basename "$LOCAL_PACKAGE")"
    else
        echo "    Not verified: pass --checksums FILE to check it against the release's checksum file."
    fi
    cp "$LOCAL_PACKAGE" "$TMPDIR/plexaridb.tar.gz"
else
    # The release build writes one checksum file per platform.
    SUMS="SHA256SUMS-${OS}-${ARCH}"
    if [ "$PDB_VERSION" = "latest" ]; then
        SUMS_URL="${RELEASES_URL}/latest/download/${SUMS}"
    else
        PDB_VERSION=${PDB_VERSION#v}
        SUMS_URL="${RELEASES_URL}/download/v${PDB_VERSION}/${SUMS}"
    fi
    if ! download "$SUMS_URL" "$TMPDIR/$SUMS"; then
        echo "Error: could not download $SUMS_URL"
        echo "    Check that the release exists and has a build for $OS/$ARCH."
        exit 1
    fi
    # GitHub serves the latest release's files without saying which version
    # they are, and a tarball's name holds its version.  The checksum file
    # lists the tarballs by name, so the version is read from there.
    if [ "$PDB_VERSION" = "latest" ]; then
        PDB_VERSION=$(sed -n "s/^[0-9a-f]\{64\} [ *]plexaridb-\([0-9][0-9A-Za-z.-]*\)-pg${PG_VERSION}-${OS}-${ARCH}\.tar\.gz\$/\1/p" "$TMPDIR/$SUMS" | sed -n '1p')
        if [ -z "$PDB_VERSION" ]; then
            echo "Error: the latest release has no build for PostgreSQL $PG_VERSION on $OS/$ARCH."
            exit 1
        fi
        echo "==> Latest release is PlexariDB $PDB_VERSION"
    fi
    PACKAGE="plexaridb-${PDB_VERSION}-pg${PG_VERSION}-${OS}-${ARCH}.tar.gz"
    DOWNLOAD_URL="${RELEASES_URL}/download/v${PDB_VERSION}/${PACKAGE}"
    echo "==> Downloading $PACKAGE ..."
    if ! download "$DOWNLOAD_URL" "$TMPDIR/plexaridb.tar.gz"; then
        echo "Error: could not download $DOWNLOAD_URL"
        exit 1
    fi
    verify_package "$TMPDIR/plexaridb.tar.gz" "$TMPDIR/$SUMS" "$PACKAGE"
fi

# --- Extract ---
PKG="$TMPDIR/pkg"
mkdir -p "$PKG"
tar xzf "$TMPDIR/plexaridb.tar.gz" -C "$PKG"

# --- Install ---
echo "==> Installing core extension..."
install -m 755 "$PKG/plexaridb.so"       "$LIBDIR/"
install -m 644 "$PKG/plexaridb.control"  "$EXTDIR/"
# The install script of this version and, in a later release, the upgrade
# scripts ALTER EXTENSION plexaridb UPDATE follows from an older one.
for f in "$PKG"/plexaridb--*.sql; do
    install -m 644 "$f" "$EXTDIR/"
done

# WAL-apply, Mode 3 of mapped graph freshness, asks Postgres for an output plugin named
# `pdb_logical`, and Postgres resolves that name to a library FILE of the
# same name. The symbol lives inside plexaridb.so, so without this alias the
# WAL-apply bgworker crash-loops with "could not access file pdb_logical".
# Created here rather than shipped in the tarball because `install` above
# dereferences symlinks — a symlink in staging would arrive as a full copy
# of the library.
ln -sf plexaridb.so "$LIBDIR/pdb_logical.so"

if [ -f "$PKG/plexaridb-bolt" ]; then
    echo "==> Installing Bolt sidecar to $BINDIR/plexaridb-bolt..."
    install -m 755 "$PKG/plexaridb-bolt" "$BINDIR/"
fi

# Laid out as <MODDIR>/{scripts,sql/modules} to mirror the repo, so the
# loader's default ../sql/modules path resolution works unchanged.
if [ -d "$PKG/modules" ]; then
    echo "==> Installing optional SQL modules to $MODDIR..."
    mkdir -p "$MODDIR/scripts" "$MODDIR/sql"
    rm -rf "$MODDIR/sql/modules"
    cp -r "$PKG/modules" "$MODDIR/sql/modules"
    install -m 755 "$PKG/load_runtime_modules.sh" "$MODDIR/scripts/"
fi

echo "==> Installed:"
ls -lh "$LIBDIR/plexaridb.so"
ls -lh "$EXTDIR/plexaridb.control"

# --- shared_preload_libraries ---
#
# The full engine needs plexaridb loaded at postmaster startup: the shared
# CSR delta pool and projection registry, the WAL-apply and CSR-janitor
# background workers, and their PGC_POSTMASTER GUCs can only be registered
# then. Without preload, CREATE EXTENSION still works but those subsystems
# are silently absent.
NEEDS_RESTART=0
PRELOAD_MSG=""
if PRELOAD=$(psql_super "SHOW shared_preload_libraries"); then
    if [[ ",${PRELOAD}," == *plexaridb* ]]; then
        # Already preloaded — but the server is still running the OLD .so;
        # the file we just replaced is only picked up at startup.
        NEEDS_RESTART=1
        PRELOAD_MSG="shared_preload_libraries already includes plexaridb."
    elif [ "$CONFIGURE_PRELOAD" -eq 1 ]; then
        if [[ "$PRELOAD" == *"'"* || "$PRELOAD" == *'"'* ]]; then
            PRELOAD_MSG="Could not safely edit shared_preload_libraries='$PRELOAD' (quoting); add plexaridb manually."
        else
            if [ -z "$PRELOAD" ]; then
                NEWVAL="plexaridb"
            else
                NEWVAL="$PRELOAD, plexaridb"
            fi
            if psql_super "ALTER SYSTEM SET shared_preload_libraries = '$NEWVAL'" >/dev/null; then
                NEEDS_RESTART=1
                PRELOAD_MSG="Set shared_preload_libraries = '$NEWVAL' (via ALTER SYSTEM)."
            else
                PRELOAD_MSG="ALTER SYSTEM failed (needs superuser); add plexaridb to shared_preload_libraries manually."
            fi
        fi
    else
        PRELOAD_MSG="shared_preload_libraries does not include plexaridb.
    Enable the full engine (shared graph cache, background workers) with:

        ALTER SYSTEM SET shared_preload_libraries = '${PRELOAD:+$PRELOAD, }plexaridb';

    or re-run this installer with --configure-preload.
    Without it, CREATE EXTENSION works in a degraded mode (no shared CSR
    cache, no WAL-apply/janitor workers)."
        NEEDS_RESTART=1
    fi
else
    PRELOAD_MSG="No running PostgreSQL server detected — before starting one, add to postgresql.conf:

        shared_preload_libraries = 'plexaridb'"
fi

echo ""
echo "==> PlexariDB files installed successfully!"
echo ""
echo "    $PRELOAD_MSG"
if [ "$NEEDS_RESTART" -eq 1 ]; then
    echo ""
    echo "    *** RESTART REQUIRED ***"
    echo "    PostgreSQL must be restarted to load the new plexaridb.so:"
    echo "        sudo systemctl restart postgresql    # or your platform's equivalent"
    echo "    This installer never restarts the server for you."
fi
echo ""
echo "    Then, in each database that should use PlexariDB:"
echo ""
echo "        psql -c 'CREATE EXTENSION plexaridb;'"
echo ""
echo "    Updating from an older release?  After the restart, run this"
echo "    installer again with --update: it runs ALTER EXTENSION plexaridb"
echo "    UPDATE in every database that has the extension."
echo ""
echo "    Optional modules (change capture) are loaded on request:"
echo ""
echo "        PDB_OPTIONAL_MODULES=cdc $MODDIR/scripts/load_runtime_modules.sh local <database>"
echo ""
echo "    Bolt protocol (Neo4j drivers) via the sidecar:"
echo "        plexaridb-bolt --help"
echo ""
