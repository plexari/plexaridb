#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-param-merge.sh — a statement's parameters reach it whole: parameter
# maps are merged in one function that copies each value whole, and no
# JSONB copy drops the end of a nested container.
#
# THE CLASS
#
# A statement's literals are bound as reserved parameters (`_pdb_lit_N`)
# merged into the caller's.  A merge that copies the caller's map token
# by token, skipping every END_OBJECT to keep its own object open, also
# skips the end of every nested map: the nested map never closes, the keys
# after it land inside it, and a parameter such as $s is "not found"; a
# list of maps raises an error instead.  Any client that passes a map
# parameter to a statement holding a literal is hit, SET n += $props
# through Bolt among them.
#
# WHAT IT FLAGS
#
#   1. An executor's parameters -- the params argument of
#      cypher_exec_context_init (the one setter), or a `<ctx>.params` /
#      `<ctx>->params` assigned anywhere else -- coming from anything but
#      the caller's own parameters (params_datum), nothing ((Datum) 0), or
#      cypher_merge_params, directly or through a local every one of
#      whose assignments is one of those.
#   2. cypher_merge_params not defined once, or not joining the maps with
#      jsonb_concat (which copies each value whole), or iterating tokens.
#   3. cypher_build_lit_params_jsonb reading the caller's parameters: it
#      builds the literal bindings alone.
#   4. Anywhere in the tree, a loop that copies JSONB tokens without
#      skipping nested values (JsonbIteratorNext(..., false)) and skips a
#      container's END token without a depth guard that confines the skip
#      to the outermost container.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, subprocess, sys

files = subprocess.run(["git", "ls-files", "src/*.c"], capture_output=True,
                       text=True, check=True).stdout.split()

def blank(m):
    return re.sub(r"[^\n]", " ", m.group(0))

def strip(src):
    src = re.sub(r"/\*.*?\*/", blank, src, flags=re.S)
    src = re.sub(r"//[^\n]*", blank, src)
    src = re.sub(r'"(?:\\.|[^"\\\n])*"', blank, src)
    return re.sub(r"'(?:\\.|[^'\\\n])'", blank, src)

texts = {}
for f in files:
    try:
        texts[f] = strip(open(f, encoding="utf-8", errors="replace").read())
    except OSError:
        pass

FUNC = re.compile(r"^(\w+)\s*\(([^;{]*?)\)\s*\{", re.M)

def functions(t):
    for m in FUNC.finditer(t):
        o = m.end() - 1
        depth, k = 0, o
        while k < len(t):
            depth += t[k] == "{"
            depth -= t[k] == "}"
            if depth == 0:
                break
            k += 1
        yield m.group(1), m.group(2), o, k

def line(t, p):
    return t.count("\n", 0, p) + 1

def statement_after(t, p):
    """The brace block or single statement starting at p."""
    while t[p] in " \t\n":
        p += 1
    if t[p] != "{":
        return t[p:t.index(";", p) + 1]
    depth, k = 0, p
    while k < len(t):
        depth += t[k] == "{"
        depth -= t[k] == "}"
        if depth == 0:
            return t[p:k + 1]
        k += 1
    return t[p:]

bad = []
defs = {}
BASE = re.compile(r"(?:params_datum|\(Datum\)\s*0)$|cypher_merge_params\s*\(")
ASSIGN = re.compile(r"(\b\w+(?:\.|->)params)\s*=(?!=)\s*([^;]*);")
INIT = re.compile(r"\bcypher_exec_context_init\s*\(([^;]*)\)\s*;")
LOOP = re.compile(r"while\s*\(\s*\(\s*(\w+)\s*=\s*JsonbIteratorNext\s*\([^;]*?,\s*false\s*\)\s*\)"
                  r"\s*!=\s*WJB_DONE\s*\)")

def split_args(s):
    out, depth, cur = [], 0, ""
    for ch in s:
        if ch == "," and depth == 0:
            out.append(cur.strip())
            cur = ""
            continue
        depth += ch in "(["
        depth -= ch in ")]"
        cur += ch
    out.append(cur.strip())
    return out

