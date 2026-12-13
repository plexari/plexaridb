#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# ============================================================================
# ASan + UBSan sanitizer build and test
#
# Builds the extension with -fsanitize=address,undefined and runs a Cypher
# smoke test under the sanitizers, and a pg_regress schedule when one is
# named. Catches:
#   - heap-use-after-free, heap-buffer-overflow (ASan)
#   - signed integer overflow, null-deref, alignment errors, OOB shifts (UBSan)
#
# Reports any sanitizer errors found in /tmp/asan.* / /tmp/ubsan.* inside the
# container. Exit nonzero if any sanitizer output was produced.
#
# Usage:
#   ./scripts/ci/sanitizer.sh                       # basic Cypher smoke
#   ./scripts/ci/sanitizer.sh --rebuild             # force image rebuild + smoke
#   ./scripts/ci/sanitizer.sh main                  # smoke + main pg_regress schedule
#   ./scripts/ci/sanitizer.sh algorithms            # smoke + algorithms schedule
#   ./scripts/ci/sanitizer.sh --rebuild algorithms  # rebuild + algorithms
#
# Available schedules: main, hardening, extended, cypher_extra, algorithms,
# features.
# ============================================================================
set +e
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

echo "=== Sanitizer Tests ==="

# ASan + LD_PRELOAD into PG hangs on aarch64 (shadow-memory layout conflict
# with PG's early mmap pattern; `postgres -V` itself blocks).  UBSan has a
# much lighter runtime and works fine, so on aarch64 we fall back to
# UBSan-only.  x86_64 builds with both.
ARCH=$(uname -m)
if [[ "$ARCH" == "aarch64" || "$ARCH" == "arm64" ]]; then
    SANITIZER="undefined"
    IMAGE=plexaridb-ubsan
    echo "ARCH=$ARCH: building UBSan-only (ASan + LD_PRELOAD hangs on aarch64)"
else
    SANITIZER="address,undefined"
    IMAGE=plexaridb-sanitizer
    echo "ARCH=$ARCH: building ASan + UBSan"
fi

# Parse args: --rebuild forces image rebuild; any other positional arg names
# a pg_regress schedule to run (main/hardening/extended/cypher_extra/algorithms/
# features/destructive).  Default: basic Cypher smoke only.
REBUILD=0
SCHEDULE=""
for arg in "$@"; do
    case "$arg" in
        --rebuild) REBUILD=1 ;;
        main|hardening|extended|cypher_extra|algorithms|features|destructive)
            SCHEDULE="$arg" ;;
        "") ;;
        *) echo "WARN: unknown arg '$arg' (use --rebuild or a schedule name)" ;;
    esac
done

# Build image if missing or --rebuild
if [[ $REBUILD -eq 1 ]] || ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    echo "--- Building sanitizer image (one-time, ~5 min) ---"
    docker build --build-arg SANITIZER="$SANITIZER" \
        -f docker/Dockerfile.sanitizer -t "$IMAGE" . 2>&1 | tail -20
    BUILD_RC=${PIPESTATUS[0]}
    if [[ $BUILD_RC -ne 0 ]]; then
        echo "FAIL: sanitizer image build failed (rc=$BUILD_RC)"
        exit 1
    fi
fi

# Run the regression suite under sanitizers.  The container starts PG,
# loads the extension (sanitizer-instrumented), runs a focused test set,
# then dumps any /tmp/asan.* + /tmp/ubsan.* output.
TMPLOG=$(mktemp)
trap "rm -f $TMPLOG" EXIT

if [[ -n "$SCHEDULE" ]]; then
    echo "--- Running smoke + pg_regress schedule='$SCHEDULE' under sanitizers ---"
else
    echo "--- Running Cypher smoke under sanitizers ---"
fi
# The stack is 64 MB: the server's stack depth limit under the sanitizers
# is larger than the default (tools/sanitizer_smoke.sh says why), and the
# server refuses a limit the process stack cannot hold.  The shared memory
# is the dev container's order of size, for the parallel workers' segments.
docker run --rm \
    --ulimit stack=67108864 \
    --shm-size 1gb \
    -e ASAN_OPTIONS='detect_leaks=0:halt_on_error=0:log_path=/tmp/asan:abort_on_error=0' \
    -e UBSAN_OPTIONS='print_stacktrace=1:halt_on_error=0:log_path=/tmp/ubsan' \
    -e REGRESS_MODE="$SCHEDULE" \
    "$IMAGE" 2>&1 | tee "$TMPLOG"
RUN_RC=${PIPESTATUS[0]}

# Look for sanitizer output. The Dockerfile dumps /tmp/asan.* and /tmp/ubsan.*
# to stdout at the end of the run, so we can grep our captured log.
SAN_ERRORS=0
if grep -q "AddressSanitizer\|runtime error\|ERROR: " "$TMPLOG" 2>/dev/null; then
    SAN_ERRORS=1
fi

if [[ $SAN_ERRORS -ne 0 ]]; then
    echo ""
    echo "FAIL: sanitizer detected error(s) — see output above"
    exit 1
fi

if [[ $RUN_RC -ne 0 ]]; then
    echo "FAIL: sanitizer container exited with rc=$RUN_RC (no ASan/UBSan output, but the run failed)"
    exit 1
fi

echo ""
echo "PASS: no sanitizer errors detected"
