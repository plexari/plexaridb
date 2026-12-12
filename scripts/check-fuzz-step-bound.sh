#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-fuzz-step-bound.sh -- the Cypher parser's work stays linear in its
# input, and a long parse answers a cancel.
#
# THE CLASS
#
# The parser backtracks: where a construct can read two ways (a
# parenthesis as a pattern or an expression, a subquery body as MATCH
# clauses or a full query) it tries one reading and, when that fails,
# reads the same tokens again the other way.  A choice nested inside a
# trial is tried both ways once per enclosing trial, so a short statement
# nesting such constructs d deep cost 2^d or 9^d: an 87-byte statement
# held a backend for over a minute.  The parser checked no interrupts, so
# neither a cancel nor statement_timeout stopped it before it finished.
#
# THE RULE
#
# 1. cypher_lexer_next, which scans every token the parser reads (again
#    after a backtrack too), calls CHECK_FOR_INTERRUPTS(); so does every
#    function in cypher_parser.c that calls check_stack_depth(), the
#    parser's recursive entry points.
# 2. In the fuzz build (fuzz/pg_stubs.h) CHECK_FOR_INTERRUPTS() counts its
#    calls and calls fuzz_step_overrun() past fuzz_step_limit, and each
#    harness that runs the parser (cypher_parse, cypher_parse_expression)
#    sets fuzz_step_limit = FUZZ_STEP_LIMIT(size) first: an input whose
#    parse reads more tokens than a bound linear in its length aborts, a
#    finding as a crash is.  The bound's factor stays at most 64 tokens a
#    byte, so loosening it cannot quietly switch the rule off.  The gate's fuzz step (fuzz/gate.sh) replays
#    the corpus and fuzzes each target under that bound.
# 3. The corpus keeps a seed, not empty, of each backtracking shape made
#    linear (SEEDS below); the nested EXISTS and parenthesis seeds fail
#    the replay on a parser that backtracks without a memo.
#
# KNOWN LIMITS: the bound is linear with a generous factor, so it catches
# exponential growth at once but quadratic growth only on long inputs; it
# counts the parser's work, not the lexer's within one token.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import os
import re
import sys

SEEDS = [
    "fuzz/corpus/cypher_parse/nested_exists_error_depth30.cypher",
    "fuzz/corpus/cypher_parse/nested_exists_with_depth30.cypher",
    "fuzz/corpus/cypher_parse/nested_exists_with_depth70.cypher",
    "fuzz/corpus/cypher_parse/nested_paren_map_depth12.cypher",
    "fuzz/corpus/cypher_expr/nested_paren_map_depth12.cypher",
    "fuzz/corpus/cypher_expr/nested_pattern_map_depth30.cypher",
]
MAX_FACTOR = 64
PARSE_CALL = re.compile(r"\bcypher_parse(?:_expression)?\s*\(")
FUNC = re.compile(r"^(?:static\s+|inline\s+|extern\s+|pg_noinline\s+)*[\w\s\*]*?\b(\w+)\s*\(([^;{}]*)\)\s*\{",
                  re.M)


def strip(src):
    """Comments and string literals to spaces; offsets and newlines kept."""
    out, i, n = list(src), 0, len(src)
    while i < n:
        if src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
        elif src[i] in "\"'":
            q, j = src[i], i + 1
            while j < n and src[j] != q:
                j += 2 if src[j] == "\\" else 1
            j += 1
        else:
            i += 1
            continue
        for k in range(i, min(j, n)):
            if out[k] != "\n":
                out[k] = " "
        i = j
    return "".join(out)


def bodies(text):
    """(name, body) of every function defined in text."""
    for m in FUNC.finditer(text):
        name = m.group(1)
        if name in ("if", "for", "while", "switch", "return", "sizeof"):
            continue
        i, depth = m.end() - 1, 0
        for j in range(i, len(text)):
            if text[j] == "{":
                depth += 1
            elif text[j] == "}":
                depth -= 1
                if depth == 0:
                    yield name, text[i:j + 1]
                    break


