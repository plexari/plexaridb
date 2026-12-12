#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-external-values.sh -- a topology graph's values stay in its source.
#
# A node of a topology graph holds an id, a label and a graph in the store, and
# its values in a source table.  So a reader that looks for such a node's
# value in the store answers null, a wrong answer with no error; and a read
# of the source table on behalf of a caller that did not ask for one can
# copy a source value into pg_statistic or into the store.  Two rules
# guard against both:
#
#   - Every caller of a primitive that reads a node's value out of the store
#     is named below with the reason it is safe.  A new reader fails here
#     until its entry says how it treats a node whose values live in a
#     source table.
#   - A read of the source is opt-in: only the functions named below may ask
#     for one.  Any other caller of the row builders passes PDB_SOURCE_NO,
#     and only the row builders may call the two source reads themselves.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PYEOF'
import re
import subprocess
import sys

# primitive: {caller: why it cannot give a wrong answer for an external node}
READERS = {
    'graph_store_node_props': {
        'pdb_tam_node_row_impl': 'a row builder: pdb_tam_node_external replaces what it read',
        'graph_store_node_props_keys': 'behind pdb_tam_props_reader_node_keys, which sends these nodes to the row builder',
        'gs_node_key_value_under': 'answers an external node before it reads the store',
        'pdb_node_props_read': 'answers an external node before it reads the store',
        'gs_touched_node_value': 'tests a declared column, and none exists on a topology label',
        'graph_store_node_props_jsonb': 'behind pdb_tam_node_version_read, which declines an external node before it reads',
    },
    'graph_store_node_record': {
        'pdb_tam_node_row_impl': 'a row builder',
        'pdb_tam_props_reader_node_keys': 'goes on to the whole reader, a row builder',
        'gs_node_key_value_under': 'answers an external node before it reads the store',
        'graph_store_view_node_col_int64': 'a declared column',
        'gs_touched_node_value': 'a declared column',
        'graph_store_view_node_type_id': 'the label, not a value',
        'gs_node_has_label_under': 'the label, not a value',
        'graph_store_build_pg': 'the build carries the empty container the row holds',
        'pdb_node_props_read': 'answers an external node before it reads the store',
        'graph_store_node_held_as_record': 'whether a record exists, not a value',
        'pdb_tam_node_version_read': 'whether a record exists, not a value; an external node declines',
    },
    'gs_base_node_props': {
        'gs_base_node_whole': 'behind graph_store_node_props',
        'graph_store_node_props_keys': 'behind the keyed reader',
        'gs_node_key_value_under': 'answers an external node before it reads the store',
        'gs_hot_slot_value': 'a declared column',
        'graph_store_build_pg': 'the build carries the empty container the row holds',
        'pdb_graph_store_stage_capacity_selftest': 'a self-test',
        'graph_store_node_props_jsonb': 'behind pdb_tam_node_version_read, which declines an external node before it reads',
    },
    'gs_base_node_whole': {
        'graph_store_node_props': 'the container read above',
        'gs_build_base_container': 'the build',
    },
    'gs_node_key_value_under': {
        'gs_node_key_value': 'the same reader under the active snapshot',
        'gs_pairs_use_base': 'a declared column',
        'gs_touched_eq_hit': 'a declared column, or a uniqueness key of a label no topology graph defines',
    },
    'gs_node_key_value': {
        'graph_store_node_key_jsonb': 'the external answer is inside it',
        'graph_store_node_key_text': 'the external answer is inside it',
        'gs_pairs_use_base': 'a declared column',
        'pdb_csr_topk': 'a declared column',
    },
    'pdb_tam_node_row_impl': {
        'pdb_tam_node_row': 'follows it with pdb_tam_node_external',
        'pdb_tam_node_row_scan': 'follows it with pdb_tam_node_external',
        'pdb_tam_node_row_fetch': 'follows it with pdb_tam_node_external',
        'pdb_tam_node_changed': 'an update, which refused an external node before it; the sync\'s write is not compared',
    },
    'pdb_tam_node_row_staged_impl': {
        'pdb_tam_node_row_staged': 'follows it with pdb_tam_node_external',
    },
    'pdb_external_read': {
        'pdb_tam_node_external': 'the seam',
        'pdb_tam_external_ahead': 'the seam, for a serial scan',
    },
    # Reads the map, not a value, and only narrows: a caller must leave the
    # predicate in place, as that is what decides a row.
    'pdb_external_key_ids': {
        'scan_pairs_ids': 'narrows a scan or a MERGE, and the predicate stays as the check',
    },
}
# The only functions that may name a source read in a call to the row builders.
SOURCE_ASKERS = {
    'PDB_SOURCE_READER': {'pdb_tam_props_reader_node', 'pdb_tam_fetch_node_row', 'pdb_tam_external_node'},
    'PDB_SOURCE_EXECUTION': {'pdb_tam_node_next', 'pdb_tam_node_row_scan', 'pdb_tam_scan_sample_next_tuple',
                             'pdb_tam_index_fetch_tuple', 'pdb_tam_node_label_wanted'},
}

files = subprocess.run(['git', 'ls-files', '--cached', '--others', '--exclude-standard', 'src/*.c'],
                       capture_output=True, text=True, check=True).stdout.split()
found = {p: {} for p in READERS}
asks = {k: {} for k in SOURCE_ASKERS}
for rel in files:
    cur = None
    in_comment = False
    for no, line in enumerate(open(rel, encoding='utf-8', errors='replace'), 1):
        m = re.match(r'^([a-z_][a-z0-9_]*)\(', line)
        if m:
            cur = m.group(1)
        text = line
        if in_comment:
            if '*/' not in text:
                continue
            text = text.split('*/', 1)[1]
            in_comment = False
        text = re.sub(r'/\*.*?\*/', '', text)
        if '/*' in text:
            text = text.split('/*', 1)[0]
            in_comment = True
        for prim in READERS:
            if cur != prim and re.search(r'(?<![A-Za-z0-9_])' + prim + r'\(', text):
                found[prim].setdefault(cur, f'{rel}:{no}')
        for name in SOURCE_ASKERS:
            if re.search(r'(?<![A-Za-z0-9_])' + name + r'(?![A-Za-z0-9_])', text) and '#define' not in text:
                asks[name].setdefault(cur, f'{rel}:{no}')

bad = []
for prim, callers in found.items():
    for caller, where in callers.items():
        if caller not in READERS[prim]:
            bad.append(f'{where}: {caller} reads a node value with {prim}: say how it treats a '
                       'topology graph\'s node, here and in the function')
for prim, known in READERS.items():
    for caller in known:
        if caller not in found[prim]:
            bad.append(f'{caller} no longer calls {prim}: drop it from the list')
for name, callers in asks.items():
    for caller, where in callers.items():
        if caller not in SOURCE_ASKERS[name] and caller != 'pdb_tam_node_external':
            bad.append(f'{where}: {caller} reads the source with {name}: a source read is opt-in')
if bad:
    print('check-external-values: FAIL', file=sys.stderr)
    for b in bad:
        print('  ' + b, file=sys.stderr)
    sys.exit(1)
print(f'check-external-values: OK ({sum(len(v) for v in READERS.values())} value readers named, '
      'source reads opt-in)')
PYEOF
