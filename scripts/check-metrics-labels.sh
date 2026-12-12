#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-metrics-labels.sh -- /metrics carries no graph data, and every
# label value it prints is a fixed string or the database name escaped
# once.
#
# THE CLASS
#
# A /metrics that printed every node label and relationship type name of
# the default graph with its count would read them on a pool connection as
# the pool login, past row security, and, writing the names into the
# exposition unescaped, would let a node labelled
#  x"} 999\nplexaridb_up{x="  add series of its author's choosing to every
# scrape.  The metrics listener checks no credential, so whatever it
# prints, anyone who reaches it reads.
#
# WHAT IT CHECKS (bolt/src/metrics.rs)
#
#  1. escape_label escapes backslash, double quote and newline.
#  2. In every format! that writes a label set ({name="..."}), each value
#     formatted into a label is the label's own: database takes db, op
#     takes op or an OP_NAMES entry, version takes VERSION (the crate's
#     version), le takes a bucket bound; type and loop take none.
#  3. The struct's db is set only through escape_label, render binds db
#     only to it, op only to an OP_NAMES entry, and OP_NAMES is a constant
#     table of literals.
#  4. The one statement the listener runs is the plan cache's figures:
#     metrics.rs makes one query call, with the statement plan_cache_timer
#     is given; main.rs gives it Statements::cache_stats; sql.rs builds that
#     as SELECT <schema>.pdb_cypher_cache_stats()::text.  No graph table is
#     read.
#
# test/test_rest_api.py (TestMetricsLabels) creates a node with the label
# above over SQL and asserts /metrics gains no series.  Mutations that
# break each rule: scripts/check-rule-teeth.sh.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, sys

F, MAIN, SQL = "bolt/src/metrics.rs", "bolt/src/main.rs", "bolt/src/sql.rs"
try:
    raw = open(F, encoding="utf-8").read()
except FileNotFoundError:
    print(f"check-metrics-labels: {F} is missing: update this check")
    sys.exit(1)

LIT = re.compile(r'r#*"(?:.|\n)*?"#*|"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])\'|/\*.*?\*/|//[^\n]*', re.S)
def strip(src):
    return LIT.sub(lambda m: re.sub(r"[^\n]", " ", m.group(0))
                   if m.group(0).startswith(("//", "/*")) else m.group(0), src)

text = strip(raw)
bad = []

def line(pos):
    return text.count("\n", 0, pos) + 1

def call_args(src, open_paren):
    depth, j, args, start = 1, open_paren + 1, [], open_paren + 1
    while j < len(src) and depth:
        c = src[j]
        if c == '"':
            k = j + 1
            while k < len(src) and src[k] != '"':
                k += 2 if src[k] == "\\" else 1
            j = k + 1
            continue
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
            if depth == 0:
                args.append(src[start:j].strip())
                break
        elif c == "," and depth == 1:
            args.append(src[start:j].strip())
            start = j + 1
        j += 1
    return args

def fn_body(src, name):
    m = re.search(r"\bfn\s+" + name + r"\s*\(", src)
    if not m:
        return ""
    i = src.find("{", m.end())
    depth, j = 0, i
    while j < len(src):
        depth += {"{": 1, "}": -1}.get(src[j], 0)
        if depth == 0:
            break
        j += 1
    return src[i:j + 1]

# 1. the escape
esc = fn_body(text, "escape_label")
for ch, what in (("'\\\\'", "backslash"), ("'\"'", "double quote"), ("'\\n'", "newline")):
    if f".replace({ch}," not in esc:
        bad.append(f"{F}: escape_label does not escape the {what}")

# 2. label values
ALLOWED = {"database": {"db"}, "op": {"op", "OP_NAMES[o]", "OP_NAMES[op]"},
           "version": {"VERSION"}, "le": {"b"}, "type": set(), "loop": set()}
for m in re.finditer(r"\bformat!\s*\(", text):
    args = call_args(text, m.end() - 1)
    if not args or not args[0].startswith('"'):
        continue
    lit = args[0][1:-1]
    if "=\\\"" not in lit:
        continue
    # each hole in order: positional ones take the next argument
    holes, k = [], 1
    for h in re.finditer(r"\{\{|\}\}|\{([^{}]*)\}", lit):
        if h.group(0) in ("{{", "}}"):
            continue
        name = h.group(1).split(":")[0].strip()
        if name == "":
            expr = args[k] if k < len(args) else "?"
            k += 1
        else:
            expr = name
        holes.append((h.start(), h.end(), expr))
    for lm in re.finditer(r'(\w+)=\\"(.*?)\\"', lit):
        label = lm.group(1)
        for a, b, expr in holes:
            if lm.start(2) <= a and b <= lm.end(2):
                if expr not in ALLOWED.get(label, set()):
                    bad.append(f"{F}:{line(m.start())}: label {label} takes {expr}")

# 3. what db and op are
for dm in re.finditer(r"\bdb\s*:\s*([^,})\n]+)", text):
    val = dm.group(1).strip()
    if val not in ("String", "escape_label(&db"):
        bad.append(f"{F}:{line(dm.start())}: db is set other than through escape_label: {val}")
for lm in re.finditer(r"\blet\s+(db|op)\s*=\s*([^;]+);", text):
    want = {"db": "&self.db", "op": "OP_NAMES[o]"}[lm.group(1)]
    if lm.group(2).strip() != want:
        bad.append(f"{F}:{line(lm.start())}: {lm.group(1)} is bound to {lm.group(2).strip()}")
om = re.search(r"pub const OP_NAMES: \[&str; \d+\] = \[([^\]]*)\];", text)
if not om or not re.fullmatch(r'\s*"[a-z_]+"(\s*,\s*"[a-z_]+")*\s*,?\s*', om.group(1)):
    bad.append(f"{F}: OP_NAMES must be a constant table of literals")

# 4. the one statement
qcalls = [q for q in re.finditer(r"\.\s*(query|query_typed|query_one|query_opt|execute|batch_execute|"
                                 r"simple_query|prepare|prepare_typed)\s*\(", text)]
timer = fn_body(text, "plan_cache_timer")
if len(qcalls) != 1 or call_args(text, qcalls[0].end() - 1)[:1] != ["&statement"] \
        or "simple_query(&statement)" not in timer.replace(" ", ""):
    bad.append(f"{F}: the listener runs one statement, the one plan_cache_timer is given; "
               "only the plan cache's figures are read")
mt = strip(open(MAIN, encoding="utf-8").read())
pm = re.search(r"metrics::plan_cache_timer\(([^;]*)\)\s*\)", mt)
if not pm or not pm.group(1).rstrip().endswith("shared.sql.cache_stats.clone()"):
    bad.append(f"{MAIN}: plan_cache_timer must be given Statements::cache_stats; "
               "only the plan cache's figures are read")
sq = open(SQL, encoding="utf-8").read()
if 'cache_stats: format!("SELECT {schema}.pdb_cypher_cache_stats()::text"),' not in sq:
    bad.append(f"{SQL}: cache_stats must be SELECT <schema>.pdb_cypher_cache_stats()::text; "
               "only the plan cache's figures are read")

if bad:
    print("check-metrics-labels: /metrics can print what is not a fixed value:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-metrics-labels: ok -- every label value fixed or escaped, no graph data read")
PY
