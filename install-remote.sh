#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# PlexariDB Install Script (pre-built binaries, no build tools needed)
# usage() below describes the options; --help prints it.

set -euo pipefail

# Everything below is one group, which bash reads to its closing brace before
# it runs any of it.  Piped from curl, a script that arrives only in part then
# runs nothing, and the script does not exit while curl still has some of it
# to send, which curl would report as an error.
{

# The text is in the script and not read from its file: piped from curl, there
# is no file.
usage() {
    cat <<'USAGE'
PlexariDB Install Script (pre-built binaries, no build tools needed)

Usage:
  curl -fsSL https://plexari.com/plexaridb/install.sh | sudo bash
  curl -fsSL https://plexari.com/plexaridb/install.sh | sudo bash -s -- --pg-version 17

Options:
  --pg-version         PostgreSQL major version (auto-detected if omitted)
  --version            PlexariDB version to install (default: the latest
                       release)
  --package FILE       Install from a local tarball instead of downloading
  --checksums FILE     The release's checksum file for --package; the
                       tarball is installed only if its SHA-256 is in it
  --update             After installing a new release and restarting
                       PostgreSQL: run ALTER EXTENSION plexaridb UPDATE in
                       every database that has the extension, and check
                       each.  Installs no files and restarts nothing
  --configure-preload  Add plexaridb to shared_preload_libraries via
                       ALTER SYSTEM (requires a running server; a restart
                       is still needed afterwards — never done for you)
  --check              Verify install without changing anything; with
                       --package and --checksums, verify the tarball

A downloaded tarball is always verified against the release's checksum
file, which is downloaded from the same GitHub release.
USAGE
}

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
            usage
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
            sudo -u postgres env ${PGPORT:+PGPORT="$PGPORT"} PGOPTIONS="$PSQL_PATH_PIN" psql -X -tAc "$sql" 2>/dev/null
        else
            PGOPTIONS="$PSQL_PATH_PIN" su postgres -c "psql -X -tAc \"$sql\"" 2>/dev/null
        fi
    else
        PGOPTIONS="$PSQL_PATH_PIN" psql -X -tAc "$sql" 2>/dev/null
    fi
}

# Prints the release of the server a pg_config belongs to, such as 16.16.
# The server's own answer comes first: a system can have the pg_config of
# another release's client library beside it.
#   postgres (PostgreSQL) 16.16 (Debian ...)
#   PostgreSQL 16.16 (Debian ...)
server_release() {
    local server
    server="$("$1" --bindir)/postgres"
    if [ -x "$server" ]; then
        "$server" --version | awk '{ print $3 }'
    else
        "$1" --version | awk '{ print $2 }'
    fi
}

# Prints the pg_config of a major version: the first in PATH where that is
# the version's, or else the one in the directory the Debian and the RHEL
# packages of that version use.  Debian's in PATH answers for the newest
# version installed, and sudo replaces PATH, so PATH alone cannot choose.
# With neither, prints PATH's; the check before the install refuses it.
pg_config_of() {
    local c first
    first=$(command -v pg_config || true)
    if [ -n "$first" ] && [[ "$(server_release "$first")" =~ ^$1([^0-9]|$) ]]; then
        echo "$first"
        return
    fi
    for c in "/usr/lib/postgresql/$1/bin/pg_config" "/usr/pgsql-$1/bin/pg_config"; do
        if [ -x "$c" ]; then
            echo "$c"
            return
        fi
    done
    [ -n "$first" ] && echo "$first"
}

# The major version of the server that is running, or nothing.
RUNNING_PG=$(psql_super "SHOW server_version_num" </dev/null || true)
# What answers may not be PostgreSQL, and bash runs commands it finds in an
# arithmetic expression: only digits may reach one.
if [[ "$RUNNING_PG" =~ ^[0-9]{5,6}$ ]]; then
    RUNNING_PG=$((RUNNING_PG / 10000))
else
    RUNNING_PG=""
fi

if [ -z "$PG_VERSION" ]; then
    if [ -n "$RUNNING_PG" ]; then
        PG_VERSION=$RUNNING_PG
    elif command -v pg_config &>/dev/null; then
        PG_VERSION=$(server_release "$(command -v pg_config)" | sed 's/^\([0-9]*\).*/\1/')
    else
        echo "Error: PostgreSQL not found. Install PostgreSQL first, or pass --pg-version"
        exit 1
    fi
