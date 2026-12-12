#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-int-from-double.sh -- a Cypher integer never comes out of a bare
# C cast of a double.
#
# THE CLASS
#
# Cypher's integers are 64-bit.  Reading one through float8 and casting
# back is wrong past 2^53, where a double holds only every other integer:
# `x + 2` on 9007199254740993 would answer 9007199254740994, and `%`, `abs`
# and `sum` likewise.  A C cast of a double outside int64's range is
# undefined behaviour, so an overflowing sum or toInteger('1e30') would
# answer whatever the machine gives.  The engine reads integers from their
# numerics (cypher_jsonb_exact_int64) and checks the arithmetic
# (common/int.h); a value that is a float is truncated through
# cypher_float8_to_int64, which saturates at int64's bounds as Java's
# (long) cast does.
#
# WHAT IT FLAGS
#
# In src/query/cypher/*.c, an `(int64)` cast of a local or parameter
# declared double, of an expression using one, or of a call that returns
# a double (cypher_jsonb_to_float8, strtod, floor, ...): use
# cypher_float8_to_int64(), or read the integer exactly.  Only that
# function's own body casts.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
python3 - "$PWD" <<'PY'
import glob
import re
import sys

root = sys.argv[1]
DOUBLE_CALLS = (r'(?:cypher_jsonb_to_float8|cypher_numeric_to_float8|strtod|floor|ceil|'
                r'trunc|round|rint|fabs|pow|sqrt|DatumGetFloat8)\s*\(')
hits = []
files = sorted(glob.glob(root + '/src/query/cypher/*.c'))
if not files:
    sys.exit("check-int-from-double: FAIL -- no src/query/cypher/*.c to read")
for f in files:
    t = open(f, encoding='utf-8').read()
    # a function: its name at the start of a line (the tree's style), its
    # parameters, its body to the closing brace at the start of a line
    for m in re.finditer(r'^(\w+)\s*\(([^;{]*)\)\s*\n\{\n(.*?)^\}\n', t, re.M | re.S):
        name, params, body = m.group(1), m.group(2), m.group(3)
        if name == 'cypher_float8_to_int64':
            continue
        dbls = set(re.findall(r'\bdouble\s+(\w+)', params + '\n' + body))
        for d in re.findall(r'\bdouble\s+([^;()]*);', body):
            dbls |= set(re.findall(r'(?:^|,)\s*\**\s*(\w+)', d))
        for c in re.finditer(r'\(int64\)\s*(\(|\w+)', body):
            tail = body[c.end(1) - len(c.group(1)):]
            if c.group(1) == '(':
                depth, i = 0, 0
                while i < len(tail):
                    depth += tail[i] == '('
                    depth -= tail[i] == ')'
                    i += 1
                    if depth == 0:
                        break
                expr = tail[:i]
            else:
                expr = re.match(r'\w+(\s*\([^;]*?\))?', tail).group(0)
            ids = set(re.findall(r'\b[A-Za-z_]\w*\b', expr))
            if (ids & dbls) or re.search(DOUBLE_CALLS, expr):
                line = t[:m.start(3) + c.start()].count('\n') + 1
                hits.append(f"  {f[len(root) + 1:]}:{line}: (int64) {' '.join(expr.split())[:70]}")
if hits:
    print("check-int-from-double: FAIL -- an integer from a bare cast of a double "
          "(use cypher_float8_to_int64, or read the integer exactly):")
    print("\n".join(hits))
    sys.exit(1)
print(f"check-int-from-double: OK ({len(files)} files: every integer from a double goes "
      "through cypher_float8_to_int64)")
PY
