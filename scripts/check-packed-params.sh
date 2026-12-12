#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-packed-params.sh -- the packed parameters' two readers hold to one
# form, and the backend's holds its guards.
#
# THE CLASS
#
# The Bolt server sends a statement's parameters in the packed form
# (PackStream) when every value is plain, and pdb_cypher_bolt_packed decodes
# them in C -- for any role, which can call it with any bytes.  Two readers
# of one format drift: a limit one side raises lets the server send what the
# backend refuses, and a decoder that loses a guard reads a hostile role's
# bytes unchecked.
#
# THE RULE
#
# 1. src/query/cypher/cypher_packed.h's CYPHER_PACKED_MAX_DEPTH and
#    CYPHER_PACKED_MAX_VALUES equal bolt/src/packstream.rs's MAX_DEPTH and
#    MAX_VALUES.
# 2. packed_value (src/query/cypher/cypher_packed.c) calls
#    check_stack_depth() and checks the depth and the value count before it
#    reads a marker; packed_list and packed_map check a container's count
#    against the bytes left before they read an element.
# 3. pdb_cypher_bolt_packed walks the bytes to prove them (packed_ignore)
#    before it walks them to build (packed_push).
# 4. bolt/src/values.rs params_packed keeps floats, bytes, structures and
#    any string or key holding a NUL on the JSON path.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re
import sys

def read(p):
    with open(p, encoding="utf-8") as f:
        return f.read()

def body(text, name):
    m = re.search(r"^" + re.escape(name) + r"\([^;{]*?\)\s*\{", text, re.M)
    if not m:
        return None
    depth, j = 0, m.end() - 1
    while j < len(text):
        depth += {"{": 1, "}": -1}.get(text[j], 0)
        if depth == 0:
            break
        j += 1
    return text[m.end():j]

H, C = "src/query/cypher/cypher_packed.h", "src/query/cypher/cypher_packed.c"
R, V = "bolt/src/packstream.rs", "bolt/src/values.rs"
h, c, r, v = read(H), read(C), read(R), read(V)
bad = []

def rust_const(name):
    m = re.search(r"pub const " + name + r": usize = ([^;]+);", r)
    return m.group(1).strip() if m else None

def c_const(name):
    m = re.search(r"#define " + name + r"\s+\(?([^)\n]+?)\)?\s*$", h, re.M)
    return m.group(1).strip() if m else None

def num(t):
    m = re.fullmatch(r"\s*(\d+)\s*(?:<<\s*(\d+)\s*)?", t)
    return None if m is None else int(m.group(1)) << int(m.group(2) or 0)

for cn, rn in (("CYPHER_PACKED_MAX_DEPTH", "MAX_DEPTH"), ("CYPHER_PACKED_MAX_VALUES", "MAX_VALUES")):
    a, b = c_const(cn), rust_const(rn)
    if a is None or b is None:
        bad.append(f"{H}/{R}: {cn} or {rn} is gone")
    elif num(a) is None or num(a) != num(b):
        bad.append(f"{H}: {cn} is {a}, the Bolt server's {rn} is {b}: the two must be equal")

pv = body(c, "packed_value")
if pv is None:
    bad.append(f"{C}: packed_value is gone")
else:
    o = [pv.find(x) for x in ("check_stack_depth();", "CYPHER_PACKED_MAX_DEPTH",
                              "CYPHER_PACKED_MAX_VALUES", "m = w->buf[w->pos]")]
    if min(o) < 0 or o != sorted(o):
        bad.append(f"{C}: packed_value must call check_stack_depth() and check the depth and "
                   "the value count before it reads a marker")
for fn, guard in (("packed_list", "if (n > w->len - w->pos)"),
                  ("packed_map", "if (n > (w->len - w->pos) / 2)")):
    b = body(c, fn)
    if b is None or guard not in b or b.find(guard) > b.find("packed_value("):
        bad.append(f"{C}: {fn} must check its count against the bytes left before it reads an element")

eb = body(c, "pdb_cypher_bolt_packed")
if eb is None:
    bad.append(f"{C}: pdb_cypher_bolt_packed is gone")
else:
    a, b = eb.find("packed_ignore"), eb.find("packed_push")
    if a < 0 or b < 0 or a > b:
        bad.append(f"{C}: pdb_cypher_bolt_packed must prove the bytes (packed_ignore) before it builds (packed_push)")

pp = body(v, "pub fn params_packed")
if pp is None:
    m = re.search(r"pub fn params_packed\(.*?\n\}\n", v, re.S)
    pp = m.group(0) if m else None
if pp is None:
    bad.append(f"{V}: params_packed is gone")
else:
    if not re.search(r"Value::Float\(_\)\s*\|\s*Value::Bytes\(_\)\s*\|\s*Value::Struct\(\.\.\)\s*=>\s*false", pp):
        bad.append(f"{V}: params_packed must keep floats, bytes and structures on the JSON path")
    if pp.count("contains('\\0')") < 2:
        bad.append(f"{V}: params_packed must keep a string or key holding a NUL on the JSON path")

if bad:
    print("check-packed-params: the packed parameters' readers have drifted:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print("check-packed-params: ok")
PY
