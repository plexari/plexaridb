#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-null-writes.sh -- a top-level property set to null is removed,
# never stored as a JSON null, on every Cypher and APOC write.  The SQL
# storage API (pdb_create_node, pdb_create_edge, pdb_update_node, the bulk
# importers) stores the JSON it is given and is not held here.
#
# THE CLASS
#
# Every write path that sets properties decides what a null value does, and
# each must decide the same way as plain SET:
# - A MERGE's ON CREATE / ON MATCH SET n += {k: null} or SET n = {k: null}
#   that builds its own UPDATE without the null strip stores k: null, so
#   keys(n) lists a key that plain SET removes.
# - An apoc.atomic.* call must remove the key, not store null, when the
#   operation yields null.
# - A write that merges a client's JSON in as given stores its nulls.
# - Stripping nulls at every depth (jsonb_strip_nulls over the stored
#   properties) deletes nulls inside map-valued properties the write never
#   named.  A null inside a map value is data.
#
# WHAT IT FLAGS
#
#  1. the helpers losing their null handling:
#     - props_write_expr (cypher_exec_mutate.c): SET n.k = null removes k,
#       += removes the map's null-valued keys, = keeps none;
#     - prop_value_is_null: SQL NULL and the JSON null scalar;
#     - strip_null_properties_keys (cypher_exec.c): top-level nulls only;
#     - apoc__crm_apply_props: a null value removes the key;
#     - apoc__crm_strip_nulls_top.
#  2. a properties assignment in any SQL literal under src/query (adjacent
#     literals joined, anywhere in a SET list, every C file on disk) whose
#     value is not props_write_expr's.  The literal ends at "properties = "
#     and props_write_expr (or set_path_expr) follows; or the value is "%s"
#     taken from a StringInfo one of them wrote; or it is a REMOVE
#     ("properties - %s", or remove_path_expr after the literal, which
#     only removes).
#  3. property-expression fragments outside props_write_expr:
#     jsonb_strip_nulls, "|| %s::jsonb", "- %s::text", a jsonb_set over
#     properties, and a value compared with "null" as text.  The one
#     exception is the nested SET n.a.b = v chain, nested_set_expr, which
#     set_path_expr reaches only for a path deeper than one key.
#  4. a CREATE or MERGE map evaluated and not passed to
#     strip_null_properties (CREATE) or merge_refuse_null_properties
#     (MERGE).  merge_lock_rows evaluates maps for lock keys only; it is
#     exempt while it writes nothing.
#  5. the APOC writers (sql/extension/023_apoc_create_merge_procs.sql and
#     026_apoc_cypher_atomic_procs.sql): a properties UPDATE
#     not through apoc__crm_apply_props, and an apoc__crm_insert_node /
#     apoc__crm_insert_edge map not through apoc__crm_strip_nulls_top or
#     apoc__crm_apply_props.  apoc__graph_copy_edge, and the refactor
#     procedures of sql/extension/024, only move values already stored.
#
# The Bolt server (bolt/) writes nothing itself: every graph write it
# carries is a Cypher statement passed to pdb_cypher_bolt, so the Cypher
# write paths above hold it.  There is no other server-side writer.
#
# test/sql/plexaridb_cypher_replace_props.sql ("A top-level property set
# to null is removed on every write path") runs each Cypher and APOC path,
# nodes and relationships, including a parameter map whose nested null is
# kept and a relationship's += from a parameter.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re

# Comments out, string and character literals kept as written.
TOKEN = re.compile(r'"(?:\\.|[^"\\\n])*"|\'(?:\\.|[^\'\\\n])*\'|/\*.*?\*/|//[^\n]*', re.S)

def strip(src):
    def keep(m):
        tok = m.group(0)
        if tok.startswith("/*"):
            return "\n" * tok.count("\n")
        return "" if tok.startswith("//") else tok
    return TOKEN.sub(keep, src)

STR = re.compile(r"'(?:\\.|[^'\\\n])*'|\"((?:\\.|[^\"\\\n])*)\"")

def literals(t):
    """Each run of adjacent string literals, joined: (start, end, text)."""
    out = []
    for m in STR.finditer(t):
        if m.group(1) is None:
            continue  # a character literal
        if out and t[out[-1][1]:m.start()].strip() == "":
            out[-1] = (out[-1][0], m.end(), out[-1][2] + m.group(1))
        else:
            out.append((m.start(), m.end(), m.group(1)))
    return out

# A properties assignment in an UPDATE's SET list, wherever it stands.
ASSIGN = re.compile(r"(?:\bSET\s+|,\s*)properties\s*=\s*")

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
        out[m.group(1)] = (m.end(), t[m.end():i])
    return out

