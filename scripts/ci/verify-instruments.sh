#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# verify-instruments.sh — do the things that claim to verify us actually run?
#
# WHY THIS EXISTS
#
# Every check in this repo is a claim: "X is verified." A check that has
# silently stopped running still makes the claim, and nothing is
# watching. The ways an instrument goes dark that this script looks for:
#
#   - a CI workflow that fails before its first step (an action that does
#     not exist, an account that cannot run jobs) and so never checks
#     anything;
#   - a protocol suite run against a Bolt server binary older than the
#     sources it is built from;
#   - a count store left empty (the count views are kept by triggers, so a
#     bulk load that bypasses them leaves them EMPTY), so the planner's
#     cardinality estimates silently fall back to uniform;
#   - a regress test that cannot fail, because its fixture stays in the
#     default graph, where the membership predicate is never emitted;
#   - a Bolt suite run against a serving database whose extension is
#     stale: the compose entrypoint runs CREATE EXTENSION IF NOT EXISTS, a
#     no-op once the extension exists, so pdb_cypher_bolt and newer
#     functions can be missing and every Bolt test fails for that one
#     reason, reading as many protocol regressions;
#   - a benchmark artifact older than the code it measures;
#   - a server that offers an enterprise extension this tree does not
#     build: a leftover of the container's image, or of another checkout,
#     which the tests then load in place of skipping, and fail on for a
#     reason no change here caused.
#
# All are one class: an instrument reporting coverage nobody is receiving.
# The class-fix rule in CLAUDE.md says a class is not fixed until
# recurrence is a failure. This script is that rule.
#
# WHAT IT IS NOT
#
# It does not re-run the suites -- that is the gate's job. It asks a
# narrower question: is each instrument in a state where it COULD have
# told us something? A green suite that never executed is the failure
# mode here, not a red one.
#
# EXIT CODES
#   0  every instrument checked is live (or was skipped with a reason)
#   1  at least one instrument is dead or stale in a locally-fixable way
#
# CI reachability is reported but never fails the run: a developer cannot
# fix an org's billing from their laptop, and a gate that is red for a
# reason you cannot act on is a gate people learn to ignore -- which is
# how instruments go dark in the first place.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

. scripts/pdb-env.sh
CONTAINER="$PDB_CONTAINER"
RC=0
WARNED=0

red()   { printf '\033[0;31m%s\033[0m\n' "$*"; }
green() { printf '\033[0;32m%s\033[0m\n' "$*"; }
yellow(){ printf '\033[0;33m%s\033[0m\n' "$*"; }

fail() { red   "  DEAD    $*"; RC=1; }
ok()   { green "  live    $*"; }
skip() { printf '  skip    %s\n' "$*"; }

echo "=== Instrument liveness (are our verifiers actually verifying?) ==="
echo ""

# ---------------------------------------------------------------------
# 1. Enabled workflows that have never had a successful run.
#
# A workflow file present and un-disabled is a claim of coverage. If it
# has never once succeeded, that claim is false. Advisory: the cause is
# usually org-level (billing, runners) and not locally fixable.
# ---------------------------------------------------------------------
echo "[1/7] GitHub Actions workflows"
if ! command -v gh >/dev/null 2>&1; then
    skip "gh not installed — cannot check workflow liveness"
elif ! gh auth status >/dev/null 2>&1; then
    skip "gh not authenticated — cannot check workflow liveness"
