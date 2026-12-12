#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-direction-args.sh -- a SQL function refuses a direction or sort
# order it does not understand.
#
# THE CLASS
#
# A function taking a direction as text compared it with one word and read
# every other value as the opposite: pdb_adjacency_list tested for 'out'
# and returned the incoming relationships for 'outgoing', 'both', a typo or
# NULL, with no error.  Sort orders went the same way ('desc' read as
# ascending by a function expecting 'DESC'), and a direction compared with
# 'outgoing' while its comment said 'out' answered the other value's rows.
#
# THE RULE
#
#   1. Every function in sql/extension/ and sql/modules/ with a text input
#      parameter named direction, order, p_direction or p_order (or ending
#      in _direction) checks it before use.  A PL/pgSQL or SQL function
#      passes it to _pdb_direction_arg (a relationship direction) or to
#      pdb_sql_keyword (a sort order), each of which raises
#      invalid_parameter_value on any other value.  A C function's body
#      calls pdb_direction_text, pdb_direction_cstring or
#      graphview_parse_direction, directly or through a function of its own
#      file that does, unless it is listed in OWN_WORDS below with the words
#      it accepts and refuses everything else with invalid_parameter_value.
#   2. No C file in src/ copies a text argument into a variable named for a
#      direction (dir..., direction...) except through those readers, so a
#      function that reads one direction argument correctly cannot read a
#      second one raw.
#
# Exit 0 when clean, 1 with the findings otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import re, subprocess, sys

findings = []
READERS = ("pdb_direction_text", "pdb_direction_cstring", "graphview_parse_direction")
SQL_CHECKS = ("_pdb_direction_arg", "pdb_sql_keyword")
# C functions whose direction argument has words of its own, each checked
# in place: the SQL name -> the words.
OWN_WORDS = {
    "pdb_has_cycle": "'directed' or 'undirected'",
}
PARAM_RE = re.compile(r"^(?:p_)?(?:direction|order)$|_direction$", re.I)

def tracked(*paths):
    out = subprocess.run(["git", "ls-files", "--", *paths], capture_output=True, text=True).stdout
    return [p for p in out.split() if p]

def strip_c_comments(s):
    return re.sub(r"/\*.*?\*/|//[^\n]*", lambda m: re.sub(r"[^\n]", " ", m.group(0)), s, flags=re.S)

# ---- the C functions of each file and which read a direction ------------
c_files = [p for p in tracked("src") if p.endswith(".c")]
c_bodies = {}          # function name -> (path, body)
file_funcs = {}        # path -> {name: body}
HEAD_RE = re.compile(r"^(?:[A-Za-z_][\w \t\*]*?[\s\*])?([A-Za-z_]\w*)\s*\([^;{]*\)\s*\{", re.M)
for path in c_files:
    src = strip_c_comments(open(path, encoding="utf-8", errors="replace").read())
    funcs = {}
    for m in HEAD_RE.finditer(src):
        name = m.group(1)
        if name in ("if", "for", "while", "switch", "return", "sizeof"):
            continue
        i = m.end() - 1
        depth = 0
        j = i
        while j < len(src):
            c = src[j]
            if c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
                if depth == 0:
                    break
            j += 1
        funcs[name] = src[i:j + 1]
    file_funcs[path] = funcs
    for name, body in funcs.items():
        c_bodies.setdefault(name, (path, body))

def calls(body, names):
    return any(re.search(r"\b%s\s*\(" % re.escape(n), body) for n in names)

reads_direction = {}   # path -> set of its functions that reach a reader
for path, funcs in file_funcs.items():
    good = {n for n, b in funcs.items() if calls(b, READERS)}
    while True:
        more = {n for n, b in funcs.items() if n not in good and calls(b, good)}
        if not more:
            break
        good |= more
    reads_direction[path] = good

# ---- 1. every function with a direction or order parameter ---------------
sql_files = [p for p in tracked("sql/extension", "sql/modules")
             if p.endswith(".sql") and "/versions/" not in p]
