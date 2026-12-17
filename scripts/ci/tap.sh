#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Run the PostgreSQL TAP suite (server lifecycle, crash recovery, restart,
# backup/restore, multi-database, single-snapshot, mapped graph).
#
# TAP tests spin up their OWN throwaway clusters via PostgreSQL::Test::Cluster,
# so they need:
#   - the postgres OS user (initdb refuses to run as root)
#   - the perl IPC::Run module
#   - writable TESTDATADIR/TESTLOGDIR (the bind-mounted repo is not writable by
#     the postgres user, so point these at /tmp)
#
# This stage exists because a suite with no CI runner rots unrun: a break
# shared by every TAP test (a missing search_path, say) goes unnoticed.
#
# Files run side by side (TAP_JOBS, default 8; 1 runs them one after
# another): each makes its own clusters under its own name in TESTDATADIR,
# and the test library reserves each cluster's port through a lock file,
# so two files never take the same one.  prove --timer prints each file's
# wall time.  A file still running after TAP_FILE_LIMIT seconds (default
# 600, well above the slowest file's time alone) is stopped and fails,
# so a hang fails the suite instead of holding it.
#
# usage: scripts/ci/tap.sh [<file>...]
# With no argument every file under test/tap/t/ runs; with names
# (024_xxx, 024_xxx.pl or test/tap/t/024_xxx.pl) only those run.
set -e
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

echo "=== TAP Tests ==="

# The name of a file that failed, from its line in prove's summary
# (scripts/check-tap-failure-names.sh runs this on recorded summaries).
TAP_FAILED_NAME_SED='s|^.*/\([^/ ]*\)\.pl  *(Wstat:.*$|\1|p'

# Resolve the PG lib/bin dirs from pg_config so this is not pinned to PG 16.
PG_LIBDIR=$(run_in_pg "pg_config --pkglibdir" 2>/dev/null | tr -d '\r')
PG_BINDIR=$(run_in_pg "pg_config --bindir" 2>/dev/null | tr -d '\r')
PG_REGRESS="$PG_LIBDIR/pgxs/src/test/regress/pg_regress"
PERL_INC="$PG_LIBDIR/pgxs/src/test/perl"

if [[ $# -gt 0 ]]; then
    # Named files only, each checked to exist so a typo fails instead of
    # running nothing.
    TESTS=""
    for name in "$@"; do
        name=$(basename "$name" .pl)
        if [[ ! -f "$PROJECT_ROOT/test/tap/t/$name.pl" ]]; then
            echo "FAIL: no TAP file test/tap/t/$name.pl"
            exit 1
        fi
        TESTS="$TESTS /plexaridb/test/tap/t/$name.pl"
    done
# --fast mode: the quick, high-signal lifecycle tests only.  Full mode runs the
# whole suite.
elif [[ "${EVAL_FAST:-0}" == "1" ]]; then
    TESTS="/plexaridb/test/tap/t/001_extension_lifecycle.pl /plexaridb/test/tap/t/003_server_restart.pl /plexaridb/test/tap/t/012_single_snapshot_cross_store.pl"
    echo "Fast mode: running 3 of $(run_in_pg 'ls /plexaridb/test/tap/t/*.pl 2>/dev/null | wc -l' | tr -d '[:space:]') TAP tests"
else
    # Every file, the longest first (the algorithm sweeps in LONG take
    # several times longer than the rest), so none of them starts last and
    # runs on alone; then the rest in order.  Absolute paths, so they resolve the
    # same regardless of the inner shell's CWD.
    LONG="052_algo_sweep_path 050_algo_sweep_isolated 051_algo_sweep_isolated_built 053_algo_sweep_dense"
    TESTS=""
    for f in $LONG; do
        [ -f "$PROJECT_ROOT/test/tap/t/$f.pl" ] && TESTS="$TESTS /plexaridb/test/tap/t/$f.pl"
    done
    for f in "$PROJECT_ROOT"/test/tap/t/*.pl; do
        case " $LONG " in *" $(basename "$f" .pl) "*) continue ;; esac
        TESTS="$TESTS /plexaridb/test/tap/t/$(basename "$f")"
    done
fi

# Ensure IPC::Run is present (TAP framework dependency).
run_in_pg "perl -MIPC::Run -e 1 2>/dev/null || (apt-get update >/dev/null 2>&1 && apt-get install -y libipc-run-perl >/dev/null 2>&1)" || true

# pgBackRest, for the test that restores a graph from its backups.  A
# container made before the image carried it gets it here; where it cannot be
# installed that test reports itself skipped.
run_in_pg "command -v pgbackrest >/dev/null 2>&1 || (apt-get update >/dev/null 2>&1 && apt-get install -y --no-install-recommends pgbackrest >/dev/null 2>&1)" || true

# Fresh, postgres-owned scratch dirs for cluster data + logs.
run_in_pg "rm -rf /tmp/tap_ci && mkdir -p /tmp/tap_ci/data /tmp/tap_ci/log && chown -R postgres:postgres /tmp/tap_ci"

# prove's output is kept as well as shown, to read the failed files from.
PROVE_OUT=$(mktemp)
trap 'rm -f "$PROVE_OUT"' EXIT
set +e
run_in_pg "su - postgres -c 'cd /plexaridb && \
    PATH=$PG_BINDIR:\$PATH \
    PG_REGRESS=$PG_REGRESS \
    TESTDATADIR=/tmp/tap_ci/data \
    TESTLOGDIR=/tmp/tap_ci/log \
    prove --timer -j ${TAP_JOBS:-8} --exec \"timeout -k 10 ${TAP_FILE_LIMIT:-600} perl -I $PERL_INC\" $TESTS'" | tee "$PROVE_OUT"
prove_status=${PIPESTATUS[0]}
set -e
if [ "$prove_status" -ne 0 ]; then
    echo "FAIL: TAP tests failed"
    # The end of the log of each file that failed, and of no other, so that
    # a failure is not buried under the logs of the files that passed.
    # prove names the files that failed in its summary, one line each: the
    # file's path, then spaces (it pads the paths to one width), then
    # "(Wstat: ...".  A file's log is named for the file.
    # Without a summary (prove itself stopped) every log is shown.
    failed=$(sed -n '/^Test Summary Report/,$p' "$PROVE_OUT" \
             | sed -n "$TAP_FAILED_NAME_SED")
    if [ -n "$failed" ]; then
        for name in $failed; do
            echo "==> the log of $name.pl <=="
            run_in_pg "tail -n 60 /tmp/tap_ci/log/regress_log_$name 2>/dev/null" || true
        done
    else
        run_in_pg "tail -n 60 /tmp/tap_ci/log/regress_log_* 2>/dev/null" || true
    fi
    exit 1
fi

echo "PASS: TAP tests passed"
