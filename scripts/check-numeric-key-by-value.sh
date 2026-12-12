#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-numeric-key-by-value.sh -- a key lookup reads a number by its value.
#
# THE CLASS
#
# A Cypher float keeps its fraction digit, so 42.0 reaches the executor as
# a numeric of scale 1.  A key lookup that read the number through its
# text (numeric_out, then strtoll) took "42.0" for no integer and
# declined, though 42.0 = 42 is true: the store's pairs, a topology
# graph's source key, a uniqueness constraint's keys and the id probe all
# stopped serving a query that wrote its key as a float.  The answer was
# right (the scan ran instead); the lookup was lost.
#
# WHAT IT CHECKS
#
# In the Cypher executor (src/query/cypher/*.c), a function that calls a
# key lookup -- scan_pairs_ids, scan_pairs_try, pdb_external_key_ids,
# pdb_graph_constraints_key_nodes(_each) or pdb_hot_id_probe_resolve --
# does not call numeric_out: it reads a number through
# cypher_numeric_exact_int64 (by value) or cypher_literal_exact_int64.
# inline_map_id_value, which reads the id probe's value, calls
# cypher_numeric_exact_int64.  Comments are not read as calls.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, subprocess, sys

LOOKUPS = re.compile(r'\b(scan_pairs_ids|scan_pairs_try|pdb_external_key_ids|'
                     r'pdb_graph_constraints_key_nodes(_each)?|pdb_hot_id_probe_resolve)\(')
REQUIRED = {"inline_map_id_value": "cypher_numeric_exact_int64("}

def strip_comments(text):
    text = re.sub(r'/\*.*?\*/', lambda m: re.sub(r'[^\n]', ' ', m.group(0)), text, flags=re.S)
    return re.sub(r'//[^\n]*', '', text)

files = subprocess.check_output(['git', 'ls-files', 'src/query/cypher/*.c'], text=True).split()
bad, found = [], set()
for f in files:
    text = strip_comments(open(f, errors='replace').read())
    # A function body runs from its name at column 0 to the next one.
    starts = [(m.start(), m.group(1)) for m in
              re.finditer(r'^([A-Za-z_][A-Za-z0-9_]*)\([^;]*?\)\s*\{', text, flags=re.M | re.S)]
    for i, (pos, name) in enumerate(starts):
        body = text[pos:starts[i + 1][0] if i + 1 < len(starts) else len(text)]
        calls_lookup = LOOKUPS.search(body[len(name):]) is not None
        if calls_lookup and 'numeric_out' in body:
            bad.append(f"{f}: {name} calls a key lookup and reads a number through numeric_out")
        if name in REQUIRED:
            found.add(name)
            if REQUIRED[name] not in body:
                bad.append(f"{f}: {name} does not read its number through {REQUIRED[name][:-1]}")
for name in REQUIRED:
    if name not in found:
        bad.append(f"{name} not found under src/query/cypher; update this check")
if bad:
    print("check-numeric-key-by-value: a key lookup must read a number by its value (42.0 is 42):")
    for b in bad:
        print("  " + b)
    print("Read it with cypher_numeric_exact_int64 (a JSONB number) or cypher_literal_exact_int64 (a literal).")
    sys.exit(1)
print("check-numeric-key-by-value: every key lookup reads its number by value")
PY
