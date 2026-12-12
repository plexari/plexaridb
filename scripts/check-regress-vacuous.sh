#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-regress-vacuous.sh -- a regress assertion can fail.
#
# THE CLASS
#
# A pg_regress test asserts by its expected output, so a statement whose
# output is the same whatever the code does asserts nothing.  Two forms
# keep turning up:
#
#   - a comparison that is always true: count(*) >= 0, a counter or a
#     cast count >= 0, a value > -1, count(...) IS NOT NULL.  The row
#     prints t whether the function returned nothing, the wrong rows or
#     the right ones; only an error would show.
#   - a Cypher MATCH of a label the test file never writes.  Each regress
#     test runs in a database of its own, cloned from a template that holds
#     no graph, so such a match is always empty: the statement shows that
#     it parses and runs, and every predicate, expansion and projection in
#     it goes untested.
#
# THE RULE
#
# Over test/sql/*.sql, outside comment lines (rule 1 also over the
# isolation specs, test/isolation/specs/*.spec, whose steps print their
# results into the expected output the same way):
#
#   1. A comparison of the forms above is refused.  Assert the exact value
#      (print it, so the expected output holds it) or a comparison that a
#      wrong answer fails.
#   2. A label in a node pattern of a MATCH or OPTIONAL MATCH must be
#      written by the same file: in a node pattern of a CREATE or MERGE, by
#      SET n:Label, or named as a quoted string anywhere in the file (a
#      node_labels array, a node_type, a loader taking a label such as
#      pdb_create_node, apoc.create.node).  Labels inside WHERE, EXISTS or
#      a pattern expression are not counted as reads.
#
# A line that must keep such a form says why, with a marker and a reason
# on the line: "-- always-true: <reason>" for rule 1, "-- label-absent:
# <reason>" for rule 2 (a test that a label no node carries matches
# nothing, for one).
#
# The findings that predate the rule are listed in
# scripts/ci/regress-vacuous-baseline.txt, per file: for rule 1 the
# number of findings, for rule 2 each label.  The list only shrinks: a
# file's count may not rise, a label may not join it, and an entry no
# longer found must be removed (or its count lowered) in the same change.
#
# KNOWN LIMITS: the context of a node pattern is the nearest Cypher clause
# keyword before it, read across the file's text; a keyword inside a
# string value can mislead it.  A label written only by a function that
# names no label (a generator with a default label) reads as never
# written: use the marker.
#
# Exit 0 when clean, 1 with the findings otherwise.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PY'
import collections, glob, re, sys

BASELINE = "scripts/ci/regress-vacuous-baseline.txt"

# The comparison must end the expression -- an output column (AS), the
# statement, a closing parenthesis, a list separator or the line -- so a
# predicate handed to Cypher as text ('n.id >= 0') or a branch of a CASE
# (x >= 0 THEN) is not taken for an assertion.
END = r"(?=\s*(?:AS\b|;|\)|,|$))"
ALWAYS_TRUE = [
    # x >= 0, x >= 0.0 (a count or a counter: never negative)
    re.compile(r">=\s*0(?:\.0*)?(?![\w.])" + END, re.I),
    # x > -1
    re.compile(r">\s*-\s*1(?![\w.])" + END, re.I),
    # count(...) IS NOT NULL: a count is never null
    re.compile(r"\bcount\s*\([^()]*\)\s*IS\s+NOT\s+NULL", re.I),
]
MARK_TRUE = re.compile(r"--\s*always-true:\s*\S")
MARK_LABEL = re.compile(r"--\s*label-absent:\s*\S")

# A Cypher clause keyword, but not a parameter of that name ($limit,
# $match): a keyword right after a dollar quote's opening ($q$MATCH,
# $$CREATE) is a clause, a keyword after a lone dollar is a parameter.
KEYWORDS = re.compile(
    r"(?<![\w.])(?<![^\w$]\$)(OPTIONAL\s+MATCH|MATCH|CREATE|MERGE|WITH|RETURN|WHERE|UNWIND|"
    r"SET|DELETE|REMOVE|CALL|FOREACH|FOR|UNION|YIELD|EXISTS|ON|ORDER|LIMIT|SKIP)(?![\w])",
    re.I)
# A node pattern's labels: (n:A:B), (:A|B), ( n : A )
NODE = re.compile(r"\(\s*[A-Za-z_]\w*\s*((?::\s*[A-Za-z_]\w*\s*(?:[|&]\s*:?\s*[A-Za-z_]\w*\s*)*)+)|"
                  r"\(\s*((?::\s*[A-Za-z_]\w*\s*(?:[|&]\s*:?\s*[A-Za-z_]\w*\s*)*)+)")
LABEL = re.compile(r"[A-Za-z_]\w*")
SET_LABEL = re.compile(r"(?<![\w.])SET\s+[A-Za-z_]\w*\s*((?::\s*[A-Za-z_]\w*)+)", re.I)
QUOTED = re.compile(r"'([A-Za-z_]\w*)'|\"([A-Za-z_]\w*)\"")


