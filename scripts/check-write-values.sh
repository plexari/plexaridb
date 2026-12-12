#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-write-values.sh — a write checks the type of the value it writes
# and of the target it writes to.
#
# THE CLASS
#
# A write that takes its value unchecked stores what Cypher refuses.
# SET n = 'x', SET n += null and SET n += 5 would store a string or an
# array as the node's properties, and every later read of the node would
# be wrong.  SET n.p = m with m a node, a relationship or a path would
# store a map carrying the builders' keys, read back as if it were the
# entity -- through SET, CREATE and MERGE property maps, MERGE's actions
# and the APOC setters alike.  And a site that skips a value with no `_id`
# silently makes DELETE of a path, of a list in a variable, of a number or
# a map, and SET or REMOVE on a map or a number, do nothing and say
# nothing.
#
# WHAT IT FLAGS
#
#  1. the checks themselves going away or weakening: write_prop_value_check
#     (no node, relationship or path at any depth, known by the builders'
#     shape, so a nested map that merely names `_id` stays data; SET n.p's
#     refusal of a list holding maps or lists), write_props_map (an object only, no path, null raising),
#     write_props_check (a map, each entry through the value check),
#     write_target (null a no-op, a value with no id raising),
#     delete_targets (a path and a list taken apart, anything else
#     raising);
#  2. a property map written without the value check: every
#     pdb_reject_reserved_keys in cypher_exec_mutate.c is followed by
#     write_props_check of the same map, every SET n = / += right side goes
#     through write_props_map first, and MERGE's relationship map is
#     checked;
#  3. a SET n.p value not checked, or the list-of-maps refusal written
#     again outside write_prop_value_check;
#  4. an `_id` read in cypher_exec_mutate.c whose missing id skips the row
#     (continue, return, or the row passed on) -- the silent skip;
#  5. exec_delete reading an `_id` itself instead of delete_targets;
#  6. an APOC writer (apoc__crm_insert_node, apoc__crm_insert_edge,
#     apoc__crm_apply_props) not calling apoc__crm_check_props, or that
#     check losing its entity test.
# test/sql/plexaridb_cypher_delete_set.sql ("A write checks the type of the
# value it writes and of its target") runs each form.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