else
    shopt -s nullglob
    for wf in .github/workflows/*.yml .github/workflows/*.yaml; do
        base="$(basename "$wf")"
        # A workflow triggered only by version tags or manual dispatch
        # legitimately has no run history; that is not a dead instrument.
        if ! grep -qE '^\s*(push|pull_request|schedule):' "$wf" \
           || grep -qE '^\s*tags:' "$wf"; then
            skip "$base — tag-only/manual trigger, no run history expected"
            continue
        fi
        runs="$(gh run list --workflow="$base" --limit 20 \
                  --json conclusion --jq '[.[].conclusion]|@tsv' 2>/dev/null || echo "__ERR__")"
        if [ "$runs" = "__ERR__" ]; then
            skip "$base — could not query run history"
        elif [ -z "$runs" ]; then
            yellow "  NOTICE  $base has NEVER run (no run history)"; WARNED=1
        elif echo "$runs" | grep -c "success" >/dev/null; then
            ok "$base has succeeded at least once in the last 20 runs"
        else
            yellow "  NOTICE  $base has NEVER succeeded in its last 20 runs"
            reason="$(gh run list --workflow="$base" --limit 1 --json databaseId \
                        --jq '.[0].databaseId' 2>/dev/null || true)"
            if [ -n "${reason:-}" ]; then
                ann="$(gh api "repos/{owner}/{repo}/actions/runs/$reason/jobs" \
                        --jq '.jobs[0].id' 2>/dev/null || true)"
                if [ -n "${ann:-}" ]; then
                    msg="$(gh api "repos/{owner}/{repo}/check-runs/$ann/annotations" \
                            --jq '.[0].message' 2>/dev/null || true)"
                    [ -n "${msg:-}" ] && echo "            reason: $msg"
                fi
            fi
            echo "            This workflow claims coverage it is not providing."
            WARNED=1
        fi
    done
    shopt -u nullglob
fi
echo ""

# ---------------------------------------------------------------------
# 2. The standalone Bolt binary vs the tree it is supposed to serve.
#
# `make install` builds plexaridb.so. It does NOT rebuild
# /usr/local/bin/plexaridb-bolt, which is what drivers/python/tests and
# test/test_rest_api.py actually drive. If the binary predates the
# Rust sources under bolt/, both suites are reporting on an artifact that does
# not contain your change -- green or red, the result is not about you.
# ---------------------------------------------------------------------
echo "[2/7] Bolt binary freshness"
if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -cx "$CONTAINER" >/dev/null; then
    skip "$CONTAINER not running"
else
    # Compare the binary against the last COMMIT that touched the sources
    # it is built from -- not against plexaridb.so, and not against host
    # file mtimes.
    #
    # Not the .so: every `make install` restamps it, so "binary older than
    # .so" is true after every single build and the check would be red
    # forever. A permanently red check is one people learn to ignore,
    # which is the failure this script exists to prevent.
    #
    # Not host mtimes: a git checkout stamps every file with the checkout
    # time, so they record when you cloned, not when the code changed.
    bolt_epoch="$(docker exec "$CONTAINER" sh -c \
        'stat -c %Y /usr/local/bin/plexaridb-bolt 2>/dev/null' 2>/dev/null || true)"
    proto_commit="$(git log -1 --format=%ct -- bolt 2>/dev/null || true)"
    if [ -z "${bolt_epoch:-}" ]; then
        skip "plexaridb-bolt not present in $CONTAINER"
    elif [ -z "${proto_commit:-}" ]; then
        skip "no git history for bolt/"
    elif [ "$bolt_epoch" -lt "$proto_commit" ]; then
        fail "plexaridb-bolt predates the last commit to its sources (bolt/)"
        echo "            binary built: $(date -d "@$bolt_epoch" '+%Y-%m-%d %H:%M')"
        echo "            its sources:  $(date -d "@$proto_commit" '+%Y-%m-%d %H:%M')"
        echo "            \`make install\` rebuilds the .so but NOT this binary, and"
        echo "            drivers/python/tests + test/test_rest_api.py drive it."
        echo "            Fix: make bolt, then install it into the container."
    else
        ok "plexaridb-bolt is newer than the last commit to its sources"
        if [ -n "$(git status --porcelain bolt 2>/dev/null)" ]; then
            yellow "  NOTICE  bolt/ has uncommitted changes not in the binary"
            WARNED=1
        fi
    fi
fi
echo ""

echo "[3/7] Count store (planner cardinality inputs)"
if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -cx "$CONTAINER" >/dev/null; then
    skip "$CONTAINER not running"
else
    # Reading pdb_nodes binds the database's delta slot until the database
    # is dropped or the server restarts, so this loop must not walk every
    # database: scratch
    # databases would fill the slot pool and the gate's later steps (the
    # sharded TCK) would get none.  It checks the serving database, and
    # any others named in PDB_INSTRUMENT_DBS (space-separated).
    for db in plexaridb ${PDB_INSTRUMENT_DBS:-}; do
        has_ext="$(docker exec "$CONTAINER" psql -U postgres -d "$db" -tAc \
            "SELECT 1 FROM pg_extension WHERE extname='plexaridb'" 2>/dev/null || true)"
        [ "${has_ext:-}" = "1" ] || continue
        read -r nodes labels <<<"$(docker exec "$CONTAINER" psql -U postgres -d "$db" -tAc \
            "SELECT (SELECT count(*) FROM plexaridb.pdb_nodes),
                    (SELECT count(*) FROM plexaridb.pdb_label_counts)" 2>/dev/null \
            | tr '|' ' ')"
        [ -n "${nodes:-}" ] || continue
        if [ "$nodes" -ge 1000 ] && [ "${labels:-0}" -eq 0 ]; then
            fail "$db: pdb_nodes has $nodes rows but pdb_label_counts is EMPTY"
            echo "            The planner's count-store estimates are silently"
            echo "            degraded to the uniform fallback in this database."
        elif [ "$nodes" -ge 1000 ]; then
            ok "$db: count store populated ($labels labels over $nodes nodes)"
        fi
    done
fi
echo ""

# ---------------------------------------------------------------------
# 4. Tests that can only pass. A named-graph membership predicate is not
#    emitted at all on the default graph (pdb_scope_clause returns early
#    at graph_id 1), so a fixture that never leaves the default graph
#    cannot fail on a scoping bug. Assert the closure-split coverage
#    still exercises a named graph.
# ---------------------------------------------------------------------
echo "[4/7] Membership-filtering coverage uses a named graph"
f=test/sql/plexaridb_cypher_expand_cache.sql
if [ ! -f "$f" ]; then
    skip "$f not found"
elif grep -q "pdb_closure_split_hits" "$f" && ! grep -q "current_graph" "$f"; then
    fail "closure-split coverage never sets plexaridb.current_graph"
    echo "            On the default graph pdb_scope_clause emits NOTHING, so"
    echo "            these tests cannot fail on a membership-filtering bug."
elif grep -q "pdb_closure_split_hits" "$f"; then
    ok "closure-split coverage exercises a named graph"
else
    skip "no closure-split coverage found in $f"
fi
echo ""

# ---------------------------------------------------------------------
# 5. Can the Bolt/HTTP server's database actually serve it?
#
# The server calls pdb_cypher_bolt() unqualified against the database in
# its --pg-connstr. That database is set up once by the compose
# entrypoint with CREATE EXTENSION IF NOT EXISTS, which is a NO-OP after
# the first run -- so a database created from an older bundle keeps a
# stale extension forever, the function may simply not be there, and the
# whole Bolt suite then fails for that one reason while looking like many
# protocol regressions.
# ---------------------------------------------------------------------
echo "[5/7] Bolt/HTTP serving database"
if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -cx "$CONTAINER" >/dev/null; then
    skip "$CONTAINER not running"
else
    bolt_db="$(docker exec "$CONTAINER" sh -c \
        "ps ax -o args= 2>/dev/null | grep '[p]lexaridb-bolt' | sed -n '1p'" 2>/dev/null \
        | sed -n 's/.*dbname=\([^ ]*\).*/\1/p')"
    if [ -z "${bolt_db:-}" ]; then
        skip "plexaridb-bolt not running — cannot determine its database"
    else
        # CURRENCY, not existence.  The serving database can lack
        # pdb_cypher_bolt outright, or -- the subtler failure -- carry
        # it (from a manual repair) while newer functions are absent,
        # so an existence check reports "live" over a surface missing
        # newer functions.  The tree's
        # regenerated inventory is the authority: any listed function
        # missing from the serving database is a FAILURE naming the
        # same repair.  Names are qualified as check-extension-inventory.sh
        # writes them: bare in plexaridb, schema-qualified elsewhere.
        inv="sql/generated/extension_functions.txt"
        if [ ! -r "$inv" ]; then
            fail "inventory $inv missing — cannot prove the serving database current"
        else
            missing="$(docker exec "$CONTAINER" psql -U postgres -d "$bolt_db" -tAc \
                "SELECT CASE WHEN n.nspname = 'plexaridb' THEN '' ELSE n.nspname||'.' END||p.proname FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace JOIN pg_depend d ON d.classid='pg_proc'::regclass AND d.objid=p.oid JOIN pg_extension e ON e.oid=d.refobjid WHERE e.extname='plexaridb' AND d.deptype='e'" 2>/dev/null \
                | sort -u | comm -23 <(sed 's/(.*//' "$inv" | sort -u) -)"
            if [ -n "$missing" ]; then
                miss_n="$(printf '%s\n' "$missing" | wc -l | tr -d ' ')"
                fail "database '$bolt_db' is STALE: $miss_n inventory function(s) missing (first: $(printf '%s\n' "$missing" | sed -n '1p'))"
                echo "            The protocol suites would run against an extension"
                echo "            older than this tree — their results would not be"
                echo "            evidence about the engine. CREATE EXTENSION IF NOT"
                echo "            EXISTS will NOT repair it."
                echo "            Check it first: count its pdb_nodes; it may hold data."
                echo "            Non-destructive fix: apply the new objects to it in one"
                echo "            transaction (psql -1) and ALTER EXTENSION plexaridb ADD"
                echo "            each one.  If it is empty and disposable, recreate the"
                echo "            database and CREATE EXTENSION plexaridb in it instead."
                echo "            Not DROP EXTENSION ... CASCADE (CLAUDE.md forbids it)."
            else
                ok "database '$bolt_db' serves the tree's full function inventory"
            fi
        fi
    fi
