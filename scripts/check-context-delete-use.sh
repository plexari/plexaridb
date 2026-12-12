#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-context-delete-use.sh -- nothing made in a memory context is read
# after the function deletes or resets that context.
#
# THE CLASS
#
# A function makes a temporary context, switches to it or hands it to a
# callee (the Cypher parser and planner allocate their result and their
# error message in the context they are given), and deletes it before it
# raises or returns.  A string copied with pstrdup while that context is
# still current, or an error message the callee wrote into it, is freed
# with it; an ereport that formats it afterwards reads freed memory.  A
# small context goes back to PostgreSQL's free list with its first block
# intact, so the message usually prints and tests pass; once the failed
# statement has allocated more than the first block holds, the memory is
# returned to malloc, and the backend can crash.  Any role that can call
# the function can then crash its backend with a malformed statement.
# check-spi-lifetime.sh is the same mistake made with SPI_finish.
#
# THE RULE
#
# In every C function under src/, a variable made in context X is not
# read after MemoryContextDelete(X), MemoryContextReset(X),
# MemoryContextResetOnly(X) or MemoryContextResetAndDeleteChildren(X)
# until it is assigned again.  Made in X means: assigned from an allocator
# while X is current (after MemoryContextSwitchTo(X), until the next
# switch); passed by address to a call that is also given X; or a pointer
# assigned, or declared with, the result of a call that is given X.  A release in a block
# that then returns or raises ends the search at that block; otherwise the
# search goes on to the end of the function, past any else branch of the
# block.  Copy what must survive in the caller's context, after switching
# back, before the release.
#
# KNOWN LIMITS: control flow is read as text order; a context reached
# through two different expressions is two contexts; a value derived from
# one made in X (a pointer into it, a copy of the pointer, a structure
# built from it) is not followed, since the text cannot tell a pointer
# from an integer; a field assigned through a pointer is not followed; an
# allocator outside the list is not seen.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - "$@" <<'PY'
import glob
import os
import re
import sys

ALLOC = (
    r"palloc|palloc0|palloc_extended|palloc_array|palloc0_array|palloc_object|palloc0_object|"
    r"repalloc|pstrdup|pnstrdup|psprintf|text_to_cstring|TextDatumGetCString|"
    r"cstring_to_text|cstring_to_text_with_len|makeStringInfo|JsonbValueToJsonb|"
    r"quote_literal_cstr|format_type_be|MemoryContextStrdup|MemoryContextAlloc\w*|"
    r"CStringGetTextDatum|list_make\w*|lappend\w*|makeNode|construct_array\w*|"
    r"construct_md_array|PG_DETOAST_DATUM_COPY|SPI_palloc|datumCopy|"
    r"heap_copytuple|CreateTupleDescCopy\w*"
)
COPY = re.compile(r"^\s*(?:\([^()]*\)\s*)?(?:" + ALLOC + r")\s*\(")
# v = [cast] [cond ?] alloc(  -- "=" not part of "==", and nothing between
# the "=" and the allocator that ends a statement or a block.
ASSIGN = re.compile(r"(?<![\w.>])(\w+)\s*=(?!=)\s*(?:\([^()]*\)\s*)?(?:[^;{}=]*?\?\s*)?(?:"
                    + ALLOC + r")\s*\(")
SWITCH = re.compile(r"\bMemoryContextSwitchTo\s*\(\s*([\w.>\-]+)\s*\)")
RELEASE = re.compile(r"\bMemoryContext(?:Delete|Reset|ResetOnly|ResetAndDeleteChildren)"
                     r"\s*\(\s*([\w.>\-]+)\s*\)")
# v = expr; also a declaration with an initializer, Type *v = expr;  A
# "*" with no type name before it is a store through a pointer, not v.
ANY_ASSIGN = re.compile(r"(?:\b[A-Za-z_]\w*\s*\*+\s*|(?<![\w.>=!<>+\-*/%&|^]))(\w+)\s*=(?!=)\s*([^;{}]*);")
CAST = re.compile(r"^\(\s*[\w\s\*]+\)\s*")
CALL = re.compile(r"(?<![\w.>])(\w+)\s*\(([^;{}()]*(?:\([^;{}()]*\)[^;{}()]*)*)\)")
EXIT = re.compile(
    r"\breturn\b|\bPG_RETURN_\w+|\bgoto\b|\bPG_RE_THROW\b|"
    r"\bereport\s*\(\s*(?:ERROR|FATAL|PANIC)\b|\belog\s*\(\s*(?:ERROR|FATAL|PANIC)\b")
FUNC = re.compile(r"^(?:static\s+|inline\s+|extern\s+|pg_noinline\s+)*[\w\s\*]*?\b(\w+)\s*\(([^;{}]*)\)\s*\{",
                  re.M)
KEYWORDS = {"if", "for", "while", "switch", "return", "sizeof"}


def strip(src):
    """Comments and literals to spaces; offsets and newlines kept."""
    out, i, n = list(src), 0, len(src)
    while i < n:
        c = src[i]
        if src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            for k in range(i, j):
                if out[k] != "\n":
                    out[k] = " "
            i = j
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            for k in range(i, j):
                out[k] = " "
            i = j
        elif c in "\"'":
            j = i + 1
            while j < n and src[j] != c:
                j += 2 if src[j] == "\\" else 1
            for k in range(i + 1, min(j, n)):
                if out[k] != "\n":
                    out[k] = " "
            i = j + 1
        else:
            i += 1
    return "".join(out)


