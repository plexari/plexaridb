#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-array-reads.sh -- an array argument's elements are read through
# pdb_array_values (src/include/pdb_args.h).
#
# THE CLASS
#
# A NULL array element has no slot in the array's data area; only the null
# bitmap records it.  Reading node-id or vector arguments through
# ARR_DATA_PTR with the count from the dimensions runs past the end of the
# data for ARRAY[1, NULL, 3]: a garbage id, or a read off the allocation.
#
# THE RULE
#
# No C file under src/ uses ARR_DATA_PTR except pdb_args.h itself.  Read
# the elements with pdb_array_values(arr, ELEMTYPEOID, "name", &count),
# which refuses NULL elements and a wrong element type; or with
# deconstruct_array, which reports the NULLs.
#
# deconstruct_array reports a NULL element as a zero Datum with its flag
# set in the nulls output.  A caller that never reads the flags reads the
# zero as a value: node id 0, label 0, or a NULL pointer taken for text.
# So every deconstruct_array call either passes NULL for the nulls output
# (deconstruct_array then refuses a NULL element) or reads the flags it
# asked for somewhere in the same function; freeing them is not reading.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

hits=$(git ls-files 'src/*.c' 'src/*.h' | grep -v '^src/include/pdb_args\.h$' |
       xargs grep -n 'ARR_DATA_PTR' || true)
if [ -n "$hits" ]; then
    echo "check-array-reads: FAIL -- read array elements with pdb_array_values (see the header):"
    echo "$hits" | sed 's/^/  /'
    exit 1
fi

if ! unread=$(python3 -I - <<'PY'
import re, subprocess, sys

def split_args(s):
    args, depth, cur = [], 0, ""
    for ch in s:
        if ch in "([{": depth += 1
        if ch in ")]}": depth -= 1
        if ch == "," and depth == 0:
            args.append(cur); cur = ""
        else:
            cur += ch
    args.append(cur)
    return [a.strip() for a in args]

def strip_comments(text):
    # Blank comments and string literals, keeping offsets and newlines.
    out = list(text)
    i, n = 0, len(text)
    while i < n:
        if text.startswith("/*", i):
            j = text.find("*/", i + 2); j = n if j < 0 else j + 2
            for k in range(i, j):
                if out[k] != "\n": out[k] = " "
            i = j
        elif text.startswith("//", i):
            j = text.find("\n", i); j = n if j < 0 else j
            for k in range(i, j): out[k] = " "
            i = j
        elif text[i] == '"':
            j = i + 1
            while j < n and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            for k in range(i + 1, min(j, n)):
                if out[k] != "\n": out[k] = " "
            i = j + 1
        elif text[i] == "'":
            j = i + 1
            while j < n and text[j] != "'":
                j += 2 if text[j] == "\\" else 1
            i = j + 1
        else:
            i += 1
    return "".join(out)

def function_bounds(code, pos):
    # The outermost { ... } block (a function body) holding pos.
    depth, start = 0, None
    for i, ch in enumerate(code):
        if ch == "{":
            if depth == 0: start = i
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0 and start is not None and start <= pos <= i:
                return start, i
    return 0, len(code)

files = subprocess.run(["git", "ls-files", "src/*.c", "src/*.h"], capture_output=True,
                       text=True, check=True).stdout.split()
bad = []
for f in files:
    code = strip_comments(open(f, encoding="utf-8", errors="replace").read())
    for m in re.finditer(r"\bdeconstruct_array\s*\(", code):
        depth, i = 1, m.end()
        while depth and i < len(code):
            depth += {"(": 1, ")": -1}.get(code[i], 0); i += 1
        call = code[m.end():i - 1]
        args = split_args(call)
        if len(args) != 8:
            continue
        nulls = args[6]
        line = code.count("\n", 0, m.start()) + 1
        if nulls == "NULL":
            continue
        if not nulls.startswith("&"):
            bad.append(f"{f}:{line}: nulls output '{nulls}' is not a plain &variable")
            continue
        name = nulls[1:].strip()
        lo, hi = function_bounds(code, m.start())
        body = code[lo:m.start()] + code[i:hi]
        # Declarations and frees do not read the flags.
        body = re.sub(r"\bbool\b[^;{}()=]*;", " ", body)
        body = re.sub(r"\bpfree\s*\(\s*" + re.escape(name) + r"\s*\)", " ", body)
        if not re.search(r"(?<![\w.>])" + re.escape(name) + r"\b", body):
            bad.append(f"{f}:{line}: deconstruct_array's nulls output {name} is never read")
for b in bad:
    print("  " + b)
sys.exit(1 if bad else 0)
PY
); then
    echo "check-array-reads: FAIL -- pass NULL as deconstruct_array's nulls output, or read it (see the header):"
    echo "$unread"
    exit 1
fi
echo "check-array-reads: PASS"
