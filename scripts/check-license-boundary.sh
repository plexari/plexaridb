#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-license-boundary.sh — enforce the Apache/BSL boundary.
#
# This script fails CI if any source file in the Apache 2.0 code (under
# src/, sql/, drivers/, tools/, bolt/) references the BSL 1.1 enterprise
# extension (under enterprise/).
#
# See LICENSE-BOUNDARY.md for the policy this enforces.
#
# Exit codes:
#   0   No violations found
#   1   At least one boundary violation
#   2   Script error (bad invocation, missing repo root, etc.)
#
# Invariants this script is responsible for:
#   - No .c, .h, .cpp, .hpp file in src/ #includes any enterprise/* header
#   - No .sql file under sql/ references a function defined only in
#     enterprise/sql/ (heuristic: BSL-only function-name prefixes)
#   - No file under src/ contains the literal string `enterprise/` in
#     a #include or `\i` directive
#
# Intentionally NOT this script's job:
#   - Building the OSS-only artifact and checking it links cleanly
#     (that's the artifact check, step 2 of the audit procedure in
#     LICENSE-BOUNDARY.md)
#   - Verifying runtime behavior (that's the smoke test in
#     scripts/ci/smoke.sh)
#   - Checking enterprise/ symbol dependencies on src/ (those are
#     allowed by design — BSL depends on Apache, not the reverse)

set -euo pipefail

# ----------------------------------------------------------------------
# Locate repo root.  Prefer git, but tolerate being run outside a
# git checkout (e.g., from a release tarball) by falling back to
# the script's own directory.
# ----------------------------------------------------------------------

if command -v git >/dev/null 2>&1 && git rev-parse --show-toplevel >/dev/null 2>&1; then
    ROOT="$(git rev-parse --show-toplevel)"
else
    ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

cd "$ROOT"

# ----------------------------------------------------------------------
# Tolerate the absence of enterprise/ (an Apache-only checkout or
# tarball): every check below then passes trivially.  The script's job is
# to fire when enterprise/ exists and src/ starts referencing it.
# ----------------------------------------------------------------------

if [[ ! -d enterprise ]]; then
    echo "OK: no enterprise/ directory present; boundary trivially satisfied."
    exit 0
fi

violations=0

# ----------------------------------------------------------------------
# Check 1: C/C++ #include lines that point at enterprise/
# ----------------------------------------------------------------------

if [[ -d src ]]; then
    # Two patterns to catch:
    #   #include "enterprise/foo.h"
    #   #include "../enterprise/foo.h"
    # Either form means an Apache file is reaching into BSL headers.
    matches=$(
        grep -rEn '^[[:space:]]*#include[[:space:]]+[<"](\.\./)?enterprise/' \
            src/ 2>/dev/null || true
    )
    if [[ -n "$matches" ]]; then
        echo "ERROR: src/ files #include enterprise/ headers (Apache → BSL violation):"
        echo "$matches" | sed 's/^/  /'
        echo
        violations=$((violations + 1))
    fi
fi

# ----------------------------------------------------------------------
# Check 2: SQL \i (include) directives pointing at enterprise/
# ----------------------------------------------------------------------

if [[ -d sql ]]; then
    matches=$(
        grep -rEn '\\i[[:space:]]+.*enterprise/' sql/ 2>/dev/null || true
    )
    if [[ -n "$matches" ]]; then
        echo "ERROR: sql/ files \\i-include enterprise/ scripts (Apache → BSL violation):"
        echo "$matches" | sed 's/^/  /'
        echo
        violations=$((violations + 1))
    fi
fi

# ----------------------------------------------------------------------
# Check 3: Apache SQL files calling known BSL-only function name
# prefixes.  These are prefixes that only the enterprise extension's SQL
# defines.
#
# This is a heuristic, not a perfect check: a deliberate caller could
# call any of these through dynamic SQL and this check would not see it.
# It catches the common case where someone copies an enterprise function
# call into an Apache SQL file.
# ----------------------------------------------------------------------

#
# BSL function-name prefixes.  These are the ones the enterprise
# extension currently ships; anything matching outside `enterprise/`
# is a license-boundary violation.
#
# Note on where the `pdb_audit_*` functions belong:
#   The Apache extension has a basic audit-log helper family
#   (pdb_audit_log_event, pdb_audit_query, pdb_audit_cleanup, etc.)
#   that any user might want.  The BSL enterprise extension adds SIEM
#   *export*: pushing the audit log out to Splunk / Datadog / Elastic.
#   Only the SIEM-export-specific prefixes are caught below.

