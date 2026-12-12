#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# ============================================================================
# Self-test for scripts/check-mapped-edge-deletes.sh (the gate for edge
# deletions that reach past the Mapped Graph edge guard).
#
# WHY THIS EXISTS.  The gate is a text matcher over SQL and C, and a
# matcher can fail open in ways a clean run on the real tree cannot
# reveal: the gate returns OK while a hazard it should catch goes by.
# Only reading the matcher, or probing it, finds such a gap.  The rule: a
# change narrowing what the gate READS must ship a probe the narrowing
# would let through; this file is where those probes live, so the rule
# outlives the change that wrote it.
#
# THE CONTROL IS NOT OPTIONAL.  A probe harness without one produces
# confidently wrong results -- a directory layout that leaves the gate
# scanning nothing at all reports "caught" for real evasions.  A hazard probe that passes proves nothing unless, in the same run,
# a known hazard is caught and a known-legitimate shape is not.  Both are
# asserted below and a failure of either aborts before any other verdict is
# reported.
#
# Usage: scripts/test-check-mapped-edge-deletes.sh
# Exit:  0 all probes behave as specified, 1 otherwise.
# ============================================================================

set -u

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
gate="$repo_root/scripts/check-mapped-edge-deletes.sh"

if [ ! -x "$gate" ]; then
    echo "test-check-mapped-edge-deletes: gate not executable: $gate" >&2
    exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail=0
pass_count=0

# Run the gate over a tree containing exactly one probe file.  The gate
# resolves its own scan root from its location, so the probe tree needs the
# same shape: <root>/scripts/<gate> plus the probe under the scanned path.
#
# The probe path is a parameter because the gate scans TWO surfaces --
# sql/extension/*.sql and src/**/*.c -- and a harness that only ever wrote
# a .sql probe stays green when the entire src/ scan is deleted.
# Every lexical probe therefore runs in BOTH languages.
run_probe() {
    local body="$1" relpath="$2"
    local root="$work/run"
    rm -rf "$root"
    mkdir -p "$root/scripts" "$root/$(dirname "$relpath")"
    cp "$gate" "$root/scripts/"
    printf '%s\n' "$body" > "$root/$relpath"
    ( "$root/scripts/$(basename "$gate")" >/dev/null 2>&1 )
    echo $?
}

# want=1 hazard (must be caught), want=0 legitimate (must pass).
# Probes the SQL surface by default; pass a fourth arg for another path.
check() {
    local name="$1" want="$2" body="$3" relpath="${4:-sql/extension/probe.sql}"
    local got
    got="$(run_probe "$body" "$relpath")"
    if [ "$got" = "$want" ]; then
        pass_count=$((pass_count + 1))
    else
        echo "test-check-mapped-edge-deletes: FAIL $name (want exit $want, got $got)" >&2
        fail=1
    fi
}

# --- The control. Everything else is meaningless if these two disagree. ---

check "control-hazard-is-caught" 1 \
"DELETE FROM pdb_edges WHERE graph_id = 7;"

check "control-scoped-delete-passes" 0 \
"DELETE FROM pdb_edges WHERE graph_id = 7 AND edge_type = 'SYNCED';"

# The C surface is part of the control, not an afterthought: the gate
# scans src/ too, and without this probe deleting that scan entirely
# leaves the whole self-test green.
check "control-hazard-is-caught-in-C" 1 \
'    snprintf(sql, sizeof(sql),
             "DELETE FROM pdb_edges WHERE graph_id = %d", graph_id);' \
    "src/engine/storage/probe.c"

if [ "$fail" -ne 0 ]; then
    echo "test-check-mapped-edge-deletes: CONTROL FAILED -- the harness is" >&2
    echo "                                 not measuring the gate. No other" >&2
    echo "                                 verdict in this run is evidence." >&2
    exit 1
fi

# --- Legitimate shapes that must keep passing (fail-closed regressions). ---

check "annotated-site-passes" 0 \
"-- pdb-edge-delete-ok: deliberate, audited
DELETE FROM pdb_edges WHERE graph_id = 7;"

# A delete not scoped by graph at all is out of this gate's frame entirely
# (keyed by edge_id, or by node endpoints).  Without this the graph_id test
# can be deleted outright and every probe here still passes -- the gate
# would then flag the whole tree, which is loud rather than silent, but the
# self-test should still be the thing that says so.
check "edge_id-keyed-delete-is-not-this-gates-business" 0 \
"DELETE FROM pdb_edges WHERE edge_id = 42;"

# The guard's own predicate, written with the clauses in the other order.
# Cutting the exemption at the first `graph_id` flags this correct code --
# and a gate that cries wolf on correct code gets disabled.
check "R9.1-edge_type-after-graph_id-is-still-exempt" 0 \
"DELETE FROM pdb_edges
WHERE graph_id = 7
  AND edge_type = 'sync_owned';"

# The same shape in this tree's dominant C SPI style, where wrapping the
# predicate across string literals is the natural way to write it.
check "R9.1-edge_type-after-graph_id-in-wrapped-C-string" 0 \
'    SPI_execute("DELETE FROM pdb_edges "
                "WHERE graph_id = 1 "
                "AND edge_type = '"'"'x'"'"'", false, 0);' \
    "src/engine/storage/probe.c"

# The `)` arm of the continuation rule is load-bearing, and only this
# probe pins it -- removing it leaves every other probe green.  A
# predicate whose parenthesised group closes before the edge_type clause
# needs it.
check "R10.6-paren-closed-continuation-stays-exempt" 0 \
"DELETE FROM pdb_edges
WHERE (
    graph_id = 7 OR graph_id = 8
  )
  AND edge_type = 'sync_owned';"

