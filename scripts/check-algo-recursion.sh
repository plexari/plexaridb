#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-algo-recursion.sh -- recursion that the input bounds, and recursion
# across an SPI result.
#
# THE CLASS
#
# Two failures, both possible in a graph walk such as a
# strongly-connected-component or cycle search.
#
#  1. A graph walk that recurses once per node on a path has the input's
#     depth.  Without check_stack_depth() a deep enough input overflows the
#     C stack, a crash that restarts every backend; a walk that runs SQL at
#     each level is stopped only incidentally, by the executor's own check.
#
#  2. A function that runs SPI_execute, loops over SPI_tuptable /
#     SPI_processed, and calls itself inside that loop reads, when the call
#     returns, the INNER call's result: every SPI_execute replaces the
#     globals.  Such a walk can split one strongly connected component in
#     two, or miss a cycle.  check-spi-clobber.sh catches a utility command
#     between an execute and its reads; this is the same replacement made
#     by the function itself.
#
# THE RULE
#
#  1. Every self-recursive function in src/engine/algorithms/ calls
#     check_stack_depth(), or is listed in BOUNDED below with why its depth
#     is bounded by something other than the input's length.  Better: no
#     recursion (an explicit stack, as graph_condensation.c and
#     strongly_connected_components.c walk).
#
#     The same holds under src/query/, where the input is the statement: a
#     walk over its syntax tree or its plan recurses once per level, and a
#     chain of OR or AND, which the parser builds in a loop, is as deep as
#     the statement is long.  Such a walk survives only while its stack
#     frame stays small; one more local array in the frame and a long
#     chain crashes the backend.  The recursion need not be direct: two
#     functions that call each other, or a walker that hands itself to a
#     generic child visitor as its callback, recurse as surely.  So under
#     src/query/ the check builds the call graph of every function there
#     -- direct calls; a function named as an argument of a call is an
#     edge from the called function to it (the callback it will call), or
#     from the caller when the called function is outside src/query/ --
#     and requires every cycle of that graph to pass through a function
#     that calls check_stack_depth() before its first call into the
#     cycle.  A walker that calls itself is the shortest such cycle.
#     There is no list of exceptions.  Keep the frame of such a walk small
#     as well (move a large local into a helper kept out of line,
#     pg_noinline), since the frame decides how deep a statement may be
#     before the check refuses it.
#  2. No function in src/ calls itself inside a loop whose condition or body
#     reads SPI_tuptable or SPI_processed.  Copy the rows out first.
#
# Pass a repository root to check another tree.

set -euo pipefail
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$root"

git ls-files 'src/*.c' | python3 -c '
import re, sys

# function -> why its recursion depth is bounded by something other than
# the length of a path in the input
BOUNDED = {
    "uf_find": "union by rank keeps every tree O(log n) deep",
}

FUNC = re.compile(r"^(?:static\s+)?(?:inline\s+)?[A-Za-z_][\w\s\*]*?\b(\w+)\s*\(([^;{]*)\)\s*\{", re.M)
LOOP = re.compile(r"\b(for|while)\s*\(")
SPI_READ = re.compile(r"\bSPI_(?:tuptable|processed)\b")

TOKEN = re.compile(r"/\*.*?\*/|//[^\n]*|\"(?:\\.|[^\"\\\n])*\"|\x27(?:\\.|[^\x27\\\n])+\x27", re.S)

def strip(text):
    """Comments, strings and char literals out, their line breaks kept."""
    def blank(m):
        t = m.group(0)
        if t.startswith("\""):
            return "\"\""
        if t.startswith("\x27"):
            return "0"
        return re.sub(r"[^\n]", " ", t)
    return TOKEN.sub(blank, text)

def block(text, open_at):
    """End (exclusive) of the brace block opening at text[open_at] == {."""
    d, j = 0, open_at
    while j < len(text):
        if text[j] == "{":
            d += 1
        elif text[j] == "}":
            d -= 1
            if d == 0:
                return j + 1
        j += 1
    return len(text)

def paren(text, open_at):
    d, j = 0, open_at
    while j < len(text):
        if text[j] == "(":
            d += 1
        elif text[j] == ")":
            d -= 1
            if d == 0:
                return j + 1
        j += 1
    return len(text)

bad = []
paths = sys.stdin.read().split()
stripped = {}
for path in paths:
    src = stripped[path] = strip(open(path, encoding="utf-8", errors="replace").read())
    for m in FUNC.finditer(src):
        name = m.group(1)
        if name in ("if", "for", "while", "switch", "return", "sizeof"):
            continue
        start = m.end() - 1
        end = block(src, start)
        body = src[start:end]
        call = re.compile(r"(?<![\w.>])" + re.escape(name) + r"\s*\(")
        if not call.search(body):
            continue
        line = src.count("\n", 0, m.start()) + 1
        # 1. stack depth under src/engine/algorithms
        if path.startswith("src/engine/algorithms/") and "check_stack_depth" not in body \
                and name not in BOUNDED:
            bad.append(f"{path}:{line}: {name} recurses with no check_stack_depth(): "
                       "walk with an explicit stack, check the depth, or list it in BOUNDED with why")
        # 2. a self call inside a loop that reads an SPI result
        for lm in LOOP.finditer(body):
            hdr_end = paren(body, lm.end() - 1)
            rest = body[hdr_end:].lstrip()
            if rest.startswith("{"):
                lb = hdr_end + (len(body[hdr_end:]) - len(rest))
                loop_body = body[lb:block(body, lb)]
            else:
                loop_body = rest.split(";", 1)[0]
            header = body[lm.end() - 1:hdr_end]
            if (SPI_READ.search(header) or SPI_READ.search(loop_body)) and call.search(loop_body):
                bad.append(f"{path}:{line + body.count(chr(10), 0, lm.start())}: {name} calls itself "
                           "inside a loop over an SPI result, which its own SPI_execute replaces: "
                           "copy the rows out first")
                break