def sources(root):
    """Every C file under root on disk, tracked or not."""
    return sorted(glob.glob(root + "/**/*.c", recursive=True))

def owner(fns, pos):
    return next((n for n, (s, bd) in fns.items() if s <= pos < s + len(bd)), "?")

MUT = "src/query/cypher/cypher_exec_mutate.c"
EXEC = "src/query/cypher/cypher_exec.c"
bad = []

mut = strip(open(MUT, encoding="utf-8").read())
mf = functions(mut)
ef = functions(strip(open(EXEC, encoding="utf-8").read()))

def body(table, name, where):
    if name not in table:
        bad.append(f"{where}: {name} is gone")
        return ""
    return table[name][1]

# 1. the helpers
b = body(mf, "props_write_expr", MUT)
for pat, what in [
        (r"prop_value_is_null\(\s*value\s*\)", "SET n.k decides null through prop_value_is_null"),
        (r"- %s::text", "SET n.k = null removes the key"),
        (r"strip_null_properties_keys\(", "a map's nulls are taken out by strip_null_properties_keys"),
        (r"PROPS_MERGE\s*\?\s*&null_keys", "+= collects the map's null-valued keys"),
        (r" - ARRAY\[", "+= removes the null-valued keys from the stored properties")]:
    if b and not re.search(pat, b):
        bad.append(f"{MUT}: props_write_expr: {what} (/{pat}/ not found)")
b = body(mf, "set_path_expr", MUT)
if b and not (re.search(r"depth\s*==\s*1\s*\)\s*props_write_expr\(\s*out\s*,\s*PROPS_SET_KEY", b)
              and re.search(r"else\s+nested_set_expr\(", b)):
    bad.append(f"{MUT}: set_path_expr must send one key to props_write_expr and only a "
               "nested path to nested_set_expr")
b = body(mf, "remove_path_expr", MUT)
if b and (not re.search(r'"%s - %s"', b) or not re.search(r'"%s #- %s"', b)
          or re.search(r"jsonb_set|\|\||jsonb_build", b)):
    bad.append(f"{MUT}: remove_path_expr must only remove: '- key' or '#- path'")
b = body(mf, "prop_value_is_null", MUT)
if b and not (re.search(r"DatumGetPointer\(\s*value\s*\)\s*==\s*NULL", b) and "jbvNull" in b):
    bad.append(f"{MUT}: prop_value_is_null must treat SQL NULL and the JSON null scalar as null")
b = body(ef, "strip_null_properties_keys", EXEC)
if b and not (b.count("jbvNull") >= 2 and "lappend(*null_keys" in b):
    bad.append(f"{EXEC}: strip_null_properties_keys must drop top-level nulls and report their keys")
if "jsonb_strip_nulls" in b:
    bad.append(f"{EXEC}: strip_null_properties_keys must strip the top level only")

# 2. every Cypher properties UPDATE in src/query builds its value with the helper
for path in sources("src/query"):
    t = strip(open(path, encoding="utf-8").read())
    fns = functions(t)
    for start, end, text in literals(t):
        for m in ASSIGN.finditer(text):
            rest = text[m.end():]
            line = t.count("\n", 0, start) + 1
            fn = owner(fns, start)
            fbody = fns.get(fn, (0, ""))[1]
            if rest.strip() == "":
                after = t[end:]
                after = after[after.index(";") + 1:].lstrip()
                if not after.startswith(("props_write_expr(", "set_path_expr(",
                                         "remove_path_expr(")):
                    bad.append(f"{path}:{line}: {fn}: the properties UPDATE must take its value "
                               "from props_write_expr or set_path_expr (or a REMOVE's from "
                               "remove_path_expr) "
                               "right after the literal")
            elif rest.startswith("%s"):
                arg = re.match(r"\s*,\s*([A-Za-z_]\w*)\.data\b", t[end:])
                if not arg or not re.search(r"(?:props_write_expr|set_path_expr)\(\s*&"
                                            + arg.group(1) + r"\b", fbody):
                    bad.append(f"{path}:{line}: {fn}: SET properties = %s takes a value "
                               "props_write_expr did not build")
            elif rest.startswith("properties - %s"):
                pass  # REMOVE: it only takes keys away
            else:
                bad.append(f"{path}:{line}: {fn}: properties written as '{rest.strip()[:60]}' -- "
                           "build the value with props_write_expr")

