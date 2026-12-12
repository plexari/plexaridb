#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-extern-types.sh -- an extern variable declaration has its
# definition's type.
#
# THE CLASS
#
# A .c file that wants another file's global writes its own
# `extern <type> name;` instead of including a header.  The compiler
# checks a declaration only against the definitions and declarations it
# sees in the same translation unit, so when the type written there is
# not the definition's -- `extern int` for a `uint64` -- each file
# compiles cleanly, the link succeeds, and the reader reads the wrong
# width at the variable's address: undefined behaviour no flag here
# catches across files.
#
# THE RULE
#
# Every `extern` variable declaration in the C under src/ and enterprise/
# (a .c or a .h file, at file scope or in a block) names
# the type of that variable's file-scope definition in the same tree:
# the same specifiers and qualifiers, the same pointer depth, the same
# array rank (an extern may leave an array's size out).  PGDLLIMPORT,
# PGDLLEXPORT and attributes are not part of the type.  A name the tree
# declares but does not define (a PostgreSQL global) is not compared;
# one defined with different types in several files (separate programs)
# is compared against each, and the extern must match one.
#
# Declarations and definitions are read from code: comments, string and
# character literals and preprocessor lines are blanked first.  A
# function prototype or a function-pointer variable (a declarator with a
# parenthesis) is not read.  The fix for a finding is the type the
# definition has -- best written once, in a header the defining file
# includes, so the compiler holds the two together from then on.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${1:-$ROOT}"

unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE
python3 -I - <<'PY'
import bisect, collections, re, subprocess, sys

files = [f for f in subprocess.run(
            ["git", "ls-files", "-z", "--", "src", "enterprise"],
            capture_output=True, check=True).stdout.decode().split("\0")
         if f.endswith((".c", ".h"))]

def code(s):
    """Comments, string and character literals blanked, then preprocessor
    lines (a comment can open on one and run past it); line breaks kept,
    so offsets map to the same lines."""
    out, i, n = [], 0, len(s)
    while i < n:
        c = s[i]
        if s.startswith("//", i):
            k = s.find("\n", i)
            i = n if k < 0 else k
            continue
        if s.startswith("/*", i):
            k = s.find("*/", i + 2)
            k = n if k < 0 else k + 2
            out.append(" " + "\n" * s.count("\n", i, k))
            i = k
            continue
        if c in "\"'":
            j = i + 1
            while j < n and s[j] != c and s[j] != "\n":
                j += 2 if s[j] == "\\" else 1
            out.append(c + c + "\n" * s.count("\n", i, j + 1))
            i = j + 1
            continue
        out.append(c)
        i += 1
    return re.sub(r"(?m)^[ \t]*#(?:[^\n]*\\\n)*[^\n]*",
                  lambda m: "\n" * m.group(0).count("\n"), "".join(out))

def statements(text):
    """(statement text, offset, depth) for each statement: text up to a
    `;`, with the contents of any {...} it holds blanked.  A function
    body ends the statement before it at its closing brace; its own
    statements are read too, at depth 1 or more."""
    out = []
    def walk(i, depth):
        start, buf = i, []
        n = len(text)
        while i < n:
            c = text[i]
            if c == ";":
                out.append(("".join(buf), start, depth))
                buf, start = [], i + 1
            elif c == "{":
                head = "".join(buf).rstrip()
                if head.endswith(")") or depth > 0 and not head.rstrip().endswith("="):
                    # A function body, or a block: read inside it.
                    if head.strip() and depth == 0:
                        out.append((head + " {}", start, depth))
                    i = walk(i + 1, depth + 1)
                    buf, start = [], i + 1
                else:
                    # An initializer or a struct/union/enum body: skip it.
                    d, j = 1, i + 1
                    while j < n and d:
                        d += (text[j] == "{") - (text[j] == "}")
                        j += 1
                    buf.append("{}")
                    i = j
                    continue
            elif c == "}":
                if depth > 0:
                    return i
            else:
                buf.append(c)
            i += 1
        return i
    walk(0, 0)
    return out

DROP = re.compile(r"\b(?:PGDLLIMPORT|PGDLLEXPORT|register|inline|"
                  r"pg_attribute_\w+|__attribute__\s*\(\(.*?\)\))", re.S)

