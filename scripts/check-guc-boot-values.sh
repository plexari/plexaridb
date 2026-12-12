#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-guc-boot-values.sh -- a setting's C variable starts at the default
# the setting is registered with.
#
# THE CLASS
#
# A setting is a C variable with an initializer and a DefineCustom*Variable
# call that names a boot value.  PostgreSQL writes the boot value into the
# variable when the setting is registered, so the initializer is what a
# reader of the declaration believes and the boot value is what runs.  When
# the two differ the declaration lies about the default, and a server built
# with assertions refuses to start: its check_GUC_init() requires the
# variable to be zero or equal to the boot value.  The packaged PostgreSQL
# is built without assertions, so nothing said so.
#
# THE RULE
#
# For every DefineCustomInt/Bool/Real/String/EnumVariable call in src/, the
# variable it names is declared with no initializer, with a zero one, or
# with one equal to the call's boot value.  Constants are followed through
# #define; a pair this script cannot evaluate must be spelled alike.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
python3 - <<'PY'
import re, subprocess, sys

files = subprocess.check_output(["git", "ls-files", "src/*.c", "src/*.h"], text=True).split()
src = {}
for f in files:
    with open(f, encoding="utf-8", errors="replace") as fh:
        src[f] = re.sub(r"/\*.*?\*/", " ", fh.read(), flags=re.S)
defines = {}
for text in src.values():
    for m in re.finditer(r"^[ \t]*#[ \t]*define[ \t]+(\w+)[ \t]+(.+?)[ \t]*$", text, re.M):
        defines.setdefault(m.group(1), m.group(2))


def split_args(s):
    """The arguments of a call, given the text after its opening parenthesis."""
    out, depth, cur, quote = [], 0, "", None
    for ch in s:
        if quote:
            cur += ch
            if ch == quote:
                quote = None
            continue
        if ch in "\"'":
            quote = ch
            cur += ch
            continue
        if ch in "([{":
            depth += 1
        if ch in ")]}":
            if depth == 0:
                out.append(cur.strip())
                return out
            depth -= 1
        if ch == "," and depth == 0:
            out.append(cur.strip())
            cur = ""
            continue
        cur += ch
    return out


def value(expr, hops=0):
    """An initializer or boot value as a number, a boolean, a string or
    None for NULL; a one-element tuple when it cannot be evaluated."""
    e = expr.strip()
    while e.startswith("(") and e.endswith(")"):
        e = e[1:-1].strip()
    if e in defines and hops < 5:
        return value(defines[e], hops + 1)
    if e in ("true", "false"):
        return e == "true"
    if e == "NULL":
        return None
    if re.fullmatch(r'"[^"]*"', e):
        return e[1:-1]
    try:
        return float(eval(re.sub(r"(?<=\d)[uUlLfF]+\b", "", e), {"__builtins__": {}}, {}))
    except Exception:
        return (e,)


bad, seen = [], 0
for f, text in src.items():
    for m in re.finditer(r"DefineCustom(?:Int|Bool|Real|String|Enum)Variable\s*\(", text):
        args = split_args(text[m.end():])
        if len(args) < 5 or not args[3].startswith("&"):
            continue
        seen += 1
        var, boot = args[3][1:].strip(), args[4]
        init = None
        for other in src.values():
            d = re.search(r"^[ \t]*(?:static[ \t]+)?(?:const[ \t]+)?(?:int|bool|double|char[ \t]*\*)"
                          r"[ \t]*\b" + re.escape(var) + r"[ \t]*=[ \t]*([^;]+);", other, re.M)
            if d:
                init = d.group(1).strip()
                break
        if init is None:
            continue
        b, i = value(boot), value(init)
        if isinstance(b, tuple) or isinstance(i, tuple):
            if boot.strip() != init:
                bad.append(f"{f}: {args[0]}: boot value {boot} and the initializer {init} of "
                           f"{var} cannot be compared; spell them alike")
            continue
        if i in (0, 0.0, False, None):
            continue
        if b != i:
            bad.append(f"{f}: {args[0]}: registered with boot value {boot}, but {var} is "
                       f"initialized to {init}")
if seen < 100:
    bad.append(f"only {seen} DefineCustom*Variable calls found: the scan no longer reads the source")
if bad:
    print("check-guc-boot-values: FAILED")
    print("\n".join(bad))
    sys.exit(1)
print(f"check-guc-boot-values: {seen} settings, each C variable starts at its boot value")
PY