# 3. fragments of a properties expression outside the helper
FRAG = [(r"jsonb_strip_nulls", "jsonb_strip_nulls strips at every depth"),
        (r"\|\| %s::jsonb", "a map merged in by hand"),
        (r"- %s::text", "a key removed by hand"),
        (r"jsonb_set\(COALESCE\(properties", "a property set by hand")]
for path in sources("src/query"):
    t = strip(open(path, encoding="utf-8").read())
    fns = functions(t)
    for pat, what in FRAG:
        for m in re.finditer(pat, t):
            fn = owner(fns, m.start())
            if fn == "props_write_expr":
                continue
            if pat.startswith("jsonb_set") and fn == "nested_set_expr":
                continue  # the nested SET n.a.b chain: a null there is data
            line = t.count("\n", 0, m.start()) + 1
            bad.append(f"{path}:{line}: {fn}: {what} -- props_write_expr builds property values")
for m in re.finditer(r'strcmp\(\s*\w+\s*,\s*"null"\s*\)', mut):
    line = mut.count("\n", 0, m.start()) + 1
    bad.append(f"{MUT}:{line}: a value compared with \"null\" as text -- prop_value_is_null decides")

# 4. CREATE and MERGE maps
LOCK_ONLY = {"merge_lock_rows"}
for fn, (s, bd) in mf.items():
    for m in re.finditer(r"(\w+)\s*=\s*cypher_eval_expr\(\s*\w+->(?:rel_)?properties", bd):
        var = m.group(1)
        if fn in LOCK_ONLY:
            if re.search(r"SPI_execute|INSERT INTO|UPDATE pdb_", bd):
                bad.append(f"{MUT}: {fn} evaluates maps for lock keys only and must write nothing")
            continue
        if not re.search(r"(strip_null_properties|merge_refuse_null_properties)\(\s*" + var + r"\b",
                         bd[m.end():]):
            line = mut.count("\n", 0, s + m.start()) + 1
            bad.append(f"{MUT}:{line}: {fn}: the map in {var} must pass strip_null_properties "
                       "(CREATE) or merge_refuse_null_properties (MERGE)")

# 1 (SQL) and 5. the APOC writers
SQLS = {"023": "sql/extension/023_apoc_create_merge_procs.sql",
        "026": "sql/extension/026_apoc_cypher_atomic_procs.sql"}
sql = {k: open(p, encoding="utf-8").read() for k, p in SQLS.items()}
# copies a relationship with its stored properties (or a merge of stored
# ones, from 024's refactor procedures): it moves values, never takes one
COPY_ONLY = {"apoc__graph_copy_edge"}

def sql_fn(text, name):
    m = re.search(r"CREATE OR REPLACE FUNCTION " + name + r"\((.*?)\$\$ LANGUAGE", text, re.S)
    return m.group(1) if m else None

f = sql_fn(sql["023"], "apoc__crm_apply_props")
if f is None or not re.search(r"jsonb_typeof\(v\) = 'null' THEN\s+res := res - k", f):
    bad.append(f"{SQLS['023']}: apoc__crm_apply_props must remove a key whose value is null")
f = sql_fn(sql["023"], "apoc__crm_strip_nulls_top")
if f is None or "jsonb_typeof(value) <> 'null'" not in f:
    bad.append(f"{SQLS['023']}: apoc__crm_strip_nulls_top must drop null-valued entries")
for k, text in sql.items():
    for m in re.finditer(r"SET properties = (\S+)", text):
        if not m.group(1).startswith("apoc__crm_apply_props("):
            line = text.count("\n", 0, m.start()) + 1
            bad.append(f"{SQLS[k]}:{line}: a properties UPDATE not through apoc__crm_apply_props")
    for m in re.finditer(r"(?::=|PERFORM)\s*apoc__crm_insert_(?:node|edge)\(([^;]*?)\);", text, re.S):
        args = m.group(1)
        if re.search(r"apoc__crm_(strip_nulls_top|apply_props)\(", args):
            continue
        heads = [h for h in re.finditer(r"CREATE OR REPLACE FUNCTION (\w+)\(", text[:m.start()])]
        owner = heads[-1].group(1) if heads else "?"
        if owner in COPY_ONLY and re.search(r"\be\.properties\b", args):
            continue
        line = text.count("\n", 0, m.start()) + 1
        bad.append(f"{SQLS[k]}:{line}: {owner}: an insert's map not through "
                   "apoc__crm_strip_nulls_top or apoc__crm_apply_props")

if bad:
    print("check-null-writes: a write can store a top-level null property:")
    for b in bad:
        print("  " + b)
    raise SystemExit(1)
print("OK -- every property write removes a top-level null through one helper "
      "(props_write_expr, strip_null_properties, apoc__crm_apply_props)")
PY