# 1, under src/query/: every cycle of the call graph passes a checked function
KW = {"if", "for", "while", "switch", "return", "sizeof", "else", "do"}
qdefs = {}      # (path, name) -> (body, line)
qparams = {}    # (path, name) -> parameter names
for path in paths:
    if not path.startswith("src/query/"):
        continue
    src = stripped[path]
    for m in FUNC.finditer(src):
        name = m.group(1)
        if name in KW:
            continue
        start = m.end() - 1
        qdefs[(path, name)] = (src[start:block(src, start)], src.count("\n", 0, m.start()) + 1)
        qparams[(path, name)] = set(re.findall(r"(\w+)\s*(?:,|$)", m.group(2)))
byname = {}
for key in qdefs:
    byname.setdefault(key[1], []).append(key[0])

def resolve(path, name):
    """The definitions a name means in path: the one in that file, else every one."""
    where = byname.get(name, [])
    return [(path, name)] if path in where else [(q, name) for q in where]

indirect = {}
def indirect_pos(key):
    """Where a function first calls through one of its parameters."""
    if key not in indirect:
        body = qdefs[key][0]
        indirect[key] = next((m.start() for m in re.finditer(r"(?<![\w.>])(\w+)\s*\(", body)
                              if m.group(1) in qparams[key]), len(body))
    return indirect[key]

edges = {}      # caller -> {callee: position of the first call in the caller}
def edge(a, b, pos):
    edges.setdefault(a, {})
    if b not in edges[a] or pos < edges[a][b]:
        edges[a][b] = pos

TOK = re.compile(r"->|\.|[()]|[A-Za-z_]\w*|[^\s\w()]")
for key, (body, _) in qdefs.items():
    path = key[0]
    calls = []          # the function name before each open parenthesis, or None
    prev, member = None, False
    for m in TOK.finditer(body):
        tok = m.group(0)
        if tok == "(":
            calls.append(prev if prev and re.match(r"[A-Za-z_]", prev) and not member else None)
            prev, member = tok, False
            continue
        if tok == ")":
            if calls:
                calls.pop()
            prev, member = tok, False
            continue
        is_member = prev in ("->", ".")
        prev, member = tok, is_member
        if is_member or tok not in byname or tok in KW:
            continue
        targets = resolve(path, tok)
        if body[m.end():m.end() + 40].lstrip().startswith("("):
            for t in targets:
                edge(key, t, m.start())
            continue
        # named as a value: the call it is an argument of will call it
        enclosing = next((c for c in reversed(calls) if c is not None and c not in KW), None)
        if enclosing is not None and enclosing in byname:
            for g in resolve(path, enclosing):
                for t in targets:
                    edge(g, t, indirect_pos(g))
        else:
            for t in targets:
                edge(key, t, m.start())

def components(nodes, succ):
    """Strongly connected components, iteratively (Tarjan)."""
    index, low, on, stack, out, counter = {}, {}, set(), [], [], [0]
    for root_node in nodes:
        if root_node in index:
            continue
        work = [(root_node, iter(succ(root_node)))]
        index[root_node] = low[root_node] = counter[0]; counter[0] += 1
        stack.append(root_node); on.add(root_node)
        while work:
            v, it = work[-1]
            advanced = False
            for w in it:
                if w not in index:
                    index[w] = low[w] = counter[0]; counter[0] += 1
                    stack.append(w); on.add(w)
                    work.append((w, iter(succ(w))))
                    advanced = True
                    break
                if w in on:
                    low[v] = min(low[v], index[w])
            if advanced:
                continue
            work.pop()
            if work:
                low[work[-1][0]] = min(low[work[-1][0]], low[v])
            if low[v] == index[v]:
                comp = []
                while True:
                    w = stack.pop(); on.discard(w); comp.append(w)
                    if w == v:
                        break
                out.append(comp)
    return out

full = components(list(qdefs), lambda v: edges.get(v, {}))
comp_of = {v: i for i, comp in enumerate(full) for v in comp}
checked = set()
for comp in full:
    members = set(comp)
    for v in comp:
        at = qdefs[v][0].find("check_stack_depth")
        into = [pos for w, pos in edges.get(v, {}).items() if w in members]
        if at >= 0 and into and at < min(into):
            checked.add(v)
rest = [v for v in qdefs if v not in checked]
succ = lambda v: [w for w in edges.get(v, {}) if w not in checked and comp_of[w] == comp_of[v]]
for comp in components(rest, succ):
    if len(comp) == 1 and comp[0] not in succ(comp[0]):
        continue
    if len(comp) == 1:
        (path, name), = comp
        bad.append(f"{path}:{qdefs[comp[0]][1]}: {name} recurses with no check_stack_depth() "
                   "before its first recursive call: a statement deep enough crashes the backend")
    else:
        names = ", ".join(f"{n} ({p.rsplit("/", 1)[-1]}:{qdefs[(p, n)][1]})" for p, n in sorted(comp))
        bad.append(f"src/query: functions that call one another in a cycle, none checking the stack "
                   f"depth before its call into the cycle: {names}; call check_stack_depth() first "
                   "thing in one of them")

if bad:
    print("check-algo-recursion: recursion the input bounds, or across an SPI result:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-algo-recursion: OK (every algorithm recursion checks its depth or is bounded, every cycle of calls under src/query/ passes a depth check; "
      "no function recurses across its own SPI result)")
'
