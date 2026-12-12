#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-cypher-param-refusal.sh — a statement that names a parameter the
# caller did not supply is refused before anything runs, by one check at
# the entry, never by whatever code happens to reach the parameter.
#
# THE CLASS
#
# A missing parameter is an error of the statement, not of a row.  When
# the error is left to the code that reads the value, it depends on the
# data and on the plan: a scan that matches nothing never evaluates the
# Filter that would raise, a branch that never runs never reads its
# parameter, and a pushed predicate's SQL emitter declines on a missing
# value rather than raising, so a write over an empty match answers
# nothing where it should refuse.  The refusal belongs at the entry,
# before the plan cache, the parse, and the first write, and it reads
# the statement's own text, so a cached plan cannot skip it.
#
# WHAT IT FLAGS
#
#   1. A function that runs a plan (calls cypher_exec_statement) with
#      parameters, where cypher_require_params is not called before its
#      first plan-cache lookup, parse and execution, at the function's own
#      level, unconditionally or under `if (!explain_mode)` only.  A
#      caller that runs its plans with no parameters at all is exempt: its
#      context is initialized with params (Datum) 0 and params_null true
#      (cypher_exec_context_init, or the two fields assigned so), and its
#      parameters are never assigned otherwise.
#   2. cypher_require_params not working from the statement's text: it
#      does not lex the text for parameter tokens, does not look each name
#      up in the caller's map, reads a plan or a cache entry, returns early
#      for any reason but a text with no '$' or one that does not parse
#      (whose syntax error the entry's own parse raises first), or does
#      not raise ParameterMissing (42P02) with the PDB.ParameterMissing
#      detail.
#   3. An emitter deciding a missing caller parameter: resolve_param_value
#      answering anything but a decline (false) for a caller name it cannot
#      find, or the planner stripping a predicate over a caller parameter
#      from the residual Filter (is_scalar_pred_pushed answers true for a
#      parameter outside the literal rewrite's reserved names).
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

raw, texts = {}, {}
for f in files:
    try:
        raw[f] = open(f, encoding="utf-8").read()
    except OSError:
        continue
    texts[f] = strip(raw[f])

FUNC = re.compile(r"^(\w+)\s*\(([^;{]*?)\)\s*\{", re.M)

def functions(t):
    """(name, body open, body close) per function defined at column 0."""
    for m in FUNC.finditer(t):
        o = m.end() - 1
        depth, k = 0, o
        while k < len(t):
            depth += t[k] == "{"
            depth -= t[k] == "}"
            if depth == 0:
                break
            k += 1
        yield m.group(1), o, k

def line(t, p):
    return t.count("\n", 0, p) + 1

def block_after(t, p):
    """The brace block starting at the first '{' at or after p."""
    o = t.index("{", p)
    depth, k = 0, o
    while k < len(t):
        depth += t[k] == "{"
        depth -= t[k] == "}"
        if depth == 0:
            return o, k
        k += 1
    return o, len(t)

bad = []
defs = {}
FIRST = re.compile(r"\b(?:cypher_cache_lookup\w*|cypher_parse|cypher_exec_statement)\s*\(")

for f, t in texts.items():
    for name, o, k in functions(t):
        defs.setdefault(name, []).append((f, o, k))
        body = t[o:k + 1]
        if name == "cypher_exec_statement" or "cypher_exec_statement(" not in body:
            continue
        # 1. Every runner of a plan with parameters refuses missing ones first.
        null_set = re.search(r"\.params_null\s*=\s*true\s*;", body)
        zero_set = re.search(r"\.params\s*=\s*\(Datum\)\s*0\s*;", body)
        other_set = [m for m in re.finditer(r"\.params(?:_null)?\s*=\s*([^;]*);", body)
                     if not re.fullmatch(r"true|\(Datum\)\s*0", m.group(1).strip())]
        # cypher_exec_context_init(ctx, vars, exec_ctx, params, params_null, ...)
        inits = [[a.strip() for a in m.group(1).split(",")]
                 for m in re.finditer(r"\bcypher_exec_context_init\s*\(([^;]*)\)\s*;", body)]
        no_params_init = bool(inits) and all(
            len(a) >= 5 and re.fullmatch(r"\(Datum\)\s*0", a[3]) and a[4] == "true"
            for a in inits)
        if not other_set and ((null_set and zero_set and not inits) or
                              (no_params_init and not null_set and not zero_set)):
            continue
        req = re.search(r"\bcypher_require_params\s*\(", body)
        first = FIRST.search(body)
        where = f"{f}:{line(t, o)}: {name}"
        if req is None:
            bad.append(f"{where} runs a plan with the caller's parameters "
                       f"and never calls cypher_require_params")
            continue
        if first is not None and first.start() < req.start():
            bad.append(f"{f}:{line(t, o + req.start())}: {name} refuses "
                       f"missing parameters after {first.group(0).rstrip('( ')} "
                       f"(line {line(t, o + first.start())}); the refusal "
                       f"comes before the cache, the parse and the run")
        depth = body.count("{", 0, req.start()) - body.count("}", 0, req.start())
        if depth != 1:
            bad.append(f"{f}:{line(t, o + req.start())}: {name} calls "
                       f"cypher_require_params inside a block; it runs at "
                       f"the function's own level, for every statement")
        prev = max(body.rfind(";", 0, req.start()), body.rfind("{", 0, req.start()),
                   body.rfind("}", 0, req.start()))
        guard = " ".join(body[prev + 1:req.start()].split())
        if guard not in ("", "if (!explain_mode)"):
            bad.append(f"{f}:{line(t, o + req.start())}: {name} calls "
                       f"cypher_require_params under `{guard}`; only "
                       f"EXPLAIN, which runs nothing, may skip it")