def split_top(s, sep):
    parts, depth, cur = [], 0, []
    for c in s:
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        if c == sep and depth == 0:
            parts.append("".join(cur))
            cur = []
        else:
            cur.append(c)
    parts.append("".join(cur))
    return parts

def declarators(stmt):
    """(storage, base type, [(name, stars, arrays)]) for a variable
    declaration, or None for anything else."""
    s = DROP.sub(" ", stmt)
    s = re.sub(r"\s+", " ", s).strip()
    if not s or s.startswith(("typedef ", "return ", "goto ")):
        return None
    words = s.split(" ", 1)
    storage = set()
    while True:
        m = re.match(r"(extern|static|const|volatile|_Thread_local|__thread)\s+(.*)", s)
        if not m or m.group(1) not in ("extern", "static", "_Thread_local", "__thread"):
            break
        storage.add(m.group(1))
        s = m.group(2)
    parts = split_top(s, ",")
    first = parts[0]
    lhs = split_top(first, "=")[0].strip()
    if "(" in lhs or ")" in lhs:
        return None              # a prototype, a function pointer, a call
    m = re.match(r"^(.*?)([\s*]+)([A-Za-z_]\w*)\s*((?:\[[^\]]*\]\s*)*)$", lhs)
    if not m:
        return None
    base = m.group(1).strip()
    if not base or not re.fullmatch(r"[\w ]+(?: \{\})?", base):
        return None
    if re.search(r"\b(?:if|while|for|switch|return|case|sizeof|else|do)\b", base):
        return None
    decls = [(m.group(3), m.group(2).count("*"), len(re.findall(r"\[", m.group(4))))]
    for p in parts[1:]:
        p = split_top(p, "=")[0].strip()
        mm = re.match(r"^([\s*]*)([A-Za-z_]\w*)\s*((?:\[[^\]]*\]\s*)*)$", p)
        if not mm:
            return None
        decls.append((mm.group(2), mm.group(1).count("*"), len(re.findall(r"\[", mm.group(3)))))
    return storage, base, decls

def norm(base):
    toks = sorted(base.split())                # "const char" == "char const"
    return " ".join(toks)

externs = []                                   # (name, type, where)
defs = collections.defaultdict(list)           # name -> [(type, where)]
for path in files:
    text = code(open(path, encoding="utf-8", errors="replace").read())
    if "extern" not in text and path.endswith(".h"):
        continue
    breaks = [m.start() for m in re.finditer("\n", text)]
    for stmt, off, depth in statements(text):
        if depth > 0 and "extern" not in stmt:
            continue
        d = declarators(stmt)
        if d is None:
            continue
        storage, base, decls = d
        line = bisect.bisect_right(breaks, off + len(stmt) - len(stmt.lstrip())) + 1
        for name, stars, arrays in decls:
            t = (norm(base), stars, arrays)
            where = f"{path}:{line}"
            if "extern" in storage:
                externs.append((name, t, where))
            elif depth == 0 and "static" not in storage and path.endswith(".c"):
                defs[name].append((t, where))

def show(t):
    base, stars, arrays = t
    return base + " " + "*" * stars + "[]" * arrays

bad = []
compared = 0
for name, t, where in externs:
    if name not in defs:
        continue
    compared += 1
    if any(t == dt for dt, _ in defs[name]):
        continue
    dt, dwhere = defs[name][0]
    bad.append(f"{where}: extern {show(t).strip()} {name}, but {dwhere} defines it as "
               f"{show(dt).strip()}")

if bad:
    print("check-extern-types: an extern variable declaration does not have its "
          "definition's type.")
    print("  Each file compiles and the link succeeds, but the reader reads the wrong")
    print("  type at the variable's address: undefined behaviour across files.")
    for b in sorted(set(bad)):
        print("  " + b)
    print("Fix: declare it once, with the definition's type, in a header the defining")
    print("file includes; include that header where the variable is read.")
    sys.exit(1)
print(f"check-extern-types: OK: {compared} extern variable declarations "
      f"({len({e[0] for e in externs if e[0] in defs})} variables) match their definitions.")
PY
