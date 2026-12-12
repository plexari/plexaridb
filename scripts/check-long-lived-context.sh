#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-long-lived-context.sh -- a memory context that outlives the
# statement has an owner from the moment it is made.
#
# THE CLASS
#
# A context made under TopMemoryContext or CacheMemoryContext lives until
# the backend exits unless something deletes it.  A function that makes
# one into a local variable, does work that can fail -- a parse, a plan,
# an SPI query, an allocation -- and only then stores it where it is
# found again (a cache entry) or deletes it, loses it to an error, a
# cancel or a statement-timeout raised in between: nothing can find it
# to delete it.  A role that can repeat such a failure grows the
# backend's memory without bound.  A failed Cypher statement leaked its
# whole parse and plan context this way.
#
# THE RULE
#
# In every C function under src/, a context made under TopMemoryContext
# or CacheMemoryContext is assigned, in the statement that makes it, to
# a static variable (at file scope or in the function), a field or an
# array element: an owner that a later call or a reset callback reaches.
# Otherwise make the context under CurrentMemoryContext, which an error
# frees, and move it with MemoryContextSetParent(cxt, TopMemoryContext)
# when it is stored, as the plan cache and the store's view cache do.
#
# The move has the same rule.  A function that calls
# MemoryContextSetParent(x, TopMemoryContext or CacheMemoryContext)
# either stores x's owner itself, in a static variable or a field, or
# returns it, and then every call of that function is the right side of
# an assignment to a field, an element or a dereferenced pointer: the
# statement that makes the context long-lived stores it.  A helper that
# moves a context and hands it to a caller holding it in a local loses it
# to an error raised before the caller stores it.
#
# KNOWN LIMITS: any field or array element counts as an owner, though
# only one reached from a static is; a parent held in a variable
# (MemoryContext parent = TopMemoryContext), a context made under
# CurrentMemoryContext while TopMemoryContext is current, and a context
# made through a helper that takes the parent as an argument are not
# followed; long-lived allocations that are not contexts are another
# rule's.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - "$@" <<'PY'
import glob
import re
import sys

CREATE = re.compile(
    r"(?:\b(MemoryContext)\s+)?([\w.>\-\[\]]+)\s*=\s*"
    r"(?:AllocSet|Generation|Slab|Bump)ContextCreate\s*\(\s*(TopMemoryContext|CacheMemoryContext)\b")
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


bad = []
for path in sorted(glob.glob("src/**/*.c", recursive=True)):
    with open(path, errors="replace") as f:
        t = strip(f.read())
    for m in FUNC.finditer(t):
        if m.group(1) in KEYWORDS:
            continue
        b0 = m.end() - 1
        b1 = match_brace(t, b0)
        body = t[b0:b1]
        for c in CREATE.finditer(body):
            lv = c.group(2)
            if "->" in lv or "." in lv or "[" in lv:
                continue                        # a field or an element: owned
            decl = re.search(r"(?:^|[;{}])\s*((?:static\s+)?)MemoryContext\b[^;{}]*?(?<![\w.>])"
                             + re.escape(lv) + r"\b", body[:c.end()])
            if decl is None and c.group(1) is None:
                continue                        # declared outside the function
            if decl is not None and decl.group(1):
                continue                        # a static in the function
            line = t.count("\n", 0, b0 + c.start()) + 1
            bad.append(f"{path}:{line}: {m.group(1)}: {lv} is made under {c.group(3)} into a "
                       f"local variable")

# The move: MemoryContextSetParent(x, TopMemoryContext|CacheMemoryContext).
MOVE = re.compile(r"MemoryContextSetParent\s*\(\s*([\w.>\-]+)\s*,\s*(TopMemoryContext|CacheMemoryContext)\s*\)")
texts = {}
for path in sorted(glob.glob("src/**/*.c", recursive=True)):
    with open(path, errors="replace") as f:
        texts[path] = strip(f.read())
movers = []
for path, t in texts.items():
    statics = set(re.findall(r"^static\s+[^;(=]*?\b(\w+)\s*(?:=[^;]*)?;", t, re.M))
    for m in FUNC.finditer(t):
        if m.group(1) in KEYWORDS:
            continue
        b0 = m.end() - 1
        body = t[b0:match_brace(t, b0)]
        for mv in MOVE.finditer(body):
            owner = re.split(r"->|\.", mv.group(1))[0]
            stored = re.search(r"(?:(?<![\w.>])(?:" + "|".join(map(re.escape, statics or {"\0"})) + r")"
                               r"|\w+(?:->|\.)[\w.>\-]+|\w+\[[^\]]*\])\s*=\s*" + re.escape(owner) + r"\s*;",
                               body)
            if stored:
                continue
            if re.search(r"\breturn\s+" + re.escape(owner) + r"\s*;", body):
                movers.append((path, m.group(1), t.count("\n", 0, b0 + mv.start()) + 1))
                continue
            line = t.count("\n", 0, b0 + mv.start()) + 1
            bad.append(f"{path}:{line}: {m.group(1)}: moves {mv.group(1)} under {mv.group(2)} and "
                       f"neither stores nor returns {owner}")
for mpath, fname, mline in movers:
    for path, t in texts.items():
        for c in re.finditer(r"(?<![\w.>])" + re.escape(fname) + r"\s*\(", t):
            before = t[:c.start()]
            stmt = before[max(before.rfind(";"), before.rfind("{"), before.rfind("}")) + 1:]
            if re.fullmatch(r"\s*(?:(?:static|extern|inline)\s+)*[A-Za-z_]\w*[\s\*]+", stmt):
                continue                        # the definition or a declaration
            if not re.search(r"(?:\w+(?:->|\.)[\w.>\-]+|\*\s*\w+|\w+\[[^\]]*\])\s*=\s*"
                             r"(?:[\w.>\-\*\s]+=\s*)?$", stmt):
                line = t.count("\n", 0, c.start()) + 1
                bad.append(f"{path}:{line}: the result of {fname} (which moves its context under "
                           f"TopMemoryContext, {mpath}:{mline}) is not stored where it is made")

if bad:
    print("check-long-lived-context: a long-lived context with no owner while it is filled:")
    for b in bad:
        print("  " + b)
    print("Make it under CurrentMemoryContext and MemoryContextSetParent it to its long-lived"
          " parent when it is stored, or assign it to its owner where it is made.")
    sys.exit(1)
print("check-long-lived-context: OK (every context made under TopMemoryContext or"
      " CacheMemoryContext has an owner from the moment it is made)")
PY