fi
echo ""

# ---------------------------------------------------------------------
# 6. The read-write artifact vs the tier gates it measures.
#
# The class rule: a tier that reads the store and is allowed to answer
# while writes are pending is measured under writes before the claim
# ships.  The artifact (bench/comparisons/snb_read_write_sf100.json,
# taken by bench/snb/readwrite.py on the LDBC SNB dataset at scale factor
# 100) carries the date of its last run; a commit after that date to the
# files whose checks decide when such a tier may answer means the
# read-write figures describe an older engine.  A NOTICE, not a failure:
# the run needs that dataset loaded on the benchmark host, which no CI
# runner has.
echo "[6/7] Read-write artifact vs the tier gates"
rw_artifact="bench/comparisons/snb_read_write_sf100.json"
if [ ! -r "$rw_artifact" ]; then
    skip "$rw_artifact not present"
else
    rw_date="$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('date',''))" "$rw_artifact" 2>/dev/null || true)"
    gate_commit_date="$(git log -1 --format=%cI -- src/query/cypher/cypher_exec_traverse.c src/query/cypher/cypher_exec_agg.c src/engine/csr/graph_store.c 2>/dev/null | cut -c1-10)"
    if [ -z "${rw_date:-}" ] || [ -z "${gate_commit_date:-}" ]; then
        skip "cannot compare the artifact's date with the tier gates' last commit"
    elif [ "$(printf '%s\n' "$rw_date" | cut -c1-10)" \< "$gate_commit_date" ]; then
        yellow "  NOTICE  the read-write artifact ($rw_date) predates the last commit to the tier gates ($gate_commit_date)"
        echo "            Its figures describe an older engine.  Re-take it before"
        echo "            claiming reads under writes: bench/snb/readwrite.py at 10/s"
        echo "            and 50/s, then bench/snb/rw_artifact.py (docs/src/content/docs/performance/read-write-mix.md)."
        WARNED=1
    else
        ok "the read-write artifact ($rw_date) is not older than the tier gates' last commit ($gate_commit_date)"
    fi