def read(path):
    with open(path) as f:
        return f.read()


fails = []

lexer = strip(read("src/query/cypher/cypher_lexer.c"))
lex_next = dict(bodies(lexer)).get("cypher_lexer_next")
if lex_next is None:
    fails.append("src/query/cypher/cypher_lexer.c: no cypher_lexer_next")
elif "CHECK_FOR_INTERRUPTS()" not in lex_next:
    fails.append("src/query/cypher/cypher_lexer.c: cypher_lexer_next does not call "
                 "CHECK_FOR_INTERRUPTS(), so a parse that reads tokens forever "
                 "ignores a cancel, and the fuzz build does not count its steps")

parser = strip(read("src/query/cypher/cypher_parser.c"))
entries = 0
for name, body in bodies(parser):
    if "check_stack_depth()" in body:
        entries += 1
        if "CHECK_FOR_INTERRUPTS()" not in body:
            fails.append(f"src/query/cypher/cypher_parser.c: {name} calls "
                         "check_stack_depth() but not CHECK_FOR_INTERRUPTS(): a "
                         "recursive entry point a cancel does not reach")

stubs = strip(read("fuzz/pg_stubs.h"))
m = re.search(r"#\s*define\s+CHECK_FOR_INTERRUPTS\(\)((?:[^\n]*\\\n)*[^\n]*)", stubs)
if m is None or "fuzz_step_overrun" not in m.group(1) or "fuzz_step_limit" not in m.group(1):
    fails.append("fuzz/pg_stubs.h: CHECK_FOR_INTERRUPTS() does not count against "
                 "fuzz_step_limit and call fuzz_step_overrun(), so no parse is "
                 "bounded in the fuzz build")

lim = re.search(r"#\s*define\s+FUZZ_STEP_LIMIT\(size\)\s*\(\s*(\d+)L?\s*\*\s*\(long\)\s*\(size\)\s*\+\s*\d+L?\s*\)",
                stubs)
if lim is None:
    fails.append("fuzz/pg_stubs.h: FUZZ_STEP_LIMIT(size) is not of the form "
                 "(N * (long) (size) + C), a bound linear in the input")
elif int(lim.group(1)) > MAX_FACTOR:
    fails.append(f"fuzz/pg_stubs.h: FUZZ_STEP_LIMIT allows {lim.group(1)} tokens a byte, "
                 f"over {MAX_FACTOR}: a bound that loose lets superlinear parses pass")
if m is not None and not re.search(r"\+\+fuzz_steps\s*>\s*fuzz_step_limit", m.group(1)):
    fails.append("fuzz/pg_stubs.h: CHECK_FOR_INTERRUPTS() does not test "
                 "++fuzz_steps > fuzz_step_limit")

harnesses = 0
for name in sorted(os.listdir("fuzz")):
    if not (name.startswith("fuzz_") and name.endswith(".c")):
        continue
    path = os.path.join("fuzz", name)
    text = strip(read(path))
    call = PARSE_CALL.search(text)
    if call is None:
        continue
    harnesses += 1
    before = text[:call.start()]
    if not re.search(r"\bfuzz_step_limit\s*=\s*FUZZ_STEP_LIMIT\s*\(", before):
        fails.append(f"{path}: calls the parser without setting fuzz_step_limit = "
                     "FUZZ_STEP_LIMIT(size) first, so its inputs' parses are unbounded")

for seed in SEEDS:
    if not os.path.isfile(seed) or os.path.getsize(seed) == 0:
        fails.append(f"{seed}: missing or empty -- the corpus keeps a seed of each "
                     "backtracking shape made linear")

if fails:
    print("check-fuzz-step-bound: the parser's work is not held to a linear bound:")
    for f in fails:
        print("  " + f)
    sys.exit(1)
print(f"check-fuzz-step-bound: OK (the lexer and {entries} recursive parser entry "
      f"points check interrupts; {harnesses} parse harnesses bound the steps; "
      f"{len(SEEDS)} seeds kept)")
PY
