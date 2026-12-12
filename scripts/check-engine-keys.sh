#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-engine-keys.sh -- a key is listed under exactly the name it is
# stored under: the listers hide the engine's own keys and nothing else,
# and no user write stores one.
#
# THE CLASS
#
# The engine keeps its own keys in an entity's JSONB beside the user's
# properties: the reserved fields (_id, _labels and the rest), the
# executor's markers, and the names the SQL modules manage (_rev, _uuid,
# ...).  A lister that hides every key starting with `_` hides user keys
# too: SET n._x = 5 reads back as n._x = 5, yet keys(n) and properties(n)
# would not list it.  A lister that hides only some engine keys shows the
# rest, as the APOC map functions would show a node's _id and _labels.
# Lists spelled out separately drift apart.  So the engine keys have one
# definition, every lister hides through it, and every user write
# refuses it.
#
# WHAT IT FLAGS
#
#  1. The set losing its one definition: pdb_is_engine_key in
#     src/include/plexaridb.h names the reserved fields, the executor
#     markers and the managed names; pdb_engine_key() (SQL) calls it; no
#     other C array lists the reserved field macros.
#  2. A lister that filters by a leading `_`: a jsonb key's first byte
#     compared with '_' in C (shortest_resolve_targets is the one
#     exemption: it lists nothing, and on such a key it only declines to
#     resolve a shortest-path target early), or NOT LIKE '\_%' on a key
#     in SQL.
#  3. A lister that does not hide through the set: func_keys, func_values,
#     func_properties, the {.*} wildcard, apoc.map.values
#     (pdb_is_engine_key); the Bolt server's property maps (props in
#     bolt/src/values.rs, through is_engine_key, whose names and prefix
#     must be the header's); the SQL export, fingerprint,
#     ontology and cluster listers (pdb_engine_key); the APOC map functions
#     (pdb_entity_user_props).
#  4. A user write that does not refuse the set: the Cypher write paths in
#     cypher_exec_mutate.c (through pdb_reject_engine_key,
#     pdb_reject_engine_keys or reject_engine_target_key, with no check
#     there that refuses only the reserved fields); the APOC writers
#     (apoc__crm_refuse_engine_keys on the create, update and merge maps).
#  5. keys() or values() of a path answering instead of raising an error,
#     and a doubled backtick in a backtick-quoted name not read as one
#     backtick.
#
# test/sql/plexaridb_cypher_functions.sql ("A key is listed under exactly
# the name it is stored under") runs each lister, each refused write, a
# path, the APOC map functions and a doubled-backtick name.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re

TOKEN = re.compile(r'"(?:\\.|[^"\\\n])*"|\'(?:\\.|[^\'\\\n])*\'|/\*.*?\*/|//[^\n]*', re.S)

def strip(src):
    def keep(m):
        tok = m.group(0)
        if tok.startswith("/*"):
            return "\n" * tok.count("\n")
        return "" if tok.startswith("//") else tok
    return TOKEN.sub(keep, src)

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

def owner(fns, pos):
    return next((n for n, (s, bd) in fns.items() if s <= pos < s + len(bd)), "?")

def line(t, pos):
    return t.count("\n", 0, pos) + 1

def read(p):
    return strip(open(p, encoding="utf-8", errors="replace").read())

def sql_fn(text, name):
    m = re.search(r"CREATE OR REPLACE FUNCTION " + name + r"\((.*?)\$\$ LANGUAGE", text, re.S)
    return m.group(1) if m else None

bad = []
HDR = "src/include/plexaridb.h"
hdr = read(HDR)

# 1. one definition
m = re.search(r"pdb_is_engine_key\(const char \*key, int keylen\)\s*\{(.*?)\n\}", hdr, re.S)
if not m:
    bad.append(f"{HDR}: pdb_is_engine_key is gone")
else:
    body = m.group(1)
    for name in ["PDB_KEY_SYS_ID", "PDB_KEY_SYS_LABELS", "PDB_KEY_SYS_TYPE", "PDB_KEY_SYS_START",
                 "PDB_KEY_SYS_END", "PDB_KEY_SYS_STUB", "PDB_KEY_SYS_PATH", '"_neo4j_id"',
                 '"_neo4j_labels"', '"_rev"', '"_updated_at"', '"_uuid"', '"_ttl_expires"',
                 "PDB_KEY_META_PREFIX"]:
        if name not in body:
            bad.append(f"{HDR}: pdb_is_engine_key must name {name}")
EK = "src/engine/storage/engine_keys.c"
pf = functions(read(EK))
if "pdb_is_engine_key(" not in pf.get("pdb_engine_key", (0, ""))[1]:
    bad.append(f"{EK}: pdb_engine_key (SQL) must answer through pdb_is_engine_key")
