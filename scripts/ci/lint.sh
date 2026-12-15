#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Code quality checks for C code
set -e
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

echo "=== Lint ==="

FAILED=false

# A line the gate reads: lint_note prints "lint-note: <text>", and
# scripts/check-lint.sh carries each such line into the gate's summary.  A
# check that cannot run says so here rather than passing silently, and
# cppcheck's findings are counted here (each one also fails this script).
lint_note() {
    echo "lint-note: $*"
}

# Header guard check (local filesystem - no Docker needed)
echo "--- Header guard check ---"
for header in $(find "$PROJECT_ROOT/src/" -name "*.h" 2>/dev/null); do
    if ! grep -q "#ifndef\|#pragma once" "$header"; then
        echo "FAIL: Missing header guard: $header"
        FAILED=true
    fi
done
if ! $FAILED; then
    echo "PASS: All headers have guards"
fi

# Comment-smell check (docs/COMMENT_STYLE.md, regex-decidable subset).
# Unlike a raw `grep TODO|FIXME|HACK|XXX` count, this is string-literal
# aware (a 'TODO' inside a string does not count), honors tracking links and
# preconditions (`TODO(#123)` / `TODO: ... once PG 18 ...` are allowed), and
# covers .internal/ scope-doc references.  Fails the build, so a clean tree
# stays clean.  The judgement smells
# (session narrative, bench numbers, hedges) stay with review
# (agents/skills/comment-style.md); this only enforces what a regex decides without false positives.
echo ""
echo "--- Comment smells (docs/COMMENT_STYLE.md) ---"
if command -v python3 >/dev/null 2>&1; then
    if ! python3 "$PROJECT_ROOT/tools/comment_smell.py" \
            "$PROJECT_ROOT/src" "$PROJECT_ROOT/sql" "$PROJECT_ROOT/tools" \
            "$PROJECT_ROOT/enterprise/sql" "$PROJECT_ROOT/enterprise/src"; then
        FAILED=true
    fi
else
    echo "SKIPPED (no python3)"
    lint_note "skipped comment smells (no python3)"
fi

# cppcheck (catches: use-after-scope, null-deref-after-check, uninit reads,
# leaks across function boundaries — things -Werror doesn't catch).
# Optional: skipped, with a note, if cppcheck isn't installed.  To install:
#   apt install cppcheck   (host)  OR  it's in the Dockerfile (container).
#
# It reads the tracked C sources only (git ls-files): a checkout's untracked
# build leftovers are not the project's code.  In the container they are
# sent as a tar stream and checked in a directory of their own, so the run
# reads this tree, whichever directory it is in, not the container's mount.
#
# Configuration:
#  --library=tools/cppcheck/postgres.cfg  PostgreSQL's macros as the
#      compiler reads them: the format strings (INT64_FORMAT carries its own
#      conversion), foreach, the message levels, and ereport/elog at ERROR
#      as not returning.  Without them cppcheck stops at a file that uses a
#      macro where a statement or a string goes (unknownMacro: nothing in
#      the file is analysed), and follows paths past ereport(ERROR).
#  --include=src/include/plexaridb.h  the project's own macros (the SQL
#      text fragments among them).  PostgreSQL's headers are not given:
#      with them cppcheck spends its time in their configurations.
#  --max-configs=1 -j 8  one configuration of each file (the SIMD variants
#      under USE_AVX2 and USE_NEON are not analysed again), on eight
#      processes; every configuration takes several times as long.
#  --suppress=constStatement  false positives from the GCC statement-expr
#      idiom `({ ...; __r; })` used in the metrics SPI helpers — the trailing
#      `__r;` IS the block's value, not a dead statement.  cppcheck doesn't
#      model statement-expressions.  Correct C, compiles under -Wall -Wextra.
#  --suppress=internalAstError  cppcheck's parser chokes on a valid C99
#      designated-initializer compound literal and bails the file.
#  NOT used: --std=c99 (it enables the noisier legacyUninitvar checker, which
#      reports false positives on a variable that every branch assigns).
#
# Every finding fails (error, warning or performance).  A false positive is
# suppressed at its site, on the line before it:
#     /* cppcheck-suppress <id> ;
#      * why no path reaches it. */
# A suppression without its reason fails, and so does one that no longer
# matches a finding (unmatchedSuppression), so none outlives its site.
# palloc never returns NULL (it raises ERROR), so a finding on a palloc
# result is a false positive; a raw malloc() without a NULL check is not.
CPPCHECK_FLAGS="--library=tools/cppcheck/postgres.cfg --include=src/include/plexaridb.h \
    --max-configs=1 -j 8 --inline-suppr --enable=warning,performance,information \
    --error-exitcode=0 --suppress=missingIncludeSystem --suppress=missingInclude \
    --suppress=unusedFunction --suppress=preprocessorErrorDirective \
    --suppress=constStatement --suppress=internalAstError \
    --suppress=normalCheckLevelMaxBranches --suppress=checkersReport --suppress=toomanyconfigs \
    -I src/ --quiet"