bsl_prefixes='pdb_rbac_|pdb_grant_(label|relationship)|pdb_revoke_(label|relationship)|pdb_mask_property|pdb_unmask_property|pdb_apply_property_mask|pdb_mask_relationship_property|pdb_unmask_relationship_property|pdb_apply_relationship_(mask|weight)|pdb_masking_view_check|pdb_my_property_masks|pdb_role_rows_sweep|pdb_audit_siem_|pdb_siem_|pdb_license_'

# Line-level exemptions: skip lines that mention BSL function names
# inside a SQL string literal (typically COMMENT ON FUNCTION docstrings
# that reference related functions across the license boundary for
# documentation purposes, not actual calls).
#
# Heuristic: a docstring that names a BSL prefix usually sits on its own
# continuation line of the COMMENT ON ... IS '...' text.  Bash cannot
# fully parse SQL, so the conservative match skips a line that starts
# (after whitespace) with `'`, and a line whose first text is `--`.

if [[ -d sql ]]; then
    matches=$(
        grep -rEn "($bsl_prefixes)" sql/ 2>/dev/null \
            | grep -vE '^[^:]+:[0-9]+:[[:space:]]*--' \
            | grep -vE "^[^:]+:[0-9]+:[[:space:]]*'" \
            || true
    )
    if [[ -n "$matches" ]]; then
        echo "ERROR: sql/ files reference BSL-tier function name prefixes (Apache → BSL violation):"
        echo "$matches" | sed -n '1,20s/^/  /p'
        echo
        echo "  If these calls are intentional and the functions are"
        echo "  community-tier (the prefix is misleading), document the"
        echo "  exception in LICENSE-BOUNDARY.md and update this script."
        echo
        violations=$((violations + 1))
    fi
fi

# ----------------------------------------------------------------------
# Check 4: scripts/, tools/, drivers/ -- any `enterprise/` outside a
# comment line, reported as a warning only, because these are usually
# Python/JS/shell build tooling, not code that links against the engine.
# ----------------------------------------------------------------------

for dir in scripts tools drivers; do
    [[ -d "$dir" ]] || continue
    matches=$(
        grep -rEn 'enterprise/' "$dir/" 2>/dev/null \
            | grep -vE '(^|/|\.)(LICENSE|README|\.md):' \
            | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(#|--|//)' \
            | grep -vE '^scripts/check-license-boundary\.sh:' \
            || true
    )
    if [[ -n "$matches" ]]; then
        echo "WARN: $dir/ references 'enterprise/' in non-comment lines:"
        echo "$matches" | sed -n '1,10s/^/  /p'
        echo
        echo "  Review whether these are legitimate (e.g., a build script"
        echo "  that knows about both tiers) or boundary violations."
        echo
        # Don't increment violations — these are warnings, not errors,
        # because some scripts legitimately need to name both extensions.
    fi
done

# ----------------------------------------------------------------------
# Check 5: bolt/ (the Bolt server, Apache 2.0) names nothing of the
# enterprise extension: no path under enterprise/ and no plexaridb_enterprise
# object, outside comments.
# ----------------------------------------------------------------------

if [[ -d bolt ]]; then
    matches=$(
        git ls-files bolt | grep -vE '\.(md|list)$' \
            | xargs grep -nE 'enterprise/|plexaridb_enterprise' 2>/dev/null \
            | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(#|//)' \
            || true
    )
    if [[ -n "$matches" ]]; then
        echo "ERROR: bolt/ references the enterprise tier (Apache → BSL violation):"
        echo "$matches" | sed -n '1,10s/^/  /p'
        echo
        violations=$((violations + 1))
    fi
fi

# ----------------------------------------------------------------------
# Verdict
# ----------------------------------------------------------------------

if [[ $violations -gt 0 ]]; then
    echo "FAIL: $violations license boundary violation(s) detected."
    echo
    echo "See LICENSE-BOUNDARY.md for the policy."
    echo "The Apache community tier (src/, sql/, ...) cannot depend"
    echo "on the BSL enterprise tier (enterprise/).  The reverse is"
    echo "allowed, but not the direction caught here."
    exit 1
fi

echo "OK: license boundary intact."
exit 0
