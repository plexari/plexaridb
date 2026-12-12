#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Project-internal security audit — pure grep/awk, no external tools.
#
# Scans src/ for the bug-class patterns recorded in the cross-cutting
# security audit (see docs/security/audit-2026-05.md).  Each pattern that
# has triggered a real bug gets a check here, so a recurrence is caught.
#
# Output: one section per category, listing every match.  Manual review
# required — these are heuristics, not perfect.  Categorize each hit:
#   - FIX     real bug, patch it
#   - VALIDATE  input validated upstream; document the validator
#   - CONTEXT   server-controlled or PG-quoted; document why
#   - FEATURE   intentional design (e.g. pdb_sql escape hatch)
#
# No third-party tools used.  No network access.  No transitive deps.
# Just standard POSIX text utilities (grep, awk, sed).

set -u

cd "$(dirname "$0")/../.."

echo "============================================================"
echo "PlexariDB Security Audit  (in-tree, zero-dep scanner)"
echo "============================================================"
echo
echo "For each section header below, see the matching SEC-NN section"
echo "in docs/security/playbook.md for the bug-class TL;DR, repro,"
echo "and fix template.  Sections without a SEC-NN tag are general"
echo "hygiene checks not yet promoted to the playbook."
echo

# Every .c file under src/, discovered fresh each run.  Do NOT hard-code a
# directory list here: when the source tree is reorganised, an enumerated
# glob silently matches nothing and the scan reports clean over zero files.
# `find` follows the layout as it is.
C_FILES="$(find src -name '*.c' | sort)"

#-----------------------------------------------------------------------
# 1. Unguarded `p++` after backslash escape
#-----------------------------------------------------------------------
echo "=== 1. Unguarded p++ after backslash (parser past-end class) ==="
hits=$(grep -rnE "if \(\*[a-zA-Z_>.]+ == '\\\\\\\\'\) [a-zA-Z_>.]+\+\+;\$" $C_FILES 2>/dev/null || true)
if [ -z "$hits" ]; then echo "(clean)"; else echo "$hits"; fi
echo

#-----------------------------------------------------------------------
# 2. Cap-doubling int overflow
#-----------------------------------------------------------------------
echo "=== 2. cap *= 2 — UNGUARDED sites (review for INT_MAX/2 guard) ==="
# Reports only sites without an INT_MAX/SIZE_MAX/UINT*_MAX overflow guard
# in the preceding 15 lines.  The 15-line window catches both the
# "if (cap > INT_MAX / 2) ereport(...); cap *= 2;" idiom and the
# alternative "cap *= 2; if (cap <= 0) handle_overflow;" post-overflow
# idiom (which leaves a numeric-sign check word in the window).
#
# A hit below is either guarded by a check further away (review it by
# hand) or unguarded (FIX it with the SEC-05 pattern, see
# docs/security/playbook.md#sec-05).
{
    grep -rnE '[a-z_]+ \*= 2;' $C_FILES 2>/dev/null | grep -v 'bolt_redact'
} | while IFS=: read -r f l rest; do
    prev=$(sed -n "$((l-15)),$((l-1))p" "$f" 2>/dev/null)
    if ! echo "$prev" | grep -qE 'INT_MAX *\/ *[0-9]+|SIZE_MAX *\/ *[0-9]+|UINT[0-9]+_MAX *\/ *[0-9]+|<= *0|< *0\b|overflow'; then
        echo "$f:$l:$rest"
    fi
done | head -30
echo

#-----------------------------------------------------------------------
# 3. snprintf pos-overshoot
#-----------------------------------------------------------------------
echo "=== 3. snprintf pos-overshoot pattern ==="
hits=$(grep -rnE 'pos \+= snprintf\([a-z_]+ \+ pos, [a-z_]+ - pos' $C_FILES 2>/dev/null || true)
if [ -z "$hits" ]; then echo "(clean)"; else echo "$hits"; fi
echo