def match_brace(t, i):
    """t[i] == '{'; the index just past its partner."""
    depth = 0
    for j in range(i, len(t)):
        if t[j] == "{":
            depth += 1
        elif t[j] == "}":
            depth -= 1
            if depth == 0:
                return j + 1
    return len(t)


def block_close(body, p):
    """The index of the "}" that closes the innermost block holding p."""
    depth = 0
    for j in range(p, len(body)):
        if body[j] == "{":
            depth += 1
        elif body[j] == "}":
            if depth == 0:
                return j
            depth -= 1
    return len(body)


def skip_statement(body, k):
    """Index just past the statement starting at k: a braced block, an if
    with its condition and its own statement, or a plain statement."""
    k = len(body) - len(body[k:].lstrip())
    if body.startswith("{", k):
        return match_brace(body, k)
    m = re.match(r"(?:if|while|for|switch)\s*\(", body[k:])
    if m:
        depth, j = 0, k + m.end() - 1
        while j < len(body):
            if body[j] == "(":
                depth += 1
            elif body[j] == ")":
                depth -= 1
                if depth == 0:
                    break
            j += 1
        return skip_else(body, skip_statement(body, j + 1))
    end = body.find(";", k)
    return len(body) if end < 0 else end + 1


def skip_else(body, j):
    """j is just past a statement; past any else branch that follows it."""
    m = re.match(r"\s*else\b", body[j:])
    while m:
        j = skip_statement(body, j + m.end())
        m = re.match(r"\s*else\b", body[j:])
    return j


def search_spans(body, p):
    """Where a read after a release at p matters: the rest of the release's
    block, and when that block does not exit, the rest of the function
    past any else branch of the block, which cannot run after it."""
    close = block_close(body, p)
    if close >= len(body) - 1:
        return [(p, len(body))]
    if EXIT.search(body, p, close):
        return [(p, close)]
    return [(p, close), (skip_else(body, close + 1), len(body))]


def findings_in(path, raw):
    t = strip(raw)
    out = []
    for m in FUNC.finditer(t):
        name = m.group(1)
        if name in KEYWORDS:
            continue
        b0 = m.end() - 1
        b1 = match_brace(t, b0)
        body = t[b0:b1]
        if not RELEASE.search(body):
            continue
        released = set(x.group(1) for x in RELEASE.finditer(body))
        events = []
        for x in SWITCH.finditer(body):
            events.append((x.start(), 0, "switch", x.group(1)))
        for x in ASSIGN.finditer(body):
            events.append((x.start(), 1, "alloc", x.group(1)))
        for x in ANY_ASSIGN.finditer(body):
            if x.group(1) in KEYWORDS:
                continue
            call = CALL.match(CAST.sub("", x.group(2).strip()))
            if call and not call.group(1).startswith("MemoryContext"):
                given = [a.strip() for a in call.group(2).split(",") if a.strip() in released]
                pointer = re.search(r"\*\s*" + re.escape(x.group(1)) + r"\s*[;,=)\[]", t[m.start():b1])
                if given and pointer:
                    events.append((x.start(), 1, "out", (x.group(1), given[0])))
        for x in CALL.finditer(body):
            if x.group(1) in KEYWORDS or x.group(1).startswith("MemoryContext"):
                continue
            args = [a.strip() for a in x.group(2).split(",")]
            ctxs = [a for a in args if a in released]
            for a in args:
                ref = re.fullmatch(r"&\s*(\w+)", a)
                if ref:
                    for c in ctxs:
                        events.append((x.start(), 1, "out", (ref.group(1), c)))
        for x in RELEASE.finditer(body):
            events.append((x.start(), 2, "release", (x.group(1), x.end())))
        events.sort(key=lambda e: (e[0], e[1]))
        current = None
        made = {}
        for pos, _, kind, arg in events:
            if kind == "switch":
                current = arg
            elif kind == "alloc":
                if current is not None and current in released:
                    made[arg] = current
                else:
                    made.pop(arg, None)
            elif kind == "out":
                made[arg[0]] = arg[1]
            else:
                ctx, after = arg
                spans = search_spans(body, after)
                for v, c in list(made.items()):
                    if c != ctx:
                        continue
                    use = re.compile(r"(?<![\w.>])" + re.escape(v) + r"\b(?!\s*=(?!=))")
                    again = re.compile(r"(?<![\w.>])" + re.escape(v) + r"\s*=(?!=)")
                    u = a = None
                    for s, e in spans:
                        u = u or use.search(body, s, e)
                        a = a or again.search(body, s, e)
                    if u and (a is None or u.start() < a.start()):
                        line = t.count("\n", 0, b0 + u.start()) + 1
                        out.append(f"{path}:{line}: {name}: {v} was made in {ctx} and is read "
                                   f"after {body[pos:after].strip()}")
    return out


bad = []
for path in sorted(glob.glob("src/**/*.c", recursive=True)):
    with open(path, errors="replace") as f:
        bad.extend(findings_in(path, f.read()))

if bad:
    print("check-context-delete-use: memory read after its context was deleted or reset:")
    for b in bad:
        print("  " + b)
    print("Copy what must outlive the context in the caller's context, after switching back,"
          " before the delete.")
    sys.exit(1)
print("check-context-delete-use: OK (nothing made in a memory context is read after the"
      " function deletes or resets it)")
PY
