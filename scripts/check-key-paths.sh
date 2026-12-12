#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-key-paths.sh -- a property key (or a label, or a client's type
# name) written into an array literal is one element, whatever it holds.
#
# THE CLASS
#
# A PostgreSQL array literal built by hand from a key, with the element
# left bare, splits, trims or nulls the key:
# - SET n.`a,b` = 1 would write the path {a,b}: nothing stored, or the
#   write landing inside the map a.
# - SET n.` x ` would store x, because array input trims padding.  NULL
#   becomes a null element, and a brace or the empty key raises or writes
#   nothing.  The nested SET n.a.b chain builds its prefixes the same way.
# - The label comparison text '{%s}'::text[] would read a label `A,B` as
#   the two labels A and B.
# - REMOVE n[k], a nested REMOVE n.a.b and MERGE's ON MATCH SET n.a.b must
#   take the same path as SET, or SET and REMOVE disagree on the same key.
#
# WHAT IT FLAGS
#
#  1. the helpers (cypher_exec_helpers.c) losing their rule:
#     - sb_append_array_element quotes, as array_out does, an element that
#       is empty, is NULL in any case, or holds " \ { } , or whitespace, and
#       escapes \ and " inside the quotes;
#     - jsonb_path_literal writes each key through it and quotes the whole.
#  2. an array literal built by hand from text, in any C file under
#     src/query, src/engine, src/services and src/runtime:
#     - a SQL literal '{...%s...}', or a format "{%s..." / "...,%s}";
#     - a '{' (or "{") appended to a buffer that takes text and is then
#       quoted with quote_literal_cstr, outside jsonb_path_literal;
#     - any call to sb_append_array_escaped, which leaves the element bare.
#  3. a SET or REMOVE (MATCH or MERGE's actions) that does not take its
#     target through write_target_path (n.k, n.a.b, n[k]), a SET whose
#     value is not set_path_expr's, or a REMOVE that builds its expression
#     other than through remove_path_expr.
#  4. SQL under sql/extension and sql/modules building an array from a
#     value by hand: ('{' || ... || '}')::text[] or format('{%s}')::text[].
#
# test/sql/plexaridb_cypher_replace_props.sql ("A property key is one path
# element") writes sixteen hostile keys through fifteen write paths.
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

bad = []
HELP = "src/query/cypher/cypher_exec_helpers.c"
MUT = "src/query/cypher/cypher_exec_mutate.c"
hf = functions(strip(open(HELP, encoding="utf-8").read()))
mut = strip(open(MUT, encoding="utf-8").read())
mf = functions(mut)

# 1. the helpers
el = hf.get("sb_append_array_element", (0, ""))[1]
if not el:
    bad.append(f"{HELP}: sb_append_array_element is gone")
else:
    for pat, what in [(r"\*s == '\\0'", "the empty element"),
                      (r'pg_strcasecmp\(\s*s\s*,\s*"NULL"\s*\)', "the word NULL, any case"),
                      (r"'\"'", 'a double quote'), (r"'\\\\'", "a backslash"),
                      (r"'\{'", "an open brace"), (r"'\}'", "a close brace"),
                      (r"','", "the delimiter"), (r"' '", "a space"), (r"'\\t'", "a tab"),
                      (r"'\\n'", "a newline")]:
        if not re.search(pat, el):
            bad.append(f"{HELP}: sb_append_array_element must quote {what}")
pl = hf.get("jsonb_path_literal", (0, ""))[1]
if not pl:
    bad.append(f"{HELP}: jsonb_path_literal is gone")
elif not (re.search(r"sb_append_array_element\(\s*&path\s*,\s*keys\[i\]\s*\)", pl)
          and re.search(r"quote_literal_cstr\(\s*path\.data\s*\)", pl)):
    bad.append(f"{HELP}: jsonb_path_literal must write each key with "
               "sb_append_array_element and quote the literal")