#-----------------------------------------------------------------------
# 4. Identifier-position SQL interpolation
#-----------------------------------------------------------------------
# Every %s formatted into SQL text is proven quoted or fixed, or listed
# with its reason in the rule's ALLOW; the rule also gates docker-dev.sh.
echo "=== 4. SQL identifier interpolation  [playbook: SEC-01] ==="
bash scripts/check-c-sql-interpolation.sh 2>&1 || true
echo

#-----------------------------------------------------------------------
# 5. Quoted-%s SQL with non-parameterized PQexec (SQL injection)
#-----------------------------------------------------------------------
echo "=== 5. snprintf SQL with '%s' near PQexec  [playbook: SEC-01, SEC-02] ==="
grep -rnE "snprintf\(.*,.*\"[^\"]*'%s'" $C_FILES 2>/dev/null | head -10
echo

#-----------------------------------------------------------------------
# 6. memcmp/strcmp on auth secret (timing leak)
#-----------------------------------------------------------------------
echo "=== 6. memcmp/strcmp on auth secret (timing leak — use constant-time) ==="
grep -rnE "(memcmp|strn?cmp)\(.*(api_?key|secret|password|passwd|signature|hash|token)" $C_FILES 2>/dev/null \
  | grep -vE "dictionary|hash_table\.|hash_search|json_find_key|json_get|\"id\"|\"label\"|\"max_nodes\"|\"node_types\"|\"node_labels\"|\"edge_types\"|\"edge_labels\"|\"type\"|kw->keyword|keywords\[" | head -10
echo