def allowed(expr, body):
    """The caller's parameters, none, or a merge -- directly, or through a
    local every one of whose assignments is one of those."""
    expr = " ".join(expr.split())
    if BASE.match(expr):
        return True
    if not re.fullmatch(r"\w+", expr):
        return False
    rhs = [m.group(1) for m in re.finditer(r"\b" + expr + r"\s*=(?!=)\s*([^;]*);", body)]
    return bool(rhs) and all(BASE.match(" ".join(r.split())) for r in rhs)

for f, t in texts.items():
    for name, params, o, k in functions(t):
        defs.setdefault(name, []).append((f, params, o, k))
        body = t[o:k + 1]
        # 1. Executor parameters come from the caller, nothing, or the
        #    merge.  The initializer is the one setter of its own argument.
        for m in ASSIGN.finditer(body):
            if name == "cypher_exec_context_init" and m.group(2).strip() == "params":
                continue
            if not allowed(m.group(2), body):
                bad.append(f"{f}:{line(t, o + m.start())}: {name} sets "
                           f"{m.group(1)} from `{' '.join(m.group(2).split())[:60]}`; "
                           f"parameters are the caller's own or merged by "
                           f"cypher_merge_params")
        for m in INIT.finditer(body):
            args = split_args(m.group(1))
            if len(args) < 5 or not allowed(args[3], body):
                bad.append(f"{f}:{line(t, o + m.start())}: {name} initializes a "
                           f"context with parameters "
                           f"`{args[3] if len(args) > 3 else '?'}`; they are the "
                           f"caller's own or merged by cypher_merge_params")
    # 4. A token copy skips a container's end only at the outermost level.
    for m in LOOP.finditer(t):
        tok = m.group(1)
        body = statement_after(t, m.end())
        if "pushJsonbValue" not in body:
            continue
        for e in re.finditer(r"\b" + tok + r"\s*==\s*WJB_END_(?:OBJECT|ARRAY)\b", body):
            rest = body[e.end():]
            cont = re.search(r"\bcontinue\s*;", rest)
            push = re.search(r"\bpushJsonbValue\s*\(", rest)
            if cont is None or (push is not None and push.start() < cont.start()):
                continue
            guard = re.search(r"\b\w*(?:depth|level)\w*\s*(?:==|<=|<)\s*\d", rest[:cont.start()])
            if guard is None:
                bad.append(f"{f}:{line(t, m.end() + body.find(e.group(0)))}: a JSONB "
                           f"token copy skips a container's END without a depth "
                           f"guard; a nested container stays open and swallows "
                           f"what follows it")

# 2. One merge, whole values.
sites = defs.get("cypher_merge_params", [])
if len(sites) != 1:
    bad.append(f"cypher_merge_params is defined {len(sites)} times; expected once "
               f"(src/query/cypher/cypher_query.c)")
else:
    f, params, o, k = sites[0]
    body = texts[f][o:k + 1]
    if not re.search(r"DirectFunctionCall2\s*\(\s*jsonb_concat\s*,", body):
        bad.append(f"{f}:{line(texts[f], o)}: cypher_merge_params does not join "
                   f"the maps with jsonb_concat")
    if re.search(r"\bJsonbIterator\w*|\bpushJsonbValue\b", body):
        bad.append(f"{f}:{line(texts[f], o)}: cypher_merge_params copies tokens; "
                   f"it joins whole maps with jsonb_concat")

# 3. The literal bindings are built alone.
for f, params, o, k in defs.get("cypher_build_lit_params_jsonb", []):
    body = texts[f][o:k + 1]
    if re.search(r"\bDatum\b", params) or re.search(r"\b(?:user_params|params_datum)\b", body):
        bad.append(f"{f}:{line(texts[f], o)}: cypher_build_lit_params_jsonb reads "
                   f"the caller's parameters; it builds the literal bindings "
                   f"alone, and cypher_merge_params joins them")

if bad:
    print("check-param-merge: a statement's parameters may not reach it whole:")
    for b in sorted(set(bad)):
        print("  " + b)
    sys.exit(1)
print("check-param-merge: OK")
PY
