#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# glibc-floor.sh -- refuse a binary that needs too new a C library.
#
# A program built against one version of the GNU C library runs on that
# version and later ones, and not on an earlier one when it uses a symbol
# the earlier one lacks.  Each symbol a binary takes from the library is
# stamped with the version that introduced it (GLIBC_2.34), so the newest
# stamp is the oldest library the binary runs on.
#
# Usage: glibc-floor.sh <floor> <binary>...
#        glibc-floor.sh --symbols <floor> <name>     (the symbol table, as
#                                                     objdump -T prints it,
#                                                     on standard input)
#
# Exits 0 when no binary needs a library newer than <floor>.  Exits 1, and
# says which binary and what it needs, when one does, or when a binary
# names no versioned symbol at all: a binary that cannot be read is not
# known to be within the floor.
set -euo pipefail

verdict() {    # <floor> <name>, the symbol table on standard input
    local floor="$1" name="$2" need
    need=$(grep -o 'GLIBC_[0-9][0-9.]*' | sed 's/^GLIBC_//; s/\.$//' | sort -V | tail -1 || true)
    if [ -z "$need" ]; then
        echo "glibc-floor: $name names no versioned C library symbol, so what it needs is not known" >&2
        return 1
    fi
    # Version order, not text order: 2.4 is older than 2.34.
    if [ "$(printf '%s\n%s\n' "$need" "$floor" | sort -V | tail -1)" != "$floor" ]; then
        echo "glibc-floor: $name needs C library $need, newer than $floor; build on an older system" >&2
        return 1
    fi
    echo "glibc-floor: $name needs C library $need (the floor is $floor)"
}

if [ "${1:-}" = --symbols ]; then
    verdict "$2" "$3"
    exit
fi
floor="$1"; shift
for bin in "$@"; do
    objdump -T "$bin" | verdict "$floor" "$bin"
done
