#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-redaction-lexer.sh -- a SQL function that redacts a query reads
# it with the Cypher lexer, not with a regular expression.
#
# THE CLASS
#
# A regular expression over query text does not know where a literal
# starts or ends.  An escaped or doubled quote, a negative or decimal
# number, a list or map value, a backtick-quoted key, a comparison written
# with the value first: each was a form a pattern missed, and each missed
# form logs the value it was there to hide.  The Cypher lexer is the only
# reader that agrees with the parser on what a literal is, so redaction
# goes through it: pdb_redact_query in C, and pdb_cypher_lex or
# pdb_redact_query from SQL.
#
# WHAT IT CHECKS
#
# In the tracked SQL under sql/extension and sql/modules (the generated
# bundle aside), the redaction functions use no pattern matching: no
# regexp_* function, no ~, ~*, !~ or !~* operator, no SIMILAR TO, and no
# substring(... FROM ...), whose pattern form takes a regular expression.
# The redaction functions are every function whose name holds "redact"
# or "sensitive", and every function in the file section headed
# "Sensitive Property Redaction".  A function runs from its CREATE
# FUNCTION over its whole dollar-quoted body, however many lines, and
# its SQL comments are not read.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

git ls-files -z -- 'sql/extension/*.sql' 'sql/modules/*.sql' |
python3 -c '
import re, sys
files = [f for f in sys.stdin.read().split("\0")
         if f and not f.startswith("sql/extension/versions/")]

CREATE = re.compile(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:\w+\.)?(\w+)", re.I)
RULE = re.compile(r"^--\s*=+\s*$")
SECTION = "sensitive property redaction"
PATTERN = [
    (re.compile(r"\bregexp_\w+\s*\(", re.I), "regexp_*"),
    (re.compile(r"!?~\*?"), "a ~ operator"),
    (re.compile(r"\bsimilar\s+to\b", re.I), "SIMILAR TO"),
    (re.compile(r"\bsubstring\s*\([^;]*?\bfrom\b", re.I | re.S), "substring(... FROM ...)"),
]

def strip_comments(text):
    """Blank -- comments outside single-quoted strings, keeping offsets."""
    out, i, quoted = [], 0, False
    while i < len(text):
        c = text[i]
        if quoted:
            if c == "\x27":
                quoted = False
            out.append(c); i += 1
        elif c == "\x27":
            quoted = True; out.append(c); i += 1
        elif text.startswith("--", i):
            j = text.find("\n", i)
            j = len(text) if j < 0 else j
            out.append(" " * (j - i)); i = j
        else:
            out.append(c); i += 1
    return "".join(out)

def function_end(text, start):
    """End of the function whose CREATE is at start: past its dollar-quoted
    body, or the next semicolon for a body in single quotes."""
    m = re.compile(r"\bAS\s+(\$\w*\$)", re.I).search(text, start)
    nxt = CREATE.search(text, start + 1)
    if m and (nxt is None or m.start() < nxt.start()):
        close = text.find(m.group(1), m.end())
        return len(text) if close < 0 else close + len(m.group(1))
    semi = text.find(";", start)
    return len(text) if semi < 0 else semi

def section_titles(raw):
    """(offset, title) of each section title: a comment line whose last
    non-blank line before it is a rule of = signs."""
    out, off, prev = [], 0, ""
    for line in raw.split("\n"):
        st = line.strip()
        if st:
            if RULE.match(prev) and st.startswith("--") and not RULE.match(st):
                out.append((off, st[2:].strip().lower()))
            prev = st
        off += len(line) + 1
    return out

hits, nfun = [], 0
for path in files:
    raw = open(path, encoding="utf-8", errors="replace").read()
    text = strip_comments(raw)
    titles = section_titles(raw)
    for m in CREATE.finditer(text):
        name = m.group(1)
        section = ""
        for off, title in titles:
            if off < m.start():
                section = title
        if not ("redact" in name.lower() or "sensitive" in name.lower() or SECTION in section):
            continue
        nfun += 1
        body = text[m.start():function_end(text, m.start())]
        for rx, what in PATTERN:
            r = rx.search(body)
            if r:
                line = raw.count("\n", 0, m.start() + r.start()) + 1
                hits.append(f"  {path}:{line}: {name} uses {what}")
                break
if hits:
    print("check-redaction-lexer: a redaction function reads the query with a pattern:")
    print("\n".join(hits))
    print("Read it with pdb_cypher_lex, or mask it with pdb_redact_query: a pattern misses the forms a literal can take.")
    sys.exit(1)
print(f"check-redaction-lexer: OK ({nfun} redaction functions in {len(files)} files)")
'