def strip(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

def functions(t):
    out = {}
    for m in re.finditer(r"^([a-z_][a-z0-9_]*)\(([^;{]*?)\)\s*\{", t, re.M):
        depth, i = 0, m.end() - 1
        while i < len(t):
            if t[i] == "{":
                depth += 1
            elif t[i] == "}":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        out[m.group(1)] = t[m.end():i]
    return out

MUT = "src/query/cypher/cypher_exec_mutate.c"
APOC = "sql/extension/023_apoc_create_merge_procs.sql"
bad = []
mf = functions(strip(open(MUT, encoding="utf-8").read()))

def body(name):
    if name not in mf:
        bad.append(f"{MUT}: {name} is gone")
        return ""
    return mf[name]

def need(name, pat, what):
    b = body(name)
    if b and not re.search(pat, b, re.S):
        bad.append(f"{MUT}: {name}: {what}")

# 1. the checks
need("write_prop_value_check", r"write_value_holds_entity\s*\(\s*jb\s*\)\s*\)\s*ereport\s*\(\s*ERROR[^;]*ERRCODE_DATATYPE_MISMATCH",
     "a node, a relationship or a path in a property value no longer raises 42804")
need("write_prop_value_check", r"list_rule\s*&&\s*JB_ROOT_IS_ARRAY.*?jbvObject\s*\|\|\s*elem\.type\s*==\s*jbvArray.*?ereport\s*\(\s*ERROR",
     "a list holding maps or lists is no longer refused for SET n.p (Set1 [10])")
need("write_value_holds_entity", r"write_value_holds_entity\s*\(\s*JsonbValueToJsonb\s*\(\s*&v\s*\)\s*\)\s*\)\s*return\s+true",
     "it no longer descends into nested values")
need("write_value_holds_entity", r"return\s*\(\s*has_id\s*&&\s*has_labels\s*\)\s*\|\|\s*"
                                 r"\(\s*has_id\s*&&\s*has_type\s*&&\s*has_start\s*&&\s*has_end\s*\)\s*\|\|\s*has_path",
     "it no longer knows a node, a relationship and a path by the builders' shape")
need("write_props_map", r"^\s*if\s*\(\s*DatumGetPointer\s*\(\s*v\s*\)\s*!=\s*NULL\s*&&\s*JB_ROOT_IS_OBJECT.*?"
                         r"\"_path\"[^;]*==\s*NULL\s*\)\s*return\s*;\s*ereport\s*\(\s*ERROR[^;]*ERRCODE_DATATYPE_MISMATCH",
     "SET n = / += no longer takes an object only (null, a scalar, a list or a path raises)")
if body("write_props_map").count("return") != 1:
    bad.append(f"{MUT}: write_props_map returns other than from its object test")
need("write_props_check", r"write_props_map\s*\(\s*props\s*,.*?write_prop_value_check\s*\(",
     "a property map's entries no longer go through the value check")
need("write_target", r"cypher_row_binding\s*\(\s*row\s*,\s*slot\s*,\s*true\s*\)\s*!=\s*CYPHER_BINDING_VALUE\s*\)\s*return\s+false"
                     r".*?==\s*NULL\s*\)\s*ereport\s*\(\s*ERROR[^;]*ERRCODE_DATATYPE_MISMATCH",
     "a null target is no longer a no-op, or one with no id no longer raises")
need("delete_targets", r"JB_ROOT_IS_ARRAY.*?delete_targets\s*\(", "a list is no longer taken apart")
need("delete_targets", r"\"_path\".*?delete_targets\s*\(\s*path", "a path is no longer taken apart")
need("delete_targets", r"\}\s*ereport\s*\(\s*ERROR[^;]*ERRCODE_DATATYPE_MISMATCH.*?\)\s*\)\s*;\s*$",
     "a value that is no node, relationship or path no longer raises (the raise ends the function)")

# 2. property maps
for name, b in mf.items():
    for m in re.finditer(r"pdb_reject_reserved_keys\s*\(\s*(\w+)\s*,", b):
        var = m.group(1)
        if not re.search(r"write_props_check\s*\(\s*" + re.escape(var) + r"\s*,", b[m.end():]):
            bad.append(f"{MUT}: {name} writes the property map `{var}` without "
                       f"write_props_check after its reserved-key check")
    for m in re.finditer(r"pdb_reject_reserved_keys\s*\(\s*(\w+)\s*,\s*\"SET\"", b):
        var = m.group(1)
        if not re.search(r"write_props_map\s*\(\s*" + re.escape(var) + r"\s*,", b[:m.start()]):
            bad.append(f"{MUT}: {name} takes SET's right side `{var}` without write_props_map "
                       f"(a scalar, a list, a path or null would be stored as the properties)")
if not any(re.search(r"rel_props_datum\s*=\s*cypher_eval_expr\s*\(\s*mn->rel_properties.*?"
                     r"write_props_check\s*\(\s*rel_props_datum", b, re.S) for b in mf.values()):
    bad.append(f"{MUT}: MERGE's relationship property map is written without write_props_check")

# 3. SET n.p values, one list-of-maps check
need("exec_set_property_rows", r"write_prop_value_check\s*\(\s*fp_val\s*,[^;]*,\s*true\s*\)\s*;",
     "the fast path's SET n.p value is not checked, with the list rule")
need("exec_set_property_rows", r"write_prop_value_check\s*\(\s*val\s*,[^;]*,\s*true\s*\)\s*;",
     "the per-row SET n.p value is not checked, with the list rule")
need("apply_set_property_inline", r"write_prop_value_check\s*\(\s*val\s*,[^;]*,\s*true\s*\)\s*;",
     "MERGE's inline SET n.p value is not checked, with the list rule")
need("write_props_check", r"write_prop_value_check\s*\([^;]*,\s*false\s*\)\s*;",
     "a property map's entries take the list rule (a list of maps in a map stays data)")
for name, b in mf.items():
    if name != "write_prop_value_check" and re.search(r"array containing maps or lists", b):
        bad.append(f"{MUT}: {name} refuses a list of maps itself; that is write_prop_value_check's")

# 4. no silent skip on a missing id
SKIP = re.compile(r"cypher_jsonb_get_field\s*\([^;]*PDB_KEY_SYS_ID\s*\)\s*;\s*"
                  r"(?:[^;{}]*;\s*)?if\s*\(\s*DatumGetPointer\s*\(\s*\w+\s*\)\s*==\s*NULL\s*\)\s*"
                  r"\{?\s*(?:cypher_rs_add_row\s*\(\s*rs\s*,\s*\w+\s*\)\s*;\s*)?(continue|return)\b")
for name, b in mf.items():
    if SKIP.search(b):
        bad.append(f"{MUT}: {name} skips a value with no id silently; decide its target with "
                   f"write_target (or delete_targets), which raises")

# 5. DELETE
dl = body("exec_delete")
if dl and (not re.search(r"delete_targets\s*\(\s*cypher_eval_expr\s*\(\s*del->exprs\[j\]", dl)
           or re.search(r"PDB_KEY_SYS_ID", dl)):
    bad.append(f"{MUT}: exec_delete does not take its targets from delete_targets (a path, "
               f"a list and a non-entity would be skipped)")

# 6. APOC
apoc = open(APOC, encoding="utf-8").read()
m = re.search(r"CREATE OR REPLACE FUNCTION apoc__crm_check_props\(p_props jsonb\)(.*?)\$\$ LANGUAGE", apoc, re.S)
if m is None:
    bad.append(f"{APOC}: apoc__crm_check_props is gone")
else:
    cp = m.group(1)
    if not (re.search(r'exists\(@\."_id"\)\s*&&\s*exists\(@\."_labels"\)', cp) and
            re.search(r'exists\(@\."_id"\)\s*&&\s*exists\(@\."_type"\)\s*&&\s*exists\(@\."_start"\)\s*&&\s*exists\(@\."_end"\)', cp) and
            re.search(r'@\."_path"\.type\(\)\s*==\s*"array"', cp) and
            re.search(r"strict \$\.\*\*", cp) and "datatype_mismatch" in cp):
        bad.append(f"{APOC}: apoc__crm_check_props no longer refuses a node, a relationship "
                   f"or a path at any depth, by the builders' shape, with 42804")
for fn in ("apoc__crm_insert_node", "apoc__crm_insert_edge", "apoc__crm_apply_props"):
    m = re.search(r"CREATE OR REPLACE FUNCTION " + fn + r"\((.*?)\$\$ LANGUAGE", apoc, re.S)
    if m is None or "PERFORM apoc__crm_check_props(" not in m.group(1):
        bad.append(f"{APOC}: {fn} writes properties without apoc__crm_check_props")

if bad:
    print("check-write-values: a write could store a value of the wrong type, or skip a target:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-write-values: OK -- every property write checks its value, SET n = / += take a "
      "map, every target is a node, a relationship or a no-op null, DELETE takes paths and lists apart")
PY
