#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-mapped-edge-deletes.sh — the class-fix gate for edge deletions
# that reach past the Mapped Graph edge guard.
#
# The Mapped Graph edge guard follows the RESERVED-TYPE rule ("refuse
# only edge types the sync owns"), not a BLANKET rule ("refuse every edge
# write on a registered graph"), so user-owned edges can live inside a
# registered mapped graph.
#
# A blanket guard does invisible work: it guarantees a user-owned edge
# cannot exist inside a registered mapped graph, and every DELETE FROM
# pdb_edges scoped by graph_id alone is safe BECAUSE of that guarantee.
# Under the reserved-type rule the guarantee does not hold, and a deletion
# site written against it loses user edges without anything failing.
# Narrowing a guard makes every path its breadth made moot reachable, so
# the paths need re-auditing, not just the guard.
#
# WHAT THIS GATE DOES NOT CATCH, stated so nobody reads a green run as
# "the class is closed":
#
#   It matches ONE SHAPE -- a DELETE against pdb_edges scoped by graph_id
#   without edge_type. The class is wider: "teardown keyed on something
#   other than ownership". A deletion keyed on NODE ENDPOINTS, or on a
#   scope row's absence, is the same class and is invisible here.  A
#   deletion by proxy-node id (as 014_attribute_projection.sql could
#   write) is that class, and a pdb_scope_gc sweep keyed on a scope row's
#   absence would delete owned edges, since a scope row records which
#   graphs can SEE an edge, not who owns it (so pdb_scope_gc() reports
#   such rows and deletes nothing).  Matching those shapes without
#   flagging every deletion in the tree needs a matcher of its own.
#
# THE RULE THIS ENFORCES:
#   A DELETE against pdb_edges that is scoped by graph_id but NOT by
#   edge_type deletes rows the guard protects.  The guard's predicate
#   is (graph_id, edge_type); a deletion scoped by a strict subset of it
#   reaches user-owned edges.
#
# Each hit is either a real hazard or a deliberate exception.  Exceptions
# are ANNOTATED AT THE SITE, not listed here, so the justification lives
# where the next person edits:
#
#     -- pdb-edge-delete-ok: <why this may delete user edges>
#
# in a comment on one of the four lines before the DELETE, or on the DELETE
# line itself.  The two legitimate shapes are forced node cascades
# (_pdb_nodes_delete_guard refuses to delete a node that still has any
# edge, so an edge cannot outlive its endpoint) and dropping a whole graph.
#
# Scope: sql/extension/ AND src/ (C, via SPI).  sql/modules/ writers are
# ordinary callers that pass THROUGH the guard rather than bypassing it,
# and test/sql/ deletions are scoped fixtures.
#
# src/ is in scope because C SPI deletes have the same shape and live
# outside sql/extension/ (plexaridb.c, graph_generators.c).  A gate that
# skips a whole language cannot claim to list every deletion site.

set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.."

fail=0
note() { echo "check-mapped-edge-deletes: $*" >&2; }

# The gate does not look for where a statement ends.  The window is the
# full fixed line count, on purpose.
#
# Finding a statement's end from its text fails OPEN in every simple form:
#
#   - the first `;` in the window       -- a `;` in a string or a `--`
#                                          comment ends it early
#   - a `;` outside ' " and --          -- a `;` in `$$` or `/* */` does
#   - a `;` outside five lexical states -- a `;` after a C `\"` escape, in
#                                          `E'a\';b'`, or in a NESTED block
#                                          comment does
#   - "stop at the next statement's
#      first line"                      -- an ordinary subquery (`SELECT` on
#                                          its own line inside `WHERE ... IN (`)
#                                          ends it two lines in, and a
#                                          keyword list without word
#                                          boundaries ends it at `ENDPOINT`
#                                          or `RETURNS`
#
# The first three need a real SQL *and* C lexer; the last needs a parser,
# because "does this line begin a statement" is not answerable from the
# line alone.
#
# So the gate does not answer it.  Reading too much fails CLOSED -- it can
# only produce a false positive, which is a loud, fixable annotation
# request -- while reading too little skips the `graph_id` test and lets
# the site pass SILENTLY.  The whole window is used.
#
# WHAT THIS COSTS: an `edge_type` mention in a FOLLOWING statement within
# the window could clear a real hazard.  That is the one fail-open this
# leaves; it is bounded by the window size, and it is handled where the
# exemption is decided (see the `edge_type` case below) rather than by
# finding where the statement ends.