fi
echo ""

# ---------------------------------------------------------------------
# 7. The enterprise extension the server offers is one this tree builds.
#
# The enterprise extension is built from enterprise/, where a tree has
# it, and the gate then builds and installs it with the rest.  A tree
# without that directory builds none, and its tests that need the
# extension skip.  They skip only where the server does not offer it: a
# build left in the container by its image or by another checkout is
# offered, was compiled against another version of this extension, and
# fails on load, so those tests fail instead of skipping, and so does
# every statement that tries to create it.  A run on such a server also
# hides the opposite fault: a test of this tree that quietly depends on
# what the enterprise extension creates passes there, and fails on a
# server that has only what this tree installs.
# ---------------------------------------------------------------------
echo "[7/7] Enterprise extension on the server vs this tree"
if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -cx "$CONTAINER" >/dev/null; then
    skip "container '$CONTAINER' not running"
elif [ -d enterprise ]; then
    ok "this tree builds the enterprise extension; the gate installs its build"
else
    offered="$(docker exec "$CONTAINER" psql -U postgres -d postgres -tAc \
        "SELECT count(*) FROM pg_available_extensions WHERE name = 'plexaridb_enterprise'" 2>/dev/null || true)"
    if [ "${offered:-}" = "0" ]; then
        ok "no enterprise extension on the server, and this tree builds none"
    elif [ "${offered:-}" = "1" ]; then
        fail "the server offers plexaridb_enterprise, which this tree does not build"
        echo "            It is a build left by the container's image or by another checkout."
        echo "            In the container, remove plexaridb_enterprise.control and"
        echo "            plexaridb_enterprise--*.sql from the extension directory"
        echo "            (pg_config --sharedir) and plexaridb_enterprise.so from the"
        echo "            library directory (pg_config --pkglibdir): the tests that need"
        echo "            the extension then skip."
    else
        skip "could not ask the server which extensions it offers"
    fi
fi
echo ""

echo "============================================================"
if [ "$RC" -ne 0 ]; then
    red "One or more instruments are DEAD or STALE — fix before trusting a green run."
elif [ "$WARNED" -ne 0 ]; then
    yellow "Instruments live locally; see NOTICE lines for coverage you are NOT getting."
else
    green "All checked instruments are live."
fi
echo "============================================================"
exit $RC