# 2. The refusal works from the statement's text.
sites = defs.get("cypher_require_params", [])
if len(sites) != 1:
    bad.append(f"cypher_require_params is defined {len(sites)} times; "
               f"expected once, beside the entry (cypher_query.c)")
else:
    f, o, k = sites[0]
    body, rbody = texts[f][o:k + 1], raw[f][o:k + 1]
    where = f"{f}:{line(texts[f], o)}: cypher_require_params"
    for needle, what in (("cypher_lexer_next(", "lex the statement's text"),
                         ("CYP_TOK_PARAM", "take the parameter tokens"),
                         ("findJsonbValueFromContainer(", "look each name up in the caller's map"),
                         ("ERRCODE_UNDEFINED_PARAMETER", "raise 42P02")):
        if needle not in body:
            bad.append(f"{where} does not {what} ({needle.rstrip('(')} missing)")
    if '"ParameterMissing: Expected parameter(s): %s"' not in rbody \
            or '"PDB.ParameterMissing.MissingParameter"' not in rbody:
        bad.append(f"{where} does not raise ParameterMissing naming the "
                   f"missing parameters with the PDB.ParameterMissing detail")
    for m in re.finditer(r"\b(?:plan|cached|CypherPlanNode|CypherCacheEntry"
                         r"|cypher_cache_lookup\w*)\b", body):
        bad.append(f"{f}:{line(texts[f], o + m.start())}: cypher_require_params "
                   f"reads `{m.group(0)}`; it works from the text, which a "
                   f"cached plan cannot skip")
    returns = list(re.finditer(r"\breturn\b", body))
    early = re.search(r"if\s*\(\s*memchr\s*\(\s*query\s*,\s*'\$'\s*,\s*query_len\s*\)"
                      r"\s*==\s*NULL\s*\)\s*return\s*;", rbody)
    parsed = re.search(r"\b(\w+)\s*=\s*cypher_parse\s*\([^;]*\)\s*!=\s*NULL\s*;", body)
    unparsed = parsed and re.search(r"if\s*\(\s*!\s*" + parsed.group(1) +
                                    r"\s*\)\s*return\s*;", body)
    if early is None or len(returns) != 1 + bool(unparsed):
        bad.append(f"{where} returns early for a reason other than a text "
                   f"with no '$' or one that does not parse "
                   f"({len(returns)} return statements)")

# 3. The emitters decide nothing about a missing caller parameter.
for name, fname in (("resolve_param_value", "src/query/cypher/cypher_exec_helpers.c"),
                    ("is_scalar_pred_pushed", "src/query/cypher/cypher_planner.c")):
    if not any(s[0] == fname for s in defs.get(name, [])):
        bad.append(f"{fname}: {name} not found; this rule reads it")
for f, o, k in defs.get("resolve_param_value", []):
    body = texts[f][o:k + 1]
    m = re.search(r"if\s*\(\s*DatumGetPointer\s*\(\s*field\s*\)\s*==\s*NULL\s*\)", body)
    if m is None:
        bad.append(f"{f}:{line(texts[f], o)}: resolve_param_value has no "
                   f"branch for a name the parameters lack")
        continue
    bo, bk = block_after(body, m.end())
    miss = body[bo:bk + 1]
    if not re.search(r"\breturn\s+false\s*;\s*\}$", miss) \
            or re.search(r"\breturn\s+true\b|\bout_v\b", miss):
        bad.append(f"{f}:{line(texts[f], o + bo)}: resolve_param_value "
                   f"answers a value for a caller parameter it cannot find; "
                   f"it declines (false) and leaves the predicate to the "
                   f"Filter")
for f, o, k in defs.get("is_scalar_pred_pushed", []):
    rbody = raw[f][o:k + 1]
    m = re.search(r"else\s+if\s*\(\s*bop->right\s*&&\s*bop->right->tag\s*==\s*CYP_AST_PARAM\s*\)",
                  rbody)
    keep = None
    if m is not None:
        bo, bk = block_after(rbody, m.end())
        keep = re.search(r"\|\|\s*strncmp\s*\(\s*p->name\s*,\s*\"_pdb_lit_\"\s*,\s*9\s*\)"
                         r"\s*!=\s*0\s*\)\s*return\s+false\s*;", rbody[bo:bk + 1])
    if keep is None:
        bad.append(f"{f}:{line(raw[f], o)}: is_scalar_pred_pushed may strip a "
                   f"predicate over a caller parameter from the Filter; only "
                   f"the literal rewrite's _pdb_lit_ names are stripped")

if bad:
    print("check-cypher-param-refusal: a missing parameter is not refused "
          "once, at the entry, before anything runs:")
    for b in sorted(set(bad)):
        print("  " + b)
    sys.exit(1)
print("check-cypher-param-refusal: OK")
PY
