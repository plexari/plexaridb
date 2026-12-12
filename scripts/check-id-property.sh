#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-id-property.sh -- a property named id is never read as the node id.
#
# THE CLASS
#
# `{id: N}` in a pattern and `n.id` are the node's id PROPERTY; id(n) is its
# node id.  Any place that takes N as a node id answers the wrong node: a
# scan that emits `node_id = N OR properties @> {"id": N}`, an anchor that
# puts N among the probe's node ids, an aggregate tier that walks from node
# N, a sort tiebreak or a group key that reads the node id for n.id.  Then
# `MATCH (x:L {id: 6})` answers the node whose property is 6 AND the node
# whose node id is 6, and a SET through it writes both.
#
# WHAT IT CHECKS
#
#   1. cypher_exec_helpers.c: the inline-map emission writes a node id only
#      from the probe's resolved ids (no `node_id = %ld`, no literal in the
#      list); an inline map's id is read only by inline_map_id_value, which
#      takes an integral value whole: it hands the number to
#      cypher_numeric_exact_int64, which reads it at its least scale
#      (numeric_normalize) and accepts it only if the whole text parses as
#      a 64-bit integer, so 7 and 7.0 are id 7 and 7.5 is no id.
#   2. Every read of an inline map's `id` in the executor goes through
#      inline_map_id_value: no cypher_jsonb_get_field_int64 / _field on
#      "id", no hand-made "id" key lookup.
#   3. exec_scan_nodes' anchor list holds only the probe's ids; the
#      aggregate-tree and hub tiers start from id() or scan_inline_id_node,
#      and from id() only on a scan with no label (scan_names_a_label): the
#      walk tests nothing about its start node.
#   4. A sort or group on n.id reads the property: only _id maps to
#      node_id, and no COALESCE falls back from the property to the node id.
#   5. test/fastpath/gen.py draws persons whose id property is another
#      person's node id (ID_COLLISIONS), so the differential sees the case.
#
# The permanent sweep is the section of test/sql/plexaridb_node_props.sql
# that opens "{id: N} is the PROPERTY id": every form, every switch,
# property ids that collide with node ids.  Exit 0 when clean, 1 otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# A directory as the first argument is the tree to check (the rule-teeth
# harness passes its mutated copy that way); otherwise the arguments name
# the files, defaulting to this checkout's.
if [ $# -ge 1 ] && [ -d "$1" ]; then
    cd "$1" && shift
fi

HE="${1:-src/query/cypher/cypher_exec_helpers.c}"
EX="${2:-src/query/cypher/cypher_exec.c}"
TR="${3:-src/query/cypher/cypher_exec_traverse.c}"
AG="${4:-src/query/cypher/cypher_exec_agg.c}"
GEN="${5:-test/fastpath/gen.py}"

python3 - "$HE" "$EX" "$TR" "$AG" "$GEN" <<'PY'
import re, sys

HE, EX, TR, AG, GEN = sys.argv[1:6]
bad = []

def load(path):
    raw = open(path, encoding="utf-8").read()
    return re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)),
                  raw, flags=re.S)

def body(code, name):
    for m in re.finditer(r"^" + re.escape(name) + r"\(", code, re.M):
        brace = code.find("{", m.end())
        semi = code.find(";", m.end())
        if brace >= 0 and (semi < 0 or brace < semi):
            break
    else:
        return ""
    i = code.index("{", m.end())
    depth = 0
    for j in range(i, len(code)):
        if code[j] == "{":
            depth += 1
        elif code[j] == "}":
            depth -= 1
            if depth == 0:
                return code[i:j + 1]
    return ""

he, ex, tr, ag = load(HE), load(EX), load(TR), load(AG)

# ---- 1. the emission and the one reader -----------------------------------
em = body(he, "append_jsonb_inline_filter_ex")
if not em:
    bad.append(f"{HE}: append_jsonb_inline_filter_ex not found")