# Every DELETE FROM pdb_edges in the extension SQL (sql/extension/, without
# the generated versions/) and in the C sources, with its file:line.  The
# loop reads the statement's lines itself, so a WHERE that wraps onto later
# lines is seen.
while IFS= read -r hit; do
    file="${hit%%:*}"
    rest="${hit#*:}"
    line="${rest%%:*}"

    # The statement and its WHERE: the DELETE line and the ten lines after
    # it.  A shorter window misses a WHERE that wraps further down, and
    # that fails OPEN: an unannotated graph_id-scoped delete passes because
    # it is spread out.  Reading more errs toward flagging, which is the
    # safe direction for this gate.
    #
    # The window is NOT truncated at a statement end; the comment above the
    # loop says why.
    stmt="$(sed -n "${line},$((line + 10))p" "$file")"
    # The annotation sits in the comment block immediately above the
    # statement.  Four lines of lookback covers a wrapped justification
    # without reaching into an unrelated preceding statement.
    start=$((line - 4)); [ "$start" -lt 1 ] && start=1
    context="$(sed -n "${start},${line}p" "$file")"

    # The annotation counts only in a COMMENT.  Matching the bare token
    # anywhere would let a string literal disarm the site, for example
    #     elog(DEBUG1, "note: -- pdb-edge-delete-ok: trust me");
    # above a hazard.  The line must be a comment: SQL `--`, or C `/*`,
    # `*`, `//`.  A line carrying a quote before the token is rejected
    # outright, which rules out the string-literal case even when the line
    # also contains a comment marker.
    if printf '%s\n' "$context" \
         | grep -E '^[[:space:]]*(--|/\*|\*|//)[^"'"'"']*pdb-edge-delete-ok:' \
         >/dev/null 2>&1; then
        continue
    fi

    # Only care about deletions that mention graph_id at all: a DELETE
    # keyed by edge_id or node endpoints is not scoped by graph.
    case "$stmt" in
        *graph_id*) ;;
        *) continue ;;
    esac

    # Scoped by graph_id AND edge_type is the guard's own predicate: safe.
    #
    # The exemption is decided on the delete's own predicate -- the text up
    # to the first `graph_id` and any continuation lines after it -- not on
    # the whole window.  Reading the whole window is safe for DETECTING a
    # hazard, since more text can only add a `graph_id`, but NOT for
    # CLEARING one, because an `edge_type` belonging to a FOLLOWING
    # statement would exempt a delete it has nothing to do with.
    #
    # Cutting exactly at the first `graph_id` would flag a correctly scoped
    # delete whose clauses run
    #     WHERE graph_id = 1
    #       AND edge_type = 'x'
    # in that order, which is the natural way to write it, also across the
    # wrapped C string literals most SPI calls in this tree use.  A gate
    # that flags correct code gets disabled, so the cut sits at a boundary
    # that cannot fall INSIDE one statement.
    #
    # So the cut runs to the first `graph_id` AND THEN KEEPS TAKING the
    # predicate's own continuation lines: those beginning with a boolean
    # connective or a closing paren (`AND`, `OR`, `)`), optionally behind
    # the opening quote of a wrapped C string.  The quote allowance is
    # exactly that narrow -- a quote-led line whose content is NOT one of
    # those three does not continue the chain, so an unrelated
    # `"SELECT edge_type ..."` string after a hazard is still caught.
    # A following STATEMENT never starts with a connective; a wrapped
    # predicate does, which is what stops the exemption being cut in half.
    #
    # Both error directions here are the safe one.  Erring long risks a
    # false CLEAR only for an unbroken chain of connective-led lines, which
    # a following statement cannot produce; erring short drops an
    # exemption, which is a false positive and fails CLOSED.
    #
    # STATED LIMIT: predicates wrapped some OTHER way -- the connective at
    # END of line, lowercase `and`, or a blank line inside the predicate --
    # lose their exemption and get flagged.  The remedy is a clause reorder
    # or an annotation.
    scope="$(printf '%s\n' "$stmt" | awk '
        seen && $0 !~ /^[[:space:]]*("?[[:space:]]*)(AND|OR|\))/ { exit }
        { print }
        /graph_id/ { seen = 1 }')"
    case "$scope" in
        *edge_type*) continue ;;
    esac

    note "hazard: ${file}:${line} deletes pdb_edges scoped by graph_id but"
    note "        not edge_type — this reaches user-owned edges the"
    note "        reserved-type guard protects."
    note "        Fix the scope, or annotate the site with"
    note "        '-- pdb-edge-delete-ok: <why>' if it is deliberate."
    fail=1
done < <( { grep -rn "DELETE[[:space:]]\+FROM[[:space:]]\+pdb_edges" \
               sql/extension/ --include='*.sql' 2>/dev/null \
            | grep -v '^sql/extension/versions/'
            grep -rn "DELETE[[:space:]]\+FROM[[:space:]]\+pdb_edges" \
               src/ --include='*.c' 2>/dev/null
          } )

if [ "$fail" -ne 0 ]; then
    note "FAILED"
    exit 1
fi

echo "check-mapped-edge-deletes: OK"
