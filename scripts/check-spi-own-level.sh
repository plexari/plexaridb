#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-spi-own-level.sh — a read made for a caller with no SPI connection
# takes its own level.
#
# THE CLASS
#
# SPI_execute without SPI_connect refuses at top level, which reads as a safe
# way to find out whether a connection exists.  It is not: under a PL/pgSQL
# statement a connection does exist, the statement's, and the read runs at its
# level.  SPI resets that level's executor memory when the read ends, freeing
# the query still running: a crash or a corrupted tuple descriptor, seen
# only through PL/pgSQL (a store reader asking for the current graph from
# inside the executor, for example, under a named graph).
#
# WHAT IT FLAGS
#
#  1. graphs_read not connecting before its read and finishing after it;
#  2. any code but get_current_graph_id branching on SPI_ERROR_UNCONNECTED:
#     treating the refusal as an answer is the mistake itself;
#  3. an SPI_finish reached on a path that skipped the function's SPI_connect:
#     one at a shallower brace depth than every SPI_connect of its function,
#     not under an if of its own.  Without a connection of its own the call
#     finishes the caller's -- a PL/pgSQL block's -- and the block's next
#     statement finds none.
#
# scripts/check-rule-teeth.sh holds it to these.
# Pass a repository root to check another tree (the teeth do).
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import glob, re, sys

fails = []
FN = re.compile(r'^([A-Za-z_][A-Za-z0-9_]*)\s*\(', re.M)


def functions(text):
    pos = [(m.start(), m.group(1)) for m in FN.finditer(text)]
    pos.append((len(text), None))
    return [(n, text[a:b]) for (a, n), (b, _) in zip(pos, pos[1:])]


path = 'src/engine/storage/plexaridb.c'
text = open(path).read()
body = next((b for n, b in functions(text) if n == 'graphs_read'), '')
at = [body.find('SPI_connect()'), body.find('SPI_execute_plan('), body.find('SPI_finish()')]
if -1 in at or at != sorted(at):
    fails.append("graphs_read: must SPI_connect before its read and SPI_finish after it: "
                 "its caller may hold no connection of its own")

for f in glob.glob('src/**/*.c', recursive=True):
    t = open(f, encoding='utf-8', errors='replace').read()
    for name, b in functions(t):
        if re.search(r'[!=]=\s*SPI_ERROR_UNCONNECTED', b) and name != 'get_current_graph_id':
            fails.append(f"{f}: {name} branches on SPI_ERROR_UNCONNECTED: under a PL/pgSQL "
                         "statement the read runs at that statement's level instead of "
                         "refusing, and frees it; take a level with SPI_connect")

def code_lines(text):
    """The text's lines with comments and string literals blanked."""
    t = re.sub(r'/\*.*?\*/', lambda m: re.sub(r'[^\n]', ' ', m.group(0)), text, flags=re.S)
    t = re.sub(r'//[^\n]*', '', t)
    t = re.sub(r'"(?:\\.|[^"\\\n])*"', '""', t)
    return t.split('\n')


for f in sorted(glob.glob('src/**/*.c', recursive=True)):
    t = open(f, encoding='utf-8', errors='replace').read()
    if 'SPI_finish' not in t:
        continue
    depth, connects, prev, fn = 0, [], '', None
    for ln, line in enumerate(code_lines(t), 1):
        if depth == 0 and FN.match(line):
            fn, connects = FN.match(line).group(1), []
        if re.search(r'\bSPI_connect(_ext)?\s*\(', line):
            connects.append(depth)
        if re.search(r'\bSPI_finish\s*\(', line) and connects and depth < min(connects):
            guarded = re.search(r'\bif\s*\(', line.split('SPI_finish')[0]) or \
                re.match(r'\s*(\}\s*)?(if\s*\(|else\b)', prev) and not prev.rstrip().endswith((';', '{', '}'))
            if not guarded:
                fails.append(f"{f}:{ln}: {fn} calls SPI_finish outside the block that connected: "
                             "on the path that skips SPI_connect it finishes the caller's connection")
        depth += line.count('{') - line.count('}')
        if line.strip():
            prev = line

if fails:
    print("check-spi-own-level: a read could free the query running above it:")
    for f in fails:
        print("  " + f)
    sys.exit(1)
print("check-spi-own-level: ok")
PY
