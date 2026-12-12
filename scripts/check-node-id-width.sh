#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-node-id-width.sh -- a node id is BIGINT wherever a function takes or
# returns one.
#
# THE CLASS
#
# pdb_nodes.node_id is BIGINT.  A function that carries a node id as a
# 32-bit integer, in its SQL signature or in C, mishandles an id above
# 2^31-1: the id comes back truncated with no error (5000000001 as
# 705032705), is skipped with a WARNING (an empty PageRank), or cannot be
# passed at all.  LDBC data and imported ids are that large.
#
# THE RULE
#
#   1. In every CREATE FUNCTION header under sql/ (the extension's numbered
#      files and the modules), a parameter or result column named as a node
#      id (node_id, from_node, to_node, source_id, target_id, start_node,
#      seeds, node_ids, ...) is BIGINT or BIGINT[], never INTEGER.
#   2. A table created under sql/ declares a node-id-named column BIGINT.
#   3. No query text in src/ or sql/ narrows a node-id column: no
#      `node_id::int`, `CAST(node_id AS INTEGER)` (nor from_node, to_node).
#
# The behaviour is held by test/sql/plexaridb_algo_id_width.sql, which runs
# every function with a node-id parameter or column at small ids and at ids
# above 2^31 and compares the answers.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'EOF'
import glob, re, sys

NAMES = """node_id node_ids node1_id node2_id node_a node_a_id node_b node_b_id
node_u node_v node_v_center node_w node from_node to_node from_original
to_original original_id neighbor_id predecessor removed_node center_id
source_id sink_id target_id target_node target_node_id start_node start_id
source_node source_nodes seeds terminal_ids affected_nodes boundary_witness
depot_id landmark_id p_source_id p_node_id p_node_ids p_start_node
p_target_node end_node p_redirect_to person_id src_ids p_start_ids
p_start_nodes p_ids""".split()
name_re = "|".join(sorted(NAMES, key=len, reverse=True))
param_re = re.compile(r"(?i)(?<![\w.])(?:OUT\s+|INOUT\s+)?(" + name_re + r")\s+(?:INTEGER|INT4|INT)\b")
create_re = re.compile(r"(?i)CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:plexaridb\.)?(\w+)\s*\(")
end_re = re.compile(r"(?im)^\s*(?:AS\b|LANGUAGE\b|BEGIN\b|\$\$|\$\w+\$)|\bAS\s+(?:'|\$)")

bad = []
files = sorted(glob.glob("sql/extension/[0-9]*.sql") +
               glob.glob("sql/modules/**/*.sql", recursive=True))
for path in files:
    src = open(path).read()
    for m in create_re.finditer(src):
        e = end_re.search(src, m.end())
        if not e:
            continue
        header = src[m.start():e.start()]
        for p in param_re.finditer(header):
            line = src.count("\n", 0, m.start() + p.start()) + 1
            bad.append(f"{path}:{line}: {m.group(1)}: {p.group(1)} is INTEGER")

table_re = re.compile(r"(?is)CREATE\s+(?:TEMP\s+|TEMPORARY\s+|UNLOGGED\s+)?TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?([\w.]+)\s*\((.*?)\n\s*\)\s*;")
col_re = re.compile(r"(?im)^\s*(" + name_re + r")\s+(?:INTEGER|INT4|INT)\b")
for path in files:
    src = open(path).read()
    for m in table_re.finditer(src):
        for c in col_re.finditer(m.group(2)):
            line = src.count("\n", 0, m.start(2) + c.start()) + 1
            bad.append(f"{path}:{line}: table {m.group(1)}: column {c.group(1)} is INTEGER")

narrow_re = re.compile(r"(?i)\b(?:\w+\.)?(node_id|from_node|to_node)\s*::\s*(?:int|integer|int4)\b(?!\s*\[)"
                       r"|CAST\s*\(\s*(?:\w+\.)?(?:node_id|from_node|to_node)\s+AS\s+(?:INTEGER|INT4|INT)\b")
import subprocess
srcs = subprocess.run(["git", "ls-files", "src/*.c", "src/*.h"], capture_output=True,
                      text=True, check=True).stdout.split() + files
for path in srcs:
    for i, l in enumerate(open(path, errors="replace"), 1):
        if narrow_re.search(l):
            bad.append(f"{path}:{i}: narrows a node id: {l.strip()[:100]}")

if bad:
    print("check-node-id-width: FAIL -- node ids are BIGINT (see the header):")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-node-id-width: PASS ({len(files)} SQL files, {len(srcs) - len(files)} C files)")
EOF
