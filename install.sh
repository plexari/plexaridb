#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# PlexariDB Install Script
# Usage: ./install.sh [--dev] [--pg-version 16]
#
# Installs PlexariDB on the current system.
#   --dev          Keep build dependencies after install (for development)
#   --pg-version   PostgreSQL major version (auto-detected if omitted)
#   --no-deps      Skip dependency installation (assume already present)
#   --create-ext   Run CREATE EXTENSION after install

set -euo pipefail

DEV_MODE=0
CREATE_EXT=0
SKIP_DEPS=0
PG_VERSION=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dev)        DEV_MODE=1; shift ;;
        --pg-version) PG_VERSION="$2"; shift 2 ;;
        --no-deps)    SKIP_DEPS=1; shift ;;
        --create-ext) CREATE_EXT=1; shift ;;
        -h|--help)
            sed -n '2,7p' "$0" | sed 's/^# \?//'
            exit 0
            ;;
        *) echo "Unknown option: $1"; exit 1 ;;
    esac
done

# --- Detect PostgreSQL version ---
if [ -z "$PG_VERSION" ]; then
    if command -v pg_config &>/dev/null; then
        PG_VERSION=$(pg_config --version | grep -oP '\d+' | sed -n '1p')
    else
        echo "Error: pg_config not found. Install PostgreSQL or pass --pg-version"
        exit 1
    fi
fi
echo "==> PostgreSQL version: $PG_VERSION"

# --- Detect package manager ---
install_deps() {
    if command -v apt-get &>/dev/null; then
        apt-get update -qq
        apt-get install -y -qq build-essential postgresql-server-dev-"$PG_VERSION" libpq-dev
    elif command -v dnf &>/dev/null; then
        dnf install -y gcc make postgresql"$PG_VERSION"-devel libpq-devel
    elif command -v yum &>/dev/null; then
        yum install -y gcc make postgresql"$PG_VERSION"-devel libpq-devel
    elif command -v apk &>/dev/null; then
        apk add --no-cache build-base postgresql"$PG_VERSION"-dev libpq-dev
    else
        echo "Error: No supported package manager found (apt, dnf, yum, apk)"
        echo "Install build dependencies manually, then re-run with --no-deps"
        exit 1
    fi
}

# --- Install build dependencies ---
if [ "$SKIP_DEPS" -eq 0 ]; then
    echo "==> Installing build dependencies..."
    install_deps
else
    echo "==> Skipping dependency installation"
fi

# --- Build ---
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
echo "==> Building PlexariDB from $SCRIPT_DIR ..."
cd "$SCRIPT_DIR"
make clean >/dev/null 2>&1 || true
make -j"$(nproc)"

# --- Install ---
echo "==> Installing extension files..."
make install

# --- Verify files are in place ---
LIBDIR=$(pg_config --pkglibdir)
SHAREDIR=$(pg_config --sharedir)/extension
echo "==> Installed files:"
ls -lh "$LIBDIR"/plexaridb.so
# The logical-decoding output plugin alias that WAL-apply, Mode 3 of
# mapped graph freshness, needs (created by `make install`).
# Without it the WAL-apply bgworker cannot create its replication slot.
ls -lh "$LIBDIR"/pdb_logical.so
ls -lh "$SHAREDIR"/plexaridb.control
ls -lh "$SHAREDIR"/plexaridb--*.sql

# --- Clean up build deps in production mode ---
if [ "$DEV_MODE" -eq 0 ] && [ "$SKIP_DEPS" -eq 0 ]; then
    echo "==> Removing build dependencies (production mode)..."
    if command -v apt-get &>/dev/null; then
        apt-get purge -y -qq build-essential postgresql-server-dev-"$PG_VERSION"
        apt-get autoremove -y -qq
    elif command -v dnf &>/dev/null; then
        dnf remove -y gcc make postgresql"$PG_VERSION"-devel
    elif command -v apk &>/dev/null; then
        apk del build-base postgresql"$PG_VERSION"-dev
    fi
    echo "    (use --dev to keep build tools)"
fi

# --- Create extension ---
if [ "$CREATE_EXT" -eq 1 ]; then
    echo "==> Creating extension..."
    psql -U postgres -c "CREATE EXTENSION IF NOT EXISTS plexaridb;"
    echo "==> Extension ready!"
fi

echo "==> Done. Run 'CREATE EXTENSION plexaridb;' in your database to enable."