fi
if ! PG_CONFIG=$(pg_config_of "$PG_VERSION"); then
    echo "Error: no pg_config found for PostgreSQL $PG_VERSION. Install PostgreSQL first."
    exit 1
fi
# ALTER SYSTEM would name the library to a server that does not get it, and
# that server would not start again.
if [ "$CONFIGURE_PRELOAD" -eq 1 ] && [ -n "$RUNNING_PG" ] && [ "$RUNNING_PG" != "$PG_VERSION" ]; then
    echo "Error: --configure-preload would change the running server, which is PostgreSQL $RUNNING_PG, not $PG_VERSION."
    echo "    Name the PostgreSQL $PG_VERSION server's port, as in: ... | sudo env PGPORT=5433 bash -s -- ..."
    echo "    or leave the option out.  Nothing was changed."
    exit 1
fi

# --- Detect architecture ---
AVX2=""
ARCH=$(uname -m)
case "$ARCH" in
    x86_64)
        # Release binaries target x86-64-v3 (AVX2, Haswell 2013+ / Zen+).
        if ! grep -q avx2 /proc/cpuinfo 2>/dev/null; then
            AVX2=missing
            echo "Warning: this CPU has no AVX2, which PlexariDB needs on x86-64."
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
LIBDIR=$("$PG_CONFIG" --pkglibdir)
EXTDIR=$("$PG_CONFIG" --sharedir)/extension
MODDIR=$("$PG_CONFIG" --sharedir)/plexaridb
BINDIR=/usr/local/bin

# Runs one SQL statement in the named database, as psql_super does, and
# lets the server's error through.  The database travels in PGDATABASE, so
# its name is never part of a command line a shell reads again.
psql_db() {
    local db=$1 sql=$2
    if [ "$(id -u)" -eq 0 ] && id postgres &>/dev/null; then
        if command -v sudo &>/dev/null; then
            sudo -u postgres env ${PGPORT:+PGPORT="$PGPORT"} PGDATABASE="$db" PGOPTIONS="$PSQL_PATH_PIN" psql -X -tAc "$sql"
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

# --- Check that this server can load the library ---
#
# With plexaridb in shared_preload_libraries, a library that does not load
# keeps PostgreSQL from starting, so what would stop it is looked for here,
# before any file is replaced.

if [ "$AVX2" = missing ]; then
    echo "Error: PlexariDB does not run on this CPU.  Nothing was changed."
    exit 1
fi

# The files go where pg_config says, which must be the PostgreSQL the
# package is for.
HAVE_PG=$(server_release "$PG_CONFIG")
if [[ ! "$HAVE_PG" =~ ^${PG_VERSION}([^0-9]|$) ]]; then
    echo "Error: the package is for PostgreSQL $PG_VERSION, but $PG_CONFIG is PostgreSQL $HAVE_PG's."
    echo "    Install PostgreSQL $PG_VERSION, or pass --pg-version.  Nothing was changed."
    exit 1
fi

# A minor release can add functions to the server that its headers then make
# an extension call: 15.20, 16.16, 17.12 and 18.7 did, for a security fix.  A
# library compiled against one does not load in an older minor.
if [ -f "$PKG/built-for-postgresql" ]; then
    BUILT_PG=$(cat "$PKG/built-for-postgresql")
    if [[ "$HAVE_PG" =~ ^[0-9]+\.([0-9]+) ]]; then
        HAVE_MINOR=${BASH_REMATCH[1]}
        if [[ "$BUILT_PG" =~ ^[0-9]+\.([0-9]+)$ ]] && [ "$HAVE_MINOR" -lt "${BASH_REMATCH[1]}" ]; then
            echo "Error: this package needs PostgreSQL $BUILT_PG or a later $PG_VERSION release; this is $HAVE_PG."
            echo "    Update PostgreSQL, or build PlexariDB from source.  Nothing was changed."
            exit 1
        fi
    fi
fi

# What the library needs of the system.  ldd reads it by loading it, which a
# /tmp mounted noexec does not allow; then only the OpenMP runtime, libgomp,
# is looked for, the library a small system can lack.
NEEDS=$(ldd "$PKG/plexaridb.so" 2>&1 || true)
MISSING=""
GLIBC=$(getconf GNU_LIBC_VERSION 2>/dev/null || true)
if [[ "$NEEDS" == *ld-musl* || "$NEEDS" == *"version \`GLIBC_"*"not found"* ]] ||
   { [[ "$GLIBC" =~ ^glibc\ 2\.([0-9]+) ]] && [ "${BASH_REMATCH[1]}" -lt 34 ]; }; then
    echo "Error: the package needs the GNU C library, glibc, 2.34 or later, which this system does not have."
    echo "    Build PlexariDB from source instead.  Nothing was changed."
    exit 1
elif [[ "$NEEDS" == *"=>"* ]]; then
    MISSING=$(awk '$2 == "=>" && $3 == "not" { print $1 }' <<< "$NEEDS" | sort -u)
elif LIBRARIES=$(PATH="$PATH:/sbin:/usr/sbin" ldconfig -p 2>/dev/null); then
    [[ "$LIBRARIES" == *libgomp.so.1* ]] || MISSING="libgomp.so.1"
else
    echo "    Not checked: whether this system has the libraries the package needs (libgomp)."
fi
if [ -n "$MISSING" ]; then
    echo "Error: PlexariDB needs system libraries that are not installed: ${MISSING//$'\n'/ }"
    case "$MISSING" in *libgomp*)
        echo "    libgomp.so.1 is in the package libgomp1 (Debian, Ubuntu) or libgomp (RHEL, Fedora)." ;;
    esac
    echo "    Install them and run this again.  Nothing was changed."
    exit 1
