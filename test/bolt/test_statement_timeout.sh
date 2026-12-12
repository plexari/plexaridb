#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# The Bolt sidecar's statement timeout is an operator setting.
#
# Starts a second plexaridb-bolt inside the dev container with
# --statement-timeout 1 (and, in a second pass, BOLT_STATEMENT_TIMEOUT=1
# with no flag), then from the host drives it with the neo4j Python
# driver: a 3-second apoc.util.sleep must be cancelled with a statement
# timeout, a 0.2-second one must succeed, and a second long query -- on
# a pooled connection that has been through the reset path -- must be
# cancelled too.  The startup log must print the effective value.
#
# A timeout fixed in the pool's reset SQL would cancel every query that
# runs past it (long LDBC queries at scale) with no knob to turn.  This
# test pins the knob and both of the pool paths it feeds.
#
# Usage:  ./test/bolt/test_statement_timeout.sh   (needs: docker, python3
#         with the neo4j driver on the host; PDB_CONTAINER overrides the
#         container, default the dev container)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$ROOT/scripts/pdb-env.sh"
CONTAINER="$PDB_CONTAINER"
PORT=7699
DB=pdb_bolt_timeout_test
BIN=/plexaridb/plexaridb-bolt
LOG=/tmp/bolt_timeout_test.log

python3 -c "import neo4j" 2>/dev/null || {
    echo "SKIP: neo4j Python driver not installed on the host (pip install 'neo4j>=5,<6')"
    exit 0
}
docker exec "$CONTAINER" test -x "$BIN" || {
    echo "FAIL: $BIN not built in $CONTAINER (make bolt)"; exit 1
}

ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$CONTAINER")
[ -n "$ip" ] || { echo "FAIL: no container IP for $CONTAINER"; exit 1; }

cleanup() {
    docker exec "$CONTAINER" sh -c "pkill -f '[p]lexaridb-bolt --port $PORT' 2>/dev/null; sleep 0.5; \
        psql -U postgres -qc 'DROP DATABASE IF EXISTS $DB' >/dev/null 2>&1" || true
}
trap cleanup EXIT

# A database of its own, dropped on exit: the extension carries
# apoc_util_sleep.
docker exec "$CONTAINER" sh -c "psql -U postgres -qc 'DROP DATABASE IF EXISTS $DB' && \
    psql -U postgres -qc 'CREATE DATABASE $DB' && \
    psql -U postgres -d $DB -qc 'CREATE EXTENSION plexaridb' && \
    psql -U postgres -qc 'ALTER DATABASE $DB SET search_path = plexaridb, public, pg_catalog'" >/dev/null

start_sidecar() {  # start_sidecar <extra env assignments> <extra sidecar args>
    docker exec "$CONTAINER" sh -c "pkill -f '[p]lexaridb-bolt --port $PORT' 2>/dev/null; sleep 0.3; rm -f $LOG" || true
    # -d: detach, or docker exec sits on the sidecar's inherited stdio forever.
    docker exec -d "$CONTAINER" sh -c "$1 exec $BIN --port $PORT $2 --insecure-open-access --pool-min 1 --pool-max 2 --log-level info \
        --pg-connstr 'dbname=$DB host=/var/run/postgresql user=postgres' > $LOG 2>&1"
    for _ in $(seq 1 40); do
        docker exec "$CONTAINER" grep -q "Statement timeout:" $LOG 2>/dev/null && break
        sleep 0.25
    done
}

