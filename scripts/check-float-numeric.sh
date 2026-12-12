#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-float-numeric.sh -- every numeric made from a double goes through
# the one float printer, so a Cypher float stays a float.
#
# THE CLASS
#
# A Cypher float is held as a PostgreSQL numeric with at least one fraction
# digit; an integer has none.  Every reader tells them apart that way (the
# numeric's text holds a '.').  A numeric made from a double some other
# way loses the fraction digit for a whole value: float8_numeric(1.0) is
# 1, and numeric_in over "1e+20" has no fraction digit either.  Such a
# float reads back as an integer -- valueType says INTEGER, toString drops
# the exponent, a driver gets an Integer.  It happened at every float of
# 1e15 or more (the printer wrote an exponent) and, through
# float8_numeric, at every whole value in the percentile and statistics
# maps.
#
# THE RULE
#
# In the tracked C under src/, a call of float8_numeric, float4_numeric
# or numeric_in appears only inside the float printer in cypher_expr.c
# (cypher_float_numeric and float_text_numeric, under WRITERS), which
# writes the text with its fraction digit, or in a function listed
# in EXEMPT with the reason its numeric cannot reach a Cypher value.
# Every EXEMPT entry must still hold such a call, so the list cannot
# outlive the code.  Code is read with comments, strings and preprocessor
# lines blanked.
#
# A real (float4) is printed as a real: by cypher_make_jsonb_float4 or
# cypher_float4_numeric, its own shortest digits (0.1).  Widened to a
# double first it prints the double nearest it (0.10000000149011612), so
# one stored value would read two ways.  A call of cypher_make_jsonb_float
# or cypher_float_numeric whose argument reads a real -- DatumGetFloat4,
# PG_GETARG_FLOAT4, or a local declared float4 or float -- fails.
#
# The writer itself is held by plexaridb_cypher_functions: a table of
# floats from 1e0 to 1e308, negative, whole and not, as literals and as
# stored properties, every one asserted FLOAT under the printer's verify
# mode.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import subprocess
import sys

# The printer: cypher_float_numeric (a double) and cypher_float4_numeric (a
# real) mark the text with its fraction digit and hand it to
# float_text_numeric, which makes the numeric.
WRITERS = {("src/query/cypher/cypher_expr.c", "cypher_float_numeric"),
           ("src/query/cypher/cypher_expr.c", "float_text_numeric")}

# (file, function) -> why its numeric from a double is not a Cypher value.
EXEMPT = {
}

CALL = re.compile(r"\b(float8_numeric|float4_numeric|numeric_in)\b")


def blank(text):
    """Comments, string and character literals and preprocessor lines
    replaced by spaces, newlines kept."""
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", text[i:j]))
            i = j
        elif text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif c in "\"'":
            j = i + 1
            while j < n and text[j] != c:
                j += 2 if text[j] == "\\" else 1
            j = min(j + 1, n)
            out.append(c + re.sub(r"[^\n]", " ", text[i + 1:j - 1]) + c)
            i = j
        else:
            out.append(c)
            i += 1
    # Preprocessor lines (with their continuations) are blanked too: an
    # #if inside a parameter list would otherwise end the header.
    return re.sub(r"(?m)^[ \t]*#(?:[^\n]*\\\n)*[^\n]*",
                  lambda m: re.sub(r"[^\n]", " ", m.group(0)), "".join(out))



def blocks(text):
    """(name, start, end) of each top-level function body, found by brace
    depth: one-line definitions and any brace style included."""
    i, n, head_start = 0, len(text), 0
    while i < n:
        c = text[i]
        if c in ";}":
            head_start = i + 1
        elif c == "{":
            depth, k = 1, i + 1
            while k < n and depth:
                depth += {"{": 1, "}": -1}.get(text[k], 0)
                k += 1
            m = re.search(r"([A-Za-z_][A-Za-z0-9_]*)\s*\([^;{}]*\)\s*$", text[head_start:i])
            yield (m.group(1) if m else None), i, k
            i = k
            head_start = k
            continue
        i += 1




files = subprocess.run(["git", "ls-files", "src/*.c", "src/**/*.c"], capture_output=True,
                       text=True, check=True).stdout.split()
bad, seen = [], set()
for f in sorted(set(files)):
    text = blank(open(f, errors="replace").read())
    if not CALL.search(text):
        continue
    spans = list(blocks(text))
    for m in CALL.finditer(text):
        owner = next((nm for nm, s0, e0 in spans if s0 <= m.start() < e0), None)
        key = (f, owner)
        if key in WRITERS:
            seen.add(key)
            continue
        if key in EXEMPT:
            seen.add(key)
            continue
        line = text.count("\n", 0, m.start()) + 1
        bad.append(f"{f}:{line}: {owner or 'code outside a function'} makes a numeric with "
                   f"{m.group(1)}: build a Cypher float with cypher_float_numeric (or "
                   "cypher_make_jsonb_float), which keeps its fraction digit, or list the "
                   "function in EXEMPT with why its numeric is not a Cypher value")
# A real printed through the double printer.
DOUBLE_PRINT = re.compile(r"\b(cypher_make_jsonb_float|cypher_float_numeric)\s*\(")
REAL_LOCAL = re.compile(r"\b(?:float4|float)\s+(\w+)\s*[;=,)]")
for f in sorted(set(files)):
    if not f.startswith("src/query/"):
        continue
    text = blank(open(f, errors="replace").read())
    if not DOUBLE_PRINT.search(text):
        continue
    for nm, s0, e0 in blocks(text):
        # the real printer hands NaN and the infinities to the double one
        if (f, nm) == ("src/query/cypher/cypher_expr.c", "cypher_float4_numeric"):
            continue
        body = text[s0:e0]
        head = text[max(0, s0 - 400):s0]
        reals = set(REAL_LOCAL.findall(body)) | set(REAL_LOCAL.findall(head.split(";")[-1]))
        for m in DOUBLE_PRINT.finditer(body):
            depth, k = 1, m.end()
            while k < len(body) and depth:
                depth += {"(": 1, ")": -1}.get(body[k], 0)
                k += 1
            arg = body[m.end():k - 1]
            if (re.search(r"\b(DatumGetFloat4|PG_GETARG_FLOAT4)\b", arg) or
                    any(re.search(r"\b" + re.escape(r) + r"\b", arg) for r in reals)):
                line = text.count("\n", 0, s0 + m.start()) + 1
                bad.append(f"{f}:{line}: {nm} prints a real through {m.group(1)}, widened to a "
                           "double: use cypher_make_jsonb_float4 / cypher_float4_numeric, which "
                           "print the real's own digits")
for w in sorted(WRITERS - seen):
    bad.append(f"{w[0]}: no {w[1]} building the numeric: update this check")
for key in EXEMPT:
    if key not in seen:
        bad.append(f"EXEMPT names {key[0]} {key[1]}, which makes no numeric from a double now")

if bad:
    print("check-float-numeric: a numeric made from a double outside the float printer")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-float-numeric: OK")
PY