roots = ["src/query", "src/engine", "src/services", "src/runtime"]
cfiles = sorted(p for r in roots for p in glob.glob(r + "/**/*.c", recursive=True))
for path in cfiles:
    t = read(path)
    for am in re.finditer(r"\[\]\s*=\s*\{([^}]*)\}", t):
        if len(re.findall(r"PDB_KEY_SYS_\w+", am.group(1))) >= 2:
            bad.append(f"{path}:{line(t, am.start())}: {owner(functions(t), am.start())}: "
                       "a second list of the reserved fields -- use pdb_is_engine_key")

# 2. no lister filters by a leading `_`
EXEMPT = {"shortest_resolve_targets"}
for path in cfiles:
    t = read(path)
    fns = None
    for m in re.finditer(r"(?:string\.val|\bkey)\s*\[\s*0\s*\]\s*(?:==|!=)\s*'_'", t):
        fns = fns or functions(t)
        fn = owner(fns, m.start())
        if fn not in EXEMPT:
            bad.append(f"{path}:{line(t, m.start())}: {fn}: a key filtered by a leading `_` -- "
                       "hide exactly the engine's keys (pdb_is_engine_key)")
sqlfiles = sorted(glob.glob("sql/extension/[0-9]*.sql") +
                  glob.glob("sql/modules/**/*.sql", recursive=True))
sqltext = {}
for path in sqlfiles:
    t = re.sub(r"--[^\n]*", "", open(path, encoding="utf-8", errors="replace").read())
    sqltext[path] = t
    for m in re.finditer(r"NOT\s+LIKE\s+E?'\\+_%'", t):
        bad.append(f"{path}:{line(t, m.start())}: a key filtered by NOT LIKE '\\_%' -- use "
                   "NOT pdb_engine_key(key)")

# 3. the listers hide through the set
FUNC = "src/query/cypher/cypher_func.c"
ff = functions(read(FUNC))
for fn in ("func_keys", "func_values", "func_properties"):
    if "pdb_is_engine_key(" not in ff.get(fn, (0, ""))[1]:
        bad.append(f"{FUNC}: {fn} must hide exactly the engine's keys (pdb_is_engine_key)")
ev = ff.get("cypher_eval_function", (0, ""))[1] or read(FUNC)
mv = re.search(r'"apoc\.map\.values"\) == 0\)(.*?)\n    \}\n', ev, re.S)
if not mv or "pdb_is_engine_key(" not in mv.group(1):
    bad.append(f"{FUNC}: apoc.map.values must hide an entity's engine keys")
EXPR = "src/query/cypher/cypher_expr.c"
et = read(EXPR)
wm = re.search(r'strcmp\(entry->key, "\*"\) == 0\)', et)
if not wm or "pdb_is_engine_key(" not in et[wm.end():wm.end() + 2500]:
    bad.append(f"{EXPR}: the {{.*}} wildcard must hide exactly the engine's keys")
# The Bolt server is its own process: its copy of the set must be the
# header's, and every node and relationship property map it writes must
# hide through it.
BOLT = "bolt/src/values.rs"
bt = open(BOLT, encoding="utf-8").read()
hraw = open(HDR, encoding="utf-8").read()
defs = dict(re.findall(r'#define\s+(PDB_KEY_\w+)\s+"([^"]*)"', hraw))
hm = re.search(r"static const char \*const names\[\] = \{(.*?)\};", hraw, re.S)
want = set()
for tok in re.findall(r'(PDB_KEY_\w+|"[^"]*")', hm.group(1) if hm else ""):
    want.add(tok.strip('"') if tok.startswith('"') else defs.get(tok, "?" + tok))
rm = re.search(r"fn is_engine_key\(k: &str\) -> bool \{\s*matches!\(\s*k,(.*?)\)\s*\|\|\s*"
               r'k\.starts_with\("([^"]*)"\)', bt, re.S)
have = set(re.findall(r'"([^"]*)"', rm.group(1))) if rm else set()
if not rm or not want or have != want or rm.group(2) != defs.get("PDB_KEY_META_PREFIX"):
    bad.append(f"{BOLT}: is_engine_key must name exactly the keys {HDR}'s pdb_is_engine_key names "
               f"and its prefix: missing {sorted(want - have)}, extra {sorted(have - want)}")
pm = re.search(r"fn props\(&self, j: &Json\) -> Value \{(.*?)\n    \}", bt, re.S)
if not pm or "!is_engine_key(k)" not in pm.group(1):
    bad.append(f"{BOLT}: props, every Bolt node and relationship property map, must hide "
               "through is_engine_key")
