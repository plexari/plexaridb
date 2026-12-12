#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-props-object.sh -- every write of a properties value is checked to
# be a JSON object.
#
# THE CLASS
#
# A node's and a relationship's properties are a map: every reader takes
# the value as a JSON object, so an array, a string, a number or JSON null
# stored there reads as a map that holds nothing.  A write reaches the
# store two ways: as a row of pdb_nodes or pdb_edge_payload, through the
# graph access method's insert and update, or by staging a version
# directly (pdb_node_props_write, pdb_edge_props_write, the access
# method's one-key update).  The access method checked its rows while the
# direct writers stored '[1, 2]' unchecked.
#
# THE RULE
#
# Over src/**/*.c, with comments, string and character literals blanked:
#
# 1. Only the staging functions below append a node record or a properties
#    version to the store's delta (delta_append_node,
#    delta_append_node_props, delta_append_props), plus
#    graph_store_node_remove, which appends tombstones.  A new path that
#    appends one fails until it is added here, and its callers are then
#    held to rule 2.
# 2. A function that passes a staging function a properties argument other
#    than NULL contains a call to pdb_props_require_object (or to the
#    access method's pdb_tam_require_object_properties, which calls it),
#    unless EXEMPT lists it with its reason.  The rule checks that the call
#    is in the function, not that it runs before the staging on every
#    path: the review of a new writer still reads the order.
# 3. Every mention of a staging or appending function outside a
#    declaration lies in a function body this script parsed, so a
#    definition it cannot read fails instead of passing unseen.
#    Preprocessor lines are blanked first, so an #if inside a parameter
#    list does not hide a definition.

set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 -I - "$ROOT" <<'EOF'
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])

# The staging functions and the 0-based position of their properties
# argument.
STAGE = {
    "graph_store_node_write": 9,
    "graph_store_node_version_stage": 1,
    "graph_store_edge_props_stage": 1,
    "graph_store_node_props_write": 1,
    "graph_store_edge_props_write": 1,
}
APPENDERS = ("delta_append_node", "delta_append_node_props", "delta_append_props")
APPEND_ALLOWED = set(STAGE) | {"graph_store_node_remove"}
VALIDATORS = ("pdb_props_require_object", "pdb_tam_require_object_properties")
EXEMPT = {
    "graph_store_edge_props_stage":
        "passes its caller's value on to graph_store_edge_props_write; "
        "its callers are held to this rule",
    "pdb_tam_node_versions_write":
        "sets one key of the object the store already holds, so the value "
        "stays an object",
}

def blank(text):
    """Comments, string and character literals and preprocessor lines
    replaced by spaces, newlines kept, so offsets and line numbers stay."""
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

def functions(text):
    """(name, body, start, end) for each top-level brace block whose header
    is a function definition: an identifier, then a parenthesised list,
    then the brace, on one line or several.  Other top-level blocks
    (structs, initializers) are not functions."""
    i, n = 0, len(text)
    head_start = 0
    while i < n:
        c = text[i]
        if c in ";}":
            head_start = i + 1
            i += 1
            continue
        if c == "{":
            depth, k = 1, i + 1
            while k < n and depth:
                depth += {"{": 1, "}": -1}.get(text[k], 0)
                k += 1
            head = text[head_start:i]
            m = re.search(r"([A-Za-z_][A-Za-z0-9_]*)\s*\([^;{}]*\)\s*$", head)
            if m and "=" not in head:
                yield m.group(1), text[i:k], i, k
            else:
                yield None, text[i:k], i, k
            i = k
            head_start = k
            continue
        i += 1

def call_args(body, name):
    for m in re.finditer(r"(?<![A-Za-z0-9_])" + name + r"\s*\(", body):
        depth, i, start, args = 1, m.end(), m.end(), []
        while i < len(body) and depth > 0:
            c = body[i]
            if c in "([":
                depth += 1
            elif c in ")]":
                depth -= 1
                if depth == 0:
                    args.append(body[start:i])
            elif c == "," and depth == 1:
                args.append(body[start:i])
                start = i + 1
            i += 1
        yield [a.strip() for a in args]

bad = []
NAMES = tuple(STAGE) + APPENDERS + ("graph_store_node_remove",)
parsed = 0
for path in sorted(root.joinpath("src").rglob("*.c")):
    text = blank(path.read_text(errors="replace"))
    rel = path.relative_to(root)
    spans = []
    blocks = []
    for fname, body, start, end in functions(text):
        blocks.append((fname, start, end))
        if fname is None:
            continue
        parsed += 1
        spans.append((start, end))
        for ap in APPENDERS:
            if re.search(r"(?<![A-Za-z0-9_])" + ap + r"\s*\(", body) and \
                    fname not in APPEND_ALLOWED and fname not in APPENDERS:
                bad.append(f"{rel}: {fname} appends to the delta with {ap} "
                           "but is not a staging function this rule knows")
        if fname in EXEMPT:
            continue
        checked = any(re.search(r"(?<![A-Za-z0-9_])" + v + r"\s*\(", body)
                      for v in VALIDATORS)
        for st, pos in STAGE.items():
            if st == fname:
                continue
            for args in call_args(body, st):
                if len(args) <= pos or args[pos] == "NULL" or checked:
                    continue
                bad.append(f"{rel}: {fname} stages properties through {st} "
                           "without pdb_props_require_object")
    # Rule 3: a mention outside every parsed body must be a declaration or
    # a definition's own header: outside every top-level block, the name
    # followed by its parameter list and then a body or a semicolon.  One
    # inside a block that is not a parsed function (an initializer, a
    # header this check cannot read) fails.
    for nm in NAMES:
        for m in re.finditer(r"(?<![A-Za-z0-9_])" + nm + r"(?![A-Za-z0-9_])", text):
            if any(s0 <= m.start() < e0 for s0, e0 in spans):
                continue
            if any(s0 <= m.start() < e0 for _, s0, e0 in blocks):
                line = text.count("\n", 0, m.start()) + 1
                bad.append(f"{rel}:{line}: {nm} is named in a block this check "
                           "did not parse as a function: make the definition one it reads")
                continue
            rest = text[m.end():]
            pm = re.match(r"\s*\([^;{}]*\)\s*([;{])", rest)
            if pm:
                continue
            line = text.count("\n", 0, m.start()) + 1
            bad.append(f"{rel}:{line}: {nm} is named outside any function this "
                       "check parsed: make the definition one it reads")

if bad:
    for b in bad:
        print(b)
    print(f"check-props-object: FAIL -- {len(bad)} write(s) of a properties "
          "value not checked to be a JSON object")
    sys.exit(1)
print(f"check-props-object: OK ({parsed} functions parsed; every properties "
      "writer calls the object check, every staging name inside a parsed body)")
EOF
