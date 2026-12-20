#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Pre-commit audit: prints relevant playbook checks for staged changes.
#
# Usage:
#   bash scripts/ci/pre-commit-audit.sh           # check staged diff
#   bash scripts/ci/pre-commit-audit.sh HEAD~3    # check N commits back
#   git diff --name-only ... | bash scripts/ci/pre-commit-audit.sh -
#
# A map in this script (below) says which paths fall under which SEC-NN
# bug classes of docs/security/playbook.md.  For each changed path, it
# prints the matching playbook section IDs so the reviewer can read them.
#
# Zero-dependency: bash + standard text utilities.  No external tools.

set -u

cd "$(dirname "$0")/../.."

# Get list of changed files
if [ "${1:-}" = "-" ]; then
    files=$(cat)
elif [ $# -gt 0 ]; then
    files=$(git diff --name-only "$1" HEAD)
else
    files=$(git diff --cached --name-only; git diff --name-only)
fi

if [ -z "$files" ]; then
    echo "No changes to audit."
    exit 0
fi

# Path → playbook-section map.  Update when adding new bug classes.
# Format: 'pattern|SEC-IDs|short-prompt'.  The entry is split at its
# first '|', so a pattern holds no '|' of its own: an alternation is
# written as one entry per alternative.
checks=(
    'src/.*/cypher_func\.c|SEC-01 SEC-02 SEC-11 SEC-24 SEC-26|SQL composition, temporal literals, caught errors, CALLable procedures'
    'src/.*/cypher_exec.*\.c|SEC-01 SEC-11 SEC-24|SQL composition, caught errors'
    'src/.*/cypher_query\.c|SEC-01 SEC-11 SEC-23|SQL composition, the plan-cache key'
    'src/.*/cypher_parser\.c|SEC-04 SEC-12|Recursive-descent parser, allocation checks'
    'src/.*/cypher_lexer\.c|SEC-04 SEC-12|Lexer (less common, but watch state machines)'
    'src/.*/cypher_packed\.c|SEC-27|Decoder of the packed Bolt parameters'
    'src/.*/cypher_visibility\.c|SEC-13|Row security over graph reads'
    'src/.*/apoc_periodic\.c|SEC-24|Batches that catch errors'
    'bolt/src/auth\.rs|SEC-06 SEC-08|API keys, JWT validation'
    'bolt/src/metrics\.rs|SEC-09|Metrics listener request parsing'
    'bolt/src/session\.rs|SEC-08 SEC-09 SEC-15|Auth gate, HELLO/LOGON, request queue, error text'
    'bolt/src/main\.rs|SEC-08 SEC-28|Server startup, credential files, the TLS accept paths'
    'bolt/src/config\.rs|SEC-08 SEC-28|Settings: secrets, on/off switches'
    'bolt/src/tls\.rs|SEC-28|TLS for the Bolt and metrics ports'
    'bolt/src/pgtls\.rs|SEC-28|TLS to PostgreSQL'
    'bolt/src/pool\.rs|SEC-08 SEC-23|Role switch and reset, cached statements'
    'bolt/src/sql\.rs|SEC-01 SEC-11 SEC-23|Every statement the server sends'
    'bolt/src/packstream\.rs|SEC-04 SEC-05|Decoders: depth caps, value budget'
    'bolt/src/wire\.rs|SEC-04 SEC-05|Decoders: depth caps, value budget'
    'bolt/src/values\.rs|SEC-04 SEC-05|Decoders: depth caps, value budget'
    'bolt/src/json\.rs|SEC-04 SEC-05|Decoders: depth caps, value budget'
    'bolt/src/log\.rs|SEC-10|Log sanitizer'
    'src/.*/plexaridb\.c|SEC-03|GUC registration'
    'src/.*/plexaridb_guc\.c|SEC-03|GUC registration'
    'src/.*/acl_traversal\.c|SEC-01 SEC-03|Raw-SQL GUC interpolation'
    'src/.*/graph_store\.c|SEC-07 SEC-21|CSR mmap header walk, relations opened by name'
    'src/.*/graph_store_segment\.c|SEC-07|Fold-segment mmap walk'
    'src/.*/graph_journal\.c|SEC-07|Journal file parsing, torn tails'
    'src/.*/graph_tam\.c|SEC-07|TID resolution over the store; advisory row locks'
    'src/.*/graph_index_am\.c|SEC-07|TID resolution over the store'
    'src/.*/pdb_csr_rmgr\.c|SEC-07|WAL record layout and redo'
    'src/.*/projection_store\.c|SEC-07|Projection mmap header walk'
    'src/.*/batch_import\.c|SEC-11|Hand-rolled escape (use quote_literal_cstr)'
    'src/.*/graph_traversal_filtered\.c|SEC-11|Hand-rolled escape'
    'src/.*\.c|SEC-22 SEC-25|Any C file: search_path set by SPI, SQL run as another role (check-spi-search-path.sh)'
    'sql/extension/010_sql_functions\.sql|SEC-03 SEC-13|RLS policies + tenant model'
    'sql/extension/.*\.sql|SEC-14 SEC-19|SQL functions: search_path, SECURITY DEFINER, dynamic SQL'
    'sql/modules/.*\.sql|SEC-14 SEC-19|SQL functions: search_path, SECURITY DEFINER, dynamic SQL'
    '^drivers/|SEC-01|Drivers: statements built from caller input'
    'docs/security/playbook\.md|SEC-ALL|You are editing the playbook itself'
)

# Each entry is exactly three fields.  A '|' inside a pattern would cut it
# short and leave a broken expression that matches nothing, so the map
# fails here instead of silently skipping those files.
for check in "${checks[@]}"; do
    pipes="${check//[^|]/}"
    if [ "${#pipes}" -ne 2 ]; then
        echo "pre-commit-audit: FAIL -- the entry '$check' is not 'pattern|SEC-IDs|prompt'" >&2
        exit 1
    fi
done

echo "============================================================"
echo "Pre-commit security audit"
echo "============================================================"
echo
echo "Changed files:"
echo "$files" | sed 's/^/  /'
echo

# Collect unique SEC-IDs across all changed files
matched_secs=""
matched_paths=""
for file in $files; do
    for check in "${checks[@]}"; do
        pattern="${check%%|*}"
        rest="${check#*|}"
        secs="${rest%%|*}"
        prompt="${rest##*|}"
        if echo "$file" | grep -qE "$pattern"; then
            echo "  $file"
            echo "    -> $secs ($prompt)"
            matched_secs="$matched_secs $secs"
            matched_paths="$matched_paths $file"
        fi
    done
done
echo

if [ -z "$matched_paths" ]; then
    echo "No security-sensitive paths in this change."
    echo "(But run 'make audit-deep' anyway if you touched src/.)"
    exit 0
fi

# Dedupe and list relevant playbook sections
echo "Relevant playbook sections to review:"
echo "$matched_secs" | tr ' ' '\n' | sort -u | grep -E '^SEC-[0-9]+|^SEC-ALL' | while read sec; do
    if [ -n "$sec" ]; then
        anchor=$(echo "$sec" | tr 'A-Z' 'a-z')
        echo "  $sec — docs/security/playbook.md#$anchor"
    fi
done

echo
echo "Next:"
echo "  1. Read each section above (TL;DR + Tier-2 questions)."
echo "  2. Answer the checklist questions for your diff."
echo "  3. Run 'make audit-deep' to confirm grep-detectable patterns are clean."
echo "  4. If parser / decoder / network: 'make X-fuzz' or 'make X-libfuzz'."
echo "  5. Run 'bash test/run_regress.sh main' (every test must pass)."