drive() {  # drive <label>: three queries against $ip:$PORT; prints PASS/FAIL lines
    BOLT_IP="$ip" BOLT_PORT="$PORT" python3 - "$1" <<'PY'
import os, sys, time
from neo4j import GraphDatabase
label = sys.argv[1]
uri = f"bolt://{os.environ['BOLT_IP']}:{os.environ['BOLT_PORT']}"
fails = 0
def check(name, cond, detail=""):
    global fails
    print(f"  {'PASS' if cond else 'FAIL'}  [{label}] {name}{('  -- ' + detail) if detail and not cond else ''}")
    if not cond: fails += 1
def run(driver, q):
    with driver.session() as s:
        return [dict(r) for r in s.run(q)]
last = None
for attempt in range(20):
    try:
        d = GraphDatabase.driver(uri, auth=("neo4j", "password")); d.verify_connectivity(); break
    except Exception as e:
        last = e; time.sleep(0.5)
else:
    print(f"  FAIL  [{label}] connect {uri}: {last}"); sys.exit(1)
t = time.time()
try:
    run(d, "RETURN apoc.util.sleep(3.0) AS x"); check("3s query is cancelled", False, "no error raised")
except Exception as e:
    check("3s query is cancelled by statement timeout", "statement timeout" in str(e), str(e)[:160])
check("cancelled well under 3s", time.time() - t < 2.8, f"{time.time()-t:.1f}s")
try:
    rows = run(d, "RETURN apoc.util.sleep(0.2) AS x"); check("0.2s query succeeds", len(rows) == 1)
except Exception as e:
    check("0.2s query succeeds", False, str(e)[:160])
# The pool has now returned and reset a connection at least once; the
# reset path must carry the timeout too.
try:
    run(d, "RETURN apoc.util.sleep(3.0) AS x"); check("timeout survives pool reset", False, "no error raised")
except Exception as e:
    check("timeout survives pool reset", "statement timeout" in str(e), str(e)[:160])
d.close()
sys.exit(1 if fails else 0)
PY
}

rc=0
echo "== --statement-timeout 1 =="
start_sidecar "" "--statement-timeout 1"
docker exec "$CONTAINER" grep -q "Statement timeout: 1s" $LOG \
    && echo "  PASS  [flag] startup log prints 'Statement timeout: 1s'" \
    || { echo "  FAIL  [flag] startup log lacks 'Statement timeout: 1s'"; docker exec "$CONTAINER" tail -5 $LOG; rc=1; }
# The Bolt v5 receive-timeout hint follows the statement timeout (+60 s):
# a fixed hint would have drivers abandon every query longer than the
# hint regardless of the configured timeout.
docker exec "$CONTAINER" grep -q "Receive-timeout hint: 61s" $LOG \
    && echo "  PASS  [flag] receive-timeout hint follows the timeout (61s)" \
    || { echo "  FAIL  [flag] receive-timeout hint is not 61s"; rc=1; }
drive flag || rc=1

echo "== BOLT_STATEMENT_TIMEOUT=1 (no flag) =="
start_sidecar "BOLT_STATEMENT_TIMEOUT=1" ""
docker exec "$CONTAINER" grep -q "Statement timeout: 1s" $LOG \
    && echo "  PASS  [env] startup log prints 'Statement timeout: 1s'" \
    || { echo "  FAIL  [env] startup log lacks 'Statement timeout: 1s'"; rc=1; }
drive env || rc=1

echo "== default (no flag, no env) prints 30s =="
start_sidecar "" ""
docker exec "$CONTAINER" grep -q "Statement timeout: 30s" $LOG \
    && echo "  PASS  [default] startup log prints 'Statement timeout: 30s'" \
    || { echo "  FAIL  [default] startup log lacks 'Statement timeout: 30s'"; rc=1; }
docker exec "$CONTAINER" grep -q "Receive-timeout hint: 90s" $LOG \
    && echo "  PASS  [default] receive-timeout hint is 90s" \
    || { echo "  FAIL  [default] receive-timeout hint is not 90s"; rc=1; }

echo "== --statement-timeout 0 advertises no hint =="
start_sidecar "" "--statement-timeout 0"
docker exec "$CONTAINER" grep -q "Receive-timeout hint: none" $LOG \
    && echo "  PASS  [off] no receive-timeout hint without a statement timeout" \
    || { echo "  FAIL  [off] expected 'Receive-timeout hint: none'"; rc=1; }

[ "$rc" -eq 0 ] && echo "test_statement_timeout: PASS" || echo "test_statement_timeout: FAIL"
exit $rc