FN_RE = re.compile(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:plexaridb\.)?(\w+)\s*\(", re.I)
for path in sql_files:
    text = open(path, encoding="utf-8").read()
    for m in FN_RE.finditer(text):
        name = m.group(1)
        # the parameter list, to its closing parenthesis
        i, depth = m.end(), 1
        while i < len(text) and depth:
            depth += {"(": 1, ")": -1}.get(text[i], 0)
            i += 1
        params = text[m.end():i - 1]
        # the definition, to the end of its body or its C symbol
        rest = text[i:]
        stop = re.search(r"\$(\w*)\$.*?\$\1\$|AS\s+'(?:MODULE_PATHNAME|plexaridb)'\s*,\s*'(\w+)'", rest, re.S)
        if not stop:
            continue
        definition = rest[:stop.end()]
        line = text.count("\n", 0, m.start()) + 1
        dirparams = []
        for p in re.split(r",(?![^(]*\))", params):
            pm = re.match(r"\s*(?:IN\s+|INOUT\s+)?(\w+)\s+(?:text|varchar|character\s+varying)\b", p, re.I)
            if pm and PARAM_RE.search(pm.group(1)):
                dirparams.append(pm.group(1))
        if not dirparams:
            continue
        symbol = stop.group(2)
        if symbol is None:
            body = stop.group(0)
            for dp in dirparams:
                if not re.search(r"\b(?:%s)\s*\(\s*(?:coalesce\s*\(\s*)?%s\b"
                                 % ("|".join(SQL_CHECKS), re.escape(dp)), body, re.I):
                    findings.append(
                        f"{path}:{line}: {name} does not pass {dp} to _pdb_direction_arg "
                        f"or pdb_sql_keyword before using it")
            continue
        if name in OWN_WORDS:
            cpath, body = c_bodies.get(symbol, (None, ""))
            if "ERRCODE_INVALID_PARAMETER_VALUE" not in body:
                findings.append(
                    f"{path}:{line}: {name} (C {symbol}) is listed in OWN_WORDS but does not "
                    f"refuse a value other than {OWN_WORDS[name]}")
            continue
        if symbol not in c_bodies:
            findings.append(f"{path}:{line}: {name}: C function {symbol} not found in src/")
            continue
        cpath, body = c_bodies[symbol]
        if symbol not in reads_direction.get(cpath, set()):
            findings.append(
                f"{path}:{line}: {name} (C {symbol} in {cpath}) does not read its direction "
                f"through pdb_direction_text, pdb_direction_cstring or graphview_parse_direction")

for name in OWN_WORDS:
    if not any(re.search(r"\bFUNCTION\s+(?:plexaridb\.)?%s\s*\(" % name, open(p).read(), re.I)
               for p in sql_files):
        findings.append(f"OWN_WORDS names {name}, which no SQL file defines")

# ---- 2. no raw copy of a text argument into a direction variable --------
RAW_RE = re.compile(r"\b(dir\w*|direction\w*)\s*=\s*[^;]*\b(?:text_to_cstring|TextDatumGetCString)\s*\(")
own_symbols = set()
for path in sql_files:
    text = open(path, encoding="utf-8").read()
    for name in OWN_WORDS:
        for m in re.finditer(r"FUNCTION\s+(?:plexaridb\.)?%s\s*\(.*?AS\s+'(?:MODULE_PATHNAME|plexaridb)'\s*,\s*'(\w+)'"
                             % name, text, re.S | re.I):
            own_symbols.add(m.group(1))
for path in c_files:
    for fname, body in file_funcs[path].items():
        if fname in READERS or fname in own_symbols:
            continue
        for m in RAW_RE.finditer(body):
            stmt = body[m.start():body.find(";", m.start())]
            if any(r in stmt for r in READERS):
                continue
            findings.append(
                f"{path}: {fname} copies a text argument into {m.group(1)} without "
                f"pdb_direction_text: {stmt.strip()[:100]}")

if findings:
    print("check-direction-args: a direction or sort-order argument read without its check:")
    for f in findings:
        print("  " + f)
    print("Read it through _pdb_direction_arg / pdb_sql_keyword (SQL) or pdb_direction_text (C), "
          "or list a function with words of its own in OWN_WORDS.")
    sys.exit(1)
print("check-direction-args: OK")
PY
