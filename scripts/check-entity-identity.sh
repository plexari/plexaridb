#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-entity-identity.sh — the class-fix gate for system identity
# written or read through properties.
#
# System entity identity (the _id/_labels/_type/_start/_end fields of
# the runtime entity JSONB) may be named in code only through the
# PDB_KEY_SYS_* macros defined in src/include/plexaridb.h.  This check
# fails when one of the quoted key literals appears anywhere else in the
# C sources under src/.  A string spelled by hand can read or write
# system identity as though it were a user property, where a user
# property of the same name (such as `_id`) would shadow it.
#
# Comment text may spell the keys out for readability; lines that start
# as a comment are not scanned.
#
# The allowlist names exact files, and the check fails when a listed
# file no longer exists.  Its only entry is the file that defines the
# macros; a new entry needs a reviewed design decision.

set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.."

fail=0
note() { echo "check-entity-identity: $*" >&2; }

ALLOW=(
    "src/include/plexaridb.h"    # PDB_KEY_SYS_* definition site
)

for e in "${ALLOW[@]}"; do
    if [ ! -e "$e" ]; then
        note "allowlist entry no longer exists: $e (update the allowlist)"
        fail=1
    fi
done

hits=$(grep -rnE '"_(id|labels|type|start|end)"|'"'"'_(id|labels|type|start|end)'"'" \
        src/engine src/services src/query src/runtime \
        --include='*.c' --include='*.h' 2>/dev/null)

viol=$(printf '%s\n' "$hits" | while IFS= read -r line; do
    [ -z "$line" ] && continue
    f="${line%%:*}"
    keep=1
    for a in "${ALLOW[@]}"; do
        case "$f" in "$a") keep=0 ;; esac
    done
    body="${line#*:}"; body="${body#*:}"
    trimmed="${body#"${body%%[![:space:]]*}"}"
    case "$trimmed" in
        "*"*|"--"*|"#"*|"/*"*|"//"*) keep=0 ;;
    esac
    [ "$keep" = 1 ] && echo "$line"
done)

if [ -n "$viol" ]; then
    note "system entity key named outside the PDB_KEY_SYS_* macros:"
    echo "$viol" >&2
    fail=1
fi

[ "$fail" = 0 ] && echo "check-entity-identity: OK"
exit $fail