LISTERS = {
    "sql/extension/010_sql_functions.sql": ["pdb_export_cypher"],
    "sql/modules/utilities/values.sql": ["pdb_node_fingerprint"],
}
for path, names in LISTERS.items():
    for name in names:
        body = sql_fn(sqltext.get(path, ""), name)
        if body is None or "pdb_engine_key(" not in body:
            bad.append(f"{path}: {name} must list keys through pdb_engine_key")
APOCMAPS = {"sql/extension/007_apoc.sql": ["apoc_map_keys", "apoc_map_values",
                                           "apoc_map_sortedproperties"],
            "sql/extension/022_apoc_math_misc.sql": ["apoc_any_properties"],
            "sql/extension/020_apoc_coll_map.sql": ["apoc_convert_tomap"]}
for path, names in APOCMAPS.items():
    for name in names:
        body = sql_fn(sqltext.get(path, ""), name)
        if body is None or "pdb_entity_user_props(" not in body:
            bad.append(f"{path}: {name} must read an entity through pdb_entity_user_props")
core = sqltext.get("sql/extension/002_core_crud.sql", "")
up = sql_fn(core, "pdb_entity_user_props")
if up is None or "pdb_engine_key(" not in up:
    bad.append("sql/extension/002_core_crud.sql: pdb_entity_user_props must hide through "
               "pdb_engine_key")

# 4. user writes refuse the set
MUT = "src/query/cypher/cypher_exec_mutate.c"
mt = read(MUT)
for m in re.finditer(r"\bpdb_reject_reserved_keys\(|\bpdb_is_reserved_prop_key\(", mt):
    bad.append(f"{MUT}:{line(mt, m.start())}: {owner(functions(mt), m.start())}: a write checks "
               "only the reserved fields -- refuse the engine's keys (pdb_reject_engine_key[s])")
mf = functions(mt)
if "pdb_reject_engine_key(" not in mf.get("reject_engine_target_key", (0, ""))[1]:
    bad.append(f"{MUT}: reject_engine_target_key must refuse through pdb_reject_engine_key")
GUARD = re.compile(r"\b(?:pdb_reject_engine_keys?|reject_engine_target_key)\(")
for fn in ("apply_create_node_to_rs", "apply_create_edge_to_rs", "exec_set_property_rows",
           "apply_set_property_inline", "exec_remove_property",
           "apply_remove_property_inline", "merge_relationship_row", "exec_merge_node"):
    if fn not in mf:
        bad.append(f"{MUT}: write path {fn} is gone -- name its successor here")
    elif not GUARD.search(mf[fn][1]):
        bad.append(f"{MUT}: {fn} writes user keys without refusing the engine's keys")
crm = sqltext.get("sql/extension/023_apoc_create_merge_procs.sql", "")
for name in ("apoc__crm_strip_nulls_top", "apoc__crm_apply_props", "apoc_merge_node",
             "apoc_merge_relationship"):
    body = sql_fn(crm, name)
    if body is None or "apoc__crm_refuse_engine_keys(" not in body:
        bad.append(f"sql/extension/023_apoc_create_merge_procs.sql: {name} must refuse the "
                   "engine's keys (apoc__crm_refuse_engine_keys)")
rf = sql_fn(crm, "apoc__crm_refuse_engine_keys")
if rf is None or "pdb_engine_key(" not in rf:
    bad.append("sql/extension/023_apoc_create_merge_procs.sql: apoc__crm_refuse_engine_keys "
               "must test through pdb_engine_key")

# 5. a path, and the doubled backtick
for fn in ("func_keys", "func_values"):
    if "keys_values_reject_path(" not in ff.get(fn, (0, ""))[1]:
        bad.append(f"{FUNC}: {fn} must raise for a path")
LEX = "src/query/cypher/cypher_lexer.c"
lf = functions(read(LEX))
sb = lf.get("scan_backtick_identifier", (0, ""))[1]
if not re.search(r"peek_char_ahead\(lexer,\s*1\)\s*!=\s*'`'", sb):
    bad.append(f"{LEX}: scan_backtick_identifier must read a doubled backtick as part of the name")
PAR = "src/query/cypher/cypher_parser.c"
iv = functions(read(PAR)).get("ident_value", (0, ""))[1]
if not re.search(r"tok\.start\[i \+ 1\] == '`'", iv):
    bad.append(f"{PAR}: ident_value must read a doubled backtick as one")

if bad:
    print("check-engine-keys: a key can be hidden from, or written past, the listers:")
    for b in bad:
        print("  " + b)
    raise SystemExit(1)
print("OK -- the listers hide exactly the engine's own keys (pdb_is_engine_key), "
      "and every user write refuses them")
PY
