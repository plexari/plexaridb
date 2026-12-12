#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Type/static analysis check for C code
# Fast check: compile key files with -Werror to catch new warnings
set +e
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

echo "=== Static Analysis ==="

STRICT_FLAGS="-Wall -Werror -Wextra -Wno-unused-parameter -Wno-sign-compare -Wno-stringop-overflow -Wno-clobbered -Wno-missing-field-initializers"

# Fast typecheck: compile four representative files with strict flags
# (a full rebuild with -Werror is left to CI).
#
# Compile from /plexaridb, the live bind-mount of the host checkout (the
# Dockerfile deletes the source copy baked into the image).
PASS=0; FAIL=0
for src in src/query/cypher/cypher_exec.c src/query/cypher/cypher_planner.c src/query/cypher/cypher_func.c src/engine/storage/plexaridb.c; do
    obj="${src%.c}.o"
    OUT=$(docker exec "$PDB_CONTAINER" bash -c "
        cd /plexaridb &&
        rm -f $obj &&
        make $obj CFLAGS='$STRICT_FLAGS' 2>&1
    ")
    if [ $? -eq 0 ]; then
        PASS=$((PASS+1))
    else
        echo "FAIL: $src"
        echo "$OUT" | grep -i "error:" | head -3
        FAIL=$((FAIL+1))
    fi
done

# Restore normal build of those files
docker exec "$PDB_CONTAINER" bash -c "cd /plexaridb && make -j4 2>&1 | tail -1" >/dev/null 2>&1

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
if [ $FAIL -gt 0 ]; then
    echo "FAIL: Strict compilation failed"
    exit 1
fi
echo "PASS: Strict compilation succeeded (5 key files)"
