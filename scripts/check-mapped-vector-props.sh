#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-mapped-vector-props.sh -- a registered table's pgvector column
# reads as a list, and the vector functions refuse what is not one.
#
# THE CLASS
#
# A source row's properties built with to_jsonb or jsonb_build_object
# render a pgvector vector by its output function: a string.
# cosineSimilarity on that string returns null with no error, so a WHERE on
# the score drops every row of the registered table.  Every builder needs
# the override that turns a vector column back into a list; one that leaves
# it out brings the string back for its registration mode.
#
# THE RULE
#
#  1. In sql/extension/012_mapped_graph.sql and
#     016_mapped_graph_incremental.sql, every function that builds a
#     properties expression (v_props_expr from to_jsonb(s.*) or
#     jsonb_build_object) appends _pdb_mapped_vector_props after it.
#  2. In src/engine/tam/tam_external.c every builder of a source row's
#     properties (a "pg_catalog.to_jsonb(s.*)" literal) is in a function that
#     calls ext_append_vector_props.
#  3. In src/query/cypher/cypher_func.c, cosineSimilarity, euclideanDistance,
#     dotProduct and l2Norm each check their arguments with vector_args_null.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, sys

bad = []

# 1. the copy-mode builders
for f in ("sql/extension/012_mapped_graph.sql", "sql/extension/016_mapped_graph_incremental.sql"):
    text = open(f, encoding="utf-8").read()
    for m in re.finditer(r"CREATE OR REPLACE FUNCTION\s+([\w.]+)\s*\(.*?\$\$(.*?)\$\$", text, re.S):
        body = m.group(2)
        b = body.find("v_props_expr := format('to_jsonb(s.*)")
        if b < 0:
            continue
        if body.find("_pdb_mapped_vector_props(", b) < 0:
            bad.append(f"{f}: {m.group(1)} builds a source row's properties without "
                       "_pdb_mapped_vector_props")

# 2. the topology-mode builders
T = "src/engine/tam/tam_external.c"
t = open(T, encoding="utf-8").read()
t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), t, flags=re.S)
starts = [(m.start(), m.group(1)) for m in re.finditer(r"^(?:static\s+)?[\w\s\*]+?\b(\w+)\s*\([^;]*?\)\s*\{", t, re.M)]
def fn_at(pos):
    best = None
    for s, n in starts:
        if s <= pos:
            best = (s, n)
    return best
found = 0
for m in re.finditer(r'"pg_catalog\.to_jsonb\(s\.\*\)"', t):
    found += 1
    s, name = fn_at(m.start())
    nxt = [x for x, _ in starts if x > s]
    end = nxt[0] if nxt else len(t)
    if "ext_append_vector_props(" not in t[m.end():end]:
        bad.append(f"{T}: {name} builds a source row's properties without ext_append_vector_props")
if found < 2:
    bad.append(f"{T}: the properties builders are not where this rule looks ({found} found)")

# 3. the vector functions
F = "src/query/cypher/cypher_func.c"
ft = open(F, encoding="utf-8").read()
for fn, name in (("func_cosine_similarity", "cosineSimilarity"), ("func_euclidean_distance", "euclideanDistance"),
                 ("func_dot_product", "dotProduct"), ("func_l2_norm", "l2Norm")):
    m = re.search(r"^" + fn + r"\(Datum \*args, bool \*nulls, int nargs\)\s*\{(.*?)\n\}", ft, re.S | re.M)
    if not m or f'vector_args_null("{name}"' not in m.group(1):
        bad.append(f"{F}: {fn} must check its arguments with vector_args_null (a non-list is a TypeError)")

if bad:
    print("check-mapped-vector-props: a pgvector column can read as a string, or a vector "
          "function return null on one:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-mapped-vector-props: ok")
PY