else:
    if re.search(r"node_id\s*=\s*%l", em):
        bad.append(f"{HE}: the inline-map emission writes `node_id = <value>` -- "
                   f"the map's id is a property, never the node id")
    if re.search(r"node_id IN \(%l", em):
        bad.append(f"{HE}: the inline-map emission puts the map's value in the node id list")
    if "resolved_ids[ri]" not in em:
        bad.append(f"{HE}: the inline-map emission does not take its node ids from the probe")
rd = body(he, "inline_map_id_value")
ex = body(he, "cypher_numeric_exact_int64")
if not rd or not re.search(r"return\s+cypher_numeric_exact_int64\s*\(\s*v->val\.numeric\s*,\s*out\s*\)", rd) \
   or not ex or "numeric_normalize" not in ex or "strtoll" not in ex \
   or not re.search(r"\*end\s*==\s*'\\0'", ex):
    bad.append(f"{HE}: inline_map_id_value does not take an integral id whole")

# ---- 2. every read of an inline map's id goes through the one reader -------
for path, code in ((HE, he), (EX, ex), (TR, tr), (AG, ag)):
    for pat, what in [
            (r'cypher_jsonb_get_field_int64\([^;]*?"id"', "cypher_jsonb_get_field_int64 on \"id\""),
            (r'cypher_jsonb_get_field\([^;]*?"id"\)', "cypher_jsonb_get_field on \"id\""),
            (r'val\.string\.val\s*=\s*"id"', "a hand-made \"id\" key lookup")]:
        for m in re.finditer(pat, code):
            if path == HE and body(he, "inline_map_id_value") and \
               he.find(body(he, "inline_map_id_value")) <= m.start() < \
               he.find(body(he, "inline_map_id_value")) + len(body(he, "inline_map_id_value")):
                continue
            line = code.count("\n", 0, m.start()) + 1
            bad.append(f"{path}:{line}: {what} -- read an inline map's id through "
                       f"inline_map_id_value")

# ---- 3. the anchor and the walking tiers -----------------------------------
sn = body(ex, "exec_scan_nodes")
if re.search(r"anchor_ids\[anchor_nids\+\+\]\s*=\s*only_id", sn):
    bad.append(f"{EX}: exec_scan_nodes' anchor puts the map's id in front of the "
               f"probe's node ids")
for fn in ("try_aggregate_tree_pushdown", "try_gai_hub_aggregate_pushdown"):
    b = body(ag, fn)
    if not b:
        bad.append(f"{AG}: {fn} not found")
    elif "scan_inline_id_node(scan, ctx," not in b:
        bad.append(f"{AG}: {fn} does not start from id() or scan_inline_id_node "
                   f"(it would read the map's id as the node)")
    elif not re.search(r"node_id_filter\s*>=\s*0\)\s*\{\s*if \(scan_names_a_label\(scan\)\)\s*return NULL;", b):
        bad.append(f"{AG}: {fn} starts from an id() node on a labelled scan "
                   f"(the walk tests no label: a node of another label would answer)")

# ---- 4. sort and group keys ---------------------------------------------
if re.search(r'strcmp\(pa->prop_name,\s*"id"\)\s*==\s*0\s*\|\|\s*\n?\s*strcmp\(pa->prop_name,\s*PDB_KEY_SYS_ID\)', ex):
    bad.append(f"{EX}: a sort on n.id is emitted as node_id -- only _id is the node id")
for path, code in ((EX, ex), (AG, ag), (TR, tr), (HE, he)):
    if re.search(r"COALESCE\(properties->>'id',\s*node_id", code):
        bad.append(f"{path}: a key on n.id falls back to the node id")

# ---- 5. the differential draws the collision ------------------------------
g = open(GEN, encoding="utf-8").read()
if not re.search(r"^ID_COLLISIONS\s*=\s*[1-9]", g, re.M) or \
   not re.search(r'label == "Person" and nid <= ID_COLLISIONS', g):
    bad.append(f"{GEN}: the generator draws no person whose id property is "
               f"another person's node id (ID_COLLISIONS)")

if bad:
    print("check-id-property: a property named id can be read as the node id:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-id-property: {id: N} and n.id are the property everywhere; only id() and _id are the node id")
PY
