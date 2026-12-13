#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# runtime-image-check.sh -- a production image works on a fresh volume.
#
#   scripts/ci/runtime-image-check.sh [runtime|alpine-runtime ...]
#
# Builds each target of docker/Dockerfile (both by default), starts it on a
# fresh volume with PDB_OPTIONAL_MODULES=cdc, and checks what a user gets
# from `docker run`: the extension preloaded, a node written and read back
# through Cypher, the default modules installed with the extension
# (pdb_hybrid_search answers), the audit log created, and the optional
# module the variable named loaded (pdb_cdc_poll exists).
# Each container is removed after its check; the images are kept, tagged
# plexaridb-check:<target>.  Exit 0 when every target passes.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

targets=("$@")
[ ${#targets[@]} -eq 0 ] && targets=(runtime alpine-runtime)
fail=0

for t in "${targets[@]}"; do
    img="plexaridb-check:$t"
    name="plexaridb-check-$t-$$"
    echo "=== $t: build"
    # The build's output is kept and its end printed on failure: without it
    # the log says only which command failed, not why.
    blog=$(mktemp)
    if ! docker build --progress=plain -f docker/Dockerfile --target "$t" -t "$img" . >"$blog" 2>&1; then
        tail -n 40 "$blog"
        rm -f "$blog"
        echo "FAIL: $t does not build"; fail=1; continue
    fi
    rm -f "$blog"
    echo "=== $t: start on a fresh volume"
    docker run -d --name "$name" -e POSTGRES_PASSWORD=check -e PDB_OPTIONAL_MODULES=cdc "$img" >/dev/null
    # ready once the first init has finished and the server restarted
    ok=0
    for _ in $(seq 1 120); do
        sleep 1
        if docker logs "$name" 2>&1 | grep -c "PostgreSQL init process complete; ready for start up" >/dev/null &&
           docker exec "$name" pg_isready -U postgres -q 2>/dev/null; then
            ok=1; break
        fi
    done
    q() { docker exec "$name" psql -U postgres -d postgres -X -At -v ON_ERROR_STOP=1 -c "$1" 2>&1; }
    check() {
        local what=$1 got=$2 want=$3
        if [ "$got" = "$want" ]; then echo "  ok: $what"; else echo "  FAIL: $what: got '$got', want '$want'"; fail=1; fi
    }
    if [ $ok -ne 1 ]; then
        echo "FAIL: $t did not finish its first init"; docker logs "$name" 2>&1 | tail -20; fail=1
    else
        check "the extension is preloaded" "$(q "SELECT 'plexaridb' = ANY(string_to_array(current_setting('shared_preload_libraries'), ','))")" "t"
        check "a node is written and read back" \
            "$(q "SELECT count(*) FROM pdb_cypher('CREATE (n:CheckRuntime {k: 532}) RETURN n.k AS k') r")|$(q "SELECT count(*) FROM pdb_cypher('MATCH (n:CheckRuntime) WHERE n.k = 532 RETURN n.k AS k') r")" "1|1"
        check "the default modules are installed (pdb_hybrid_search answers)" \
            "$(q "SELECT count(*) >= 0 FROM pdb_hybrid_search('check', NULL::real[], 5, NULL)")" "t"
        check "the audit log is created" "$(q "SELECT to_regclass('plexaridb.pdb_audit_log') IS NOT NULL")" "t"
        check "PDB_OPTIONAL_MODULES loaded change capture" "$(q "SELECT to_regproc('plexaridb.pdb_cdc_poll') IS NOT NULL")" "t"
        check "no upgrade check is left to run" "$(docker exec "$name" sh -c 'test -e /usr/local/bin/plexaridb-upgrade-check.sh && echo present || echo absent')" "absent"
    fi
    docker rm -f "$name" >/dev/null 2>&1
done

if [ $fail -ne 0 ]; then
    echo "runtime-image-check: FAIL"
    exit 1
fi
echo "runtime-image-check: OK (${targets[*]})"
