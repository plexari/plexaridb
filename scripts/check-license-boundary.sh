#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-license-boundary.sh — search the core for the usual forms of a
# dependency on the enterprise extension.
#
# The core is Apache 2.0 and must build and run without the separately
# licensed enterprise extension (LICENSE-BOUNDARY.md, rule 2).  This is a
# search for the common ways of breaking that, not a proof that none
# exists.
#
# Exit codes:
#   0   No violations found
#   1   At least one boundary violation
#   2   Script error (bad invocation, missing repo root, etc.)
#
# What fails:
#   - a line under src/ that is an #include of a path reaching
#     enterprise/, however many ../ come before it
#   - a line under sql/ with a psql include (\i, \ir, \include,
#     \include_relative) of a path containing enterprise/
#   - a line under sql/, outside a comment, that uses one of the
#     function-name prefixes listed below as the enterprise extension's
#   - a line under bolt/, outside a comment, that names enterprise/ or
#     plexaridb_enterprise
# What only warns: a line outside a comment that names enterprise/ under
# drivers/, tools/ or scripts/.
#
# Not this script's job:
#   - building the core alone and checking that it links
#   - runtime behaviour (scripts/ci/smoke.sh)
#   - the enterprise extension's dependencies on the core, which are
#     allowed: the dependency runs that way only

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

# Every check below reads the Apache 2.0 tree and looks for the enterprise
# extension's names in it, so each one holds whether or not enterprise/
# is present.

violations=0

# ----------------------------------------------------------------------
# Check 1: C/C++ #include lines that point at enterprise/
# ----------------------------------------------------------------------

if [[ -d src ]]; then
    # An include of enterprise/foo.h, reached directly or through any
    # number of ../, with or without space after the #.
    matches=$(
        grep -rEn '^[[:space:]]*#[[:space:]]*include[[:space:]]+[<"](\.\./)*enterprise/' \
            src/ 2>/dev/null || true
    )
    if [[ -n "$matches" ]]; then
        echo "ERROR: src/ files #include enterprise/ headers (Apache → enterprise violation):"
        echo "$matches" | sed 's/^/  /'
        echo
        violations=$((violations + 1))
    fi
fi

# ----------------------------------------------------------------------
# Check 2: psql include directives (\i, \ir, \include,
# \include_relative) pointing at enterprise/
# ----------------------------------------------------------------------

if [[ -d sql ]]; then
    matches=$(
        grep -rEn '\\(i|ir|include|include_relative)[[:space:]]+.*enterprise/' sql/ 2>/dev/null || true
    )
    if [[ -n "$matches" ]]; then
        echo "ERROR: sql/ files \\i-include enterprise/ scripts (Apache → enterprise violation):"
        echo "$matches" | sed 's/^/  /'
        echo
        violations=$((violations + 1))
    fi
fi

# ----------------------------------------------------------------------
# Check 3: Apache SQL files calling known enterprise-only function name
# prefixes.  These are prefixes that only the enterprise extension's SQL
# defines.
#
# This is a heuristic, not a perfect check: a deliberate caller could
# call any of these through dynamic SQL and this check would not see it.
# It catches the common case where someone copies an enterprise function
# call into an Apache SQL file.
# ----------------------------------------------------------------------

#
# Enterprise function-name prefixes.  These are the ones the enterprise
# extension currently ships; anything matching outside `enterprise/`
# is a license-boundary violation.
#
# Note on where the `pdb_audit_*` functions belong:
#   The Apache extension has a basic audit-log helper family
#   (pdb_audit_log_event, pdb_audit_query, pdb_audit_cleanup, etc.)
#   that any user might want.  The enterprise extension adds SIEM
#   *export*: pushing the audit log out to Splunk / Datadog / Elastic.
#   Only the SIEM-export-specific prefixes are caught below.

enterprise_prefixes='pdb_rbac_|pdb_grant_(label|relationship)|pdb_revoke_(label|relationship)|pdb_mask_property|pdb_unmask_property|pdb_apply_property_mask|pdb_mask_relationship_property|pdb_unmask_relationship_property|pdb_apply_relationship_(mask|weight)|pdb_masking_view_check|pdb_my_property_masks|pdb_role_rows_sweep|pdb_audit_siem_|pdb_siem_|pdb_license_'

# Line-level exemptions: skip lines that mention enterprise function names
# inside a SQL string literal (typically COMMENT ON FUNCTION docstrings
# that reference related functions across the license boundary for
# documentation purposes, not actual calls).
#
# Heuristic: a docstring that names an enterprise prefix usually sits on its own
# continuation line of the COMMENT ON ... IS '...' text.  Bash cannot
# fully parse SQL, so the conservative match skips a line that starts
# (after whitespace) with `'`, and a line whose first text is `--`.

if [[ -d sql ]]; then
    matches=$(
        grep -rEn "($enterprise_prefixes)" sql/ 2>/dev/null \
            | grep -vE '^[^:]+:[0-9]+:[[:space:]]*--' \
            | grep -vE "^[^:]+:[0-9]+:[[:space:]]*'" \
            || true
    )
    if [[ -n "$matches" ]]; then
        echo "ERROR: sql/ files reference enterprise function name prefixes (Apache → enterprise violation):"
        echo "$matches" | sed -n '1,20s/^/  /p'
        echo
        echo "  If the functions are the core's own and the prefix only"
        echo "  looks like the enterprise extension's, narrow the prefix"
        echo "  list in this script."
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
        echo "ERROR: bolt/ references the enterprise tier (Apache → enterprise violation):"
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
    echo "The core (src/, sql/, bolt/) cannot depend on the enterprise"
    echo "extension (enterprise/).  The reverse is allowed."
    exit 1
fi

echo "OK: license boundary intact."
exit 0