#-----------------------------------------------------------------------
# 7. malloc / realloc without NULL check (deep awk pass — 6-line window)
#-----------------------------------------------------------------------
echo "=== 7. malloc/realloc without NULL check  [playbook: SEC-12] ==="
awk '
  /^[[:space:]]*[a-zA-Z_>.[\]*]+ ?= ?(\([^)]+\)) ?(re|m)alloc\(/ {
    line=NR; text=$0
    n=""
    for (i=0; i<6; i++) { if (getline x > 0) n = n " " x }
    body = text n
    if (body !~ /if[[:space:]]*\(!|if[[:space:]]*\(.*== NULL\)|if[[:space:]]*\(.*!= NULL\)|return NULL|elog\(ERROR|abort\(/) {
      sub(/^[[:space:]]*/, "", text)
      print FILENAME":"line": "text
    }
  }
' $C_FILES 2>/dev/null | head -10
echo

#-----------------------------------------------------------------------
# 8. realloc assigned to same variable (drops old ptr on NULL)
#-----------------------------------------------------------------------
echo "=== 8. realloc(X, ...) assigned back to X (use temp) ==="
awk '
  /= ?realloc\(/ {
    line=NR; text=$0
    if (text ~ /^[[:space:]]*([a-zA-Z_][a-zA-Z_0-9]*) ?= ?realloc\(\1[[:space:]]*,/ ||
        text ~ /^[[:space:]]*([a-zA-Z_][a-zA-Z_0-9>.]*) ?= ?realloc\(\1[[:space:]]*,/) {
      sub(/^[[:space:]]*/, "", text)
      print FILENAME":"line": "text
    }
  }
' $C_FILES 2>/dev/null | head -10
echo

#-----------------------------------------------------------------------
# 9. Path traversal: file ops with format-string %s
#-----------------------------------------------------------------------
echo "=== 9. Filesystem ops with %s name  [playbook: not in playbook yet — see docs/security/audit-2026-05.md] ==="
grep -rnE 'snprintf\([a-z_]+, *[a-z_]+, *"[^"]*%s[^"]*\.bin"|snprintf\([a-z_]+, *[a-z_]+, *"[^"]*/%s' $C_FILES 2>/dev/null \
  | head -10
echo "  Known-safe (validated upstream): src/engine/sampling/subgraph.c, src/engine/csr/projection_store.c"
echo

#-----------------------------------------------------------------------
# 10. Recursive parsers without depth check (manual list)
#-----------------------------------------------------------------------
echo "=== 10. Recursive parser functions  [playbook: SEC-04] ==="
echo "  Guarded:"
echo "    bolt/src/packstream.rs Decoder::value (packstream::MAX_DEPTH, MAX_VALUES)"
echo "    bolt/src/json.rs Parser::value (json::MAX_DEPTH)"
echo "    bolt/src/values.rs Encoder::stream, param (MAX_DEPTH)"
echo "    src/query/cypher/cypher_parser.c parse_unary_depth (cap 256)"
echo "    src/query/cypher/cypher_parser.c parse_not_expr_depth (cap 256)"
echo "    src/query/cypher/cypher_parser.c parse_primary (check_stack_depth — runtime guard)"
echo "    src/query/cypher/cypher_parser.c parse_clause (clause_depth cap 64 — CALL/COLLECT/WHEN/FOREACH/EXISTS subqueries)"
echo "  Indirect-safe (bounded transitively): none listed"
echo "  When adding a new recursive parser, add it here."
echo

#-----------------------------------------------------------------------
# 11. Format-string vulnerabilities (printf with non-literal fmt)
#-----------------------------------------------------------------------
echo "=== 11. Format strings (printf-family with non-literal fmt) ==="
hits=$(grep -rnE "printf\([a-z_]+\)|fprintf\([^,]+, [a-z_]+\)|snprintf\([^,]+, [^,]+, [a-z_]+\);" $C_FILES 2>/dev/null || true)
if [ -z "$hits" ]; then echo "(clean — all uses are literal format strings)"; else echo "$hits"; fi
echo

#-----------------------------------------------------------------------
# 12. Command injection
#-----------------------------------------------------------------------
echo "=== 12. Command injection (system/popen/exec) ==="
hits=$(grep -rnE "system\(|popen\(|execl\(|execvp\(|execve\(" $C_FILES 2>/dev/null || true)
if [ -z "$hits" ]; then echo "(clean — no shell exec anywhere)"; else echo "$hits"; fi
echo

#-----------------------------------------------------------------------
# 13. JSON-shape injection: %s in JSON literal without escaping
#-----------------------------------------------------------------------
echo "=== 13. JSON-shape injection: %s in JSON literal context ==="
grep -rnE 'snprintf\([a-z_]+, *[a-z_]+, *"\{.*"%s"' $C_FILES 2>/dev/null | head -10
echo

#-----------------------------------------------------------------------
# 14. Names resolved outside the extension's own objects (SEC-21, SEC-22)
#-----------------------------------------------------------------------
# A relation opened through public or namespace 0, a search_path with
# public ahead of pg_catalog, or a pinned function re-pathed from C.  The
# two checks also gate docker-dev.sh; see docs/security/playbook.md#sec-21
# and #sec-22.
echo "=== 14. Relations and search_path outside the extension's schema (SEC-21, SEC-22) ==="
bash scripts/check-store-relation-lookup.sh 2>&1 || true
bash scripts/check-spi-search-path.sh 2>&1 || true
echo

#-----------------------------------------------------------------------
# 15. Statement text written bare into the plan-cache key (SEC-23)
#-----------------------------------------------------------------------
# A backtick name or a string holding the fingerprint's punctuation keys
# two statements alike, and one runs the other's plan.  The gate runs the
# same check among its other rules (run_every_other_check in docker-dev.sh);
# see docs/security/playbook.md#sec-23.
echo "=== 15. Statement text written bare into the plan-cache key (SEC-23) ==="
bash scripts/check-fingerprint-fields.sh 2>&1 || true
echo

#-----------------------------------------------------------------------
# 16. A catch that swallows a privilege refusal or a cancel (SEC-24)
#-----------------------------------------------------------------------
# CALL IN TRANSACTIONS ON ERROR, apoc.periodic and the error-to-null
# helpers must re-throw 42501 and 57014; see
# docs/security/playbook.md#sec-24.
echo "=== 16. A catch that swallows a privilege refusal or a cancel (SEC-24) ==="
bash scripts/check-error-swallow.sh 2>&1 || true
echo

echo "============================================================"
echo "Audit complete.  Review each hit per the FIX/VALIDATE/CONTEXT"
echo "/FEATURE categorization in docs/security/audit-2026-05.md."
echo "============================================================"
