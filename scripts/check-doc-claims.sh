#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-doc-claims.sh — the class-fix gate for documentation that states
# a mechanism the code does not implement.
#
# Mapped Graph registration by copy (registering ordinary tables as a
# graph) COPIES source rows into the graph store, and the result is
# POINT-IN-TIME: a source-table UPDATE or INSERT is invisible to Cypher --
# property reads included -- until pdb_mapped_graph_refresh() or
# _refresh_incremental() runs.  (Topology mode, which reads values from the
# source tables, is a different registration.)
# Source rows and schema are never rewritten — the honest claim is
# zero-MIGRATION, never zero-copy and never a live overlay. (The opt-in
# trigger-tracked refresh does attach change-capture triggers to the
# source tables; say so wherever the incremental mode is offered.)
#
# This gate fails the build when shipped prose states the false claim.
# The class it guards against is a documented mechanism drifting from the
# implemented one; the claim takes many phrasings, so the gate matches
# the idea in several wordings rather than one sentence.
#
# Scope: shipped, user-facing prose only.  specs/ is deliberately NOT
# scanned — requirements and work orders must be able to QUOTE the false
# claim in order to forbid it, and a gate that cannot tell use from
# mention would make the spec unwritable.
#
# Adding a phrase: extend BANNED with the literal wording, lowercase.
# A phrase leaves this list only when the mechanism it describes ships,
# and that removal needs a work order of its own.
#
# Scan strategy: EXCLUDE known-irrelevant trees rather than allow-list a
# few roots.  An inclusion list fails open -- a gate scanning only
# README.md, VALUE.md and docs/ passes a claim planted in CONTRIBUTING.md
# or examples/README.md.  Any Markdown file in the tree is shipped prose
# until proven otherwise.

set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.."

fail=0
note() { echo "check-doc-claims: $*" >&2; }

# Extended-regex alternation, matched case-insensitively.  It covers the
# claim as an idea, in each wording it has been written in, not one
# literal phrasing.
BANNED='no data copy|no copy\b|not a copy|zero-copy|without moving or copying|without moving anything|no data movement|graph is a view|live overlay|no consistency window|no duplicate storage|graph is your relational data|graph IS your relational data|on the ldbc benchmark|faster than neo4j on ldbc|postgres 19.s (new )?sql/pgq|green on postgresql 14|ordinary wal-logged heap'

# Second class (a published number must cite a dated artifact): specific
# retracted figures.  Each number below has no benchmark record behind it
# (one set came from a harness that loaded no rows).  A phrase list cannot
# detect "this number has no artifact" or "this artifact is superseded" --
# those are relationships between prose and bench/comparisons/, not string
# matches -- but it can stop a retracted figure from being pasted back,
# for example into a title above a paragraph that was reworded.  The
# patterns tolerate the near-miss forms the figures appear in: an optional
# space before the unit (196 MB), the bare 86x, and "Nx faster" without
# the vendor name.
BANNED_FIGURES='86\.3x|(^|[^0-9.])86x\b|23x less|196 ?MB|4\.5 ?GB|25\.8x|\b25x faster|258x faster|\b22x faster'

# Every Markdown file (.md, .mdx) that is tracked or untracked but not
# ignored, minus paths that do not ship prose to a user:
#   specs/          — a requirement must QUOTE the banned claim to forbid it
#   .internal/      — not shipped, a declared context boundary (AGENTS.md)
#   node_modules/, dist/ — third-party packages and build output
#   docs/UPSTREAM-PLEXARIDB.md — ONE exempt file: untracked working notes
#                     that quote the retired claims as evidence
#                     (use-vs-mention, like specs/).
#                     Matched exactly, not as a prefix — 'UPSTREAM-' must
#                     not become a namespace that silently escapes the gate.
#
# Note the tension this resolves: the gate scans untracked files on
# purpose (so a fresh draft cannot pass unnoticed), which is exactly why
# an untracked notes file needs a named exemption rather than being
# skipped by accident.
#
# Untracked-but-not-ignored files are included deliberately: scanning
# only tracked files reports SUCCESS for a brand-new page that has not
# been staged yet, which is the workflow where an author drafts a doc,
# runs the check to see if they are clean, and gets a green light.
# That is the fail-open shape this gate exists to avoid.
hits=$( { git ls-files -- '*.md' '*.mdx' 2>/dev/null; \
          git ls-files --others --exclude-standard -- '*.md' '*.mdx' 2>/dev/null; } \
        | sort -u \
        | grep -vE '^specs/' \
        | grep -vE '^\.internal/' \
        | grep -vxE 'docs/UPSTREAM-PLEXARIDB\.md' \
        | grep -vE '(^|/)node_modules/' \
        | grep -vE '(^|/)dist/' \
        | tr '\n' '\0' \
        | xargs -0 -r grep -niE "$BANNED|$BANNED_FIGURES" 2>/dev/null \
        | grep -v 'pdb-claims-ok')

# Lines carrying the marker `pdb-claims-ok` are exempt.  Two legitimate
# uses exist and both are load-bearing, so the escape hatch is required
# rather than optional: prose that DENIES the claim (the Freshness
# paragraph says "there is no live overlay"), and the README passage
# about shared-storage zero-copy/zero-ETL, which is a different argument
# from Mapped Graph registration and is accurate as written.  Marking a
# line means asserting it is one of those; it is not a way to silence a
# real claim.

# Third class (a self-run comparison is not an official result): under the
# benchmark's fair-use policy only audited runs may be called LDBC Benchmark
# Results, and an unaudited one must say so.  Each page that leads with the
# comparison says it.
for page in README.md VALUE.md docs/src/content/docs/index.mdx \
            docs/src/content/docs/performance/benchmarks.md; do
    if ! tr '\n' ' ' < "$page" | tr -s ' ' | grep -qi 'not official ldbc benchmark results\|official LDBC Benchmark Result'; then
        note "$page: a self-run comparison must say it is not an official LDBC Benchmark Result"
        fail=1
    fi
done

if [ -n "$hits" ]; then
    note "shipped prose reintroduces a retired claim or a discredited figure:"
    echo "$hits" >&2
    note ""
    note "Mapped Graph registration copies rows into the graph store and"
    note "is point-in-time until refresh.  Say zero-MIGRATION (source"
    note "rows and schema are never rewritten), not zero-copy, and do not"
    note "describe reads as a live overlay on source relations.  README's"
    note "'Use your existing tables' section is the wording baseline."
    note ""
    note "For NUMBERS: every performance or conformance figure needs a dated"
    note "artifact in bench/comparisons/ (or a dated TCK run), and it must be"
    note "the CURRENT artifact for that measurement — check whether a newer"
    note "run supersedes it, and prefer whatever docs/src/data/stats.json"
    note "uses.  The figures banned above were retracted: a harness that"
    note "loaded no rows, or no artifact at all."
    fail=1
fi

if [ "$fail" = 0 ]; then
    echo "check-doc-claims: OK"
fi
exit "$fail"