# 2. array literals built by hand
SANCTIONED = {"jsonb_path_literal", "sb_append_array_element"}
roots = ["src/query", "src/engine", "src/services", "src/runtime"]
for path in sorted(p for r in roots for p in glob.glob(r + "/**/*.c", recursive=True)):
    t = strip(open(path, encoding="utf-8", errors="replace").read())
    fns = functions(t)
    for m in re.finditer(r"'\{[^'\"]*%s[^'\"]*\}'|\"\{%s[,}]|,%s\}\"", t):
        bad.append(f"{path}:{line(t, m.start())}: {owner(fns, m.start())}: an array literal "
                   "'{...%s...}' built from text -- use jsonb_path_literal")
    for fn, (s, bd) in fns.items():
        if fn in SANCTIONED:
            continue
        for m in re.finditer(r"appendStringInfo(?:Char|String)?\(\s*&(\w+)\s*,\s*(?:'\{'|\"\{)", bd):
            buf = m.group(1)
            # text into the buffer (not just numbers): a %s, a string that
            # is no literal, or an sb_append_* writer
            takes_text = re.search(
                r"appendStringInfo\(\s*&" + buf + r"\s*,\s*\"[^\"]*%s"
                r"|appendStringInfoString\(\s*&" + buf + r"\s*,\s*[^\"\s]"
                r"|\bsb_append_\w+\(\s*&" + buf + r"\b", bd)
            if takes_text and re.search(r"quote_literal_cstr\(\s*" + buf + r"\s*\.\s*data\s*\)", bd):
                bad.append(f"{path}:{line(t, s + m.start())}: {fn}: an array literal built "
                           f"in {buf} and quoted -- use jsonb_path_literal")
    for m in re.finditer(r"\bsb_append_array_escaped\s*\(", t):
        bad.append(f"{path}:{line(t, m.start())}: sb_append_array_escaped leaves the element "
                   "bare -- use jsonb_path_literal")

# 3. SET and REMOVE targets
for fn in ("exec_set_property_rows", "apply_set_property_inline", "exec_remove_property",
           "apply_remove_property_inline"):
    bd = mf.get(fn, (0, None))[1]
    if bd is None:
        bad.append(f"{MUT}: {fn} is gone")
    elif "write_target_path(" not in bd:
        bad.append(f"{MUT}: {fn} must take its target through write_target_path")
for fn in ("exec_set_property_rows", "apply_set_property_inline"):
    bd = mf.get(fn, (0, ""))[1]
    if bd and "set_path_expr(" not in bd:
        bad.append(f"{MUT}: {fn} must build a key path's value with set_path_expr "
                   "(one key or the nested chain)")
for fn in ("exec_remove_property", "apply_remove_property_inline"):
    bd = mf.get(fn, (0, ""))[1]
    if bd and (bd.count("remove_path_expr(") < 3 or re.search(r"\"[^\"]*properties - %s", bd)):
        bad.append(f"{MUT}: {fn} must build the UPDATE and the row's refresh with "
                   "remove_path_expr")
    if bd and re.search(r"tag\s*!=\s*CYP_AST_PROP_ACCESS", bd):
        bad.append(f"{MUT}: {fn} skips a target that is not n.k -- REMOVE n[k] and n.a.b "
                   "are targets too")
wt = mf.get("write_target_path", (0, ""))[1]
if not wt:
    bad.append(f"{MUT}: write_target_path is gone")
elif not ("CYP_AST_SUBSCRIPT" in wt and "CYP_AST_PROP_ACCESS" in wt):
    bad.append(f"{MUT}: write_target_path must walk both n.k and n[k]")

# 4. SQL modules
for path in sorted(glob.glob("sql/extension/*.sql") + glob.glob("sql/modules/**/*.sql",
                                                                 recursive=True)):
    t = open(path, encoding="utf-8", errors="replace").read()
    t = re.sub(r"--[^\n]*", "", t)
    for m in re.finditer(r"\(\s*'\{'\s*\|\|[^;]*?\|\|\s*'\}'\s*\)\s*::\s*\w+\[\]"
                         r"|format\(\s*'\{[^']*%[sIL][^']*\}'[^;]*?\)\s*::\s*\w+\[\]", t):
        bad.append(f"{path}:{line(t, m.start())}: a text[] built from a value by hand -- "
                   "use ARRAY[...] or string_to_array")

if bad:
    print("check-key-paths: a key can be split, trimmed or nulled on its way into a path:")
    for b in bad:
        print("  " + b)
    raise SystemExit(1)
print("OK -- every key path and type list is built one element per key "
      "(jsonb_path_literal, jsonb in SQL)")
PY