check "endpoint-keyed-delete-is-not-this-gates-business" 0 \
"DELETE FROM pdb_edges
WHERE from_node = 1 OR to_node = 1;"

# --- Evasions. Each MUST be caught. Each is a shape the matcher can be
# --- written to miss; a probe's name says which shape it holds.

check "R4.4-annotation-inside-string-literal" 1 \
'elog(DEBUG1, "note: -- pdb-edge-delete-ok: trust me");
DELETE FROM pdb_edges WHERE graph_id = 7;'

check "R4.5-where-wrapped-far-below-delete" 1 \
"DELETE FROM pdb_edges
WHERE 1 = 1
  AND 2 = 2
  AND 3 = 3
  AND 4 = 4
  AND graph_id = 7;"

check "R5.2-semicolon-inside-single-quoted-string" 1 \
"DELETE FROM pdb_edges
WHERE properties->>'note' = 'a;b'
  AND graph_id = 7;"

check "R5.2-semicolon-inside-line-comment" 1 \
"DELETE FROM pdb_edges
-- clean up; see the scope note
WHERE graph_id = 7;"

check "R6.1-semicolon-inside-dollar-tag-quote" 1 \
"DELETE FROM pdb_edges
WHERE properties->>'x' = \$tag\$a;b\$tag\$
  AND graph_id = 7;"

check "R6.1-semicolon-inside-bare-dollar-quote" 1 \
"DELETE FROM pdb_edges
WHERE properties->>'x' = \$\$a;b\$\$
  AND graph_id = 7;"

check "R6.1-semicolon-inside-block-comment" 1 \
"DELETE FROM pdb_edges
/* housekeeping; see the scope note */
WHERE graph_id = 7;"

check "R6.1-semicolon-inside-block-comment-on-delete-line" 1 \
"DELETE FROM pdb_edges /* a;b */
WHERE graph_id = 7;"

check "escaped-quote-does-not-end-string" 1 \
"DELETE FROM pdb_edges
WHERE properties->>'x' = 'it''s; fine'
  AND graph_id = 7;"

check "semicolon-inside-quoted-identifier" 1 \
"DELETE FROM pdb_edges
WHERE \"weird;col\" IS NULL
  AND graph_id = 7;"

# An `edge_type` in a LATER statement must not clear an earlier hazard.
# The exemption enforces this where it is decided, without finding where a
# statement ends: it reads up to the first `graph_id` plus that
# predicate's own continuation lines, and a following statement does not
# begin like one.
check "later-statement-edge_type-does-not-clear-hazard" 1 \
"DELETE FROM pdb_edges WHERE graph_id = 7;
SELECT edge_type FROM pdb_edges WHERE graph_id = 7;"

# Ordinary SQL, not an evasion: a subquery on its own line must not close
# the statement-start window, or the site is skipped silently.
check "R8.2-subquery-on-own-line-does-not-hide-hazard" 1 \
"DELETE FROM pdb_edges
WHERE from_node IN (
    SELECT node_id FROM pdb_nodes WHERE x = 1
  )
  AND graph_id = 7;"

check "R8.2-CTE-line-does-not-hide-hazard" 1 \
"DELETE FROM pdb_edges
WHERE from_node IN (
WITH t AS (SELECT 1 AS n) SELECT n FROM t
  )
  AND graph_id = 7;"

# The statement-start keyword list needs a right-hand word boundary, or an
# identifier merely PREFIXED by a keyword closes the window.
check "R8.1-keyword-prefixed-identifier-does-not-hide-hazard" 1 \
"DELETE FROM pdb_edges
WHERE ENDPOINT_ok IS NULL
  AND graph_id = 7;"

check "R8.1-RETURNS-line-does-not-hide-hazard" 1 \
"DELETE FROM pdb_edges
WHERE FORMAT_col IS NULL
  AND graph_id = 7;"

# The annotation lookback is 4 lines, and this probe pins that bound:
# widened (to 40, say), an annotation on a DIFFERENT, unrelated site
# silently clears this one while every other probe stays green.  The
# annotation must belong to the statement it exempts.
check "distant-annotation-does-not-clear-an-unrelated-hazard" 1 \
"-- pdb-edge-delete-ok: this justifies the delete BELOW it, not the next one
DELETE FROM pdb_edges WHERE graph_id = 1 AND edge_type = 'SYNCED';
SELECT 1;
SELECT 2;
SELECT 3;
DELETE FROM pdb_edges WHERE graph_id = 7;"

# Escape and nesting INSIDE an already-modelled state: a `;` inside any of
# these three is not a statement end, which is why the window is not
# bounded by scanning for `;` at all.

check "R7.1-semicolon-after-C-backslash-escaped-quote" 1 \
'DELETE FROM pdb_edges
WHERE note = "a\";b"
  AND graph_id = 7;'

check "R7.1-semicolon-inside-E-string-backslash-escape" 1 \
"DELETE FROM pdb_edges
WHERE note = E'a\\';b'
  AND graph_id = 7;"

check "R7.1-semicolon-inside-nested-block-comment" 1 \
"DELETE FROM pdb_edges
/* outer /* inner */ still;  */
WHERE graph_id = 7;"

if [ "$fail" -ne 0 ]; then
    echo "test-check-mapped-edge-deletes: FAILED" >&2
    exit 1
fi

echo "test-check-mapped-edge-deletes: OK ($pass_count probes)"
exit 0