# The checksum of the CPPCHECK_FLAGS block above as it stood when
# scripts/ci/cppcheck-determinism.sh last found twenty runs, quiet and
# under load, to agree.  Change a flag, run the instrument, and copy the
# stamp it prints here; scripts/check-cppcheck-flags-stamp.sh fails until then.
CPPCHECK_FLAGS_AGREED=8a16f5e73dfe7357f0239eb9a87bb37f
cppcheck_report() {
    local out="$1" findings stale unreasoned n
    tail -30 <<< "$out"
    # cppcheck's own failure (a configuration it cannot load, an option it
    # does not know) is a line of its own and no finding: the run analysed
    # nothing, and that is no pass.
    if grep -qE '^cppcheck: ' <<< "$out"; then
        echo "cppcheck did not run:"
        grep -E '^cppcheck: ' <<< "$out" | sed 's/^/  /'
        lint_note "cppcheck did not run"
        FAILED=true
        CPPCHECK_REPORT_FAILED=true
        return
    fi
    findings=$(grep -E '^src/[^ ]+:[0-9]+:[0-9]+: (error|warning|performance):' <<< "$out" || true)
    stale=$(grep -E '^src/[^ ]+:[0-9]+:[0-9]+: information: .*\[unmatchedSuppression\]$' <<< "$out" || true)
    # A suppression's reason follows its ";", on that line or the next.
    unreasoned=$(cd "$PROJECT_ROOT" && git ls-files -z 'src/*.c' 'src/*.h' \
        | xargs -0 grep -nE -A1 'cppcheck-suppress' \
        | awk '/cppcheck-suppress/ { if ($0 ~ /;[[:space:]]*[^[:space:]*]/) next; held = $0; want = 1; next }
               want { if ($0 !~ /^[^ ]+-[0-9]+-[[:space:]]*\*[[:space:]]*[A-Za-z]/) print held; want = 0 }' || true)
    n=$(grep -c . <<< "$findings" || true)
    lint_note "cppcheck findings: $n"
    if [ -n "$findings$stale$unreasoned" ]; then
        [ -n "$findings" ] && printf '%s\n' "$findings" | sed 's/^/cppcheck finding: /'
        [ -n "$stale" ] && printf '%s\n' "$stale" | sed 's/^/cppcheck suppression matching no finding: /'
        [ -n "$unreasoned" ] && printf '%s\n' "$unreasoned" | sed 's/^/cppcheck suppression without its reason: /'
        echo "  Fix the code, or suppress a false positive on the line before it:"
        echo "    /* cppcheck-suppress <id> ;"
        echo "     * why no path reaches it. */"
        FAILED=true
        CPPCHECK_REPORT_FAILED=true
    fi
}
CPPCHECK_FILES=$(cd "$PROJECT_ROOT" && git ls-files 'src/*.c' | tr '\n' ' ')
# One cppcheck run over the tracked sources, on the host or in the container.
cppcheck_run() {
    if [ "$CPPCHECK_WHERE" = host ]; then
        (cd "$PROJECT_ROOT" && eval cppcheck $CPPCHECK_FLAGS $CPPCHECK_FILES 2>&1 || true)
    else
        ( (cd "$PROJECT_ROOT" && git ls-files -z 'src/*.c' 'src/*.h' tools/cppcheck/postgres.cfg \
            | tar --null -T - -cf -) | docker exec -i "$CONTAINER_NAME" bash -c \
            'd=$(mktemp -d) && tar -xf - -C "$d" && cd "$d" && cppcheck '"$CPPCHECK_FLAGS $CPPCHECK_FILES"' 2>&1; rm -rf "${d:?}"' || true)
    fi
}
# A failing run is repeated once.  A finding or unmatched suppression the
# second run does not report came from cppcheck's analysis varying between
# runs of the same tree, not from the code alone; it is named so, and the
# lint still fails.  The repeat covers every file, not only those with
# findings, because a cross-file finding needs the other files to appear.
cppcheck_check() {
    local first second varying
    first=$(cppcheck_run)
    CPPCHECK_REPORT_FAILED=false
    cppcheck_report "$first"
    $CPPCHECK_REPORT_FAILED || return 0
    grep -qE '^cppcheck: ' <<< "$first" && return 0
    echo "--- cppcheck failed: running it again to tell a varying finding from a steady one ---"
    second=$(cppcheck_run)
    varying=$(grep -E '^src/[^ ]+:[0-9]+:[0-9]+: (error|warning|performance|information):' <<< "$first" \
        | grep -vxF -f <(printf '%s\n' "$second") || true)
    if [ -n "$varying" ]; then
        printf '%s\n' "$varying" | sed 's/^/cppcheck nondeterministic finding (absent on a second run): /'
        lint_note "cppcheck nondeterministic findings: $(grep -c . <<< "$varying")"
    else
        echo "cppcheck: the second run reported the same findings"
    fi
}
if [ -z "$CPPCHECK_FILES" ]; then
    echo ""
    echo "--- cppcheck: no tracked C sources found ---"
    FAILED=true
elif command -v cppcheck >/dev/null 2>&1; then
    echo ""
    echo "--- cppcheck (host) ---"
    CPPCHECK_WHERE=host
    cppcheck_check
elif run_in_pg "command -v cppcheck >/dev/null 2>&1" 2>/dev/null; then
    echo ""
    echo "--- cppcheck (container) ---"
    CPPCHECK_WHERE=container
    cppcheck_check
else
    echo ""
    echo "--- cppcheck SKIPPED (not installed; apt install cppcheck to enable) ---"
    lint_note "skipped cppcheck (not installed)"
fi

# pgspot — PostgreSQL-extension-specific security linter.
# Catches: SECURITY DEFINER without SET search_path, missing pg_temp revokes,
# search_path-dependent function calls, EXTSCHEMA misuse — the well-known
# PG extension footguns that generic SQL linters don't know about.
# Installed via:  python3 -m venv .venv-ci && .venv-ci/bin/pip install pgspot
#
# Stance (see docs/security/playbook.md SEC-14): we deliberately use
# `SET search_path = plexaridb, pg_catalog, pg_temp` (plexaridb FIRST) on
# our functions, not pgspot's strict `pg_catalog, pg_temp`.  plexaridb is
# the extension's own schema — only its owner can CREATE there — so it is
# not an attacker-shadowing vector, and putting it first lets the
# many unqualified pdb_* references resolve without per-call
# qualification.
# pgspot strict-checks for exactly `pg_catalog, pg_temp`, so it reports
# our chosen form as PS004/PS005/PS009 etc.  Those are EXPECTED NOISE and
# do not fail the build.  The one genuinely actionable regression is a
# SECURITY DEFINER function that lacks the expected search_path entirely
# (or sets a different, attacker-influenceable one) — that we surface and
# fail on.
PGSPOT="$PROJECT_ROOT/.venv-ci/bin/pgspot"
if [[ -x "$PGSPOT" ]]; then
    echo ""
    echo "--- pgspot (extension SQL security) ---"
    # Lint the canonical versioned extension SQL.  Discover it instead of
    # hard-coding a version: a hard-coded install script name goes stale
    # when the version changes, and pgspot then silently lints a missing
    # file (a no-op).  The committed source of truth is
    # sql/extension/versions/plexaridb--*.sql (the repo-root plexaridb--*.sql
    # is gitignored, generated at build time).  Match the Makefile's
    # audit-pgspot target, which globs the same way.
    SQL_FILES=$(find "$PROJECT_ROOT/sql/extension/versions/" -maxdepth 1 \
        -name 'plexaridb--*.sql' 2>/dev/null | sort)
    if [[ -z "$SQL_FILES" ]]; then
        echo "  WARN: no versioned extension SQL found under"
        echo "        sql/extension/versions/plexaridb--*.sql — run 'make' to build it."
    fi
    for SQL_FILE in $SQL_FILES; do
        echo "  $SQL_FILE"
        PGSPOT_OUT=$("$PGSPOT" "$SQL_FILE" 2>&1 || true)
        # Counts (all advisory — pgspot strict-checks a search_path form we
        # intentionally don't use; see the SEC-14 stance above).
        PS005=$(echo "$PGSPOT_OUT" | grep -cE '^PS005' || true)
        PS009_PS015=$(echo "$PGSPOT_OUT" | grep -cE '^PS009|^PS015' || true)
        OTHER=$(echo "$PGSPOT_OUT" | grep -cE '^PS001|^PS002|^PS011|^PS012|^PS014|^PS016|^PS017' || true)
        DEFINER_PS=$(echo "$PGSPOT_OUT" | grep -cE '^PS003|^PS004' || true)
        # Independently audit each SECURITY DEFINER *function body* (an awk
        # state machine over CREATE FUNCTION ... AS $$ blocks, so it ignores
        # the string "SECURITY DEFINER" in comment prose, and isn't fooled by
        # pgspot's statement-start line numbers).  A definer is SEC-14-safe iff
        # its block carries `SET search_path = plexaridb, pg_catalog, pg_temp`
        # before the body delimiter.  Print the name of any definer that lacks
        # it — that's the real regression (a new definer without the mitigation).
        DEFINER_AUDIT=$(awk '
            /^CREATE OR REPLACE FUNCTION|^CREATE FUNCTION/ {
                fname=$0; sub(/^CREATE (OR REPLACE )?FUNCTION /, "", fname)
                in_def=0; has_path=0; in_func=1; next
            }
            in_func && /SECURITY DEFINER/ { in_def=1 }
            in_func && /SET search_path = plexaridb, pg_catalog, pg_temp/ { has_path=1 }
            in_func && /^AS / {
                if (in_def) { total++; if (!has_path) print "UNGUARDED " fname }
                in_func=0
            }
            END { print "TOTAL " total+0 }
        ' "$SQL_FILE")
        DEFINER_TOTAL=$(echo "$DEFINER_AUDIT" | awk '/^TOTAL/{print $2}')
        UNGUARDED=$(echo "$DEFINER_AUDIT" | grep '^UNGUARDED ' | sed 's/^UNGUARDED /      /')
        UNGUARDED_N=$(echo "$DEFINER_AUDIT" | grep -c '^UNGUARDED ' || true)
        echo "    SECURITY DEFINER functions:           $DEFINER_TOTAL  (pgspot PS003/4: $DEFINER_PS)"
        echo "      with SEC-14 plexaridb-first path:    $((DEFINER_TOTAL - UNGUARDED_N))  (safe; pgspot flags them only because it wants pg_catalog-first)"
        echo "    PS005 invoker missing-search_path:    $PS005  (noise — SEC-14)"
        echo "    PS009/PS015 case/view:                $PS009_PS015  (noise — searched-CASE / OR-REPLACE view, invoker context)"
        echo "    PS001/PS016/PS017 + DDL:              $OTHER  (noise — SEC-14 cleanup bucket)"
        # Fail ONLY on a SECURITY DEFINER function that lacks the SEC-14 path.
        if [[ $UNGUARDED_N -gt 0 ]]; then
            echo "    ✗ $UNGUARDED_N SECURITY DEFINER function(s) without"
            echo "      'SET search_path = plexaridb, pg_catalog, pg_temp' (SEC-14 — add it):"
            printf '%s\n' "$UNGUARDED"
            FAILED=true
        fi
    done
else
    echo ""
    echo "--- pgspot SKIPPED (not installed) ---"
    echo "    To enable: python3 -m venv .venv-ci && .venv-ci/bin/pip install pgspot"
    lint_note "skipped pgspot (not installed)"
fi

# SQL same-file duplicate-definition detector.  Catches the class of bug
# where two `CREATE OR REPLACE FUNCTION name(types)` defs in the same file
# silently shadow each other at PG load time (PG resolves by parameter
# TYPE, not name).  Also catches duplicate `CREATE TABLE IF NOT EXISTS`
# declarations where the second is a runtime no-op but reads like a real
# schema definition — easy to write code targeting the wrong shape.
echo ""
echo "--- SQL duplicate-definition check ---"
SQL_FILES=$(find "$PROJECT_ROOT/sql/modules/" "$PROJECT_ROOT/sql/extension/" \
    -maxdepth 3 -name '*.sql' 2>/dev/null | sort)
if [[ -n "$SQL_FILES" ]] && command -v python3 >/dev/null 2>&1; then
    if ! python3 "$PROJECT_ROOT/tools/check_sql_duplicates.py" --quiet $SQL_FILES; then
        FAILED=true
    fi
else
    echo "SKIPPED (no SQL files or no python3)"
    lint_note "skipped SQL duplicate definitions (no SQL files or no python3)"
fi

# License-header check.  Every tracked source file must carry an SPDX
# license header keyed to the Apache/BSL boundary (see LICENSE-BOUNDARY.md).
# tools/add_license_headers.py --check lists any file that is missing one.
echo ""
echo "--- License-header check ---"
if command -v python3 >/dev/null 2>&1; then
    if ! python3 "$PROJECT_ROOT/tools/add_license_headers.py" --check; then
        FAILED=true
    fi
else
    echo "SKIPPED (no python3)"
    lint_note "skipped license headers (no python3)"
fi

if $FAILED; then
    exit 1
fi

echo ""
echo "PASS: Lint checks completed"
