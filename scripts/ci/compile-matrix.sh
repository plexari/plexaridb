#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# compile-matrix.sh -- every C file compiles against each supported
# PostgreSQL version's headers.
#
# THE CLASS
#
# The README claims PostgreSQL 15-18, the dev container is 16, and only
# build-matrix.sh (a cold build plus the main schedule per version, too
# slow for every change) and the cross-version CI job compile anything
# else.  Version-specific compile errors are easy to land unseen: a header
# PG 16 includes transitively, a struct member that exists from 15 or was
# renamed in 18, an argument added in 15, an error code removed in 17.  A
# tree that does not compile on a claimed version is a broken claim.
#
# THE RULE
#
# Compile the working tree -- the extension, and the enterprise extension
# where enterprise/ is -- against each version's headers,
# with make -k so every error shows, and fail on any.  Then resolve every
# symbol each library leaves undefined against that version's server
# binary and the libraries it links (the enterprise library against
# plexaridb.so too): a shared library links with
# unresolved symbols, and one that only one version leaves undefined (a
# stub missing from a version-guarded block) stops that version's server
# from starting with the library preloaded.  No install, no server, so the
# gate can run it on every change.  The headers
# come from the build-dependency layer of docker/Dockerfile.pgN (the
# image's first RUN), built once and cached as plexaridb-devhdr:pgN; the
# versions are build-matrix.sh's (check-version-matrix.sh holds that list
# to the CI matrix).  build-matrix.sh stays the instrument that runs each
# version's tests.
#
# Usage:
#   bash scripts/ci/compile-matrix.sh          # every supported version
#   bash scripts/ci/compile-matrix.sh 15 18    # a subset
# COMPILE_MATRIX_JOBS sets make's -j per version (default 6); the versions
# compile in parallel.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

if [ $# -gt 0 ]; then
    versions="$*"
else
    versions=$(grep -oE '^\s*VERSIONS="[0-9 ]+"' scripts/ci/build-matrix.sh | grep -oE '[0-9]+' | tr '\n' ' ')
fi
if [ -z "${versions// /}" ]; then
    echo "compile-matrix: could not read VERSIONS from scripts/ci/build-matrix.sh"
    exit 1
fi
jobs="${COMPILE_MATRIX_JOBS:-6}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The tree as it stands: tracked and untracked files git does not ignore,
# that exist (no build output, no stale object directories).
git ls-files -z --cached --others --exclude-standard \
    | python3 -c '
import os, sys
names = [n for n in sys.stdin.buffer.read().split(b"\0") if n and os.path.isfile(n)]
sys.stdout.buffer.write(b"\0".join(names))' > "$work/files"
tar --null -T "$work/files" -cf "$work/tree.tar"

# The build-dependency layer of docker/Dockerfile.pgN: FROM and the first
# RUN (continuation lines included).  Built through the layer cache, so it
# is a no-op once built and follows the Dockerfile when it changes.
header_image() {
    local v=$1 df="docker/Dockerfile.pg$1"
    if [ ! -f "$df" ]; then
        echo "compile-matrix: $df not found" >&2
        return 1
    fi
    awk '/^FROM/ && !from { print; from = 1; next }
         /^RUN/ && !done { run = 1 }
         run { print; if ($0 !~ /\\$/) { run = 0; done = 1 } }' "$df" \
        | docker build -q -t "plexaridb-devhdr:pg$v" - > "$work/image-$v.log" 2>&1
}

# What runs in each version's container: the builds with make -k,
# their error lines, then every undefined symbol resolved.
cat > "$work/inside.sh" <<'INSIDE'
jobs=$1
mkdir /b && cd /b && tar xf - || exit 1
rc=0
make -k -j"$jobs" all > /tmp/make.log 2>&1 || rc=1
for d in enterprise; do
    if [ -d "$d" ]; then make -k -C "$d" -j"$jobs" >> /tmp/make.log 2>&1 || rc=1; fi
done
grep -E ': (fatal )?error:|undefined reference|No rule to make target' /tmp/make.log | sort -u
pg="$(pg_config --bindir)/postgres"
defs() { nm -D --defined-only "$1" 2>/dev/null | awk '{print $NF}' | sed 's/@.*//'; }
for so in plexaridb.so enterprise/plexaridb_enterprise.so; do
    [ -f "$so" ] || continue
    { defs "$pg"
      # the libraries it links, and the dynamic loader, which ldd prints
      # without an arrow; aarch64's glibc defines __stack_chk_guard there
      for lib in $(ldd "$so" | awk '/=> \// {print $3} $1 ~ /^\// {print $1}'); do defs "$lib"; done
      [ "$so" = plexaridb.so ] || defs plexaridb.so; } | sort -u > /tmp/def
    nm -D --undefined-only "$so" | awk '$1 == "U" {print $2}' | sed 's/@.*//' | sort -u > /tmp/undef
    comm -23 /tmp/undef /tmp/def > /tmp/missing
    if [ -s /tmp/missing ]; then
        rc=1
        sed "s#^#$so: unresolved symbol #" /tmp/missing
    fi
done
exit $rc
INSIDE

compile_version() {
    local v=$1
    if ! header_image "$v"; then
        echo "image" > "$work/result-$v"
        return
    fi
    if docker run -i --rm -v "$work/inside.sh:/inside.sh:ro" "plexaridb-devhdr:pg$v" \
            bash /inside.sh "$jobs" < "$work/tree.tar" > "$work/errors-$v" 2>&1; then
        echo "pass" > "$work/result-$v"
    else
        echo "fail" > "$work/result-$v"
    fi
}

start=$(date +%s)
for v in $versions; do
    compile_version "$v" &
done
wait

fail=0
for v in $versions; do
    r=$(cat "$work/result-$v" 2>/dev/null || echo "none")
    case "$r" in
        pass)
            echo "  PG $v: compiles, every symbol resolves" ;;
        image)
            fail=1
            echo "  PG $v: FAIL -- the header image did not build"
            sed 's/^/      /' "$work/image-$v.log" | tail -10 ;;
        *)
            fail=1
            echo "  PG $v: FAIL"
            if [ -s "$work/errors-$v" ]; then
                sed 's/^/      /' "$work/errors-$v" | head -40
            else
                echo "      (make failed with no error line; rerun: bash scripts/ci/compile-matrix.sh $v)"
            fi ;;
    esac
done
echo "compile-matrix: versions $versions in $(( $(date +%s) - start ))s"
if [ $fail -ne 0 ]; then
    echo "compile-matrix: a supported PostgreSQL version does not compile the tree, or a"
    echo "  library leaves a symbol it cannot load.  Guard the site by version"
    echo "  (PG_VERSION_NUM, or a PDB_ shim in plexaridb.h), and give a version-guarded"
    echo "  module a stub for every function it defines on the other versions."
    exit 1
fi
echo "PASS compile-matrix"
