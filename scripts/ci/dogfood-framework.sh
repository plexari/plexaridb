#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Dogfood the security audit framework — non-destructive analysis.
#
# For each known-fix commit, examine the FIX diff (what changed) and
# check whether the audit framework would have flagged the BUG diff
# (the reverse).  Specifically:
#
#   1. What files did the fix touch?
#   2. Does pre-commit-audit.sh map those files to playbook sections?
#   3. Would the audit-script grep patterns have flagged the OLD code
#      (pre-fix)?  Approximated by running grep on the pre-fix commit.
#
# This is non-destructive: we use `git show` to inspect, never check
# out a different commit.
#
# Output: a table per commit, then summary.

set -u

cd "$(dirname "$0")/../.."

# Commits to test (newest first).  Each "commit:description:expected-SEC".
COMMITS=(
    "af2f7cf6:SQL injection via Cypher temporal timezone:SEC-01 SEC-02"
    "b141c59f:tenant_id PGC_USERSET bypass:SEC-03"
    "2aa7f731:CALL nesting stack overflow:SEC-04"
    "1d0566ec:JWT oversize-payload exp-check bypass:SEC-06"
    "95d4bd3d:packstream ps_ensure OOB on OOM:SEC-05"
    "e5719ab1:log injection via control chars:SEC-10"
    "08a9cd45:CSR mmap header bounds-check:SEC-07"
    "32cf2cce:strdup-OOM auth-bypass at bolt startup:SEC-08"
)

echo "============================================================"
echo "Dogfood: does the framework recognize known regressions?"
echo "============================================================"
echo "Non-destructive: inspects commit diffs, no checkout / revert."
echo

declare -A RESULT

for commit_desc in "${COMMITS[@]}"; do
    COMMIT="${commit_desc%%:*}"
    rest="${commit_desc#*:}"
    DESC="${rest%%:*}"
    EXPECTED="${rest##*:}"

    if ! git rev-parse --verify "$COMMIT" >/dev/null 2>&1; then
        echo "  $COMMIT — SKIP (commit not in this branch)"
        RESULT[$COMMIT]="skip-not-found"
        continue
    fi

    # Get the files this fix touched
    FILES=$(git show --name-only --pretty="" "$COMMIT" | grep -v "^$" \
            | grep -v -E '\.md$|^test/expected/|^test/sql/|SECURITY_AUDIT|playbook' \
            || echo "")

    if [ -z "$FILES" ]; then
        echo "  $COMMIT — no source files touched (docs only)"
        RESULT[$COMMIT]="docs-only"
        continue
    fi

    # Check 1: would pre-commit-audit flag these files?
    PRECOMMIT_OUT=$(echo "$FILES" | bash scripts/ci/pre-commit-audit.sh - 2>/dev/null \
                   | grep -E "SEC-[0-9]" || echo "")
    SUGGESTED_SECS=$(echo "$PRECOMMIT_OUT" | grep -oE "SEC-[0-9]+" | sort -u | tr '\n' ' ')

    # Check 2: do the suggested sections include any of the expected ones?
    MATCH=0
    for exp in $EXPECTED; do
        if echo "$SUGGESTED_SECS" | grep -q "$exp"; then
            MATCH=1
            break
        fi
    done

    # Check 3: would the audit-script grep have flagged the pre-fix code?
    # Approximation: check whether the parent commit's version of these
    # files contains the bug-class regex.  Too noisy to do reliably for
    # every class; we just count "would the pre-commit-audit have
    # routed the reviewer to the right section."
    if [ "$MATCH" = "1" ]; then
        RESULT[$COMMIT]="ROUTED ($SUGGESTED_SECS contains expected $EXPECTED)"
    elif [ -n "$SUGGESTED_SECS" ]; then
        RESULT[$COMMIT]="PARTIAL (suggested $SUGGESTED_SECS, expected $EXPECTED)"
    else
        RESULT[$COMMIT]="MISSED (no section suggested, expected $EXPECTED)"
    fi

    printf "  %s  %-50s  → %s\n" "$COMMIT" "$DESC" "${RESULT[$COMMIT]}"
done

echo
echo "============================================================"
echo "Summary"
echo "============================================================"
ROUTED=0
PARTIAL=0
MISSED=0
SKIPPED=0
for k in "${!RESULT[@]}"; do
    case "${RESULT[$k]}" in
        ROUTED*) ROUTED=$((ROUTED + 1));;
        PARTIAL*) PARTIAL=$((PARTIAL + 1));;
        MISSED*) MISSED=$((MISSED + 1));;
        *) SKIPPED=$((SKIPPED + 1));;
    esac
done

TOTAL=$((${#RESULT[@]}))
echo
echo "  Routed correctly (pre-commit suggested the right SEC): $ROUTED / $TOTAL"
echo "  Partial (suggested some sections, not the expected ones): $PARTIAL"
echo "  Missed (no relevant section suggested): $MISSED"
echo "  Skipped (docs-only / commit not in branch): $SKIPPED"
echo
echo "Note: 'routed' means the pre-commit-audit's path → SEC map would"
echo "have prompted a reviewer to read the right playbook section."
echo "It does NOT mean the audit-script grep would have flagged the bug."
echo "The reviewer / AI-agent then applies tier-2 / tier-3 questions."