def code_lines(text):
    """The file's lines with whole-line comments blanked: SQL's, and an
    isolation spec's own (a line starting with #)."""
    return ["" if l.lstrip().startswith(("--", "#")) else l for l in text.split("\n")]


def scan(path):
    text = open(path, encoding="utf-8").read()
    lines = code_lines(text)
    body = "\n".join(lines)
    starts = [0]
    for l in lines:
        starts.append(starts[-1] + len(l) + 1)

    def line_of(pos):
        lo, hi = 0, len(starts) - 1
        while lo < hi:
            mid = (lo + hi + 1) // 2
            if starts[mid] <= pos:
                lo = mid
            else:
                hi = mid - 1
        return lo

    true_hits = []
    for i, l in enumerate(lines):
        if not l or MARK_TRUE.search(l):
            continue
        code = l.split("--", 1)[0] if "--" in l and "'" not in l.split("--", 1)[0] else l
        for rx in ALWAYS_TRUE:
            if rx.search(code):
                true_hits.append((i + 1, l.strip()))
                break

    kw = [(m.start(), m.group(1).upper().split()[-1]) for m in KEYWORDS.finditer(body)]
    kw_pos = [p for p, _ in kw]

    def clause_at(pos):
        lo, hi = 0, len(kw_pos)
        while lo < hi:
            mid = (lo + hi) // 2
            if kw_pos[mid] < pos:
                lo = mid + 1
            else:
                hi = mid
        return kw[lo - 1][1] if lo > 0 else None

    written, read = set(), collections.defaultdict(list)
    for m in NODE.finditer(body):
        labels = LABEL.findall(m.group(1) or m.group(2))
        clause = clause_at(m.start())
        if clause in ("CREATE", "MERGE"):
            written.update(labels)
        elif clause == "MATCH":
            ln = line_of(m.start())
            if MARK_LABEL.search(lines[ln]):
                continue
            for lab in labels:
                read[lab].append(ln + 1)
    for m in SET_LABEL.finditer(body):
        written.update(LABEL.findall(m.group(1)))
    for m in QUOTED.finditer(body):
        written.add(m.group(1) or m.group(2))
    absent = {lab: lns for lab, lns in read.items() if lab not in written}
    return true_hits, absent


def load_baseline():
    counts, labels = {}, set()
    for raw in open(BASELINE, encoding="utf-8"):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if parts[0] == "always-true":
            counts[parts[1]] = int(parts[2])
        elif parts[0] == "label-absent":
            labels.add((parts[1], parts[2]))
        else:
            sys.exit(f"check-regress-vacuous: {BASELINE}: cannot read line: {line}")
    return counts, labels


counts, base_labels = load_baseline()
bad = []
found_labels = set()
n_true = n_label = 0
for path in sorted(glob.glob("test/sql/*.sql")):
    true_hits, absent = scan(path)
    n_true += len(true_hits)
    allowed = counts.get(path, 0)
    if len(true_hits) > allowed:
        bad.append(f"  {path}: {len(true_hits)} always-true comparisons, the baseline allows {allowed}:")
        bad.extend(f"    {path}:{ln}: {t}" for ln, t in true_hits)
    elif len(true_hits) < allowed:
        bad.append(f"  {path}: {len(true_hits)} always-true comparisons, fewer than the baseline's "
                   f"{allowed}: lower it to {len(true_hits)} in {BASELINE}")
    for lab, lns in sorted(absent.items()):
        n_label += 1
        found_labels.add((path, lab))
        if (path, lab) not in base_labels:
            where = ", ".join(str(n) for n in lns[:5])
            bad.append(f"  {path}:{where}: MATCH of label {lab}, which the file never writes")
# The isolation specs, rule 1 only: a spec's sessions share one database,
# so a label one spec reads may be written by its setup or another session
# in ways the label rule does not follow.
for path in sorted(glob.glob("test/isolation/specs/*.spec")):
    true_hits, _ = scan(path)
    n_true += len(true_hits)
    allowed = counts.get(path, 0)
    if len(true_hits) > allowed:
        bad.append(f"  {path}: {len(true_hits)} always-true comparisons, the baseline allows {allowed}:")
        bad.extend(f"    {path}:{ln}: {t}" for ln, t in true_hits)
    elif len(true_hits) < allowed:
        bad.append(f"  {path}: {len(true_hits)} always-true comparisons, fewer than the baseline's "
                   f"{allowed}: lower it to {len(true_hits)} in {BASELINE}")

for path, lab in sorted(base_labels - found_labels):
    bad.append(f"  {BASELINE}: label-absent {path} {lab} is no longer found: remove the entry")
for path in sorted(p for p in counts if not glob.glob(p)):
    bad.append(f"  {BASELINE}: always-true {path}: no such file: remove the entry")

if bad:
    print("check-regress-vacuous: a regress assertion that cannot fail, or a baseline entry no longer needed:")
    print("\n".join(bad))
    print("Assert the exact value, write the label the MATCH reads, or mark the line"
          " ('-- always-true: <reason>', '-- label-absent: <reason>').")
    sys.exit(1)
print(f"check-regress-vacuous: OK ({n_true} always-true comparisons and {n_label} unwritten labels,"
      f" all in the baseline, which only shrinks)")
PY