fi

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

# Prints a preload list with plexaridb added, as ALTER SYSTEM takes it: each
# library in quotes of its own.  One quoted string is one library's name to
# PostgreSQL, commas and all, and a server told to load it does not start.
#   pg_stat_statements, auto_explain
#   -> 'pg_stat_statements', 'auto_explain', 'plexaridb'
preload_list() {
    sed "s/ *, */', '/g; s/^/'/; s/\$/', 'plexaridb'/; s/^'', //" <<< "$1"
}

if [ "$RUNNING_PG" = "$PG_VERSION" ] && PRELOAD=$(psql_super "SHOW shared_preload_libraries"); then
    if [[ ",${PRELOAD}," == *plexaridb* ]]; then
        # Already preloaded — but the server is still running the OLD .so;
        # the file we just replaced is only picked up at startup.
        NEEDS_RESTART=1
        PRELOAD_MSG="shared_preload_libraries already includes plexaridb."
    elif [ "$CONFIGURE_PRELOAD" -eq 1 ]; then
        # The value goes back to the server through a shell where there is no
        # sudo, so one with a character a shell or SQL reads is left alone.
        if [[ ! "$PRELOAD" =~ ^[A-Za-z0-9_./,\ -]*$ ]]; then
            PRELOAD_MSG="Could not safely edit shared_preload_libraries='$PRELOAD'; add plexaridb manually."
        else
            NEWVAL=$(preload_list "$PRELOAD")
            if psql_super "ALTER SYSTEM SET shared_preload_libraries = $NEWVAL" >/dev/null; then
                NEEDS_RESTART=1
                PRELOAD_MSG="Set shared_preload_libraries = $NEWVAL (via ALTER SYSTEM)."
            else
                PRELOAD_MSG="ALTER SYSTEM failed (needs superuser); add plexaridb to shared_preload_libraries manually."
            fi
        fi
    else
        PRELOAD_MSG="shared_preload_libraries does not include plexaridb.
    Enable the full engine (shared graph cache, background workers) with:

        ALTER SYSTEM SET shared_preload_libraries = $(preload_list "$PRELOAD");

    or re-run this installer with --configure-preload.
    Without it, CREATE EXTENSION works in a degraded mode (no shared CSR
    cache, no WAL-apply/janitor workers)."
        NEEDS_RESTART=1
    fi
else
    PRELOAD_MSG="No running PostgreSQL $PG_VERSION server detected — before starting one, add to postgresql.conf:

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

exit 0
}
