#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-stripe-bounds.sh -- a transaction's striped locks stay bounded.
#
# THE CLASS
#
# A node, edge or MERGE write locks a stripe of its id or pattern, an
# advisory lock kept to the transaction's end, one shared lock-table entry
# a stripe.  Transactions that never wait on each other -- in different
# databases, or in compatible modes -- keep their sets side by side, so a
# family's stripe count is what one bulk write costs the lock table.
# With thousands of stripes a family, a few bulk deletes held open
# together fill the table at PostgreSQL's defaults ("out of shared
# memory").  A family sized in its own file, or a stripe taken modulo a
# literal, raises the cost unseen.
#
# THE RULE
#
# 1. The families' sizes are defined in src/include/plexaridb.h only
#    (PDB_NODE_LOCK_STRIPES, PDB_EDGE_LOCK_STRIPES, PDB_MERGE_LOCK_STRIPES),
#    each a literal at most PDB_STRIPE_BOUND, itself at most 256.
# 2. No C file under src/ defines a *_LOCK_STRIPES of its own, and each
#    family's owner takes its stripe modulo the header's name: graph_tam.c
#    for nodes and edges, cypher_merge_lock.c for MERGE.
# 3. The start's lock-table warning counts the node and edge families
#    (PDB_BULK_WRITER_LOCKS from the header's names) and is called in the
#    preload block of _PG_init.
#
# The regress test plexaridb_graph_tam_skeleton (every write kind holds at
# most 256 of a family) and test/tap/t/056_bulk_write_lock_table.pl (eight
# bulk deletes side by side at the default settings) hold the bound's
# behaviour.  scripts/check-rule-teeth.sh mutates each
# item.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

def strip_c(text):
    text = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), text, flags=re.S)
    return re.sub(r"//[^\n]*", "", text)

bad = []
HDR = "src/include/plexaridb.h"
hdr = strip_c(open(HDR).read())

def define(name):
    m = re.search(r"#define\s+" + name + r"\s+(.+)", hdr)
    return m.group(1).strip() if m else None

bound = define("PDB_STRIPE_BOUND")
if bound is None or not bound.isdigit() or int(bound) > 256:
    bad.append(f"{HDR}: PDB_STRIPE_BOUND must be a literal at most 256 (is {bound})")
    bound = "256"
for fam in ("PDB_NODE_LOCK_STRIPES", "PDB_EDGE_LOCK_STRIPES", "PDB_MERGE_LOCK_STRIPES"):
    v = define(fam)
    if v is None:
        bad.append(f"{HDR}: {fam} is not defined there")
    elif not v.isdigit() or int(v) > int(bound) or int(v) < 1:
        bad.append(f"{HDR}: {fam} is {v}; a family holds at most PDB_STRIPE_BOUND ({bound}) "
                   "lock-table entries a transaction")

# 2. one definition, and the owners stripe by it
for path in sorted(glob.glob("src/**/*.c", recursive=True)):
    code = strip_c(open(path).read())
    m = re.search(r"#define\s+(PDB_\w*_LOCK_STRIPES)\b", code)
    if m:
        bad.append(f"{path}: defines {m.group(1)}; the stripe families are sized in {HDR}")
OWNERS = {
    "src/engine/tam/graph_tam.c": ("PDB_NODE_LOCK_STRIPES", "PDB_EDGE_LOCK_STRIPES"),
    "src/query/cypher/cypher_merge_lock.c": ("PDB_MERGE_LOCK_STRIPES",),
}
for path, fams in OWNERS.items():
    code = strip_c(open(path).read())
    for fam in fams:
        if not re.search(r"%\s*" + fam + r"\b", code):
            bad.append(f"{path}: takes no stripe modulo {fam}")
    # Any modulus by a literal of a stripe family's order is a stripe count
    # (a word of a stripe bitmap, % 64, is not): none of these files has
    # another.
    for m in re.finditer(r"%\s*(\d+)\b", code):
        if int(m.group(1)) >= 128:
            line = code.count("\n", 0, m.start()) + 1
            bad.append(f"{path}:{line}: a stripe taken modulo the literal {m.group(1)}, not the header's size")

# 3. the start's warning
w = define("PDB_BULK_WRITER_LOCKS") or ""
if "PDB_NODE_LOCK_STRIPES" not in w or "PDB_EDGE_LOCK_STRIPES" not in w:
    bad.append(f"{HDR}: PDB_BULK_WRITER_LOCKS must count PDB_NODE_LOCK_STRIPES and PDB_EDGE_LOCK_STRIPES")
INIT = "src/runtime/init/plexaridb_init.c"
init = strip_c(open(INIT).read())
fn = re.search(r"\npdb_lock_table_check\(void\)\s*\{(.*?)\n\}", init, re.S)
if not fn or "PDB_BULK_WRITER_LOCKS" not in fn.group(1) or "max_locks_per_xact" not in fn.group(1) \
        or "max_locks_per_transaction" not in fn.group(1):
    bad.append(f"{INIT}: pdb_lock_table_check must weigh max_locks_per_xact against "
               "PDB_BULK_WRITER_LOCKS and name max_locks_per_transaction")
pg = re.search(r"\n_PG_init\(void\)\s*\{(.*?)\n\}", init, re.S)
if not pg or not re.search(r"if \(process_shared_preload_libraries_in_progress\)\s*\{\s*pdb_lock_table_check\(\);",
                           pg.group(1)):
    bad.append(f"{INIT}: _PG_init does not call pdb_lock_table_check() in its preload block")

if bad:
    print("check-stripe-bounds: a transaction's striped locks are not held to the bound:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-stripe-bounds: OK (node, edge and MERGE stripes at most "
      f"{bound}; the start warns below {define('PDB_BULK_WRITERS')} bulk writers)")
PY
